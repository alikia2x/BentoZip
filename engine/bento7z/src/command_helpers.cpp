#include "command_helpers.hpp"
#include "compound_tar.hpp"
#include "format_utils.hpp"
#include "path_safety.hpp"
#include "zip_encoding.hpp"

#include <bit7z/bitarchiveeditor.hpp>
#include <bit7z/bitarchivereader.hpp>
#include <bit7z/bitarchivewriter.hpp>
#include <bit7z/biterror.hpp>
#include <bit7z/bitexception.hpp>
#include <bit7z/bitformat.hpp>

#include <algorithm>
#include <chrono>
#include <filesystem>
#include <optional>
#include <system_error>
#include <utility>

#ifndef _WIN32
#include <sys/stat.h>
#endif

namespace bento7z {

namespace fs = std::filesystem;

namespace {

std::string format_volume_suffix(int index) {
    std::string s = std::to_string(index);
    if (s.size() < 3) {
        s.insert(0, 3 - s.size(), '0');
    }
    return "." + s;
}

bool is_same_lstat_entry(const fs::path& a, const fs::path& b) {
#ifndef _WIN32
    struct stat sa{};
    struct stat sb{};
    if (::lstat(a.c_str(), &sa) == 0 && ::lstat(b.c_str(), &sb) == 0) {
        return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino;
    }
#else
    std::error_code ec;
    if (fs::equivalent(a, b, ec) && !ec) {
        return true;
    }
#endif
    return false;
}

bool ensure_real_dir_under_base(const fs::path& base,
                                const fs::path& target_dir,
                                std::string& error_msg) {
    const fs::path rel = target_dir.lexically_relative(base);
    if (rel.empty() || starts_with(rel.generic_string(), "..")) {
        error_msg = "Unsafe decoded ZIP parent path";
        return false;
    }

    fs::path cur = base;
    for (const auto& comp : rel) {
        const std::string comp_str = comp.string();
        if (comp_str.empty() || comp_str == ".") {
            continue;
        }
        cur /= comp;
        std::error_code ec;
        const fs::file_status st = fs::symlink_status(cur, ec);
        if (!ec && fs::exists(st)) {
            if (fs::is_symlink(st) || !fs::is_directory(st)) {
                error_msg = "Unsafe symlink or non-directory in output path: " + cur.string();
                return false;
            }
        } else if (!ec || ec == std::errc::no_such_file_or_directory) {
            std::error_code mk_ec;
            if (!fs::create_directory(cur, mk_ec) && mk_ec) {
                error_msg = "Failed to create output directory: " + mk_ec.message();
                return false;
            }
        } else {
            error_msg = "Failed to inspect output directory: " + ec.message();
            return false;
        }
    }
    return true;
}

} // namespace

bool is_inplace_unsupported_error(const bit7z::BitException& ex) {
    return ex.code() == bit7z::BitFailureSource::OperationNotSupported ||
           ex.code() == bit7z::BitError::FormatFeatureNotSupported ||
           ex.code() == bit7z::BitError::UnsupportedOperation;
}

uint64_t file_size_or_zero(const std::string& path) {
    std::error_code ec;
    const auto sz = fs::file_size(fs::path(path), ec);
    return ec ? 0 : static_cast<uint64_t>(sz);
}

void cleanup_split_volumes(const std::string& base_archive_path) {
    std::error_code ec;
    for (int i = 1; i <= 999; ++i) {
        const fs::path p(base_archive_path + format_volume_suffix(i));
        if (!fs::exists(p, ec)) {
            if (i > 1) break;
            continue;
        }
        fs::remove(p, ec);
    }
}

uint64_t sum_split_volume_sizes(const std::string& base_archive_path) {
    std::error_code ec;
    uint64_t total = 0;
    for (int i = 1; i <= 999; ++i) {
        const fs::path p(base_archive_path + format_volume_suffix(i));
        if (!fs::exists(p, ec)) {
            break;
        }
        const auto sz = fs::file_size(p, ec);
        if (!ec) {
            total += static_cast<uint64_t>(sz);
        }
    }
    return total;
}

std::string decoded_item_name(const ZipEncodingResolver& resolver,
                              const std::string& decoded_path,
                              const std::string& raw_name) {
    if (!resolver.has_remapping()) {
        return raw_name;
    }
    if (!decoded_path.empty()) {
        std::string trimmed = decoded_path;
        while (!trimmed.empty() && (trimmed.back() == '/' || trimmed.back() == '\\')) {
            trimmed.pop_back();
        }
        const size_t slash = trimmed.find_last_of("/\\");
        if (slash != std::string::npos && slash + 1 < trimmed.size()) {
            return trimmed.substr(slash + 1);
        }
        if (!trimmed.empty()) {
            return trimmed;
        }
    }
    return resolver.decode(raw_name);
}

bool rename_extracted_zip_paths(
    const fs::path& output_dir,
    const std::vector<std::pair<std::string, std::string>>& remaps,
    const std::vector<std::pair<std::string, std::string>>& dir_remaps,
    std::string& error_msg) {
    std::error_code ec;
    const fs::path base = fs::weakly_canonical(output_dir, ec);
    if (ec) {
        error_msg = "Failed to resolve extraction output directory";
        return false;
    }

    auto verify_under_base = [&base](const std::string& rel) -> std::optional<fs::path> {
        if (!is_safe_archive_path(rel)) {
            return std::nullopt;
        }
        const fs::path joined = (base / fs::path(rel)).lexically_normal();
        const fs::path rel_check = joined.lexically_relative(base);
        if (rel_check.empty() || starts_with(rel_check.generic_string(), "..")) {
            return std::nullopt;
        }
        return joined;
    };

    std::vector<fs::path> cleanup_dirs;
    for (const auto& [raw_rel, decoded_rel] : remaps) {
        auto src_opt = verify_under_base(raw_rel);
        auto dst_opt = verify_under_base(decoded_rel);
        if (!src_opt || !dst_opt) {
            error_msg = "Unsafe decoded ZIP filename path: " + decoded_rel;
            return false;
        }
        const fs::file_status src_status = fs::symlink_status(*src_opt, ec);
        if (ec || !fs::exists(src_status) || *src_opt == *dst_opt) {
            continue;
        }

        if (dst_opt->has_parent_path()) {
            if (!ensure_real_dir_under_base(base, dst_opt->parent_path(), error_msg)) {
                return false;
            }
        }

        const fs::file_status dst_status = fs::symlink_status(*dst_opt, ec);
        if (ec && ec != std::errc::no_such_file_or_directory) {
            error_msg = "Failed to inspect destination path: " + ec.message();
            return false;
        }
        if (!ec && fs::exists(dst_status) && !is_same_lstat_entry(*src_opt, *dst_opt)) {
            error_msg = "Destination already exists while restoring filename encoding: " + decoded_rel;
            return false;
        }

        fs::rename(*src_opt, *dst_opt, ec);
        if (ec) {
            error_msg = "Failed to restore ZIP filename encoding: " + ec.message();
            return false;
        }
        fs::path cur = src_opt->parent_path();
        while (cur != base && cur.string().size() > base.string().size()) {
            cleanup_dirs.push_back(cur);
            cur = cur.parent_path();
        }
    }

    for (const auto& [raw_rel, decoded_rel] : dir_remaps) {
        auto src_opt = verify_under_base(raw_rel);
        auto dst_opt = verify_under_base(decoded_rel);
        if (!src_opt || !dst_opt) {
            error_msg = "Unsafe decoded ZIP directory path: " + decoded_rel;
            return false;
        }
        const fs::file_status dst_status = fs::symlink_status(*dst_opt, ec);
        if (ec && ec != std::errc::no_such_file_or_directory) {
            error_msg = "Failed to inspect decoded directory path: " + ec.message();
            return false;
        }
        if (!ec && fs::exists(dst_status)) {
            if (fs::is_symlink(dst_status) || !fs::is_directory(dst_status)) {
                error_msg = "Unsafe non-directory at decoded directory path: " + decoded_rel;
                return false;
            }
        } else if (!ensure_real_dir_under_base(base, *dst_opt, error_msg)) {
            return false;
        }

        const fs::file_status src_status = fs::symlink_status(*src_opt, ec);
        if (!ec && fs::exists(src_status) && !fs::is_symlink(src_status) && fs::is_directory(src_status)) {
            cleanup_dirs.push_back(*src_opt);
        }
    }

    std::sort(cleanup_dirs.begin(), cleanup_dirs.end(), [](const fs::path& a, const fs::path& b) {
        return a.generic_string().size() > b.generic_string().size();
    });
    cleanup_dirs.erase(std::unique(cleanup_dirs.begin(), cleanup_dirs.end()), cleanup_dirs.end());

    for (const auto& dir : cleanup_dirs) {
        const fs::file_status dir_status = fs::symlink_status(dir, ec);
        if (!ec && fs::exists(dir_status) && !fs::is_symlink(dir_status) &&
            fs::is_directory(dir_status) && fs::is_empty(dir, ec)) {
            fs::remove(dir, ec);
        }
    }
    return true;
}

std::vector<std::string> normalize_entry_targets(const std::vector<std::string>& raw_entries) {
    std::vector<std::string> norm_entries;
    norm_entries.reserve(raw_entries.size());
    for (const auto& raw_entry : raw_entries) {
        std::string norm = normalize_archive_path(raw_entry);
        if (!norm.empty()) {
            norm_entries.push_back(std::move(norm));
        }
    }
    return norm_entries;
}

bool match_entry_in_set(std::string_view norm_item,
                        const std::unordered_set<std::string_view>& target_set) {
    if (target_set.find(norm_item) != target_set.end()) {
        return true;
    }
    size_t slash = norm_item.find('/');
    while (slash != std::string_view::npos) {
        if (target_set.find(norm_item.substr(0, slash)) != target_set.end()) {
            return true;
        }
        slash = norm_item.find('/', slash + 1);
    }
    return false;
}

void configure_writer_encryption(bit7z::BitArchiveWriter& writer,
                                 const bit7z::BitInOutFormat& fmt,
                                 const std::string& password,
                                 bool encrypt_headers,
                                 const std::string& encryption_method) {
    if (password.empty()) {
        return;
    }
    const bool crypt_headers = (fmt == bit7z::BitFormat::SevenZip) && encrypt_headers;
    writer.setPassword(password, crypt_headers);
    if (fmt == bit7z::BitFormat::Zip) {
        const std::string em = to_lower_ascii(encryption_method);
        if (em == "zipcrypto") {
            writer.setFormatProperty(L"em", L"ZipCrypto");
        } else if (em == "aes256" || em == "aes") {
            writer.setFormatProperty(L"em", L"AES256");
        }
    }
}

void populate_inplace_bit7z_error(const bit7z::BitException& ex,
                                  bool password_provided,
                                  std::atomic<bool>* cancel_flag,
                                  OperationOutcome& out) {
    if (is_cancelled(cancel_flag)) {
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
    } else if (is_inplace_unsupported_error(ex)) {
        out.error_code = "UNSUPPORTED_INPLACE";
        out.error_msg = ex.what();
    } else {
        out.error_code = classify_bit7z_error(ex, password_provided);
        out.error_msg = ex.what();
    }
}

void populate_std_exception_error(const std::exception& ex,
                                  std::atomic<bool>* cancel_flag,
                                  OperationOutcome& out) {
    if (is_cancelled(cancel_flag)) {
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
    } else {
        out.error_code = "INTERNAL_ERROR";
        out.error_msg = ex.what();
    }
}

bool prepare_tar_inplace_updates(bit7z::BitArchiveReader& reader,
                                 const std::vector<InplacePathUpdate>& updates,
                                 const std::vector<uint32_t>& matched_list,
                                 ScopedTempDir& tar_temp_dir,
                                 std::atomic<bool>* cancel_flag,
                                 OperationOutcome& out) {
    for (const auto& t : updates) {
        if (t.is_symlink) {
            out.error_code = "UNSUPPORTED_INPLACE";
            out.error_msg = "In-place path update of symbolic links in TAR archives is not supported";
            return false;
        }
    }
    std::string safety_err;
    if (!validate_selected_items_safe(reader, matched_list, tar_temp_dir.string(), safety_err)) {
        out.error_code = "PATH_TRAVERSAL";
        out.error_msg = safety_err;
        return false;
    }
    reader.extractTo(tar_temp_dir.string(), matched_list);
    if (is_cancelled(cancel_flag)) {
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
        return false;
    }
    return true;
}

bool apply_inplace_path_updates(const bit7z::Bit7zLibrary& lib,
                                const std::string& archive,
                                const bit7z::BitInOutFormat& fmt,
                                const std::string& password,
                                const std::vector<InplacePathUpdate>& updates,
                                const std::vector<uint32_t>& matched_list,
                                const ScopedTempDir& tar_temp_dir,
                                const ProgressSink* progress_sink,
                                std::atomic<bool>* cancel_flag,
                                OperationOutcome& out) {
    if (fmt == bit7z::BitFormat::Tar) {
        for (const auto& t : updates) {
            const fs::path extracted = tar_temp_dir.path() / fs::path(t.orig_norm);
            std::error_code item_ec;
            const fs::file_status st = fs::symlink_status(extracted, item_ec);
            if (!item_ec && fs::exists(st) && fs::is_symlink(st)) {
                out.error_code = "UNSUPPORTED_INPLACE";
                out.error_msg = "In-place path update of symbolic links in TAR archives is not supported";
                return false;
            }
        }

        bit7z::BitArchiveEditor editor(lib, archive, fmt, password);
        editor.setThreadsCount(hardware_threads_or_one());
        editor.setRetainDirectories(false);
        for (uint32_t idx : matched_list) {
            editor.deleteItem(idx, bit7z::DeletePolicy::ItemOnly);
        }
        for (const auto& t : updates) {
            const fs::path extracted = tar_temp_dir.path() / fs::path(t.orig_norm);
            std::error_code item_ec;
            const fs::file_status st = fs::symlink_status(extracted, item_ec);
            if (item_ec || !fs::exists(st) || fs::is_symlink(st)) {
                continue;
            }
            if (!t.is_dir) {
                editor.addFile(extracted.string(), t.new_norm);
            } else if (fs::is_empty(extracted, item_ec)) {
                editor.addItems(std::vector<std::pair<std::string, std::string>>{
                    {extracted.string(), t.new_norm}
                });
            }
        }

        ProgressSink sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
        ProgressAdapter progress(std::move(sink), ProgressStage::Normal, cancel_flag);
        progress.attach(editor);

        editor.applyChanges();
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return false;
        }
        progress.flush();
    } else {
        bit7z::BitArchiveEditor editor(lib, archive, fmt, password);
        editor.setThreadsCount(hardware_threads_or_one());
        for (const auto& t : updates) {
            editor.renameItem(t.index, t.new_norm);
        }

        ProgressSink sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
        ProgressAdapter progress(std::move(sink), ProgressStage::Normal, cancel_flag);
        progress.attach(editor);

        editor.applyChanges();
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return false;
        }
        progress.flush();
    }

    out.ok = true;
    out.archive_deleted = false;
    out.output_size = file_size_or_zero(archive);
    return true;
}

std::string classify_bit7z_error(const bit7z::BitException& ex, bool password_provided) {
    if (ex.code() == bit7z::BitFailureSource::WrongPassword) {
        return password_provided ? "WRONG_PASSWORD" : "PASSWORD_REQUIRED";
    }
    return "BIT7Z_ERROR";
}

std::optional<int64_t> extract_item_mtime(const bit7z::BitArchiveItemOffset& item) {
    const auto mtime_prop = item.itemProperty(bit7z::BitProperty::MTime);
    if (mtime_prop.isFileTime()) {
        const auto ft = mtime_prop.getFileTime();
        if (ft.dwHighDateTime != 0 || ft.dwLowDateTime != 0) {
            const auto tp = item.lastWriteTime();
            const auto secs = std::chrono::duration_cast<std::chrono::seconds>(
                tp.time_since_epoch()).count();
            return static_cast<int64_t>(secs);
        }
    }
    return std::nullopt;
}

std::string extract_archive_comment(const bit7z::BitArchiveReader& reader) {
    const auto prop = reader.archiveProperty(bit7z::BitProperty::Comment);
    if (prop.isString()) {
        return prop.getString();
    }
    return {};
}

const bit7z::BitInOutFormat* resolve_inplace_format(
    const bit7z::Bit7zLibrary& lib,
    const std::string& archive,
    const std::string& format,
    const std::string& password,
    std::string& error_code,
    std::string& error_msg) {
    const std::string fmt_lower = to_lower_ascii(format);

    if (compound_from_format_name(fmt_lower) != CompoundTarType::None ||
        ((fmt_lower.empty() || fmt_lower == "auto") &&
         compound_from_path(archive) != CompoundTarType::None)) {
        error_code = "UNSUPPORTED_INPLACE";
        error_msg = "In-place editing is not supported for compound tar archives";
        return nullptr;
    }

    if (!fmt_lower.empty() && fmt_lower != "auto") {
        if (fmt_lower == "zip") return &bit7z::BitFormat::Zip;
        if (fmt_lower == "7z")  return &bit7z::BitFormat::SevenZip;
        if (fmt_lower == "tar") return &bit7z::BitFormat::Tar;
        error_code = "UNSUPPORTED_INPLACE";
        error_msg = "In-place editing is not supported for format '" + format + "'";
        return nullptr;
    }

    std::error_code ec;
    if (!fs::exists(archive, ec)) {
        error_code = "PATH_NOT_FOUND";
        error_msg = "Archive not found: " + archive;
        return nullptr;
    }

    const bool password_provided = !password.empty();
    try {
        bit7z::BitArchiveReader probe(lib, archive, bit7z::BitFormat::Auto, password);
        const auto& detected = probe.detectedFormat();
        if (detected == bit7z::BitFormat::Zip)      return &bit7z::BitFormat::Zip;
        if (detected == bit7z::BitFormat::SevenZip) return &bit7z::BitFormat::SevenZip;
        if (detected == bit7z::BitFormat::Tar)      return &bit7z::BitFormat::Tar;
        error_code = "UNSUPPORTED_INPLACE";
        error_msg = "In-place editing is only supported for zip, 7z, and tar archives";
        return nullptr;
    } catch (const bit7z::BitException& ex) {
        error_code = classify_bit7z_error(ex, password_provided);
        error_msg = ex.what();
        return nullptr;
    }
}

} // namespace bento7z

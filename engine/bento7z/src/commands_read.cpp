#include "bento7z/commands.hpp"
#include "bento7z/progress.hpp"
#include "command_helpers.hpp"
#include "compound_tar.hpp"
#include "format_utils.hpp"
#include "path_safety.hpp"
#include "zip_encoding.hpp"

#include <bit7z/bitarchivereader.hpp>
#include <bit7z/biterror.hpp>
#include <bit7z/bitexception.hpp>
#include <bit7z/bitformat.hpp>

#include <filesystem>
#include <iostream>
#include <optional>
#include <string>
#include <string_view>
#include <system_error>
#include <unordered_set>
#include <utility>
#include <vector>

namespace bento7z {

namespace fs = std::filesystem;

namespace {

nlohmann::json build_list_result(const bit7z::BitArchiveReader& reader,
                                 const std::string& archive_path,
                                 std::optional<uint64_t> override_packed_size,
                                 bool used_tar_cache,
                                 std::string_view forced_encoding = "",
                                 const std::string& fallback_comment = "") {
    nlohmann::json result;
    result["archive"] = archive_path;
    result["items_count"] = reader.itemsCount();
    result["files_count"] = reader.filesCount();
    result["folders_count"] = reader.foldersCount();
    result["size"] = reader.size();
    result["packed_size"] = override_packed_size.value_or(reader.packSize());
    result["used_tar_cache"] = used_tar_cache;

    std::string comment = extract_archive_comment(reader);
    if (comment.empty() && !fallback_comment.empty()) {
        comment = fallback_comment;
    }
    if (!comment.empty()) {
        result["comment"] = comment;
    }

    nlohmann::json items_arr = nlohmann::json::array();
    const ZipEncodingResolver zip_encoding(reader, forced_encoding);
    for (const auto& item : reader) {
        const std::string raw_path = item.path();
        const std::string decoded_path = zip_encoding.has_remapping() ? zip_encoding.decode(raw_path) : raw_path;
        ArchiveItem entry;
        entry.index = item.index();
        entry.name = decoded_item_name(zip_encoding, decoded_path, item.name());
        entry.path = decoded_path;
        entry.extension = item.extension();
        entry.is_dir = item.isDir();
        entry.size = item.size();
        entry.packed_size = item.packSize();
        entry.crc = item.crc();
        entry.encrypted = item.isEncrypted();
        entry.modified_at = extract_item_mtime(item);
        items_arr.push_back(nlohmann::json(entry));
    }
    result["items"] = std::move(items_arr);
    return result;
}

void write_reader_bit7z_error(const std::string& req_id,
                              const std::string& archive,
                              const bit7z::BitException& ex,
                              bool password_provided) {
    const std::string code = classify_bit7z_error(ex, password_provided);
    if (code == "BIT7Z_ERROR") {
        const std::string missing_vol = find_missing_next_volume(archive);
        if (!missing_vol.empty()) {
            make_error(req_id, "Missing archive volume: " + missing_vol, "MISSING_VOLUME")
                .write(std::cout);
            return;
        }
    }
    make_error(req_id, ex.what(), code).write(std::cout);
}

} // namespace

bool extract_from_reader(bit7z::BitArchiveReader& reader,
                         const ExtractParams& params,
                         const ProgressSink* progress_sink,
                         std::atomic<bool>* cancel_flag,
                         std::string& error_msg,
                         std::string& error_code,
                         uint8_t progress_stage) {
    if (is_cancelled(cancel_flag)) {
        error_code = "CANCELLED";
        error_msg = "Operation cancelled";
        return false;
    }

    const ZipEncodingResolver zip_encoding(reader, params.encoding);

    auto collect_zip_remaps = [&](const std::unordered_set<uint32_t>* only_indices,
                                  std::vector<std::pair<std::string, std::string>>& file_remaps,
                                  std::vector<std::pair<std::string, std::string>>& dir_remaps) -> bool {
        if (!zip_encoding.has_remapping()) {
            return true;
        }
        for (const auto& item : reader) {
            if (only_indices != nullptr && only_indices->find(item.index()) == only_indices->end()) {
                continue;
            }
            const std::string raw_norm = normalize_archive_path(item.path());
            if (raw_norm.empty()) continue;
            const std::string decoded_raw = zip_encoding.decode(item.path());
            if (!is_safe_archive_path(decoded_raw)) {
                error_code = "PATH_TRAVERSAL";
                error_msg = "Archive contains unsafe entry path: " + decoded_raw;
                return false;
            }
            const std::string decoded_norm = normalize_archive_path(decoded_raw);
            if (!decoded_norm.empty() && decoded_norm != raw_norm) {
                if (item.isDir()) {
                    dir_remaps.emplace_back(raw_norm, decoded_norm);
                } else {
                    file_remaps.emplace_back(raw_norm, decoded_norm);
                }
            }
        }
        return true;
    };

    if (params.entries.empty()) {
        if (!validate_archive_items_safe(reader, params.output, error_msg)) {
            error_code = "PATH_TRAVERSAL";
            return false;
        }

        std::vector<std::pair<std::string, std::string>> file_remaps;
        std::vector<std::pair<std::string, std::string>> dir_remaps;
        if (!collect_zip_remaps(nullptr, file_remaps, dir_remaps)) {
            return false;
        }

        ScopedHandlerCallbacks cb_guard(reader);
        ProgressSink sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
        ProgressAdapter progress(std::move(sink), progress_stage, cancel_flag, reader.size());
        progress.attach(reader);

        std::error_code ec;
        fs::create_directories(params.output, ec);
        reader.extractTo(params.output);
        if (is_cancelled(cancel_flag)) {
            error_code = "CANCELLED";
            error_msg = "Operation cancelled";
            return false;
        }
        progress.complete();

        if (!file_remaps.empty() || !dir_remaps.empty()) {
            if (!rename_extracted_zip_paths(fs::path(params.output), file_remaps, dir_remaps, error_msg)) {
                error_code = "INTERNAL_ERROR";
                return false;
            }
        }
        return true;
    }

    const std::vector<std::string> norm_entries = normalize_entry_targets(params.entries);
    std::unordered_set<std::string_view> target_set;
    target_set.reserve(norm_entries.size());
    for (const auto& entry : norm_entries) {
        target_set.insert(entry);
    }

    std::vector<uint32_t> indices;
    std::unordered_set<uint32_t> index_set;
    if (!target_set.empty()) {
        uint32_t scanned = 0;
        for (const auto& item : reader) {
            if ((++scanned & 0x3FFu) == 0 && is_cancelled(cancel_flag)) {
                error_code = "CANCELLED";
                error_msg = "Operation cancelled";
                return false;
            }
            const std::string norm_item = normalize_archive_path(item.path());
            if (norm_item.empty()) continue;

            bool matched = match_entry_in_set(norm_item, target_set);
            if (!matched && zip_encoding.has_remapping()) {
                const std::string decoded_norm = normalize_archive_path(zip_encoding.decode(item.path()));
                if (!decoded_norm.empty()) {
                    matched = match_entry_in_set(decoded_norm, target_set);
                }
            }

            if (matched) {
                indices.push_back(item.index());
                index_set.insert(item.index());
            }
        }
    }

    if (indices.empty()) {
        error_msg = "None of the requested entries were found in the archive";
        error_code = "PATH_NOT_FOUND";
        return false;
    }

    if (!validate_selected_items_safe(reader, indices, params.output, error_msg)) {
        error_code = "PATH_TRAVERSAL";
        return false;
    }

    std::vector<std::pair<std::string, std::string>> file_remaps;
    std::vector<std::pair<std::string, std::string>> dir_remaps;
    if (!collect_zip_remaps(&index_set, file_remaps, dir_remaps)) {
        return false;
    }

    ScopedHandlerCallbacks cb_guard(reader);
    ProgressSink sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
    ProgressAdapter progress(std::move(sink), progress_stage, cancel_flag);
    progress.attach(reader);

    std::error_code ec;
    fs::create_directories(params.output, ec);
    reader.extractTo(params.output, indices);
    if (is_cancelled(cancel_flag)) {
        error_code = "CANCELLED";
        error_msg = "Operation cancelled";
        return false;
    }
    progress.complete();

    if (!file_remaps.empty() || !dir_remaps.empty()) {
        if (!rename_extracted_zip_paths(fs::path(params.output), file_remaps, dir_remaps, error_msg)) {
            error_code = "INTERNAL_ERROR";
            return false;
        }
    }
    return true;
}

OperationOutcome run_test(const bit7z::Bit7zLibrary& lib,
                          const TestParams& params,
                          const ProgressSink* progress_sink,
                          std::atomic<bool>* cancel_flag) {
    OperationOutcome out;
    if (params.archive.empty()) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid 'test' parameters";
        return out;
    }

    const std::string fmt_lower = to_lower_ascii(params.format);
    const bit7z::BitInFormat* outer_fmt = resolve_outer_in_format(fmt_lower);
    if (!outer_fmt) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Unsupported archive format: " + params.format;
        return out;
    }

    std::string split_err_code;
    std::string split_err_msg;
    if (!validate_split_archive_volumes(params.archive, split_err_code, split_err_msg)) {
        out.error_code = split_err_code;
        out.error_msg = split_err_msg;
        return out;
    }

    std::error_code ec;
    if (!fs::exists(params.archive, ec)) {
        out.error_code = "PATH_NOT_FOUND";
        out.error_msg = "Archive not found: " + params.archive;
        return out;
    }

    const bool password_provided = !params.password.empty();
    try {
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return out;
        }

        bit7z::BitArchiveReader outer_reader(lib, params.archive, *outer_fmt, params.password);
        with_resolved_reader(
            lib, outer_reader, params.archive, fmt_lower, params.tar_cache_path,
            progress_sink, cancel_flag,
            [&](bit7z::BitArchiveReader& reader, std::optional<uint64_t> outer_pack_size, bool used_tar_cache) {
                if (used_tar_cache) {
                    ScopedHandlerCallbacks outer_cb(outer_reader);
                    ProgressSink outer_sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
                    ProgressAdapter outer_progress(
                        std::move(outer_sink),
                        ProgressStage::UnpackingOuter,
                        cancel_flag,
                        outer_pack_size.value_or(0));
                    outer_progress.attach(outer_reader);
                    outer_reader.test();
                    if (is_cancelled(cancel_flag)) {
                        throw OperationCancelled();
                    }
                    outer_progress.complete();
                }

                const uint8_t stage = outer_pack_size.has_value()
                    ? ProgressStage::ExtractingInner
                    : ProgressStage::Normal;
                ScopedHandlerCallbacks cb_guard(reader);
                ProgressSink sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
                ProgressAdapter progress(std::move(sink), stage, cancel_flag, reader.size());
                progress.attach(reader);

                reader.test();
                if (is_cancelled(cancel_flag)) {
                    throw OperationCancelled();
                }
                progress.complete();

                out.output_size = reader.itemsCount();
            });

        out.ok = true;
        out.archive_deleted = false;
        return out;
    } catch (const OperationCancelled&) {
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
        return out;
    } catch (const bit7z::BitException& ex) {
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
        } else if (ex.code() == bit7z::BitFailureSource::WrongPassword) {
            out.error_code = password_provided ? "WRONG_PASSWORD" : "PASSWORD_REQUIRED";
            out.error_msg = ex.what();
        } else if (ex.code() == bit7z::BitFailureSource::CRCError ||
                   ex.code() == bit7z::BitFailureSource::DataError ||
                   ex.code() == bit7z::BitFailureSource::HeadersError ||
                   ex.code() == bit7z::BitFailureSource::UnexpectedEnd ||
                   ex.code() == bit7z::BitFailureSource::UnavailableData ||
                   ex.code() == bit7z::BitFailureSource::InvalidArchive ||
                   ex.code() == bit7z::BitFailureSource::DataAfterEnd) {
            out.error_code = "CORRUPT_ARCHIVE";
            out.error_msg = ex.what();
        } else {
            const std::string missing_vol = find_missing_next_volume(params.archive);
            if (!missing_vol.empty()) {
                out.error_code = "MISSING_VOLUME";
                out.error_msg = "Missing archive volume: " + missing_vol;
            } else {
                out.error_code = "BIT7Z_ERROR";
                out.error_msg = ex.what();
            }
        }
        return out;
    } catch (const std::exception& ex) {
        populate_std_exception_error(ex, cancel_flag, out);
        return out;
    }
}

void CommandHandler::handle_list(const Request& req) {
    auto params = req.as_list();
    if (!params || params->archive.empty()) {
        make_error(req.id, "Invalid 'list' parameters", "INVALID_PARAMS").write(std::cout);
        return;
    }

    const std::string fmt_lower = to_lower_ascii(params->format);
    const bit7z::BitInFormat* outer_fmt = resolve_outer_in_format(fmt_lower);
    if (!outer_fmt) {
        make_error(req.id, "Unsupported archive format: " + params->format, "INVALID_PARAMS")
            .write(std::cout);
        return;
    }

    const bool password_provided = !params->password.empty();
    const ProgressSink sink = make_jsonl_progress_sink(req.id);
    std::string split_err_code;
    std::string split_err_msg;
    if (!validate_split_archive_volumes(params->archive, split_err_code, split_err_msg)) {
        make_error(req.id, split_err_msg, split_err_code).write(std::cout);
        return;
    }
    try {
        bit7z::BitArchiveReader outer_reader(lib_, params->archive, *outer_fmt, params->password);
        with_resolved_reader(
            lib_, outer_reader, params->archive, fmt_lower, params->tar_cache_path, &sink, nullptr,
            [&](bit7z::BitArchiveReader& reader, std::optional<uint64_t> outer_pack_size, bool used_tar_cache) {
                const std::string outer_comment = outer_pack_size.has_value()
                    ? extract_archive_comment(outer_reader)
                    : std::string{};
                auto result = build_list_result(
                    reader, params->archive, outer_pack_size, used_tar_cache, params->encoding, outer_comment);
                make_result(req.id, std::move(result)).write(std::cout);
            });
    } catch (const bit7z::BitException& ex) {
        write_reader_bit7z_error(req.id, params->archive, ex, password_provided);
    }
}

void CommandHandler::handle_extract(const Request& req) {
    auto params = req.as_extract();
    if (!params || params->archive.empty() || params->output.empty()) {
        make_error(req.id, "Invalid 'extract' parameters", "INVALID_PARAMS").write(std::cout);
        return;
    }

    const std::string fmt_lower = to_lower_ascii(params->format);
    const bit7z::BitInFormat* outer_fmt = resolve_outer_in_format(fmt_lower);
    if (!outer_fmt) {
        make_error(req.id, "Unsupported archive format: " + params->format, "INVALID_PARAMS")
            .write(std::cout);
        return;
    }

    const bool password_provided = !params->password.empty();
    const ProgressSink sink = make_jsonl_progress_sink(req.id);
    std::string split_err_code;
    std::string split_err_msg;
    if (!validate_split_archive_volumes(params->archive, split_err_code, split_err_msg)) {
        make_error(req.id, split_err_msg, split_err_code).write(std::cout);
        return;
    }
    try {
        bit7z::BitArchiveReader outer_reader(lib_, params->archive, *outer_fmt, params->password);

        std::string error_msg;
        std::string error_code = "PATH_NOT_FOUND";
        bool ok = false;
        with_resolved_reader(
            lib_, outer_reader, params->archive, fmt_lower, params->tar_cache_path, &sink, nullptr,
            [&](bit7z::BitArchiveReader& reader, std::optional<uint64_t> outer_pack_size, bool used_tar_cache) {
                const uint8_t stage = (outer_pack_size.has_value() && !used_tar_cache)
                    ? ProgressStage::ExtractingInner
                    : ProgressStage::Normal;
                ok = extract_from_reader(reader, *params, &sink, nullptr, error_msg, error_code, stage);
            });

        if (!ok) {
            make_error(req.id, error_msg, error_code).write(std::cout);
            return;
        }

        nlohmann::json result;
        result["archive"] = params->archive;
        result["output_dir"] = params->output;
        make_result(req.id, std::move(result)).write(std::cout);
    } catch (const bit7z::BitException& ex) {
        write_reader_bit7z_error(req.id, params->archive, ex, password_provided);
    }
}

void CommandHandler::handle_test(const Request& req) {
    auto params = req.as_test();
    if (!params) {
        make_error(req.id, "Invalid 'test' parameters", "INVALID_PARAMS").write(std::cout);
        return;
    }

    const ProgressSink sink = make_jsonl_progress_sink(req.id);
    const OperationOutcome out = run_test(lib_, *params, &sink, nullptr);
    if (!out.ok) {
        make_error(req.id, out.error_msg, out.error_code).write(std::cout);
        return;
    }

    nlohmann::json result;
    result["archive"] = params->archive;
    result["items_tested"] = out.output_size;
    result["output_size"] = out.output_size;
    make_result(req.id, std::move(result)).write(std::cout);
}

} // namespace bento7z

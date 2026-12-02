#include "bento7z/commands.hpp"
#include "bento7z/progress.hpp"
#include "command_helpers.hpp"
#include "compound_tar.hpp"
#include "format_utils.hpp"
#include "path_safety.hpp"
#include "zip_encoding.hpp"

#include <bit7z/bitarchiveeditor.hpp>
#include <bit7z/bitarchivereader.hpp>
#include <bit7z/bitexception.hpp>
#include <bit7z/bitformat.hpp>

#include <algorithm>
#include <atomic>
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

OperationOutcome run_add(const bit7z::Bit7zLibrary& lib,
                         const AddParams& params,
                         const ProgressSink* progress_sink,
                         std::atomic<bool>* cancel_flag) {
    OperationOutcome out;
    if (params.archive.empty() || params.paths.empty()) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid 'add' parameters";
        return out;
    }

    std::string norm_prefix;
    std::string prefix_err;
    if (!normalize_strict_archive_path(params.target_prefix, /*allow_empty=*/true, norm_prefix, prefix_err)) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid target_prefix: " + prefix_err;
        return out;
    }

    const bit7z::BitInOutFormat* fmt = resolve_inplace_format(
        lib, params.archive, params.format, params.password, out.error_code, out.error_msg);
    if (!fmt) {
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

        bit7z::BitArchiveEditor editor(lib, params.archive, *fmt, params.password);
        editor.setUpdateMode(bit7z::UpdateMode::Update);
        editor.setThreadsCount(hardware_threads_or_one());
        editor.setRetainDirectories(false);

        ProgressSink sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
        ProgressAdapter progress(std::move(sink), ProgressStage::Normal, cancel_flag);
        progress.attach(editor);

        CompressParams add_as_compress;
        add_as_compress.archive = params.archive;
        add_as_compress.paths = params.paths;
        add_as_compress.preserve_paths = true;

        std::string missing_path;
        if (!add_paths_to_writer(editor, add_as_compress, missing_path, cancel_flag, norm_prefix)) {
            out.error_code = "PATH_NOT_FOUND";
            out.error_msg = "Path not found: " + missing_path;
            return out;
        }

        editor.applyChanges();
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return out;
        }
        progress.flush();

        out.ok = true;
        out.output_size = file_size_or_zero(params.archive);
        return out;
    } catch (const OperationCancelled&) {
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
        return out;
    } catch (const bit7z::BitException& ex) {
        populate_inplace_bit7z_error(ex, password_provided, cancel_flag, out);
        return out;
    } catch (const std::exception& ex) {
        populate_std_exception_error(ex, cancel_flag, out);
        return out;
    }
}

OperationOutcome run_delete(const bit7z::Bit7zLibrary& lib,
                            const DeleteParams& params,
                            const ProgressSink* progress_sink,
                            std::atomic<bool>* cancel_flag) {
    OperationOutcome out;
    if (params.archive.empty() || params.entries.empty()) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid 'delete' parameters";
        return out;
    }

    const bit7z::BitInOutFormat* fmt = resolve_inplace_format(
        lib, params.archive, params.format, params.password, out.error_code, out.error_msg);
    if (!fmt) {
        return out;
    }

    std::error_code ec;
    if (!fs::exists(params.archive, ec)) {
        out.error_code = "PATH_NOT_FOUND";
        out.error_msg = "Archive not found: " + params.archive;
        return out;
    }

    const std::vector<std::string> norm_entries = normalize_entry_targets(params.entries);
    if (norm_entries.empty()) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "No valid entry paths specified for delete";
        return out;
    }

    std::unordered_set<std::string_view> target_set;
    target_set.reserve(norm_entries.size());
    for (const auto& entry : norm_entries) {
        target_set.insert(entry);
    }

    const bool password_provided = !params.password.empty();
    try {
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return out;
        }

        uint32_t total_items = 0;
        std::vector<uint32_t> matched_indices;
        {
            bit7z::BitArchiveReader reader(lib, params.archive, *fmt, params.password);
            const ZipEncodingResolver zip_encoding(reader);
            total_items = reader.itemsCount();
            for (const auto& item : reader) {
                const std::string norm_raw = normalize_archive_path(item.path());
                if (norm_raw.empty()) continue;

                bool matched = match_entry_in_set(norm_raw, target_set);
                if (!matched && zip_encoding.has_remapping()) {
                    const std::string norm_decoded = normalize_archive_path(zip_encoding.decode(item.path()));
                    if (!norm_decoded.empty()) {
                        matched = match_entry_in_set(norm_decoded, target_set);
                    }
                }
                if (matched) {
                    matched_indices.push_back(item.index());
                }
            }
        }

        if (matched_indices.empty()) {
            out.error_code = "PATH_NOT_FOUND";
            out.error_msg = "None of the requested entries were found in the archive";
            return out;
        }

        if (matched_indices.size() >= total_items) {
            std::error_code rem_ec;
            fs::remove(params.archive, rem_ec);
            if (rem_ec) {
                out.error_code = "INTERNAL_ERROR";
                out.error_msg = "Failed to remove empty archive: " + rem_ec.message();
                return out;
            }
            out.ok = true;
            out.archive_deleted = true;
            out.output_size = 0;
            return out;
        }

        bit7z::BitArchiveEditor editor(lib, params.archive, *fmt, params.password);
        editor.setThreadsCount(hardware_threads_or_one());

        for (uint32_t idx : matched_indices) {
            editor.deleteItem(idx, bit7z::DeletePolicy::ItemOnly);
        }

        ProgressSink sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
        ProgressAdapter progress(std::move(sink), ProgressStage::Normal, cancel_flag);
        progress.attach(editor);

        editor.applyChanges();
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return out;
        }
        progress.flush();

        out.ok = true;
        out.archive_deleted = false;
        out.output_size = file_size_or_zero(params.archive);
        return out;
    } catch (const OperationCancelled&) {
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
        return out;
    } catch (const bit7z::BitException& ex) {
        populate_inplace_bit7z_error(ex, password_provided, cancel_flag, out);
        return out;
    } catch (const std::exception& ex) {
        populate_std_exception_error(ex, cancel_flag, out);
        return out;
    }
}

OperationOutcome run_rename(const bit7z::Bit7zLibrary& lib,
                            const RenameParams& params,
                            const ProgressSink* progress_sink,
                            std::atomic<bool>* cancel_flag) {
    OperationOutcome out;
    if (params.archive.empty() || params.old_path.empty() || params.new_path.empty()) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid 'rename' parameters";
        return out;
    }

    std::string old_norm;
    std::string new_norm;
    std::string path_err;
    if (!normalize_strict_archive_path(params.old_path, /*allow_empty=*/false, old_norm, path_err)) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid old_path: " + path_err;
        return out;
    }
    if (!normalize_strict_archive_path(params.new_path, /*allow_empty=*/false, new_norm, path_err)) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid new_path: " + path_err;
        return out;
    }
    if (starts_with(new_norm, old_norm + "/")) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Cannot rename an entry into its own descendant path";
        return out;
    }

    const bit7z::BitInOutFormat* fmt = resolve_inplace_format(
        lib, params.archive, params.format, params.password, out.error_code, out.error_msg);
    if (!fmt) {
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

        std::vector<InplacePathUpdate> renames;
        std::vector<uint32_t> matched_list;
        ScopedTempDir tar_temp_dir;
        {
            bit7z::BitArchiveReader reader(lib, params.archive, *fmt, params.password);
            const ZipEncodingResolver zip_encoding(reader);
            std::unordered_set<uint32_t> matched_indices;
            const std::string old_prefix = old_norm + "/";

            for (const auto& item : reader) {
                const std::string raw_norm = normalize_archive_path(item.path());
                if (raw_norm.empty()) continue;

                const std::string decoded_norm = zip_encoding.has_remapping()
                    ? normalize_archive_path(zip_encoding.decode(item.path()))
                    : raw_norm;

                std::optional<std::string> updated_path;
                if (raw_norm == old_norm) {
                    updated_path = new_norm;
                } else if (starts_with(raw_norm, old_prefix)) {
                    updated_path = new_norm + raw_norm.substr(old_norm.size());
                } else if (zip_encoding.has_remapping() && !decoded_norm.empty()) {
                    if (decoded_norm == old_norm) {
                        updated_path = new_norm;
                    } else if (starts_with(decoded_norm, old_prefix)) {
                        updated_path = new_norm + decoded_norm.substr(old_norm.size());
                    }
                }

                if (updated_path.has_value()) {
                    matched_indices.insert(item.index());
                    matched_list.push_back(item.index());
                    renames.push_back(InplacePathUpdate{
                        item.index(), raw_norm, std::move(*updated_path), item.isDir(), item.isSymLink()});
                }
            }

            if (renames.empty()) {
                out.error_code = "PATH_NOT_FOUND";
                out.error_msg = "Path not found in archive: " + old_norm;
                return out;
            }

            if (old_norm == new_norm) {
                out.ok = true;
                out.archive_deleted = false;
                out.output_size = file_size_or_zero(params.archive);
                return out;
            }

            const std::string new_prefix = new_norm + "/";
            for (const auto& item : reader) {
                if (matched_indices.find(item.index()) != matched_indices.end()) {
                    continue;
                }
                const std::string other_raw = normalize_archive_path(item.path());
                if (other_raw.empty()) continue;
                const std::string other_decoded = zip_encoding.has_remapping()
                    ? normalize_archive_path(zip_encoding.decode(item.path()))
                    : other_raw;

                auto conflicts = [&](const std::string& candidate) -> bool {
                    if (candidate.empty()) return false;
                    return candidate == new_norm ||
                           starts_with(candidate, new_prefix) ||
                           (!item.isDir() && starts_with(new_norm, candidate + "/"));
                };

                if (conflicts(other_raw) || (zip_encoding.has_remapping() && conflicts(other_decoded))) {
                    out.error_code = "CONFLICT";
                    out.error_msg = "Target path already exists in archive: " + new_norm;
                    return out;
                }
            }

            if (*fmt == bit7z::BitFormat::Tar) {
                if (!prepare_tar_inplace_updates(
                        reader, renames, matched_list, tar_temp_dir, cancel_flag, out)) {
                    return out;
                }
            }
        }

        apply_inplace_path_updates(
            lib, params.archive, *fmt, params.password, renames, matched_list,
            tar_temp_dir, progress_sink, cancel_flag, out);
        return out;
    } catch (const OperationCancelled&) {
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
        return out;
    } catch (const bit7z::BitException& ex) {
        populate_inplace_bit7z_error(ex, password_provided, cancel_flag, out);
        return out;
    } catch (const std::exception& ex) {
        populate_std_exception_error(ex, cancel_flag, out);
        return out;
    }
}

OperationOutcome run_move(const bit7z::Bit7zLibrary& lib,
                          const MoveParams& params,
                          const ProgressSink* progress_sink,
                          std::atomic<bool>* cancel_flag) {
    OperationOutcome out;
    if (params.archive.empty() || params.entries.empty()) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid 'move' parameters";
        return out;
    }

    std::string target_norm;
    std::string path_err;
    if (!normalize_strict_archive_path(params.target_dir, /*allow_empty=*/true, target_norm, path_err)) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid target_dir: " + path_err;
        return out;
    }

    std::vector<std::string> raw_norm_entries;
    raw_norm_entries.reserve(params.entries.size());
    for (const auto& raw_entry : params.entries) {
        std::string norm;
        if (!normalize_strict_archive_path(raw_entry, /*allow_empty=*/false, norm, path_err)) {
            out.error_code = "INVALID_PARAMS";
            out.error_msg = "Invalid entry path: " + path_err;
            return out;
        }
        raw_norm_entries.push_back(std::move(norm));
    }

    // Sort shortest-first and deduplicate / drop redundant descendants of already-moved folders.
    std::sort(raw_norm_entries.begin(), raw_norm_entries.end(),
              [](const std::string& a, const std::string& b) {
                  return a.size() < b.size() || (a.size() == b.size() && a < b);
              });
    std::vector<std::string> norm_entries;
    norm_entries.reserve(raw_norm_entries.size());
    for (const auto& cand : raw_norm_entries) {
        bool covered = false;
        for (const auto& prev : norm_entries) {
            if (cand == prev || starts_with(cand, prev + "/")) {
                covered = true;
                break;
            }
        }
        if (!covered) {
            norm_entries.push_back(cand);
        }
    }

    struct MoveSpec {
        std::string entry_norm;
        std::string entry_prefix;
        std::string dest_norm;
        std::string dest_prefix;
        bool matched = false;
    };
    std::vector<MoveSpec> specs;
    specs.reserve(norm_entries.size());
    std::unordered_set<std::string> dest_set;

    for (const auto& entry_norm : norm_entries) {
        if (target_norm == entry_norm || starts_with(target_norm, entry_norm + "/")) {
            out.error_code = "INVALID_PARAMS";
            out.error_msg = "Cannot move an entry into itself or its own descendant path: " + entry_norm;
            return out;
        }
        const size_t slash = entry_norm.find_last_of('/');
        const std::string leaf = (slash == std::string::npos) ? entry_norm : entry_norm.substr(slash + 1);
        const std::string dest_norm = target_norm.empty() ? leaf : (target_norm + "/" + leaf);
        if (!dest_set.insert(dest_norm).second) {
            out.error_code = "CONFLICT";
            out.error_msg = "Multiple entries map to the same destination path: " + dest_norm;
            return out;
        }
        specs.push_back(MoveSpec{
            entry_norm, entry_norm + "/", dest_norm, dest_norm + "/", false});
    }

    const bit7z::BitInOutFormat* fmt = resolve_inplace_format(
        lib, params.archive, params.format, params.password, out.error_code, out.error_msg);
    if (!fmt) {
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

        std::vector<InplacePathUpdate> updates;
        std::vector<uint32_t> matched_list;
        ScopedTempDir tar_temp_dir;
        {
            bit7z::BitArchiveReader reader(lib, params.archive, *fmt, params.password);
            const ZipEncodingResolver zip_encoding(reader);
            std::unordered_set<uint32_t> matched_indices;

            for (const auto& item : reader) {
                const std::string raw_norm = normalize_archive_path(item.path());
                if (raw_norm.empty()) continue;

                const std::string decoded_norm = zip_encoding.has_remapping()
                    ? normalize_archive_path(zip_encoding.decode(item.path()))
                    : raw_norm;

                std::optional<std::string> updated_path;
                for (auto& spec : specs) {
                    if (raw_norm == spec.entry_norm) {
                        spec.matched = true;
                        updated_path = spec.dest_norm;
                        break;
                    }
                    if (starts_with(raw_norm, spec.entry_prefix)) {
                        spec.matched = true;
                        updated_path = spec.dest_norm + raw_norm.substr(spec.entry_norm.size());
                        break;
                    }
                    if (zip_encoding.has_remapping() && !decoded_norm.empty()) {
                        if (decoded_norm == spec.entry_norm) {
                            spec.matched = true;
                            updated_path = spec.dest_norm;
                            break;
                        }
                        if (starts_with(decoded_norm, spec.entry_prefix)) {
                            spec.matched = true;
                            updated_path = spec.dest_norm + decoded_norm.substr(spec.entry_norm.size());
                            break;
                        }
                    }
                }

                if (updated_path.has_value()) {
                    matched_indices.insert(item.index());
                    matched_list.push_back(item.index());
                    updates.push_back(InplacePathUpdate{
                        item.index(), raw_norm, std::move(*updated_path), item.isDir(), item.isSymLink()});
                }
            }

            if (updates.empty()) {
                out.error_code = "PATH_NOT_FOUND";
                out.error_msg = "None of the requested entries were found in the archive";
                return out;
            }
            for (const auto& spec : specs) {
                if (!spec.matched) {
                    out.error_code = "PATH_NOT_FOUND";
                    out.error_msg = "Path not found in archive: " + spec.entry_norm;
                    return out;
                }
            }

            bool any_changed = false;
            for (const auto& u : updates) {
                if (u.orig_norm != u.new_norm) {
                    any_changed = true;
                    break;
                }
            }
            if (!any_changed) {
                out.ok = true;
                out.archive_deleted = false;
                out.output_size = file_size_or_zero(params.archive);
                return out;
            }

            for (const auto& item : reader) {
                if (matched_indices.find(item.index()) != matched_indices.end()) {
                    continue;
                }
                const std::string other_raw = normalize_archive_path(item.path());
                if (other_raw.empty()) continue;
                const std::string other_decoded = zip_encoding.has_remapping()
                    ? normalize_archive_path(zip_encoding.decode(item.path()))
                    : other_raw;

                auto conflicts_with = [&](const std::string& candidate) -> bool {
                    if (candidate.empty()) return false;
                    for (const auto& spec : specs) {
                        if (spec.entry_norm == spec.dest_norm) {
                            continue;
                        }
                        if (candidate == spec.dest_norm ||
                            starts_with(candidate, spec.dest_prefix) ||
                            (!item.isDir() && starts_with(spec.dest_norm, candidate + "/"))) {
                            return true;
                        }
                    }
                    return false;
                };

                if (conflicts_with(other_raw) || (zip_encoding.has_remapping() && conflicts_with(other_decoded))) {
                    out.error_code = "CONFLICT";
                    out.error_msg = "Destination path already exists in archive";
                    return out;
                }
            }

            if (*fmt == bit7z::BitFormat::Tar) {
                if (!prepare_tar_inplace_updates(
                        reader, updates, matched_list, tar_temp_dir, cancel_flag, out)) {
                    return out;
                }
            }
        }

        apply_inplace_path_updates(
            lib, params.archive, *fmt, params.password, updates, matched_list,
            tar_temp_dir, progress_sink, cancel_flag, out);
        return out;
    } catch (const OperationCancelled&) {
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
        return out;
    } catch (const bit7z::BitException& ex) {
        populate_inplace_bit7z_error(ex, password_provided, cancel_flag, out);
        return out;
    } catch (const std::exception& ex) {
        populate_std_exception_error(ex, cancel_flag, out);
        return out;
    }
}

void CommandHandler::handle_add(const Request& req) {
    auto params = req.as_add();
    if (!params) {
        make_error(req.id, "Invalid 'add' parameters", "INVALID_PARAMS").write(std::cout);
        return;
    }

    const ProgressSink sink = make_jsonl_progress_sink(req.id);
    const OperationOutcome out = run_add(lib_, *params, &sink, nullptr);
    if (!out.ok) {
        make_error(req.id, out.error_msg, out.error_code).write(std::cout);
        return;
    }

    nlohmann::json result;
    result["archive"] = params->archive;
    result["paths_count"] = params->paths.size();
    result["output_size"] = out.output_size;
    make_result(req.id, std::move(result)).write(std::cout);
}

void CommandHandler::handle_delete(const Request& req) {
    auto params = req.as_delete();
    if (!params) {
        make_error(req.id, "Invalid 'delete' parameters", "INVALID_PARAMS").write(std::cout);
        return;
    }

    const ProgressSink sink = make_jsonl_progress_sink(req.id);
    const OperationOutcome out = run_delete(lib_, *params, &sink, nullptr);
    if (!out.ok) {
        make_error(req.id, out.error_msg, out.error_code).write(std::cout);
        return;
    }

    nlohmann::json result;
    result["archive"] = params->archive;
    result["archive_deleted"] = out.archive_deleted;
    result["output_size"] = out.output_size;
    make_result(req.id, std::move(result)).write(std::cout);
}

void CommandHandler::handle_rename(const Request& req) {
    auto params = req.as_rename();
    if (!params) {
        make_error(req.id, "Invalid 'rename' parameters", "INVALID_PARAMS").write(std::cout);
        return;
    }

    const ProgressSink sink = make_jsonl_progress_sink(req.id);
    const OperationOutcome out = run_rename(lib_, *params, &sink, nullptr);
    if (!out.ok) {
        make_error(req.id, out.error_msg, out.error_code).write(std::cout);
        return;
    }

    nlohmann::json result;
    result["archive"] = params->archive;
    result["old_path"] = params->old_path;
    result["new_path"] = params->new_path;
    result["output_size"] = out.output_size;
    make_result(req.id, std::move(result)).write(std::cout);
}

void CommandHandler::handle_move(const Request& req) {
    auto params = req.as_move();
    if (!params) {
        make_error(req.id, "Invalid 'move' parameters", "INVALID_PARAMS").write(std::cout);
        return;
    }

    const ProgressSink sink = make_jsonl_progress_sink(req.id);
    const OperationOutcome out = run_move(lib_, *params, &sink, nullptr);
    if (!out.ok) {
        make_error(req.id, out.error_msg, out.error_code).write(std::cout);
        return;
    }

    nlohmann::json result;
    result["archive"] = params->archive;
    result["target_dir"] = params->target_dir;
    result["output_size"] = out.output_size;
    make_result(req.id, std::move(result)).write(std::cout);
}

} // namespace bento7z

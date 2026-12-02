#include "bento7z/commands.hpp"
#include "bento7z/progress.hpp"
#include "command_helpers.hpp"
#include "compound_tar.hpp"
#include "format_utils.hpp"

#include <bit7z/bitarchivereader.hpp>
#include <bit7z/bitarchivewriter.hpp>
#include <bit7z/bitexception.hpp>
#include <bit7z/bitformat.hpp>

#include <atomic>
#include <filesystem>
#include <iostream>
#include <string>
#include <system_error>
#include <utility>

namespace bento7z {

namespace fs = std::filesystem;

OperationOutcome run_compress(const bit7z::Bit7zLibrary& lib,
                              const CompressParams& params,
                              const ProgressSink* progress_sink,
                              std::atomic<bool>* cancel_flag) {
    OperationOutcome out;
    if (params.archive.empty()) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid 'compress' parameters";
        return out;
    }
    if (params.paths.empty()) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid 'compress' parameters: 'paths' must not be empty";
        return out;
    }

    std::string fmt_lower = to_lower_ascii(params.format);
    if (fmt_lower.empty() || fmt_lower == "auto") {
        fmt_lower = infer_compress_format_from_path(params.archive);
    }

    const CompoundTarType compound = compound_from_format_name(fmt_lower);
    if (compound == CompoundTarType::TarZst) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Creating Zstandard compound archives (.tar.zst) is not supported yet";
        return out;
    }
    const bit7z::BitInOutFormat* fmt = (compound == CompoundTarType::None)
        ? resolve_out_format(fmt_lower)
        : nullptr;
    if (compound == CompoundTarType::None && !fmt) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Unsupported compression format: " + params.format;
        return out;
    }

    if (params.volume_size_bytes > 0 && fmt_lower != "7z" && fmt_lower != "zip") {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Multi-volume splitting is only supported for 7z and zip archives";
        return out;
    }

    if (!params.password.empty() && !format_supports_password(fmt_lower)) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Password encryption is not supported for format '" + fmt_lower +
                        "' (supported formats: 7z, zip)";
        return out;
    }

    try {
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return out;
        }

        if (params.volume_size_bytes > 0) {
            cleanup_split_volumes(params.archive);
        }

        std::string missing_path;
        if (compound != CompoundTarType::None) {
            if (!compress_compound_tar(lib, compound, params, progress_sink, cancel_flag, missing_path)) {
                out.error_code = "PATH_NOT_FOUND";
                out.error_msg = "Path not found: " + missing_path;
                return out;
            }
        } else {
            bit7z::BitArchiveWriter writer(lib, *fmt);
            writer.setThreadsCount(hardware_threads_or_one());
            writer.setCompressionLevel(resolve_level(params.level));
            writer.setRetainDirectories(false);
            writer.setStoreSymbolicLinks(!params.follow_symlinks);

            if (params.volume_size_bytes > 0) {
                writer.setVolumeSize(params.volume_size_bytes);
            }

            configure_writer_encryption(
                writer, *fmt, params.password, params.encrypt_headers, params.encryption_method);

            ProgressSink sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
            ProgressAdapter progress(std::move(sink), ProgressStage::Normal, cancel_flag);
            progress.attach(writer);

            if (!add_paths_to_writer(writer, params, missing_path, cancel_flag)) {
                if (params.volume_size_bytes > 0) cleanup_split_volumes(params.archive);
                out.error_code = "PATH_NOT_FOUND";
                out.error_msg = "Path not found: " + missing_path;
                return out;
            }
            writer.compressTo(params.archive);
            if (is_cancelled(cancel_flag)) {
                if (params.volume_size_bytes > 0) cleanup_split_volumes(params.archive);
                out.error_code = "CANCELLED";
                out.error_msg = "Operation cancelled";
                return out;
            }
            progress.flush();
        }

        out.ok = true;
        out.output_size = (params.volume_size_bytes > 0)
            ? sum_split_volume_sizes(params.archive)
            : file_size_or_zero(params.archive);
        return out;
    } catch (const OperationCancelled&) {
        if (params.volume_size_bytes > 0) cleanup_split_volumes(params.archive);
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
        return out;
    } catch (const bit7z::BitException& ex) {
        if (params.volume_size_bytes > 0) cleanup_split_volumes(params.archive);
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
        } else {
            out.error_code = "BIT7Z_ERROR";
            out.error_msg = ex.what();
        }
        return out;
    } catch (const std::exception& ex) {
        if (params.volume_size_bytes > 0) cleanup_split_volumes(params.archive);
        populate_std_exception_error(ex, cancel_flag, out);
        return out;
    }
}

OperationOutcome run_update_password(const bit7z::Bit7zLibrary& lib,
                                     const UpdatePasswordParams& params,
                                     const ProgressSink* progress_sink,
                                     std::atomic<bool>* cancel_flag) {
    OperationOutcome out;
    if (params.archive.empty()) {
        out.error_code = "INVALID_PARAMS";
        out.error_msg = "Invalid 'update_password' parameters";
        return out;
    }

    if (detect_split_volume_info(params.archive).is_split) {
        out.error_code = "UNSUPPORTED_INPLACE";
        out.error_msg = "Cannot update password on a multi-volume archive";
        return out;
    }

    const bit7z::BitInOutFormat* fmt = resolve_inplace_format(
        lib, params.archive, params.format, params.old_password, out.error_code, out.error_msg);
    if (!fmt) {
        return out;
    }
    if (*fmt != bit7z::BitFormat::Zip && *fmt != bit7z::BitFormat::SevenZip) {
        out.error_code = "UNSUPPORTED_INPLACE";
        out.error_msg = "Password updates are only supported for zip and 7z archives";
        return out;
    }

    std::error_code ec;
    if (!fs::exists(params.archive, ec)) {
        out.error_code = "PATH_NOT_FOUND";
        out.error_msg = "Archive not found: " + params.archive;
        return out;
    }

    struct ScopedTempArchive {
        fs::path path;
        bool keep = false;
        ~ScopedTempArchive() {
            if (!keep && !path.empty()) {
                std::error_code rem_ec;
                fs::remove(path, rem_ec);
            }
        }
    };

    static std::atomic<uint64_t> tmp_seq{0};
    const auto seq = tmp_seq.fetch_add(1, std::memory_order_relaxed);
    const fs::path archive_fs(params.archive);
    const fs::path tmp_path = archive_fs.parent_path().empty()
        ? fs::path(params.archive + ".bento7z_tmp_" + std::to_string(seq))
        : (archive_fs.parent_path() /
           (archive_fs.filename().string() + ".bento7z_tmp_" + std::to_string(seq)));
    ScopedTempArchive tmp_guard{tmp_path, false};
    ScopedTempDir temp_dir;

    const bool old_password_provided = !params.old_password.empty();
    try {
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return out;
        }

        {
            bit7z::BitArchiveReader reader(lib, params.archive, *fmt, params.old_password);
            ExtractParams ext;
            ext.archive = params.archive;
            ext.output = temp_dir.string();
            ext.password = params.old_password;
            ext.format = params.format;
            if (reader.itemsCount() > 0) {
                std::string err_msg;
                std::string err_code = "BIT7Z_ERROR";
                if (!extract_from_reader(
                        reader, ext, progress_sink, cancel_flag, err_msg, err_code, ProgressStage::Normal)) {
                    out.error_code = err_code;
                    out.error_msg = err_msg;
                    return out;
                }
            }
        }

        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return out;
        }

        bit7z::BitArchiveWriter writer(lib, *fmt);
        writer.setThreadsCount(hardware_threads_or_one());
        writer.setCompressionLevel(bit7z::BitCompressionLevel::Normal);
        writer.setRetainDirectories(false);
        writer.setStoreSymbolicLinks(true);

        configure_writer_encryption(
            writer, *fmt, params.new_password, params.encrypt_headers, params.encryption_method);

        CompressParams repack;
        repack.archive = tmp_path.string();
        repack.preserve_paths = true;
        repack.follow_symlinks = false;
        for (const auto& entry : fs::directory_iterator(temp_dir.path(), ec)) {
            repack.paths.push_back(entry.path().string());
        }
        if (ec) {
            out.error_code = "INTERNAL_ERROR";
            out.error_msg = "Failed to enumerate extracted entries: " + ec.message();
            return out;
        }

        ProgressSink sink = (progress_sink != nullptr) ? *progress_sink : ProgressSink{};
        ProgressAdapter progress(std::move(sink), ProgressStage::Normal, cancel_flag);
        progress.attach(writer);

        std::string missing_path;
        if (!repack.paths.empty() && !add_paths_to_writer(writer, repack, missing_path, cancel_flag)) {
            out.error_code = "INTERNAL_ERROR";
            out.error_msg = "Missing extracted temp path: " + missing_path;
            return out;
        }

        writer.compressTo(tmp_path.string());
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
            return out;
        }
        progress.flush();

        std::error_code ren_ec;
        fs::rename(tmp_path, archive_fs, ren_ec);
        if (ren_ec) {
            out.error_code = "INTERNAL_ERROR";
            out.error_msg = "Failed to replace archive atomically: " + ren_ec.message();
            return out;
        }
        tmp_guard.keep = true;

        out.ok = true;
        out.archive_deleted = false;
        out.output_size = file_size_or_zero(params.archive);
        return out;
    } catch (const OperationCancelled&) {
        out.error_code = "CANCELLED";
        out.error_msg = "Operation cancelled";
        return out;
    } catch (const bit7z::BitException& ex) {
        if (is_cancelled(cancel_flag)) {
            out.error_code = "CANCELLED";
            out.error_msg = "Operation cancelled";
        } else {
            out.error_code = classify_bit7z_error(ex, old_password_provided);
            out.error_msg = ex.what();
        }
        return out;
    } catch (const std::exception& ex) {
        populate_std_exception_error(ex, cancel_flag, out);
        return out;
    }
}

void CommandHandler::handle_compress(const Request& req) {
    auto params = req.as_compress();
    if (!params) {
        make_error(req.id, "Invalid 'compress' parameters", "INVALID_PARAMS").write(std::cout);
        return;
    }

    const ProgressSink sink = make_jsonl_progress_sink(req.id);
    const OperationOutcome out = run_compress(lib_, *params, &sink, nullptr);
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

void CommandHandler::handle_update_password(const Request& req) {
    auto params = req.as_update_password();
    if (!params) {
        make_error(req.id, "Invalid 'update_password' parameters", "INVALID_PARAMS").write(std::cout);
        return;
    }

    const ProgressSink sink = make_jsonl_progress_sink(req.id);
    const OperationOutcome out = run_update_password(lib_, *params, &sink, nullptr);
    if (!out.ok) {
        make_error(req.id, out.error_msg, out.error_code).write(std::cout);
        return;
    }

    nlohmann::json result;
    result["archive"] = params->archive;
    result["output_size"] = out.output_size;
    make_result(req.id, std::move(result)).write(std::cout);
}

} // namespace bento7z

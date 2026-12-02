#pragma once

#include "bento7z/commands.hpp"
#include "bento7z/progress.hpp"

#include <atomic>
#include <cstdint>
#include <exception>
#include <filesystem>
#include <string>
#include <string_view>
#include <unordered_set>
#include <utility>
#include <vector>

namespace bit7z {
class Bit7zLibrary;
class BitArchiveReader;
class BitArchiveWriter;
class BitException;
class BitInOutFormat;
}

namespace bento7z {

class ScopedTempDir;
class ZipEncodingResolver;

struct InplacePathUpdate {
    uint32_t index = 0;
    std::string orig_norm;
    std::string new_norm;
    bool is_dir = false;
    bool is_symlink = false;
};

bool is_inplace_unsupported_error(const bit7z::BitException& ex);

uint64_t file_size_or_zero(const std::string& path);

void cleanup_split_volumes(const std::string& base_archive_path);
uint64_t sum_split_volume_sizes(const std::string& base_archive_path);

std::string decoded_item_name(const ZipEncodingResolver& resolver,
                              const std::string& decoded_path,
                              const std::string& raw_name);

bool rename_extracted_zip_paths(
    const std::filesystem::path& output_dir,
    const std::vector<std::pair<std::string, std::string>>& remaps,
    const std::vector<std::pair<std::string, std::string>>& dir_remaps,
    std::string& error_msg);

std::vector<std::string> normalize_entry_targets(const std::vector<std::string>& raw_entries);

bool match_entry_in_set(std::string_view norm_item,
                        const std::unordered_set<std::string_view>& target_set);

void configure_writer_encryption(bit7z::BitArchiveWriter& writer,
                                 const bit7z::BitInOutFormat& fmt,
                                 const std::string& password,
                                 bool encrypt_headers,
                                 const std::string& encryption_method);

void populate_inplace_bit7z_error(const bit7z::BitException& ex,
                                  bool password_provided,
                                  std::atomic<bool>* cancel_flag,
                                  OperationOutcome& out);

void populate_std_exception_error(const std::exception& ex,
                                  std::atomic<bool>* cancel_flag,
                                  OperationOutcome& out);

bool prepare_tar_inplace_updates(bit7z::BitArchiveReader& reader,
                                 const std::vector<InplacePathUpdate>& updates,
                                 const std::vector<uint32_t>& matched_list,
                                 ScopedTempDir& tar_temp_dir,
                                 std::atomic<bool>* cancel_flag,
                                 OperationOutcome& out);

bool apply_inplace_path_updates(const bit7z::Bit7zLibrary& lib,
                                const std::string& archive,
                                const bit7z::BitInOutFormat& fmt,
                                const std::string& password,
                                const std::vector<InplacePathUpdate>& updates,
                                const std::vector<uint32_t>& matched_list,
                                const ScopedTempDir& tar_temp_dir,
                                const ProgressSink* progress_sink,
                                std::atomic<bool>* cancel_flag,
                                OperationOutcome& out);

} // namespace bento7z

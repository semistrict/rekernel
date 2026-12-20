// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// In-sandbox wasm2c transpiler running INSIDE a sealed rekernel unikernel
// (Wasm SFI + Seatbelt / seccomp-bpf + --no-net + zero host FS access).
// Reads untrusted .wasm bytes from /dev/wda (RKBLD001), validates and
// transpiles via wabt wasm2c entirely in memory, enforces the narrow guest
// ABI import allowlist (env.memory + env.kw_uk_* or wasi_snapshot_preview1.*),
// and writes RKOUT001 (dyn.h + dyn.c) back to /dev/wda.

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <errno.h>
#include <fcntl.h>
#include <string>
#include <string_view>
#include <unistd.h>
#include <vector>

#include "wabt/apply-names.h"
#include "wabt/binary-reader-ir.h"
#include "wabt/binary-reader.h"
#include "wabt/c-writer.h"
#include "wabt/error-formatter.h"
#include "wabt/feature.h"
#include "wabt/generate-names.h"
#include "wabt/ir.h"
#include "wabt/result.h"
#include "wabt/stream.h"
#include "wabt/validator.h"

#include "dyn_exec_wire.h"

extern "C" {
int rk_a64_elf_to_wasm64(const uint8_t* elf_ptr, size_t elf_len,
                         uint8_t** out_ptr, size_t* out_len);
void rk_a64_free_buf(void* ptr);
}

using namespace wabt;

namespace {

bool read_all_at(int fd, uint64_t off, void* buf, size_t len) {
  uint8_t* p = static_cast<uint8_t*>(buf);
  size_t done = 0;
  while (done < len) {
    ssize_t n = pread(fd, p + done, len - done, static_cast<off_t>(off + done));
    if (n < 0) {
      if (errno == EINTR) continue;
      return false;
    }
    if (n == 0) return false;
    done += static_cast<size_t>(n);
  }
  return true;
}

bool write_all_at(int fd, uint64_t off, const void* buf, size_t len) {
  const uint8_t* p = static_cast<const uint8_t*>(buf);
  size_t done = 0;
  while (done < len) {
    ssize_t n = pwrite(fd, p + done, len - done, static_cast<off_t>(off + done));
    if (n < 0) {
      if (errno == EINTR) continue;
      return false;
    }
    if (n == 0) return false;
    done += static_cast<size_t>(n);
  }
  return true;
}

bool is_allowed_env_import(std::string_view name, bool allow_a64_step) {
  if (name.size() > 7 && name.size() <= 48 && name.substr(0, 7) == "kw_sys_") {
    for (size_t i = 7; i < name.size(); ++i) {
      char ch = name[i];
      bool ok = (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_';
      if (!ok) return false;
    }
    return true;
  }
  static constexpr std::string_view kAllowed[] = {
      "memory",
      "kw_uk_syscall",
      "kw_uk_tls_get",
      "kw_uk_tls_set",
      "kw_uk_poll",
      "kw_uk_unmap_exit",
      "kw_uk_clone",
  };
  for (std::string_view a : kAllowed) {
    if (name == a) return true;
  }
  if (allow_a64_step && name == "kw_a64_step") return true;
  return false;
}

bool is_allowed_wasi_import(std::string_view name) {
  static constexpr std::string_view kAllowed[] = {
      "args_sizes_get",      "args_get",
      "environ_sizes_get",   "environ_get",
      "clock_res_get",       "clock_time_get",
      "fd_advise",           "fd_allocate",
      "fd_close",            "fd_datasync",
      "fd_fdstat_get",       "fd_fdstat_set_flags",
      "fd_fdstat_set_rights",
      "fd_filestat_get",     "fd_filestat_set_size",
      "fd_filestat_set_times","fd_pread",
      "fd_prestat_get",      "fd_prestat_dir_name",
      "fd_pwrite",           "fd_read",
      "fd_readdir",          "fd_renumber",
      "fd_seek",
      "fd_sync",             "fd_tell",
      "fd_write",            "path_create_directory",
      "path_filestat_get",   "path_filestat_set_times",
      "path_link",           "path_open",
      "path_readlink",       "path_remove_directory",
      "path_rename",         "path_symlink",
      "path_unlink_file",    "poll_oneoff",
      "proc_exit",           "proc_raise",
      "random_get",          "sched_yield",
      "sock_accept",         "sock_recv",
      "sock_send",           "sock_shutdown",
  };
  for (std::string_view a : kAllowed) {
    if (name == a) return true;
  }
  return false;
}

bool write_error_out(int fd, uint32_t out_off, uint32_t out_cap, int32_t status,
                     std::string_view msg) {
  struct rk_builder_out_hdr out;
  memset(&out, 0, sizeof(out));
  memcpy(out.magic, RK_BUILDER_OUT_MAGIC, 8);
  out.status = status;
  out.kind = RK_BUILDER_OUT_KIND_C;
  size_t max_err = (out_cap > sizeof(out)) ? (out_cap - sizeof(out)) : 0;
  if (msg.size() > max_err) msg = msg.substr(0, max_err);
  out.err_len = static_cast<uint32_t>(msg.size());
  if (!write_all_at(fd, out_off, &out, sizeof(out))) return false;
  if (out.err_len > 0 &&
      !write_all_at(fd, out_off + sizeof(out), msg.data(), out.err_len)) {
    return false;
  }
  fsync(fd);
  return true;
}

class PwriteStream : public Stream {
 public:
  PwriteStream(int fd, uint64_t base_off, uint64_t max_bytes)
      : fd_(fd), base_off_(base_off), max_bytes_(max_bytes) {
    buf_.reserve(kBufSize);
  }
  size_t total_written() const { return max_off_; }
  void Flush() override {
    if (buf_.empty()) return;
    if (!write_all_at(fd_, base_off_ + buf_off_, buf_.data(), buf_.size())) {
      overflow_ = true;
    }
    buf_.clear();
  }
  bool ok() const { return !overflow_; }

 protected:
  Result WriteDataImpl(size_t offset, ByteSpan data) override {
    if (overflow_) return Result::Error;
    if (offset > max_bytes_ || data.size() > max_bytes_ - offset) {
      overflow_ = true;
      return Result::Error;
    }
    if (offset + data.size() > max_off_) max_off_ = offset + data.size();
    if (!buf_.empty() && offset == buf_off_ + buf_.size() &&
        buf_.size() + data.size() <= kBufSize) {
      buf_.insert(buf_.end(), data.begin(), data.end());
      return Result::Ok;
    }
    Flush();
    if (overflow_) return Result::Error;
    if (data.size() <= kBufSize) {
      buf_off_ = offset;
      buf_.assign(data.begin(), data.end());
      return Result::Ok;
    }
    if (!write_all_at(fd_, base_off_ + offset, data.data(), data.size())) {
      overflow_ = true;
      return Result::Error;
    }
    return Result::Ok;
  }

  Result MoveDataImpl(size_t dst_offset, size_t src_offset, size_t size) override {
    Flush();
    if (overflow_) return Result::Error;
    if (dst_offset > max_bytes_ || size > max_bytes_ - dst_offset ||
        src_offset > max_bytes_ || size > max_bytes_ - src_offset) {
      overflow_ = true;
      return Result::Error;
    }
    std::vector<uint8_t> tmp(size);
    if (!read_all_at(fd_, base_off_ + src_offset, tmp.data(), size)) return Result::Error;
    if (!write_all_at(fd_, base_off_ + dst_offset, tmp.data(), size)) return Result::Error;
    if (dst_offset + size > max_off_) max_off_ = dst_offset + size;
    return Result::Ok;
  }

  Result TruncateImpl(size_t size) override {
    Flush();
    if (size < max_off_) max_off_ = size;
    return Result::Ok;
  }

 private:
  static constexpr size_t kBufSize = 256 * 1024;
  int fd_;
  uint64_t base_off_;
  uint64_t max_bytes_;
  size_t max_off_ = 0;
  size_t buf_off_ = 0;
  std::vector<uint8_t> buf_;
  bool overflow_ = false;
};

}  // namespace

int main(int argc, char** argv) {
  const char* dev_path = (argc > 1 && argv[1] && argv[1][0]) ? argv[1] : "/dev/wda";
  int fd = open(dev_path, O_RDWR);
  if (fd < 0) {
    fprintf(stderr, "rekernel-wasm-builder: open(%s) failed: %d\n", dev_path, errno);
    return 1;
  }

  struct rk_builder_in_hdr in_hdr;
  memset(&in_hdr, 0, sizeof(in_hdr));
  if (!read_all_at(fd, 0, &in_hdr, sizeof(in_hdr))) {
    close(fd);
    return 2;
  }
  if (memcmp(in_hdr.magic, RK_BUILDER_IN_MAGIC, 8) != 0) {
    close(fd);
    return 3;
  }
  if (in_hdr.wasm_len < 8 || in_hdr.wasm_len > RK_DYN_MAX_WASM_BYTES) {
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -EINVAL, "invalid wasm length");
    close(fd);
    return 0;
  }
  if (in_hdr.out_off < RK_BUILDER_IN_DATA_OFF + in_hdr.wasm_len ||
      in_hdr.out_cap < sizeof(struct rk_builder_out_hdr)) {
    close(fd);
    return 4;
  }

  std::vector<uint8_t> wasm_bytes(in_hdr.wasm_len);
  if (!read_all_at(fd, RK_BUILDER_IN_DATA_OFF, wasm_bytes.data(), wasm_bytes.size())) {
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -EIO, "failed to read wasm bytes");
    close(fd);
    return 0;
  }

  // Opt-in flat-memory AOT lifting of static aarch64 ELF binaries inside the sealed builder!
  bool is_lifted_arm64 = false;
  if (wasm_bytes.size() >= 64 && memcmp(wasm_bytes.data(), "\x7f" "ELF", 4) == 0) {
    if ((in_hdr.flags & RK_BUILDER_F_ALLOW_ARM64) == 0) {
      write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -EACCES,
                      "arm64 ELF execution disabled (pass --enable-arm64-exec)");
      close(fd);
      return 0;
    }
    uint8_t* lifted_ptr = nullptr;
    size_t lifted_len = 0;
    int lrc = rk_a64_elf_to_wasm64(wasm_bytes.data(), wasm_bytes.size(),
                                   &lifted_ptr, &lifted_len);
    if (lrc != 0 || !lifted_ptr || lifted_len < 8) {
      if (lifted_ptr) rk_a64_free_buf(lifted_ptr);
      write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, lrc < 0 ? lrc : -ENOEXEC,
                      "a64 ELF lifting failed");
      close(fd);
      return 0;
    }
    wasm_bytes.assign(lifted_ptr, lifted_ptr + lifted_len);
    rk_a64_free_buf(lifted_ptr);
    is_lifted_arm64 = true;
  }

  WriteCOptions write_opts;
  write_opts.module_name = "dyn";
  write_opts.features.enable_memory64();
  write_opts.features.enable_threads();
  write_opts.features.enable_simd();
  write_opts.features.enable_tail_call();
  write_opts.features.enable_extended_const();
  write_opts.features.enable_exceptions();
  write_opts.features.enable_multi_memory();

  Errors errors;
  Module module;
  ReadBinaryOptions read_opts(write_opts.features, nullptr, /*read_debug_names=*/false,
                              /*stop_on_first_error=*/true,
                              /*fail_on_custom_section_error=*/true);

  if (Failed(ReadBinaryIr("in.wasm", wasm_bytes, read_opts, &errors, &module))) {
    std::string msg = FormatErrorsToString(errors, Location::Type::Binary);
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -ENOEXEC,
                    msg.empty() ? "wasm parse failed" : msg);
    close(fd);
    return 0;
  }
  wasm_bytes.clear();
  wasm_bytes.shrink_to_fit();

  if (Failed(ValidateModule(&module, &errors, write_opts.features))) {
    std::string msg = FormatErrorsToString(errors, Location::Type::Binary);
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -ENOEXEC,
                    msg.empty() ? "wasm validation failed" : msg);
    close(fd);
    return 0;
  }

  // Enforce narrow guest ABI import allowlist inside the sandbox BEFORE transpiling!
  bool saw_wasi = false;
  for (const Import* imp : module.imports) {
    if (imp->module_name == "env") {
      if (!is_allowed_env_import(imp->field_name, is_lifted_arm64)) {
        std::string msg = "disallowed env import: " + imp->field_name;
        write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -EACCES, msg);
        close(fd);
        return 0;
      }
    } else if (imp->module_name == "wasi_snapshot_preview1") {
      saw_wasi = true;
      if (!is_allowed_wasi_import(imp->field_name)) {
        std::string msg = "disallowed wasi import: " + imp->field_name;
        write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -EACCES, msg);
        close(fd);
        return 0;
      }
    } else {
      std::string msg = "disallowed import module: " + imp->module_name;
      write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -EACCES, msg);
      close(fd);
      return 0;
    }
  }

  if (Failed(GenerateNames(&module))) {
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -EINVAL, "GenerateNames failed");
    close(fd);
    return 0;
  }
  (void)ApplyNames(&module);

  static constexpr uint64_t kHdrReserve = 65536;
  if (in_hdr.out_cap <= sizeof(struct rk_builder_out_hdr) + kHdrReserve) {
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -ENOSPC, "builder output cap too small");
    close(fd);
    return 0;
  }
  const uint64_t c_stage_off = static_cast<uint64_t>(in_hdr.out_off) +
                               sizeof(struct rk_builder_out_hdr) + kHdrReserve;
  const uint64_t c_max_bytes = static_cast<uint64_t>(in_hdr.out_cap) -
                               sizeof(struct rk_builder_out_hdr) - kHdrReserve;

  MemoryStream h_stream;
  PwriteStream c_stream(fd, c_stage_off, c_max_bytes);
  std::vector<Stream*> c_streams = {&c_stream};
  if (Failed(WriteC(std::move(c_streams), &h_stream, &c_stream, "dyn.h", "", &module,
                    write_opts))) {
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -EINVAL, "wasm2c WriteC failed");
    close(fd);
    return 0;
  }
  c_stream.Flush();
  if (!c_stream.ok()) {
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -ENOSPC, "generated C exceeds builder buffer");
    close(fd);
    return 0;
  }

  const auto& h_buf = h_stream.output_buffer().data;
  const size_t code_len = c_stream.total_written();
  if (h_buf.size() > kHdrReserve ||
      sizeof(struct rk_builder_out_hdr) + h_buf.size() + code_len > in_hdr.out_cap) {
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -ENOSPC, "generated header/C exceeds builder buffer");
    close(fd);
    return 0;
  }

  // Shift staged C down to sit immediately after dyn.h (non-overlapping downward copy in 256 KiB chunks).
  const uint64_t h_off = static_cast<uint64_t>(in_hdr.out_off) + sizeof(struct rk_builder_out_hdr);
  const uint64_t c_dst_off = h_off + h_buf.size();
  if (c_dst_off != c_stage_off && code_len > 0) {
    std::vector<uint8_t> chunk(256 * 1024);
    size_t moved = 0;
    while (moved < code_len) {
      size_t take = code_len - moved;
      if (take > chunk.size()) take = chunk.size();
      if (!read_all_at(fd, c_stage_off + moved, chunk.data(), take) ||
          !write_all_at(fd, c_dst_off + moved, chunk.data(), take)) {
        close(fd);
        return 7;
      }
      moved += take;
    }
  }

  struct rk_builder_out_hdr out;
  memset(&out, 0, sizeof(out));
  memcpy(out.magic, RK_BUILDER_OUT_MAGIC, 8);
  out.status = 0;
  out.kind = RK_BUILDER_OUT_KIND_C;
  out.abi_kind = saw_wasi ? RK_DYN_ABI_WASM32_WASIP1 : RK_DYN_ABI_WASM64_UK;
  out.hdr_len = static_cast<uint32_t>(h_buf.size());
  out.code_len = static_cast<uint32_t>(code_len);
  out.err_len = 0;

  if (!write_all_at(fd, in_hdr.out_off, &out, sizeof(out))) {
    close(fd);
    return 5;
  }
  if (!h_buf.empty() && !write_all_at(fd, h_off, h_buf.data(), h_buf.size())) {
    close(fd);
    return 6;
  }

  fsync(fd);
  close(fd);
  return 0;
}

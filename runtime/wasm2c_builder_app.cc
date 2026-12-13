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

bool is_allowed_env_import(std::string_view name) {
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
      if (!is_allowed_env_import(imp->field_name)) {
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

  MemoryStream h_stream;
  MemoryStream c_stream;
  std::vector<Stream*> c_streams = {&c_stream};
  if (Failed(WriteC(std::move(c_streams), &h_stream, &c_stream, "dyn.h", "", &module,
                    write_opts))) {
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -EINVAL, "wasm2c WriteC failed");
    close(fd);
    return 0;
  }

  const auto& h_buf = h_stream.output_buffer().data;
  const auto& c_buf = c_stream.output_buffer().data;
  size_t total_needed = sizeof(struct rk_builder_out_hdr) + h_buf.size() + c_buf.size();
  if (total_needed > in_hdr.out_cap) {
    write_error_out(fd, in_hdr.out_off, in_hdr.out_cap, -ENOSPC, "generated C exceeds builder buffer");
    close(fd);
    return 0;
  }

  struct rk_builder_out_hdr out;
  memset(&out, 0, sizeof(out));
  memcpy(out.magic, RK_BUILDER_OUT_MAGIC, 8);
  out.status = 0;
  out.kind = RK_BUILDER_OUT_KIND_C;
  out.abi_kind = saw_wasi ? RK_DYN_ABI_WASM32_WASIP1 : RK_DYN_ABI_WASM64_UK;
  out.hdr_len = static_cast<uint32_t>(h_buf.size());
  out.code_len = static_cast<uint32_t>(c_buf.size());
  out.err_len = 0;

  uint64_t pos = in_hdr.out_off;
  if (!write_all_at(fd, pos, &out, sizeof(out))) {
    close(fd);
    return 5;
  }
  pos += sizeof(out);
  if (!h_buf.empty() && !write_all_at(fd, pos, h_buf.data(), h_buf.size())) {
    close(fd);
    return 6;
  }
  pos += h_buf.size();
  if (!c_buf.empty() && !write_all_at(fd, pos, c_buf.data(), c_buf.size())) {
    close(fd);
    return 7;
  }

  fsync(fd);
  close(fd);
  return 0;
}

# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Self-contained Nixpkgs cross-overlay for wasm64-unknown-linux-musl: what programs of
# images need changed to be built for it, and to run there.
final: prev:
let
  lib = final.lib;
  buildPkgs = final.buildPackages;

  # Shared autoconf / gnulib cross-compilation cache answers for wasm64-unknown-linux-musl.
  gnuCrossConfigureFlags = [
    "ac_cv_func_malloc_0_nonnull=yes"
    "ac_cv_func_realloc_0_nonnull=yes"
    "ac_cv_func_calloc_0_nonnull=yes"
    "ac_cv_func_strnlen_working=yes"
    "ac_cv_func_memcmp_working=yes"
    "ac_cv_func_working_mkstemp=yes"
    "ac_cv_func_stat_empty_string_bug=no"
    "ac_cv_func_lstat_dereferences_slashed_symlink=yes"
    "ac_cv_func_getgroups_works=yes"
    "ac_cv_func_chown_works=yes"
    "ac_cv_func_closedir_void=no"
    "ac_cv_func_getpgrp_void=yes"
    "ac_cv_func_setvbuf_reversed=no"
    "ac_cv_have_decl_alarm=yes"
    "ac_cv_lib_selinux_is_selinux_enabled=no"
    "ac_cv_sys_posix_termios=yes"
    "fu_cv_sys_stat_statvfs=yes"
    "gl_cv_host_cpu_c_abi=wasm64"
    "gl_cv_func_working_mktime=yes"
    "gl_cv_func_working_strerror=yes"
    "gl_cv_func_getcwd_null=yes"
    "gl_cv_func_getcwd_path_max=yes"
    "gl_cv_func_fnmatch_posix=yes"
    "gl_cv_func_fnmatch_gnu=yes"
    "gl_cv_func_printf_sizes_c99=yes"
    "gl_cv_func_printf_long_double=yes"
    "gl_cv_func_printf_infinite=yes"
    "gl_cv_func_printf_directive_a=yes"
    "gl_cv_func_printf_directive_f=yes"
    "gl_cv_func_printf_directive_n=yes"
    "gl_cv_func_printf_flag_zero=yes"
    "gl_cv_func_printf_flag_leftadjust=yes"
    "gl_cv_func_printf_flag_precision=yes"
    "gl_cv_func_printf_enomem=yes"
    "gl_cv_func_snprintf_truncation_c99=yes"
    "gl_cv_func_snprintf_retval_c99=yes"
    "gl_cv_func_snprintf_directive_n=yes"
    "gl_cv_func_vsnprintf_zerosize_c99=yes"
    "gl_cv_func_sleep_works=yes"
    "gl_cv_func_tzset_clobber=no"
    "gl_cv_func_futimens_works=yes"
    "gl_cv_func_utimensat_works=yes"
    "gl_cv_func_signbit=yes"
    "gl_cv_func_isnanl_works=yes"
    "gl_cv_func_frexpl_works=yes"
    "gl_cv_func_ldexpl_works=yes"
    "gl_cv_have_proc_uptime=yes"
    "gl_cv_func_realpath_works=yes"
    "gl_cv_func_mbrtowc_incomplete_state=yes"
    "gl_cv_func_mbrtowc_sanitycheck=yes"
    "gl_cv_func_mbrtowc_null_arg1=yes"
    "gl_cv_func_mbrtowc_null_arg2=yes"
    "gl_cv_func_mbrtowc_retval=yes"
    "gl_cv_func_mbrtowc_nul_retval=yes"
    "gl_cv_func_mbrtowc_empty_input=yes"
    "gl_cv_func_wcwidth_works=yes"
    "gl_cv_func_re_compile_pattern_working=no"
    "ac_cv_func_sigaltstack=no"
    "gl_cv_sigaltstack=no"
    "sv_cv_have_stack_overflow_recovery=no"
    "sv_cv_fault_handler=none"
    "sv_cv_stack_direction=-1"
    "gl_cv_stack_direction=-1"
    "ac_cv_c_stack_direction=-1"
    "gl_cv_func_strcasecmp_works=yes"
    "gl_cv_func_strncasecmp_works=yes"
    "gl_cv_func_posix_spawn_file_actions_addclose_works=yes"
    "gl_cv_func_posix_spawn_file_actions_adddup2_works=yes"
    "gl_cv_func_posix_spawn_file_actions_addopen_works=yes"
    "gl_cv_func_posix_spawn_works=yes"
    "gl_cv_func_fdopendir_works=yes"
    "gl_cv_func_fstatat_zero_flag=yes"
    "gl_cv_func_open_directory_works=yes"
    "gl_cv_func_stat_dir_slash=yes"
    "gl_cv_func_rename_slash_dst_works=yes"
    "gl_cv_func_rename_slash_src_works=yes"
    "gl_cv_func_rename_link_works=yes"
    "gl_cv_func_rename_dest_works=yes"
    "gl_cv_func_unlink_honors_slashes=yes"
    "gl_cv_func_unlink_parent_fails=yes"
    "gl_cv_func_rmdir_works=yes"
    "gl_cv_func_mkdir_trailing_slash_works=yes"
    "gl_cv_func_mkdir_trailing_dot_works=yes"
    "gl_cv_func_symlink_works=yes"
    "gl_cv_func_readlink_works=yes"
    "gl_cv_func_dup2_works=yes"
    "gl_cv_func_fcntl_f_dupfd_cloexec=yes"
    "gl_cv_func_fcntl_f_dupfd_works=yes"
    "gl_cv_func_fflush_stdin=yes"
    "gl_cv_func_ftello_works=yes"
    "gl_cv_func_lseek_pipe=yes"
    "gl_cv_func_strtod_works=yes"
    "gl_cv_func_strtold_works=yes"
    "gl_cv_func_strtoll_works=yes"
    "gl_cv_func_strtoull_works=yes"
    "gl_cv_func_gettimeofday_clobber=no"
    "gl_cv_func_nanosleep=yes"
    "gl_cv_func_getopt_gnu=yes"
    "gl_cv_func_getopt_posix=yes"
    "gl_cv_func_getopt_long_gnu=yes"
    "gl_cv_func_snprintf_usable=yes"
    "gl_cv_func_vsnprintf_usable=yes"
  ];
in
{
  # Our wasm64 sysroot's musl libc.a already provides iconv;
  # short-circuit nixpkgs' stock musl-iconv/bash so cross builds stay 100% on our sysroot.
  libiconv = buildPkgs.runCommand "wasm64-sysroot-iconv" { } ''
    mkdir -p "$out/include" "$out/lib"
  '';
  bashNonInteractive = buildPkgs.runCommand "wasm64-sh-stub" { } ''
    mkdir -p "$out/bin"
    ln -s /bin/sh "$out/bin/sh"
    ln -s /bin/bash "$out/bin/bash"
  '';
  bash = final.bashNonInteractive;

  # GNU Bash, as `bash` and `sh` of a guest. (`bash` is what other packages build against.)
  gnuBash = (prev.bash.override {
    # Its PATH is /usr/bin, ... and not empty.
    forFHSEnv = true;
  }).overrideAttrs (old: {
    # Use bash's built-in readline to keep it self-contained without a separate readline package.
    buildInputs = [ final.ncurses ];
    configureFlags = [
      "--without-bash-malloc"
      "--without-installed-readline"
      "--disable-nls"
      "bash_cv_termcap_lib=libncurses"
      # What configure finds out by running programs.
      "bash_cv_dev_fd=standard"
      "bash_cv_dev_stdin=present"
      "bash_cv_dup2_broken=no"
      "bash_cv_fnmatch_equiv_fallback=no"
      "bash_cv_func_ctype_nonascii=yes"
      "bash_cv_func_sigsetjmp=present"
      "bash_cv_func_strcoll_broken=no"
      "bash_cv_getcwd_malloc=yes"
      "bash_cv_getenv_redef=yes"
      "bash_cv_job_control_missing=present"
      "bash_cv_must_reinstall_sighandlers=no"
      "bash_cv_opendir_not_robust=no"
      "bash_cv_pgrp_pipe=no"
      "bash_cv_printf_a_format=yes"
      "bash_cv_sys_named_pipes=present"
      "bash_cv_ulimit_maxfds=yes"
      "bash_cv_unusable_rtsigs=no"
      "bash_cv_wcontinued_broken=no"
      "bash_cv_wexitstatus_offset=8"
    ];
    outputs = [ "out" ];
    separateDebugInfo = false;
    installPhase = ''
      runHook preInstall
      install -D -m 0755 bash "$out/bin/bash"
      ln -s bash "$out/bin/sh"
      runHook postInstall
    '';
    postInstall = "";
    postFixup = "";
  });

  # ncurses: C libraries + tools (no C++ binding since sysroot is C/musl).
  ncurses = prev.ncurses.overrideAttrs (old: {
    configureFlags = (old.configureFlags or [ ]) ++ [
      "--without-cxx"
      "--without-cxx-binding"
      "--without-ada"
    ];
    doCheck = false;
  });

  # zlib: static libz.a.
  zlib = prev.zlib.overrideAttrs (old: {
    configureFlags = [ "--static" ];
    makeFlags = (old.makeFlags or [ ]) ++ [
      "CC=${final.stdenv.cc.targetPrefix}cc"
      "AR=${final.stdenv.cc.targetPrefix}ar"
      "RANLIB=${final.stdenv.cc.targetPrefix}ranlib"
    ];
    doCheck = false;
  });

  # Lua 5.4: POSIX target using Wasm EH setjmp/longjmp.
  lua5_4 = prev.lua5_4.overrideAttrs (old: {
    makeFlags = [
      "PLAT=posix"
      "CC=${final.stdenv.cc.targetPrefix}cc"
      "AR=${final.stdenv.cc.targetPrefix}ar rcu"
      "RANLIB=${final.stdenv.cc.targetPrefix}ranlib"
      "MYCFLAGS=-DLUA_USE_POSIX"
      "MYLIBS=-lm"
    ];
    buildFlags = [ "posix" ];
    installFlags = [ "INSTALL_TOP=${placeholder "out"}" ];
    doCheck = false;
  });

  # SQLite: static CLI + libsqlite3.a (no readline/dlopen).
  sqlite = (prev.sqlite.override {
    interactive = false;
  }).overrideAttrs (old: {
    configureFlags =
      (lib.filter (f: !(lib.hasPrefix "--enable-readline" f || lib.hasPrefix "--enable-shared" f)) (old.configureFlags or [ ]))
      ++ [
        "--disable-shared"
        "--enable-static"
        "--disable-readline"
        "--disable-load-extension"
      ];
    doCheck = false;
  });

  # oniguruma (regex engine used by jq): static library.
  oniguruma = prev.oniguruma.overrideAttrs (old: {
    configureFlags = (old.configureFlags or [ ]) ++ [
      "--disable-shared"
      "--enable-static"
    ];
    doCheck = false;
  });

  # jq: JSON processor statically linked against oniguruma.
  jq = prev.jq.overrideAttrs (old: {
    configureFlags =
      (lib.filter (f: !(lib.hasPrefix "--enable-docs" f)) (old.configureFlags or [ ]))
      ++ [
        "--disable-shared"
        "--enable-static"
        "--disable-docs"
        "--disable-valgrind"
        "--with-oniguruma=${final.oniguruma}"
      ];
    doCheck = false;
    doInstallCheck = false;
  });

  # OpenSSL: portable C linux-generic64 target (no x86/arm asm, no DSO).
  openssl = prev.openssl.overrideAttrs (old: {
    configureScript = "./Configure";
    configurePlatforms = [ ];
    configureFlags = [
      "linux-generic64"
      "no-asm"
      "no-shared"
      "no-dso"
      "no-async"
      "no-tests"
      "no-apps"
      "no-docs"
      "no-legacy"
      "no-engine"
      "no-secure-memory"
      "--prefix=${placeholder "out"}"
      "--libdir=lib"
    ];
    preConfigure = (old.preConfigure or "") + ''
      export CC="${final.stdenv.cc.targetPrefix}cc"
      export AR="${final.stdenv.cc.targetPrefix}ar"
      export RANLIB="${final.stdenv.cc.targetPrefix}ranlib"
      export CROSS_COMPILE=""
    '';
    outputs = [ "out" ];
    # Packages that ask for its headers by the name of that output (Python).
    passthru = (old.passthru or { }) // { dev = final.openssl; };
    postInstall = "";
    postFixup = "";
    doCheck = false;
  });

  # curl: HTTP/HTTPS client statically linked against OpenSSL + zlib.
  curl = (prev.curl.override {
    opensslSupport = true;
    zlibSupport = true;
    brotliSupport = false;
    zstdSupport = false;
    idnSupport = false;
    pslSupport = false;
    ldapSupport = false;
    http2Support = false;
    http3Support = false;
    scpSupport = false;
    gssSupport = false;
    c-aresSupport = false;
    websocketSupport = false;
  }).overrideAttrs (old: {
    configureFlags =
      (lib.filter (f: !(lib.hasPrefix "--enable-shared" f || lib.hasPrefix "--with-ca-" f)) (old.configureFlags or [ ]))
      ++ [
        "--disable-shared"
        "--enable-static"
        "--with-openssl=${final.openssl}"
        "--with-zlib=${final.zlib}"
        "--with-ca-bundle=/etc/ssl/certs/ca-certificates.crt"
        "--disable-manual"
        "--disable-docs"
        "--disable-ntlm"
        "--disable-ldap"
        "--disable-ldaps"
        "--disable-rtsp"
        "--disable-dict"
        "--disable-telnet"
        "--disable-tftp"
        "--disable-pop3"
        "--disable-imap"
        "--disable-smb"
        "--disable-smtp"
        "--disable-gopher"
        "--disable-mqtt"
      ];
    postInstall = (old.postInstall or "") + ''
      mkdir -p "''${devdoc:-$out}" "''${man:-$out}"
    '';
    doCheck = false;
    doInstallCheck = false;
  });

  # A package whose programs are small rather than fast, for guests where they are counted by the byte.
  smaller = pkg: pkg.overrideAttrs (old: {
    env = (old.env or { }) // {
      CFLAGS = "-Os";
      NIX_CFLAGS_COMPILE = builtins.replaceStrings [ "-O2" ] [ "-Os" ] (old.env.NIX_CFLAGS_COMPILE or "");
    };
  });

  # curl with mbedTLS, which is a fraction of the size of OpenSSL, for the same guests.
  curlMbedtls =
    let
      mbedtls = prev.mbedtls.overrideAttrs (old: {
        cmakeBuildType = "MinSizeRel";
        cmakeFlags = (old.cmakeFlags or [ ]) ++ [
          "-DENABLE_PROGRAMS=OFF"
          "-DENABLE_TESTING=OFF"
        ];
        # Without locks: curl uses it from one thread.
        postConfigure = "";
        doCheck = false;
      });
    in
    final.smaller ((final.curl.override { opensslSupport = false; }).overrideAttrs (old: {
      configureFlags =
        (lib.filter (f: !(lib.hasPrefix "--with-openssl" f || f == "--without-ssl")) old.configureFlags)
        ++ [ "--with-mbedtls=${mbedtls}" ];
      propagatedBuildInputs = old.propagatedBuildInputs ++ [ mbedtls ];
    }));

  # CPython 3 minimal (static musl build).
  python3Minimal = prev.python3Minimal.overrideAttrs (old: {
    postInstall = builtins.replaceStrings [ "rm -R " "rm $out" ] [ "rm -rf " "rm -f $out" ] (old.postInstall or "");
    allowedReferences = null;
    disallowedReferences = [ ];
    doCheck = false;
    doInstallCheck = false;
  });

  # Multi-process SMP PostgreSQL 17 (pure wasm64 userspace, CoW fork() + MAP_SHARED + futexes).
  # Runs postmaster, checkpointer, bgwriter, walwriter, and forked worker backends
  # sharing shared_buffers and LWLocks across CPUs.
  postgresql_17 = (prev.postgresql_17.override {
    icuSupport = false;
    gssSupport = false;
    ldapSupport = false;
    pamSupport = false;
    systemdSupport = false;
    perlSupport = false;
    pythonSupport = false;
    tclSupport = false;
    nlsSupport = false;
    jitSupport = false;
    openssl = null;
    libxml2 = null;
    libxslt = null;
    readline = null;
    zlib = null;
    lz4 = null;
    zstd = null;
    libuuid = null;
  }).overrideAttrs (old: {
    buildInputs = [ ];
    nativeBuildInputs = [
      buildPkgs.bison
      buildPkgs.flex
      buildPkgs.perl
      buildPkgs.pkg-config
      buildPkgs.python3
      buildPkgs.tzdata.bin
    ];
    patches = lib.filter (p: lib.hasInfix "musl" (toString p)) (old.patches or [ ]);
    postPatch = ''
      sed -i 's/wasm32/wasm32 | wasm64/g' config/config.sub || true
      # Static-only wasm64 toolchain: skip shared library (.so) builds in Makefile.shlib / libpq,
      # and keep public encoding symbols in static libpq.a (see PG commit b6c7cfac88).
      sed -i 's/^all-lib: all-shared-lib/all-lib:/' src/Makefile.shlib
      sed -i 's/^all: all-lib libpq-refs-stamp/all: all-static-lib/' src/interfaces/libpq/Makefile
      sed -i 's/-DUSE_PRIVATE_ENCODING_FUNCS//g' src/bin/initdb/Makefile src/common/Makefile
      python3 - <<'PYEOF'
from pathlib import Path

sl = Path("src/include/storage/s_lock.h")
s = sl.read_text()
s = s.replace("#if !defined(HAS_TEST_AND_SET)", """
#if defined(__wasm__)
#define HAS_TEST_AND_SET
typedef unsigned char slock_t;
#define TAS(lock) (__sync_lock_test_and_set((lock), 1))
#define S_UNLOCK(lock) (__sync_lock_release((lock)))
#endif

#if !defined(HAS_TEST_AND_SET)""", 1)
sl.write_text(s)

mn = Path("src/backend/main/main.c")
m = mn.read_text()
m = m.replace("check_root(progname);", "#ifndef __wasm__\n\tcheck_root(progname);\n#endif", 1)
mn.write_text(m)

for rel in ("src/bin/initdb/initdb.c", "src/bin/pg_ctl/pg_ctl.c"):
    p = Path(rel)
    t = p.read_text()
    assert "#ifndef WIN32\n\tif (geteuid() == 0)" in t, f"root check not found in {rel}"
    t = t.replace("#ifndef WIN32\n\tif (geteuid() == 0)", "#if !defined(WIN32) && !defined(__wasm__)\n\tif (geteuid() == 0)", 1)
    p.write_text(t)

# Static wasm64 has no dlopen() for $libdir/dict_snowball.so or $libdir/plpgsql.so.
# Default text search config to built-in "simple" so parallel workers and GUC restore succeed.
idb = Path("src/bin/initdb/initdb.c")
it = idb.read_text()
for call in ("setup_run_file(cmdfd, dictionary_file);", "load_plpgsql(cmdfd);"):
    assert call in it, f"{call} not found in initdb.c"
    it = it.replace(call, f"#ifndef __wasm__\n\t{call}\n#endif", 1)
ts_needle = "default_text_search_config = find_matching_ts_config(lc_ctype);"
assert ts_needle in it, "setup_text_search needle not found in initdb.c"
it = it.replace(
    ts_needle,
    '#ifdef __wasm__\n\t\tdefault_text_search_config = "simple";\n#else\n\t\t' + ts_needle + "\n#endif",
    1,
)
idb.write_text(it)
PYEOF
    '' + lib.optionalString ((final.rekernelLinkMode or "relocatable") == "relocatable") ''
      python3 - <<'PYEOF'
from pathlib import Path

sh = Path("src/backend/port/sysv_shmem.c")
h = sh.read_text()
if "#include <sys/mman.h>" not in h:
    h = "#include <sys/mman.h>\n" + h
h = h.replace(
    "static void *\nInternalIpcMemoryCreate(IpcMemoryKey memKey, Size size)\n{",
    """static void *
InternalIpcMemoryCreate(IpcMemoryKey memKey, Size size)
{
#ifdef __wasm__
\tvoid *ptr = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
\tif (ptr == MAP_FAILED)
\t\treturn NULL;
\treturn ptr;
#endif""",
    1,
)
h = h.replace(
    "bool\nPGSharedMemoryIsInUse(unsigned long id1, unsigned long id2)\n{",
    "bool\nPGSharedMemoryIsInUse(unsigned long id1, unsigned long id2)\n{\n#ifdef __wasm__\n\treturn false;\n#endif",
    1,
)
sh.write_text(h)
PYEOF
    '';
    env = (builtins.removeAttrs (old.env or { }) [ "NIX_CFLAGS_COMPILE" ]) // {
      CFLAGS = "-O2 -fdata-sections -ffunction-sections";
    };
    configureFlags = [
      "--sysconfdir=/etc"
      "--datadir=${placeholder "out"}/share/postgresql"
      "--without-icu"
      "--without-readline"
      "--without-zlib"
      "--without-lz4"
      "--without-zstd"
      "--without-openssl"
      "--without-libxml"
      "--without-libxslt"
      "--disable-rpath"
      "ZIC=${buildPkgs.tzdata.bin}/bin/zic"
      "pgac_cv_snprintf_long_long_int_modifier=ll"
      "pgac_cv_snprintf_size_t_support=yes"
    ];
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C src/backend generated-headers
      make -j$NIX_BUILD_CORES -C src/port all
      make -j$NIX_BUILD_CORES -C src/common all
      make -j$NIX_BUILD_CORES -C src/backend postgres
      make -j$NIX_BUILD_CORES -C src/interfaces/libpq libpq.a
      make -j$NIX_BUILD_CORES -C src/fe_utils all
      make -j$NIX_BUILD_CORES -C src/bin/initdb initdb
      make -j$NIX_BUILD_CORES -C src/bin/pg_ctl pg_ctl
      make -j$NIX_BUILD_CORES -C src/bin/psql psql
      make -j$NIX_BUILD_CORES -C src/bin/scripts pg_isready
      make -j$NIX_BUILD_CORES -C src/backend/snowball snowball_create.sql
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin" "$out/share/postgresql"
      cp src/backend/postgres "$out/bin/postgres"
      cp src/bin/initdb/initdb "$out/bin/initdb"
      cp src/bin/pg_ctl/pg_ctl "$out/bin/pg_ctl"
      cp src/bin/psql/psql "$out/bin/psql"
      cp src/bin/scripts/pg_isready "$out/bin/pg_isready"
      make -C src/backend/catalog install-data datadir="$out/share/postgresql"
      make -C src/backend/tsearch install-data datadir="$out/share/postgresql"
      make -C src/backend/utils install-data datadir="$out/share/postgresql"
      cp src/include/catalog/postgres.bki src/include/catalog/system_constraints.sql "$out/share/postgresql/"
      cp src/backend/libpq/pg_hba.conf.sample src/backend/libpq/pg_ident.conf.sample \
         src/backend/utils/misc/postgresql.conf.sample "$out/share/postgresql/"
      cp src/backend/snowball/snowball_create.sql "$out/share/postgresql/"
      make -C src/timezone install datadir="$out/share/postgresql"
      runHook postInstall
    '';
    outputs = [ "out" ];
    outputChecks = { };
    separateDebugInfo = false;
    meta = (old.meta or { }) // { broken = false; };
    postInstall = "";
    preFixup = "";
    postFixup = "";
    doCheck = false;
    doInstallCheck = false;
  });

  # Redis 8: pure wasm64 userspace with CoW fork() BGSAVE and multi-FD epoll/kqueue.
  redis = (prev.redis.override {
    withSystemd = false;
    useSystemJemalloc = false;
    tlsSupport = false;
  }).overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      # LLVM 22 MCWasmStreamer does not implement local common symbols (.comm); use weak linkage.
      sed -i 's/__attribute__((__common__))/__attribute__((weak))/g; s/__attribute__((common))/__attribute__((weak))/g' src/redismodule.h
      sed -i 's/__attribute__ ((__common__))/__attribute__((weak))/g; s/__attribute__ ((common))/__attribute__((weak))/g' src/redismodule.h
      # Build only static libxxhash.a (wasm64 links statically, no .so),
      # and avoid xxhash.h picking Clang's <arm_neon.h> on wasm_simd128 via __has_include.
      sed -i 's/cd xxhash && $(MAKE) lib /cd xxhash \&\& $(MAKE) libxxhash.a /' deps/Makefile
      sed -i 's/defined(__wasm_simd128__) && XXH_HAS_INCLUDE(<arm_neon.h>)/0/' deps/xxhash/xxhash.h
    '';
    makeFlags = [
      "uname_S=Linux"
      "uname_M=wasm64"
      "CC=${final.stdenv.cc.targetPrefix}cc"
      "AR=${final.stdenv.cc.targetPrefix}ar"
      "RANLIB=${final.stdenv.cc.targetPrefix}ranlib"
      "MALLOC=libc"
      "USE_SYSTEMD=no"
      "BUILD_TLS=no"
      "USE_FAST_FLOAT=no"
      "OPTIMIZATION=-O3"
      "PREFIX=${placeholder "out"}"
      "REDIS_CFLAGS=-Wno-error"
    ];
    buildFlags = [ "-C" "src" "redis-server" "redis-cli" ];
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp src/redis-server "$out/bin/redis-server"
      if [ -f src/redis-cli ]; then cp src/redis-cli "$out/bin/redis-cli"; fi
      runHook postInstall
    '';
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU binutils: all of its tools, for the object files of the common machines (each tool
  # has a copy of what it knows, 6 MB for all of them). It does not know wasm64; what the
  # tools assume without being told is x86-64.
  binutils-unwrapped = (prev.binutils-unwrapped.override { gettext = null; }).overrideAttrs (old: {
    configurePlatforms = [ "build" "host" ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--target=x86_64-linux-gnu"
      "--program-prefix="
      "--enable-targets=${lib.concatStringsSep "," [
        "x86_64-linux-gnu"
        "i686-linux-gnu"
        "aarch64-linux-gnu"
        "arm-linux-gnueabihf"
        "riscv64-linux-gnu"
        "powerpc64le-linux-gnu"
        "s390x-linux-gnu"
        "x86_64-w64-mingw32"
      ]}"
      "--enable-64-bit-bfd"
      "--enable-deterministic-archives"
      "--disable-shared"
      "--enable-static"
      "--disable-plugins"
      "--disable-gprofng"
      "--disable-gdb"
      "--disable-nls"
      "--disable-werror"
      "--with-system-zlib"
      "--without-zstd"
      "--without-debuginfod"
    ];
    makeFlags = [ "MAKEINFO=true" ];
    installFlags = [ "MAKEINFO=true" ];
    postInstall = "";
    preFixup = "";
    postFixup = "";
    outputs = [ "out" ];
    separateDebugInfo = false;
    doCheck = false;
    doInstallCheck = false;
  });

  # less: with the regular expressions of musl.
  less = (prev.less.override { pcre2 = null; }).overrideAttrs (old: {
    configureFlags = [
      "--sysconfdir=/etc"
      "--with-regex=posix"
    ];
    doInstallCheck = false;
  });

  # Vim: uses real upstream fork() for `:!`, filters, and system().
  vim = (prev.vim.override {
    pixman = null;
    gettext = null;
  }).overrideAttrs (old: {
    configureFlags =
      (lib.filter (f: f != "--enable-nls") old.configureFlags)
      ++ [
        "--disable-nls"
        "--disable-channel"
        "--disable-terminal"
        "--disable-netbeans"
        "--disable-cscope"
        "--disable-gui"
        "--without-x"
        "--without-wayland"
        "--disable-gpm"
        "--disable-sysmouse"
        "--disable-selinux"
        "--disable-acl"
        "--disable-libsodium"
        "--disable-pixman"
      ];
    # Where the runtime files are in the guest, not in the Nix store.
    makeFlags = [
      "VIMRCLOC=/usr/share/vim"
      "VIMRUNTIMEDIR=/usr/share/vim/vim${lib.replaceStrings [ "." ] [ "" ] (lib.versions.majorMinor old.version)}"
    ];
    postFixup = "";
    outputs = [ "out" ];
  });

  # unzip: its configure finds these two by running a program.
  unzip = prev.unzip.overrideAttrs (old: {
    buildFlags = map (
      f: if lib.hasPrefix "LOCAL_UNZIP=" f then "${f} -DLARGE_FILE_SUPPORT -DUNICODE_WCHAR -DUNICODE_SUPPORT" else f
    ) old.buildFlags;
  });

  # mount, umount and hexdump of util-linux.
  util-linuxMinimal = (prev.util-linuxMinimal.override {
    capabilitiesSupport = false;
    libxcrypt = null;
  }).overrideAttrs (old: {
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-shared"
      "--enable-static"
      "--disable-all-programs"
      "--enable-libuuid"
      "--enable-libblkid"
      "--enable-libmount"
      "--enable-libsmartcols"
      "--enable-mount"
      "--enable-hexdump"
      "--disable-nls"
      "--disable-makeinstall-chown"
      "--disable-makeinstall-setuid"
      "--disable-asciidoc"
      "--without-python"
      "--without-systemd"
      "--without-udev"
      "--without-ncursesw"
      "--without-ncurses"
      "--without-tinfo"
      "--without-readline"
      "--without-cap-ng"
    ];
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      for tool in mount umount hexdump; do install -m 0755 "$tool" "$out/bin/$tool"; done
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    separateDebugInfo = false;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # Git: pure wasm64 static build with zlib, OpenSSL, and curl HTTPS transport.
  git = (prev.git.override {
    guiSupport = false;
    pythonSupport = false;
    perlSupport = false;
    nlsSupport = false;
    withManual = false;
    withLibsecret = false;
    withpcre2 = false;
    sendEmailSupport = false;
    svnSupport = false;
    rustSupport = false;
    zlib-ng = final.zlib;
    # For the scripts and wrappers that are not installed below.
    makeWrapper = null;
    runtimeShellPackage = null;
    gettext = buildPkgs.gettext;
  }).overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./patches/git-vfork-call.patch ];
    configureFlags = [
      "--without-expat"
      "--without-iconv"
      "--without-tcltk"
      "ac_cv_fread_reads_directories=yes"
      "ac_cv_snprintf_returns_bogus=no"
      "ac_cv_iconv_omits_bom=no"
    ];
    makeFlags = [
      "CC=${final.stdenv.cc.targetPrefix}cc"
      "AR=${final.stdenv.cc.targetPrefix}ar"
      "NO_PERL=YesPlease"
      "NO_PYTHON=YesPlease"
      "NO_TCLTK=YesPlease"
      "NO_GETTEXT=YesPlease"
      "NO_EXPAT=YesPlease"
      "NO_ICONV=YesPlease"
      "NO_REGEX=YesPlease"
      "NO_PTHREADS="
      # Else `git gc` and `git daemon` fork() to go to the background.
      "NO_POSIX_GOODIES=YesPlease"
      "NO_RUST=YesPlease"
      # Find libexec/ and share/ next to the binary, wherever that is mounted.
      "RUNTIME_PREFIX=YesPlease"
      "PROCFS_EXECUTABLE_PATH=/proc/self/exe"
      # configure makes these absolute, and git would then not look next to the binary.
      "gitexecdir=libexec/git-core"
      "template_dir=share/git-core/templates"
      "ETC_GITCONFIG=/etc/gitconfig"
      "ETC_GITATTRIBUTES=/etc/gitattributes"
      "NEEDS_SSL_WITH_CURL=YesPlease"
      # configure's check links libcurl.a without the libraries it needs, and fails.
      "NO_CURL="
      "CURL_CFLAGS=-I${lib.getDev final.curl}/include"
      "CURL_LDFLAGS=-L${lib.getLib final.curl}/lib -lcurl -L${lib.getLib final.openssl}/lib -lssl -lcrypto -L${lib.getLib final.zlib}/lib -lz"
      "prefix=${placeholder "out"}"
    ];
    buildFlags = [ "git" "git-remote-http" ];
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin" "$out/libexec/git-core"
      cp git "$out/bin/git"
      # What a new repository starts with, without the sample hooks.
      install -Dm644 templates/description "$out/share/git-core/templates/description"
      install -Dm644 templates/info/exclude "$out/share/git-core/templates/info/exclude"
      mkdir -p "$out/share/git-core/templates/hooks"
      # What a clone or a push runs at the other end.
      for name in git git-upload-pack git-receive-pack git-upload-archive; do
        ln -s ../../bin/git "$out/libexec/git-core/$name"
      done
      cp git-remote-http "$out/libexec/git-core/git-remote-http"
      ln -sf git-remote-http "$out/libexec/git-core/git-remote-https"
      runHook postInstall
    '';
    preBuild = "";
    preInstallCheck = "";
    postBuild = "";
    postInstall = "";
    preFixup = "";
    postFixup = "";
    separateDebugInfo = false;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU Coreutils: single-binary multicall + symlinks (100+ GNU utilities in ~1.6 MiB).
  coreutils = (prev.coreutils.override {
    aclSupport = false;
    attrSupport = false;
    gmpSupport = false;
    withOpenssl = false;
    selinuxSupport = false;
    singleBinary = "symlinks";
  }).overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./patches/coreutils-vfork-call.patch ];
    # A process has all of its memory from the start. The static buffers of all tools were
    # 2.5 MiB of it, in one piece.
    postPatch = (old.postPatch or "") + ''
      substituteInPlace src/ioblksize.h --replace-fail 'IO_BUFSIZE = 256 * 1024' 'IO_BUFSIZE = 64 * 1024'
    '';
    buildInputs = [ ];
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ buildPkgs.python3 ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--enable-single-binary=symlinks"
      "--disable-nls"
      "--disable-acl"
      "--disable-xattr"
      "--disable-libcap"
      "--without-selinux"
      "--without-openssl"
      "--without-gmp"
      "--enable-no-install-program=stdbuf,kill,uptime,arch,chcon,runcon"
    ];
    env = (old.env or { }) // {
      FORCE_UNSAFE_CONFIGURE = "1";
      NIX_CFLAGS_COMPILE = "-O2 -Wno-error";
      # gnulib names it for working directories that it cannot open again (savewd.c).
      LDFLAGS = "-Wl,--wrap=fork";
    };
    makeFlags = [ "MANS=" ];
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES MANS=""
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp src/coreutils "$out/bin/coreutils"
      chmod 0755 "$out/bin/coreutils"
      python3 - src/coreutils.h "$out/bin" <<'PYEOF'
import os, re, sys
hdr, bindir = sys.argv[1], sys.argv[2]
text = open(hdr).read()
skip = {"coreutils", "stdbuf", "kill", "uptime", "arch", "chcon", "runcon"}
for name in sorted(set(re.findall(r'SINGLE_BINARY_PROGRAM\s*\(\s*"([^"]+)"', text))):
    if name in skip:
        continue
    dst = os.path.join(bindir, name)
    if not os.path.lexists(dst):
        os.symlink("coreutils", dst)
if os.path.lexists(os.path.join(bindir, "ginstall")) and not os.path.lexists(os.path.join(bindir, "install")):
    os.symlink("coreutils", os.path.join(bindir, "install"))
PYEOF
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    dontPatchShebangs = true;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU grep (pure wasm64, zero fork).
  gnugrep = (prev.gnugrep.override {
    pcre2 = null;
  }).overrideAttrs (old: {
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--disable-perl-regexp"
      "--without-libsigsegv"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    postConfigure = (old.postConfigure or "") + ''
      sed -i 's/#define __arm__ 1/#undef __arm__/; s/#define STACK_DIRECTION 0/#define STACK_DIRECTION -1/' config.h 2>/dev/null || true
    '';
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C lib
      make -j$NIX_BUILD_CORES -C src grep
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp src/grep "$out/bin/grep"
      chmod 0755 "$out/bin/grep"
      printf '#!/bin/sh\nexec /usr/bin/grep -E "$@"\n' > "$out/bin/egrep"
      printf '#!/bin/sh\nexec /usr/bin/grep -F "$@"\n' > "$out/bin/fgrep"
      chmod 0755 "$out/bin/egrep" "$out/bin/fgrep"
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    dontPatchShebangs = true;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU sed (pure wasm64, zero fork).
  gnused = prev.gnused.overrideAttrs (old: {
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--without-selinux"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES SUBDIRS="po ." sed/sed
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp sed/sed "$out/bin/sed"
      chmod 0755 "$out/bin/sed"
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    dontPatchShebangs = true;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU Awk (pure wasm64).
  gawk = (prev.gawk.override {
    interactive = false;
  }).overrideAttrs (old: {
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--disable-extensions"
      "--disable-mpfr"
      "--without-readline"
      "--without-libsigsegv"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C support
      make -j$NIX_BUILD_CORES gawk
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp gawk "$out/bin/gawk"
      chmod 0755 "$out/bin/gawk"
      ln -sf gawk "$out/bin/awk"
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    dontPatchShebangs = true;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU diffutils (diff, cmp, diff3, sdiff).
  diffutils = prev.diffutils.overrideAttrs (old: {
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--without-libsigsegv"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    postConfigure = (old.postConfigure or "") + ''
      sed -i 's/#define __arm__ 1/#undef __arm__/; s/#define STACK_DIRECTION 0/#define STACK_DIRECTION -1/' lib/config.h 2>/dev/null || true
    '';
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C lib
      make -j$NIX_BUILD_CORES -C src diff cmp diff3 sdiff
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp src/diff src/cmp src/diff3 src/sdiff "$out/bin/"
      chmod 0755 "$out/bin/"*
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    dontPatchShebangs = true;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU patch (pure wasm64).
  gnupatch = prev.gnupatch.overrideAttrs (old: {
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-xattr"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C lib
      make -j$NIX_BUILD_CORES -C src patch
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp src/patch "$out/bin/patch"
      chmod 0755 "$out/bin/patch"
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    dontPatchShebangs = true;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU tar (pure wasm64).
  gnutar = prev.gnutar.overrideAttrs (old: {
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--without-selinux"
      "--without-posix-acls"
      "--without-xattrs"
    ];
    env = (old.env or { }) // {
      FORCE_UNSAFE_CONFIGURE = "1";
      NIX_CFLAGS_COMPILE = "-O2 -Wno-error";
    };
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C gnu
      make -j$NIX_BUILD_CORES -C lib
      make -j$NIX_BUILD_CORES -C src tar
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp src/tar "$out/bin/tar"
      chmod 0755 "$out/bin/tar"
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    dontPatchShebangs = true;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU gzip (pure wasm64, plus gunzip & zcat scripts).
  gzip = prev.gzip.overrideAttrs (old: {
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags;
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C lib
      make -j$NIX_BUILD_CORES version.h
      make -j$NIX_BUILD_CORES gzip
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp gzip "$out/bin/gzip"
      chmod 0755 "$out/bin/gzip"
      printf '#!/bin/sh\nexec /usr/bin/gzip -d "$@"\n' > "$out/bin/gunzip"
      printf '#!/bin/sh\nexec /usr/bin/gzip -cd "$@"\n' > "$out/bin/zcat"
      chmod 0755 "$out/bin/gunzip" "$out/bin/zcat"
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    dontPatchShebangs = true;
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU findutils (pure wasm64, unpatched upstream fork()).
  findutils = prev.findutils.overrideAttrs (old: {
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--without-selinux"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C gl
      make -j$NIX_BUILD_CORES -C lib
      make -j$NIX_BUILD_CORES -C find find
      make -j$NIX_BUILD_CORES -C xargs xargs
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp find/find xargs/xargs "$out/bin/"
      chmod 0755 "$out/bin/find" "$out/bin/xargs"
      runHook postInstall
    '';
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU make (pure wasm64; --disable-posix-spawn uses CoW fork() so `make -jN`
  # spreads parallel jobs across all online SMP CPUs instead of pinning vfork children).
  gnumake = (prev.gnumake.override {
    guileSupport = false;
  }).overrideAttrs (old: {
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--without-guile"
      "--disable-posix-spawn"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C lib
      make -j$NIX_BUILD_CORES make
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp make "$out/bin/make"
      chmod 0755 "$out/bin/make"
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # procps-ng 4.0.7: pids_oldproc_open() calls va_arg(vl, int*) unconditionally
  # even when procps_pids_get/reap call it with zero varargs (UB; NULL va_list on wasm64).
  procps = prev.procps.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace library/pids.c \
        --replace-fail \
          'int *ids;' \
          'int *ids = NULL;' \
        --replace-fail \
          'ids = va_arg(vl, int*);' \
          'if (flags & (PROC_PID | PROC_UID)) ids = va_arg(vl, int*);'
    '';
  });

  # GNU m4 (pure wasm64; runtime dependency of bison/flex/autoconf inside guest).
  gnum4 = prev.gnum4.overrideAttrs (old: {
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--without-libsigsegv-prefix"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    postConfigure = (old.postConfigure or "") + ''
      sed -i 's/#define __arm__ 1/#undef __arm__/; s/#define STACK_DIRECTION 0/#define STACK_DIRECTION -1/' lib/config.h 2>/dev/null || true
    '';
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C lib
      make -j$NIX_BUILD_CORES -C src m4
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp src/m4 "$out/bin/m4"
      chmod 0755 "$out/bin/m4"
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU bison (pure wasm64; uses guest /opt/w64/bin/m4 and relocatable share/bison).
  bison = prev.bison.overrideAttrs (old: {
    nativeBuildInputs = [ buildPkgs.gnum4 buildPkgs.perl ];
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--without-libtextstyle-prefix"
      "--enable-relocatable"
      "M4=/opt/w64/bin/m4"
      "HELP2MAN=true"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error -Wno-implicit-function-declaration"; };
    postConfigure = (old.postConfigure or "") + ''
      sed -i 's/#define __arm__ 1/#undef __arm__/; s/#define STACK_DIRECTION 0/#define STACK_DIRECTION -1/' lib/config.h 2>/dev/null || true
    '';
    buildPhase = ''
      runHook preBuild
      # Run default `all` target with SUBDIRS=. so automake builds BUILT_SOURCES
      # first, then compiles lib/ and src/bison without building docs/examples.
      make -j$NIX_BUILD_CORES SUBDIRS=. INFO_DEPS= man_MANS= noinst_PROGRAMS=
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin" "$out/share/bison"
      cp src/bison "$out/bin/bison"
      chmod 0755 "$out/bin/bison"
      cp -r data/. "$out/share/bison/"
      printf '#!/bin/sh\nexec /opt/w64/bin/bison -y "$@"\n' > "$out/bin/yacc"
      chmod 0755 "$out/bin/yacc"
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # Flex lexical analyzer (pure wasm64 static; uses guest /opt/w64/bin/m4).
  flex = prev.flex.overrideAttrs (old: {
    nativeBuildInputs = [ buildPkgs.gnum4 buildPkgs.bison buildPkgs.flex ];
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--disable-shared"
      "--enable-static"
      "--disable-bootstrap"
      "M4=/opt/w64/bin/m4"
      "HELP2MAN=true"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES ACLOCAL=true AUTOMAKE=true AUTOCONF=true AUTOHEADER=true -C src flex libfl.la
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin" "$out/lib" "$out/include"
      cp src/flex "$out/bin/flex"
      chmod 0755 "$out/bin/flex"
      ln -sf flex "$out/bin/lex"
      cp src/FlexLexer.h "$out/include/"
      if [ -f src/.libs/libfl.a ]; then cp src/.libs/libfl.a "$out/lib/"; fi
      runHook postInstall
    '';
    postInstall = "";
    preFixup = "";
    postFixup = "";
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # pkgconf (pure C pkg-config replacement with static resolution and guest search paths).
  pkgconf-unwrapped = prev.pkgconf-unwrapped.overrideAttrs (old: {
    configureFlags = [
      "--disable-shared"
      "--enable-static"
      "--with-pkg-config-dir=/opt/w64/lib/pkgconfig:/opt/w64/share/pkgconfig:/usr/lib/pkgconfig:/usr/share/pkgconfig"
      "--with-system-libdir=/opt/w64/lib:/usr/lib"
      "--with-system-includedir=/opt/w64/include:/usr/include"
    ];
    postFixup = "";
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU readline (pure wasm64 static libreadline.a + libhistory.a + headers).
  readline = prev.readline.overrideAttrs (old: {
    buildInputs = [ final.ncurses ];
    configureFlags = [
      "--disable-shared"
      "--enable-static"
      "--with-curses"
      "bash_cv_wcwidth_broken=no"
      "bash_cv_func_sigsetjmp=present"
      "bash_cv_func_ctype_nonascii=yes"
      "bash_cv_must_reinstall_sighandlers=no"
    ];
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # GNU bc (pure wasm64; needed for Linux kernel Kbuild timeconst.h).
  bc = prev.bc.overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ buildPkgs.bison buildPkgs.flex buildPkgs.ed buildPkgs.lzip ];
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--without-readline"
      "--without-libedit"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    buildPhase = ''
      runHook preBuild
      # bc's Makefile runs host fbc to generate bc/libmath.h; build fbc with BUILD_CC.
      make -j$NIX_BUILD_CORES -C lib
      make -j$NIX_BUILD_CORES -C bc bc
      make -j$NIX_BUILD_CORES -C dc dc
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp bc/bc dc/dc "$out/bin/"
      chmod 0755 "$out/bin/"*
      runHook postInstall
    '';
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # file(1) (pure wasm64 static; needed by libtool configure scripts).
  file = prev.file.overrideAttrs (old: {
    nativeBuildInputs = [ buildPkgs.file ];
    buildInputs = [ final.zlib ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-shared"
      "--enable-static"
      "--disable-libseccomp"
      "--disable-bzlib"
      "--disable-xzlib"
      "--disable-zstdlib"
      "--disable-lzlib"
      "--datadir=/opt/w64/share"
      "FILE_COMPILE=${buildPkgs.file}/bin/file"
    ];
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin" "$out/share/misc"
      cp src/file "$out/bin/file"
      chmod 0755 "$out/bin/file"
      cp magic/magic.mgc "$out/share/misc/magic.mgc"
      runHook postInstall
    '';
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # e2fsprogs (pure wasm64; provides mke2fs/e2fsck/debugfs for building distroDisk inside guest).
  e2fsprogs = (prev.e2fsprogs.override {
    withFuse = false;
    shared = false;
    libarchive = null;
  }).overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ buildPkgs.pkg-config ];
    buildInputs = [ ];
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-elf-shlibs"
      "--disable-bsd-shlibs"
      "--disable-nls"
      "--disable-fuse2fs"
      "--disable-defrag"
      "--disable-uuidd"
      "--disable-fsck"
      "--without-udev-rules-dir"
      "--without-crond-dir"
      "--without-systemd-unit-dir"
      "ac_cv_func_fallocate=yes"
    ];
    env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-O2 -Wno-error"; };
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES libs
      make -j$NIX_BUILD_CORES -C misc mke2fs
      make -j$NIX_BUILD_CORES -C e2fsck e2fsck
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp misc/mke2fs e2fsck/e2fsck "$out/bin/"
      chmod 0755 "$out/bin/"*
      ln -sf mke2fs "$out/bin/mkfs.ext4"
      ln -sf mke2fs "$out/bin/mkfs.ext2"
      runHook postInstall
    '';
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # Perl 5.42 (pure wasm64 static via perl-cross; needed for PostgreSQL/OpenSSL/Linux builds).
  perl = (prev.perl.override {
    enableCrypt = false;
  }).overrideAttrs (old: {
    configureFlags =
      (lib.filter (f: f != "-Dd_gnulibc=define") (old.configureFlags or [ ]))
      ++ [
        "--disable-mod=re"
        "-Doptimize=-Os"
        "-Ud_gnulibc"
        "-Duserelocatableinc"
        "-Dcharsize=1"
        "-Dshortsize=2"
        "-Dintsize=4"
        "-Dlongsize=8"
        "-Dlonglongsize=8"
        "-Dptrsize=8"
        "-Ddoublesize=8"
        "-Dlongdblsize=16"
        "-Dsizesize=8"
        "-Dfpossize=16"
        "-Dlseeksize=8"
        "-Duidsize=4"
        "-Dgidsize=4"
        "-Dtimesize=8"
        "-Dbyteorder=12345678"
        "-Dlongdblkind=1"
      ];
    # perl-cross static builds link all XS modules into the perl binary (under auto/),
    # but installperl skips copying their arch-dir .pm wrappers (Cwd.pm, POSIX.pm,
    # Data/Dumper.pm, File/Spec.pm, Fcntl.pm, Scalar/Util.pm, ...). Copy any missing
    # pure-Perl .pm/.pl wrappers from the matching build-platform perl 5.42 tree
    # without overwriting wasm64's Config*.pm/pl, Errno.pm, CORE/, or auto/.
    postInstall = (old.postInstall or "") + ''
      wasm_arch_dir="$out/lib/perl5/${old.version}/wasm64-linux"
      if [ -d "$wasm_arch_dir" ]; then
        "${buildPkgs.python3}/bin/python3" - "${buildPkgs.perl.out}/lib/perl5/${old.version}" "$wasm_arch_dir" <<'PYEOF'
import os, shutil, sys
host_base, dst_root = sys.argv[1], sys.argv[2]
src_root = None
if os.path.isdir(host_base):
    for entry in sorted(os.listdir(host_base)):
        cand = os.path.join(host_base, entry)
        if (os.path.isdir(cand)
                and os.path.isfile(os.path.join(cand, "Config.pm"))
                and os.path.isfile(os.path.join(cand, "Cwd.pm"))):
            src_root = cand
            break
assert src_root, f"host perl arch dir with Cwd.pm not found under {host_base}"
skip_top = {"CORE", "auto", "Config.pm", "Config.pod", "Config_git.pl", "Config_heavy.pl", "Errno.pm"}
for dirpath, dirnames, filenames in os.walk(src_root):
    rel = os.path.relpath(dirpath, src_root)
    if rel == ".":
        dirnames[:] = [d for d in dirnames if d not in skip_top]
    for fn in filenames:
        if rel == "." and fn in skip_top:
            continue
        if not fn.endswith((".pm", ".pl", ".ix", ".al")):
            continue
        dst = os.path.join(dst_root, rel, fn) if rel != "." else os.path.join(dst_root, fn)
        if not os.path.exists(dst):
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(os.path.join(dirpath, fn), dst)
PYEOF
      fi
    '';
    doCheck = false;
  });

  # Ninja build system (pure wasm64 C++14, -fno-exceptions -fno-rtti).
  # Use CoW fork() on wasm64 instead of posix_spawn(CLONE_VM|CLONE_VFORK) so
  # `ninja -jN` distributes compile jobs across all online SMP CPUs.
  ninja = (prev.ninja.override {
    buildDocs = false;
  }).overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      python3 - src/subprocess-posix.cc <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
start = "  posix_spawn_file_actions_t action;"
end = "  if (!use_console_)\n    close(subproc_stdout_fd);"
assert start in s and end in s, "unexpected ninja src/subprocess-posix.cc"
i0 = s.index(start)
i1 = s.index(end, i0)
fork_block = """#ifdef __wasm__
  pid_ = fork();
  if (pid_ < 0)
    Fatal("fork: %s", strerror(errno));
  if (pid_ == 0) {
    sigprocmask(SIG_SETMASK, &set->old_mask_, NULL);
    if (!use_console_) {
      setpgid(0, 0);
      close(fd_);
      int devnull = open("/dev/null", O_RDONLY);
      if (devnull >= 0) {
        if (devnull != 0) {
          dup2(devnull, 0);
          close(devnull);
        }
      }
      dup2(subproc_stdout_fd, 1);
      dup2(subproc_stdout_fd, 2);
      close(subproc_stdout_fd);
    }
    const char* spawned_args[] = { "/bin/sh", "-c", command.c_str(), NULL };
    execve("/bin/sh", const_cast<char**>(spawned_args), environ);
    _exit(127);
  }
#else
""" + s[i0:i1] + "#endif\n"
open(p, "w").write(s[:i0] + fork_block + s[i1:])
PYEOF
    '';
    buildPhase = ''
      runHook preBuild
      CXX="$CXX_FOR_BUILD" AR="$AR_FOR_BUILD" \
      CFLAGS="$CFLAGS_FOR_BUILD" CXXFLAGS="$CXXFLAGS_FOR_BUILD" LDFLAGS="$LDFLAGS_FOR_BUILD" \
        python configure.py --bootstrap
      python configure.py --platform=linux --with-python=python3
      source rebuild_args
      runHook postBuild
    '';
    outputs = [ "out" ];
    doCheck = false;
  });

  # CMake 4.x (pure wasm64 C++17 with native Wasm EH and bundled vendored libs).
  cmake = (prev.cmake.override {
    isMinimalBuild = true;
    useSharedLibraries = false;
    useOpenSSL = false;
    buildDocs = false;
    uiToolkits = [ ];
  }).overrideAttrs (old: {
    nativeBuildInputs = [ buildPkgs.cmake buildPkgs.ninja ];
    buildInputs = [ ];
    cmakeFlags = [
      "-DCMAKE_SYSTEM_NAME=Linux"
      "-DCMAKE_SYSTEM_PROCESSOR=wasm64"
      "-DCMAKE_BUILD_TYPE=Release"
      "-DCMAKE_SKIP_RPATH=ON"
      "-DCMAKE_BUILD_WITH_INSTALL_RPATH=ON"
      "-DCMAKE_USE_OPENSSL=OFF"
      "-DBUILD_CursesDialog=OFF"
      "-DBUILD_QtDialog=OFF"
      "-DBUILD_TESTING=OFF"
      "-DCMake_BUILD_LTO=OFF"
      "-DKWSYS_LFS_WORKS=1"
      "-DKWSYS_LFS_WORKS__TRYRUN_OUTPUT="
      "-DHAVE_POLL_FINE_EXITCODE=0"
      "-DHAVE_POLL_FINE_EXITCODE__TRYRUN_OUTPUT="
      "-DHAVE_ICONV_libc_=1"
      "-DHAVE_ICONV_H=1"
      "-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY"
      "-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY"
    ];
    configurePhase = ''
      runHook preConfigure
      SYSROOT_INC="$(sed -n 's/.*REKERNEL_KIT="\([^"]*\)".*/\1/p' "$(command -v ${final.stdenv.cc.targetPrefix}cc)" | head -n1)/sysroot/include"
      cmake -G Ninja -S . -B build \
        -DCMAKE_C_COMPILER="${final.stdenv.cc.targetPrefix}cc" \
        -DCMAKE_CXX_COMPILER="${final.stdenv.cc.targetPrefix}c++" \
        -DCMAKE_AR="${final.stdenv.cc.targetPrefix}ar" \
        -DCMAKE_RANLIB="${final.stdenv.cc.targetPrefix}ranlib" \
        -DCMAKE_LINKER="${final.stdenv.cc.targetPrefix}ld" \
        -DICONV_INCLUDE_DIR="$SYSROOT_INC" \
        -DCMAKE_INSTALL_PREFIX="$out" \
        "''${cmakeFlags[@]}"
      runHook postConfigure
    '';
    buildPhase = ''
      runHook preBuild
      ninja -C build -j"$NIX_BUILD_CORES" cmake ctest cpack
      runHook postBuild
    '';
    preInstall = "";
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin" "$out/share/cmake-${lib.versions.majorMinor old.version}"
      cp build/bin/cmake build/bin/ctest build/bin/cpack "$out/bin/"
      chmod 0755 "$out/bin/"*
      cp -r Modules Templates Help "$out/share/cmake-${lib.versions.majorMinor old.version}/"
      printf '\n# wasm64 binaries are not ELF; skip RPATH relinking under Ninja.\nset(CMAKE_SKIP_RPATH ON)\n' \
        >> "$out/share/cmake-${lib.versions.majorMinor old.version}/Modules/Platform/Linux.cmake"
      runHook postInstall
    '';
    postInstall = "";
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });
}

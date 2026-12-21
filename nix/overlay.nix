# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Self-contained Nixpkgs cross-overlay for SMP wasm64-unknown-linux-musl
# unikernels (Process-Split COW fork() + Wasm SFI + zero ARM).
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
  # Our wasm64 sysroot's musl libc.a already provides iconv and Linux headers;
  # short-circuit nixpkgs' stock musl-iconv/linuxHeaders/bash so cross builds stay 100% on our sysroot.
  libiconv = buildPkgs.runCommand "wasm64-sysroot-iconv" { } ''
    mkdir -p "$out/include" "$out/lib"
  '';
  libiconvReal = final.libiconv;
  bashNonInteractive = buildPkgs.runCommand "wasm64-sh-stub" { } ''
    mkdir -p "$out/bin"
    ln -s /bin/sh "$out/bin/sh"
    ln -s /bin/bash "$out/bin/bash"
  '';
  bash = final.bashNonInteractive;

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

  # CPython 3 minimal (static musl build).
  python3Minimal = prev.python3Minimal.overrideAttrs (old: {
    postInstall = builtins.replaceStrings [ "rm -R " "rm $out" ] [ "rm -rf " "rm -f $out" ] (old.postInstall or "");
    allowedReferences = null;
    disallowedReferences = [ ];
    doCheck = false;
    doInstallCheck = false;
  });

  # Multi-process SMP PostgreSQL 17 (pure wasm64 userspace, Process-Split COW fork()).
  # Uses real MAP_SHARED anonymous mmap() for shared memory so postmaster, checkpointer,
  # bgwriter, walwriter, and forked worker backends share shared_buffers and LWLocks!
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
    lz4Support = false;
    zstdSupport = false;
    uringSupport = false;
    openssl = null;
    libxml2 = null;
    libxslt = null;
    readline = null;
    zlib = null;
  }).overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ buildPkgs.python3 ];
    postPatch = (old.postPatch or "") + ''
      sed -i 's/wasm32/wasm32 | wasm64/g' config/config.sub || true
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
    configureFlags = (old.configureFlags or [ ]) ++ [
      "--with-system-tzdata=/usr/share/zoneinfo"
      "--without-icu"
      "--without-readline"
      "--without-zlib"
      "--without-openssl"
      "--disable-rpath"
      "pgac_cv_snprintf_long_long_int_modifier=ll"
      "pgac_cv_snprintf_size_t_support=yes"
    ];
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES -C src/backend generated-headers
      make -j$NIX_BUILD_CORES -C src/port all
      make -j$NIX_BUILD_CORES -C src/common all
      make -j$NIX_BUILD_CORES -C src/backend postgres
      make -j$NIX_BUILD_CORES -C src/bin/initdb initdb
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin" "$out/share/postgresql"
      cp src/backend/postgres "$out/bin/postgres"
      cp src/bin/initdb/initdb "$out/bin/initdb"
      cp -r src/backend/catalog/*.bki src/backend/catalog/*.sql src/backend/utils/misc/*.sample src/backend/utils/misc/postgresql.conf.sample "$out/share/postgresql/" 2>/dev/null || true
      cp -r src/timezone/data "$out/share/postgresql/timezone" 2>/dev/null || true
      runHook postInstall
    '';
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });

  # Redis 8: pure wasm64 userspace with COW fork() BGSAVE and multi-FD host epoll/kqueue.
  redis = (prev.redis.override {
    withSystemd = false;
    useSystemJemalloc = false;
  }).overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      # LLVM 22 MCWasmStreamer does not implement local common symbols (.comm); use weak linkage.
      sed -i 's/__attribute__((__common__))/__attribute__((weak))/g; s/__attribute__((common))/__attribute__((weak))/g' src/redismodule.h
      sed -i 's/__attribute__ ((__common__))/__attribute__((weak))/g; s/__attribute__ ((common))/__attribute__((weak))/g' src/redismodule.h
      # Build only static libxxhash.a (wasm64 unikernels link statically, no .so),
      # and avoid xxhash.h picking Clang's <arm_neon.h> on wasm_simd128 via __has_include.
      sed -i 's/cd xxhash && $(MAKE) lib /cd xxhash \&\& $(MAKE) libxxhash.a /' deps/Makefile
      sed -i 's/defined(__wasm_simd128__) && XXH_HAS_INCLUDE(<arm_neon.h>)/0/' deps/xxhash/xxhash.h
      # unkernel lld/wasm --script appends .<uid> to output sections, preventing .tdata TLS matching.
      find src modules -name '*.c' -o -name '*.h' | xargs sed -i 's/\b__thread\b//g; s/\b_Thread_local\b//g'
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
    buildFlags = [ "redis-server" "redis-cli" ];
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

  # BusyBox: pure wasm64 static core POSIX userland (hush shell + standard applets).
  busybox = (prev.busybox.override {
    enableStatic = true;
    enableMinimal = false;
  }).overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ buildPkgs.perl buildPkgs.python3 ];
    configurePhase = ''
      runHook preConfigure
      make HOSTCC="${buildPkgs.stdenv.cc}/bin/cc" allnoconfig
      cat >> .config <<'BBEOF'
CONFIG_STATIC=y
CONFIG_NOMMU=y
CONFIG_FEATURE_PREFER_APPLETS=y
CONFIG_FEATURE_SH_STANDALONE=y
CONFIG_HUSH=y
CONFIG_SH_IS_HUSH=y
CONFIG_ASH=n
CONFIG_HUSH_BASH_COMPAT=y
CONFIG_HUSH_BRACE_EXPANSION=y
CONFIG_HUSH_HELP=y
CONFIG_HUSH_INTERACTIVE=y
CONFIG_HUSH_SAVEHISTORY=y
CONFIG_HUSH_JOB=n
CONFIG_HUSH_TICK=y
CONFIG_HUSH_IF=y
CONFIG_HUSH_LOOPS=y
CONFIG_HUSH_CASE=y
CONFIG_HUSH_FUNCTIONS=y
CONFIG_HUSH_LOCAL=y
CONFIG_HUSH_RANDOM_SUPPORT=y
CONFIG_HUSH_EXPORT=y
CONFIG_HUSH_EXPORT_N=y
CONFIG_HUSH_MODE_X=y
CONFIG_HUSH_SET=y
CONFIG_HUSH_UNSET=y
CONFIG_HUSH_ULIMIT=y
CONFIG_HUSH_UMASK=y
CONFIG_HUSH_GETOPTS=y
CONFIG_HUSH_MEMLEAK=n
CONFIG_HUSH_ECHO=y
CONFIG_HUSH_PRINTF=y
CONFIG_HUSH_TEST=y
CONFIG_HUSH_TYPE=y
CONFIG_HUSH_READ=y
CONFIG_HUSH_TIMES=y
CONFIG_HUSH_TRAP=y
CONFIG_HUSH_KILL=y
CONFIG_HUSH_WAIT=y
CONFIG_CAT=y
CONFIG_CHMOD=y
CONFIG_CHOWN=y
CONFIG_CP=y
CONFIG_CUT=y
CONFIG_DATE=y
CONFIG_DD=y
CONFIG_DF=y
CONFIG_DIRNAME=y
CONFIG_DU=y
CONFIG_ECHO=y
CONFIG_ENV=y
CONFIG_EXPR=y
CONFIG_FALSE=y
CONFIG_FIND=y
CONFIG_GREP=y
CONFIG_EGREP=y
CONFIG_FGREP=y
CONFIG_GZIP=y
CONFIG_GUNZIP=y
CONFIG_HEAD=y
CONFIG_ID=y
CONFIG_KILL=y
CONFIG_LN=y
CONFIG_LS=y
CONFIG_MD5SUM=y
CONFIG_MKDIR=y
CONFIG_MKTEMP=y
CONFIG_MV=y
CONFIG_PRINTF=y
CONFIG_PS=y
CONFIG_PWD=y
CONFIG_READLINK=y
CONFIG_REALPATH=y
CONFIG_RM=y
CONFIG_RMDIR=y
CONFIG_SED=y
CONFIG_SEQ=y
CONFIG_SHA256SUM=y
CONFIG_SLEEP=y
CONFIG_SORT=y
CONFIG_STAT=y
CONFIG_TAIL=y
CONFIG_TAR=y
CONFIG_FEATURE_TAR_CREATE=y
CONFIG_FEATURE_TAR_GZIP=y
CONFIG_TEE=y
CONFIG_TEST=y
CONFIG_TEST1=y
CONFIG_TEST2=y
CONFIG_TOUCH=y
CONFIG_TR=y
CONFIG_TRUE=y
CONFIG_UNAME=y
CONFIG_UNIQ=y
CONFIG_UNZIP=y
CONFIG_WC=y
CONFIG_WHICH=y
CONFIG_WHOAMI=y
CONFIG_XARGS=y
CONFIG_YES=y
CONFIG_MOUNT=y
CONFIG_UMOUNT=y
BBEOF
      yes "" | make HOSTCC="${buildPkgs.stdenv.cc}/bin/cc" oldconfig || true
      runHook postConfigure
    '';
    makeFlags = [
      "CC=${final.stdenv.cc.targetPrefix}cc"
      "LD=${final.stdenv.cc.targetPrefix}ld"
      "AR=${final.stdenv.cc.targetPrefix}ar"
      "STRIP=true"
      "HOSTCC=${buildPkgs.stdenv.cc}/bin/cc"
      "SKIP_STRIP=y"
    ];
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES $makeFlags busybox
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp busybox "$out/bin/busybox"
      runHook postInstall
    '';
    doCheck = false;
  });

  # Git: pure wasm64 static build with zlib, OpenSSL, and curl HTTPS transport.
  git = (prev.git.override {
    guiSupport = false;
    pythonSupport = false;
    perlSupport = false;
    nlsSupport = false;
    withManual = false;
    withLibsecret = false;
    withPCRE2 = false;
    sendEmailSupport = false;
    svnSupport = false;
  }).overrideAttrs (old: {
    configureFlags = [
      "--with-zlib=${final.zlib}"
      "--with-openssl=${final.openssl}"
      "--with-curl=${final.curl}"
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
      "NO_MMAP=YesPlease"
      "NO_PTHREADS="
      "NEEDS_SSL_WITH_CURL=YesPlease"
      "ZLIB_PATH=${final.zlib}"
      "OPENSSLDIR=${final.openssl}"
      "CURLDIR=${final.curl}"
      "CURL_LDFLAGS=-L${final.curl}/lib -lcurl -L${final.openssl}/lib -lssl -lcrypto -L${final.zlib}/lib -lz"
      "prefix=${placeholder "out"}"
    ];
    buildFlags = [ "git" "git-remote-http" ];
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin" "$out/libexec/git-core"
      cp git "$out/bin/git"
      cp git-remote-http "$out/libexec/git-core/git-remote-http"
      ln -sf git-remote-http "$out/libexec/git-core/git-remote-https"
      runHook postInstall
    '';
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

  # GNU findutils (find + xargs patched to use fork-free posix_spawnp on wasm64).
  findutils = prev.findutils.overrideAttrs (old: {
    buildInputs = [ ];
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ buildPkgs.python3 ];
    postPatch = (old.postPatch or "") + ''
      python3 - xargs/xargs.c find/exec.c <<'PYEOF'
import sys

xp, fp = sys.argv[1], sys.argv[2]

spawn_hdr = (
    "#include <spawn.h>\n"
    "int posix_spawn_file_actions_addchdir_np(posix_spawn_file_actions_t *, const char *);\n"
    "int posix_spawn_file_actions_addfchdir_np(posix_spawn_file_actions_t *, int);\n"
)

xs = open(xp).read()
if "__wasm64__" not in xs:
    needle = "while ((child = fork ()) < 0 && errno == EAGAIN && procs_executing)"
    assert needle in xs, "could not find fork() in xargs.c"
    inject = """#ifdef __wasm64__
      {
        extern char **environ;
        posix_spawn_file_actions_t fa;
        int sp_err;
        posix_spawn_file_actions_init (&fa);
        if (!open_tty && !keep_stdin)
          posix_spawn_file_actions_addopen (&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        if (bc_args_exceed_testing_limit (argv))
          sp_err = E2BIG;
        else
          sp_err = posix_spawnp (&child, argv[0], &fa, NULL, argv, environ);
        posix_spawn_file_actions_destroy (&fa);
        close (fd[0]);
        close (fd[1]);
        if (sp_err != 0)
          {
            if (sp_err == E2BIG)
              return 0;
            error (0, sp_err, "%s", argv[0]);
            exit (sp_err == ENOENT ? XARGS_EXIT_COMMAND_NOT_FOUND : XARGS_EXIT_COMMAND_CANNOT_BE_RUN);
          }
        add_proc (child);
        return 1;
      }
#endif
      """ + needle
    open(xp, "w").write(spawn_hdr + xs.replace(needle, inject, 1))

fs = open(fp).read()
if "__wasm64__" not in fs:
    needle = "  child_pid = fork ();"
    end_needle = "  while (waitpid (child_pid, &(execp->last_child_status), 0) == (pid_t) -1)"
    i0 = fs.index(needle)
    i1 = fs.index(end_needle, i0)
    orig = fs[i0:i1]
    repl = """#ifdef __wasm64__
  {
    extern char **environ;
    posix_spawn_file_actions_t fa;
    int sp_err;
    posix_spawn_file_actions_init (&fa);
    if (execp->close_stdin)
      posix_spawn_file_actions_addopen (&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (execp->wd_for_exec)
      {
        if (execp->wd_for_exec->desc >= 0)
          posix_spawn_file_actions_addfchdir_np (&fa, execp->wd_for_exec->desc);
        else if (execp->wd_for_exec->name)
          posix_spawn_file_actions_addchdir_np (&fa, execp->wd_for_exec->name);
      }
    if (bc_args_exceed_testing_limit (argv))
      sp_err = E2BIG;
    else
      sp_err = posix_spawnp (&child_pid, argv[0], &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy (&fa);
    if (sp_err != 0)
      {
        error (0, sp_err, "%s", safely_quote_err_filename (0, argv[0]));
        state.exit_status = EXIT_FAILURE;
        return 0;
      }
  }
#else
""" + orig + "#endif\n\n"
    open(fp, "w").write(spawn_hdr + fs[:i0] + repl + fs[i1:])
PYEOF
    '';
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

  # GNU make (fork-free posix_spawn).
  gnumake = (prev.gnumake.override {
    guileSupport = false;
  }).overrideAttrs (old: {
    configureFlags = gnuCrossConfigureFlags ++ [
      "--disable-nls"
      "--without-guile"
      "--enable-posix-spawn"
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
    outputs = [ "out" ];
    doCheck = false;
    doInstallCheck = false;
  });
}

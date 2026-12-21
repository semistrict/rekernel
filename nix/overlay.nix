# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Self-contained Nixpkgs cross-overlay for SMP wasm64-unknown-linux-musl
# unikernels (Process-Split COW fork() + Wasm SFI + zero ARM).
final: prev:
let
  lib = final.lib;
  buildPkgs = final.buildPackages;
in
{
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
}

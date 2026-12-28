# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# unkernel's guest programs that a browser or Node.js host's services need, as programs
# that the kernel runs from files.
{
  # unkernel's `guest/src/`.
  guestSrc,
}:
{
  # From `mkDistroPkgs`.
  pkgsWasm64,
}:
pkgsWasm64.stdenv.mkDerivation {
  pname = "rekernel-guest-tools";
  version = "0.3.0";
  src = guestSrc;

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild
    # kwjs: runs JavaScript with the host's engine (`node`).
    # kwwasi: runs wasm32-wasip1 programs with the host's engine.
    # kwexecd: starts commands for the host.
    for tool in kwjs kwwasi kwexecd; do
      $CC -O2 -Wall -Werror "$tool.c" -o "$tool"
    done
    # kwbox 9p NAME MOUNTPOINT [ro] + kwbox cmd sync NAME... (and host command symlinks).
    $CC -O2 -Wall -Werror -D_GNU_SOURCE -Dmain=kw9p_main -c kw9p.c -o kw9p.o
    $CC -O2 -Wall -Werror -Dmain=kwcmd_main -c kwcmd.c -o kwcmd.o
    $CC -O2 -Wall -Werror "${./kwbox.c}" kw9p.o kwcmd.o -o kwbox
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin"
    cp kwjs kwwasi kwexecd kwbox "$out/bin/"
    ln -s kwjs "$out/bin/node"
    runHook postInstall
  '';
}

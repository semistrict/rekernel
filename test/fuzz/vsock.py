# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Packets for a machine's AF_VSOCK device, most of which are wrong."""

import random
import socket
import struct
import threading

# struct virtio_vsock_hdr: from and to whom, ports, length, type, operation, flags, and credit.
HEADER = struct.Struct("<QQIIIHHIII")
HOST, GUEST = 2, 3


def a_packet(rng: random.Random, step: int) -> bytes:
    kind = step % 5
    if kind == 0:
        payload = rng.randbytes(rng.randint(0, 512))
        header = HEADER.pack(
            rng.choice([HOST, GUEST, 0, 2**64 - 1]), rng.choice([HOST, GUEST, 99]),
            rng.randint(0, 65535), rng.choice([1022, 5432, 0, 65535]), len(payload), rng.choice([1, 0, 2, 65535]),
            rng.randint(0, 12), rng.randint(0, 7), rng.choice([0, 65536, 2**32 - 1]), rng.randint(0, 2**32 - 1),
        )
        return struct.pack("<I", len(header) + len(payload)) + header + payload
    if kind == 1:
        # It says that there is more than there is.
        header = HEADER.pack(HOST, GUEST, 5000, 1022, 4096, 1, 5, 0, 65536, 0)
    elif kind == 2:
        header = HEADER.pack(HOST, GUEST, rng.randint(1, 999), 1022, 0, 1, rng.choice([3, 6, 7]), 0, 0, 0)
    else:
        header = HEADER.pack(HOST, GUEST, 100001, 1022, 0, 1, 6, 0, 262144, 0)
    return struct.pack("<I", len(header)) + header


class Blaster:
    """The other end of a machine's --vsock-fd, for as long as the machine runs: `with Blaster(rng) as fd`."""

    def __init__(self, rng: random.Random) -> None:
        self.rng = rng
        self.mine, self.of_machine = socket.socketpair()
        self.is_over = threading.Event()

    def __enter__(self) -> int:
        for work in (self.write, self.read):
            threading.Thread(target=work, daemon=True).start()
        return self.of_machine.fileno()

    def __exit__(self, *_: object) -> None:
        self.is_over.set()
        self.mine.shutdown(socket.SHUT_RDWR)
        self.mine.close()
        self.of_machine.close()

    def write(self) -> None:
        step = 0
        try:
            while not self.is_over.wait(0.001):
                step += 1
                # A length that no packet has ends it.
                if step > 200 and self.rng.random() < 0.01:
                    self.mine.sendall(struct.pack("<I", self.rng.choice([0, 1, 43, 600_000])))
                    return
                self.mine.sendall(a_packet(self.rng, step))
        except OSError:
            pass  # the machine is gone

    def read(self) -> None:
        """A machine that sends more than is read waits."""
        try:
            while self.mine.recv(1 << 20):
                pass
        except OSError:
            pass

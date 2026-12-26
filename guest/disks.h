// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
#ifndef REKERNEL_GUEST_DISKS_H
#define REKERNEL_GUEST_DISKS_H

/* Mounts the disks that the environment names. 0, or -1 if one of them cannot be mounted, which it has said. */
int rk_mount_disks(void);

/* Writes back what the programs wrote. The machine may end then. */
void rk_unmount_disks(void);

#endif

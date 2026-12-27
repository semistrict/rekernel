// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
#ifndef REKERNEL_GUEST_NET_H
#define REKERNEL_GUEST_NET_H

/* The guest's in the network that the host makes for it: runtime/kwnet_broker.zig, unkernel/js/core/net.ts. */
#define RK_NET_ADDRESS "10.0.2.15"
#define RK_NET_GATEWAY "10.0.2.2"

/* Gives eth0 (kwnet) its address in a network of 256, and the way out if @gateway is not NULL. No device, no network. */
void rk_net_up(const char *address, const char *gateway);

#endif

// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The network of the guest: eth0, whose other end is the host's. The kernel has made the loopback interface.

#include "net.h"

#include <arpa/inet.h>
#include <net/if.h>
#include <net/route.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#define DEVICE "eth0"

static struct sockaddr address_of(const char *text)
{
	struct sockaddr_in in = { .sin_family = AF_INET };
	struct sockaddr address;

	(void)inet_pton(AF_INET, text, &in.sin_addr);
	memcpy(&address, &in, sizeof(address));
	return address;
}

static int start_device(int s, const char *address)
{
	struct ifreq request = { .ifr_name = DEVICE };

	request.ifr_addr = address_of(address);
	if (ioctl(s, SIOCSIFADDR, &request))
		return -1;
	request.ifr_netmask = address_of("255.255.255.0");
	if (ioctl(s, SIOCSIFNETMASK, &request) || ioctl(s, SIOCGIFFLAGS, &request))
		return -1;
	request.ifr_flags |= IFF_UP;
	return ioctl(s, SIOCSIFFLAGS, &request);
}

void rk_net_up(const char *address, const char *gateway)
{
	struct rtentry route = { .rt_flags = RTF_UP | RTF_GATEWAY, .rt_dev = (char *)DEVICE };
	int s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);

	if (s < 0)
		return;
	if (!start_device(s, address) && gateway) {
		route.rt_dst = route.rt_genmask = address_of("0.0.0.0");
		route.rt_gateway = address_of(gateway);
		(void)ioctl(s, SIOCADDRT, &route);
	}
	close(s);
}

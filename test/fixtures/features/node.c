// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// A node of `rekernel cluster`. The first, whose address is 10.0.0.1, adds up what the others send it, each over a connection of its own, and
// answers each time with the sum so far, which depends on the order in which the messages arrive.
#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include "child.h"

enum { PORT = 7000, MESSAGES = 20, MAX_NODES = 16 };

static int fail(const char *what)
{
	perror(what);
	return 1;
}

static int serve(int others)
{
	struct sockaddr_in here = { .sin_family = AF_INET, .sin_port = htons(PORT) };
	int listener = socket(AF_INET, SOCK_STREAM, 0);
	struct pollfd clients[MAX_NODES];
	uint64_t sum = 1;
	int left = others;

	if (listener < 0 || bind(listener, (struct sockaddr *)&here, sizeof(here)) || listen(listener, others))
		return fail("listen");
	for (int i = 0; i < others; i++) {
		clients[i] = (struct pollfd){ .fd = accept(listener, NULL, NULL), .events = POLLIN };
		if (clients[i].fd < 0)
			return fail("accept");
	}
	while (left > 0) {
		if (poll(clients, others, -1) < 0)
			return fail("poll");
		for (int i = 0; i < others; i++) {
			uint64_t number;
			ssize_t length;

			if (!clients[i].revents)
				continue;
			length = recv(clients[i].fd, &number, sizeof(number), MSG_WAITALL);
			if (length == 0) {
				close(clients[i].fd);
				clients[i].fd = -1;
				left--;
				continue;
			}
			if (length != sizeof(number))
				return fail("recv");
			sum = sum * 31 + number;
			if (send(clients[i].fd, &sum, sizeof(sum), 0) != sizeof(sum))
				return fail("send");
		}
	}
	printf("sum %016llx\n", (unsigned long long)sum);
	return 0;
}

static int ask(int node)
{
	struct sockaddr_in server = { .sin_family = AF_INET, .sin_port = htons(PORT) };
	uint64_t answer = 0;
	int fd;

	inet_pton(AF_INET, "10.0.0.1", &server.sin_addr);
	for (int attempt = 0;; attempt++) {
		fd = socket(AF_INET, SOCK_STREAM, 0);
		if (fd < 0)
			return fail("socket");
		if (!connect(fd, (struct sockaddr *)&server, sizeof(server)))
			break;
		if (attempt == 1000)
			return fail("connect");
		// The first may not listen yet.
		close(fd);
		usleep(1000);
	}
	for (uint64_t i = 0; i < MESSAGES; i++) {
		uint64_t number = (uint64_t)node << 32 | i;

		if (send(fd, &number, sizeof(number), 0) != sizeof(number))
			return fail("send");
		if (recv(fd, &answer, sizeof(answer), MSG_WAITALL) != sizeof(answer))
			return fail("recv");
	}
	close(fd);
	printf("last answer %016llx\n", (unsigned long long)answer);
	return 0;
}

static int take_part(void)
{
	int id = atoi(getenv("REKERNEL_NODE_ID"));

	return id == 0 ? serve(atoi(getenv("REKERNEL_CLUSTER_NODES")) - 1) : ask(id);
}

int main(void)
{
	const char *id = getenv("REKERNEL_NODE_ID"), *count = getenv("REKERNEL_CLUSTER_NODES");
	int status;

	if (!id || !count || atoi(count) > MAX_NODES)
		return 2;
	status = in_child(take_part);
	if (!status)
		puts("PASS");
	return status;
}

// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Starts no other program.
#include "report.h"

int main(int argc, char **argv)
{
	return report(argc == 1 && argv[0][0] == '/');
}

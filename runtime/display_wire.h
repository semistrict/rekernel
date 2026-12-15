/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Shared wire/SHM definitions for rekernel kwfb + kwinput display bridge. */
#ifndef REKERNEL_DISPLAY_WIRE_H
#define REKERNEL_DISPLAY_WIRE_H

#include <stdint.h>

#define RK_DISPLAY_SHM_MAGIC 0x524b4642u /* "RKFB" */
#define RK_DISPLAY_SHM_VERSION 1u
#define RK_DISPLAY_MAX_PIXELS_BYTES (4u * 1024u * 1024u)
#define RK_DISPLAY_SHM_TOTAL_BYTES (64u + RK_DISPLAY_MAX_PIXELS_BYTES)

#define RK_FOURCC_XRGB8888 0x34325258u /* 'XR24' */
#define RK_FOURCC_ARGB8888 0x34325241u /* 'AR24' */

#define RK_INPUT_DEV_KEYBOARD 0u
#define RK_INPUT_DEV_MOUSE    1u
#define RK_INPUT_DEV_TABLET   2u

#define RK_EV_SYN 0u
#define RK_EV_KEY 1u
#define RK_EV_REL 2u
#define RK_EV_ABS 3u

#define RK_SYN_REPORT 0u
#define RK_REL_X      0u
#define RK_REL_Y      1u
#define RK_REL_WHEEL  8u
#define RK_ABS_X      0u
#define RK_ABS_Y      1u
#define RK_ABS_MAX    32767

#define RK_BTN_LEFT   0x110u
#define RK_BTN_RIGHT  0x111u
#define RK_BTN_MIDDLE 0x112u

struct rk_input_event {
    uint16_t dev;
    uint16_t type;
    uint16_t code;
    uint16_t pad;
    int32_t value;
};

struct rk_display_shm_hdr {
    uint32_t magic;
    uint32_t version;
    uint32_t req_width;
    uint32_t req_height;
    uint32_t req_dpi;
    uint32_t attached;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t format;
    uint32_t seq;
    uint32_t input_mask;
    uint32_t want_close;
    uint32_t _pad[3];
};

#ifdef __APPLE__
#include <sys/types.h>
int rekernel_display_run_macos(void *shm_base, int ev_fd, pid_t child_pid, const char *title);
#endif

extern uint16_t rk_mac_keycode_to_linux(uint16_t vk);

#endif

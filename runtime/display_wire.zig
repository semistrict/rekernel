// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Shared wire/SHM structures, validation, PNG screenshot encoder, and
// macOS virtual-keycode -> Linux evdev KEY_* translation for kwfb + kwinput.

const std = @import("std");
const c = std.c;

pub const DISPLAY_SHM_MAGIC: u32 = 0x524b4642; // "RKFB"
pub const DISPLAY_SHM_VERSION: u32 = 1;
pub const DISPLAY_MAX_PIXELS_BYTES: usize = 4 * 1024 * 1024;
pub const DISPLAY_SHM_HDR_BYTES: usize = 64;
pub const DISPLAY_SHM_TOTAL_BYTES: usize = DISPLAY_SHM_HDR_BYTES + DISPLAY_MAX_PIXELS_BYTES;

pub const FOURCC_XRGB8888: u32 = 0x34325258; // 'XR24'
pub const FOURCC_ARGB8888: u32 = 0x34325241; // 'AR24'

pub const INPUT_DEV_KEYBOARD: u16 = 0;
pub const INPUT_DEV_MOUSE: u16 = 1;
pub const INPUT_DEV_TABLET: u16 = 2;

pub const EV_SYN: u16 = 0;
pub const EV_KEY: u16 = 1;
pub const EV_REL: u16 = 2;
pub const EV_ABS: u16 = 3;

pub const KwInputEvent = extern struct {
    dev: u16,
    type: u16,
    code: u16,
    pad: u16 = 0,
    value: i32,
};

pub const DisplayShmHdr = extern struct {
    magic: u32 = DISPLAY_SHM_MAGIC,
    version: u32 = DISPLAY_SHM_VERSION,
    req_width: u32 = 1024,
    req_height: u32 = 768,
    req_dpi: u32 = 96,
    attached: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    format: u32 = FOURCC_XRGB8888,
    seq: u32 = 0,
    input_mask: u32 = 0,
    want_close: u32 = 0,
    _pad: [3]u32 = .{ 0, 0, 0 },
};

comptime {
    if (@sizeOf(KwInputEvent) != 12) @compileError("KwInputEvent must be 12 bytes");
    if (@sizeOf(DisplayShmHdr) != DISPLAY_SHM_HDR_BYTES) @compileError("DisplayShmHdr must be 64 bytes");
}

pub const DisplayModeReq = struct {
    width: u32 = 1024,
    height: u32 = 768,
    dpi: u32 = 96,
};

/// Parse a display mode spec such as "1024x768", "1280x800@144", or "".
pub fn parseDisplaySpec(raw: []const u8) ?DisplayModeReq {
    if (raw.len == 0) return .{};
    var main_part = raw;
    var dpi: u32 = 96;
    if (std.mem.indexOfScalar(u8, raw, '@')) |at| {
        main_part = raw[0..at];
        const dpi_str = raw[at + 1 ..];
        if (dpi_str.len == 0) return null;
        dpi = std.fmt.parseInt(u32, dpi_str, 10) catch return null;
        if (dpi < 32 or dpi > 600) return null;
    }
    const x_pos = std.mem.indexOfAny(u8, main_part, "xX") orelse return null;
    const w_str = main_part[0..x_pos];
    const h_str = main_part[x_pos + 1 ..];
    if (w_str.len == 0 or h_str.len == 0) return null;
    const w = std.fmt.parseInt(u32, w_str, 10) catch return null;
    const h = std.fmt.parseInt(u32, h_str, 10) catch return null;
    if (w < 64 or w > 4096 or h < 64 or h > 4096) return null;
    return .{ .width = w, .height = h, .dpi = dpi };
}

/// Strictly validate guest `wasm_driver_fb_attach` arguments against guest RAM and SHM cap.
pub fn validateFbAttach(
    pixels: u64,
    width: u32,
    height: u32,
    stride: u32,
    format: u32,
    mem_size: u64,
) ?u64 {
    if (format != FOURCC_XRGB8888 and format != FOURCC_ARGB8888) return null;
    if (width == 0 or height == 0 or width > 4096 or height > 4096) return null;
    const min_stride = @as(u64, width) * 4;
    if (@as(u64, stride) < min_stride) return null;
    if ((pixels & 3) != 0) return null;
    const total = @as(u64, stride) * @as(u64, height);
    if (total == 0 or total > DISPLAY_MAX_PIXELS_BYTES) return null;
    if (pixels > mem_size or total > mem_size - pixels) return null;
    return total;
}

/// Compute `width_mm << 16 | height_mm` returned by `wasm_driver_fb_attach`.
pub fn physicalMmPacked(width: u32, height: u32, dpi: u32) u32 {
    if (width == 0 or height == 0 or dpi == 0) return 0;
    const w_mm = std.math.clamp((@as(u64, width) * 254 + @as(u64, dpi) * 5) / (@as(u64, dpi) * 10), 1, 0xffff);
    const h_mm = std.math.clamp((@as(u64, height) * 254 + @as(u64, dpi) * 5) / (@as(u64, dpi) * 10), 1, 0xffff);
    return (@as(u32, @intCast(w_mm)) << 16) | @as(u32, @intCast(h_mm));
}

/// Translate macOS Carbon/HIToolbox virtual keycode (kVK_*) to Linux evdev KEY_*.
/// Returns 0 for unmapped keycodes.
pub fn macKeyCodeToLinux(vk: u16) u16 {
    return switch (vk) {
        // Letters (ANSI)
        0x00 => 30, // kVK_ANSI_A -> KEY_A
        0x0B => 48, // kVK_ANSI_B -> KEY_B
        0x08 => 46, // kVK_ANSI_C -> KEY_C
        0x02 => 32, // kVK_ANSI_D -> KEY_D
        0x0E => 18, // kVK_ANSI_E -> KEY_E
        0x03 => 33, // kVK_ANSI_F -> KEY_F
        0x05 => 34, // kVK_ANSI_G -> KEY_G
        0x04 => 35, // kVK_ANSI_H -> KEY_H
        0x22 => 23, // kVK_ANSI_I -> KEY_I
        0x26 => 36, // kVK_ANSI_J -> KEY_J
        0x28 => 37, // kVK_ANSI_K -> KEY_K
        0x25 => 38, // kVK_ANSI_L -> KEY_L
        0x2E => 50, // kVK_ANSI_M -> KEY_M
        0x2D => 49, // kVK_ANSI_N -> KEY_N
        0x1F => 24, // kVK_ANSI_O -> KEY_O
        0x23 => 25, // kVK_ANSI_P -> KEY_P
        0x0C => 16, // kVK_ANSI_Q -> KEY_Q
        0x0F => 19, // kVK_ANSI_R -> KEY_R
        0x01 => 31, // kVK_ANSI_S -> KEY_S
        0x11 => 20, // kVK_ANSI_T -> KEY_T
        0x20 => 22, // kVK_ANSI_U -> KEY_U
        0x09 => 47, // kVK_ANSI_V -> KEY_V
        0x0D => 17, // kVK_ANSI_W -> KEY_W
        0x07 => 45, // kVK_ANSI_X -> KEY_X
        0x10 => 21, // kVK_ANSI_Y -> KEY_Y
        0x06 => 44, // kVK_ANSI_Z -> KEY_Z

        // Digits row
        0x12 => 2, // 1 -> KEY_1
        0x13 => 3, // 2 -> KEY_2
        0x14 => 4, // 3 -> KEY_3
        0x15 => 5, // 4 -> KEY_4
        0x17 => 6, // 5 -> KEY_5
        0x16 => 7, // 6 -> KEY_6
        0x1A => 8, // 7 -> KEY_7
        0x1C => 9, // 8 -> KEY_8
        0x19 => 10, // 9 -> KEY_9
        0x1D => 11, // 0 -> KEY_0

        // Punctuation & whitespace
        0x1B => 12, // Minus -> KEY_MINUS
        0x18 => 13, // Equal -> KEY_EQUAL
        0x33 => 14, // Delete (Backspace) -> KEY_BACKSPACE
        0x30 => 15, // Tab -> KEY_TAB
        0x21 => 26, // LeftBracket -> KEY_LEFTBRACE
        0x1E => 27, // RightBracket -> KEY_RIGHTBRACE
        0x24 => 28, // Return -> KEY_ENTER
        0x29 => 39, // Semicolon -> KEY_SEMICOLON
        0x27 => 40, // Quote -> KEY_APOSTROPHE
        0x32 => 41, // Grave -> KEY_GRAVE
        0x2A => 43, // Backslash -> KEY_BACKSLASH
        0x2B => 51, // Comma -> KEY_COMMA
        0x2F => 52, // Period -> KEY_DOT
        0x2C => 53, // Slash -> KEY_SLASH
        0x31 => 57, // Space -> KEY_SPACE
        0x35 => 1, // Escape -> KEY_ESC

        // Modifiers
        0x3B => 29, // Control -> KEY_LEFTCTRL
        0x3E => 97, // RightControl -> KEY_RIGHTCTRL
        0x38 => 42, // Shift -> KEY_LEFTSHIFT
        0x3C => 54, // RightShift -> KEY_RIGHTSHIFT
        0x3A => 56, // Option -> KEY_LEFTALT
        0x3D => 100, // RightOption -> KEY_RIGHTALT
        0x37 => 125, // Command -> KEY_LEFTMETA
        0x36 => 126, // RightCommand -> KEY_RIGHTMETA
        0x39 => 58, // CapsLock -> KEY_CAPSLOCK

        // Function keys
        0x7A => 59, // F1
        0x78 => 60, // F2
        0x63 => 61, // F3
        0x76 => 62, // F4
        0x60 => 63, // F5
        0x61 => 64, // F6
        0x62 => 65, // F7
        0x64 => 66, // F8
        0x65 => 67, // F9
        0x6D => 68, // F10
        0x67 => 87, // F11
        0x6F => 88, // F12

        // Navigation & editing
        0x73 => 102, // Home -> KEY_HOME
        0x7E => 103, // UpArrow -> KEY_UP
        0x74 => 104, // PageUp -> KEY_PAGEUP
        0x7B => 105, // LeftArrow -> KEY_LEFT
        0x7C => 106, // RightArrow -> KEY_RIGHT
        0x77 => 107, // End -> KEY_END
        0x7D => 108, // DownArrow -> KEY_DOWN
        0x79 => 109, // PageDown -> KEY_PAGEDOWN
        0x75 => 111, // ForwardDelete -> KEY_DELETE

        // Keypad
        0x52 => 82, // KP0
        0x53 => 79, // KP1
        0x54 => 80, // KP2
        0x55 => 81, // KP3
        0x56 => 75, // KP4
        0x57 => 76, // KP5
        0x58 => 77, // KP6
        0x59 => 71, // KP7
        0x5B => 72, // KP8
        0x5C => 73, // KP9
        0x41 => 83, // KPDecimal -> KEY_KPDOT
        0x43 => 55, // KPMultiply -> KEY_KPASTERISK
        0x45 => 78, // KPPlus -> KEY_KPPLUS
        0x4B => 98, // KPDivide -> KEY_KPSLASH
        0x4C => 96, // KPEnter -> KEY_KPENTER
        0x4E => 74, // KPMinus -> KEY_KPMINUS
        0x51 => 117, // KPEquals -> KEY_KPEQUAL
        0x47 => 69, // KPClear -> KEY_NUMLOCK

        // ISO section key
        0x0A => 86, // kVK_ISO_Section -> KEY_102ND
        else => 0,
    };
}

fn writeAllFd(fd: c_int, buf: []const u8) bool {
    var off: usize = 0;
    while (off < buf.len) {
        const n = c.write(fd, buf.ptr + off, buf.len - off);
        if (n < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn crc32Update(crc_in: u32, data: []const u8) u32 {
    var crc = crc_in;
    for (data) |b| {
        crc ^= b;
        var bit: u4 = 0;
        while (bit < 8) : (bit += 1) {
            if ((crc & 1) != 0) {
                crc = (crc >> 1) ^ 0xedb88320;
            } else {
                crc >>= 1;
            }
        }
    }
    return crc;
}

fn writePngChunk(fd: c_int, chunk_type: *const [4]u8, payload: []const u8) bool {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(payload.len), .big);
    if (!writeAllFd(fd, &len_be)) return false;
    if (!writeAllFd(fd, chunk_type)) return false;
    if (payload.len > 0 and !writeAllFd(fd, payload)) return false;
    var crc: u32 = 0xffff_ffff;
    crc = crc32Update(crc, chunk_type);
    crc = crc32Update(crc, payload);
    crc ^= 0xffff_ffff;
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc, .big);
    return writeAllFd(fd, &crc_be);
}

/// Write an XRGB8888/ARGB8888 (little-endian BGRX) framebuffer as a valid uncompressed
/// 24-bit RGB PNG file to `fd` (zero external dependencies, zero heap allocations).
pub fn writeFramebufferPngFd(fd: c_int, pixels: []const u8, width: u32, height: u32, stride: u32) bool {
    if (width == 0 or height == 0 or width > 4096 or height > 4096) return false;
    if (@as(u64, stride) < @as(u64, width) * 4) return false;
    if (@as(u64, stride) * @as(u64, height) > pixels.len) return false;

    const sig = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };
    if (!writeAllFd(fd, &sig)) return false;

    // IHDR: width, height, bit_depth=8, color_type=2 (RGB), compression=0, filter=0, interlace=0
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = 2;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    if (!writePngChunk(fd, "IHDR", &ihdr)) return false;

    // Stream IDAT using stored (uncompressed) DEFLATE blocks — one block per scanline.
    // Scanline length = 1 (filter byte 0) + width * 3 <= 12289 bytes (fits in 16-bit DEFLATE stored block!).
    const row_len: usize = 1 + @as(usize, width) * 3;
    const idat_payload_len: u64 = 2 + @as(u64, height) * (5 + @as(u64, row_len)) + 4;
    if (idat_payload_len > std.math.maxInt(u32)) return false;

    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(idat_payload_len), .big);
    if (!writeAllFd(fd, &len_be)) return false;
    if (!writeAllFd(fd, "IDAT")) return false;
    var idat_crc: u32 = crc32Update(0xffff_ffff, "IDAT");

    // zlib header: CMF=0x78, FLG=0x01
    const zhdr = [_]u8{ 0x78, 0x01 };
    if (!writeAllFd(fd, &zhdr)) return false;
    idat_crc = crc32Update(idat_crc, &zhdr);

    var s1: u32 = 1;
    var s2: u32 = 0;
    var row_buf: [1 + 4096 * 3]u8 = undefined;

    for (0..height) |y| {
        const is_last: u8 = if (y + 1 == height) 1 else 0;
        const blen: u16 = @intCast(row_len);
        const nlen: u16 = ~blen;
        var bhdr: [5]u8 = undefined;
        bhdr[0] = is_last; // BFINAL=is_last, BTYPE=00 (stored)
        std.mem.writeInt(u16, bhdr[1..3], blen, .little);
        std.mem.writeInt(u16, bhdr[3..5], nlen, .little);
        if (!writeAllFd(fd, &bhdr)) return false;
        idat_crc = crc32Update(idat_crc, &bhdr);

        row_buf[0] = 0; // filter None
        const src_row = pixels[y * @as(usize, stride) ..];
        var x: usize = 0;
        while (x < width) : (x += 1) {
            // Little-endian XRGB8888: byte 0 = B, byte 1 = G, byte 2 = R, byte 3 = X
            row_buf[1 + x * 3 + 0] = src_row[x * 4 + 2]; // R
            row_buf[1 + x * 3 + 1] = src_row[x * 4 + 1]; // G
            row_buf[1 + x * 3 + 2] = src_row[x * 4 + 0]; // B
        }
        const row_slice = row_buf[0..row_len];
        if (!writeAllFd(fd, row_slice)) return false;
        idat_crc = crc32Update(idat_crc, row_slice);
        for (row_slice) |b| {
            s1 += b;
            if (s1 >= 65521) s1 -= 65521;
            s2 += s1;
            if (s2 >= 65521) s2 -= 65521;
        }
    }

    const adler: u32 = (s2 << 16) | s1;
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler, .big);
    if (!writeAllFd(fd, &adler_be)) return false;
    idat_crc = crc32Update(idat_crc, &adler_be) ^ 0xffff_ffff;

    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, idat_crc, .big);
    if (!writeAllFd(fd, &crc_be)) return false;

    return writePngChunk(fd, "IEND", &.{});
}

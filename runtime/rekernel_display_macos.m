/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 rekernel contributors
 *
 * Native macOS Cocoa/AppKit Display Window for rekernel (`--display [WxH]`).
 * Runs ONLY in the pre-sandbox parent host process (never inside the Seatbelt-
 * sandboxed guest VM child):
 *   - Reads XRGB8888/ARGB8888 frames from the 4 MiB MAP_SHARED display SHM
 *   - Blits directly via CoreGraphics + CALayer at up to 60 Hz (zero pixel swizzle)
 *   - Translates NSEvent keyboard/mouse/tablet/scroll events into 12-byte Linux
 *     kwinput evdev events sent over the pre-opened AF_UNIX socketpair
 *   - Exits cleanly when the sandboxed VM child terminates or the user closes
 *     the window.
 */

#ifdef __APPLE__

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include "display_wire.h"

/* Write an atomic batch of 12-byte rk_input_event structs over a nonblocking
 * AF_UNIX SOCK_STREAM without ever leaving a partial event in the stream. */
static void send_events_nb(int fd, const struct rk_input_event *evs, size_t count) {
    if (fd < 0 || count == 0) return;
    const uint8_t *p = (const uint8_t *)evs;
    size_t total = count * sizeof(struct rk_input_event);
    ssize_t first = write(fd, p, total);
    if (first <= 0) return; /* EAGAIN/EPIPE before writing anything: safe to drop batch */
    size_t off = (size_t)first;
    while (off < total) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int pr = poll(&pfd, 1, 50);
        if (pr <= 0) {
            if (pr < 0 && errno == EINTR) continue;
            break;
        }
        ssize_t n = write(fd, p + off, total - off);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            break;
        }
        if (n == 0) break;
        off += (size_t)n;
    }
}

@interface RKDisplayView : NSView {
@public
    struct rk_display_shm_hdr *_hdr;
    const uint8_t *_pixels;
    int _evFd;
    uint32_t _fbW;
    uint32_t _fbH;
    uint8_t _keysDown[256];
    uint8_t _btnDown[3];
    int32_t _lastAbsX;
    int32_t _lastAbsY;
    NSTrackingArea *_trackArea;
    CGColorSpaceRef _colorSpace;
}
- (instancetype)initWithFrame:(NSRect)frame
                          hdr:(struct rk_display_shm_hdr *)hdr
                       pixels:(const uint8_t *)pixels
                         evFd:(int)evFd;
- (void)presentFrameData:(NSData *)copy width:(uint32_t)w height:(uint32_t)h stride:(uint32_t)stride;
- (void)releaseAllInputs;
@end

@implementation RKDisplayView

- (instancetype)initWithFrame:(NSRect)frame
                          hdr:(struct rk_display_shm_hdr *)hdr
                       pixels:(const uint8_t *)pixels
                         evFd:(int)evFd {
    self = [super initWithFrame:frame];
    if (self) {
        _hdr = hdr;
        _pixels = pixels;
        _evFd = evFd;
        _fbW = hdr && hdr->req_width ? hdr->req_width : 1024u;
        _fbH = hdr && hdr->req_height ? hdr->req_height : 768u;
        _lastAbsX = -1;
        _lastAbsY = -1;
        memset(_keysDown, 0, sizeof(_keysDown));
        memset(_btnDown, 0, sizeof(_btnDown));
        _colorSpace = CGColorSpaceCreateDeviceRGB();
        self.wantsLayer = YES;
        self.layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        self.layer.contentsGravity = kCAGravityResizeAspect;
        self.layer.magnificationFilter = kCAFilterLinear;
        self.layer.minificationFilter = kCAFilterLinear;
    }
    return self;
}

- (void)dealloc {
    if (_colorSpace) CGColorSpaceRelease(_colorSpace);
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (BOOL)isFlipped {
    return NO;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackArea) [self removeTrackingArea:_trackArea];
    _trackArea = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:(NSTrackingMouseMoved | NSTrackingActiveAlways |
                      NSTrackingInVisibleRect)
               owner:self
            userInfo:nil];
    [self addTrackingArea:_trackArea];
}

- (void)presentFrameData:(NSData *)copy width:(uint32_t)w height:(uint32_t)h stride:(uint32_t)stride {
    if (!copy || w == 0 || h == 0 || w > 4096 || h > 4096) return;
    if ((uint64_t)stride < (uint64_t)w * 4ull) return;
    uint64_t total = (uint64_t)stride * (uint64_t)h;
    if (total > RK_DISPLAY_MAX_PIXELS_BYTES || copy.length < (NSUInteger)total) return;
    _fbW = w;
    _fbH = h;
    CGDataProviderRef prov = CGDataProviderCreateWithCFData((__bridge CFDataRef)copy);
    if (!prov) return;
    /* XRGB8888 little-endian = BGRX bytes -> native Apple Silicon 32-bit little skip-first. */
    CGBitmapInfo bmi = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst);
    CGImageRef img = CGImageCreate(w, h, 8, 32, stride, _colorSpace, bmi, prov, NULL, false,
                                   kCGRenderingIntentDefault);
    CGDataProviderRelease(prov);
    if (img) {
        self.layer.contents = (__bridge id)img;
        CGImageRelease(img);
    }
}

- (uint32_t)inputMask {
    if (!_hdr) return 0;
    return atomic_load_explicit((_Atomic uint32_t *)&_hdr->input_mask, memory_order_acquire);
}

- (void)sendKeyCode:(uint16_t)linuxKey down:(BOOL)down {
    if (linuxKey == 0 || linuxKey >= 256) return;
    uint32_t mask = [self inputMask];
    if (down) {
        if ((mask & (1u << RK_INPUT_DEV_KEYBOARD)) == 0) return;
        if (_keysDown[linuxKey]) return;
        _keysDown[linuxKey] = 1;
    } else {
        if (!_keysDown[linuxKey]) return;
        _keysDown[linuxKey] = 0;
    }
    struct rk_input_event evs[2] = {
        { RK_INPUT_DEV_KEYBOARD, RK_EV_KEY, linuxKey, 0, down ? 1 : 0 },
        { RK_INPUT_DEV_KEYBOARD, RK_EV_SYN, RK_SYN_REPORT, 0, 0 },
    };
    send_events_nb(_evFd, evs, 2);
}

- (void)keyDown:(NSEvent *)event {
    if (event.isARepeat) return;
    uint16_t lk = rk_mac_keycode_to_linux((uint16_t)event.keyCode);
    [self sendKeyCode:lk down:YES];
}

- (void)keyUp:(NSEvent *)event {
    uint16_t lk = rk_mac_keycode_to_linux((uint16_t)event.keyCode);
    [self sendKeyCode:lk down:NO];
}

- (void)flagsChanged:(NSEvent *)event {
    NSEventModifierFlags flags = event.modifierFlags;
    uint16_t vk = (uint16_t)event.keyCode;
    uint16_t lk = rk_mac_keycode_to_linux(vk);
    if (lk == 0) return;
    BOOL down = NO;
    switch (vk) {
        case 0x38: /* Left Shift */
        case 0x3C: /* Right Shift */
            down = (flags & NSEventModifierFlagShift) != 0;
            break;
        case 0x3B: /* Left Control */
        case 0x3E: /* Right Control */
            down = (flags & NSEventModifierFlagControl) != 0;
            break;
        case 0x3A: /* Left Option */
        case 0x3D: /* Right Option */
            down = (flags & NSEventModifierFlagOption) != 0;
            break;
        case 0x37: /* Left Command */
        case 0x36: /* Right Command */
            down = (flags & NSEventModifierFlagCommand) != 0;
            break;
        case 0x39: /* CapsLock */
            down = (flags & NSEventModifierFlagCapsLock) != 0;
            break;
        default:
            down = !_keysDown[lk];
            break;
    }
    [self sendKeyCode:lk down:down];
}

- (void)sendPointerEvent:(NSEvent *)event {
    uint32_t mask = [self inputMask];
    if (mask & (1u << RK_INPUT_DEV_TABLET)) {
        NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
        NSRect b = self.bounds;
        if (b.size.width <= 0 || b.size.height <= 0) return;
        double imgX = 0.0, imgY = 0.0, imgW = b.size.width, imgH = b.size.height;
        if (_fbW > 0 && _fbH > 0) {
            double fbAspect = (double)_fbW / (double)_fbH;
            double viewAspect = b.size.width / b.size.height;
            if (viewAspect > fbAspect) {
                imgW = b.size.height * fbAspect;
                imgX = (b.size.width - imgW) * 0.5;
            } else {
                imgH = b.size.width / fbAspect;
                imgY = (b.size.height - imgH) * 0.5;
            }
        }
        double nx = (p.x - imgX) / imgW;
        double ny = 1.0 - ((p.y - imgY) / imgH);
        if (nx < 0.0) nx = 0.0;
        if (nx > 1.0) nx = 1.0;
        if (ny < 0.0) ny = 0.0;
        if (ny > 1.0) ny = 1.0;
        int32_t ax = (int32_t)(nx * (double)(RK_ABS_MAX + 1));
        int32_t ay = (int32_t)(ny * (double)(RK_ABS_MAX + 1));
        if (ax > RK_ABS_MAX) ax = RK_ABS_MAX;
        if (ay > RK_ABS_MAX) ay = RK_ABS_MAX;
        struct rk_input_event evs[3];
        size_t n = 0;
        if (ax != _lastAbsX) {
            evs[n++] = (struct rk_input_event){ RK_INPUT_DEV_TABLET, RK_EV_ABS, RK_ABS_X, 0, ax };
            _lastAbsX = ax;
        }
        if (ay != _lastAbsY) {
            evs[n++] = (struct rk_input_event){ RK_INPUT_DEV_TABLET, RK_EV_ABS, RK_ABS_Y, 0, ay };
            _lastAbsY = ay;
        }
        if (n > 0) {
            evs[n++] = (struct rk_input_event){ RK_INPUT_DEV_TABLET, RK_EV_SYN, RK_SYN_REPORT, 0, 0 };
            send_events_nb(_evFd, evs, n);
        }
    } else if (mask & (1u << RK_INPUT_DEV_MOUSE)) {
        int32_t dx = (int32_t)event.deltaX;
        int32_t dy = (int32_t)event.deltaY;
        struct rk_input_event evs[3];
        size_t n = 0;
        if (dx != 0) evs[n++] = (struct rk_input_event){ RK_INPUT_DEV_MOUSE, RK_EV_REL, RK_REL_X, 0, dx };
        if (dy != 0) evs[n++] = (struct rk_input_event){ RK_INPUT_DEV_MOUSE, RK_EV_REL, RK_REL_Y, 0, dy };
        if (n > 0) {
            evs[n++] = (struct rk_input_event){ RK_INPUT_DEV_MOUSE, RK_EV_SYN, RK_SYN_REPORT, 0, 0 };
            send_events_nb(_evFd, evs, n);
        }
    }
}

- (void)sendButtonIndex:(int)idx linuxCode:(uint16_t)code down:(BOOL)down event:(NSEvent *)event {
    if (event) [self sendPointerEvent:event];
    uint32_t mask = [self inputMask];
    uint16_t dev = (mask & (1u << RK_INPUT_DEV_TABLET))
                       ? RK_INPUT_DEV_TABLET
                       : ((mask & (1u << RK_INPUT_DEV_MOUSE)) ? RK_INPUT_DEV_MOUSE : 0xffffu);
    if (dev == 0xffffu) return;
    if (down) {
        if (_btnDown[idx]) return;
        _btnDown[idx] = 1;
    } else {
        if (!_btnDown[idx]) return;
        _btnDown[idx] = 0;
    }
    struct rk_input_event evs[2] = {
        { dev, RK_EV_KEY, code, 0, down ? 1 : 0 },
        { dev, RK_EV_SYN, RK_SYN_REPORT, 0, 0 },
    };
    send_events_nb(_evFd, evs, 2);
}

- (void)mouseMoved:(NSEvent *)event { [self sendPointerEvent:event]; }
- (void)mouseDragged:(NSEvent *)event { [self sendPointerEvent:event]; }
- (void)rightMouseDragged:(NSEvent *)event { [self sendPointerEvent:event]; }
- (void)otherMouseDragged:(NSEvent *)event { [self sendPointerEvent:event]; }

- (void)mouseDown:(NSEvent *)event { [self sendButtonIndex:0 linuxCode:RK_BTN_LEFT down:YES event:event]; }
- (void)mouseUp:(NSEvent *)event { [self sendButtonIndex:0 linuxCode:RK_BTN_LEFT down:NO event:event]; }
- (void)rightMouseDown:(NSEvent *)event { [self sendButtonIndex:1 linuxCode:RK_BTN_RIGHT down:YES event:event]; }
- (void)rightMouseUp:(NSEvent *)event { [self sendButtonIndex:1 linuxCode:RK_BTN_RIGHT down:NO event:event]; }
- (void)otherMouseDown:(NSEvent *)event { [self sendButtonIndex:2 linuxCode:RK_BTN_MIDDLE down:YES event:event]; }
- (void)otherMouseUp:(NSEvent *)event { [self sendButtonIndex:2 linuxCode:RK_BTN_MIDDLE down:NO event:event]; }

- (void)scrollWheel:(NSEvent *)event {
    uint32_t mask = [self inputMask];
    uint16_t dev = (mask & (1u << RK_INPUT_DEV_TABLET))
                       ? RK_INPUT_DEV_TABLET
                       : ((mask & (1u << RK_INPUT_DEV_MOUSE)) ? RK_INPUT_DEV_MOUSE : 0xffffu);
    if (dev == 0xffffu) return;
    double dy = event.scrollingDeltaY;
    if (dy == 0.0) return;
    int32_t clicks = (dy > 0.0) ? 1 : -1;
    struct rk_input_event evs[2] = {
        { dev, RK_EV_REL, RK_REL_WHEEL, 0, clicks },
        { dev, RK_EV_SYN, RK_SYN_REPORT, 0, 0 },
    };
    send_events_nb(_evFd, evs, 2);
}

- (void)releaseAllInputs {
    for (uint16_t k = 1; k < 256; k++) {
        if (_keysDown[k]) [self sendKeyCode:k down:NO];
    }
    if (_btnDown[0]) [self sendButtonIndex:0 linuxCode:RK_BTN_LEFT down:NO event:nil];
    if (_btnDown[1]) [self sendButtonIndex:1 linuxCode:RK_BTN_RIGHT down:NO event:nil];
    if (_btnDown[2]) [self sendButtonIndex:2 linuxCode:RK_BTN_MIDDLE down:NO event:nil];
}

@end

@interface RKDisplayController : NSObject <NSWindowDelegate> {
@public
    struct rk_display_shm_hdr *_hdr;
    RKDisplayView *_view;
    NSWindow *_window;
    NSString *_baseTitle;
    pid_t _childPid;
    uint32_t _lastSeq;
    uint32_t _lastW;
    uint32_t _lastH;
    int _childExitCode;
    BOOL _childExited;
    NSTimer *_timer;
}
- (void)onTick:(NSTimer *)timer;
@end

@implementation RKDisplayController

- (void)onTick:(NSTimer *)timer {
    (void)timer;
    if (_childPid > 0 && !_childExited) {
        int st = 0;
        pid_t r = waitpid(_childPid, &st, WNOHANG);
        if (r == _childPid) {
            _childExited = YES;
            if (WIFEXITED(st)) _childExitCode = WEXITSTATUS(st);
            else if (WIFSIGNALED(st)) _childExitCode = 128 + WTERMSIG(st);
            else _childExitCode = 1;
            [_timer invalidate];
            _timer = nil;
            [NSApp stop:nil];
            /* Post dummy event so [NSApp run] exits immediately. */
            NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                             location:NSZeroPoint
                                        modifierFlags:0
                                            timestamp:0
                                         windowNumber:0
                                              context:nil
                                              subtype:0
                                                data1:0
                                                data2:0];
            [NSApp postEvent:ev atStart:YES];
            return;
        }
    }

    if (!_hdr) return;
    uint32_t attached = atomic_load_explicit((_Atomic uint32_t *)&_hdr->attached, memory_order_acquire);
    if (!attached) return;
    /* Seqlock read: even seq indicates a consistent snapshot in SHM. */
    for (int attempt = 0; attempt < 3; attempt++) {
        uint32_t seq1 = atomic_load_explicit((_Atomic uint32_t *)&_hdr->seq, memory_order_acquire);
        if ((seq1 & 1u) != 0u || seq1 == _lastSeq) return;
        uint32_t w = atomic_load_explicit((_Atomic uint32_t *)&_hdr->width, memory_order_relaxed);
        uint32_t h = atomic_load_explicit((_Atomic uint32_t *)&_hdr->height, memory_order_relaxed);
        uint32_t stride = atomic_load_explicit((_Atomic uint32_t *)&_hdr->stride, memory_order_relaxed);
        if (w < 64 || h < 64 || w > 4096 || h > 4096) return;
        if ((uint64_t)stride < (uint64_t)w * 4ull) return;
        uint64_t total = (uint64_t)stride * (uint64_t)h;
        if (total > RK_DISPLAY_MAX_PIXELS_BYTES) return;
        NSData *copy = [NSData dataWithBytes:_view->_pixels length:(NSUInteger)total];
        atomic_thread_fence(memory_order_acquire);
        uint32_t seq2 = atomic_load_explicit((_Atomic uint32_t *)&_hdr->seq, memory_order_acquire);
        if (seq1 != seq2) continue;
        _lastSeq = seq2;
        if (w != _lastW || h != _lastH) {
            _lastW = w;
            _lastH = h;
            [_window setContentSize:NSMakeSize((CGFloat)w, (CGFloat)h)];
            [_window setTitle:[NSString stringWithFormat:@"%@ — %ux%u", _baseTitle, w, h]];
        }
        [_view presentFrameData:copy width:w height:h stride:stride];
        return;
    }
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    [_view releaseAllInputs];
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [_view releaseAllInputs];
    if (_hdr) {
        atomic_store_explicit((_Atomic uint32_t *)&_hdr->want_close, 1u, memory_order_release);
    }
    if (_childPid > 0 && !_childExited) {
        kill(_childPid, SIGTERM);
        for (int i = 0; i < 25; i++) {
            int st = 0;
            if (waitpid(_childPid, &st, WNOHANG) == _childPid) {
                _childExited = YES;
                _childExitCode = WIFEXITED(st) ? WEXITSTATUS(st) : 0;
                break;
            }
            usleep(20000);
        }
        if (!_childExited) {
            kill(_childPid, SIGKILL);
            int st = 0;
            waitpid(_childPid, &st, 0);
            _childExited = YES;
            _childExitCode = 0;
        }
    }
    [_timer invalidate];
    _timer = nil;
    [NSApp stop:nil];
}

@end

int rekernel_display_run_macos(void *shm_base, int ev_fd, pid_t child_pid, const char *title) {
    if (!shm_base) return 255;
    int fl = fcntl(ev_fd, F_GETFL, 0);
    if (fl >= 0) fcntl(ev_fd, F_SETFL, fl | O_NONBLOCK);

    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        struct rk_display_shm_hdr *hdr = (struct rk_display_shm_hdr *)shm_base;
        const uint8_t *pixels = (const uint8_t *)shm_base + sizeof(struct rk_display_shm_hdr);

        uint32_t init_w = hdr->req_width ? hdr->req_width : 1024u;
        uint32_t init_h = hdr->req_height ? hdr->req_height : 768u;
        NSRect rect = NSMakeRect(0, 0, (CGFloat)init_w, (CGFloat)init_h);
        NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        NSWindow *win = [[NSWindow alloc] initWithContentRect:rect
                                                    styleMask:style
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        NSString *baseTitle = title && title[0]
                                  ? [NSString stringWithUTF8String:title]
                                  : @"rekernel Display";
        [win setTitle:baseTitle];
        [win center];

        RKDisplayView *view = [[RKDisplayView alloc] initWithFrame:rect
                                                               hdr:hdr
                                                            pixels:pixels
                                                              evFd:ev_fd];
        [win setContentView:view];
        [win makeFirstResponder:view];

        RKDisplayController *ctrl = [[RKDisplayController alloc] init];
        ctrl->_hdr = hdr;
        ctrl->_view = view;
        ctrl->_window = win;
        ctrl->_baseTitle = baseTitle;
        ctrl->_childPid = child_pid;
        ctrl->_lastSeq = 0;
        ctrl->_lastW = init_w;
        ctrl->_lastH = init_h;
        ctrl->_childExitCode = 0;
        ctrl->_childExited = NO;
        [win setDelegate:ctrl];

        ctrl->_timer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0)
                                                        target:ctrl
                                                      selector:@selector(onTick:)
                                                      userInfo:nil
                                                       repeats:YES];
        [[NSRunLoop currentRunLoop] addTimer:ctrl->_timer forMode:NSRunLoopCommonModes];

        [win makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        [NSApp run];

        int rc = ctrl->_childExitCode;
        return rc;
    }
}

#endif

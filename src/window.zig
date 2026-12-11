//! The control centre's one window: a Wayland connection, an xdg toplevel
//! with WayStep's own frame (xdg-decoration, server side), shared-memory
//! buffers, and the pointer and keyboard. The contents are painted in
//! logical pixels and shown at the output's scale the way WayStep shows
//! its own panels: each logical pixel becomes the device pixels it
//! covers, then text, lines and images are drawn again at device pixels.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const font = toolkit.font;

const gpa = std.heap.c_allocator;

/// What the window tells the application.
pub const Handler = struct {
    ctx: *anyopaque,
    /// Paint the whole window into `frame`, `width` x `height` logical
    /// pixels.
    paint: *const fn (ctx: *anyopaque, frame: *Frame) void,
    input: *const fn (ctx: *anyopaque, ev: Input) void,
    /// Paint what lies over everything, such as an open pop-up menu, and
    /// return its rectangle (x, y, w, h), or null when there is nothing.
    /// On a scaled output its text and images are drawn after the window's,
    /// so the window's text cannot show through it.
    overlay: *const fn (ctx: *anyopaque, frame: *Frame) ?[4]i32,
};

pub const Mods = toolkit.widgets.Mods;

pub const Input = union(enum) {
    motion: struct { x: i32, y: i32 },
    leave,
    press: struct { x: i32, y: i32, button: u32, time: u32 },
    release: struct { x: i32, y: i32, button: u32 },
    /// Wheel notches, positive downwards.
    scroll: struct { x: i32, y: i32, steps: i32 },
    key: struct { sym: u32, mods: Mods, utf8: []const u8 },
};

/// An image drawn at device pixels into a logical rectangle after the
/// canvas is scaled.
const Picture = struct { image: *toolkit.raster.Image, x: i32, y: i32, w: i32, h: i32 };

/// What a paint draws into: the logical canvas, and images to draw at
/// device pixels.
pub const Frame = struct {
    cv: font.Canvas,
    scale: f32,
    pictures: std.ArrayList(Picture) = .empty,

    /// Draws `img` scaled to the logical rectangle of `cv` (the frame's
    /// canvas or one cut from it), sharp on scaled outputs. Takes a
    /// reference to `img`.
    pub fn image(f: *Frame, cv: font.Canvas, img: *toolkit.raster.Image, x: i32, y: i32, w: i32, h: i32) void {
        if (w <= 0 or h <= 0) return;
        if (f.scale == 1) {
            drawImage(cv, img, x, y, w, h);
            return;
        }
        f.pictures.append(gpa, .{ .image = img.retain(), .x = x, .y = y, .w = w, .h = h }) catch {};
    }
};

/// `img` scaled to w x h device pixels at (x, y) on `cv`, clipped.
fn drawImage(cv: font.Canvas, img: *toolkit.raster.Image, x: i32, y: i32, w: i32, h: i32) void {
    const scaled = scaledImage(img, w, h) orelse return;
    toolkit.raster.toCanvas(scaled, cv.pixels, cv.width, cv.height, x, y);
}

/// Images scaled to a size other than their own, kept while each frame
/// draws them, so a preview or thumbnail is not scaled again on every
/// repaint. Each entry holds a reference to its source, so a source's
/// address cannot be reused while it is a key. Main thread only.
const Scaled = struct { src: *toolkit.raster.Image, w: i32, h: i32, img: *toolkit.raster.Image, used: bool };
var scaled_cache: std.ArrayList(Scaled) = .empty;

/// `img` at w x h, owned by `img` or the cache.
fn scaledImage(img: *toolkit.raster.Image, w: i32, h: i32) ?*toolkit.raster.Image {
    if (img.width == w and img.height == h) return img;
    for (scaled_cache.items) |*e| if (e.src == img and e.w == w and e.h == h) {
        e.used = true;
        return e.img;
    };
    const scaled = toolkit.raster.smoothScaleImage(img, @intCast(w), @intCast(h), .mitchell) catch return null;
    scaled_cache.append(gpa, .{ .src = img.retain(), .w = w, .h = h, .img = scaled, .used = true }) catch {
        img.release();
        scaled.release();
        return null;
    };
    return scaled;
}

/// Drops the scaled images the frame just presented did not draw.
fn sweepScaled() void {
    var i: usize = 0;
    while (i < scaled_cache.items.len) {
        const e = &scaled_cache.items[i];
        if (e.used) {
            e.used = false;
            i += 1;
            continue;
        }
        e.src.release();
        e.img.release();
        _ = scaled_cache.swapRemove(i);
    }
}

pub const Window = struct {
    display: *c.struct_wl_display,
    registry: *c.struct_wl_registry,
    compositor: ?*c.struct_wl_compositor = null,
    shm: ?*c.struct_wl_shm = null,
    seat: ?*c.struct_wl_seat = null,
    wm_base: ?*c.struct_xdg_wm_base = null,
    deco_manager: ?*c.struct_zxdg_decoration_manager_v1 = null,
    viewporter: ?*c.struct_wp_viewporter = null,
    fractional_manager: ?*c.struct_wp_fractional_scale_manager_v1 = null,
    cursor_shape_manager: ?*c.struct_wp_cursor_shape_manager_v1 = null,
    /// wlr-output-management, for the Displays page: its global name and
    /// version, bound by whoever uses it.
    output_manager_name: u32 = 0,
    output_manager_version: u32 = 0,

    surface: ?*c.struct_wl_surface = null,
    xdg_surface: ?*c.struct_xdg_surface = null,
    toplevel: ?*c.struct_xdg_toplevel = null,
    decoration: ?*c.struct_zxdg_toplevel_decoration_v1 = null,
    viewport: ?*c.struct_wp_viewport = null,
    fractional: ?*c.struct_wp_fractional_scale_v1 = null,

    pointer: ?*c.struct_wl_pointer = null,
    keyboard: ?*c.struct_wl_keyboard = null,
    cursor_device: ?*c.struct_wp_cursor_shape_device_v1 = null,
    xkb: ?*c.struct_xkb_context = null,
    keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,
    mods: Mods = .{},
    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    scroll_acc: f64 = 0,

    /// Key repeat: the timer, the key held and the rate.
    repeat_fd: i32 = -1,
    repeat_key: u32 = 0,
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,

    /// The size the window is laid out at, before the zoom.
    width: i32,
    height: i32,
    /// How much the layout is enlarged on screen, for a font larger than
    /// it was laid out for (see `setZoom`).
    zoom: f32 = 1,
    /// The largest size the compositor said the window should be; zero
    /// when it said none.
    bounds: [2]i32 = .{ 0, 0 },
    /// The preferred scale: from fractional-scale (in 120ths), else the
    /// integer preferred buffer scale.
    scale120: u32 = 120,
    configured: bool = false,
    closed: bool = false,
    dirty: bool = true,
    frame_pending: bool = false,

    handler: Handler,
    buffers: [2]Buffer = .{ .{}, .{} },

    const Buffer = struct {
        wl: ?*c.struct_wl_buffer = null,
        data: []u8 = &.{},
        width: i32 = 0,
        height: i32 = 0,
        busy: bool = false,
    };

    pub fn connect(handler: Handler, title: [:0]const u8, app_id: [:0]const u8, width: i32, height: i32) !*Window {
        const display = c.wl_display_connect(null) orelse return error.NoWaylandDisplay;
        const w = try gpa.create(Window);
        w.* = .{
            .display = display,
            .registry = c.wl_display_get_registry(display) orelse return error.NoRegistry,
            .handler = handler,
            .width = width,
            .height = height,
        };
        _ = c.wl_registry_add_listener(w.registry, &registry_listener, w);
        _ = c.wl_display_roundtrip(display);
        if (w.compositor == null or w.shm == null or w.wm_base == null) return error.MissingGlobals;
        w.xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
        w.repeat_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);

        const surface = c.wl_compositor_create_surface(w.compositor.?) orelse return error.NoSurface;
        w.surface = surface;
        _ = c.wl_surface_add_listener(surface, &surface_listener, w);
        w.xdg_surface = c.xdg_wm_base_get_xdg_surface(w.wm_base.?, surface);
        _ = c.xdg_surface_add_listener(w.xdg_surface.?, &xdg_surface_listener, w);
        w.toplevel = c.xdg_surface_get_toplevel(w.xdg_surface.?);
        _ = c.xdg_toplevel_add_listener(w.toplevel.?, &toplevel_listener, w);
        c.xdg_toplevel_set_title(w.toplevel.?, title.ptr);
        c.xdg_toplevel_set_app_id(w.toplevel.?, app_id.ptr);
        w.setSize();
        if (w.deco_manager) |m| {
            w.decoration = c.zxdg_decoration_manager_v1_get_toplevel_decoration(m, w.toplevel.?);
            c.zxdg_toplevel_decoration_v1_set_mode(w.decoration.?, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
        }
        if (w.viewporter) |v| w.viewport = c.wp_viewporter_get_viewport(v, surface);
        if (w.fractional_manager) |m| if (w.viewport != null) {
            w.fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(m, surface);
            _ = c.wp_fractional_scale_v1_add_listener(w.fractional.?, &fractional_listener, w);
        };
        c.wl_surface_commit(surface);
        _ = c.wl_display_roundtrip(display);
        return w;
    }

    /// The scale the layout is drawn at: the output's, times the zoom.
    pub fn scale(w: *const Window) f32 {
        // Without a viewport only whole scales can be shown, unzoomed.
        if (w.viewport == null) return @floatFromInt(@max(1, (w.scale120 + 119) / 120));
        return @as(f32, @floatFromInt(w.scale120)) / 120 * w.zoom;
    }

    /// The zoom up to `z`, in quarter steps and at least 1, at which the
    /// window still fits the compositor's bounds; `z` without a viewport
    /// is 1, as no zoom can be shown.
    pub fn fitZoom(w: *const Window, z: f32) f32 {
        if (w.viewport == null) return 1;
        var fit = z;
        for ([2]i32{ w.width, w.height }, w.bounds) |size, bound| if (bound > 0) {
            fit = @min(fit, @floor(@as(f32, @floatFromInt(bound)) / @as(f32, @floatFromInt(size)) * 4) / 4);
        };
        return @max(1, fit);
    }

    /// Enlarges the layout by `z` on screen, growing the window to fit,
    /// as a larger font needs. Needs a viewport; without one the layout
    /// is shown as it is.
    pub fn setZoom(w: *Window, z: f32) void {
        if (w.viewport == null or z == w.zoom) return;
        w.zoom = z;
        w.setSize();
        w.dirty = true;
    }

    /// The window's size on screen.
    fn surfaceSize(w: *const Window) [2]i32 {
        const z = if (w.viewport == null) 1 else w.zoom;
        return .{
            @intFromFloat(@round(@as(f32, @floatFromInt(w.width)) * z)),
            @intFromFloat(@round(@as(f32, @floatFromInt(w.height)) * z)),
        };
    }

    /// Lays the window out at a new size, as for a new font.
    pub fn resize(w: *Window, width: i32, height: i32) void {
        if (width == w.width and height == w.height) return;
        w.width = width;
        w.height = height;
        w.setSize();
        w.dirty = true;
    }

    /// Fixes the window's size on screen.
    fn setSize(w: *Window) void {
        const sz = w.surfaceSize();
        c.xdg_toplevel_set_min_size(w.toplevel.?, sz[0], sz[1]);
        c.xdg_toplevel_set_max_size(w.toplevel.?, sz[0], sz[1]);
    }

    /// A file descriptor polled with the window's, such as a timerfd or an
    /// eventfd: when it is readable, its 8-byte count is read and
    /// `ready` runs with the handler's context. A `raw` one, such as a
    /// socket, is left for `ready` to read; a negative one is not polled.
    pub const Watch = struct { fd: i32, ready: *const fn (ctx: *anyopaque) void, raw: bool = false };

    /// Runs until the window is closed, polling `watches` too.
    pub fn run(w: *Window, comptime n_watches: usize, watches: [n_watches]Watch) void {
        while (!w.closed) {
            if (w.dirty and w.configured and !w.frame_pending) w.present();
            while (c.wl_display_prepare_read(w.display) != 0) _ = c.wl_display_dispatch_pending(w.display);
            _ = c.wl_display_flush(w.display);
            var fds: [2 + n_watches]c.struct_pollfd = undefined;
            fds[0] = .{ .fd = c.wl_display_get_fd(w.display), .events = c.POLLIN, .revents = 0 };
            fds[1] = .{ .fd = w.repeat_fd, .events = c.POLLIN, .revents = 0 };
            for (watches, 2..) |wa, i| fds[i] = .{ .fd = wa.fd, .events = c.POLLIN, .revents = 0 };
            const n = c.poll(&fds, fds.len, -1);
            if (n < 0) {
                c.wl_display_cancel_read(w.display);
                if (std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
                return;
            }
            if (fds[0].revents & c.POLLIN != 0) {
                if (c.wl_display_read_events(w.display) != 0) return;
            } else c.wl_display_cancel_read(w.display);
            if (fds[0].revents & (c.POLLERR | c.POLLHUP) != 0) return;
            if (c.wl_display_dispatch_pending(w.display) < 0) return;
            if (fds[1].revents & c.POLLIN != 0) w.repeatFired();
            for (watches, 2..) |wa, i| if (fds[i].revents & c.POLLIN != 0) {
                var count: u64 = 0;
                if (!wa.raw) _ = c.read(wa.fd, &count, 8);
                wa.ready(w.handler.ctx);
            };
        }
    }

    pub fn redraw(w: *Window) void {
        w.dirty = true;
    }

    fn present(w: *Window) void {
        w.dirty = false;
        defer sweepScaled();
        const s = w.scale();
        const lw: u32 = @intCast(w.width);
        const lh: u32 = @intCast(w.height);
        const pixels = gpa.alloc(u8, @as(usize, lw) * lh * 4) catch return;
        defer gpa.free(pixels);
        @memset(pixels, 0xff);
        var log: font.DeviceLog = .{ .gpa = gpa };
        defer log.deinit();
        var frame: Frame = .{ .cv = .{ .width = lw, .height = lh, .pixels = pixels, .log = if (s != 1) &log else null }, .scale = s };
        defer {
            for (frame.pictures.items) |p| p.image.release();
            frame.pictures.deinit(gpa);
        }
        w.handler.paint(w.handler.ctx, &frame);

        const dw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(lw)) * s));
        const dh: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(lh)) * s));
        const buf = w.buffer(dw, dh) orelse return;
        if (s == 1) {
            _ = w.handler.overlay(w.handler.ctx, &frame);
            toXrgb(buf.data, pixels);
        } else {
            const dev = gpa.alloc(u8, buf.data.len) catch return;
            defer gpa.free(dev);
            const all = [4]i32{ 0, 0, w.width, w.height };
            const cv: font.Canvas = .{ .width = @intCast(dw), .height = @intCast(dh), .pixels = dev, .scale = s };
            finish(&frame, &log, pixels, lw, lh, cv, all);
            // The overlay: painted on the logical canvas with a log of its
            // own, then shown over the finished window.
            for (frame.pictures.items) |p| p.image.release();
            frame.pictures.clearRetainingCapacity();
            var olog: font.DeviceLog = .{ .gpa = gpa };
            defer olog.deinit();
            frame.cv.log = &olog;
            if (w.handler.overlay(w.handler.ctx, &frame)) |r| finish(&frame, &olog, pixels, lw, lh, cv, r);
            toXrgb(buf.data, dev);
        }
        const surface = w.surface.?;
        c.wl_surface_attach(surface, buf.wl, 0, 0);
        if (w.viewport) |v| {
            const sz = w.surfaceSize();
            c.wp_viewport_set_destination(v, sz[0], sz[1]);
        } else {
            c.wl_surface_set_buffer_scale(surface, @intFromFloat(s));
        }
        c.wl_surface_damage_buffer(surface, 0, 0, dw, dh);
        const cb = c.wl_surface_frame(surface);
        _ = c.wl_callback_add_listener(cb, &frame_listener, w);
        w.frame_pending = true;
        buf.busy = true;
        c.wl_surface_commit(surface);
    }

    /// A free buffer of the size, made when needed.
    fn buffer(w: *Window, width: i32, height: i32) ?*Buffer {
        for (&w.buffers) |*b| {
            if (b.busy) continue;
            if (b.wl != null and (b.width != width or b.height != height)) {
                c.wl_buffer_destroy(b.wl);
                _ = c.munmap(b.data.ptr, b.data.len);
                b.* = .{};
            }
            if (b.wl == null) {
                const size: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
                const fd = c.memfd_create("waystep-control-centre", c.MFD_CLOEXEC);
                if (fd < 0) return null;
                defer _ = c.close(fd);
                if (c.ftruncate(fd, @intCast(size)) != 0) return null;
                const p = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
                if (p == c.MAP_FAILED) return null;
                const pool = c.wl_shm_create_pool(w.shm.?, fd, @intCast(size));
                defer c.wl_shm_pool_destroy(pool);
                b.wl = c.wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, c.WL_SHM_FORMAT_XRGB8888);
                _ = c.wl_buffer_add_listener(b.wl, &buffer_listener, b);
                b.data = @as([*]u8, @ptrCast(p))[0..size];
                b.width = width;
                b.height = height;
            }
            return b;
        }
        return null;
    }

    // ---- input ----

    fn send(w: *Window, ev: Input) void {
        w.handler.input(w.handler.ctx, ev);
    }

    fn keyEvent(w: *Window, key: u32) void {
        const st = w.xkb_state orelse return;
        const code = key + 8;
        const sym = c.xkb_state_key_get_one_sym(st, code);
        var utf8: [16]u8 = undefined;
        const n = c.xkb_state_key_get_utf8(st, code, &utf8, utf8.len);
        const len: usize = if (n > 0 and n < utf8.len) @intCast(n) else 0;
        w.send(.{ .key = .{ .sym = sym, .mods = w.mods, .utf8 = utf8[0..len] } });
    }

    fn repeatFired(w: *Window) void {
        var expirations: u64 = 0;
        if (c.read(w.repeat_fd, &expirations, 8) != 8) return;
        if (w.repeat_key == 0) return;
        w.keyEvent(w.repeat_key);
    }

    fn setRepeat(w: *Window, key: u32) void {
        w.repeat_key = key;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (key != 0 and w.repeat_rate > 0) {
            spec.it_value.tv_sec = @divTrunc(w.repeat_delay, 1000);
            spec.it_value.tv_nsec = @as(c_long, @rem(w.repeat_delay, 1000)) * 1_000_000;
            const interval_ns: i64 = @divTrunc(1_000_000_000, w.repeat_rate);
            spec.it_interval.tv_sec = @intCast(@divTrunc(interval_ns, 1_000_000_000));
            spec.it_interval.tv_nsec = @intCast(@rem(interval_ns, 1_000_000_000));
        }
        _ = c.timerfd_settime(w.repeat_fd, 0, &spec, null);
    }

    // ---- listeners ----

    const registry_listener: c.struct_wl_registry_listener = .{ .global = onGlobal, .global_remove = onGlobalRemove };

    fn bind(reg: ?*c.struct_wl_registry, name: u32, iface: *const c.struct_wl_interface, version: u32) ?*anyopaque {
        return c.wl_registry_bind(reg, name, iface, version);
    }

    fn onGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        const iface = std.mem.span(iface_c);
        const eql = std.mem.eql;
        if (eql(u8, iface, "wl_compositor")) {
            w.compositor = @ptrCast(bind(reg, name, &c.wl_compositor_interface, @min(version, 6)));
        } else if (eql(u8, iface, "wl_shm")) {
            w.shm = @ptrCast(bind(reg, name, &c.wl_shm_interface, 1));
        } else if (eql(u8, iface, "wl_seat") and w.seat == null) {
            w.seat = @ptrCast(bind(reg, name, &c.wl_seat_interface, @min(version, 5)));
            _ = c.wl_seat_add_listener(w.seat.?, &seat_listener, w);
        } else if (eql(u8, iface, "xdg_wm_base")) {
            w.wm_base = @ptrCast(bind(reg, name, &c.xdg_wm_base_interface, @min(version, 4)));
            _ = c.xdg_wm_base_add_listener(w.wm_base.?, &wm_base_listener, w);
        } else if (eql(u8, iface, "zxdg_decoration_manager_v1")) {
            w.deco_manager = @ptrCast(bind(reg, name, &c.zxdg_decoration_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_viewporter")) {
            w.viewporter = @ptrCast(bind(reg, name, &c.wp_viewporter_interface, 1));
        } else if (eql(u8, iface, "wp_fractional_scale_manager_v1")) {
            w.fractional_manager = @ptrCast(bind(reg, name, &c.wp_fractional_scale_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_cursor_shape_manager_v1")) {
            w.cursor_shape_manager = @ptrCast(bind(reg, name, &c.wp_cursor_shape_manager_v1_interface, 1));
        } else if (eql(u8, iface, "zwlr_output_manager_v1")) {
            w.output_manager_name = name;
            w.output_manager_version = version;
        }
    }

    fn onGlobalRemove(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}

    const wm_base_listener: c.struct_xdg_wm_base_listener = .{ .ping = onPing };

    fn onPing(_: ?*anyopaque, base: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
        c.xdg_wm_base_pong(base, serial);
    }

    const xdg_surface_listener: c.struct_xdg_surface_listener = .{ .configure = onSurfaceConfigure };

    fn onSurfaceConfigure(data: ?*anyopaque, xs: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        c.xdg_surface_ack_configure(xs, serial);
        // `run` paints: the first configure comes while connecting,
        // before the application is ready to paint.
        w.configured = true;
        w.dirty = true;
    }

    const toplevel_listener: c.struct_xdg_toplevel_listener = .{
        .configure = onToplevelConfigure,
        .close = onClose,
        .configure_bounds = onConfigureBounds,
        .wm_capabilities = null,
    };

    /// The largest size the window should be, such as the screen's
    /// area less its panels.
    fn onConfigureBounds(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, w_: i32, h: i32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.bounds = .{ w_, h };
    }

    fn onToplevelConfigure(_: ?*anyopaque, _: ?*c.struct_xdg_toplevel, _: i32, _: i32, _: ?*c.struct_wl_array) callconv(.c) void {}

    fn onClose(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.closed = true;
    }

    const surface_listener: c.struct_wl_surface_listener = .{
        .enter = onEnter,
        .leave = onLeave,
        .preferred_buffer_scale = onPreferredScale,
        .preferred_buffer_transform = null,
    };

    fn onEnter(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}
    fn onLeave(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}

    fn onPreferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (w.fractional != null) return;
        w.scale120 = @intCast(@max(1, factor) * 120);
        w.dirty = true;
    }

    const fractional_listener: c.struct_wp_fractional_scale_v1_listener = .{ .preferred_scale = onFractionalScale };

    fn onFractionalScale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, s: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (s == w.scale120) return;
        w.scale120 = s;
        w.dirty = true;
    }

    const frame_listener: c.struct_wl_callback_listener = .{ .done = onFrameDone };

    fn onFrameDone(data: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        c.wl_callback_destroy(cb);
        w.frame_pending = false;
    }

    const buffer_listener: c.struct_wl_buffer_listener = .{ .release = onBufferRelease };

    fn onBufferRelease(data: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
        const b: *Buffer = @ptrCast(@alignCast(data));
        b.busy = false;
    }

    const seat_listener: c.struct_wl_seat_listener = .{ .capabilities = onCapabilities, .name = onSeatName };

    fn onSeatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}

    fn onCapabilities(data: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and w.pointer == null) {
            w.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(w.pointer.?, &pointer_listener, w);
            if (w.cursor_shape_manager) |m| w.cursor_device = c.wp_cursor_shape_manager_v1_get_pointer(m, w.pointer.?);
        }
        if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and w.keyboard == null) {
            w.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(w.keyboard.?, &keyboard_listener, w);
        }
    }

    const pointer_listener: c.struct_wl_pointer_listener = .{
        .enter = onPointerEnter,
        .leave = onPointerLeave,
        .motion = onPointerMotion,
        .button = onPointerButton,
        .axis = onPointerAxis,
        .frame = onPointerFrame,
        .axis_source = onAxisSource,
        .axis_stop = onAxisStop,
        .axis_discrete = onAxisDiscrete,
        .axis_value120 = null,
        .axis_relative_direction = null,
    };

    /// A surface coordinate in the layout's, before the zoom.
    fn fixed(w: *const Window, v: c.wl_fixed_t) i32 {
        return @intFromFloat(@floor(c.wl_fixed_to_double(v) / w.zoom));
    }

    fn onPointerEnter(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, _: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (w.cursor_device) |d| c.wp_cursor_shape_device_v1_set_shape(d, serial, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
        w.pointer_x = w.fixed(x);
        w.pointer_y = w.fixed(y);
        w.send(.{ .motion = .{ .x = w.pointer_x, .y = w.pointer_y } });
    }

    fn onPointerLeave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.send(.leave);
    }

    fn onPointerMotion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.pointer_x = w.fixed(x);
        w.pointer_y = w.fixed(y);
        w.send(.{ .motion = .{ .x = w.pointer_x, .y = w.pointer_y } });
    }

    fn onPointerButton(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, time: u32, button: u32, state: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
            w.send(.{ .press = .{ .x = w.pointer_x, .y = w.pointer_y, .button = button, .time = time } });
        } else {
            w.send(.{ .release = .{ .x = w.pointer_x, .y = w.pointer_y, .button = button } });
        }
    }

    fn onPointerAxis(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (axis != c.WL_POINTER_AXIS_VERTICAL_SCROLL) return;
        // A wheel notch is 10 units by convention.
        w.scroll_acc += c.wl_fixed_to_double(value) / 10;
    }

    fn onPointerFrame(data: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        const steps: i32 = @intFromFloat(std.math.trunc(w.scroll_acc));
        if (steps == 0) return;
        w.scroll_acc -= @floatFromInt(steps);
        w.send(.{ .scroll = .{ .x = w.pointer_x, .y = w.pointer_y, .steps = steps } });
    }

    fn onAxisSource(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32) callconv(.c) void {}
    fn onAxisStop(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.scroll_acc = 0;
    }
    fn onAxisDiscrete(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: i32) callconv(.c) void {}

    const keyboard_listener: c.struct_wl_keyboard_listener = .{
        .keymap = onKeymap,
        .enter = onKeyboardEnter,
        .leave = onKeyboardLeave,
        .key = onKey,
        .modifiers = onModifiers,
        .repeat_info = onRepeatInfo,
    };

    fn onKeymap(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        defer _ = c.close(fd);
        if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
        const map = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
        if (map == c.MAP_FAILED) return;
        defer _ = c.munmap(map, size);
        const keymap = c.xkb_keymap_new_from_string(w.xkb, @ptrCast(map), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
        if (w.xkb_state) |s| c.xkb_state_unref(s);
        if (w.keymap) |k| c.xkb_keymap_unref(k);
        w.keymap = keymap;
        w.xkb_state = c.xkb_state_new(keymap);
    }

    fn onKeyboardEnter(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_array) callconv(.c) void {}

    fn onKeyboardLeave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.setRepeat(0);
    }

    fn onKey(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: u32, key: u32, state: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            w.keyEvent(key);
            const repeats = if (w.keymap) |k| c.xkb_keymap_key_repeats(k, key + 8) != 0 else false;
            w.setRepeat(if (repeats) key else 0);
        } else if (key == w.repeat_key) {
            w.setRepeat(0);
        }
    }

    fn onModifiers(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        const st = w.xkb_state orelse return;
        _ = c.xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
        const active = struct {
            fn f(s: *c.struct_xkb_state, name: [*c]const u8) bool {
                return c.xkb_state_mod_name_is_active(s, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
            }
        }.f;
        w.mods = .{ .shift = active(st, c.XKB_MOD_NAME_SHIFT), .ctrl = active(st, c.XKB_MOD_NAME_CTRL), .alt = active(st, c.XKB_MOD_NAME_ALT) };
    }

    fn onRepeatInfo(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.repeat_rate = rate;
        w.repeat_delay = delay;
    }
};

/// RGBA bytes to XRGB8888 (B, G, R, X in memory).
fn toXrgb(dst: []u8, src: []const u8) void {
    // A word at a time: bytes R G B x become B G R 0xff.
    const n = @min(src.len, dst.len) / 4;
    for (0..n) |i| {
        const v = std.mem.readInt(u32, src[i * 4 ..][0..4], .little);
        const out = 0xff000000 | (v & 0x00ff00) | ((v >> 16) & 0xff) | ((v & 0xff) << 16);
        std.mem.writeInt(u32, dst[i * 4 ..][0..4], out, .little);
    }
}

/// Shows the logical rectangle `r` of a painted frame on the device
/// canvas `cv`: its pixels upscaled, then its images, then its text and
/// lines, all clipped to `r`.
fn finish(frame: *const Frame, log: *const font.DeviceLog, pixels: []const u8, lw: u32, lh: u32, cv: font.Canvas, r: [4]i32) void {
    const x0: u32 = @intCast(std.math.clamp(cv.dev(r[0]), 0, @as(i32, @intCast(cv.width))));
    const y0: u32 = @intCast(std.math.clamp(cv.dev(r[1]), 0, @as(i32, @intCast(cv.height))));
    const x1: u32 = @intCast(std.math.clamp(cv.dev(r[0] + r[2]), 0, @as(i32, @intCast(cv.width))));
    const y1: u32 = @intCast(std.math.clamp(cv.dev(r[1] + r[3]), 0, @as(i32, @intCast(cv.height))));
    upscale(pixels, lw, lh, cv.pixels, cv.width, cv.scale, x0, y0, x1, y1);
    const clipped = cv.clipped(r[0], r[1], r[0] + r[2], r[1] + r[3]);
    // Images first, so text painted over them stays on top.
    for (frame.pictures.items) |p| drawImage(cv, p.image, cv.dev(p.x), cv.dev(p.y), cv.dev(p.x + p.w) - cv.dev(p.x), cv.dev(p.y + p.h) - cv.dev(p.y));
    log.replay(clipped, 0, 0);
}

/// Each device pixel from (x0, y0) to (x1, y1) takes the logical pixel it
/// falls in. The source column of each device column is worked out once,
/// and a device row from the same logical row as the one above is a copy
/// of it.
fn upscale(src: []const u8, sw: u32, sh: u32, dst: []u8, dw: u32, s: f32, x0: u32, y0: u32, x1: u32, y1: u32) void {
    if (x0 >= x1 or y0 >= y1) return;
    const n = x1 - x0;
    const cols = gpa.alloc(u32, n) catch return;
    defer gpa.free(cols);
    for (cols, x0..) |*col, x| col.* = @min(sw - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(x)) / s)));
    // Both are whole XRGB pixels from malloc or mmap, so 4-byte aligned.
    const src32: [*]const u32 = @ptrCast(@alignCast(src.ptr));
    const dst32: [*]u32 = @ptrCast(@alignCast(dst.ptr));
    var prev: ?struct { sy: u32, y: u32 } = null;
    var y: u32 = y0;
    while (y < y1) : (y += 1) {
        const sy = @min(sh - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(y)) / s)));
        const row = dst32[@as(usize, y) * dw + x0 ..][0..n];
        if (prev) |p| if (p.sy == sy) {
            @memcpy(row, dst32[@as(usize, p.y) * dw + x0 ..][0..n]);
            continue;
        };
        const srow = src32[@as(usize, sy) * sw ..];
        for (row, cols) |*d, col| d.* = srow[col];
        prev = .{ .sy = sy, .y = y };
    }
}

//! The displays as wlr-output-management reports them, and applying a new
//! layout through it, as wlr-randr and wdisplays do. WayStep applies the
//! change for the session; the scale is also kept in OutputScales.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

pub const Mode = struct {
    wl: *c.struct_zwlr_output_mode_v1,
    width: i32 = 0,
    height: i32 = 0,
    /// mHz.
    refresh: i32 = 0,
    preferred: bool = false,
};

pub const Head = struct {
    wl: *c.struct_zwlr_output_head_v1,
    manager: *Outputs,
    name: []u8 = &.{},
    description: []u8 = &.{},
    make: []u8 = &.{},
    model: []u8 = &.{},
    serial: []u8 = &.{},
    width_mm: i32 = 0,
    height_mm: i32 = 0,
    modes: std.ArrayList(*Mode) = .empty,
    enabled: bool = false,
    current: ?*Mode = null,
    x: i32 = 0,
    y: i32 = 0,
    transform: i32 = 0,
    scale: f64 = 1,

    /// The size on the desktop: the mode divided by the scale, turned
    /// for a quarter-turn transform.
    pub fn logicalSize(h: *const Head) [2]i32 {
        const m = h.current orelse return .{ 0, 0 };
        var w: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(m.width)) / h.scale));
        var hh: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(m.height)) / h.scale));
        if (@mod(h.transform, 2) == 1) std.mem.swap(i32, &w, &hh);
        return .{ w, hh };
    }

    /// Who the display is, as WayStep's OutputLayout names it:
    /// make|model|serial when it reports a serial number, else its
    /// connector's name. The caller frees it.
    pub fn id(h: *const Head) ![]u8 {
        if (h.serial.len > 0) return std.fmt.allocPrint(gpa, "{s}|{s}|{s}", .{ h.make, h.model, h.serial });
        return gpa.dupe(u8, h.name);
    }

    fn deinit(h: *Head) void {
        for (h.modes.items) |m| {
            c.zwlr_output_mode_v1_destroy(m.wl);
            gpa.destroy(m);
        }
        h.modes.deinit(gpa);
        gpa.free(h.name);
        gpa.free(h.description);
        inline for (.{ "make", "model", "serial" }) |f| gpa.free(@field(h, f));
        c.zwlr_output_head_v1_destroy(h.wl);
    }
};

/// What a head is set to by `apply`.
pub const Setting = struct {
    enabled: bool,
    mode: ?*Mode,
    x: i32,
    y: i32,
    scale: f64,
};

pub const Result = enum { pending, succeeded, failed, cancelled };

pub const Outputs = struct {
    manager: *c.struct_zwlr_output_manager_v1,
    heads: std.ArrayList(*Head) = .empty,
    serial: u32 = 0,
    /// The heads changed since the page last looked.
    changed: bool = true,
    result: ?Result = null,
    /// Runs when anything changes, so the window repaints.
    on_change: *const fn (ctx: *anyopaque) void,
    ctx: *anyopaque,

    pub fn bind(registry: *c.struct_wl_registry, name: u32, version: u32, on_change: *const fn (ctx: *anyopaque) void, ctx: *anyopaque) !*Outputs {
        const o = try gpa.create(Outputs);
        const m: *c.struct_zwlr_output_manager_v1 = @ptrCast(c.wl_registry_bind(registry, name, &c.zwlr_output_manager_v1_interface, @min(version, 4)) orelse return error.BindFailed);
        o.* = .{ .manager = m, .on_change = on_change, .ctx = ctx };
        _ = c.zwlr_output_manager_v1_add_listener(m, &manager_listener, o);
        return o;
    }

    fn notify(o: *Outputs) void {
        o.changed = true;
        o.on_change(o.ctx);
    }

    /// Asks for `settings`, one per head in order.
    pub fn apply(o: *Outputs, settings: []const Setting) void {
        const cfg = c.zwlr_output_manager_v1_create_configuration(o.manager, o.serial) orelse return;
        _ = c.zwlr_output_configuration_v1_add_listener(cfg, &config_listener, o);
        for (o.heads.items, settings) |h, s| {
            if (!s.enabled) {
                c.zwlr_output_configuration_v1_disable_head(cfg, h.wl);
                continue;
            }
            const ch = c.zwlr_output_configuration_v1_enable_head(cfg, h.wl) orelse continue;
            if (s.mode) |m| c.zwlr_output_configuration_head_v1_set_mode(ch, m.wl);
            c.zwlr_output_configuration_head_v1_set_position(ch, s.x, s.y);
            c.zwlr_output_configuration_head_v1_set_scale(ch, c.wl_fixed_from_double(s.scale));
        }
        o.result = .pending;
        c.zwlr_output_configuration_v1_apply(cfg);
    }

    // ---- listeners ----

    const manager_listener: c.struct_zwlr_output_manager_v1_listener = .{ .head = onHead, .done = onDone, .finished = onFinished };

    fn onHead(data: ?*anyopaque, _: ?*c.struct_zwlr_output_manager_v1, wl: ?*c.struct_zwlr_output_head_v1) callconv(.c) void {
        const o: *Outputs = @ptrCast(@alignCast(data));
        const h = gpa.create(Head) catch return;
        h.* = .{ .wl = wl.?, .manager = o };
        o.heads.append(gpa, h) catch {
            gpa.destroy(h);
            return;
        };
        _ = c.zwlr_output_head_v1_add_listener(wl, &head_listener, h);
    }

    fn onDone(data: ?*anyopaque, _: ?*c.struct_zwlr_output_manager_v1, serial: u32) callconv(.c) void {
        const o: *Outputs = @ptrCast(@alignCast(data));
        o.serial = serial;
        o.notify();
    }

    fn onFinished(_: ?*anyopaque, _: ?*c.struct_zwlr_output_manager_v1) callconv(.c) void {}

    const head_listener: c.struct_zwlr_output_head_v1_listener = .{
        .name = onName,
        .description = onDescription,
        .physical_size = onPhysicalSize,
        .mode = onMode,
        .enabled = onEnabled,
        .current_mode = onCurrentMode,
        .position = onPosition,
        .transform = onTransform,
        .scale = onScale,
        .finished = onHeadFinished,
        .make = onMake,
        .model = onModel,
        .serial_number = onSerial,
        .adaptive_sync = onAdaptiveSync,
    };

    fn head(data: ?*anyopaque) *Head {
        return @ptrCast(@alignCast(data));
    }

    fn onName(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, name: [*c]const u8) callconv(.c) void {
        const h = head(data);
        gpa.free(h.name);
        h.name = gpa.dupe(u8, std.mem.span(name)) catch &.{};
    }

    fn onDescription(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, d: [*c]const u8) callconv(.c) void {
        const h = head(data);
        gpa.free(h.description);
        h.description = gpa.dupe(u8, std.mem.span(d)) catch &.{};
    }

    fn onPhysicalSize(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, w: i32, hh: i32) callconv(.c) void {
        const h = head(data);
        h.width_mm = w;
        h.height_mm = hh;
    }

    fn onMode(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, wl: ?*c.struct_zwlr_output_mode_v1) callconv(.c) void {
        const h = head(data);
        const m = gpa.create(Mode) catch return;
        m.* = .{ .wl = wl.? };
        h.modes.append(gpa, m) catch {
            gpa.destroy(m);
            return;
        };
        _ = c.zwlr_output_mode_v1_add_listener(wl, &mode_listener, m);
    }

    fn onEnabled(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, enabled: i32) callconv(.c) void {
        head(data).enabled = enabled != 0;
    }

    fn onCurrentMode(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, wl: ?*c.struct_zwlr_output_mode_v1) callconv(.c) void {
        const h = head(data);
        for (h.modes.items) |m| if (m.wl == wl) {
            h.current = m;
        };
    }

    fn onPosition(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, x: i32, y: i32) callconv(.c) void {
        const h = head(data);
        h.x = x;
        h.y = y;
    }

    fn onTransform(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, t: i32) callconv(.c) void {
        head(data).transform = t;
    }

    fn onScale(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, s: c.wl_fixed_t) callconv(.c) void {
        head(data).scale = c.wl_fixed_to_double(s);
    }

    fn onHeadFinished(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1) callconv(.c) void {
        const h = head(data);
        const o = h.manager;
        for (o.heads.items, 0..) |x, i| if (x == h) {
            _ = o.heads.orderedRemove(i);
            break;
        };
        h.deinit();
        gpa.destroy(h);
        o.notify();
    }

    fn setString(field: *[]u8, s: [*c]const u8) void {
        gpa.free(field.*);
        field.* = gpa.dupe(u8, std.mem.span(s)) catch &.{};
    }
    fn onMake(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, s: [*c]const u8) callconv(.c) void {
        setString(&head(data).make, s);
    }
    fn onModel(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, s: [*c]const u8) callconv(.c) void {
        setString(&head(data).model, s);
    }
    fn onSerial(data: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, s: [*c]const u8) callconv(.c) void {
        setString(&head(data).serial, s);
    }
    fn onAdaptiveSync(_: ?*anyopaque, _: ?*c.struct_zwlr_output_head_v1, _: u32) callconv(.c) void {}

    const mode_listener: c.struct_zwlr_output_mode_v1_listener = .{
        .size = onModeSize,
        .refresh = onModeRefresh,
        .preferred = onModePreferred,
        .finished = onModeFinished,
    };

    fn mode(data: ?*anyopaque) *Mode {
        return @ptrCast(@alignCast(data));
    }

    fn onModeSize(data: ?*anyopaque, _: ?*c.struct_zwlr_output_mode_v1, w: i32, h: i32) callconv(.c) void {
        mode(data).width = w;
        mode(data).height = h;
    }

    fn onModeRefresh(data: ?*anyopaque, _: ?*c.struct_zwlr_output_mode_v1, r: i32) callconv(.c) void {
        mode(data).refresh = r;
    }

    fn onModePreferred(data: ?*anyopaque, _: ?*c.struct_zwlr_output_mode_v1) callconv(.c) void {
        mode(data).preferred = true;
    }

    /// The mode is gone; it stays in the head's list until the head goes,
    /// since a head lists modes once.
    fn onModeFinished(_: ?*anyopaque, _: ?*c.struct_zwlr_output_mode_v1) callconv(.c) void {}

    const config_listener: c.struct_zwlr_output_configuration_v1_listener = .{
        .succeeded = onSucceeded,
        .failed = onFailed,
        .cancelled = onCancelled,
    };

    fn finishConfig(data: ?*anyopaque, cfg: ?*c.struct_zwlr_output_configuration_v1, r: Result) void {
        const o: *Outputs = @ptrCast(@alignCast(data));
        c.zwlr_output_configuration_v1_destroy(cfg);
        o.result = r;
        o.notify();
    }

    fn onSucceeded(data: ?*anyopaque, cfg: ?*c.struct_zwlr_output_configuration_v1) callconv(.c) void {
        finishConfig(data, cfg, .succeeded);
    }
    fn onFailed(data: ?*anyopaque, cfg: ?*c.struct_zwlr_output_configuration_v1) callconv(.c) void {
        finishConfig(data, cfg, .failed);
    }
    fn onCancelled(data: ?*anyopaque, cfg: ?*c.struct_zwlr_output_configuration_v1) callconv(.c) void {
        finishConfig(data, cfg, .cancelled);
    }
};

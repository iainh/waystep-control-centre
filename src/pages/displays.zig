//! Displays: resolution, refresh rate, scale and arrangement of each
//! display, through wlr-output-management as wdisplays does, laid out as
//! GNOME Settings and macOS lay theirs out: the displays as boxes to drag
//! into place, and the chosen display's settings below. Applying asks to
//! keep the change and puts the old one back after 15 seconds, so a mode
//! the screen cannot show undoes itself. Keeping it saves every display's
//! mode, position, scale and on or off state in WayStep's OutputLayout,
//! under its make, model and serial number, so it follows the monitor to
//! another connector. The primary display, which output management does
//! not carry, is OutputLayout's Primary; choosing only it saves it at once.

const std = @import("std");
const toolkit = @import("toolkit");
const PropList = toolkit.proplist.PropList;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const outputs_mod = @import("../outputs.zig");
const Outputs = outputs_mod.Outputs;
const Head = outputs_mod.Head;
const Mode = outputs_mod.Mode;
const Setting = outputs_mod.Setting;

const gpa = std.heap.c_allocator;

const scales = [_]f64{ 1, 1.25, 1.5, 1.75, 2, 2.5, 3 };
const keep_seconds = 15;

/// The logical size `s` gives head `h`.
fn logicalSize(h: *const Head, s: Setting) [2]i32 {
    const m = s.mode orelse h.current orelse return .{ 640, 480 };
    var w: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(m.width)) / s.scale));
    var hh: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(m.height)) / s.scale));
    if (@mod(h.transform, 2) == 1) std.mem.swap(i32, &w, &hh);
    return .{ w, hh };
}

/// Where the arrangement draws: logical (ox, oy) at screen (x, y), and
/// screen pixels per logical pixel.
const View = struct { ox: i32, oy: i32, factor: f64, x: i32, y: i32 };

const Box = struct { x: i32, y: i32, w: i32, h: i32 };

fn overlaps(a: Box, b: Box) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

pub const Page = struct {
    outputs: ?*Outputs = null,
    /// What each head is set to on the page, in the heads' order.
    pending: std.ArrayList(Setting) = .empty,
    edited: bool = false,
    selected: usize = 0,
    /// The settings before the last Apply, for Revert.
    previous: std.ArrayList(Setting) = .empty,
    /// Seconds until an applied change is undone; 0 when none is waiting.
    countdown: i32 = 0,
    drag: ?Drag = null,
    status: []const u8 = "",
    /// The head OutputLayout makes Primary, as chosen on the page; null
    /// when none is, and WayStep takes the first.
    primary: ?usize = null,

    const Drag = struct { index: usize, off_x: f64, off_y: f64, view: View, moved: bool = false };

    pub fn init(app: *App) Page {
        var p: Page = .{};
        if (app.disp.global("zwlr_output_manager_v1")) |g|
            p.outputs = Outputs.bind(app.disp.registry, g.name, g.version, onChange, app) catch null;
        return p;
    }

    fn onChange(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.redraw();
    }

    fn readCurrent(o: *Outputs, list: *std.ArrayList(Setting)) void {
        list.clearRetainingCapacity();
        for (o.heads.items) |h| list.append(gpa, .{ .enabled = h.enabled, .mode = h.current, .x = h.x, .y = h.y, .scale = h.scale }) catch {};
    }

    /// The head whose OutputLayout entry says Primary = YES, looked up
    /// as WayStep does: under its identity, else its connector's name.
    fn readPrimary(app: *App, o: *Outputs) ?usize {
        const v = app.store.read("WindowMaker", "OutputLayout") orelse return null;
        defer v.release();
        if (!v.isDictionary()) return null;
        for (o.heads.items, 0..) |h, i| {
            const key = h.id() catch continue;
            defer gpa.free(key);
            const e = v.getStr(key) orelse v.getStr(h.name) orelse continue;
            if (!e.isDictionary()) continue;
            const text = (e.getStr("Primary") orelse continue).getString() orelse continue;
            if (std.ascii.eqlIgnoreCase(text, "YES") or std.ascii.eqlIgnoreCase(text, "Y") or std.ascii.eqlIgnoreCase(text, "TRUE") or std.mem.eql(u8, text, "1")) return i;
        }
        return null;
    }

    /// The head chosen as primary on the page, while it is on. Without one
    /// WayStep makes the first display in its layout primary, which output
    /// management does not show, so no display is marked.
    fn shownPrimary(p: *const Page) ?usize {
        if (p.primary) |i| if (i < p.pending.items.len and p.pending.items[i].enabled) return i;
        return null;
    }

    /// Leaving the page undoes a change still waiting to be kept.
    pub fn leave(p: *Page, app: *App) void {
        p.drag = null;
        if (p.countdown > 0) p.revert(app);
    }

    pub fn tick(p: *Page, app: *App) void {
        if (p.countdown <= 0) return;
        p.countdown -= 1;
        if (p.countdown == 0) p.revert(app);
    }

    fn revert(p: *Page, app: *App) void {
        const o = p.outputs orelse return;
        if (p.previous.items.len == o.heads.items.len) o.apply(p.previous.items);
        p.countdown = 0;
        p.edited = false;
        p.status = "The previous display settings are back.";
        app.tick(false);
    }

    fn apply(p: *Page, app: *App) void {
        const o = p.outputs orelse return;
        readCurrent(o, &p.previous);
        // Only the primary display changed: nothing to try out first.
        const same = p.previous.items.len == p.pending.items.len and for (p.previous.items, p.pending.items) |a, b| {
            if (!std.meta.eql(a, b)) break false;
        } else true;
        if (same) return p.keep(app);
        o.apply(p.pending.items);
        p.countdown = keep_seconds;
        p.status = "";
        app.tick(true);
    }

    /// Keeps the applied change and saves it in OutputLayout.
    fn keep(p: *Page, app: *App) void {
        const o = p.outputs orelse return;
        p.countdown = 0;
        p.edited = false;
        app.tick(false);
        const dict = blk: {
            if (app.store.read("WindowMaker", "OutputLayout")) |v| {
                defer v.release();
                if (v.isDictionary()) break :blk v.deepCopy(gpa) catch return;
            }
            break :blk PropList.createDictionary(gpa) catch return;
        };
        defer dict.release();
        // One primary display: a display not plugged in stops being it.
        if (p.primary != null) {
            var it = dict.iterator();
            while (it.next()) |e| if (e.value.isDictionary()) e.value.removeStr("Primary");
        }
        for (o.heads.items, p.pending.items, 0..) |h, s, i| {
            if (h.name.len == 0) continue;
            const key = h.id() catch continue;
            defer gpa.free(key);
            const text = entryText(h, s, p.primary == i) catch continue;
            defer gpa.free(text);
            const v = toolkit.proplist.parse(gpa, text, null) catch continue;
            defer v.release();
            dict.putStr(key, v) catch {};
        }
        app.store.writePl("OutputLayout", dict) catch {
            p.status = "The settings apply, but could not be saved.";
            return;
        };
        p.status = "Kept and saved.";
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        const o = p.outputs orelse {
            const msg = "This session does not let programs change the displays (wlr-output-management). Run the control centre inside WayStep.";
            var l = try u.layout(area, .{});
            const m = try l.wrapLabel(l.root, msg, .normal, .{});
            l.solve();
            u.label(l.rect(m), msg, .{ .wrap = true });
            return;
        };
        if (p.pending.items.len != o.heads.items.len or (o.changed and !p.edited and p.countdown == 0 and p.drag == null)) {
            // Start on the display in use nearest the top left; one that
            // is off has nothing to show.
            if (p.pending.items.len != o.heads.items.len) {
                var best: ?*const Head = null;
                for (o.heads.items, 0..) |h, i| if (h.enabled) {
                    if (best) |b| if (h.y > b.y or (h.y == b.y and h.x >= b.x)) continue;
                    best = h;
                    p.selected = i;
                };
            }
            readCurrent(o, &p.pending);
            p.primary = readPrimary(app, o);
            p.edited = false;
        }
        o.changed = false;
        if (o.result) |r| switch (r) {
            .failed, .cancelled => {
                o.result = null;
                p.countdown = 0;
                app.tick(false);
                p.status = if (r == .failed) "WayStep could not use these settings." else "The displays changed meanwhile; try again.";
            },
            else => {},
        };
        var l = try u.layout(area, .{ .spacing = .wide });
        if (o.heads.items.len == 0) {
            const none = try l.label(l.root, "No displays.", .normal, .{});
            l.solve();
            u.label(l.rect(none), "No displays.", .{});
            return;
        }
        p.selected = @min(p.selected, o.heads.items.len - 1);

        // The arrangement grows into some of the height the settings
        // leave; the buttons keep to the page's foot.
        const arr = try l.leaf(l.root, .{}, .{ .min = 180, .pref = 180 }, .{ .expand = true, .max_height = 300 });
        const c = try p.choices(o, l.gpa);
        const h = try p.addSettings(u, &l, o, c);
        l.solve();

        p.arrangement(app, o, l.rect(arr));
        try p.settings(app, o, &l, h, c);
    }

    fn view(p: *Page, o: *Outputs, r: Rect) View {
        if (p.drag) |d| return d.view;
        var minx: i32 = std.math.maxInt(i32);
        var miny: i32 = std.math.maxInt(i32);
        var maxx: i32 = std.math.minInt(i32);
        var maxy: i32 = std.math.minInt(i32);
        for (o.heads.items, p.pending.items) |h, s| {
            if (!s.enabled) continue;
            const size = logicalSize(h, s);
            minx = @min(minx, s.x);
            miny = @min(miny, s.y);
            maxx = @max(maxx, s.x + size[0]);
            maxy = @max(maxy, s.y + size[1]);
        }
        if (minx > maxx) return .{ .ox = 0, .oy = 0, .factor = 0.1, .x = r.x, .y = r.y };
        const bw: f64 = @floatFromInt(maxx - minx);
        const bh: f64 = @floatFromInt(maxy - miny);
        const factor = @min(@as(f64, @floatFromInt(r.w - 40)) / bw, @as(f64, @floatFromInt(r.h - 40)) / bh);
        return .{
            .ox = minx,
            .oy = miny,
            .factor = factor,
            .x = r.x + @divTrunc(r.w - @as(i32, @intFromFloat(bw * factor)), 2),
            .y = r.y + @divTrunc(r.h - @as(i32, @intFromFloat(bh * factor)), 2),
        };
    }

    fn screenBox(v: View, h: *const Head, s: Setting) Rect {
        const size = logicalSize(h, s);
        const f = v.factor;
        return .{
            .x = v.x + @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(s.x - v.ox)) * f))),
            .y = v.y + @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(s.y - v.oy)) * f))),
            .w = @max(8, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(size[0])) * f)))),
            .h = @max(8, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(size[1])) * f)))),
        };
    }

    fn arrangement(p: *Page, app: *App, o: *Outputs, r: Rect) void {
        const u = &app.ui;
        u.fill(r, u.theme.palette.dark_gray);
        u.relief(r, .sunken);
        const v = p.view(o, r);
        const n = o.heads.items.len;
        // Pressing: the topmost box first, the selected one is drawn last.
        var i = n;
        while (i > 0) {
            i -= 1;
            const h = o.heads.items[i];
            const s = p.pending.items[i];
            if (!s.enabled or p.countdown > 0) continue;
            const b = screenBox(v, h, s);
            if (u.pressIn(Id.of("head", i), b)) |pt| {
                p.selected = i;
                p.drag = .{
                    .index = i,
                    .off_x = @as(f64, @floatFromInt(pt.x - b.x)) / v.factor,
                    .off_y = @as(f64, @floatFromInt(pt.y - b.y)) / v.factor,
                    .view = v,
                };
            }
        }
        if (p.drag) |*d| {
            const did = Id.of("head", d.index);
            if (u.dragging(did)) {
                const s = &p.pending.items[d.index];
                s.x = d.view.ox + @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(u.pointer.x - d.view.x)) / d.view.factor - d.off_x)));
                s.y = d.view.oy + @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(u.pointer.y - d.view.y)) / d.view.factor - d.off_y)));
                d.moved = true;
                p.edited = true;
            }
            if (u.released(did)) {
                if (d.moved) p.snap(o, d.index);
                p.drag = null;
            }
        }
        if (!u.painting()) return;
        for (0..n + 1) |k| {
            // The selected display last, on top.
            const idx = if (k == n) p.selected else k;
            if (k < n and k == p.selected) continue;
            const h = o.heads.items[idx];
            const s = p.pending.items[idx];
            if (!s.enabled) continue;
            const b = screenBox(v, h, s);
            const sel = idx == p.selected;
            u.fill(.{ .x = b.x - 1, .y = b.y - 1, .w = b.w + 2, .h = b.h + 2 }, u.theme.palette.black);
            u.fill(b, if (sel) .{ .r = 0x48, .g = 0x7a, .b = 0xb8 } else .{ .r = 0x50, .g = 0x50, .b = 0x75 });
            u.relief(b, .raised);
            if (sel) u.canvas().outline(b.inset(2), u.theme.palette.white);
            const fh: i32 = @intCast(u.theme.fonts.bold.height);
            u.label(.{ .x = b.x + 3, .y = b.y + @divTrunc(b.h - fh, 2), .w = b.w - 6, .h = fh }, h.name, .{ .font = u.theme.fonts.bold, .alignment = .center, .color = u.theme.palette.white, .back = if (sel) .{ .r = 0x48, .g = 0x7a, .b = 0xb8 } else .{ .r = 0x50, .g = 0x50, .b = 0x75 } });
        }
        if (n > 1) u.label(.{ .x = r.x + 6, .y = r.y + r.h - u.theme.metrics.small_height - 2, .w = r.w - 12, .h = u.theme.metrics.small_height }, "Drag the displays to arrange them.", .{ .font = u.theme.small, .color = u.theme.palette.white, .back = u.theme.palette.dark_gray });
    }

    /// Moves display `i` next to the nearest other one so they touch
    /// without overlapping, lining up edges that are close, then moves the
    /// whole layout to start at (0, 0).
    fn snap(p: *Page, o: *Outputs, i: usize) void {
        const heads = o.heads.items;
        const set = p.pending.items;
        const me = logicalSize(heads[i], set[i]);
        const x = set[i].x;
        const y = set[i].y;
        var best: ?[2]i32 = null;
        var best_d: i64 = std.math.maxInt(i64);
        for (heads, set, 0..) |h, s, j| {
            if (j == i or !s.enabled) continue;
            const sz = logicalSize(h, s);
            const align_x = alignTo(x, me[0], s.x, sz[0]);
            const align_y = alignTo(y, me[1], s.y, sz[1]);
            const candidates = [_][2]i32{
                .{ s.x - me[0], std.math.clamp(align_y, s.y - me[1] + 1, s.y + sz[1] - 1) },
                .{ s.x + sz[0], std.math.clamp(align_y, s.y - me[1] + 1, s.y + sz[1] - 1) },
                .{ std.math.clamp(align_x, s.x - me[0] + 1, s.x + sz[0] - 1), s.y - me[1] },
                .{ std.math.clamp(align_x, s.x - me[0] + 1, s.x + sz[0] - 1), s.y + sz[1] },
            };
            for (candidates) |cand| {
                const box: Box = .{ .x = cand[0], .y = cand[1], .w = me[0], .h = me[1] };
                const clear = for (heads, set, 0..) |h2, s2, k| {
                    if (k == i or !s2.enabled) continue;
                    const sz2 = logicalSize(h2, s2);
                    if (overlaps(box, .{ .x = s2.x, .y = s2.y, .w = sz2[0], .h = sz2[1] })) break false;
                } else true;
                if (!clear) continue;
                const dx: i64 = cand[0] - x;
                const dy: i64 = cand[1] - y;
                if (dx * dx + dy * dy < best_d) {
                    best_d = dx * dx + dy * dy;
                    best = cand;
                }
            }
        }
        if (best) |b| {
            set[i].x = b[0];
            set[i].y = b[1];
        }
        p.normalize();
    }

    /// `pos` moved to line up with an edge or the centre of the other
    /// display when within a tenth of its size.
    fn alignTo(pos: i32, len: i32, other: i32, other_len: i32) i32 {
        const near = @divTrunc(other_len, 10);
        const targets = [_]i32{ other, other + other_len - len, other + @divTrunc(other_len - len, 2) };
        for (targets) |t| if (@abs(pos - t) <= near) return t;
        return pos;
    }

    /// Display `i` changed size from `old`: the displays beyond its right
    /// and bottom edges move with them, so neighbours still touch.
    fn resized(p: *Page, o: *Outputs, i: usize, old: [2]i32) void {
        const s = p.pending.items[i];
        const now = logicalSize(o.heads.items[i], s);
        for (p.pending.items, 0..) |*other, k| {
            if (k == i or !other.enabled) continue;
            if (other.x >= s.x + old[0]) other.x += now[0] - old[0];
            if (other.y >= s.y + old[1]) other.y += now[1] - old[1];
        }
        p.normalize();
        p.edited = true;
    }

    fn normalize(p: *Page) void {
        var minx: i32 = std.math.maxInt(i32);
        var miny: i32 = std.math.maxInt(i32);
        for (p.pending.items) |s| if (s.enabled) {
            minx = @min(minx, s.x);
            miny = @min(miny, s.y);
        };
        if (minx == std.math.maxInt(i32)) return;
        for (p.pending.items) |*s| {
            s.x -= minx;
            s.y -= miny;
        }
    }

    /// The selected display's choices, for its pop-ups.
    const Choices = struct {
        index: usize,
        /// The displays, when there are several.
        displays: []const []const u8 = &.{},
        sizes: []const [2]i32,
        size_names: []const []const u8,
        size_index: usize = 0,
        rates: []const *Mode,
        rate_names: []const []const u8,
        rate_index: usize = 0,
        scales: []const f64,
        scale_names: []const []const u8,
        scale_index: usize = 0,
        /// The size it looks like, and its size when it has no modes.
        looks: []const u8,
        fixed: []const u8,
    };

    fn choices(p: *Page, o: *Outputs, alloc: std.mem.Allocator) !Choices {
        const h = o.heads.items[p.selected];
        const s = &p.pending.items[p.selected];
        var names: std.ArrayList([]const u8) = .empty;

        // Which display, when there are several.
        if (o.heads.items.len > 1) for (o.heads.items, p.pending.items) |hh, ss| {
            try names.append(alloc, try std.fmt.allocPrint(alloc, "{s}  {s}{s}", .{ hh.name, hh.description, if (ss.enabled) "" else " (off)" }));
        };
        const displays = try names.toOwnedSlice(alloc);

        // Resolution: each size once.
        var sizes: std.ArrayList([2]i32) = .empty;
        for (h.modes.items) |m| {
            const seen = for (sizes.items) |sz| {
                if (sz[0] == m.width and sz[1] == m.height) break true;
            } else false;
            if (!seen) try sizes.append(alloc, .{ m.width, m.height });
        }
        std.mem.sort([2]i32, sizes.items, {}, struct {
            fn gt(_: void, a: [2]i32, b: [2]i32) bool {
                return @as(i64, a[0]) * a[1] > @as(i64, b[0]) * b[1] or (@as(i64, a[0]) * a[1] == @as(i64, b[0]) * b[1] and a[0] > b[0]);
            }
        }.gt);
        const cur = s.mode orelse h.current;
        var size_index: usize = 0;
        for (sizes.items, 0..) |sz, k| {
            const pref = preferredMode(h);
            const star: []const u8 = if (pref != null and pref.?.width == sz[0] and pref.?.height == sz[1]) "  (recommended)" else "";
            try names.append(alloc, try std.fmt.allocPrint(alloc, "{d} \u{d7} {d}{s}", .{ sz[0], sz[1], star }));
            if (cur) |m| if (m.width == sz[0] and m.height == sz[1]) {
                size_index = k;
            };
        }
        const size_names = try names.toOwnedSlice(alloc);

        // Refresh rate, for the size chosen.
        var rates: std.ArrayList(*Mode) = .empty;
        if (cur) |m| for (h.modes.items) |mm| if (mm.width == m.width and mm.height == m.height) try rates.append(alloc, mm);
        std.mem.sort(*Mode, rates.items, {}, struct {
            fn gt(_: void, a: *Mode, b: *Mode) bool {
                return a.refresh > b.refresh;
            }
        }.gt);
        var rate_index: usize = 0;
        for (rates.items, 0..) |m, k| {
            try names.append(alloc, try std.fmt.allocPrint(alloc, "{d:.2} Hz", .{@as(f64, @floatFromInt(m.refresh)) / 1000}));
            if (cur == m) rate_index = k;
        }
        const rate_names = try names.toOwnedSlice(alloc);

        // Scale: the usual steps, and the current one if it is not one.
        var values: std.ArrayList(f64) = .empty;
        try values.appendSlice(alloc, &scales);
        const has = for (scales) |v| {
            if (@abs(v - s.scale) < 0.001) break true;
        } else false;
        if (!has) {
            try values.append(alloc, s.scale);
            std.mem.sort(f64, values.items, {}, std.sort.asc(f64));
        }
        var scale_index: usize = 0;
        for (values.items, 0..) |v, k| {
            try names.append(alloc, try std.fmt.allocPrint(alloc, "{d}%", .{@as(i32, @intFromFloat(@round(v * 100)))}));
            if (@abs(v - s.scale) < 0.001) scale_index = k;
        }
        const lsz = logicalSize(h, s.*);
        return .{
            .index = p.selected,
            .displays = displays,
            .sizes = sizes.items,
            .size_names = size_names,
            .size_index = size_index,
            .rates = rates.items,
            .rate_names = rate_names,
            .rate_index = rate_index,
            .scales = values.items,
            .scale_names = try names.toOwnedSlice(alloc),
            .scale_index = scale_index,
            .looks = try std.fmt.allocPrint(alloc, "Looks like {d} \u{d7} {d}", .{ lsz[0], lsz[1] }),
            .fixed = try std.fmt.allocPrint(alloc, "{d} \u{d7} {d}", .{ @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(lsz[0])) * s.scale))), @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(lsz[1])) * s.scale))) }),
        };
    }

    const Handle = ui.Layout.Handle;
    const FormRow = ui.Layout.FormRow;

    /// The settings' items: a form of pop-ups, then the buttons, or the
    /// question after Apply.
    const SettingsItems = struct {
        display: ?struct { row: FormRow, pop: Handle } = null,
        description: ?Handle = null,
        on: ?Handle = null,
        primary: ?Handle = null,
        size: ?struct { row: FormRow, pop: Handle } = null,
        rate: ?struct { row: FormRow, pop: Handle } = null,
        scale: ?struct { row: FormRow, pop: Handle, looks: Handle } = null,
        status: ?Handle = null,
        /// The question beside the buttons, else above them.
        question: ?struct { either: Handle, text: [2]Handle, revert: [2]Handle, keep: [2]Handle } = null,
        reset: ?Handle = null,
        apply: ?Handle = null,
    };

    fn question(buf: []u8, p: *const Page) []const u8 {
        return std.fmt.bufPrint(buf, "Keep these settings? Going back in {d} s.", .{p.countdown}) catch "";
    }

    fn addSettings(p: *Page, u: *Ui, l: *ui.Layout, o: *Outputs, c: Choices) !SettingsItems {
        const s = &p.pending.items[c.index];
        const line = u.theme.metrics.line_height;
        var h: SettingsItems = .{};
        if (c.displays.len == 0) h.description = try l.label(l.root, o.heads.items[c.index].description, .bold, .{ .min_width = 0 });
        const form = try l.form(l.root, .{});
        if (c.displays.len > 0) {
            const r = try l.formRow(form, "Display");
            h.display = .{ .row = r, .pop = try l.popUp(r.row, c.displays, .{ .expand = true, .min_width = 6 * line }) };
        }
        // On or off; the last display that is on stays on.
        const others_on = for (p.pending.items, 0..) |o2, k| {
            if (k != c.index and o2.enabled) break true;
        } else false;
        if (p.countdown == 0 and (others_on or !s.enabled)) {
            const r = try l.formRow(form, "");
            h.on = try l.checkBox(r.row, "Use this display", .{ .@"align" = .start });
        }
        // Which display is primary, when more than one is on.
        if (p.countdown == 0 and s.enabled and others_on) {
            const r = try l.formRow(form, "");
            h.primary = try l.checkBox(r.row, "Primary display", .{ .@"align" = .start });
        }
        if (s.enabled) {
            const r = try l.formRow(form, "Resolution");
            h.size = .{ .row = r, .pop = if (c.sizes.len == 0)
                try l.label(r.row, c.fixed, .normal, .{ .@"align" = .start })
            else
                try l.popUp(r.row, c.size_names, .{ .min_width = 240, .@"align" = .start }) };
            // Headless and virtual outputs report no rate.
            if (c.rates.len > 0 and c.rates[0].refresh > 0) {
                const rr = try l.formRow(form, "Refresh rate");
                h.rate = .{ .row = rr, .pop = try l.popUp(rr.row, c.rate_names, .{ .min_width = 240, .@"align" = .start }) };
            }
            const sr = try l.formRow(form, "Scale");
            const scale_row = try l.row(sr.row, .{ .@"align" = .start });
            const pop = try l.popUp(scale_row, c.scale_names, .{ .min_width = 100 });
            h.scale = .{ .row = sr, .pop = pop, .looks = try l.label(scale_row, c.looks, .small, .{}) };
        }

        _ = try l.glue(l.root);
        if (p.countdown > 0) {
            var buf: [96]u8 = undefined;
            const q = question(&buf, p);
            const e = try l.either(l.root, .{});
            const beside = try l.row(e, .{});
            const below = try l.column(e, .{});
            var text: [2]Handle = undefined;
            var revert_button: [2]Handle = undefined;
            var keep_: [2]Handle = undefined;
            for ([_]Handle{ beside, below }, 0..) |box, k| {
                text[k] = try l.label(box, q, .bold, .{ .expand = k == 0 });
                const buttons = try l.row(box, .{ .@"align" = .end });
                revert_button[k] = try l.button(buttons, "Revert", .{ .min_width = 100 });
                keep_[k] = try l.button(buttons, "Keep Changes", .{ .min_width = 110 });
            }
            h.question = .{ .either = e, .text = text, .revert = revert_button, .keep = keep_ };
        } else {
            if (p.status.len > 0) h.status = try l.wrapLabel(l.root, p.status, .small, .{});
            const buttons = try l.row(l.root, .{ .@"align" = .end });
            h.reset = try l.button(buttons, "Reset", .{ .min_width = 90 });
            h.apply = try l.button(buttons, "Apply", .{ .min_width = 100 });
        }
        return h;
    }

    fn settings(p: *Page, app: *App, o: *Outputs, l: *const ui.Layout, items: SettingsItems, c: Choices) !void {
        const u = &app.ui;
        const h = o.heads.items[c.index];
        const s = &p.pending.items[c.index];
        const editable = p.countdown == 0;

        if (items.description) |d| u.label(l.rect(d), h.description, .{ .font = u.theme.fonts.bold });
        if (items.display) |d| {
            var sel = c.index;
            u.label(l.rect(d.row.label), "Display", .{});
            if (try u.popUp(Id.of("disp-head", 0), l.rect(d.pop), &sel, .{ .items = c.displays, .enabled = editable })) p.selected = sel;
        }
        if (items.on) |box| {
            var on = s.enabled;
            if (u.checkBox(Id.of("disp-on", 0), l.rect(box), "Use this display", &on)) {
                s.enabled = on;
                if (on) {
                    if (s.mode == null) s.mode = preferredMode(h);
                    // Put it to the right of the others.
                    var right: i32 = 0;
                    for (o.heads.items, p.pending.items, 0..) |h2, s2, k| if (k != c.index and s2.enabled) {
                        right = @max(right, s2.x + logicalSize(h2, s2)[0]);
                    };
                    s.x = right;
                    s.y = 0;
                }
                p.normalize();
                p.edited = true;
            }
        }
        if (items.primary) |box| {
            // Choosing another display is how this one stops being it.
            var on = p.shownPrimary() == c.index;
            if (u.checkBox(Id.of("disp-primary", 0), l.rect(box), "Primary display", &on) and on) {
                p.primary = c.index;
                p.edited = true;
            }
        }
        if (items.size) |r| {
            u.label(l.rect(r.row.label), "Resolution", .{});
            var size_index = c.size_index;
            if (c.sizes.len == 0) {
                u.label(l.rect(r.pop), c.fixed, .{});
            } else if (try u.popUp(Id.of("disp-size", 0), l.rect(r.pop), &size_index, .{ .items = c.size_names, .enabled = editable })) {
                const sz = c.sizes[size_index];
                const old = logicalSize(h, s.*);
                const cur = s.mode orelse h.current;
                s.mode = bestMode(h, sz[0], sz[1], if (cur) |m| m.refresh else 0);
                p.resized(o, c.index, old);
            }
        }
        if (items.rate) |r| {
            u.label(l.rect(r.row.label), "Refresh rate", .{});
            var rate_index = c.rate_index;
            if (try u.popUp(Id.of("disp-rate", 0), l.rect(r.pop), &rate_index, .{ .items = c.rate_names, .enabled = editable and c.rates.len > 1 })) {
                s.mode = c.rates[rate_index];
                p.edited = true;
            }
        }
        if (items.scale) |r| {
            u.label(l.rect(r.row.label), "Scale", .{});
            var scale_index = c.scale_index;
            if (try u.popUp(Id.of("disp-scale", 0), l.rect(r.pop), &scale_index, .{ .items = c.scale_names, .enabled = editable })) {
                const old = logicalSize(h, s.*);
                s.scale = c.scales[scale_index];
                p.resized(o, c.index, old);
            }
            u.label(l.rect(r.looks), c.looks, .{ .font = u.theme.small });
        }

        // The buttons, or the question after Apply.
        if (items.question) |q| {
            const k = l.chosen(q.either);
            var buf: [96]u8 = undefined;
            u.label(l.rect(q.text[k]), question(&buf, p), .{ .font = u.theme.fonts.bold });
            if (u.button(Id.of("disp-revert", 0), l.rect(q.revert[k]), "Revert", .{})) p.revert(app);
            if (u.button(Id.of("disp-keep", 0), l.rect(q.keep[k]), "Keep Changes", .{})) p.keep(app);
        }
        if (items.status) |st| u.label(l.rect(st), p.status, .{ .font = u.theme.small, .wrap = true });
        if (items.reset) |b| if (u.button(Id.of("disp-reset", 0), l.rect(b), "Reset", .{ .enabled = p.edited })) {
            readCurrent(o, &p.pending);
            p.primary = readPrimary(app, o);
            p.edited = false;
        };
        if (items.apply) |b| if (u.button(Id.of("disp-apply", 0), l.rect(b), "Apply", .{ .enabled = p.edited })) p.apply(app);
    }
};

/// A display's OutputLayout entry as property list text.
fn entryText(h: *const Head, s: Setting, primary: bool) ![]u8 {
    if (!s.enabled) return gpa.dupe(u8, "{ Enabled = NO; }");
    const m = s.mode orelse h.current;
    var mode_buf: [64]u8 = undefined;
    const mode: []const u8 = if (m) |mm|
        (if (mm.refresh > 0)
            try std.fmt.bufPrint(&mode_buf, "Mode = \"{d}x{d}@{d}\"; ", .{ mm.width, mm.height, @as(f64, @floatFromInt(mm.refresh)) / 1000 })
        else
            try std.fmt.bufPrint(&mode_buf, "Mode = \"{d}x{d}\"; ", .{ mm.width, mm.height }))
    else
        "";
    return std.fmt.allocPrint(gpa, "{{ Enabled = YES; {s}Position = \"{d},{d}\"; Scale = \"{d}\"; {s}}}", .{ mode, s.x, s.y, s.scale, if (primary) "Primary = YES; " else "" });
}

fn preferredMode(h: *const Head) ?*Mode {
    for (h.modes.items) |m| if (m.preferred) return m;
    return if (h.modes.items.len > 0) h.modes.items[0] else null;
}

/// The mode of the size whose refresh is closest to `refresh`.
fn bestMode(h: *const Head, w: i32, hh: i32, refresh: i32) ?*Mode {
    var best: ?*Mode = null;
    for (h.modes.items) |m| {
        if (m.width != w or m.height != hh) continue;
        if (best == null or @abs(m.refresh - refresh) < @abs(best.?.refresh - refresh)) best = m;
    }
    return best;
}

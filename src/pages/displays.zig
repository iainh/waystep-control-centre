//! Displays: resolution, refresh rate, scale and arrangement of each
//! display, through wlr-output-management as wdisplays does, laid out as
//! GNOME Settings and macOS lay theirs out: the displays as boxes to drag
//! into place, and the chosen display's settings below. Applying asks to
//! keep the change and puts the old one back after 15 seconds, so a mode
//! the screen cannot show undoes itself. Keeping it saves every display's
//! mode, position, scale and on or off state in WayStep's OutputLayout,
//! under its make, model and serial number, so it follows the monitor to
//! another connector.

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

    const Drag = struct { index: usize, off_x: f64, off_y: f64, view: View, moved: bool = false };

    pub fn init(app: *App) Page {
        var p: Page = .{};
        const w = app.win;
        if (w.output_manager_name != 0)
            p.outputs = Outputs.bind(w.registry, w.output_manager_name, w.output_manager_version, onChange, app) catch null;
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
        for (o.heads.items, p.pending.items) |h, s| {
            if (h.name.len == 0) continue;
            const key = h.id() catch continue;
            defer gpa.free(key);
            const text = entryText(h, s) catch continue;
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
            u.label(.{ .x = area.x, .y = area.y, .w = area.w, .h = @max(60, u.wrapHeight(null, area.w, msg)) }, msg, .{ .wrap = true });
            return;
        };
        if (p.pending.items.len != o.heads.items.len or (o.changed and !p.edited and p.countdown == 0 and p.drag == null)) {
            // Start on the display at the top left.
            if (p.pending.items.len != o.heads.items.len) for (o.heads.items, 0..) |h, i| {
                if (h.enabled and h.x == 0 and h.y == 0) p.selected = i;
            };
            readCurrent(o, &p.pending);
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
        if (o.heads.items.len == 0) {
            u.label(.{ .x = area.x, .y = area.y, .w = area.w, .h = u.theme.metrics.line_height }, "No displays.", .{});
            return;
        }
        p.selected = @min(p.selected, o.heads.items.len - 1);

        const arr: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = 180 };
        p.arrangement(app, o, arr);
        try p.settings(app, o, .{ .x = area.x, .y = arr.y + arr.h + 12, .w = area.w, .h = area.y + area.h - arr.y - arr.h - 12 });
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

    fn settings(p: *Page, app: *App, o: *Outputs, r: Rect) !void {
        const u = &app.ui;
        const h = o.heads.items[p.selected];
        const s = &p.pending.items[p.selected];
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }

        // The labels in a column as wide as the widest; rows as tall as a
        // pop-up, as far apart as before.
        const field_h = u.theme.metrics.field_height;
        const pitch = field_h + 8;
        const label_dy = @divTrunc(field_h - u.theme.metrics.line_height, 2);
        const lx = r.x;
        const fx = r.x + @max(100, u.labelsWidth(&.{ "Display", "Resolution", "Refresh rate", "Scale" }) + 6);

        // Which display, when there are several.
        var y = r.y;
        if (o.heads.items.len > 1) {
            for (o.heads.items) |hh| names.append(gpa, std.fmt.allocPrint(gpa, "{s}  {s}", .{ hh.name, hh.description }) catch continue) catch {};
            var sel = p.selected;
            u.label(.{ .x = lx, .y = y + label_dy, .w = fx - lx, .h = u.theme.metrics.line_height }, "Display", .{});
            if (try u.popUp(Id.of("disp-head", 0), .{ .x = fx, .y = y, .w = r.x + r.w - fx, .h = field_h }, &sel, .{ .items = names.items, .enabled = p.countdown == 0 })) p.selected = sel;
            y += pitch;
        } else {
            const bh: i32 = @max(16, @as(i32, @intCast(u.theme.fonts.bold.height)) + 1);
            u.label(.{ .x = r.x, .y = y + label_dy, .w = r.w, .h = bh }, h.description, .{ .font = u.theme.fonts.bold });
            y += @max(pitch, bh + 8);
        }
        const editable = p.countdown == 0;

        // On or off; the last display that is on stays on.
        var on = s.enabled;
        const others_on = for (p.pending.items, 0..) |o2, k| {
            if (k != p.selected and o2.enabled) break true;
        } else false;
        if (editable and (others_on or !on)) {
            if (u.checkBox(Id.of("disp-on", 0), .{ .x = r.x, .y = y, .w = @max(200, u.checkWidth("Use this display")), .h = u.theme.metrics.row_height }, "Use this display", &on)) {
                s.enabled = on;
                if (on) {
                    if (s.mode == null) s.mode = preferredMode(h);
                    // Put it to the right of the others.
                    var right: i32 = 0;
                    for (o.heads.items, p.pending.items, 0..) |h2, s2, k| if (k != p.selected and s2.enabled) {
                        right = @max(right, s2.x + logicalSize(h2, s2)[0]);
                    };
                    s.x = right;
                    s.y = 0;
                }
                p.normalize();
                p.edited = true;
            }
            y += u.theme.metrics.row_height + 8;
        }

        // Resolution: each size once.
        for (names.items) |n| gpa.free(n);
        names.clearRetainingCapacity();
        var sizes: std.ArrayList([2]i32) = .empty;
        defer sizes.deinit(gpa);
        for (h.modes.items) |m| {
            const seen = for (sizes.items) |sz| {
                if (sz[0] == m.width and sz[1] == m.height) break true;
            } else false;
            if (!seen) sizes.append(gpa, .{ m.width, m.height }) catch {};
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
            names.append(gpa, std.fmt.allocPrint(gpa, "{d} \u{d7} {d}{s}", .{ sz[0], sz[1], star }) catch continue) catch {};
            if (cur) |m| if (m.width == sz[0] and m.height == sz[1]) {
                size_index = k;
            };
        }
        // As wide as the longest size, with room for the arrow.
        const fw = @min(u.popUpWidth(names.items, 240), r.x + r.w - fx);
        if (s.enabled) {
            u.label(.{ .x = lx, .y = y + label_dy, .w = fx - lx, .h = u.theme.metrics.line_height }, "Resolution", .{});
            if (sizes.items.len == 0) {
                const lsz = logicalSize(h, s.*);
                var buf: [48]u8 = undefined;
                u.label(.{ .x = fx, .y = y + label_dy, .w = fw, .h = u.theme.metrics.line_height }, std.fmt.bufPrint(&buf, "{d} \u{d7} {d}", .{ @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(lsz[0])) * s.scale))), @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(lsz[1])) * s.scale))) }) catch "", .{});
            } else if (try u.popUp(Id.of("disp-size", 0), .{ .x = fx, .y = y, .w = fw, .h = field_h }, &size_index, .{ .items = names.items, .enabled = editable })) {
                const sz = sizes.items[size_index];
                const old = logicalSize(h, s.*);
                s.mode = bestMode(h, sz[0], sz[1], if (cur) |m| m.refresh else 0);
                p.resized(o, p.selected, old);
            }
            y += pitch;

            // Refresh rate, for the size chosen.
            for (names.items) |n| gpa.free(n);
            names.clearRetainingCapacity();
            var rates: std.ArrayList(*Mode) = .empty;
            defer rates.deinit(gpa);
            const now = s.mode orelse h.current;
            if (now) |m| for (h.modes.items) |mm| if (mm.width == m.width and mm.height == m.height) rates.append(gpa, mm) catch {};
            std.mem.sort(*Mode, rates.items, {}, struct {
                fn gt(_: void, a: *Mode, b: *Mode) bool {
                    return a.refresh > b.refresh;
                }
            }.gt);
            var rate_index: usize = 0;
            for (rates.items, 0..) |m, k| {
                names.append(gpa, std.fmt.allocPrint(gpa, "{d:.2} Hz", .{@as(f64, @floatFromInt(m.refresh)) / 1000}) catch continue) catch {};
                if (now == m) rate_index = k;
            }
            // Headless and virtual outputs report no rate.
            if (rates.items.len > 0 and rates.items[0].refresh > 0) {
                u.label(.{ .x = lx, .y = y + label_dy, .w = fx - lx, .h = u.theme.metrics.line_height }, "Refresh rate", .{});
                if (try u.popUp(Id.of("disp-rate", 0), .{ .x = fx, .y = y, .w = fw, .h = field_h }, &rate_index, .{ .items = names.items, .enabled = editable and rates.items.len > 1 })) {
                    s.mode = rates.items[rate_index];
                    p.edited = true;
                }
                y += pitch;
            }

            // Scale: the usual steps, and the current one if it is not one.
            for (names.items) |n| gpa.free(n);
            names.clearRetainingCapacity();
            var values: std.ArrayList(f64) = .empty;
            defer values.deinit(gpa);
            values.appendSlice(gpa, &scales) catch {};
            const has = for (scales) |v| {
                if (@abs(v - s.scale) < 0.001) break true;
            } else false;
            if (!has) {
                values.append(gpa, s.scale) catch {};
                std.mem.sort(f64, values.items, {}, std.sort.asc(f64));
            }
            var scale_index: usize = 0;
            for (values.items, 0..) |v, k| {
                names.append(gpa, std.fmt.allocPrint(gpa, "{d}%", .{@as(i32, @intFromFloat(@round(v * 100)))}) catch continue) catch {};
                if (@abs(v - s.scale) < 0.001) scale_index = k;
            }
            const scale_w = u.popUpWidth(names.items, 100);
            u.label(.{ .x = lx, .y = y + label_dy, .w = fx - lx, .h = u.theme.metrics.line_height }, "Scale", .{});
            if (try u.popUp(Id.of("disp-scale", 0), .{ .x = fx, .y = y, .w = scale_w, .h = field_h }, &scale_index, .{ .items = names.items, .enabled = editable })) {
                const old = logicalSize(h, s.*);
                s.scale = values.items[scale_index];
                p.resized(o, p.selected, old);
            }
            const lsz = logicalSize(h, s.*);
            var buf: [64]u8 = undefined;
            const sx = fx + scale_w + 10;
            u.label(.{ .x = sx, .y = y + @divTrunc(field_h - u.theme.metrics.small_height, 2), .w = r.x + r.w - sx, .h = u.theme.metrics.small_height }, std.fmt.bufPrint(&buf, "Looks like {d} \u{d7} {d}", .{ lsz[0], lsz[1] }) catch "", .{ .font = u.theme.small });
            y += pitch;
        }

        // The buttons, or the question after Apply.
        const bh = @max(26, u.theme.metrics.button_height + 2);
        const by = r.y + r.h - bh;
        if (p.countdown > 0) {
            var buf: [96]u8 = undefined;
            const keep_w = u.buttonWidth("Keep Changes", 110);
            const revert_w = u.buttonWidth("Revert", 100);
            const revert_x = r.x + r.w - keep_w - 10 - revert_w;
            // The question wraps above the buttons when it does not fit
            // beside them.
            const q = std.fmt.bufPrint(&buf, "Keep these settings? Going back in {d} s.", .{p.countdown}) catch "";
            const bold_h: i32 = @max(16, @as(i32, @intCast(u.theme.fonts.bold.height)) + 1);
            if (u.labelWidth(u.theme.fonts.bold, q) <= revert_x - 10 - r.x)
                u.label(.{ .x = r.x, .y = by + @divTrunc(bh - bold_h, 2), .w = revert_x - 10 - r.x, .h = bold_h }, q, .{ .font = u.theme.fonts.bold })
            else
                u.label(.{ .x = r.x, .y = by - bold_h - 6, .w = r.w, .h = bold_h }, q, .{ .font = u.theme.fonts.bold });
            if (u.button(Id.of("disp-revert", 0), .{ .x = revert_x, .y = by, .w = revert_w, .h = bh }, "Revert", .{})) p.revert(app);
            if (u.button(Id.of("disp-keep", 0), .{ .x = r.x + r.w - keep_w, .y = by, .w = keep_w, .h = bh }, "Keep Changes", .{})) p.keep(app);
        } else {
            if (p.status.len > 0) u.label(.{ .x = r.x, .y = by - u.theme.metrics.small_height - 6, .w = r.w, .h = u.theme.metrics.small_height }, p.status, .{ .font = u.theme.small });
            const apply_w = u.buttonWidth("Apply", 100);
            const reset_w = u.buttonWidth("Reset", 90);
            if (u.button(Id.of("disp-reset", 0), .{ .x = r.x + r.w - apply_w - 10 - reset_w, .y = by, .w = reset_w, .h = bh }, "Reset", .{ .enabled = p.edited })) {
                readCurrent(o, &p.pending);
                p.edited = false;
            }
            if (u.button(Id.of("disp-apply", 0), .{ .x = r.x + r.w - apply_w, .y = by, .w = apply_w, .h = bh }, "Apply", .{ .enabled = p.edited })) p.apply(app);
        }
    }
};

/// A display's OutputLayout entry as property list text.
fn entryText(h: *const Head, s: Setting) ![]u8 {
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
    return std.fmt.allocPrint(gpa, "{{ Enabled = YES; {s}Position = \"{d},{d}\"; Scale = \"{d}\"; }}", .{ mode, s.x, s.y, s.scale });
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

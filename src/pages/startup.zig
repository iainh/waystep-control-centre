//! Startup Disk: the disks the Mac can start up from, as macOS's Startup
//! Disk pane shows them, read and set through aurora-bless, Aurora's
//! boot picker for Apple Silicon, which keeps the choice in the Mac's
//! NVRAM. Only root can read the NVRAM, so the page opens locked, as
//! macOS's panes do: clicking the lock runs the root helper with pkexec,
//! and polkit's agent asks for an administrator's password, which polkit
//! keeps for a few minutes, so choosing a disk does not ask again.
//! Choosing a disk makes it the one the computer starts up from, or only
//! at the next restart. Restart asks logind to restart, after asking
//! whether to.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const elevate = @import("../elevate.zig");
const helper = @import("../helper.zig");
const sysbus = @import("../sysbus.zig");

const gpa = std.heap.c_allocator;
const error_color: ui.Color = .{ .r = 0x90, .g = 0, .b = 0 };
/// A disk in the list: its icon over its name, at WINGs' default font;
/// both grow with a larger one.
const min_cell_w = 128;
const min_disk_side = 48;

const Volume = struct {
    name: [:0]u8,
    /// The computer starts up from it, and at the next restart only.
    default: bool,
    next: bool,
};

pub const Page = struct {
    /// aurora-bless is installed: the section shows.
    installed: bool,
    run: elevate.Run,
    bus: *sysbus.Bus,
    /// The disks have been read, as administrator.
    unlocked: bool = false,
    volumes: std.ArrayList(Volume) = .empty,
    list: Ui.ListState = .{},
    next_only: bool = false,
    /// What the helper is doing, and the disk being chosen.
    doing: enum { none, list, set, clear } = .none,
    choosing: ?usize = null,
    /// Restart is being asked about, or has been asked of logind.
    confirming: bool = false,
    restarting: bool = false,
    status: []const u8 = "",
    failed: bool = false,
    status_buf: [320]u8 = undefined,
    /// The disks' icon: the section's.
    icon: *toolkit.raster.Image = undefined,
    disk_side: i32 = min_disk_side,

    pub fn init(app: *App) Page {
        return .{
            .installed = c.access(helper.bless_path, c.X_OK) == 0,
            .run = .{ .disp = app.disp, .win = app.win },
            .bus = app.sysbus,
        };
    }

    fn say(p: *Page, msg: []const u8, failed: bool) void {
        p.status = msg;
        p.failed = failed;
    }

    /// Why the helper failed, unless the prompt was dismissed.
    fn sayOutcome(p: *Page, what: []const u8, o: elevate.Outcome) void {
        if (o == .cancelled) return;
        p.say(std.fmt.bufPrint(&p.status_buf, "{s} {s}", .{ what, o.reason() }) catch what, true);
    }

    fn defaultIndex(p: *const Page) ?usize {
        for (p.volumes.items, 0..) |v, i| if (v.default) return i;
        return null;
    }

    fn nextIndex(p: *const Page) ?usize {
        for (p.volumes.items, 0..) |v, i| if (v.next) return i;
        return null;
    }

    /// Reads the disks as administrator.
    fn unlock(p: *Page) void {
        p.say("", false);
        p.doing = .list;
        if (!p.run.start(&.{ "bless", "list" }, p, onListed)) {
            p.doing = .none;
            p.say("Could not run pkexec to ask for an administrator's password.", true);
        }
    }

    fn lock(p: *Page) void {
        p.unlocked = false;
        p.confirming = false;
        p.clearVolumes();
    }

    fn clearVolumes(p: *Page) void {
        for (p.volumes.items) |v| gpa.free(v.name);
        p.volumes.clearRetainingCapacity();
        p.list.selected = null;
    }

    fn onListed(p: *Page, o: elevate.Outcome, out: []const u8) void {
        p.doing = .none;
        if (o != .done) return p.sayOutcome("The startup disks could not be read.", o);
        p.clearVolumes();
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            if (line.len < 4) continue;
            const name = gpa.dupeSentinel(u8, line[3..], 0) catch continue;
            p.volumes.append(gpa, .{ .name = name, .default = line[0] == '*', .next = line[1] == '>' }) catch gpa.free(name);
        }
        // aurora-bless marks the default as the next when no other is set.
        if (p.defaultIndex()) |d| if (p.nextIndex()) |n| if (n == d) {
            p.volumes.items[n].next = false;
        };
        p.unlocked = true;
        if (p.volumes.items.len == 0) p.say("aurora-bless found no disk to start up from.", true);
    }

    /// Makes disk `i` the one the computer starts up from, or only at
    /// the next restart.
    fn choose(p: *Page, i: usize) void {
        p.say("", false);
        p.doing = .set;
        p.choosing = i;
        const name = p.volumes.items[i].name;
        const ok = if (p.next_only) p.run.start(&.{ "bless", "set", name.ptr, "next" }, p, onChanged) else p.run.start(&.{ "bless", "set", name.ptr }, p, onChanged);
        if (!ok) {
            p.doing = .none;
            p.choosing = null;
            p.say("Could not run pkexec to ask for an administrator's password.", true);
        }
    }

    fn clearNext(p: *Page) void {
        p.say("", false);
        p.doing = .clear;
        if (!p.run.start(&.{ "bless", "clear-next" }, p, onChanged)) {
            p.doing = .none;
            p.say("Could not run pkexec to ask for an administrator's password.", true);
        }
    }

    /// A disk was chosen or the next restart's cleared: read again.
    fn onChanged(p: *Page, o: elevate.Outcome, _: []const u8) void {
        const what = if (p.doing == .clear) "The next restart's disk was not changed." else "The startup disk was not changed.";
        p.doing = .none;
        p.choosing = null;
        if (o != .done) {
            p.sayOutcome(what, o);
            if (o == .cancelled or o == .not_authorized) return;
        }
        p.doing = .list;
        if (!p.run.start(&.{ "bless", "list" }, p, onListed)) p.doing = .none;
    }

    fn restart(p: *Page) void {
        p.confirming = false;
        var call = sysbus.Call.init("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "Reboot") orelse return;
        call.boolean(true);
        p.restarting = true;
        p.say("", false);
        p.bus.send(&call, true, p, onRestart, 0);
    }

    fn onRestart(p: *Page, _: u32, r: sysbus.Reply) void {
        if (r.ok()) return p.say("Restarting\u{2026}", false);
        p.restarting = false;
        if (r.dismissed()) return;
        p.say(r.explain(&p.status_buf, "The computer did not restart"), true);
    }

    fn drawVolume(p: *Page, u: *Ui, cell: Ui.Row) void {
        const r = cell.rect;
        const v = p.volumes.items[cell.index];
        const f = u.theme.fonts.normal;
        const fh: i32 = @intCast(f.height);
        const side = p.disk_side;
        u.image(p.icon, .{ .x = r.x + @divTrunc(r.w - side, 2), .y = r.y + 8, .w = side, .h = side });
        const y = r.y + 8 + side + 4;
        var buf: [256]u8 = undefined;
        u.text(f, r.x + @divTrunc(r.w - ui.textWidth(f, ui.fit(f, v.name, r.w - 8, &buf)), 2), y, u.theme.palette.black, ui.fit(f, v.name, r.w - 8, &buf));
        if (v.next) {
            const s = u.theme.small;
            const label = "Next restart";
            u.text(s, r.x + @divTrunc(r.w - ui.textWidth(s, label), 2), y + fh + 2, u.theme.palette.secondary, label);
        }
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        p.icon = app.startupIcon();
        const small = u.theme.small;
        const busy = p.run.busy();
        var l = try u.layout(area, .{ .spacing = .wide });

        const g = try l.group(l.root, .{});
        const intro = if (!p.installed)
            "aurora-bless, which chooses the disk a Mac with Apple silicon starts up from, is not installed."
        else
            "Select the disk you want to use to start up your computer.";
        const intro_label = try l.wrapLabel(g, intro, .normal, .{});
        var grid: ?ui.Layout.Handle = null;
        var chosen_label: ?ui.Layout.Handle = null;
        var next_check: ?ui.Layout.Handle = null;
        var next_row: ?struct { label: ui.Layout.Handle, clear: ui.Layout.Handle } = null;
        var chosen_buf: [320]u8 = undefined;
        var chosen_text: []const u8 = "";
        var next_buf: [320]u8 = undefined;
        var next_text: []const u8 = "";
        var locked_label: ?ui.Layout.Handle = null;
        const locked_text = "Only an administrator can see and change the startup disk.";
        const fh: i32 = @intCast(u.theme.fonts.normal.height);
        p.disk_side = @max(min_disk_side, 3 * fh);
        var cell_w: i32 = @max(min_cell_w, p.disk_side + 32);
        for (p.volumes.items) |v| cell_w = @max(cell_w, ui.textWidth(u.theme.fonts.normal, v.name) + 24);
        const line_h = 8 + p.disk_side + 4 + @as(i32, @intCast(u.theme.fonts.normal.height)) + 2 + @as(i32, @intCast(small.height)) + 6;
        if (p.installed and p.unlocked) {
            const n = @max(1, p.volumes.items.len);
            const rows: i32 = @intCast(std.math.divCeil(usize, n, 4) catch 1);
            grid = try l.leaf(g, .{ .min = 2 * cell_w + 4 }, .fixed(@min(2, rows) * line_h + 4), .{});
            if (p.defaultIndex()) |d| {
                chosen_text = std.fmt.bufPrint(&chosen_buf, "Your computer starts up from \u{201c}{s}\u{201d}.", .{p.volumes.items[d].name}) catch "";
            } else chosen_text = "No startup disk is chosen.";
            chosen_label = try l.wrapLabel(g, chosen_text, .normal, .{});
            next_check = try l.checkBox(g, "Just for the next restart", .{});
            if (p.nextIndex()) |i| {
                next_text = std.fmt.bufPrint(&next_buf, "At the next restart only, it starts up from \u{201c}{s}\u{201d}.", .{p.volumes.items[i].name}) catch "";
                const row = try l.row(g, .{});
                next_row = .{
                    .label = try l.wrapLabel(row, next_text, .small, .{ .expand = true }),
                    .clear = try l.button(row, "Clear", .{ .min_width = 80, .@"align" = .start }),
                };
            }
        } else if (p.installed) {
            locked_label = try l.wrapLabel(g, locked_text, .normal, .{});
        }

        // The lock, and Restart.
        const foot = try l.row(l.root, .{ .spacing = .half });
        const bh = u.theme.metrics.button_height;
        const lock_box = if (p.installed) try l.leaf(foot, .fixed(bh + 8), .fixed(bh + 8), .{ .@"align" = .center }) else null;
        const lock_text = if (p.unlocked) "Click the lock to prevent further changes." else "Click the lock to make changes.";
        const lock_label = if (p.installed) try l.label(foot, lock_text, .normal, .{ .expand = true, .@"align" = .center }) else null;
        if (!p.installed) _ = try l.glue(foot);
        const restart_button = try l.button(foot, "Restart\u{2026}", .{ .min_width = 100, .@"align" = .center });

        // Restart, asked about.
        var confirm: ?struct { group: ui.Layout.Handle, question: ui.Layout.Handle, cancel: ui.Layout.Handle, ok: ui.Layout.Handle } = null;
        var question_buf: [320]u8 = undefined;
        var question: []const u8 = "";
        if (p.confirming) {
            const target = if (p.nextIndex()) |i| p.volumes.items[i].name else if (p.defaultIndex()) |d| p.volumes.items[d].name else "";
            question = if (target.len > 0)
                std.fmt.bufPrint(&question_buf, "Are you sure you want to restart the computer now? It will start up from \u{201c}{s}\u{201d}. Programs that are open may lose work you have not saved.", .{target}) catch ""
            else
                "Are you sure you want to restart the computer now? Programs that are open may lose work you have not saved.";
            const cg = try l.group(l.root, .{});
            const q = try l.wrapLabel(cg, question, .normal, .{});
            const row = try l.row(cg, .{ .spacing = .half });
            _ = try l.glue(row);
            confirm = .{ .group = cg, .question = q, .cancel = try l.button(row, "Cancel", .{ .min_width = 90 }), .ok = try l.button(row, "Restart", .{ .min_width = 90 }) };
        }
        const note = try l.wrapLabel(l.root, p.status, .small, .{});
        l.solve();

        u.frameBox(l.rect(g), "Startup Disk");
        u.label(l.rect(intro_label), intro, .{ .wrap = true });
        if (grid) |h| {
            // The selection follows the disk it starts up from, or the one
            // being chosen.
            p.list.selected = p.choosing orelse if (p.next_only) (p.nextIndex() orelse p.defaultIndex()) else p.defaultIndex();
            const res = u.grid(Id.of("sd-disks", 0), l.rect(h), p.volumes.items.len, &p.list, Ui.delegate(p, drawVolume), .{ .cell_width = cell_w, .cell_height = line_h });
            if (res.clicked and !u.measuring and !busy) if (p.list.selected) |i| {
                const v = p.volumes.items[i];
                if (if (p.next_only) !v.next else !v.default) p.choose(i);
            };
        }
        if (chosen_label) |h| u.label(l.rect(h), chosen_text, .{ .wrap = true });
        if (next_check) |h| _ = u.checkBox(Id.of("sd-next", 0), l.rect(h), "Just for the next restart", &p.next_only);
        if (next_row) |h| {
            u.label(l.rect(h.label), next_text, .{ .font = small, .wrap = true });
            if (u.button(Id.of("sd-clear-next", 0), l.rect(h.clear), "Clear", .{ .enabled = !busy }) and !u.measuring) p.clearNext();
        }
        if (locked_label) |h| u.label(l.rect(h), locked_text, .{ .wrap = true, .color = u.theme.palette.secondary });

        if (lock_box) |h| {
            const r = l.rect(h);
            if (u.button(Id.of("sd-lock", 0), r, "", .{ .enabled = !busy }) and !u.measuring) {
                if (p.unlocked) p.lock() else p.unlock();
            }
            if (u.painting()) {
                const pushed: i32 = @intFromBool(u.active == Id.of("sd-lock", 0) and r.contains(u.pointer));
                drawPadlock(u, .{ .x = r.x + pushed, .y = r.y + pushed, .w = r.w, .h = r.h }, p.unlocked, if (busy) u.theme.palette.disabled else u.theme.palette.black);
            }
        }
        if (lock_label) |h| u.label(l.rect(h), lock_text, .{});
        if (u.button(Id.of("sd-restart", 0), l.rect(restart_button), "Restart\u{2026}", .{ .enabled = !p.confirming and !p.restarting }) and !u.measuring) {
            p.confirming = true;
            p.say("", false);
        }
        if (confirm) |h| {
            u.frameBox(l.rect(h.group), "Restart");
            u.label(l.rect(h.question), question, .{ .wrap = true });
            if (u.button(Id.of("sd-restart-cancel", 0), l.rect(h.cancel), "Cancel", .{})) p.confirming = false;
            if (u.button(Id.of("sd-restart-ok", 0), l.rect(h.ok), "Restart", .{}) and !u.measuring) p.restart();
        }
        u.label(l.rect(note), p.status, .{ .font = small, .wrap = true, .color = if (p.failed) error_color else null });
    }
};

/// A padlock in the middle of `r`, its shackle open when `open`, sized
/// for the button it is drawn on.
fn drawPadlock(u: *Ui, r: Rect, open: bool, col: ui.Color) void {
    const s = r.h;
    const t = @max(2, @divTrunc(s, 16));
    const bw = @divTrunc(s * 7, 16);
    const bh = @divTrunc(s * 5, 16);
    const sh = @divTrunc(s, 4);
    const sw = @divTrunc(s * 5, 16);
    // The shackle: two posts and a bar, lifted and swung right when open,
    // and the whole of it centred either way.
    const swing = if (open) sw - t else 0;
    const lift = if (open) t else 0;
    const x = r.x + @divTrunc(r.w - bw - swing, 2);
    const y = r.y + @divTrunc(r.h - bh - sh - lift, 2) + sh + lift;
    const sx = if (open) x + bw - t else x + @divTrunc(bw - sw, 2);
    const sy = y - sh - lift;
    u.fill(.{ .x = sx, .y = sy, .w = sw, .h = t }, col);
    u.fill(.{ .x = sx, .y = sy, .w = t, .h = y - sy - lift }, col);
    u.fill(.{ .x = sx + sw - t, .y = sy, .w = t, .h = y - sy }, col);
    // The body, with a keyhole.
    u.fill(.{ .x = x, .y = y, .w = bw, .h = bh }, col);
    u.fill(.{ .x = x + @divTrunc(bw - t, 2), .y = y + @divTrunc(bh, 4), .w = t, .h = @divTrunc(bh, 2) }, u.theme.palette.gray);
}

//! Screen Lock: when WayStep blanks and locks the screen, as GNOME's
//! Screen Lock settings and KDE's Screen Locking page set it: how long
//! without input before the screen goes blank, whether it then locks and
//! how soon, locking before the computer sleeps, and the locker WayStep
//! runs (waystep-lock by default), with a warning when it is not installed.
//! Lock Now asks logind to lock the session, as `loginctl lock-session`.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;

const gpa = std.heap.c_allocator;

/// A delay chosen from a list, in seconds, as GNOME offers them. A value
/// set some other way shows as one more item.
const Delays = struct {
    values: []const i32,
    names: []const []const u8,
    /// The value when it is not one of `values`.
    other: ?i32 = null,
    other_name: [32]u8 = undefined,
    other_len: usize = 0,

    fn index(d: *Delays, v: i32) usize {
        for (d.values, 0..) |x, i| if (x == v) {
            d.other = null;
            return i;
        };
        d.other = v;
        const s = std.fmt.bufPrint(&d.other_name, "{d} seconds", .{v}) catch "Other";
        d.other_len = s.len;
        return d.values.len;
    }

    /// The items for the pop-up, in `buf`.
    fn items(d: *const Delays, buf: [][]const u8) [][]const u8 {
        @memcpy(buf[0..d.names.len], d.names);
        if (d.other == null) return buf[0..d.names.len];
        buf[d.names.len] = d.other_name[0..d.other_len];
        return buf[0 .. d.names.len + 1];
    }
};

const blank_values = [_]i32{ 60, 120, 180, 240, 300, 480, 600, 720, 900, 0 };
const blank_names = [_][]const u8{ "1 minute", "2 minutes", "3 minutes", "4 minutes", "5 minutes", "8 minutes", "10 minutes", "12 minutes", "15 minutes", "Never" };
const lock_values = [_]i32{ 0, 30, 60, 120, 180, 300, 1800, 3600 };
const lock_names = [_][]const u8{ "When it goes blank", "30 seconds later", "1 minute later", "2 minutes later", "3 minutes later", "5 minutes later", "30 minutes later", "1 hour later" };

pub const Page = struct {
    blank: Delays = .{ .values = &blank_values, .names = &blank_names },
    blank_sel: usize = 0,
    lock_delay: Delays = .{ .values = &lock_values, .names = &lock_names },
    lock_sel: usize = 0,
    lock: bool,
    on_suspend: bool,
    command: ui.TextField,
    /// The locker field had the keyboard in the last pass.
    editing: bool = false,
    found: bool = true,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        const s = &app.store;
        var p: Page = .{
            .lock = s.readBool("ScreenLock", true),
            .on_suspend = s.readBool("LockOnSuspend", true),
            .command = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 }),
        };
        p.blank_sel = p.blank.index(s.readInt("ScreenBlankDelay", 300));
        p.lock_sel = p.lock_delay.index(s.readInt("ScreenLockDelay", 0));
        const cmd = s.readString(gpa, "LockCommand");
        defer if (cmd) |x| gpa.free(x);
        p.command.setText(gpa, cmd orelse "waystep-lock -f") catch {};
        p.found = installed(app, p.command.text.items);
        return p;
    }

    fn saved(p: *Page, r: anyerror!void) void {
        p.status = if (r) |_| "" else |_| "Could not save the setting.";
    }

    fn saveCommand(p: *Page, app: *App) void {
        const text = std.mem.trim(u8, p.command.text.items, " \t");
        p.found = installed(app, text);
        const v = toolkit.proplist.PropList.createString(gpa, text) catch return;
        defer v.release();
        p.saved(app.store.writePl("LockCommand", v));
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        var items_buf: [12][]const u8 = undefined;

        const row = u.theme.metrics.row_height;
        const fh = u.theme.metrics.field_height;
        const lh = u.theme.metrics.line_height;

        // Blanking.
        const bx = area.x + 12;
        const by = area.y + u.theme.metrics.frame_top;
        const bw = @max(174, u.labelWidth(null, "Blank the screen after") + 4);
        const blank_hint = "without using the keyboard or mouse. Video players keep it on while they play.";
        const bhy = by + fh + 8;
        const bhh = @max(14, u.wrapHeight(u.theme.small, area.w - 24, blank_hint));
        const br: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = bhy + bhh + 12 - area.y };
        u.frameBox(br, "Blank Screen");
        u.label(.{ .x = bx, .y = by + @divTrunc(fh - lh, 2), .w = bw - 4, .h = lh }, "Blank the screen after", .{});
        const blank_items = p.blank.items(&items_buf);
        if (try u.popUp(Id.of("lk-blank", 0), .{ .x = bx + bw, .y = by, .w = u.popUpWidth(blank_items, 180), .h = fh }, &p.blank_sel, .{ .items = blank_items })) if (p.blank_sel < blank_values.len) {
            p.saved(app.store.writeInt("ScreenBlankDelay", blank_values[p.blank_sel]));
            p.blank_sel = p.blank.index(blank_values[p.blank_sel]);
        };
        u.label(.{ .x = bx, .y = bhy, .w = br.w - 24, .h = bhh }, blank_hint, .{ .font = u.theme.small, .wrap = true });

        // A note across the page's foot.
        const note = if (p.status.len > 0) p.status else "Changes apply at once.";
        const note_h = @max(u.theme.metrics.small_height, u.wrapHeight(u.theme.small, area.w, note));

        // Locking.
        const lr: Rect = .{ .x = area.x, .y = br.y + br.h + 12, .w = area.w, .h = area.y + area.h - br.y - br.h - 12 - note_h - 4 };
        u.frameBox(lr, "Lock");
        const x = lr.x + 12;
        const y0 = lr.y + u.theme.metrics.frame_top - 2;
        if (u.checkBox(Id.of("lk-auto", 0), .{ .x = x, .y = y0, .w = lr.w - 24, .h = row }, "Lock the screen automatically", &p.lock))
            p.saved(app.store.writeBool("ScreenLock", p.lock));
        const never = p.blank_sel < blank_values.len and blank_values[p.blank_sel] == 0;
        const dy = y0 + row + 6;
        const dl = @max(150, u.labelWidth(null, "Lock") + 2);
        const lock_items = p.lock_delay.items(&items_buf);
        const dw = u.popUpWidth(lock_items, 180);
        u.label(.{ .x = x + 24, .y = dy + @divTrunc(fh - lh, 2), .w = dl, .h = lh }, "Lock", .{ .color = if (p.lock and !never) u.theme.palette.black else u.theme.palette.dark_gray });
        if (try u.popUp(Id.of("lk-delay", 0), .{ .x = x + 24 + dl, .y = dy, .w = dw, .h = fh }, &p.lock_sel, .{ .items = lock_items, .enabled = p.lock and !never })) if (p.lock_sel < lock_values.len) {
            p.saved(app.store.writeInt("ScreenLockDelay", lock_values[p.lock_sel]));
            p.lock_sel = p.lock_delay.index(lock_values[p.lock_sel]);
        };
        // Beside the pop-up, else below it, where room is kept for it.
        const never_text = "The screen never blanks.";
        const nx = x + 24 + dl + dw + 10;
        const beside = nx + u.labelWidth(u.theme.small, never_text) <= lr.x + lr.w - 12;
        const sy = dy + fh + 12 + if (beside) 0 else u.theme.metrics.small_height + 2;
        if (never and p.lock) {
            if (beside)
                u.label(.{ .x = nx, .y = dy + @divTrunc(fh - u.theme.metrics.small_height, 2), .w = lr.x + lr.w - 12 - nx, .h = u.theme.metrics.small_height }, never_text, .{ .font = u.theme.small })
            else
                u.label(.{ .x = x + 24 + dl, .y = dy + fh + 2, .w = lr.x + lr.w - 12 - (x + 24 + dl), .h = u.theme.metrics.small_height }, never_text, .{ .font = u.theme.small });
        }
        if (u.checkBox(Id.of("lk-suspend", 0), .{ .x = x, .y = sy, .w = lr.w - 24, .h = row }, "Lock before the computer sleeps", &p.on_suspend))
            p.saved(app.store.writeBool("LockOnSuspend", p.on_suspend));

        // The locker.
        const cy = sy + row + 16;
        const kw = @max(62, u.labelWidth(null, "Locker") + 2);
        u.label(.{ .x = x, .y = cy + @divTrunc(fh - lh, 2) + 1, .w = kw - 2, .h = lh }, "Locker", .{});
        const res = try u.textField(Id.of("lk-command", 0), &p.command, .{ .x = x + kw, .y = cy, .w = lr.w - 24 - kw, .h = fh }, .{});
        // Saved when Return is pressed or the field loses the keyboard.
        if (res == .submitted or (p.editing and !u.focused(Id.of("lk-command", 0)))) p.saveCommand(app);
        p.editing = u.focused(Id.of("lk-command", 0));
        const hint = if (!p.found) "This program is not installed, so WayStep cannot lock the screen. Install waystep-lock, or name another locker." else "A locker that uses the Wayland session lock, such as waystep-lock -f or swaylock -f.";
        const hw = lr.w - 24 - kw;
        u.label(.{ .x = x + kw, .y = cy + fh + 4, .w = hw, .h = @max(28, u.wrapHeight(u.theme.small, hw, hint)) }, hint, .{ .font = u.theme.small, .wrap = true, .color = if (p.found) u.theme.palette.black else .{ .r = 0x90, .g = 0, .b = 0 } });
        const bh = u.theme.metrics.button_height;
        if (u.button(Id.of("lk-now", 0), .{ .x = x, .y = lr.y + lr.h - 12 - bh, .w = u.buttonWidth("Lock Now", 120), .h = bh }, "Lock Now", .{ .enabled = p.found }))
            p.status = if (lockSession()) "" else "logind did not lock the session.";

        u.label(.{ .x = area.x, .y = area.y + area.h - note_h, .w = area.w, .h = note_h }, note, .{ .font = u.theme.small, .wrap = true, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else u.theme.palette.black });
    }
};

/// Whether the command's program is on PATH, or at the path it names.
fn installed(app: *App, cmd: []const u8) bool {
    const t = std.mem.trim(u8, cmd, " \t");
    const prog = t[0 .. std.mem.indexOfAny(u8, t, " \t") orelse t.len];
    if (prog.len == 0) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.mem.indexOfScalar(u8, prog, '/') != null) {
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{prog}, 0) catch return false;
        return c.access(z.ptr, c.X_OK) == 0;
    }
    var it = std.mem.tokenizeScalar(u8, app.store.env.get("PATH") orelse "/usr/bin:/bin", ':');
    while (it.next()) |dir| {
        const z = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, prog }, 0) catch continue;
        if (c.access(z.ptr, c.X_OK) == 0) return true;
    }
    return false;
}

/// logind's LockSession for this session, which WayStep answers.
fn lockSession() bool {
    const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return false;
    defer {
        c.dbus_connection_close(conn);
        c.dbus_connection_unref(conn);
    }
    const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "LockSession") orelse return false;
    defer c.dbus_message_unref(m);
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(m, &it);
    // The empty id is the caller's session.
    var id: [*:0]const u8 = "";
    _ = c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_STRING, @ptrCast(&id));
    const reply = c.dbus_connection_send_with_reply_and_block(conn, m, 2000, null) orelse return false;
    defer c.dbus_message_unref(reply);
    return c.dbus_message_get_type(reply) == c.DBUS_MESSAGE_TYPE_METHOD_RETURN;
}

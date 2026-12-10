//! Screen Lock: when WayStep blanks and locks the screen, as GNOME's
//! Screen Lock settings and KDE's Screen Locking page set it: how long
//! without input before the screen goes blank, whether it then locks and
//! how soon, locking before the computer sleeps, and the locker WayStep
//! runs (swaylock by default), with a warning when it is not installed.
//! Lock Now asks logind to lock the session, as `loginctl lock-session`.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const wings = toolkit.wings;
const ui_mod = @import("../ui.zig");
const Ui = ui_mod.Ui;
const Rect = ui_mod.Rect;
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
    command: wings.TextField,
    /// The locker field had the keyboard in the last pass.
    editing: bool = false,
    found: bool = true,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        const s = &app.store;
        var p: Page = .{
            .lock = s.readBool("ScreenLock", true),
            .on_suspend = s.readBool("LockOnSuspend", true),
            .command = wings.TextField.init(app.ui.scr.normal_font, .{ .h = 22 }),
        };
        p.blank_sel = p.blank.index(s.readInt("ScreenBlankDelay", 300));
        p.lock_sel = p.lock_delay.index(s.readInt("ScreenLockDelay", 0));
        const cmd = s.readString(gpa, "LockCommand");
        defer if (cmd) |x| gpa.free(x);
        p.command.setText(cmd orelse "swaylock -f");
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

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;
        var items_buf: [12][]const u8 = undefined;

        // Blanking.
        const br: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = 78 };
        u.frameBox(br, "Blank Screen");
        u.label(.{ .x = br.x + 12, .y = br.y + 25, .w = 170, .h = 16 }, "Blank the screen after", .{});
        if (u.popUp(Ui.id("lk-blank", 0), .{ .x = br.x + 186, .y = br.y + 22, .w = 180, .h = 22 }, p.blank.items(&items_buf), &p.blank_sel, true)) if (p.blank_sel < blank_values.len) {
            p.saved(app.store.writeInt("ScreenBlankDelay", blank_values[p.blank_sel]));
            p.blank_sel = p.blank.index(blank_values[p.blank_sel]);
        };
        u.label(.{ .x = br.x + 12, .y = br.y + 52, .w = br.w - 24, .h = 14 }, "without using the keyboard or mouse. Video players keep it on while they play.", .{ .font = u.small_font });

        // Locking.
        const lr: Rect = .{ .x = area.x, .y = br.y + br.h + 12, .w = area.w, .h = area.y + area.h - br.y - br.h - 12 - 18 };
        u.frameBox(lr, "Lock");
        const x = lr.x + 12;
        if (u.checkBox(Ui.id("lk-auto", 0), .{ .x = x, .y = lr.y + 20, .w = 300, .h = 20 }, "Lock the screen automatically", &p.lock))
            p.saved(app.store.writeBool("ScreenLock", p.lock));
        const never = p.blank_sel < blank_values.len and blank_values[p.blank_sel] == 0;
        u.label(.{ .x = x + 24, .y = lr.y + 49, .w = 150, .h = 16 }, "Lock", .{ .color = if (p.lock and !never) wings.black else wings.dark_gray });
        if (u.popUp(Ui.id("lk-delay", 0), .{ .x = x + 174, .y = lr.y + 46, .w = 180, .h = 22 }, p.lock_delay.items(&items_buf), &p.lock_sel, p.lock and !never)) if (p.lock_sel < lock_values.len) {
            p.saved(app.store.writeInt("ScreenLockDelay", lock_values[p.lock_sel]));
            p.lock_sel = p.lock_delay.index(lock_values[p.lock_sel]);
        };
        if (never and p.lock) u.label(.{ .x = x + 364, .y = lr.y + 50, .w = lr.w - 388, .h = 14 }, "The screen never blanks.", .{ .font = u.small_font });
        if (u.checkBox(Ui.id("lk-suspend", 0), .{ .x = x, .y = lr.y + 80, .w = 300, .h = 20 }, "Lock before the computer sleeps", &p.on_suspend))
            p.saved(app.store.writeBool("LockOnSuspend", p.on_suspend));

        // The locker.
        const cy = lr.y + 116;
        u.label(.{ .x = x, .y = cy + 4, .w = 60, .h = 16 }, "Locker", .{});
        const res = u.textField(Ui.id("lk-command", 0), &p.command, .{ .x = x + 62, .y = cy, .w = lr.w - 24 - 62, .h = 22 });
        // Saved when Return is pressed or the field loses the keyboard.
        if (res == .submitted or (p.editing and !p.command.focused)) p.saveCommand(app);
        p.editing = p.command.focused;
        const hint = if (!p.found) "This program is not installed, so WayStep cannot lock the screen. Install swaylock, or name another locker." else "A locker that uses the Wayland session lock, such as swaylock -f.";
        u.label(.{ .x = x + 62, .y = cy + 26, .w = lr.w - 24 - 62, .h = 28 }, hint, .{ .font = u.small_font, .wrap = true, .color = if (p.found) wings.black else .{ .r = 0x90, .g = 0, .b = 0 } });
        if (u.button(Ui.id("lk-now", 0), .{ .x = x, .y = lr.y + lr.h - 36, .w = 120, .h = 24 }, "Lock Now", p.found))
            p.status = if (lockSession()) "" else "logind did not lock the session.";

        const note = if (p.status.len > 0) p.status else "Changes apply at once.";
        u.label(.{ .x = area.x, .y = area.y + area.h - 14, .w = area.w, .h = 14 }, note, .{ .font = u.small_font, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else wings.black });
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

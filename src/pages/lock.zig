//! Screen Lock: when WayStep blanks and locks the screen, as GNOME's
//! Screen Lock settings and KDE's Screen Locking page set it: how long
//! without input before the screen goes blank, and whether it dims first
//! (ScreenDim), whether it then locks and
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
pub const Delays = struct {
    values: []const i32,
    names: []const []const u8,
    /// The value when it is not one of `values`.
    other: ?i32 = null,
    other_name: [32]u8 = undefined,
    other_len: usize = 0,

    pub fn index(d: *Delays, v: i32) usize {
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
    pub fn items(d: *const Delays, buf: [][]const u8) [][]const u8 {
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
    dim: bool,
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
            .dim = s.readBool("ScreenDim", true),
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
        const small = u.theme.small;
        var blank_buf: [12][]const u8 = undefined;
        var lock_buf: [12][]const u8 = undefined;
        const blank_items = p.blank.items(&blank_buf);
        const lock_items = p.lock_delay.items(&lock_buf);
        var l = try u.layout(area, .{ .spacing = .wide });

        // Blanking: the delay and what it counts read as one line.
        const blank_group = try l.group(l.root, .{});
        const blank_row = try l.row(blank_group, .{ .spacing = .half });
        const blank_text = "Blank the screen after";
        const blank_label = try l.label(blank_row, blank_text, .normal, .{});
        const blank_pop = try l.popUp(blank_row, blank_items, .{ .min_width = 180, .@"align" = .center });
        const idle_text = "without using the keyboard or mouse.";
        const idle_label = try l.wrapLabel(blank_row, idle_text, .small, .{ .expand = true, .@"align" = .center });
        const blank_hint = "Video players keep the screen on while they play.";
        const blank_hint_label = try l.wrapLabel(blank_group, blank_hint, .small, .{});
        const dim_text = "Dim the screen before it blanks";
        const dim_check = try l.wrapCheckBox(blank_group, dim_text, .{});

        // Locking: the delay in from the check box it depends on, its
        // pop-up level with the blanking's.
        const lock_group = try l.group(l.root, .{ .expand = true });
        const auto = try l.wrapCheckBox(lock_group, "Lock the screen automatically", .{});
        const delay_row = try l.row(lock_group, .{ .spacing = .half });
        const indent = App.noteIndent(u);
        _ = try l.leaf(delay_row, .fixed(indent - @divTrunc(u.theme.metrics.item_spacing, 2)), .{}, .{});
        const delay_label = try l.label(delay_row, "Lock", .normal, .{ .min_width = u.labelWidth(null, blank_text) - indent });
        const delay_pop = try l.popUp(delay_row, lock_items, .{ .min_width = 180 });
        const never_text = "The screen never blanks.";
        const never_label = try l.wrapLabel(delay_row, never_text, .small, .{ .expand = true });
        const suspend_check = try l.wrapCheckBox(lock_group, "Lock before the computer sleeps", .{});

        // The locker, its hint below its field.
        const locker = try l.form(lock_group, .{ .spacing = .half });
        const command = try l.formRow(locker, "Locker");
        const command_field = try l.field(command.row, .{ .expand = true });
        const hint = if (!p.found) "This program is not installed, so WayStep cannot lock the screen. Install waystep-lock, or name another locker." else "A locker that uses the Wayland session lock, such as waystep-lock -f or swaylock -f.";
        const hint_row = try l.formRow(locker, "");
        const hint_label = try l.wrapLabel(hint_row.row, hint, .small, .{ .expand = true });
        _ = try l.glue(lock_group);
        const now = try l.button(lock_group, "Lock Now", .{ .min_width = 120, .@"align" = .start });

        // A note across the page's foot.
        const note = if (p.status.len > 0) p.status else "Changes apply at once.";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        // Painted and handled.
        u.frameBox(l.rect(blank_group), "Blank Screen");
        u.label(l.rect(blank_label), blank_text, .{});
        if (try u.popUp(Id.of("lk-blank", 0), l.rect(blank_pop), &p.blank_sel, .{ .items = blank_items })) if (p.blank_sel < blank_values.len) {
            p.saved(app.store.writeInt("ScreenBlankDelay", blank_values[p.blank_sel]));
            p.blank_sel = p.blank.index(blank_values[p.blank_sel]);
        };
        u.label(l.rect(idle_label), idle_text, .{ .font = small, .wrap = true });
        u.label(l.rect(blank_hint_label), blank_hint, .{ .font = small, .wrap = true });
        if (u.checkBox(Id.of("lk-dim", 0), l.rect(dim_check), dim_text, &p.dim))
            p.saved(app.store.writeBool("ScreenDim", p.dim));

        u.frameBox(l.rect(lock_group), "Lock");
        if (u.checkBox(Id.of("lk-auto", 0), l.rect(auto), "Lock the screen automatically", &p.lock))
            p.saved(app.store.writeBool("ScreenLock", p.lock));
        const never = p.blank_sel < blank_values.len and blank_values[p.blank_sel] == 0;
        u.label(l.rect(delay_label), "Lock", .{ .color = if (p.lock and !never) u.theme.palette.black else u.theme.palette.dark_gray });
        if (try u.popUp(Id.of("lk-delay", 0), l.rect(delay_pop), &p.lock_sel, .{ .items = lock_items, .enabled = p.lock and !never })) if (p.lock_sel < lock_values.len) {
            p.saved(app.store.writeInt("ScreenLockDelay", lock_values[p.lock_sel]));
            p.lock_sel = p.lock_delay.index(lock_values[p.lock_sel]);
        };
        if (never and p.lock) u.label(l.rect(never_label), never_text, .{ .font = small, .wrap = true });
        if (u.checkBox(Id.of("lk-suspend", 0), l.rect(suspend_check), "Lock before the computer sleeps", &p.on_suspend))
            p.saved(app.store.writeBool("LockOnSuspend", p.on_suspend));

        u.label(l.rect(command.label), "Locker", .{});
        const res = try u.textField(Id.of("lk-command", 0), &p.command, l.rect(command_field), .{});
        // Saved when Return is pressed or the field loses the keyboard.
        if (res == .submitted or (p.editing and !u.focused(Id.of("lk-command", 0)))) p.saveCommand(app);
        p.editing = u.focused(Id.of("lk-command", 0));
        u.label(l.rect(hint_label), hint, .{ .font = small, .wrap = true, .color = if (p.found) null else .{ .r = 0x90, .g = 0, .b = 0 } });
        if (u.button(Id.of("lk-now", 0), l.rect(now), "Lock Now", .{ .enabled = p.found }))
            p.status = if (lockSession()) "" else "logind did not lock the session.";

        u.label(l.rect(note_label), note, .{ .font = small, .wrap = true, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else null });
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

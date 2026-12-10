//! Notifications: how WayStep shows the desktop notifications programs
//! send, as GNOME's Notifications panel and KDE's Notifications page set
//! it: whether WayStep shows them at all, Do Not Disturb, the corner they
//! appear in, chosen on a picture of the screen, and how long they stay.
//! A button sends a notification to try the settings.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const wings = toolkit.wings;
const ui_mod = @import("../ui.zig");
const Ui = ui_mod.Ui;
const Rect = ui_mod.Rect;
const App = @import("../main.zig").App;

/// NotificationPosition's values, and where each puts a notification on
/// the picture of the screen: 0 left, 1 centre, 2 right; 0 top, 2 bottom.
const positions = [_][]const u8{ "TopRight", "TopLeft", "BottomRight", "BottomLeft", "Top" };
const position_names = [_][]const u8{ "Top right", "Top left", "Bottom right", "Bottom left", "Top centre" };
const position_cells = [_][2]u2{ .{ 2, 0 }, .{ 0, 0 }, .{ 2, 2 }, .{ 0, 2 }, .{ 1, 0 } };

pub const Page = struct {
    show: bool,
    dnd: bool,
    position: usize,
    /// Seconds.
    timeout: f32,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        const s = &app.store;
        return .{
            .show = s.readBool("Notifications", true),
            .dnd = s.readBool("NotificationDoNotDisturb", false),
            .position = s.readChoice("NotificationPosition", &positions, 0),
            .timeout = @floatFromInt(std.math.clamp(s.readInt("NotificationTimeout", 5), 1, 60)),
        };
    }

    fn saved(p: *Page, r: anyerror!void) void {
        p.status = if (r) |_| "" else |_| "Could not save the setting.";
    }

    fn setPosition(p: *Page, app: *App, i: usize) void {
        p.position = i;
        p.saved(app.store.write("NotificationPosition", positions[i]));
    }

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;

        // Whether they show.
        const gr: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = 112 };
        u.frameBox(gr, "Notifications");
        if (u.checkBox(Ui.id("nt-show", 0), .{ .x = gr.x + 12, .y = gr.y + 20, .w = gr.w - 24, .h = 20 }, "Show notifications", &p.show))
            p.saved(app.store.writeBool("Notifications", p.show));
        u.label(.{ .x = gr.x + 36, .y = gr.y + 40, .w = gr.w - 48, .h = 14 }, "Turn this off to use another notification program, such as mako.", .{ .font = u.small_font });
        if (u.checkBox(Ui.id("nt-dnd", 0), .{ .x = gr.x + 12, .y = gr.y + 62, .w = gr.w - 24, .h = 20 }, "Do Not Disturb", &p.dnd))
            p.saved(app.store.writeBool("NotificationDoNotDisturb", p.dnd));
        u.label(.{ .x = gr.x + 36, .y = gr.y + 82, .w = gr.w - 48, .h = 14 }, "Only critical notifications, such as a low battery, are shown.", .{ .font = u.small_font });

        // Where and how long.
        const pr: Rect = .{ .x = area.x, .y = gr.y + gr.h + 12, .w = area.w, .h = area.y + area.h - gr.y - gr.h - 12 - 18 };
        u.frameBox(pr, "Popups");
        const screen: Rect = .{ .x = pr.x + 16, .y = pr.y + 26, .w = 200, .h = 125 };
        p.picture(app, screen);
        const x = screen.x + screen.w + 24;
        const w = pr.x + pr.w - 12 - x;
        u.label(.{ .x = x, .y = screen.y + 3, .w = 70, .h = 16 }, "Position", .{});
        if (u.popUp(Ui.id("nt-position", 0), .{ .x = x + 72, .y = screen.y, .w = w - 72, .h = 22 }, &position_names, &p.position, true))
            p.setPosition(app, p.position);
        u.label(.{ .x = x, .y = screen.y + 43, .w = 70, .h = 16 }, "Show for", .{});
        const sr: Rect = .{ .x = x + 72, .y = screen.y + 40, .w = w - 72 - 70, .h = 20 };
        if (u.settingSlider(Ui.id("nt-timeout", 0), sr, &p.timeout, 1, 30))
            p.saved(app.store.writeInt("NotificationTimeout", @intFromFloat(@round(p.timeout))));
        var buf: [24]u8 = undefined;
        const secs: i32 = @intFromFloat(@round(p.timeout));
        u.label(.{ .x = sr.x + sr.w + 6, .y = sr.y + 3, .w = 64, .h = 16 }, std.fmt.bufPrint(&buf, "{d} second{s}", .{ secs, if (secs == 1) "" else "s" }) catch "", .{ .font = u.small_font });
        u.label(.{ .x = x, .y = screen.y + 68, .w = w, .h = 28 }, "Programs may ask for longer; critical notifications stay until you dismiss them.", .{ .font = u.small_font, .wrap = true });
        if (u.button(Ui.id("nt-test", 0), .{ .x = x, .y = screen.y + screen.h - 24, .w = 180, .h = 24 }, "Send a Test Notification", true)) {
            p.status = if (sendTest()) "" else "No notification service answered.";
        }

        const note = if (p.status.len > 0) p.status else "Click a notification to open it, or with the right button to dismiss it.";
        u.label(.{ .x = area.x, .y = area.y + area.h - 14, .w = area.w, .h = 14 }, note, .{ .font = u.small_font, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else wings.black });
    }

    /// The screen, with a notification in each place it can go: the
    /// chosen one dark, the others outlined; clicking one chooses it.
    fn picture(p: *Page, app: *App, r: Rect) void {
        const u = &app.ui;
        u.fill(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, wings.black);
        u.fill(r, .{ .r = 0x50, .g = 0x50, .b = 0x75 });
        const nw = 56;
        const nh = 18;
        for (position_cells, 0..) |cell, i| {
            const nx = switch (cell[0]) {
                0 => r.x + 6,
                1 => r.x + @divTrunc(r.w - nw, 2),
                else => r.x + r.w - 6 - nw,
            };
            const ny = if (cell[1] == 0) r.y + 6 else r.y + r.h - 6 - nh;
            const nr: Rect = .{ .x = nx, .y = ny, .w = nw, .h = nh };
            const on = p.position == i;
            if (u.pressIn(Ui.id("nt-cell", i), nr) != null and !on) p.setPosition(app, i);
            _ = u.released(Ui.id("nt-cell", i));
            if (on) {
                u.fill(nr, wings.gray);
                u.relief(nr, .raised);
                u.fill(.{ .x = nx + 4, .y = ny + 5, .w = 30, .h = 3 }, wings.black);
                u.fill(.{ .x = nx + 4, .y = ny + 11, .w = 44, .h = 2 }, wings.dark_gray);
            } else {
                u.fill(nr, .{ .r = 0x68, .g = 0x68, .b = 0x8a });
                u.relief(nr, .sunken);
            }
        }
    }
};

/// Sends a notification through the session bus. Whether one answered.
fn sendTest() bool {
    const conn = c.dbus_bus_get_private(c.DBUS_BUS_SESSION, null) orelse return false;
    defer {
        c.dbus_connection_close(conn);
        c.dbus_connection_unref(conn);
    }
    const m = c.dbus_message_new_method_call("org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify") orelse return false;
    defer c.dbus_message_unref(m);
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(m, &it);
    const str = struct {
        fn add(i: *c.DBusMessageIter, s: [*:0]const u8) void {
            var v = s;
            _ = c.dbus_message_iter_append_basic(i, c.DBUS_TYPE_STRING, @ptrCast(&v));
        }
    }.add;
    str(&it, "WayStep Control Centre");
    var replaces: u32 = 0;
    _ = c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_UINT32, @ptrCast(&replaces));
    str(&it, "preferences-system");
    str(&it, "This is a notification");
    str(&it, "Notifications look like this, and appear where the Notifications page puts them.");
    var arr: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "s", &arr);
    _ = c.dbus_message_iter_close_container(&it, &arr);
    var hints: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sv}", &hints);
    _ = c.dbus_message_iter_close_container(&it, &hints);
    var expire: i32 = -1;
    _ = c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_INT32, @ptrCast(&expire));
    const reply = c.dbus_connection_send_with_reply_and_block(conn, m, 2000, null) orelse return false;
    defer c.dbus_message_unref(reply);
    return c.dbus_message_get_type(reply) == c.DBUS_MESSAGE_TYPE_METHOD_RETURN;
}

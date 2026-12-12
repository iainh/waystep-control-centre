//! Notifications: how WayStep shows the desktop notifications programs
//! send, as GNOME's Notifications panel and KDE's Notifications page set
//! it: whether WayStep shows them at all, Do Not Disturb, the corner they
//! appear in, chosen on a picture of the screen, and how long they stay.
//! A button sends a notification to try the settings.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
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

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;

        const row = u.theme.metrics.row_height;
        const fh = u.theme.metrics.field_height;

        // Whether they show, each with a hint below it.
        const show_hint = "Turn this off to use another notification program, such as mako.";
        const dnd_hint = "Only critical notifications, such as a low battery, are shown.";
        const hint_w = area.w - 48;
        const show_h = @max(14, u.wrapHeight(u.theme.small, hint_w, show_hint));
        const dnd_h = @max(14, u.wrapHeight(u.theme.small, hint_w, dnd_hint));
        const y0 = area.y + u.theme.metrics.frame_top - 2;
        const dy = y0 + row + show_h + 8;
        const gr: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = dy + row + dnd_h + 16 - area.y };
        u.frameBox(gr, "Notifications");
        if (u.checkBox(Id.of("nt-show", 0), .{ .x = gr.x + 12, .y = y0, .w = gr.w - 24, .h = row }, "Show notifications", &p.show))
            p.saved(app.store.writeBool("Notifications", p.show));
        u.label(.{ .x = gr.x + 36, .y = y0 + row, .w = hint_w, .h = show_h }, show_hint, .{ .font = u.theme.small, .wrap = true });
        if (u.checkBox(Id.of("nt-dnd", 0), .{ .x = gr.x + 12, .y = dy, .w = gr.w - 24, .h = row }, "Do Not Disturb", &p.dnd))
            p.saved(app.store.writeBool("NotificationDoNotDisturb", p.dnd));
        u.label(.{ .x = gr.x + 36, .y = dy + row, .w = hint_w, .h = dnd_h }, dnd_hint, .{ .font = u.theme.small, .wrap = true });

        // A note across the page's foot.
        const note = if (p.status.len > 0) p.status else "Click a notification to open it, or with the right button to dismiss it.";
        const note_h = @max(u.theme.metrics.small_height, u.wrapHeight(u.theme.small, area.w, note));

        // Where and how long.
        const pr: Rect = .{ .x = area.x, .y = gr.y + gr.h + 12, .w = area.w, .h = area.y + area.h - gr.y - gr.h - 12 - note_h - 4 };
        u.frameBox(pr, "Popups");
        const screen: Rect = .{ .x = pr.x + 16, .y = pr.y + u.theme.metrics.frame_top + 4, .w = 200, .h = 125 };
        p.picture(app, screen);
        const x = screen.x + screen.w + 24;
        const w = pr.x + pr.w - 12 - x;
        const lw = @max(72, u.labelsWidth(&.{ "Position", "Show for" }) + 2);
        u.label(.{ .x = x, .y = screen.y + @divTrunc(fh - u.theme.metrics.line_height, 2), .w = lw - 2, .h = u.theme.metrics.line_height }, "Position", .{});
        if (try u.popUp(Id.of("nt-position", 0), .{ .x = x + lw, .y = screen.y, .w = w - lw, .h = fh }, &p.position, .{ .items = &position_names }))
            p.setPosition(app, p.position);
        const ty = screen.y + fh + 18;
        u.label(.{ .x = x, .y = ty + @divTrunc(row - u.theme.metrics.line_height, 2) + 1, .w = lw - 2, .h = u.theme.metrics.line_height }, "Show for", .{});
        const secs_w = @max(64, u.labelWidth(u.theme.small, "30 seconds"));
        const sr: Rect = .{ .x = x + lw, .y = ty, .w = w - lw - secs_w - 6, .h = row };
        if (u.settingSlider(Id.of("nt-timeout", 0), sr, &p.timeout, .{ .min = 1, .max = 30 }))
            p.saved(app.store.writeInt("NotificationTimeout", @intFromFloat(@round(p.timeout))));
        var buf: [24]u8 = undefined;
        const secs: i32 = @intFromFloat(@round(p.timeout));
        u.label(.{ .x = sr.x + sr.w + 6, .y = sr.y + @divTrunc(row - u.theme.metrics.line_height, 2) + 1, .w = secs_w, .h = u.theme.metrics.line_height }, std.fmt.bufPrint(&buf, "{d} second{s}", .{ secs, if (secs == 1) "" else "s" }) catch "", .{ .font = u.theme.small });
        const hint = "Programs may ask for longer; critical notifications stay until you dismiss them.";
        const hy = ty + row + 8;
        const hh = @max(28, u.wrapHeight(u.theme.small, w, hint));
        u.label(.{ .x = x, .y = hy, .w = w, .h = hh }, hint, .{ .font = u.theme.small, .wrap = true });
        // At the picture's foot, else below the hint.
        const bh = u.theme.metrics.button_height;
        const by = @max(screen.y + screen.h - bh, hy + hh + 5);
        if (u.button(Id.of("nt-test", 0), .{ .x = x, .y = by, .w = @min(w, u.buttonWidth("Send a Test Notification", 180)), .h = bh }, "Send a Test Notification", .{})) {
            p.status = if (sendTest()) "" else "No notification service answered.";
        }

        u.label(.{ .x = area.x, .y = area.y + area.h - note_h, .w = area.w, .h = note_h }, note, .{ .font = u.theme.small, .wrap = true, .color = if (p.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else u.theme.palette.black });
    }

    /// The screen, with a notification in each place it can go: the
    /// chosen one dark, the others outlined; clicking one chooses it.
    fn picture(p: *Page, app: *App, r: Rect) void {
        const u = &app.ui;
        u.fill(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, u.theme.palette.black);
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
            if (u.pressIn(Id.of("nt-cell", i), nr) != null and !on) p.setPosition(app, i);
            _ = u.released(Id.of("nt-cell", i));
            if (on) {
                u.fill(nr, u.theme.palette.gray);
                u.relief(nr, .raised);
                u.fill(.{ .x = nx + 4, .y = ny + 5, .w = 30, .h = 3 }, u.theme.palette.black);
                u.fill(.{ .x = nx + 4, .y = ny + 11, .w = 44, .h = 2 }, u.theme.palette.dark_gray);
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

//! Date & Time: as macOS's Date & Time preferences, through
//! systemd-timedated (org.freedesktop.timedate1): the date and time,
//! ticking; setting the time automatically (NTP) where timedated can;
//! the date and time typed in when it is set by hand; and the time zone,
//! chosen from timedated's list with a search. Each change asks polkit,
//! so the session's polkit agent may ask for an administrator's
//! password; the page keeps drawing while it does.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const dbus = @import("../dbus.zig");
const sysbus = @import("../sysbus.zig");

const gpa = std.heap.c_allocator;
const error_color: ui.Color = .{ .r = 0x90, .g = 0, .b = 0 };

const service = "org.freedesktop.timedate1";
const object = "/org/freedesktop/timedate1";

const Tag = enum(u32) { props, zones, ntp, zone, time };

pub const Page = struct {
    state: enum { unknown, running, absent } = .unknown,
    /// timedated has been asked for its settings since the page was
    /// shown.
    asked: bool = false,
    zone: []u8 = &.{},
    ntp: bool = false,
    can_ntp: bool = false,
    /// timedated's time zones, and the indexes of those the search finds.
    zones: std.ArrayList([]u8) = .empty,
    shown: std.ArrayList(usize) = .empty,
    search: ui.TextField,
    list: Ui.ListState = .{},
    /// The date and time typed in, while the time is set by hand; they
    /// tick with the clock until one is edited.
    date: ui.TextField,
    time: ui.TextField,
    edited: bool = false,
    /// Changes waiting for timedated's answer, perhaps for a password.
    setting_ntp: ?bool = null,
    setting_zone: ?[]u8 = null,
    setting_time: bool = false,
    status: []const u8 = "",
    failed: bool = false,
    status_buf: [320]u8 = undefined,

    pub fn init(app: *App) Page {
        const f = app.ui.theme.fonts.normal;
        return .{
            .search = ui.TextField.init(f, .{ .h = 22 }),
            .date = ui.TextField.init(f, .{ .h = 22 }),
            .time = ui.TextField.init(f, .{ .h = 22 }),
        };
    }

    pub fn setFonts(p: *Page, app: *App) void {
        for ([_]*ui.TextField{ &p.search, &p.date, &p.time }) |t| t.setFont(app.ui.theme.fonts.normal);
    }

    /// The page is shown: its settings are read again.
    pub fn enter(p: *Page) void {
        p.asked = false;
    }

    fn ask(p: *Page, app: *App) void {
        p.asked = true;
        app.sysbus.getAll(service, object, service, p, onReply, @intFromEnum(Tag.props));
        var call = sysbus.Call.init(service, object, service, "ListTimezones") orelse return;
        app.sysbus.send(&call, false, p, onReply, @intFromEnum(Tag.zones));
    }

    fn say(p: *Page, msg: []const u8, failed: bool) void {
        p.status = msg;
        p.failed = failed;
    }

    /// A change timedated did not make: nothing to say when the password
    /// prompt was dismissed, else why.
    fn refused(p: *Page, r: sysbus.Reply, what: []const u8) void {
        if (r.dismissed()) return;
        p.say(r.explain(&p.status_buf, what), true);
    }

    fn onReply(p: *Page, tag: u32, r: sysbus.Reply) void {
        switch (@as(Tag, @enumFromInt(tag))) {
            .props => {
                var it: c.DBusMessageIter = undefined;
                if (!r.args(&it)) {
                    p.state = .absent;
                    return;
                }
                p.state = .running;
                var props = dbus.Props.init(&it) orelse return;
                var key: []const u8 = undefined;
                var v: c.DBusMessageIter = undefined;
                while (props.next(&key, &v)) {
                    if (std.mem.eql(u8, key, "Timezone")) {
                        dbus.setString(&p.zone, dbus.string(&v));
                        useZone(p.zone);
                        p.selectCurrent();
                    } else if (std.mem.eql(u8, key, "NTP")) {
                        p.ntp = dbus.boolean(&v, p.ntp);
                    } else if (std.mem.eql(u8, key, "CanNTP")) {
                        p.can_ntp = dbus.boolean(&v, p.can_ntp);
                    }
                }
            },
            .zones => {
                var it: c.DBusMessageIter = undefined;
                if (!r.args(&it) or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
                for (p.zones.items) |z| gpa.free(z);
                p.zones.clearRetainingCapacity();
                var arr: c.DBusMessageIter = undefined;
                c.dbus_message_iter_recurse(&it, &arr);
                while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_STRING) : (_ = c.dbus_message_iter_next(&arr)) {
                    const z = gpa.dupe(u8, dbus.string(&arr)) catch continue;
                    p.zones.append(gpa, z) catch gpa.free(z);
                }
                p.filter();
            },
            .ntp => {
                const want = p.setting_ntp orelse return;
                p.setting_ntp = null;
                if (!r.ok()) return p.refused(r, "Could not change how the time is set");
                p.ntp = want;
                p.edited = false;
                p.say("", false);
            },
            .zone => {
                const z = p.setting_zone orelse return;
                p.setting_zone = null;
                if (!r.ok()) {
                    gpa.free(z);
                    return p.refused(r, "Could not change the time zone");
                }
                gpa.free(p.zone);
                p.zone = z;
                useZone(p.zone);
                p.say("", false);
            },
            .time => {
                p.setting_time = false;
                if (!r.ok()) return p.refused(r, "Could not set the date and time");
                p.edited = false;
                p.say("", false);
            },
        }
    }

    fn setNtp(p: *Page, app: *App, on: bool) void {
        var call = sysbus.Call.init(service, object, service, "SetNTP") orelse return;
        call.boolean(on);
        call.boolean(true);
        p.setting_ntp = on;
        app.sysbus.send(&call, true, p, onReply, @intFromEnum(Tag.ntp));
    }

    fn setZone(p: *Page, app: *App, zone: []const u8) void {
        var call = sysbus.Call.init(service, object, service, "SetTimezone") orelse return;
        call.string(zone);
        call.boolean(true);
        p.setting_zone = gpa.dupe(u8, zone) catch return;
        app.sysbus.send(&call, true, p, onReply, @intFromEnum(Tag.zone));
    }

    fn setTime(p: *Page, app: *App) void {
        const secs = parseLocal(p.date.text.items, p.time.text.items) orelse
            return p.say("Type the date as year-month-day, such as 2026-12-17, and the time as hours:minutes, such as 14:30.", true);
        var call = sysbus.Call.init(service, object, service, "SetTime") orelse return;
        call.int64(secs * std.time.us_per_s);
        call.boolean(false);
        call.boolean(true);
        p.setting_time = true;
        p.say("", false);
        app.sysbus.send(&call, true, p, onReply, @intFromEnum(Tag.time));
    }

    fn filter(p: *Page) void {
        p.shown.clearRetainingCapacity();
        const q = std.mem.trim(u8, p.search.text.items, " ");
        for (p.zones.items, 0..) |z, i| if (matches(z, q)) p.shown.append(gpa, i) catch {};
        p.list = .{};
        p.selectCurrent();
    }

    /// Selects the zone in use in the list, a few rows from its top.
    fn selectCurrent(p: *Page) void {
        for (p.shown.items, 0..) |zi, row| {
            if (!std.mem.eql(u8, p.zones.items[zi], p.zone)) continue;
            p.list.selected = row;
            p.list.top = row -| 2;
            return;
        }
    }

    fn selectedZone(p: *const Page) ?[]const u8 {
        const row = p.list.selected orelse return null;
        if (row >= p.shown.items.len) return null;
        return p.zones.items[p.shown.items[row]];
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        if (!p.asked and u.painting()) p.ask(app);
        switch (p.state) {
            .unknown => return message(app, area, "Asking systemd-timedated\u{2026}"),
            .absent => return message(app, area, "systemd-timedated is not running, so the date, time and time zone cannot be changed here."),
            .running => {},
        }
        const small = u.theme.small;
        const now = c.time(null);
        var tm: c.struct_tm = undefined;
        _ = c.localtime_r(&now, &tm);
        var clock_buf: [64]u8 = undefined;
        var day_buf: [96]u8 = undefined;
        const clock = format(&clock_buf, "%H:%M:%S", &tm);
        const day = format(&day_buf, "%A %-d %B %Y", &tm);
        const manual = !p.ntp or !p.can_ntp;
        // The fields tick with the clock until one is typed in.
        if (manual and !p.edited and !u.focused(Id.of("dt-date", 0)) and !u.focused(Id.of("dt-time", 0))) {
            var b: [32]u8 = undefined;
            p.date.setText(gpa, format(&b, "%Y-%m-%d", &tm)) catch {};
            p.time.setText(gpa, format(&b, "%H:%M:%S", &tm)) catch {};
        }

        var l = try u.layout(area, .{ .spacing = .wide });
        const clock_group = try l.group(l.root, .{});
        const clock_label = try l.label(clock_group, clock, .title, .{});
        const day_label = try l.label(clock_group, day, .normal, .{});
        const auto_text = "Set the time automatically";
        const auto = if (p.can_ntp) try l.wrapCheckBox(clock_group, auto_text, .{}) else null;
        var date_row: ui.Layout.FormRow = undefined;
        var time_row: ui.Layout.FormRow = undefined;
        var date_field: ui.Layout.Handle = undefined;
        var time_field: ui.Layout.Handle = undefined;
        var set_button: ui.Layout.Handle = undefined;
        const set_text = "Set Date & Time";
        if (manual) {
            const form = try l.form(clock_group, .{ .spacing = .half });
            date_row = try l.formRow(form, "Date");
            date_field = try l.field(date_row.row, .{ .min_width = 8 * u.theme.metrics.line_height });
            time_row = try l.formRow(form, "Time");
            time_field = try l.field(time_row.row, .{ .min_width = 8 * u.theme.metrics.line_height });
            set_button = try l.button(time_row.row, set_text, .{ .min_width = 120 });
        }
        const clock_hint = if (!p.can_ntp)
            "This computer cannot set its time from the network: systemd-timesyncd or another NTP service is not installed."
        else if (manual)
            "Type the date as year-month-day and the time in 24 hours, then set them."
        else
            "The time comes from time servers on the network.";
        const clock_hint_label = try l.wrapLabel(clock_group, clock_hint, .small, .{});

        const zone_group = try l.group(l.root, .{ .expand = true });
        var zone_buf: [160]u8 = undefined;
        const zone_text = zoneText(&zone_buf, p.zone, &tm);
        const zone_label = try l.label(zone_group, zone_text, .normal, .{});
        const search = try l.field(zone_group, .{});
        const list = try l.list(zone_group, 6, .{ .expand = true });
        const zone_foot = try l.row(zone_group, .{});
        _ = try l.glue(zone_foot);
        const set_zone_text = "Set Time Zone";
        const set_zone = try l.button(zone_foot, set_zone_text, .{ .min_width = 120 });

        const note = if (p.status.len > 0) p.status else if (p.setting_ntp != null or p.setting_zone != null or p.setting_time) "Waiting for permission\u{2026}" else "Changes apply to everyone who uses this computer.";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        // Painted and handled.
        u.frameBox(l.rect(clock_group), "Date & Time");
        u.label(l.rect(clock_label), clock, .{ .font = u.theme.title });
        u.label(l.rect(day_label), day, .{});
        if (auto) |h| {
            var on = p.setting_ntp orelse p.ntp;
            if (u.checkBox(Id.of("dt-ntp", 0), l.rect(h), auto_text, &on) and p.setting_ntp == null and !u.measuring) p.setNtp(app, on);
        }
        if (manual) {
            u.label(l.rect(date_row.label), "Date", .{});
            u.label(l.rect(time_row.label), "Time", .{});
            const r1 = try u.textField(Id.of("dt-date", 0), &p.date, l.rect(date_field), .{});
            const r2 = try u.textField(Id.of("dt-time", 0), &p.time, l.rect(time_field), .{});
            if (r1 == .edited or r2 == .edited) p.edited = true;
            const can_set = !p.setting_time;
            if ((u.button(Id.of("dt-set-time", 0), l.rect(set_button), set_text, .{ .enabled = can_set }) or ((r1 == .submitted or r2 == .submitted) and can_set)) and !u.measuring) p.setTime(app);
        }
        u.label(l.rect(clock_hint_label), clock_hint, .{ .font = small, .wrap = true });

        u.frameBox(l.rect(zone_group), "Time Zone");
        u.label(l.rect(zone_label), zone_text, .{});
        if (try u.textField(Id.of("dt-search", 0), &p.search, l.rect(search), .{ .placeholder = "Search time zones" }) == .edited) p.filter();
        const res = u.list(Id.of("dt-zones", 0), l.rect(list), p.shown.items.len, &p.list, Ui.delegate(p, drawZone), .{});
        const chosen = p.selectedZone();
        const differs = if (chosen) |z| !std.mem.eql(u8, z, p.zone) else false;
        const can_zone = differs and p.setting_zone == null;
        if ((u.button(Id.of("dt-set-zone", 0), l.rect(set_zone), set_zone_text, .{ .enabled = can_zone }) or (res.double_clicked and can_zone)) and !u.measuring) p.setZone(app, chosen.?);
        u.label(l.rect(note_label), note, .{ .font = small, .wrap = true, .color = if (p.failed and p.status.len > 0) error_color else null });
    }

    fn drawZone(p: *Page, u: *Ui, row: Ui.Row) void {
        const z = p.zones.items[p.shown.items[row.index]];
        var buf: [128]u8 = undefined;
        const name = readable(&buf, z);
        const fh: i32 = @intCast(u.theme.fonts.normal.height);
        const in_use = std.mem.eql(u8, z, p.zone);
        u.label(.{ .x = 4, .y = @divTrunc(row.rect.h - fh, 2), .w = row.rect.w - 8, .h = fh }, name, .{ .font = if (in_use) u.theme.fonts.bold else null });
    }
};

fn message(app: *App, area: Rect, text: []const u8) !void {
    const u = &app.ui;
    var l = try u.layout(area, .{});
    const g = try l.group(l.root, .{});
    const t = try l.wrapLabel(g, text, .normal, .{});
    l.solve();
    u.frameBox(l.rect(g), "Date & Time");
    u.label(l.rect(t), text, .{ .wrap = true });
}

/// Shows times in `zone`, as timedated has it, rather than in the zone
/// this program started in.
fn useZone(zone: []const u8) void {
    var buf: [128]u8 = undefined;
    if (zone.len == 0) {
        _ = c.unsetenv("TZ");
    } else {
        const v = std.fmt.bufPrintSentinel(&buf, ":{s}", .{zone}, 0) catch return;
        _ = c.setenv("TZ", v.ptr, 1);
    }
    c.tzset();
}

fn format(buf: []u8, comptime fmt: [:0]const u8, tm: *const c.struct_tm) []const u8 {
    const n = c.strftime(buf.ptr, buf.len, fmt, tm);
    return buf[0..n];
}

/// "America/Toronto (EST, UTC−05:00)".
fn zoneText(buf: []u8, zone: []const u8, tm: *const c.struct_tm) []const u8 {
    var name_buf: [128]u8 = undefined;
    const name = if (zone.len > 0) readable(&name_buf, zone) else "Not set";
    const off: i64 = tm.tm_gmtoff;
    const sign: []const u8 = if (off < 0) "\u{2212}" else "+";
    const a: u64 = @abs(off);
    const abbr: []const u8 = if (tm.tm_zone != null) std.mem.span(tm.tm_zone) else "";
    return std.fmt.bufPrint(buf, "Time zone: {s} ({s}{s}UTC{s}{d:0>2}:{d:0>2})", .{ name, abbr, if (abbr.len > 0) ", " else "", sign, a / 3600, a % 3600 / 60 }) catch name;
}

/// A zone's name as people write it: "America/Port of Spain".
fn readable(buf: []u8, zone: []const u8) []const u8 {
    const n = @min(buf.len, zone.len);
    for (zone[0..n], 0..) |ch, i| buf[i] = if (ch == '_') ' ' else ch;
    return buf[0..n];
}

/// Whether `zone` has `q` in it, ignoring case and taking spaces for
/// underscores.
fn matches(zone: []const u8, q: []const u8) bool {
    if (q.len == 0) return true;
    if (q.len > zone.len) return false;
    outer: for (0..zone.len - q.len + 1) |i| {
        for (q, 0..) |qc, j| {
            const zc = zone[i + j];
            const a = if (zc == '_') ' ' else std.ascii.toLower(zc);
            const b = if (qc == '_') ' ' else std.ascii.toLower(qc);
            if (a != b) continue :outer;
        }
        return true;
    }
    return false;
}

/// The local date "Y-M-D" and time "H:M" or "H:M:S" as seconds since
/// the epoch, or null when they are not a real date and time.
fn parseLocal(date: []const u8, time: []const u8) ?i64 {
    var d: [3]i32 = undefined;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, date, " "), '-');
    for (&d) |*x| x.* = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    if (it.next() != null) return null;
    var t: [3]i32 = .{ 0, 0, 0 };
    var ti = std.mem.splitScalar(u8, std.mem.trim(u8, time, " "), ':');
    var n: usize = 0;
    while (ti.next()) |part| : (n += 1) {
        if (n == 3) return null;
        t[n] = std.fmt.parseInt(i32, part, 10) catch return null;
    }
    if (n < 2) return null;
    if (d[0] < 1970 or d[0] > 9999 or d[1] < 1 or d[1] > 12 or d[2] < 1 or d[2] > 31) return null;
    if (t[0] < 0 or t[0] > 23 or t[1] < 0 or t[1] > 59 or t[2] < 0 or t[2] > 59) return null;
    var tm = std.mem.zeroes(c.struct_tm);
    tm.tm_year = d[0] - 1900;
    tm.tm_mon = d[1] - 1;
    tm.tm_mday = d[2];
    tm.tm_hour = t[0];
    tm.tm_min = t[1];
    tm.tm_sec = t[2];
    tm.tm_isdst = -1;
    const secs = c.mktime(&tm);
    // mktime moves 31 April to 1 May; that is not a date.
    if (secs == -1 or tm.tm_mday != d[2] or tm.tm_mon != d[1] - 1) return null;
    return secs;
}

test "dates and times are read as typed, and impossible ones refused" {
    const t = std.testing;
    useZone("UTC");
    try t.expectEqual(@as(?i64, 1797465600), parseLocal("2026-12-17", "0:00"));
    try t.expectEqual(@as(?i64, 1797465600 + 14 * 3600 + 30 * 60 + 5), parseLocal(" 2026-12-17 ", "14:30:05"));
    try t.expectEqual(@as(?i64, null), parseLocal("2026-04-31", "12:00"));
    try t.expectEqual(@as(?i64, null), parseLocal("2026-12-17", "24:00"));
    try t.expectEqual(@as(?i64, null), parseLocal("17/12/2026", "12:00"));
    try t.expect(matches("America/Port_of_Spain", "port of"));
    try t.expect(matches("Europe/London", "LONDON"));
    try t.expect(!matches("Europe/London", "paris"));
}

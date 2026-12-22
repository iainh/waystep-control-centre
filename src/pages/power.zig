//! Power: the battery and what the computer does to save power, as
//! GNOME's Power panel and KDE's Power Management page set it. The
//! battery's charge, state, time left and health come from UPower, with
//! GNOME's Preserve Battery Health switch, UPower's charge limit; the
//! power mode from power-profiles-daemon, when it runs. When the computer
//! suspends without input, on battery and plugged in, and what the power
//! button and closing the lid do, are WayStep's settings
//! (SuspendOnBatteryDelay, SuspendOnACDelay, PowerButtonAction,
//! LidCloseAction), as are the battery levels WayStep warns at, what it
//! does when the battery is nearly empty and whether it turns on Power
//! Saver while the battery is low (LowBatteryLevel, CriticalBatteryLevel,
//! CriticalBatteryAction, PowerSaverOnLowBattery).

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const Delays = @import("lock.zig").Delays;
const upower = @import("../upower.zig");

const suspend_values = [_]i32{ 300, 600, 900, 1200, 1800, 2700, 3600, 7200, 0 };
const suspend_names = [_][]const u8{ "5 minutes", "10 minutes", "15 minutes", "20 minutes", "30 minutes", "45 minutes", "1 hour", "2 hours", "Never" };

/// PowerButtonAction's and LidCloseAction's values, in WayStep's order.
const actions = [_][]const u8{ "Suspend", "Hibernate", "PowerOff", "Lock", "Nothing" };
const action_names = [_][]const u8{ "Suspend", "Hibernate", "Shut down", "Lock the screen", "Do nothing" };
const hibernate = 1;

const low_values = [_]i32{ 5, 10, 15, 20, 25, 30 };
const low_names = [_][]const u8{ "5%", "10%", "15%", "20%", "25%", "30%" };
const critical_values = [_]i32{ 2, 3, 4, 5, 7, 10 };
const critical_names = [_][]const u8{ "2%", "3%", "4%", "5%", "7%", "10%" };

const low_hint = "WayStep warns when the battery falls to each level. When it is nearly empty, it waits a minute for the charger before it acts.";

const profile_names = [_][]const u8{ "Performance", "Balanced", "Power Saver" };

/// A choice of actions: all, or all but Hibernate when the computer
/// cannot hibernate.
const Actions = struct {
    /// Indices into `actions`.
    shown: [actions.len]usize = undefined,
    names: [actions.len][]const u8 = undefined,
    len: usize = 0,

    fn init(can_hibernate: bool) Actions {
        var a: Actions = .{};
        for (actions, 0..) |_, i| {
            if (i == hibernate and !can_hibernate) continue;
            a.shown[a.len] = i;
            a.names[a.len] = action_names[i];
            a.len += 1;
        }
        return a;
    }

    /// The pop-up's item for a saved value; Hibernate shows as Suspend
    /// when the computer cannot hibernate.
    fn item(a: *const Actions, value: usize) usize {
        for (a.shown[0..a.len], 0..) |v, n| if (v == value) return n;
        return 0;
    }
};

pub const Page = struct {
    power: upower.Power = .{},
    on_battery: Delays = .{ .values = &suspend_values, .names = &suspend_names },
    battery_sel: usize = 0,
    on_ac: Delays = .{ .values = &suspend_values, .names = &suspend_names },
    ac_sel: usize = 0,
    actions: Actions = .{},
    button_sel: usize = 0,
    lid_sel: usize = 0,
    low: Delays = .{ .values = &low_values, .names = &low_names },
    low_sel: usize = 0,
    critical: Delays = .{ .values = &critical_values, .names = &critical_names },
    critical_sel: usize = 0,
    critical_action_sel: usize = 0,
    saver_on_low: bool = true,
    /// Which of upower.profiles the pop-up lists, in its order.
    modes: [upower.profiles.len]usize = undefined,
    mode_names: [upower.profiles.len][]const u8 = undefined,
    modes_len: usize = 0,
    mode_sel: usize = 0,
    preserve: bool = false,
    /// Seconds since the battery was last read.
    age: u32 = 0,
    status: []const u8 = "",

    pub fn init(app: *App) Page {
        const s = &app.store;
        var p: Page = .{};
        p.battery_sel = p.on_battery.index(s.readInt("SuspendOnBatteryDelay", 900));
        p.ac_sel = p.on_ac.index(s.readInt("SuspendOnACDelay", 0));
        p.low_sel = p.low.index(s.readInt("LowBatteryLevel", 10));
        p.critical_sel = p.critical.index(s.readInt("CriticalBatteryLevel", 5));
        p.saver_on_low = s.readBool("PowerSaverOnLowBattery", true);
        return p;
    }

    /// Connects to the system bus; `p` must not move afterwards.
    pub fn open(p: *Page, app: *App) void {
        p.power.open();
        p.actions = .init(p.power.can_hibernate);
        const s = &app.store;
        p.button_sel = p.actions.item(s.readChoice("PowerButtonAction", &actions, 0));
        p.lid_sel = p.actions.item(s.readChoice("LidCloseAction", &actions, 0));
        p.critical_action_sel = p.actions.item(s.readChoice("CriticalBatteryAction", &actions, 0));
        p.read();
    }

    /// Shows the battery and power mode as they are now.
    fn read(p: *Page) void {
        p.age = 0;
        if (p.power.battery) |b| p.preserve = b.threshold_enabled;
        p.modes_len = 0;
        for (upower.profiles, 0..) |_, i| {
            // Performance only when offered; the others always are.
            if (i == 0 and !p.power.offered[0]) continue;
            p.modes[p.modes_len] = i;
            p.mode_names[p.modes_len] = profile_names[i];
            if (p.power.profile == i) p.mode_sel = p.modes_len;
            p.modes_len += 1;
        }
    }

    /// The page shows: read everything again.
    pub fn enter(p: *Page) void {
        p.power.refresh();
        p.read();
    }

    /// Each second while the page shows: a change's reply, and every
    /// five seconds the battery.
    pub fn tick(p: *Page) void {
        if (p.power.busy()) {
            p.power.poll();
            if (!p.power.busy()) p.read();
            return;
        }
        p.age += 1;
        if (p.age >= 5) {
            p.power.refresh();
            p.read();
        }
    }

    fn saved(p: *Page, r: anyerror!void) void {
        p.status = if (r) |_| "" else |_| "Could not save the setting.";
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        const small = u.theme.small;
        const pal = &u.theme.palette;
        const battery = p.power.battery;
        var l = try u.layout(area, .{ .spacing = .wide });

        // The battery: its charge as a bar, what it is doing, its health,
        // and the charge limit.
        var pct_buf: [8]u8 = undefined;
        var state_buf: [80]u8 = undefined;
        var health_buf: [96]u8 = undefined;
        var limit_buf: [256]u8 = undefined;
        const pct = if (battery) |b| std.fmt.bufPrint(&pct_buf, "{d:.0}%", .{b.percentage}) catch "" else "";
        const state = if (battery) |b| stateText(&b, &state_buf) else "";
        const health = if (battery) |b| healthText(&b, &health_buf) else "";
        const limit_hint = if (battery) |b| std.fmt.bufPrint(&limit_buf, "Stops charging at {d}% and starts again below {d}%, which makes the battery last more years. Some computers apply it only after the charger is plugged in again.", .{ b.threshold_end, b.threshold_start }) catch "" else "";
        var bar: ui.Layout.Handle = undefined;
        var pct_label: ui.Layout.Handle = undefined;
        var state_label: ui.Layout.Handle = undefined;
        var health_label: ui.Layout.Handle = undefined;
        var limit_check: ?ui.Layout.Handle = null;
        var limit_label: ui.Layout.Handle = undefined;
        const battery_group = if (battery) |b| blk: {
            const g = try l.group(l.root, .{});
            const row = try l.row(g, .{});
            bar = try l.leaf(row, .{ .min = 120 }, .fixed(u.theme.metrics.line_height + 4), .{ .expand = true, .@"align" = .center });
            pct_label = try l.label(row, "100%", .bold, .{ .@"align" = .center });
            state_label = try l.label(g, state, .normal, .{});
            if (health.len > 0) health_label = try l.wrapLabel(g, health, .small, .{});
            if (b.threshold_supported) {
                limit_check = try l.wrapCheckBox(g, "Preserve battery health", .{});
                const indented = try l.row(g, .{ .spacing = .none });
                _ = try l.leaf(indented, .fixed(App.noteIndent(u)), .{}, .{});
                limit_label = try l.wrapLabel(indented, limit_hint, .small, .{ .expand = true });
            }
            break :blk g;
        } else null;

        // The labels before the pop-ups of every group share a width, that
        // of the longest shown, so the pop-ups line up down the page.
        const mode_text = "Power mode";
        const bat_text = "On battery power";
        const ac_text = if (battery != null) "When plugged in" else "After";
        const column = longest(u, &.{
            if (p.power.ppd != null) mode_text else "",
            if (battery != null) bat_text else "",
            ac_text,
            if (battery != null) "Nearly empty at" else "",
            "Power button",
            if (p.power.lid) "Closing the lid" else "",
        });

        // The power mode.
        const mode_hint = if (p.power.ppd == null)
            "Install power-profiles-daemon to choose between saving power and performance."
        else if (p.power.offered[0])
            "Power Saver lowers performance and dims the screen to make the battery last longer; Performance is faster but uses more power."
        else
            "Power Saver lowers performance and dims the screen to make the battery last longer.";
        const mode_group = try l.group(l.root, .{});
        var mode_pop: ?ui.Layout.Handle = null;
        var mode_label: ui.Layout.Handle = undefined;
        if (p.power.ppd != null) {
            const row = try l.row(mode_group, .{ .spacing = .half });
            mode_label = try l.label(row, column, .normal, .{});
            mode_pop = try l.popUp(row, p.mode_names[0..p.modes_len], .{ .min_width = 180 });
        }
        const mode_hint_label = try l.wrapLabel(mode_group, mode_hint, .small, .{});
        const saver_text = "Switch to Power Saver when the battery is low";
        const saver_check = if (p.power.ppd != null and battery != null) try l.wrapCheckBox(mode_group, saver_text, .{}) else null;

        // Suspending without input.
        var bat_items_buf: [12][]const u8 = undefined;
        var ac_items_buf: [12][]const u8 = undefined;
        const bat_items = p.on_battery.items(&bat_items_buf);
        const ac_items = p.on_ac.items(&ac_items_buf);
        const suspend_group = try l.group(l.root, .{});
        const suspend_form = try l.form(suspend_group, .{});
        const bat_row = if (battery != null) try l.formRow(suspend_form, column) else null;
        const bat_pop = if (bat_row) |r| try l.popUp(r.row, bat_items, .{ .min_width = 180 }) else null;
        const ac_row = try l.formRow(suspend_form, column);
        const ac_pop = try l.popUp(ac_row.row, ac_items, .{ .min_width = 180 });
        const suspend_hint = "without using the keyboard or mouse. Video players keep the computer awake while they play.";
        const suspend_hint_label = try l.wrapLabel(suspend_group, suspend_hint, .small, .{});

        // The power button and the lid, and the battery running down.
        const action_items = p.actions.names[0..p.actions.len];
        var low_items_buf: [8][]const u8 = undefined;
        var critical_items_buf: [8][]const u8 = undefined;
        const low_items = p.low.items(&low_items_buf);
        const critical_items = p.critical.items(&critical_items_buf);
        const low_battery = if (battery != null) blk: {
            const g = try l.group(l.root, .{});
            const form = try l.form(g, .{});
            const low_row = try l.formRow(form, column);
            const low_pop = try l.popUp(low_row.row, low_items, .{ .min_width = 180 });
            const critical_row = try l.formRow(form, column);
            const critical_pop = try l.popUp(critical_row.row, critical_items, .{ .min_width = 180 });
            const action_row = try l.formRow(form, column);
            const action_pop = try l.popUp(action_row.row, action_items, .{ .min_width = 180 });
            const hint = try l.wrapLabel(g, low_hint, .small, .{});
            break :blk .{ .group = g, .low_row = low_row, .low_pop = low_pop, .critical_row = critical_row, .critical_pop = critical_pop, .action_row = action_row, .action_pop = action_pop, .hint = hint };
        } else null;
        const buttons_group = try l.group(l.root, .{ .expand = true });
        const buttons_form = try l.form(buttons_group, .{});
        const button_row = try l.formRow(buttons_form, column);
        const button_pop = try l.popUp(button_row.row, action_items, .{ .min_width = 180 });
        const lid_row = if (p.power.lid) try l.formRow(buttons_form, column) else null;
        const lid_pop = if (lid_row) |r| try l.popUp(r.row, action_items, .{ .min_width = 180 }) else null;
        const lid_hint = "Closing the lid does nothing while another display is connected.";
        const lid_hint_label = if (p.power.lid) try l.wrapLabel(buttons_group, lid_hint, .small, .{}) else null;

        const err = p.power.err orelse p.status;
        const note = if (err.len > 0) err else if (p.power.busy()) "Waiting for permission…" else "Changes apply at once.";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        // Painted and handled.
        if (battery_group) |g| {
            const b = battery.?;
            u.frameBox(l.rect(g), "Battery");
            const r = l.rect(bar);
            if (u.painting()) {
                u.fill(r, pal.white);
                const w: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(r.w - 2)) * std.math.clamp(b.percentage, 0, 100) / 100));
                u.fill(.{ .x = r.x + 1, .y = r.y + 1, .w = w, .h = r.h - 2 }, if (b.percentage <= 10 and b.state == .discharging) .{ .r = 0xc0, .g = 0x30, .b = 0x20 } else pal.accent_top);
                u.canvas().outline(r, pal.outline);
            }
            u.label(l.rect(pct_label), pct, .{ .font = u.theme.fonts.bold });
            u.label(l.rect(state_label), state, .{});
            if (health.len > 0) u.label(l.rect(health_label), health, .{ .font = small, .wrap = true });
            if (limit_check) |h| {
                if (u.checkBox(Id.of("pw-preserve", 0), l.rect(h), "Preserve battery health", &p.preserve)) p.power.setChargeLimit(p.preserve);
                u.label(l.rect(limit_label), limit_hint, .{ .font = small, .wrap = true });
            }
        }

        u.frameBox(l.rect(mode_group), "Power Mode");
        if (mode_pop) |h| {
            u.label(l.rect(mode_label), mode_text, .{});
            if (try u.popUp(Id.of("pw-mode", 0), l.rect(h), &p.mode_sel, .{ .items = p.mode_names[0..p.modes_len] }))
                p.power.setProfile(p.modes[p.mode_sel]);
        }
        u.label(l.rect(mode_hint_label), mode_hint, .{ .font = small, .wrap = true });
        if (saver_check) |h| if (u.checkBox(Id.of("pw-saver-low", 0), l.rect(h), saver_text, &p.saver_on_low))
            p.saved(app.store.writeBool("PowerSaverOnLowBattery", p.saver_on_low));

        u.frameBox(l.rect(suspend_group), "Suspend Automatically");
        if (bat_row) |r| {
            u.label(l.rect(r.label), bat_text, .{});
            if (try u.popUp(Id.of("pw-bat", 0), l.rect(bat_pop.?), &p.battery_sel, .{ .items = bat_items })) if (p.battery_sel < suspend_values.len) {
                p.saved(app.store.writeInt("SuspendOnBatteryDelay", suspend_values[p.battery_sel]));
                p.battery_sel = p.on_battery.index(suspend_values[p.battery_sel]);
            };
        }
        u.label(l.rect(ac_row.label), ac_text, .{});
        if (try u.popUp(Id.of("pw-ac", 0), l.rect(ac_pop), &p.ac_sel, .{ .items = ac_items })) if (p.ac_sel < suspend_values.len) {
            p.saved(app.store.writeInt("SuspendOnACDelay", suspend_values[p.ac_sel]));
            p.ac_sel = p.on_ac.index(suspend_values[p.ac_sel]);
        };
        u.label(l.rect(suspend_hint_label), suspend_hint, .{ .font = small, .wrap = true });

        if (low_battery) |lb| {
            u.frameBox(l.rect(lb.group), "Low Battery");
            u.label(l.rect(lb.low_row.label), "Warn at", .{});
            if (try u.popUp(Id.of("pw-low", 0), l.rect(lb.low_pop), &p.low_sel, .{ .items = low_items })) if (p.low_sel < low_values.len) {
                p.saved(app.store.writeInt("LowBatteryLevel", low_values[p.low_sel]));
                p.low_sel = p.low.index(low_values[p.low_sel]);
            };
            u.label(l.rect(lb.critical_row.label), "Nearly empty at", .{});
            if (try u.popUp(Id.of("pw-critical", 0), l.rect(lb.critical_pop), &p.critical_sel, .{ .items = critical_items })) if (p.critical_sel < critical_values.len) {
                p.saved(app.store.writeInt("CriticalBatteryLevel", critical_values[p.critical_sel]));
                p.critical_sel = p.critical.index(critical_values[p.critical_sel]);
            };
            u.label(l.rect(lb.action_row.label), "Then", .{});
            if (try u.popUp(Id.of("pw-critical-action", 0), l.rect(lb.action_pop), &p.critical_action_sel, .{ .items = action_items }))
                p.saved(app.store.write("CriticalBatteryAction", actions[p.actions.shown[p.critical_action_sel]]));
            u.label(l.rect(lb.hint), low_hint, .{ .font = small, .wrap = true });
        }

        u.frameBox(l.rect(buttons_group), "Buttons");
        u.label(l.rect(button_row.label), "Power button", .{});
        if (try u.popUp(Id.of("pw-button", 0), l.rect(button_pop), &p.button_sel, .{ .items = action_items }))
            p.saved(app.store.write("PowerButtonAction", actions[p.actions.shown[p.button_sel]]));
        if (lid_row) |r| {
            u.label(l.rect(r.label), "Closing the lid", .{});
            if (try u.popUp(Id.of("pw-lid", 0), l.rect(lid_pop.?), &p.lid_sel, .{ .items = action_items }))
                p.saved(app.store.write("LidCloseAction", actions[p.actions.shown[p.lid_sel]]));
            u.label(l.rect(lid_hint_label.?), lid_hint, .{ .font = small, .wrap = true });
        }

        u.label(l.rect(note_label), note, .{ .font = small, .wrap = true, .color = if (err.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else null });
    }
};

/// The widest of `labels` in the system font.
fn longest(u: *const ui.Context, labels: []const []const u8) []const u8 {
    var widest = labels[0];
    for (labels[1..]) |s| if (u.textWidth(null, s) > u.textWidth(null, widest)) {
        widest = s;
    };
    return widest;
}

/// What the battery is doing, and how long until it is empty or full.
fn stateText(b: *const upower.Battery, buf: []u8) []const u8 {
    const what: []const u8 = switch (b.state) {
        .charging => "Charging",
        .discharging => "On battery power",
        .full => "Fully charged",
        .pending_charge => "Plugged in, not charging",
        .pending_discharge => "Plugged in, waiting to discharge",
        .empty => "Empty",
        else => "Plugged in",
    };
    const secs = switch (b.state) {
        .charging => b.time_to_full,
        .discharging => b.time_to_empty,
        else => 0,
    };
    if (secs <= 0) return what;
    const h = @divTrunc(secs, 3600);
    const m = @divTrunc(@mod(secs, 3600), 60);
    const until: []const u8 = if (b.state == .charging) "until full" else "left";
    return (if (h > 0)
        std.fmt.bufPrint(buf, "{s}, {d} h {d} min {s}", .{ what, h, m, until })
    else
        std.fmt.bufPrint(buf, "{s}, {d} min {s}", .{ what, m, until })) catch what;
}

/// How much charge it holds now against when it was new, and its cycles.
fn healthText(b: *const upower.Battery, buf: []u8) []const u8 {
    const h = b.health() orelse return "";
    return (if (b.cycles > 0)
        std.fmt.bufPrint(buf, "Holds {d:.0}% of the charge it held when new, after {d} charge cycles.", .{ h, b.cycles })
    else
        std.fmt.bufPrint(buf, "Holds {d:.0}% of the charge it held when new.", .{h})) catch "";
}

test stateText {
    var buf: [80]u8 = undefined;
    var b: upower.Battery = .{ .state = .discharging, .time_to_empty = 2 * 3600 + 5 * 60 + 30 };
    try std.testing.expectEqualStrings("On battery power, 2 h 5 min left", stateText(&b, &buf));
    b = .{ .state = .charging, .time_to_full = 59 * 60 };
    try std.testing.expectEqualStrings("Charging, 59 min until full", stateText(&b, &buf));
    b = .{ .state = .pending_charge, .time_to_full = 600 };
    try std.testing.expectEqualStrings("Plugged in, not charging", stateText(&b, &buf));
}

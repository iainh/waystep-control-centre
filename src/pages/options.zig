//! Groups of WayStep's plain settings, for the pages that are mostly
//! check boxes, pop-ups and sliders: each a table of what it sets, read
//! when the page opens and written as each one changes.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const App = @import("../main.zig").App;
const Handle = ui.Layout.Handle;

/// A yes-or-no setting. `invert` shows a key that says what is off as the
/// thing that is on, such as DisableDock as "Show the Dock".
pub const Toggle = struct { key: []const u8, label: []const u8, default: bool, invert: bool = false };

/// Another name WayStep reads as one of a choice's values.
pub const Alias = struct { name: []const u8, index: usize };

/// A setting with several values: the values WayStep reads, their names
/// here, and the one WayStep uses when the key is unset.
pub const Choice = struct {
    key: []const u8,
    label: []const u8,
    values: []const []const u8,
    names: []const []const u8,
    default: usize = 0,
    aliases: []const Alias = &.{},
};

/// A whole number between `min` and `max`, in `unit`; `zero` names what
/// 0 means, such as "Never".
pub const Number = struct {
    key: []const u8,
    label: []const u8,
    min: i32,
    max: i32,
    default: i32,
    unit: []const u8,
    zero: ?[]const u8 = null,
};

pub const Item = union(enum) {
    toggle: Toggle,
    choice: Choice,
    number: Number,
    /// A small note across the group, in from the check boxes.
    note: []const u8,
};

pub const Group = struct { title: []const u8, items: []const Item };

fn count(comptime groups: []const Group) usize {
    var n: usize = 0;
    for (groups) |g| n += g.items.len;
    return n;
}

/// The state of a page's `groups`, and their layout in each pass.
pub fn Options(comptime groups: []const Group) type {
    const n = count(groups);
    return struct {
        const Self = @This();

        const State = union { on: bool, sel: usize, num: f32 };
        /// An item's label, its control, and a number's value beside it.
        const Items = struct { label: Handle = undefined, control: Handle = undefined, value: Handle = undefined };

        state: [n]State = undefined,
        group: [groups.len]Handle = undefined,
        items: [n]Items = undefined,
        /// The page's widest label, measured in each pass.
        label_w: i32 = 0,
        status: []const u8 = "",

        pub fn init(app: *App) Self {
            const s = &app.store;
            var o: Self = .{};
            var i: usize = 0;
            inline for (groups) |g| inline for (g.items) |item| {
                o.state[i] = switch (item) {
                    .toggle => |t| .{ .on = s.readBool(t.key, t.default != t.invert) != t.invert },
                    .choice => |ch| .{ .sel = readChoice(app, ch) },
                    .number => |num| .{ .num = @floatFromInt(std.math.clamp(s.readInt(num.key, num.default), num.min, num.max)) },
                    .note => .{ .on = false },
                };
                i += 1;
            };
            return o;
        }

        fn readChoice(app: *App, ch: Choice) usize {
            const v = app.store.readString(app.store.gpa, ch.key) orelse return ch.default;
            defer app.store.gpa.free(v);
            for (ch.values, 0..) |name, i| if (std.ascii.eqlIgnoreCase(name, v)) return i;
            for (ch.aliases) |a| if (std.ascii.eqlIgnoreCase(a.name, v)) return a.index;
            return ch.default;
        }

        pub fn saved(o: *Self, r: anyerror!void) void {
            o.status = if (r) |_| "" else |_| "Could not save the setting.";
        }

        /// The first item of group `gi`.
        fn first(comptime gi: usize) usize {
            return comptime count(groups[0..gi]);
        }

        /// The grid of a group's last labelled rows, two columns wide,
        /// and the first row after them, for a page to add its own.
        pub const Grid = struct { grid: Handle, rows: u16 };

        /// Adds group `gi` to `parent`: its check boxes, and its pop-ups
        /// and sliders in grids beside their labels.
        pub fn add(o: *Self, app: *App, l: *ui.Layout, parent: Handle, comptime gi: usize, opt: ui.Layout.Options) !Grid {
            const u = &app.ui;
            var group_opt = opt;
            if (group_opt.spacing == null) group_opt.spacing = .half;
            o.group[gi] = try l.group(parent, group_opt);
            // Every group's controls start the same way in, after the
            // page's widest label, and its sliders end at the same place,
            // before the widest value.
            o.label_w = 0;
            var value_w: i32 = 0;
            inline for (groups) |g| inline for (g.items) |item| switch (item) {
                .choice => |ch| o.label_w = @max(o.label_w, u.labelWidth(u.theme.fonts.normal, ch.label)),
                .number => |num| {
                    o.label_w = @max(o.label_w, u.labelWidth(u.theme.fonts.normal, num.label));
                    for ([_]i32{ num.min, num.max }) |v| {
                        var buf: [32]u8 = undefined;
                        value_w = @max(value_w, u.labelWidth(u.theme.small, valueText(num, v, &buf)));
                    }
                },
                else => {},
            };
            const label_opt: ui.Layout.Options = .{ .min_width = o.label_w, .max_width = o.label_w };
            var grid: ?Handle = null;
            var row: u16 = 0;
            inline for (groups[gi].items, first(gi)..) |item, i| {
                switch (item) {
                    .toggle => |t| {
                        grid = null;
                        o.items[i].control = try l.wrapCheckBox(o.group[gi], t.label, .{});
                    },
                    .note => |text| if (grid) |g| {
                        // Under the pop-up or slider it follows.
                        o.items[i].control = try l.wrapLabel(g, text, .small, .{ .at = .{ .column = 1, .row = row } });
                        row += 1;
                    } else {
                        // In from the check boxes.
                        const indented = try l.row(o.group[gi], .{ .spacing = .none });
                        _ = try l.leaf(indented, .fixed(App.noteIndent(u)), .{}, .{});
                        o.items[i].control = try l.wrapLabel(indented, text, .small, .{ .expand = true });
                    },
                    .choice, .number => {
                        const g = grid orelse g: {
                            row = 0;
                            break :g try l.grid(o.group[gi], 2, .{ .spacing = .half });
                        };
                        grid = g;
                        var at = label_opt;
                        at.at = .{ .column = 0, .row = row };
                        const right: ui.Layout.Cell = .{ .column = 1, .row = row };
                        switch (item) {
                            .choice => |ch| {
                                o.items[i].label = try l.label(g, ch.label, .normal, at);
                                o.items[i].control = try l.popUp(g, ch.names, .{ .expand = true, .at = right });
                            },
                            .number => |num| {
                                o.items[i].label = try l.label(g, num.label, .normal, at);
                                const line = try l.row(g, .{ .expand = true, .at = right });
                                o.items[i].control = try l.slider(line, .{ .expand = true, .min_width = 4 * u.theme.metrics.line_height });
                                o.items[i].value = try l.leaf(line, .fixed(value_w), .fixed(u.theme.metrics.small_height), .{ .@"align" = .center });
                            },
                            else => unreachable,
                        }
                        row += 1;
                    },
                }
            }
            return .{ .grid = grid orelse try l.grid(o.group[gi], 2, .{ .spacing = .half }), .rows = row };
        }

        fn valueText(num: Number, v: i32, buf: []u8) []const u8 {
            if (v == 0) if (num.zero) |z| return z;
            return std.fmt.bufPrint(buf, "{d} {s}", .{ v, num.unit }) catch "";
        }

        /// Paints and handles group `gi`, once the layout is solved.
        pub fn run(o: *Self, app: *App, l: *const ui.Layout, comptime gi: usize) !void {
            const u = &app.ui;
            const s = &app.store;
            u.frameBox(l.rect(o.group[gi]), groups[gi].title);
            inline for (groups[gi].items, first(gi)..) |item, i| {
                const h = o.items[i];
                switch (item) {
                    .toggle => |t| if (u.checkBox(Id.of(t.key, 0), l.rect(h.control), t.label, &o.state[i].on))
                        o.saved(s.writeBool(t.key, o.state[i].on != t.invert)),
                    .note => |text| u.label(l.rect(h.control), text, .{ .font = u.theme.small, .wrap = true }),
                    .choice => |ch| {
                        u.label(l.rect(h.label), ch.label, .{});
                        if (try u.popUp(Id.of(ch.key, 0), l.rect(h.control), &o.state[i].sel, .{ .items = ch.names }))
                            o.saved(s.write(ch.key, ch.values[o.state[i].sel]));
                    },
                    .number => |num| {
                        u.label(l.rect(h.label), num.label, .{});
                        const v = &o.state[i].num;
                        if (u.settingSlider(Id.of(num.key, 0), l.rect(h.control), v, .{ .min = @floatFromInt(num.min), .max = @floatFromInt(num.max) }))
                            o.saved(s.writeInt(num.key, @intFromFloat(@round(v.*))));
                        var buf: [32]u8 = undefined;
                        u.label(l.rect(h.value), valueText(num, @intFromFloat(@round(v.*)), &buf), .{ .font = u.theme.small });
                    },
                }
            }
        }

        /// The note across a page's foot: `text`, or what went wrong.
        pub fn note(o: *const Self, text: []const u8) []const u8 {
            return if (o.status.len > 0) o.status else text;
        }

        pub fn noteColor(o: *const Self) ?ui.Color {
            return if (o.status.len > 0) .{ .r = 0x90, .g = 0, .b = 0 } else null;
        }
    };
}

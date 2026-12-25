//! Dock & Icons: whether WayStep shows the Dock, the Clip and drawers,
//! and how application icons and minimized windows' icons look, sit and
//! animate, as WPrefs' Icon Preferences and Miscellaneous panels set it.

const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const opt = @import("options.zig");

const speeds = [_][]const u8{ "UltraFast", "Fast", "Medium", "Slow", "UltraSlow" };
const speed_names = [_][]const u8{ "Fastest", "Fast", "Medium", "Slow", "Slowest" };

const groups = [_]opt.Group{
    .{ .title = "Dock & Clip", .items = &.{
        .{ .toggle = .{ .key = "DisableDock", .label = "Show the Dock", .default = true, .invert = true } },
        .{ .toggle = .{ .key = "DisableClip", .label = "Show the Clip", .default = true, .invert = true } },
        .{ .toggle = .{ .key = "ClipMergedInDock", .label = "Merge the Clip into the Dock", .default = false } },
        .{ .toggle = .{ .key = "DisableDrawers", .label = "Allow drawers on the Dock", .default = true, .invert = true } },
        .{ .toggle = .{ .key = "KeepDockOnPrimaryHead", .label = "Keep the Dock on the main display", .default = false } },
        .{ .toggle = .{ .key = "SingleClickLaunch", .label = "Open docked programs with one click", .default = false } },
        .{ .note = "Hiding the Dock, the Clip or drawers applies at once; showing them again needs WayStep to restart." },
    } },
    .{ .title = "Icons", .items = &.{
        .{ .number = .{ .key = "IconSize", .label = "Icon size", .min = 32, .max = 128, .default = 64, .unit = "px" } },
        .{ .choice = .{ .key = "IconPosition", .label = "Minimized windows", .values = &.{ "blh", "blv", "brh", "brv", "tlh", "tlv", "trh", "trv" }, .names = &.{ "Bottom left, in a row", "Bottom left, in a column", "Bottom right, in a row", "Bottom right, in a column", "Top left, in a row", "Top left, in a column", "Top right, in a row", "Top right, in a column" } } },
        .{ .toggle = .{ .key = "AutoArrangeIcons", .label = "Keep icons arranged", .default = false } },
        .{ .toggle = .{ .key = "DisableMiniwindows", .label = "Give minimized windows an icon", .default = true, .invert = true } },
        .{ .toggle = .{ .key = "MiniwindowTitleBalloons", .label = "Show minimized windows' titles in a balloon", .default = false } },
    } },
    .{ .title = "Animation", .items = &.{
        .{ .toggle = .{ .key = "DisableAnimations", .label = "Animate windows and icons", .default = true, .invert = true } },
        .{ .choice = .{ .key = "IconificationStyle", .label = "Minimizing", .values = &.{ "Genie", "Zoom", "Twist", "Flip", "random", "None" }, .names = &.{ "Genie", "Zoom", "Twist", "Flip", "Any of them", "None" } } },
        .{ .choice = .{ .key = "IconSlideSpeed", .label = "Icon speed", .values = &speeds, .names = &speed_names, .default = 1 } },
        .{ .toggle = .{ .key = "DoNotMakeAppIconsBounce", .label = "Bounce programs' icons as they open", .default = true, .invert = true } },
        .{ .toggle = .{ .key = "BounceAppIconsWhenUrgent", .label = "Bounce a program's icon when it needs attention", .default = true } },
    } },
};

pub const Page = struct {
    o: opt.Options(&groups),

    pub fn init(app: *App) Page {
        return .{ .o = .init(app) };
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        var l = try u.layout(area, .{ .spacing = .wide });
        inline for (0..groups.len) |i| _ = try p.o.add(app, &l, l.root, i, .{});
        const note = p.o.note("The Dock holds programs to open; the Clip, each workspace's own icons.");
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();
        inline for (0..groups.len) |i| try p.o.run(app, &l, i);
        u.label(l.rect(note_label), note, .{ .font = u.theme.small, .wrap = true, .color = p.o.noteColor() });
    }
};

//! Windows: how WayStep focuses, places, moves and resizes windows, as
//! WPrefs' Window Handling and Focus panels set it, and how their frames
//! look: shadows and rounded corners.

const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Rect = ui.Rect;
const App = @import("../main.zig").App;
const opt = @import("options.zig");

const displays = [_][]const u8{ "None", "Center", "Corner", "Floating", "Line" };
const display_names = [_][]const u8{ "Hidden", "Centre of the screen", "Corner of the screen", "Beside the window", "Along the window's edges" };
const speeds = [_][]const u8{ "UltraFast", "Fast", "Medium", "Slow", "UltraSlow" };
const speed_names = [_][]const u8{ "Fastest", "Fast", "Medium", "Slow", "Slowest" };

const groups = [_]opt.Group{
    .{ .title = "Focus", .items = &.{
        .{ .choice = .{ .key = "FocusMode", .label = "Focus follows", .values = &.{ "Manual", "Sloppy" }, .names = &.{ "A click", "The pointer" }, .aliases = &.{ .{ .name = "ClickToFocus", .index = 0 }, .{ .name = "SemiAuto", .index = 1 }, .{ .name = "Auto", .index = 1 } } } },
        .{ .number = .{ .key = "RaiseDelay", .label = "Raise after", .min = 0, .max = 1000, .default = 0, .unit = "ms", .zero = "Never" } },
        .{ .note = "With focus following the pointer, how long before the window under it comes to the front." },
        .{ .toggle = .{ .key = "AutoFocus", .label = "Focus windows as they open", .default = true } },
        .{ .toggle = .{ .key = "IgnoreFocusClick", .label = "A click that focuses a window does not reach it", .default = false } },
    } },
    .{ .title = "Placement", .items = &.{
        .{ .choice = .{ .key = "WindowPlacement", .label = "New windows", .values = &.{ "Auto", "Smart", "Cascade", "Random", "Manual", "Center" }, .names = &.{ "Where they fit best", "In the emptiest space", "Cascaded", "Anywhere", "Where I click", "In the centre" } } },
    } },
    .{ .title = "Moving & Resizing", .items = &.{
        .{ .toggle = .{ .key = "OpaqueMove", .label = "Show windows' contents while moving them", .default = true } },
        .{ .toggle = .{ .key = "OpaqueResize", .label = "Show windows' contents while resizing them", .default = true } },
        .{ .toggle = .{ .key = "OpaqueMoveResizeKeyboard", .label = "Also when moving and resizing with the keyboard", .default = false } },
        .{ .choice = .{ .key = "MoveDisplay", .label = "Position", .values = &displays, .names = &display_names, .default = 3 } },
        .{ .choice = .{ .key = "ResizeDisplay", .label = "Size", .values = &displays, .names = &display_names, .default = 1 } },
        .{ .choice = .{ .key = "DragMaximizedWindow", .label = "Dragging a maximized window", .values = &.{ "Move", "RestoreGeometry", "Unmaximize", "NoMove" }, .names = &.{ "Moves it", "Restores its size", "Unmaximizes it", "Does nothing" }, .default = 1 } },
        .{ .number = .{ .key = "EdgeResistance", .label = "Edge resistance", .min = 0, .max = 200, .default = 30, .unit = "px", .zero = "Off" } },
        .{ .toggle = .{ .key = "Attraction", .label = "Pull windows to the screen's edges instead", .default = false } },
        .{ .number = .{ .key = "ResizeEdgeWidth", .label = "Resize border", .min = 0, .max = 64, .default = 8, .unit = "px", .zero = "Off" } },
        .{ .number = .{ .key = "ResizeSnapDistance", .label = "Resize snapping", .min = 0, .max = 100, .default = 10, .unit = "px", .zero = "Off" } },
    } },
    .{ .title = "Snapping", .items = &.{
        .{ .toggle = .{ .key = "WindowSnapping", .label = "Tile windows dragged to a screen edge or corner", .default = true } },
        .{ .number = .{ .key = "SnapEdgeDetect", .label = "Edge zone", .min = 0, .max = 50, .default = 1, .unit = "px" } },
        .{ .number = .{ .key = "SnapCornerDetect", .label = "Corner zone", .min = 0, .max = 100, .default = 10, .unit = "px" } },
    } },
    .{ .title = "Frames", .items = &.{
        .{ .toggle = .{ .key = "WindowShadows", .label = "Shadows under windows and menus", .default = true } },
        .{ .number = .{ .key = "FrameCornerRadius", .label = "Corner rounding", .min = 0, .max = 16, .default = 6, .unit = "px", .zero = "Square" } },
        .{ .choice = .{ .key = "ShadeSpeed", .label = "Shading speed", .values = &speeds, .names = &speed_names, .default = 1 } },
        .{ .toggle = .{ .key = "DbClickFullScreen", .label = "Double-clicking a title bar makes the window full screen", .default = false } },
        .{ .toggle = .{ .key = "WindowTitleBalloons", .label = "Show cut-off titles in a balloon", .default = true } },
        .{ .toggle = .{ .key = "DontConfirmKill", .label = "Force windows to close without asking", .default = false } },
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
        const note = p.o.note("Changes apply at once to every window.");
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();
        inline for (0..groups.len) |i| try p.o.run(app, &l, i);
        u.label(l.rect(note_label), note, .{ .font = u.theme.small, .wrap = true, .color = p.o.noteColor() });
    }
};

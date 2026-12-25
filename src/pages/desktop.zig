//! Desktop: WayStep's workspaces, what clicks and the wheel on the empty
//! desktop do, the hot corners and the commands they run, and how window
//! switching, menus and the bell behave, as WPrefs' Workspace, Mouse and
//! Miscellaneous panels set them.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Rect = ui.Rect;
const PropList = toolkit.proplist.PropList;
const App = @import("../main.zig").App;
const opt = @import("options.zig");

const button_actions = [_][]const u8{ "None", "SelectWindows", "OpenApplicationsMenu", "OpenWindowListMenu", "MoveToPrevWorkspace", "MoveToNextWorkspace", "MoveToPrevWindow", "MoveToNextWindow" };
const button_names = [_][]const u8{ "Nothing", "Select windows", "Applications menu", "Window list", "Previous workspace", "Next workspace", "Previous window", "Next window" };

const groups = [_]opt.Group{
    .{ .title = "Workspaces", .items = &.{
        .{ .toggle = .{ .key = "CycleWorkspaces", .label = "Going past the last workspace goes to the first", .default = false } },
        .{ .toggle = .{ .key = "AdvanceToNewWorkspace", .label = "Going past the last workspace makes a new one", .default = false } },
        .{ .toggle = .{ .key = "DontLinkWorkspaces", .label = "Drag windows past a screen edge to the next workspace", .default = false, .invert = true } },
        .{ .toggle = .{ .key = "EnableWorkspacePager", .label = "Workspace map, with its shortcut", .default = false } },
        .{ .choice = .{ .key = "WorkspaceNameDisplayPosition", .label = "Show the name", .values = &.{ "none", "center", "top", "bottom", "topleft", "topright", "bottomleft", "bottomright" }, .names = &.{ "Never", "In the centre", "At the top", "At the bottom", "Top left", "Top right", "Bottom left", "Bottom right" }, .default = 1 } },
    } },
    .{ .title = "Clicks on the Desktop", .items = &.{
        .{ .choice = .{ .key = "MouseLeftButtonAction", .label = "Left button", .values = &button_actions, .names = &button_names, .default = 1 } },
        .{ .choice = .{ .key = "MouseMiddleButtonAction", .label = "Middle button", .values = &button_actions, .names = &button_names, .default = 3 } },
        .{ .choice = .{ .key = "MouseRightButtonAction", .label = "Right button", .values = &button_actions, .names = &button_names, .default = 2 } },
        .{ .choice = .{ .key = "MouseWheelAction", .label = "Wheel", .values = &.{ "None", "SwitchWorkspaces", "SwitchWindows" }, .names = &.{ "Nothing", "Switches workspaces", "Switches windows" } } },
    } },
    .{ .title = "Hot Corners", .items = &.{
        .{ .toggle = .{ .key = "HotCorners", .label = "Run a command when the pointer rests in a corner", .default = false } },
        .{ .number = .{ .key = "HotCornerDelay", .label = "After", .min = 0, .max = 2000, .default = 250, .unit = "ms" } },
        .{ .number = .{ .key = "HotCornerEdge", .label = "Corner size", .min = 0, .max = 20, .default = 2, .unit = "px" } },
    } },
    .{ .title = "Switching & Menus", .items = &.{
        .{ .toggle = .{ .key = "StrictWindozeCycle", .label = "Switch windows in the order they were used", .default = true } },
        .{ .toggle = .{ .key = "SwitchPanelOnlyOpen", .label = "Leave minimized windows out of the switcher", .default = false } },
        .{ .toggle = .{ .key = "CycleIgnoreMinimized", .label = "Skip minimized windows when switching with the keyboard", .default = false } },
        .{ .toggle = .{ .key = "ScrollableMenus", .label = "Scroll menus that run off the screen", .default = true } },
        .{ .toggle = .{ .key = "WrapMenus", .label = "Open submenus on the other side when there is no room", .default = false } },
        .{ .toggle = .{ .key = "AlignSubmenus", .label = "Line submenus up with their item", .default = false } },
        .{ .choice = .{ .key = "BellMode", .label = "Alert", .values = &.{ "Visual", "Sound", "None" }, .names = &.{ "Flash the window", "Play a sound", "Nothing" } } },
    } },
};

/// HotCornerActions' order, which is WayStep's.
const corner_names = [_][]const u8{ "Top left", "Top right", "Bottom left", "Bottom right" };

pub const Page = struct {
    o: opt.Options(&groups),
    corners: [4]ui.TextField,
    /// The field typed in since its command was saved.
    editing: ?usize = null,

    pub fn init(app: *App) Page {
        var p: Page = .{ .o = .init(app), .corners = undefined };
        for (&p.corners) |*t| t.* = ui.TextField.init(app.ui.theme.fonts.normal, .{ .h = 22 });
        const pl = app.store.read("WindowMaker", "HotCornerActions") orelse return p;
        defer pl.release();
        if (!pl.isArray() or pl.count() != 4) return p;
        for (pl.items(), &p.corners) |item, *t| {
            const cmd = item.getString() orelse continue;
            if (!std.ascii.eqlIgnoreCase(cmd, "None")) t.setText(app.store.gpa, cmd) catch {};
        }
        return p;
    }

    pub fn setFonts(p: *Page, app: *App) void {
        for (&p.corners) |*t| t.setFont(app.ui.theme.fonts.normal);
    }

    /// HotCornerActions, "None" for each empty field.
    fn saveCorners(p: *Page, app: *App) !void {
        const gpa = app.store.gpa;
        const pl = try PropList.createArray(gpa);
        defer pl.release();
        for (p.corners) |t| {
            const text = std.mem.trim(u8, t.text.items, " \t");
            try pl.append(try PropList.createString(gpa, if (text.len == 0) "None" else text));
        }
        try app.store.writePl("HotCornerActions", pl);
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        var l = try u.layout(area, .{ .spacing = .wide });
        _ = try p.o.add(app, &l, l.root, 0, .{});
        _ = try p.o.add(app, &l, l.root, 1, .{});
        // Each corner's command, in the group below its settings.
        const hot = try p.o.add(app, &l, l.root, 2, .{});
        var labels: [4]ui.Layout.Handle = undefined;
        var fields: [4]ui.Layout.Handle = undefined;
        for (corner_names, 0..) |name, i| {
            const row = hot.rows + @as(u16, @intCast(i));
            labels[i] = try l.label(hot.grid, name, .normal, .{ .min_width = p.o.label_w, .at = .{ .column = 0, .row = row } });
            fields[i] = try l.field(hot.grid, .{ .expand = true, .at = .{ .column = 1, .row = row } });
        }
        _ = try p.o.add(app, &l, l.root, 3, .{});
        const note = p.o.note("Each corner's command runs in a shell; leave it empty for the corner to do nothing.");
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        inline for (0..groups.len) |i| try p.o.run(app, &l, i);
        for (corner_names, 0..) |name, i| {
            u.label(l.rect(labels[i]), name, .{});
            const id = Id.of("hot-corner", i);
            const res = try u.textField(id, &p.corners[i], l.rect(fields[i]), .{ .placeholder = "Nothing" });
            if (res == .edited) p.editing = i;
            if (p.editing == i and (res == .submitted or !u.focused(id))) {
                p.editing = null;
                p.o.saved(p.saveCorners(app));
            }
        }
        u.label(l.rect(note_label), note, .{ .font = u.theme.small, .wrap = true, .color = p.o.noteColor() });
    }
};

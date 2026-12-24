//! Keyboard Shortcuts: the keys for the window manager's commonest
//! actions, as macOS's Keyboard Shortcuts and GNOME's Keyboard Shortcuts
//! panel list them, grouped by what they act on. Each is one of WayStep's
//! key bindings (the *Key options of the WindowMaker domain, such as
//! CloseKey or OverviewKey); the rest of Window Maker's stay as they are.
//!
//! Change, or a double click, records a shortcut: the window asks WayStep
//! for every key while it does (keyboard-shortcuts-inhibit), so a key
//! WayStep already uses can be recorded too. Escape stops recording and
//! Backspace leaves the action without a shortcut. A shortcut another
//! action had moves to the new one, as GNOME's panel does.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const defaults = toolkit.defaults;
const Shortcut = defaults.Shortcut;
const Mod = defaults.Mod;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const App = @import("../main.zig").App;

const gpa = std.heap.c_allocator;

const Action = struct { key: []const u8, label: []const u8 };
const Group = struct { title: []const u8, actions: []const Action };

const groups = [_]Group{
    .{ .title = "Windows", .actions = &.{
        .{ .key = "CloseKey", .label = "Close window" },
        .{ .key = "MiniaturizeKey", .label = "Minimize window" },
        .{ .key = "HideKey", .label = "Hide application" },
        .{ .key = "HideOthersKey", .label = "Hide other applications" },
        .{ .key = "MaximizeKey", .label = "Maximize window" },
        .{ .key = "LHMaximizeKey", .label = "Fill left half" },
        .{ .key = "RHMaximizeKey", .label = "Fill right half" },
        .{ .key = "CenterKey", .label = "Centre window" },
        .{ .key = "ShadeKey", .label = "Shade window" },
        .{ .key = "RaiseKey", .label = "Raise window" },
        .{ .key = "LowerKey", .label = "Lower window" },
        .{ .key = "KeepOnTopKey", .label = "Keep window on top" },
    } },
    .{ .title = "Switching", .actions = &.{
        .{ .key = "FocusNextKey", .label = "Next window" },
        .{ .key = "FocusPrevKey", .label = "Previous window" },
        .{ .key = "OverviewKey", .label = "Window overview" },
        .{ .key = "TileWindowsKey", .label = "Tile windows" },
    } },
    .{ .title = "Workspaces", .actions = &.{
        .{ .key = "NextWorkspaceKey", .label = "Next workspace" },
        .{ .key = "PrevWorkspaceKey", .label = "Previous workspace" },
        .{ .key = "LastWorkspaceKey", .label = "Last used workspace" },
        .{ .key = "Workspace1Key", .label = "Workspace 1" },
        .{ .key = "Workspace2Key", .label = "Workspace 2" },
        .{ .key = "Workspace3Key", .label = "Workspace 3" },
        .{ .key = "Workspace4Key", .label = "Workspace 4" },
        .{ .key = "MoveToNextWorkspaceKey", .label = "Move window to next workspace" },
        .{ .key = "MoveToPrevWorkspaceKey", .label = "Move window to previous workspace" },
        .{ .key = "WorkspaceMapKey", .label = "Workspace pager" },
    } },
    .{ .title = "Menus", .actions = &.{
        .{ .key = "RootMenuKey", .label = "Root menu" },
        .{ .key = "WindowListKey", .label = "Window list" },
        .{ .key = "WindowMenuKey", .label = "Window menu" },
        .{ .key = "RunKey", .label = "Run command" },
    } },
};

/// A row of the list: a group's heading or one of its actions.
const Row = union(enum) { heading: []const u8, action: usize };

const action_count = blk: {
    var n = 0;
    for (groups) |g| n += g.actions.len;
    break :blk n;
};

const rows: [groups.len + action_count]Row = blk: {
    var out: [groups.len + action_count]Row = undefined;
    var i = 0;
    var a = 0;
    for (groups) |g| {
        out[i] = .{ .heading = g.title };
        i += 1;
        for (g.actions) |_| {
            out[i] = .{ .action = a };
            i += 1;
            a += 1;
        }
    }
    break :blk out;
};

const actions: [action_count]Action = blk: {
    var out: [action_count]Action = undefined;
    var a = 0;
    for (groups) |g| for (g.actions) |act| {
        out[a] = act;
        a += 1;
    };
    break :blk out;
};

/// How WayStep reads the options: Alt and Super by their X names, Mod1
/// and Mod4.
const modifier_map: defaults.ModifierMap = .xwayland;

/// WayStep's default for option `key`.
fn defaultSpec(key: []const u8) []const u8 {
    for (defaults.options) |o| if (std.mem.eql(u8, o.key, key)) return o.default;
    return "None";
}

fn parse(spec: []const u8) Shortcut {
    return defaults.parseShortcut(modifier_map, spec) catch .{};
}

/// A modifier key alone, which starts a shortcut rather than ending one.
fn isModifier(sym: u32) bool {
    return (sym >= c.XKB_KEY_Shift_L and sym <= c.XKB_KEY_Hyper_R) or
        (sym >= c.XKB_KEY_ISO_Lock and sym <= c.XKB_KEY_ISO_Level5_Lock) or
        sym == c.XKB_KEY_Mode_switch or sym == c.XKB_KEY_Num_Lock;
}

pub const Page = struct {
    current: [action_count]Shortcut = @splat(.{}),
    list: Ui.ListState = .{},
    /// The action whose shortcut is being recorded.
    recording: ?usize = null,
    status: []const u8 = "",
    /// The status says something went wrong.
    status_error: bool = false,
    status_buf: [160]u8 = undefined,

    pub fn init(app: *App) Page {
        var p: Page = .{};
        for (actions, 0..) |a, i| {
            const saved = app.store.readString(gpa, a.key);
            defer if (saved) |s| gpa.free(s);
            p.current[i] = parse(saved orelse defaultSpec(a.key));
        }
        return p;
    }

    /// The page is left, or the window lost the keyboard: recording stops.
    pub fn leave(p: *Page, app: *App) void {
        p.stopRecording(app);
    }

    fn selectedAction(p: *const Page) ?usize {
        const i = p.list.selected orelse return null;
        if (i >= rows.len) return null;
        return switch (rows[i]) {
            .action => |a| a,
            .heading => null,
        };
    }

    fn startRecording(p: *Page, app: *App, a: usize) void {
        p.recording = a;
        p.status = "";
        p.status_error = false;
        app.win.inhibitShortcuts(true);
    }

    pub fn stopRecording(p: *Page, app: *App) void {
        if (p.recording == null) return;
        p.recording = null;
        app.win.inhibitShortcuts(false);
    }

    pub fn isRecording(p: *const Page) bool {
        return p.recording != null;
    }

    /// A key pressed while recording: `sym` as typed, `code` its evdev
    /// code. Modifiers alone wait for the key they go with.
    pub fn recordKey(p: *Page, app: *App, sym: u32, mods: ui.Mods, code: u32) void {
        const a = p.recording orelse return;
        if (isModifier(sym)) return;
        const plain = !mods.shift and !mods.ctrl and !mods.alt and !mods.super;
        if (plain and sym == c.XKB_KEY_Escape) return p.stopRecording(app);
        p.stopRecording(app);
        if (plain and sym == c.XKB_KEY_BackSpace) return p.set(app, a, .{});
        // The key's own keysym, so Shift+1 is saved as that and not as
        // Shift+exclam.
        const base = app.disp.baseKeysym(code);
        var m: u32 = 0;
        if (mods.shift) m |= Mod.shift;
        if (mods.ctrl) m |= Mod.control;
        if (mods.alt) m |= Mod.mod1;
        if (mods.super) m |= Mod.mod4;
        p.set(app, a, .{ .modifiers = m, .keysym = if (base != 0) base else sym });
    }

    /// Gives action `a` shortcut `sc`, taking it from any other action
    /// that had it.
    fn set(p: *Page, app: *App, a: usize, sc: Shortcut) void {
        p.status = "";
        p.status_error = false;
        if (sc.keysym != 0) for (p.current, 0..) |other, i| {
            if (i == a or other.keysym != sc.keysym or other.modifiers != sc.modifiers) continue;
            if (!p.write(app, i, .{})) return;
            p.status = std.fmt.bufPrint(&p.status_buf, "Removed it from \u{201c}{s}\u{201d}.", .{actions[i].label}) catch "";
        };
        _ = p.write(app, a, sc);
    }

    fn write(p: *Page, app: *App, a: usize, sc: Shortcut) bool {
        var spec_buf: [64]u8 = undefined;
        var text_buf: [72]u8 = undefined;
        const spec = defaults.shortcutSpec(&spec_buf, sc) orelse return p.failed();
        const text = std.fmt.bufPrint(&text_buf, "\"{s}\"", .{spec}) catch return p.failed();
        app.store.write(actions[a].key, text) catch return p.failed();
        p.current[a] = sc;
        return true;
    }

    fn failed(p: *Page) bool {
        p.status = "Could not save the shortcut.";
        p.status_error = true;
        return false;
    }

    pub fn drawRow(p: *Page, u: *Ui, row: Ui.Row) void {
        const pal = &u.theme.palette;
        const cv = u.canvas();
        const f = u.theme.fonts.normal;
        const ty = @divTrunc(row.rect.h - @as(i32, @intCast(f.height)), 2);
        switch (rows[row.index]) {
            .heading => |title| {
                // A band across the row with the group's name in bold.
                cv.fill(.{ .w = row.rect.w, .h = row.rect.h }, if (row.selected) pal.selection else pal.gray);
                cv.fill(.{ .y = row.rect.h - 1, .w = row.rect.w, .h = 1 }, pal.shade);
                const bf = u.theme.fonts.bold;
                cv.text(bf, .{ .x = 4, .y = @divTrunc(row.rect.h - @as(i32, @intCast(bf.height)), 2) }, pal.secondary, title);
            },
            .action => |a| {
                cv.text(f, .{ .x = 8, .y = ty }, pal.black, actions[a].label);
                var buf: [64]u8 = undefined;
                const recording = p.recording == a;
                const sc = p.current[a];
                const text = if (recording) "Press a shortcut\u{2026}" else if (sc.keysym == 0) "None" else defaults.shortcutLabel(&buf, sc) orelse "?";
                const dim = recording or sc.keysym == 0;
                const tw = ui.textWidth(f, text);
                cv.text(f, .{ .x = row.rect.w - 8 - tw, .y = ty }, if (dim) pal.secondary else pal.black, text);
            },
        }
    }

    pub fn pass(p: *Page, app: *App, area: Rect) !void {
        const u = &app.ui;
        var l = try u.layout(area, .{ .spacing = .wide });
        const list = try l.list(l.root, 18, .{ .expand = true });
        const buttons = try l.row(l.root, .{ .spacing = .half });
        const change = try l.button(buttons, "Change\u{2026}", .{ .min_width = 90 });
        const clear = try l.button(buttons, "Clear", .{ .min_width = 90 });
        _ = try l.glue(buttons);
        const reset = try l.button(buttons, "Restore Default", .{});
        const note = if (p.status.len > 0)
            p.status
        else if (p.recording != null)
            "Press the keys for the shortcut. Escape stops; Backspace leaves it without one."
        else
            "Double-click an action, or select it and click Change, then press its new keys. Changes apply at once.";
        const note_label = try l.wrapLabel(l.root, note, .small, .{});
        l.solve();

        const res = u.list(Id.of("shortcuts", 0), l.rect(list), rows.len, &p.list, Ui.delegate(p, Page.drawRow), .{});
        // Choosing another row stops recording.
        if (res.clicked and p.recording != null and p.selectedAction() != p.recording) p.stopRecording(app);
        const sel = p.selectedAction();
        if (res.double_clicked) if (sel) |a| p.startRecording(app, a);
        if (u.button(Id.of("change", 0), l.rect(change), "Change\u{2026}", .{ .enabled = sel != null and p.recording == null }))
            p.startRecording(app, sel.?);
        if (u.button(Id.of("clear", 0), l.rect(clear), "Clear", .{ .enabled = sel != null and p.current[sel.?].keysym != 0 })) {
            p.stopRecording(app);
            p.set(app, sel.?, .{});
        }
        const at_default = if (sel) |a| std.meta.eql(p.current[a], parse(defaultSpec(actions[a].key))) else true;
        if (u.button(Id.of("reset", 0), l.rect(reset), "Restore Default", .{ .enabled = !at_default })) {
            p.stopRecording(app);
            p.set(app, sel.?, parse(defaultSpec(actions[sel.?].key)));
        }
        u.label(l.rect(note_label), note, .{ .font = u.theme.small, .wrap = true, .color = if (p.status_error) .{ .r = 0x90, .g = 0, .b = 0 } else null });
    }
};

test "every action is an option WayStep reads as a key binding" {
    for (actions) |a| {
        const o = for (defaults.options) |o| {
            if (std.mem.eql(u8, o.key, a.key)) break o;
        } else return error.UnknownOption;
        try std.testing.expectEqual(defaults.Kind.keybind, o.kind);
    }
    try std.testing.expectEqual(@as(usize, 30), action_count);
}

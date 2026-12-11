//! waystep-control-centre: WayStep's settings in one window, in the manner
//! of Window Maker's WPrefs drawn with WayStep's WINGs, and laid out like
//! GNOME Settings and macOS System Settings: sections in a sidebar, one
//! page at a time. Changes apply as they are made, written to the same
//! defaults domains WayStep's tools write.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const wings = toolkit.wings;
const raster = toolkit.raster;
const Window = @import("window.zig");
const ui_mod = @import("ui.zig");
const Ui = ui_mod.Ui;
const Rect = ui_mod.Rect;
const Store = @import("store.zig").Store;
const Displays = @import("pages/displays.zig").Page;
const Background = @import("pages/background.zig").Page;
const Appearance = @import("pages/appearance.zig").Page;
const Fonts = @import("pages/fonts.zig").Page;
const Apps = @import("pages/apps.zig").Page;
const Keyboard = @import("pages/keyboard.zig").Page;
const Mouse = @import("pages/mouse.zig").Page;
const NotificationsPage = @import("pages/notifications.zig").Page;
const Lock = @import("pages/lock.zig").Page;
const Sound = @import("pages/sound.zig").Page;
const Bluetooth = @import("pages/bluetooth.zig").Page;
const Network = @import("pages/network.zig").Page;

const gpa = std.heap.c_allocator;

pub const width = 760;
pub const height = 696;
const sidebar_w = 168;
const sidebar_back: wings.Rgb = .{ .r = 0xcc, .g = 0xcc, .b = 0xcc };
const row_h = 52;

const Section = enum { displays, background, appearance, fonts, keyboard, mouse, network, bluetooth, sound, notifications, lock, apps };

/// `short` names a section in the sidebar when its title is too wide.
const sections = [_]struct { section: Section, title: []const u8, icon: []const u8, short: ?[]const u8 = null }{
    .{ .section = .displays, .title = "Displays", .icon = @embedFile("icons/displays.xpm") },
    .{ .section = .background, .title = "Background", .icon = @embedFile("icons/background.xpm") },
    .{ .section = .appearance, .title = "Appearance", .icon = @embedFile("icons/appearance.xpm") },
    .{ .section = .fonts, .title = "Fonts", .icon = @embedFile("icons/fonts.xpm") },
    .{ .section = .keyboard, .title = "Keyboard", .icon = @embedFile("icons/keyboard.xpm") },
    .{ .section = .mouse, .title = "Mouse & Touchpad", .icon = @embedFile("icons/mouse.xpm"), .short = "Mouse" },
    .{ .section = .network, .title = "Network", .icon = @embedFile("icons/network.xpm") },
    .{ .section = .bluetooth, .title = "Bluetooth", .icon = @embedFile("icons/bluetooth.xpm") },
    .{ .section = .sound, .title = "Sound", .icon = @embedFile("icons/sound.xpm") },
    .{ .section = .notifications, .title = "Notifications", .icon = @embedFile("icons/notifications.xpm") },
    .{ .section = .lock, .title = "Screen Lock", .icon = @embedFile("icons/lock.xpm") },
    .{ .section = .apps, .title = "Default Apps", .icon = @embedFile("icons/apps.xpm") },
};

pub const App = struct {
    win: *Window.Window,
    ui: Ui,
    store: Store,
    lib: *toolkit.font.Library,
    current: Section = .displays,
    /// Each section's icon on the sidebar's gray and on a selected row's
    /// highlight.
    icons: [sections.len][2]*raster.Image,
    displays: Displays,
    background: Background,
    appearance: Appearance,
    fonts: Fonts,
    apps: Apps,
    keyboard: Keyboard,
    mouse: Mouse,
    network: Network,
    bluetooth: Bluetooth,
    sound: Sound,
    notifications: NotificationsPage,
    lock: Lock,
    /// A one-second tick for pages that count down.
    timer_fd: i32,
    ticking: bool = false,
    /// Written by worker threads (thumbnails, the file chooser, the sound
    /// server) when they have something to show.
    wake_fd: i32,

    /// The area pages lay themselves out in, below the page title.
    pub fn pageArea() Rect {
        return .{ .x = sidebar_w + 20, .y = 56, .w = width - sidebar_w - 40, .h = height - 56 - 16 };
    }

    /// Starts or stops the one-second tick.
    pub fn tick(app: *App, on: bool) void {
        if (on == app.ticking) return;
        app.ticking = on;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (on) {
            spec.it_value.tv_sec = 1;
            spec.it_interval.tv_sec = 1;
        }
        _ = c.timerfd_settime(app.timer_fd, 0, &spec, null);
    }

    pub fn redraw(app: *App) void {
        app.win.redraw();
    }

    fn pass(app: *App) void {
        const u = &app.ui;
        // The sidebar, a shade darker than the page.
        u.fill(.{ .w = sidebar_w, .h = height }, sidebar_back);
        u.fill(.{ .x = sidebar_w, .w = width - sidebar_w, .h = height }, wings.gray);
        if (u.painting) {
            wings.line(u.cv(), sidebar_w - 2, 0, sidebar_w - 2, height, wings.shade);
            wings.line(u.cv(), sidebar_w - 1, 0, sidebar_w - 1, height, wings.white);
        }
        for (sections, 0..) |s, i| {
            const r: Rect = .{ .x = 8, .y = 12 + @as(i32, @intCast(i)) * (row_h + 4), .w = sidebar_w - 18, .h = row_h };
            const sel = app.current == s.section;
            if (u.pressIn(Ui.id("section", i), r) != null and !sel) {
                app.current = s.section;
                app.leavePages();
            }
            _ = u.released(Ui.id("section", i));
            if (sel) {
                u.fill(r, wings.selection_back);
                if (u.painting) wings.rectangle(u.cv(), r.x, r.y, r.w - 1, r.h - 1, wings.selection_edge);
            }
            u.image(app.icons[i][@intFromBool(sel)], .{ .x = r.x + 8, .y = r.y + @divTrunc(row_h - 48, 2), .w = 48, .h = 48 });
            const fh: i32 = @intCast(u.scr.bold_font.height);
            u.text(u.scr.bold_font, r.x + 64, r.y + @divTrunc(row_h - fh, 2), wings.black, s.short orelse s.title);
        }
        // The page.
        const title = sections[@backingInt(app.current)].title;
        u.text(u.title_font, sidebar_w + 20, 16, wings.black, title);
        const area = pageArea();
        switch (app.current) {
            .displays => app.displays.pass(app, area),
            .background => app.background.pass(app, area),
            .appearance => app.appearance.pass(app, area),
            .fonts => app.fonts.pass(app, area),
            .keyboard => app.keyboard.pass(app, area),
            .mouse => app.mouse.pass(app, area),
            .network => app.network.pass(app, area),
            .bluetooth => app.bluetooth.pass(app, area),
            .sound => app.sound.pass(app, area),
            .notifications => app.notifications.pass(app, area),
            .lock => app.lock.pass(app, area),
            .apps => app.apps.pass(app, area),
        }
    }

    /// The page being left closes its pop-ups and stops counting down.
    fn leavePages(app: *App) void {
        app.displays.leave(app);
        app.bluetooth.leave();
        app.network.leave();
    }

    fn paint(ctx: *anyopaque, frame: *Window.Frame) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.ui.begin(.none, frame);
        app.pass();
        app.ui.end();
        app.ui.changed = false;
    }

    fn overlay(ctx: *anyopaque, frame: *Window.Frame) ?[4]i32 {
        const app: *App = @ptrCast(@alignCast(ctx));
        return app.ui.overlay(frame);
    }

    fn input(ctx: *anyopaque, ev: Window.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.ui;
        const e: ui_mod.Event = switch (ev) {
            .motion => |m| blk: {
                u.mx = m.x;
                u.my = m.y;
                break :blk .motion;
            },
            .leave => blk: {
                u.mx = -1;
                u.my = -1;
                break :blk .motion;
            },
            .press => |p| .{ .press = .{ .button = p.button, .time = p.time } },
            .release => |r| .{ .release = r.button },
            .scroll => |s| .{ .scroll = s.steps },
            .key => |k| .{ .key = .{ .sym = k.sym, .mods = k.mods, .utf8 = k.utf8 } },
        };
        u.begin(e, null);
        app.pass();
        u.end();
        if (u.changed or e != .motion) app.win.redraw();
        u.changed = false;
    }

    fn onWake(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.background.wake(app);
        app.bluetooth.bus.ready();
        app.network.bus.ready();
        app.win.redraw();
    }

    /// NetworkManager sent something.
    fn onNetworkManager(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.network.bus.ready();
        app.win.redraw();
    }

    /// BlueZ sent something.
    fn onBluez(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.bluetooth.bus.ready();
        app.win.redraw();
    }

    fn onTick(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.displays.tick(app);
        app.win.redraw();
    }
};

/// An XPM icon flattened onto `back`.
fn loadIcon(data: []const u8, back: wings.Rgb) !*raster.Image {
    const icon = try raster.loadXpm(gpa, data);
    defer icon.release();
    const img = try raster.Image.create(gpa, icon.width, icon.height, false);
    raster.clearImage(img, raster.Color.rgb(back.r, back.g, back.b));
    raster.combineImages(img, icon);
    return img;
}

/// WINGs' SystemFont, BoldSystemFont and DefaultFontSize from WMGLOBAL.
fn fontConfig(store: *Store) wings.FontConfig {
    var cfg: wings.FontConfig = .{};
    if (store.read("WMGLOBAL", "SystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.system_font = gpa.dupe(u8, s) catch cfg.system_font;
    }
    if (store.read("WMGLOBAL", "BoldSystemFont")) |v| {
        defer v.release();
        if (v.getString()) |s| cfg.bold_system_font = gpa.dupe(u8, s) catch cfg.bold_system_font;
    }
    if (store.read("WMGLOBAL", "DefaultFontSize")) |v| {
        defer v.release();
        if (v.getString()) |s| if (std.fmt.parseInt(i32, s, 10)) |n| {
            if (n > 0) cfg.default_font_size = n;
        } else |_| {};
    }
    return cfg;
}

fn usage() u8 {
    std.debug.print(
        \\Usage: waystep-control-centre [--page displays|background|appearance|fonts|keyboard|mouse|network|bluetooth|sound|notifications|lock|apps]
        \\
        \\Changes WayStep's displays, background, theme, fonts, keyboard,
        \\mouse and touchpad, network, Bluetooth, sound, notifications,
        \\screen lock and default applications.
        \\
    , .{});
    return 1;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    var start: Section = .displays;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            std.debug.print("waystep-control-centre {s}\n", .{build_options.version});
            return 0;
        } else if (std.mem.eql(u8, a, "--page") and i + 1 < args.len) {
            i += 1;
            start = std.meta.stringToEnum(Section, args[i]) orelse return usage();
        } else return usage();
    }
    return run(init, start) catch |e| {
        std.debug.print("waystep-control-centre: {t}\n", .{e});
        return 1;
    };
}

fn run(init: std.process.Init, start: Section) !u8 {
    toolkit.proplist.setCaseSensitive(false);
    const app = try gpa.create(App);
    app.store = Store.init(gpa, init.io, init.environ_map);
    app.lib = try gpa.create(toolkit.font.Library);
    app.lib.* = try toolkit.font.Library.init(gpa, .{});
    app.ui = try Ui.init(app.lib, fontConfig(&app.store));
    app.current = start;
    for (sections, 0..) |s, n| app.icons[n] = .{ try loadIcon(s.icon, sidebar_back), try loadIcon(s.icon, wings.selection_back) };
    app.timer_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
    app.ticking = false;
    app.wake_fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
    app.win = try Window.Window.connect(.{ .ctx = app, .paint = App.paint, .input = App.input, .overlay = App.overlay }, "WayStep Control Centre", "waystep-control-centre", width, height);
    app.displays = Displays.init(app);
    app.background = Background.init(app);
    app.appearance = Appearance.init(app);
    app.fonts = Fonts.init(app);
    app.apps = Apps.init(app);
    app.keyboard = Keyboard.init(app);
    app.mouse = Mouse.init(app);
    app.network = Network.init(app);
    app.bluetooth = Bluetooth.init(app);
    app.sound = Sound.init(app);
    app.notifications = NotificationsPage.init(app);
    app.lock = Lock.init(app);
    app.win.run(4, .{
        .{ .fd = app.timer_fd, .ready = App.onTick },
        .{ .fd = app.wake_fd, .ready = App.onWake },
        .{ .fd = app.network.bus.fd, .ready = App.onNetworkManager, .raw = true },
        .{ .fd = app.bluetooth.bus.fd, .ready = App.onBluez, .raw = true },
    });
    return 0;
}

test {
    _ = @import("pages/appearance.zig");
    _ = @import("pages/background.zig");
    _ = @import("pages/fonts.zig");
    _ = @import("pages/apps.zig");
    _ = @import("pages/keyboard.zig");
    _ = @import("bluez.zig");
    _ = @import("nm.zig");
    _ = @import("thumbs.zig");
    _ = @import("portal.zig");
    _ = @import("preview.zig");
}

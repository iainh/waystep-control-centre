//! waystep-control-centre: WayStep's settings in one window, in the manner
//! of Window Maker's WPrefs drawn with WayStep's WINGs, and laid out like
//! GNOME Settings and macOS System Settings: sections in a sidebar, one
//! page at a time. Changes apply as they are made, written to the same
//! defaults domains WayStep's tools write.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const raster = toolkit.raster;
const client = toolkit.client;
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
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
const Account = @import("pages/account.zig").Page;
const Sound = @import("pages/sound.zig").Page;
const Bluetooth = @import("pages/bluetooth.zig").Page;
const Network = @import("pages/network.zig").Page;

const gpa = std.heap.c_allocator;

/// The window's size at WINGs' default font: the sidebar at its
/// narrowest, and the page beside it, which keeps its width.
const base_width = 760;
const base_height = 696;
const min_sidebar_w = 168;
const base_page_w = base_width - min_sidebar_w;
const sidebar_back: ui.Color = .{ .r = 0xcc, .g = 0xcc, .b = 0xcc };
const min_row_h = 52;
/// The section icons' size, and where the titles start in a row.
const icon_size = 48;
const title_x = 64;

const Section = enum { displays, background, appearance, fonts, keyboard, mouse, network, bluetooth, sound, notifications, lock, account, apps };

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
    .{ .section = .account, .title = "Account", .icon = @embedFile("icons/account.xpm") },
    .{ .section = .apps, .title = "Default Apps", .icon = @embedFile("icons/apps.xpm") },
};

pub const App = struct {
    disp: *client.Display,
    win: *client.Surface,
    ui: Ui,
    store: Store,
    lib: *toolkit.font.Library,
    current: Section = .displays,
    /// The sidebar's width and its rows' height, measured from the
    /// font (see `layout`), and the window's size that follows.
    sidebar_w: i32 = min_sidebar_w,
    row_h: i32 = min_row_h,
    width: i32 = base_width,
    height: i32 = base_height,
    /// The page's width beside the sidebar: as at WINGs' default font,
    /// or wider for a page that needs more at a larger one.
    page_w: i32 = base_page_w,
    /// The pages exist, so they can be measured.
    ready: bool = false,
    /// How tall the current page needs to be, measured before each
    /// paint, and how far it is scrolled when the window is shorter.
    page_h: i32 = 0,
    page_top: usize = 0,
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
    account: Account,
    /// GTK's settings, watched to follow a change to the font.
    gtk: toolkit.gtk_settings.Watcher,
    /// A one-second tick for pages that count down.
    timer_fd: i32,
    ticking: bool = false,
    /// Written by worker threads (thumbnails, the file chooser, the sound
    /// server) when they have something to show.
    wake_fd: i32,

    /// The area pages lay themselves out in, below the page title.
    pub fn pageArea(app: *const App) Rect {
        return .{ .x = app.sidebar_w + 20, .y = 56, .w = app.page_w - 40, .h = app.height - 56 - 16 };
    }

    /// Sizes the sidebar from its titles in the bold font, as GTK and Qt
    /// size a list from its rows: wide enough for the widest title beside
    /// its icon, and rows tall enough for the icon or the title. The page
    /// keeps its width unless one of the pages needs more, so the window
    /// grows with the sidebar and the widest page.
    fn layout(app: *App) void {
        const f = app.ui.theme.fonts.bold;
        var widest: i32 = 0;
        for (sections) |s| widest = @max(widest, ui.textWidth(f, s.short orelse s.title));
        // Row inset 8, title at 64 in the row, 10 after the title, and
        // the row ends 10 before the sidebar's edge.
        app.sidebar_w = @max(min_sidebar_w, 8 + title_x + widest + 10 + 10);
        app.row_h = @max(min_row_h, @as(i32, @intCast(f.height)) + 12);
        app.page_w = @max(base_page_w, app.widestPage() + 40);
        app.width = app.sidebar_w + app.page_w;
        app.height = @max(base_height, 12 + @as(i32, @intCast(sections.len)) * (app.row_h + 4) + 8);
        app.win.resize(app.width, app.height);
    }

    /// The narrowest any page can be laid out without squeezing its
    /// controls, measured by a pass that paints nothing, as GTK sizes a
    /// window from its contents' minimum size.
    /// How tall the current page must be in the page area: measured at
    /// its width, and again beside a scroller when it does not fit.
    fn pageHeight(app: *App) i32 {
        var area = app.pageArea();
        var h = app.measurePage(area);
        if (h > area.h) {
            area.w -= ui.scroller_width + 4;
            h = app.measurePage(area);
        }
        return h;
    }

    fn measurePage(app: *App, area: Rect) i32 {
        app.ui.beginMeasure();
        app.passPage(app.current, area) catch {};
        app.ui.end();
        return app.ui.measured.height.min;
    }

    fn widestPage(app: *App) i32 {
        if (!app.ready) return 0;
        const area = app.pageArea();
        var widest: i32 = 0;
        for (sections) |s| {
            app.ui.beginMeasure();
            app.passPage(s.section, area) catch {};
            app.ui.end();
            widest = @max(widest, app.ui.measured.width.min);
        }
        return widest;
    }

    /// Makes the fonts for the desktop's font and lays the window out for
    /// them: enlarged as far as the screen allows, the font making up the
    /// rest (see `ui.FontConfig.zoom`).
    fn fitFonts(app: *App) !void {
        const cfg = fontConfig(&app.store);
        var z = app.win.fitZoom(cfg.zoom());
        try app.ui.theme.setFonts(app.lib, cfg.atZoom(z));
        app.layout();
        // A wider window may no longer fit at that zoom.
        const fit = app.win.fitZoom(cfg.zoom());
        if (fit != z) {
            z = fit;
            try app.ui.theme.setFonts(app.lib, cfg.atZoom(z));
            app.layout();
        }
        app.disp.setZoom(z);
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

    /// Draws the window in the desktop's font as it is now, as GTK
    /// programs follow a change to it: the layout is enlarged to fit a
    /// larger font (see `ui.FontConfig.zoom`).
    pub fn reloadFonts(app: *App) void {
        app.fitFonts() catch return;
        const f = app.ui.theme.fonts.normal;
        for ([_]*ui.TextField{ &app.fonts.search, &app.bluetooth.field, &app.network.password, &app.lock.command }) |t| t.setFont(f);
        app.account.setFonts(app);
        // The page shows the font as it is now, its sample at the new zoom.
        app.fonts.select(app);
        app.redraw();
    }

    /// GTK's settings changed, perhaps the font.
    fn onGtkSettings(ctx: *anyopaque, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const st = &app.store;
        if (app.gtk.changed(gpa, st.io, st.env, st.home())) app.reloadFonts();
    }

    fn pass(app: *App) !void {
        const u = &app.ui;
        // The sidebar, a shade darker than the page.
        const sidebar_w = app.sidebar_w;
        const row_h = app.row_h;
        const height = app.height;
        u.fill(.{ .w = sidebar_w, .h = height }, sidebar_back);
        u.fill(.{ .x = sidebar_w, .w = app.width - sidebar_w, .h = height }, u.theme.palette.gray);
        u.fill(.{ .x = sidebar_w - 2, .w = 1, .h = height }, u.theme.palette.shade);
        u.fill(.{ .x = sidebar_w - 1, .w = 1, .h = height }, u.theme.palette.white);
        for (sections, 0..) |s, i| {
            const r: Rect = .{ .x = 8, .y = 12 + @as(i32, @intCast(i)) * (row_h + 4), .w = sidebar_w - 18, .h = row_h };
            const sel = app.current == s.section;
            if (u.pressIn(Id.of("section", i), r) != null and !sel) {
                app.current = s.section;
                app.leavePages();
                app.page_top = 0;
            }
            _ = u.released(Id.of("section", i));
            if (sel) {
                u.fill(r, u.theme.palette.selection);
                if (u.painting()) u.canvas().outline(r, u.theme.palette.selection_edge);
            }
            u.image(app.icons[i][@intFromBool(sel)], .{ .x = r.x + 8, .y = r.y + @divTrunc(row_h - icon_size, 2), .w = icon_size, .h = icon_size });
            const fh: i32 = @intCast(u.theme.fonts.bold.height);
            u.text(u.theme.fonts.bold, r.x + title_x, r.y + @divTrunc(row_h - fh, 2), u.theme.palette.black, s.short orelse s.title);
        }
        // The page.
        const title = sections[@backingInt(app.current)].title;
        u.text(u.theme.title, sidebar_w + 20, 16, u.theme.palette.black, title);
        // The page, scrolling when the window is too short for it.
        const s = u.beginScroll(Id.of("page", 0), app.pageArea(), app.page_h, &app.page_top);
        defer u.endScroll(s);
        try app.passPage(app.current, s.content);
    }

    fn passPage(app: *App, section: Section, area: Rect) !void {
        switch (section) {
            .displays => try app.displays.pass(app, area),
            .background => try app.background.pass(app, area),
            .appearance => try app.appearance.pass(app, area),
            .fonts => try app.fonts.pass(app, area),
            .keyboard => try app.keyboard.pass(app, area),
            .mouse => try app.mouse.pass(app, area),
            .network => try app.network.pass(app, area),
            .bluetooth => try app.bluetooth.pass(app, area),
            .sound => try app.sound.pass(app, area),
            .notifications => try app.notifications.pass(app, area),
            .lock => try app.lock.pass(app, area),
            .account => try app.account.pass(app, area),
            .apps => try app.apps.pass(app, area),
        }
    }

    /// The page being left closes its pop-ups and stops counting down.
    fn leavePages(app: *App) void {
        app.displays.leave(app);
        app.bluetooth.leave();
        app.network.leave();
    }

    fn paint(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        // Input between paints is handled at the height painted.
        app.page_h = app.pageHeight();
        app.ui.begin(.none, p.surface());
        app.pass() catch |e| std.log.err("drawing the window: {t}", .{e});
        app.ui.end();
        app.ui.changed = false;
        return null;
    }

    fn overlay(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        return app.ui.overlay(p.surface());
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.ui;
        const e: ui.Event = switch (ev) {
            .motion => |m| blk: {
                u.pointer = .{ .x = m.x, .y = m.y };
                break :blk .motion;
            },
            .leave => blk: {
                u.pointer = .{ .x = -1, .y = -1 };
                break :blk .motion;
            },
            .press => |p| .{ .press = .{ .button = p.button, .time = p.time } },
            .release => |r| .{ .release = r.button },
            .scroll => |s| .{ .scroll = s.steps },
            .key => |k| .{ .key = .{ .key = .fromKeysym(k.sym, k.utf8), .mods = k.mods } },
            .focus => return,
        };
        u.begin(e, null);
        app.pass() catch |err| std.log.err("handling input: {t}", .{err});
        u.end();
        if (u.changed or e != .motion) app.win.redraw();
        u.changed = false;
    }

    fn onClose(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.disp.quit();
    }

    fn onWake(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        app.background.wake(app);
        app.account.wake();
        app.bluetooth.bus.ready();
        app.network.bus.ready();
        app.win.redraw();
    }

    /// NetworkManager sent something.
    fn onNetworkManager(ctx: *anyopaque, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.network.bus.ready();
        app.win.redraw();
    }

    /// BlueZ sent something.
    fn onBluez(ctx: *anyopaque, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.bluetooth.bus.ready();
        app.win.redraw();
    }

    fn onTick(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        app.displays.tick(app);
        app.win.redraw();
    }
};

/// An XPM icon flattened onto `back`.
fn loadIcon(data: []const u8, back: ui.Color) !*raster.Image {
    const icon = try raster.loadXpm(gpa, data);
    defer icon.release();
    const img = try raster.Image.create(gpa, icon.width, icon.height, false);
    raster.clearImage(img, raster.Color.rgb(back.r, back.g, back.b));
    raster.combineImages(img, icon);
    return img;
}

/// The desktop's font from GTK's settings, as GTK and Qt programs draw
/// with; else WINGs' SystemFont, BoldSystemFont and DefaultFontSize from
/// WMGLOBAL.
pub fn fontConfig(store: *Store) ui.FontConfig {
    if (toolkit.gtk_settings.fontConfig(gpa, store.io, store.env, store.home())) |g| return g;
    var cfg: ui.FontConfig = .{};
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
        \\Usage: waystep-control-centre [--page displays|background|appearance|fonts|keyboard|mouse|network|bluetooth|sound|notifications|lock|account|apps]
        \\
        \\Changes WayStep's displays, background, theme, fonts, keyboard,
        \\mouse and touchpad, network, Bluetooth, sound, notifications,
        \\screen lock, your account and default applications.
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
    app.gtk = .init(gpa, init.io, init.environ_map, app.store.home());
    app.current = start;
    for (sections, 0..) |s, n| app.icons[n] = .{ try loadIcon(s.icon, sidebar_back), try loadIcon(s.icon, ui.Palette.default.selection) };
    app.timer_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
    app.ticking = false;
    app.ready = false;
    app.page_w = base_page_w;
    app.page_h = 0;
    app.page_top = 0;
    app.wake_fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
    app.disp = try client.Display.connect();
    app.win = try app.disp.window(.{ .ctx = app, .paint = App.paint, .overlay = App.overlay, .ui = &app.ui, .input = App.input, .close = App.onClose }, "WayStep Control Centre", "waystep-control-centre", base_width, base_height);
    // Its size follows its contents: the compositor does not resize it.
    app.win.setFixed();
    // The first configure, with the screen's bounds the zoom must fit.
    _ = c.wl_display_roundtrip(app.disp.display);
    // Made for WINGs' default font, then for the desktop's.
    app.ui = try Ui.init(gpa, app.lib, .{});
    try app.fitFonts();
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
    app.account = Account.init(app);
    // Laid out again, now the pages can say how wide they need to be.
    app.ready = true;
    try app.fitFonts();
    app.disp.watch(app.gtk.fd, app, App.onGtkSettings);
    app.disp.watch(app.timer_fd, app, App.onTick);
    app.disp.watch(app.wake_fd, app, App.onWake);
    app.disp.watch(app.network.bus.fd, app, App.onNetworkManager);
    app.disp.watch(app.bluetooth.bus.fd, app, App.onBluez);
    app.disp.run();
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
    _ = @import("passwd.zig");
    _ = @import("preview.zig");
}

//! Background: the workspace background (WorkspaceBack), as WPrefs'
//! texture panel and macOS's Wallpaper pane set it: a solid colour, a
//! two-colour gradient, or an image from the Backgrounds directories
//! placed one of the ways waystep-setbg can. A change applies at once,
//! written as `waystep-setbg` writes it.

const std = @import("std");
const toolkit = @import("toolkit");
const wings = toolkit.wings;
const raster = toolkit.raster;
const PropList = toolkit.proplist.PropList;
const ui_mod = @import("../ui.zig");
const Ui = ui_mod.Ui;
const Rect = ui_mod.Rect;
const App = @import("../main.zig").App;

const gpa = std.heap.c_allocator;

pub const Kind = enum { solid, gradient, image };
pub const Direction = enum { vertical, horizontal, diagonal };
/// waystep-setbg's -s, -a, -f, -e and -t.
pub const Placement = enum { scale, fit, fill, centre, tile };

const placement_names = [_][]const u8{ "Stretch to fill", "Fit to screen", "Fill screen", "Centre", "Tile" };
const direction_names = [_][]const u8{ "Top to bottom", "Left to right", "Diagonal" };

/// The colours offered: WPrefs' default palette, darker for a desktop.
const palette = [_]wings.Rgb{
    .{ .r = 0x50, .g = 0x50, .b = 0x75 }, .{ .r = 0x00, .g = 0x00, .b = 0x00 }, .{ .r = 0x30, .g = 0x30, .b = 0x30 }, .{ .r = 0x60, .g = 0x60, .b = 0x60 },
    .{ .r = 0xae, .g = 0xaa, .b = 0xae }, .{ .r = 0x1c, .g = 0x2c, .b = 0x4c }, .{ .r = 0x26, .g = 0x4c, .b = 0x8c }, .{ .r = 0x48, .g = 0x7a, .b = 0xb8 },
    .{ .r = 0x1f, .g = 0x4a, .b = 0x3a }, .{ .r = 0x3c, .g = 0x6e, .b = 0x47 }, .{ .r = 0x5e, .g = 0x2a, .b = 0x4e }, .{ .r = 0x7a, .g = 0x2e, .b = 0x2e },
    .{ .r = 0x8a, .g = 0x5a, .b = 0x2a }, .{ .r = 0xc8, .g = 0x9a, .b = 0x48 }, .{ .r = 0x2e, .g = 0x6a, .b = 0x6e }, .{ .r = 0xd8, .g = 0xd8, .b = 0xe0 },
};

/// The background as the page edits it.
pub const Spec = struct {
    kind: Kind = .solid,
    colors: [2]wings.Rgb = .{ palette[0], palette[1] },
    direction: Direction = .vertical,
    /// The image as WorkspaceBack names it (a path, or a file on
    /// PixmapPath).
    image: []const u8 = "",
    placement: Placement = .fill,

    /// The WorkspaceBack texture. The caller releases it.
    pub fn texture(s: Spec, alloc: std.mem.Allocator) !*PropList {
        const a = try PropList.createArray(alloc);
        errdefer a.release();
        var buf: [2][8]u8 = undefined;
        const cols = .{ hex(&buf[0], s.colors[0]), hex(&buf[1], s.colors[1]) };
        switch (s.kind) {
            .solid => {
                try appendStr(a, alloc, "solid");
                try appendStr(a, alloc, cols[0]);
            },
            .gradient => {
                try appendStr(a, alloc, switch (s.direction) {
                    .vertical => "vgradient",
                    .horizontal => "hgradient",
                    .diagonal => "dgradient",
                });
                try appendStr(a, alloc, cols[0]);
                try appendStr(a, alloc, cols[1]);
            },
            .image => {
                try appendStr(a, alloc, switch (s.placement) {
                    .scale => "spixmap",
                    .fit => "mpixmap",
                    .fill => "fpixmap",
                    .centre => "cpixmap",
                    .tile => "tpixmap",
                });
                try appendStr(a, alloc, s.image);
                try appendStr(a, alloc, cols[0]);
            },
        }
        return a;
    }

    /// The page's reading of a WorkspaceBack texture; null for one it
    /// cannot edit (multi-colour and textured gradients), which the page
    /// shows but leaves alone. `image` points into `pl`.
    pub fn fromTexture(pl: *const PropList) ?Spec {
        if (!pl.isArray() or pl.count() < 2) return null;
        const kind = pl.at(0).?.getString() orelse return null;
        const eq = std.ascii.eqlIgnoreCase;
        var s: Spec = .{};
        if (eq(kind, "solid")) {
            s.colors[0] = color(pl, 1) orelse return null;
        } else if (kind.len == 9 and eq(kind[1..], "gradient")) {
            s.kind = .gradient;
            s.direction = switch (std.ascii.toLower(kind[0])) {
                'v' => .vertical,
                'h' => .horizontal,
                'd' => .diagonal,
                else => return null,
            };
            s.colors = .{ color(pl, 1) orelse return null, color(pl, 2) orelse return null };
        } else if (kind.len == 7 and eq(kind[1..], "pixmap")) {
            s.kind = .image;
            s.placement = switch (std.ascii.toLower(kind[0])) {
                's' => .scale,
                'm' => .fit,
                'f' => .fill,
                'c' => .centre,
                't' => .tile,
                else => return null,
            };
            s.image = pl.at(1).?.getString() orelse return null;
            if (pl.count() > 2) s.colors[0] = color(pl, 2) orelse s.colors[0];
        } else return null;
        return s;
    }
};

fn appendStr(a: *PropList, alloc: std.mem.Allocator, s: []const u8) !void {
    const v = try PropList.createString(alloc, s);
    defer v.release();
    try a.append(v);
}

fn hex(buf: *[8]u8, col: wings.Rgb) []const u8 {
    return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ col.r, col.g, col.b }) catch unreachable;
}

fn color(pl: *const PropList, i: usize) ?wings.Rgb {
    const s = (pl.at(i) orelse return null).getString() orelse return null;
    const col = raster.parseColor(s) orelse return null;
    return .{ .r = col.red, .g = col.green, .b = col.blue };
}

/// An image in a Backgrounds directory.
const Entry = struct { name: []u8, path: [:0]u8, thumb: ?*raster.Image = null };

pub const Page = struct {
    spec: Spec = .{},
    /// The texture read from the file, which `spec.image` may point into.
    current: ?*PropList = null,
    /// WorkspaceBack is something the page cannot edit.
    foreign: bool = false,
    /// The colour well the palette sets: 0 the first colour, 1 the
    /// gradient's second.
    well: usize = 0,
    images: std.ArrayList(Entry) = .empty,
    list: Ui.ListState = .{},
    path_field: wings.TextField,
    preview: ?*raster.Image = null,
    /// The image path chosen here, which `spec.image` then points to.
    image_owned: ?[]u8 = null,
    status: []const u8 = "",

    const preview_w = 256;
    const preview_h = 160;

    pub fn init(app: *App) Page {
        var p: Page = .{ .path_field = wings.TextField.init(app.ui.scr.normal_font, .{ .h = 22 }) };
        p.load(app);
        p.scan(app);
        return p;
    }

    /// Reads WorkspaceBack.
    fn load(p: *Page, app: *App) void {
        if (p.current) |c| c.release();
        p.current = app.store.read("WindowMaker", "WorkspaceBack");
        p.foreign = false;
        if (p.current) |c| {
            if (Spec.fromTexture(c)) |s| p.spec = s else p.foreign = true;
        }
        p.path_field.setText(if (p.spec.kind == .image) p.spec.image else "");
        p.render(app);
    }

    /// Lists the images in the user's and WayStep's Backgrounds.
    fn scan(p: *Page, app: *App) void {
        const dirs = app.store.dataDirs(gpa, "Backgrounds") catch return;
        defer for (dirs) |d| gpa.free(d);
        for (dirs) |dir| {
            var d = std.Io.Dir.cwd().openDir(app.store.io, dir, .{ .iterate = true }) catch continue;
            defer d.close(app.store.io);
            var it = d.iterate();
            while (it.next(app.store.io) catch null) |e| {
                if (e.kind == .directory) continue;
                const ext = std.fs.path.extension(e.name);
                const known = [_][]const u8{ ".jpg", ".jpeg", ".png", ".xpm", ".ppm" };
                const ok = for (known) |k| {
                    if (std.ascii.eqlIgnoreCase(ext, k)) break true;
                } else false;
                if (!ok) continue;
                const path = std.fs.path.joinZ(gpa, &.{ dir, e.name }) catch continue;
                p.images.append(gpa, .{ .name = gpa.dupe(u8, e.name) catch continue, .path = path }) catch continue;
            }
        }
        std.mem.sort(Entry, p.images.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return std.ascii.lessThanIgnoreCase(a.name, b.name);
            }
        }.lt);
        p.selectListed();
    }

    /// Selects the listed image the background shows, if any.
    fn selectListed(p: *Page) void {
        p.list.selected = null;
        if (p.spec.kind != .image) return;
        for (p.images.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, p.spec.image) or std.mem.eql(u8, e.name, p.spec.image)) p.list.selected = i;
        }
    }

    /// The preview: the texture as WayStep draws it on a 16:10 screen.
    fn render(p: *Page, app: *App) void {
        if (p.preview) |img| img.release();
        p.preview = null;
        const tex = if (p.foreign) (p.current orelse return).retain() else p.spec.texture(gpa) catch return;
        defer tex.release();
        // Twice the size shown, so it stays sharp at scale 2.
        const w = preview_w * 2;
        const h = preview_h * 2;
        const head = [_]toolkit.wsback.Rect{.{ .x = 0, .y = 0, .width = w, .height = h }};
        p.preview = toolkit.wsback.render(gpa, tex, .{ .width = w, .height = h, .heads = &head, .smooth = true, .loader = app.store.imageLoader() });
    }

    /// Writes the background, as waystep-setbg does.
    fn save(p: *Page, app: *App) void {
        p.foreign = false;
        p.render(app);
        const tex = p.spec.texture(gpa) catch return;
        defer tex.release();
        app.store.write("SmoothWorkspaceBack", if (p.spec.kind == .image) "YES" else "NO") catch {};
        app.store.writePl("WorkspaceBack", tex) catch {
            p.status = "Could not save the background.";
            return;
        };
        p.status = "";
    }

    fn setImage(p: *Page, app: *App, path: []const u8) void {
        const owned = gpa.dupe(u8, path) catch return;
        if (p.image_owned) |o| gpa.free(o);
        p.image_owned = owned;
        p.spec.image = owned;
        p.path_field.setText(owned);
        p.spec.kind = .image;
        p.save(app);
    }

    pub fn pass(p: *Page, app: *App, area: Rect) void {
        const u = &app.ui;
        // The preview, in a monitor-like frame.
        const pr: Rect = .{ .x = area.x + @divTrunc(area.w - preview_w, 2), .y = area.y, .w = preview_w, .h = preview_h };
        u.fill(.{ .x = pr.x - 8, .y = pr.y - 8, .w = pr.w + 16, .h = pr.h + 16 }, wings.dark_gray);
        u.relief(.{ .x = pr.x - 8, .y = pr.y - 8, .w = pr.w + 16, .h = pr.h + 16 }, .raised);
        if (p.preview) |img| u.image(img, pr) else {
            u.fill(pr, wings.black);
            u.label(.{ .x = pr.x, .y = pr.y + @divTrunc(pr.h, 2) - 8, .w = pr.w, .h = 16 }, "Cannot show this background", .{ .alignment = .center, .color = wings.white, .back = wings.black });
        }
        u.relief(.{ .x = pr.x - 1, .y = pr.y - 1, .w = pr.w + 2, .h = pr.h + 2 }, .sunken);

        // The kind of background.
        const y0 = pr.y + pr.h + 22;
        const kinds = [_][]const u8{ "Colour", "Gradient", "Picture" };
        for (kinds, 0..) |name, i| {
            const k: Kind = @enumFromInt(i);
            const r: Rect = .{ .x = area.x + @as(i32, @intCast(i)) * 120, .y = y0, .w = 110, .h = 20 };
            if (u.radio(Ui.id("bg-kind", i), r, name, !p.foreign and p.spec.kind == k)) {
                p.spec.kind = k;
                p.well = 0;
                if (k == .image) {
                    if (p.spec.image.len == 0 and p.images.items.len > 0) {
                        p.list.selected = 0;
                        p.setImage(app, p.images.items[0].path);
                    } else if (p.spec.image.len > 0) p.save(app);
                } else p.save(app);
            }
        }

        const body: Rect = .{ .x = area.x, .y = y0 + 32, .w = area.w, .h = area.y + area.h - y0 - 32 };
        switch (p.spec.kind) {
            .solid, .gradient => p.colours(app, body),
            .image => p.pictures(app, body),
        }
        if (p.foreign) u.label(.{ .x = area.x, .y = area.y + area.h - 16, .w = area.w, .h = 16 }, "The current background was set another way; choose one here to replace it.", .{ .font = u.small_font });
        if (p.status.len > 0) u.label(.{ .x = area.x, .y = area.y + area.h - 16, .w = area.w, .h = 16 }, p.status, .{ .font = u.small_font, .color = .{ .r = 0x90, .g = 0, .b = 0 } });
    }

    /// The colour wells and the palette.
    fn colours(p: *Page, app: *App, r: Rect) void {
        const u = &app.ui;
        const wells: usize = if (p.spec.kind == .gradient) 2 else 1;
        const names = [_][]const u8{ if (wells == 2) "From" else "Colour", "To" };
        for (0..wells) |i| {
            const wr: Rect = .{ .x = r.x + @as(i32, @intCast(i)) * 70, .y = r.y + 16, .w = 54, .h = 36 };
            u.label(.{ .x = wr.x, .y = r.y, .w = 60, .h = 14 }, names[i], .{ .font = u.small_font });
            if (u.colorWell(Ui.id("bg-well", i), wr, p.spec.colors[i], wells == 2 and p.well == i)) p.well = i;
        }
        if (p.spec.kind == .gradient) {
            var dir: usize = @intFromEnum(p.spec.direction);
            u.label(.{ .x = r.x, .y = r.y + 62, .w = 130, .h = 14 }, "Direction", .{ .font = u.small_font });
            if (u.popUp(Ui.id("bg-dir", 0), .{ .x = r.x, .y = r.y + 78, .w = 124, .h = 20 }, &direction_names, &dir, true)) {
                p.spec.direction = @enumFromInt(dir);
                p.save(app);
            }
        }
        // The palette, 8 x 2 swatches.
        const px = r.x + 160;
        const sw = 34;
        u.frameBox(.{ .x = px - 8, .y = r.y - 6, .w = 8 * (sw + 4) + 12, .h = 2 * (sw + 4) + 22 }, "Palette");
        for (palette, 0..) |col, i| {
            const sr: Rect = .{ .x = px + @as(i32, @intCast(i % 8)) * (sw + 4), .y = r.y + 12 + @as(i32, @intCast(i / 8)) * (sw + 4), .w = sw, .h = sw };
            if (u.colorWell(Ui.id("bg-swatch", i), sr, col, false)) {
                p.spec.colors[p.well] = col;
                p.save(app);
            }
        }
    }

    /// The pictures list, the path field and the placement.
    fn pictures(p: *Page, app: *App, r: Rect) void {
        const u = &app.ui;
        const lr: Rect = .{ .x = r.x, .y = r.y, .w = 260, .h = r.h - 22 };
        const res = u.list(Ui.id("bg-list", 0), lr, p.images.items.len, 20, &p.list, p, drawRow);
        if (res.clicked) if (p.list.selected) |i| p.setImage(app, p.images.items[i].path);

        const x = lr.x + lr.w + 16;
        const fw = r.x + r.w - x;
        u.label(.{ .x = x, .y = r.y, .w = fw, .h = 14 }, "Picture file (Return to use it)", .{ .font = u.small_font });
        if (u.textField(Ui.id("bg-path", 0), &p.path_field, .{ .x = x, .y = r.y + 16, .w = fw, .h = 22 }) == .submitted) {
            const t = std.mem.trim(u8, p.path_field.text.items, " ");
            if (t.len > 0) {
                p.setImage(app, t);
                p.selectListed();
            }
        }
        var pl: usize = @intFromEnum(p.spec.placement);
        u.label(.{ .x = x, .y = r.y + 50, .w = fw, .h = 14 }, "Placement", .{ .font = u.small_font });
        if (u.popUp(Ui.id("bg-place", 0), .{ .x = x, .y = r.y + 66, .w = 150, .h = 20 }, &placement_names, &pl, true)) {
            p.spec.placement = @enumFromInt(pl);
            p.save(app);
        }
        u.label(.{ .x = x, .y = r.y + 98, .w = 110, .h = 14 }, "Fill colour", .{ .font = u.small_font });
        if (u.colorWell(Ui.id("bg-imgwell", 0), .{ .x = x, .y = r.y + 114, .w = 54, .h = 36 }, p.spec.colors[0], false)) {
            // Cycle through the palette.
            const cur = for (palette, 0..) |col, i| {
                if (std.meta.eql(col, p.spec.colors[0])) break i;
            } else palette.len - 1;
            p.spec.colors[0] = palette[(cur + 1) % palette.len];
            p.save(app);
        }
        u.label(.{ .x = x + 62, .y = r.y + 116, .w = fw - 62, .h = 34 }, "Shown around a picture that does not cover the screen. Click to change.", .{ .font = u.small_font, .wrap = true });
    }

    fn drawRow(p: *Page, u: *Ui, i: usize, r: Rect, _: bool) void {
        const fh: i32 = @intCast(u.scr.normal_font.height);
        u.text(u.scr.normal_font, r.x + 4, r.y + @divTrunc(r.h - fh, 2), wings.black, p.images.items[i].name);
    }
};

test "background textures round trip" {
    const testing = std.testing;
    toolkit.proplist.setCaseSensitive(false);
    const cases = [_]Spec{
        .{ .kind = .solid, .colors = .{ .{ .r = 0x12, .g = 0xab, .b = 0x09 }, palette[1] } },
        .{ .kind = .gradient, .direction = .horizontal, .colors = .{ palette[5], .{ .r = 0xfe, .g = 0, .b = 0x80 } } },
        .{ .kind = .image, .placement = .fit, .image = "/usr/share/back grounds/a.jpg", .colors = .{ palette[2], palette[0] } },
    };
    for (cases) |s| {
        const pl = try s.texture(testing.allocator);
        defer pl.release();
        // Through the text WayStep reads, as a file would carry it.
        const text = try pl.description(testing.allocator, false);
        defer testing.allocator.free(text);
        const back = try toolkit.proplist.parse(testing.allocator, text, null);
        defer back.release();
        const r = Spec.fromTexture(back).?;
        try testing.expectEqual(s.kind, r.kind);
        try testing.expectEqual(s.colors[0], r.colors[0]);
        if (s.kind == .gradient) {
            try testing.expectEqual(s.colors[1], r.colors[1]);
            try testing.expectEqual(s.direction, r.direction);
        }
        if (s.kind == .image) {
            try testing.expectEqualStrings(s.image, r.image);
            try testing.expectEqual(s.placement, r.placement);
        }
    }
    const t = try s0Text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("(fpixmap, \"/a b.png\", \"#505075\")", t);
}

fn s0Text(alloc: std.mem.Allocator) ![]u8 {
    const pl = try (Spec{ .kind = .image, .image = "/a b.png" }).texture(alloc);
    defer pl.release();
    return pl.description(alloc, false);
}

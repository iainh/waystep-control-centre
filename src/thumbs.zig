//! The Background page's tiles: pictures' thumbnails, made and cached by
//! the toolkit's `raster.thumbnails` at the specification's x-large size,
//! then cropped to the tiles' shape.

const std = @import("std");
const c = @import("c");
const raster = @import("toolkit").raster;

const gpa = std.heap.c_allocator;

/// A thumbnail's size in pixels: 16:10, twice the tile it is shown in,
/// so it stays sharp at scale 2.
pub const width = 224;
pub const height = 140;

/// A thumbnail cropped to the tiles' shape, as a picture filling the
/// screen is cropped, and scaled to their size (`thumbnails.Finish`).
pub fn tile(img: *raster.Image) ?*raster.Image {
    defer img.release();
    const crop = cover(img.width, img.height);
    const sub = raster.getSubImage(img, crop.x, crop.y, crop.w, crop.h) catch return null;
    defer sub.release();
    return raster.smoothScaleImage(sub, width, height, .mitchell) catch null;
}

/// The middle of a w x h picture with the thumbnail's shape, as a
/// picture filling the screen is cropped.
fn cover(w: u32, h: u32) struct { x: u32, y: u32, w: u32, h: u32 } {
    const ww: u64 = w;
    const hh: u64 = h;
    if (ww * height > hh * width) {
        const cw: u32 = @intCast(@max(1, hh * width / height));
        return .{ .x = (w - cw) / 2, .y = 0, .w = cw, .h = h };
    }
    const ch: u32 = @intCast(@max(1, ww * height / width));
    return .{ .x = 0, .y = (h - ch) / 2, .w = w, .h = ch };
}

/// Writes `img` as a PNG, through a temporary file so a reader never
/// sees half of one.
pub fn writePng(img: *const raster.Image, path: [:0]const u8) !void {
    const tmp = try std.fmt.allocPrintSentinel(gpa, "{s}.{d}.tmp", .{ path, c.getpid() }, 0);
    defer gpa.free(tmp);
    var png = std.mem.zeroes(c.png_image);
    png.version = c.PNG_IMAGE_VERSION;
    png.width = img.width;
    png.height = img.height;
    png.format = if (img.hasAlpha()) c.PNG_FORMAT_RGBA else c.PNG_FORMAT_RGB;
    if (c.png_image_write_to_file(&png, tmp.ptr, 0, img.data.ptr, 0, null) == 0 or c.rename(tmp.ptr, path.ptr) != 0) {
        _ = c.unlink(tmp.ptr);
        return error.Write;
    }
}

test "a thumbnail shows the middle of a picture, cropped to 16:10" {
    const wide = cover(1920, 1080);
    try std.testing.expectEqual(@as(u32, 1728), wide.w);
    try std.testing.expectEqual(@as(u32, 96), wide.x);
    try std.testing.expectEqual(@as(u32, 1080), wide.h);
    const tall = cover(1080, 1920);
    try std.testing.expectEqual(@as(u32, 675), tall.h);
    try std.testing.expectEqual(@as(u32, 622), tall.y);
    try std.testing.expectEqual(@as(u32, 1080), tall.w);
}

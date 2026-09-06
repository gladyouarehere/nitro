//! gpu/capture — framebuffer readback and a minimal PNG encoder.
//!
//! Visual questions ("why is the text blurry?") cannot be answered from frame
//! times and validation logs. Until now the only way to see a frame was a
//! compositor screenshot of a real window, which needs the window to be
//! visible on a workspace someone is looking at. This reads the pixels the GPU
//! actually produced straight out of the presented swapchain image, so a
//! headless or off-screen run can hand back exactly what it drew.
//!
//! The encoder writes PNG with STORED (uncompressed) deflate blocks: a real
//! compressor buys nothing for a debug artifact and would pull a std API that
//! churns between releases. The result is a completely ordinary PNG.
const std = @import("std");

/// PNG signature, then IHDR/IDAT/IEND. 8-bit RGBA, non-interlaced.
pub fn encodePng(
    allocator: std.mem.Allocator,
    rgba: []const u8,
    width: u32,
    height: u32,
) ![]u8 {
    if (width == 0 or height == 0) return error.EmptyImage;
    if (rgba.len != @as(usize, width) * height * 4) return error.PixelCountMismatch;

    // Raw PNG scanlines: one filter byte (0 = None) per row.
    const raw_len = @as(usize, height) * (1 + @as(usize, width) * 4);
    const raw = try allocator.alloc(u8, raw_len);
    defer allocator.free(raw);
    var offset: usize = 0;
    for (0..height) |row| {
        raw[offset] = 0;
        offset += 1;
        const src = @as(usize, row) * width * 4;
        @memcpy(raw[offset..][0 .. width * 4], rgba[src..][0 .. width * 4]);
        offset += width * 4;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a });

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // colour type: RGBA
    ihdr[10] = 0; // deflate
    ihdr[11] = 0; // adaptive filtering
    ihdr[12] = 0; // no interlace
    try appendChunk(allocator, &out, "IHDR", &ihdr);

    const idat = try zlibStored(allocator, raw);
    defer allocator.free(idat);
    try appendChunk(allocator, &out, "IDAT", idat);
    try appendChunk(allocator, &out, "IEND", &.{});
    return out.toOwnedSlice(allocator);
}

fn appendChunk(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    comptime tag: []const u8,
    data: []const u8,
) !void {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(data.len), .big);
    try out.appendSlice(allocator, &length);
    try out.appendSlice(allocator, tag);
    try out.appendSlice(allocator, data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    var checksum: [4]u8 = undefined;
    std.mem.writeInt(u32, &checksum, crc.final(), .big);
    try out.appendSlice(allocator, &checksum);
}

/// zlib stream carrying `data` in stored deflate blocks.
fn zlibStored(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 0x78, 0x01 }); // CM=deflate, no preset dict
    const max_block = 65535;
    var start: usize = 0;
    while (true) {
        const end = @min(start + max_block, data.len);
        const len: u16 = @intCast(end - start);
        const final: u8 = if (end == data.len) 1 else 0;
        try out.append(allocator, final);
        var header: [4]u8 = undefined;
        std.mem.writeInt(u16, header[0..2], len, .little);
        std.mem.writeInt(u16, header[2..4], ~len, .little);
        try out.appendSlice(allocator, &header);
        try out.appendSlice(allocator, data[start..end]);
        start = end;
        if (final == 1) break;
    }
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(data), .big);
    try out.appendSlice(allocator, &adler);
    return out.toOwnedSlice(allocator);
}

/// B8G8R8A8 (the SDR swapchain's channel order) → RGBA, in place of a copy.
/// Alpha is forced opaque: the swapchain's alpha is undefined for an OPAQUE
/// composite and a viewer would otherwise show the frame as transparent.
pub fn bgraToRgba(pixels: []u8) void {
    var i: usize = 0;
    while (i + 3 < pixels.len) : (i += 4) {
        const b = pixels[i];
        pixels[i] = pixels[i + 2];
        pixels[i + 2] = b;
        pixels[i + 3] = 0xff;
    }
}

const testing = std.testing;

test "encodePng writes a structurally valid PNG with the right dimensions" {
    const width = 3;
    const height = 2;
    var rgba: [width * height * 4]u8 = undefined;
    for (&rgba, 0..) |*byte, i| byte.* = @intCast(i * 7 % 256);
    const png = try encodePng(testing.allocator, &rgba, width, height);
    defer testing.allocator.free(png);

    try testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a }, png[0..8]);
    try testing.expectEqualSlices(u8, "IHDR", png[12..16]);
    try testing.expectEqual(@as(u32, width), std.mem.readInt(u32, png[16..20], .big));
    try testing.expectEqual(@as(u32, height), std.mem.readInt(u32, png[20..24], .big));
    try testing.expectEqual(@as(u8, 8), png[24]); // bit depth
    try testing.expectEqual(@as(u8, 6), png[25]); // RGBA
    try testing.expectEqualSlices(u8, "IEND", png[png.len - 8 ..][0..4]);

    // Every chunk's CRC must check out, walked the way a decoder walks them.
    var cursor: usize = 8;
    var chunks: usize = 0;
    while (cursor + 12 <= png.len) {
        const len = std.mem.readInt(u32, png[cursor..][0..4], .big);
        const tag = png[cursor + 4 ..][0..4];
        const body = png[cursor + 8 ..][0..len];
        var crc = std.hash.Crc32.init();
        crc.update(tag);
        crc.update(body);
        try testing.expectEqual(
            std.mem.readInt(u32, png[cursor + 8 + len ..][0..4], .big),
            crc.final(),
        );
        cursor += 12 + len;
        chunks += 1;
    }
    try testing.expectEqual(@as(usize, 3), chunks);
    try testing.expectEqual(png.len, cursor);
}

test "encodePng rejects a pixel buffer that does not match the dimensions" {
    var rgba: [8]u8 = undefined;
    try testing.expectError(error.PixelCountMismatch, encodePng(testing.allocator, &rgba, 3, 2));
    try testing.expectError(error.EmptyImage, encodePng(testing.allocator, &rgba, 0, 2));
}

test "bgraToRgba swaps the channel order and forces alpha opaque" {
    var pixels = [_]u8{ 1, 2, 3, 0, 10, 20, 30, 4 };
    bgraToRgba(&pixels);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 0xff, 30, 20, 10, 0xff }, &pixels);
}

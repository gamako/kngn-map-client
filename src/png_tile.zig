//! Decode PNG tile payloads to canonical BGRA `[]u32`.
//!
//! Map tiles are commonly 8-bit indexed (colour type 3). kit.png does not
//! decode that yet, so this module handles indexed locally and forwards
//! grayscale / RGB / RGBA to kit.png.

const std = @import("std");
const kit = @import("kit");

pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []u32,

    pub fn deinit(self: *Image, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
        self.* = undefined;
    }
};

pub fn decode(gpa: std.mem.Allocator, data: []const u8) !Image {
    if (data.len < 33) return error.InvalidPNGSignature;
    if (!std.mem.eql(u8, data[0..8], &[_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A }))
        return error.InvalidPNGSignature;

    const color_type = data[25];
    if (color_type == 3) {
        return decodeIndexed(gpa, data);
    }

    const img = try kit.png.decodePNG(gpa, data);
    return .{
        .width = img.width,
        .height = img.height,
        .pixels = img.pixels,
    };
}

/// Nearest-neighbour / 2×2 box downscale into a fixed TILE_PX buffer.
pub fn downscaleTo(
    dst: []u32,
    dst_w: u32,
    dst_h: u32,
    src_pixels: []const u32,
    src_w: u32,
    src_h: u32,
) void {
    std.debug.assert(dst.len >= dst_w * dst_h);
    std.debug.assert(src_pixels.len >= src_w * src_h);
    var y: u32 = 0;
    while (y < dst_h) : (y += 1) {
        var x: u32 = 0;
        while (x < dst_w) : (x += 1) {
            const sx0 = x * src_w / dst_w;
            const sy0 = y * src_h / dst_h;
            const sx1 = @min(sx0 + 1, src_w - 1);
            const sy1 = @min(sy0 + 1, src_h - 1);
            // 2×2 box filter when source is denser; collapses to nearest at 1:1.
            const c00 = src_pixels[sy0 * src_w + sx0];
            const c10 = src_pixels[sy0 * src_w + sx1];
            const c01 = src_pixels[sy1 * src_w + sx0];
            const c11 = src_pixels[sy1 * src_w + sx1];
            dst[y * dst_w + x] = avg4(c00, c10, c01, c11);
        }
    }
}

fn avg4(a: u32, b: u32, c: u32, d: u32) u32 {
    const ar = (a >> 16) & 0xFF;
    const ag = (a >> 8) & 0xFF;
    const ab = a & 0xFF;
    const br = (b >> 16) & 0xFF;
    const bg = (b >> 8) & 0xFF;
    const bb = b & 0xFF;
    const cr = (c >> 16) & 0xFF;
    const cg = (c >> 8) & 0xFF;
    const cb = c & 0xFF;
    const dr = (d >> 16) & 0xFF;
    const dg = (d >> 8) & 0xFF;
    const db = d & 0xFF;
    const r = (ar + br + cr + dr) / 4;
    const g = (ag + bg + cg + dg) / 4;
    const bl = (ab + bb + cb + db) / 4;
    return 0xFF000000 | (r << 16) | (g << 8) | bl;
}

fn decodeIndexed(gpa: std.mem.Allocator, data: []const u8) !Image {
    var offset: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var palette: [256]u32 = [_]u32{0xFF000000} ** 256;
    var palette_len: usize = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    while (offset + 12 <= data.len) {
        const len = std.mem.readInt(u32, data[offset..][0..4], .big);
        offset += 4;
        if (offset + 4 + len + 4 > data.len) return error.InvalidChunkSize;
        const ctype = data[offset..][0..4];
        offset += 4;
        const chunk = data[offset..][0..len];
        offset += len;
        offset += 4; // CRC

        if (std.mem.eql(u8, ctype, "IHDR")) {
            if (len < 13) return error.MissingIHDR;
            width = std.mem.readInt(u32, chunk[0..4], .big);
            height = std.mem.readInt(u32, chunk[4..8], .big);
            bit_depth = chunk[8];
            color_type = chunk[9];
            // OSM tiles use 1/2/4/8-bit indexed palettes.
            if (color_type != 3) return error.UnsupportedFormat;
            if (bit_depth != 1 and bit_depth != 2 and bit_depth != 4 and bit_depth != 8)
                return error.UnsupportedFormat;
            if (chunk[10] != 0 or chunk[11] != 0 or chunk[12] != 0) return error.UnsupportedFormat;
            if (width == 0 or height == 0) return error.InvalidDimensions;
        } else if (std.mem.eql(u8, ctype, "PLTE")) {
            if (len % 3 != 0) return error.InvalidData;
            palette_len = len / 3;
            if (palette_len > 256) return error.InvalidData;
            var i: usize = 0;
            while (i < palette_len) : (i += 1) {
                const r: u32 = chunk[i * 3];
                const g: u32 = chunk[i * 3 + 1];
                const b: u32 = chunk[i * 3 + 2];
                palette[i] = 0xFF000000 | (r << 16) | (g << 8) | b;
            }
        } else if (std.mem.eql(u8, ctype, "tRNS")) {
            var i: usize = 0;
            while (i < len and i < 256) : (i += 1) {
                const a: u32 = chunk[i];
                const rgb = palette[i] & 0x00FFFFFF;
                palette[i] = (a << 24) | rgb;
            }
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            try idat.appendSlice(gpa, chunk);
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            break;
        }
    }

    if (width == 0 or palette_len == 0 or idat.items.len == 0) return error.InvalidData;

    const raw = try decompressZlib(gpa, idat.items);
    defer gpa.free(raw);

    const row_bytes: usize = (@as(usize, width) * bit_depth + 7) / 8;
    const row_stride = 1 + row_bytes;
    const expected = row_stride * height;
    if (raw.len < expected) return error.DecompressionFailed;

    const pixels = try gpa.alloc(u32, width * height);
    errdefer gpa.free(pixels);

    var prev: []u8 = &[_]u8{};
    const prev_buf: []u8 = try gpa.alloc(u8, row_bytes);
    defer gpa.free(prev_buf);
    @memset(prev_buf, 0);

    const recon_buf: []u8 = try gpa.alloc(u8, row_bytes);
    defer gpa.free(recon_buf);

    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const row = raw[y * row_stride ..][0..row_stride];
        const filter_type = row[0];
        const filtered = row[1..];
        try unfilter(filter_type, filtered, prev, recon_buf);
        @memcpy(prev_buf, recon_buf);
        prev = prev_buf;

        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const idx = packedIndex(recon_buf, x, bit_depth);
            pixels[y * width + x] = palette[idx];
        }
    }

    return .{ .width = width, .height = height, .pixels = pixels };
}

fn packedIndex(row: []const u8, x: u32, bit_depth: u8) u8 {
    return switch (bit_depth) {
        8 => row[x],
        4 => blk: {
            const b = row[x / 2];
            break :blk if ((x & 1) == 0) (b >> 4) else (b & 0x0F);
        },
        2 => blk: {
            const b = row[x / 4];
            const shift: u3 = @intCast((3 - (x % 4)) * 2);
            break :blk (b >> shift) & 0x03;
        },
        1 => blk: {
            const b = row[x / 8];
            const shift: u3 = @intCast(7 - (x % 8));
            break :blk (b >> shift) & 0x01;
        },
        else => 0,
    };
}

fn unfilter(filter_type: u8, cur: []const u8, prev: []const u8, out: []u8) !void {
    const bpp: usize = 1;
    switch (filter_type) {
        0 => @memcpy(out, cur),
        1 => {
            var i: usize = 0;
            while (i < out.len) : (i += 1) {
                const left: u8 = if (i >= bpp) out[i - bpp] else 0;
                out[i] = cur[i] +% left;
            }
        },
        2 => {
            var i: usize = 0;
            while (i < out.len) : (i += 1) {
                const up: u8 = if (prev.len != 0) prev[i] else 0;
                out[i] = cur[i] +% up;
            }
        },
        3 => {
            var i: usize = 0;
            while (i < out.len) : (i += 1) {
                const left: u16 = if (i >= bpp) out[i - bpp] else 0;
                const up: u16 = if (prev.len != 0) prev[i] else 0;
                out[i] = cur[i] +% @as(u8, @truncate((left + up) / 2));
            }
        },
        4 => {
            var i: usize = 0;
            while (i < out.len) : (i += 1) {
                const left: i32 = if (i >= bpp) out[i - bpp] else 0;
                const up: i32 = if (prev.len != 0) prev[i] else 0;
                const ul: i32 = if (prev.len != 0 and i >= bpp) prev[i - bpp] else 0;
                out[i] = cur[i] +% @as(u8, @intCast(paeth(left, up, ul)));
            }
        },
        else => return error.UnsupportedFilterType,
    }
}

fn paeth(a: i32, b: i32, c: i32) u8 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return @intCast(a);
    if (pb <= pc) return @intCast(b);
    return @intCast(c);
}

fn decompressZlib(gpa: std.mem.Allocator, compressed: []const u8) ![]u8 {
    var reader: std.Io.Reader = .fixed(compressed);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var decompressor = std.compress.flate.Decompress.init(&reader, .zlib, window);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    _ = decompressor.reader.streamRemaining(&out.writer) catch return error.DecompressionFailed;
    return out.toOwnedSlice();
}

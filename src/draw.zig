//! Framebuffer drawing for the continuous map + fetch HUD.
//! Hot path: fill32 background, then ≤SLOT_COUNT clipped tile blits / spinners.

const std = @import("std");
const kit = @import("kit");
const tiles = @import("tiles.zig");
const geo = @import("geo.zig");

pub const WIN_W: u32 = 780;
pub const WIN_H: u32 = 600;

pub const MAP_X: i32 = 0;
pub const MAP_Y: i32 = 8;
pub const MAP_W: i32 = tiles.VIEW_W;
pub const MAP_H: i32 = tiles.VIEW_H;

pub const QUEUE_X: i32 = 0;
pub const QUEUE_Y: i32 = MAP_Y + MAP_H + 4;
pub const QUEUE_H: i32 = 60;
pub const COUNTER_X: i32 = MAP_W + 8;
pub const COUNTER_Y: i32 = MAP_Y;

const BG: u32 = 0xFF1A1C20;
const MAP_EMPTY: u32 = 0xFF2A2C32;
const FRAME_OUTLINE: u32 = 0xFFE8E6E0;
const QUEUED_SPINNER: u32 = 0xFF5A9FBF;
const INFLIGHT_SPINNER: u32 = 0xFFE8A040;
const INFLIGHT_BORDER: u32 = 0xFFFFC060;
const FAILED_FILL: u32 = 0xFF8B3030;
const QUEUE_BG: u32 = 0xFF222428;
const QUEUE_CHIP: u32 = 0xFF3A3E48;
const QUEUE_HEAD: u32 = 0xFF5A9FBF;
const TEXT: u32 = 0xFFE8E6E0;

pub fn draw(fb_pixels: []u32, fb_w: u32, fb_h: u32, world: *const tiles.World, frame_phase: u64) void {
    _ = frame_phase;
    kit.pixelops.fill32(fb_pixels, BG);
    fillRect(fb_pixels, fb_w, fb_h, MAP_X, MAP_Y, MAP_W, MAP_H, MAP_EMPTY);

    // Draw tiles in world order (by id) so overlaps are stable; clip to map rect.
    for (&world.slots) |*s| {
        if (s.state == .empty) continue;
        const pos = world.tileScreenPos(s.id);
        const x = MAP_X + @as(i32, @intFromFloat(@floor(pos.x)));
        const y = MAP_Y + @as(i32, @intFromFloat(@floor(pos.y)));
        drawSlotClipped(fb_pixels, fb_w, fb_h, x, y, s);
    }

    drawRectOutline(fb_pixels, fb_w, fb_h, MAP_X - 1, MAP_Y - 1, MAP_W + 2, MAP_H + 2, FRAME_OUTLINE);
    drawRectOutline(fb_pixels, fb_w, fb_h, MAP_X - 2, MAP_Y - 2, MAP_W + 4, MAP_H + 4, FRAME_OUTLINE);

    drawQueueStrip(fb_pixels, fb_w, fb_h, world);
    drawCounters(fb_pixels, fb_w, fb_h, world);
    drawTinyText(fb_pixels, fb_w, fb_h, COUNTER_X, @as(i32, @intCast(WIN_H)) - 18, "(c) OpenStreetMap", TEXT);
}

fn drawSlotClipped(
    pixels: []u32,
    fb_w: u32,
    fb_h: u32,
    x: i32,
    y: i32,
    s: *const tiles.Slot,
) void {
    const tw: i32 = @intCast(tiles.TILE_PX);
    const th: i32 = @intCast(tiles.TILE_PX);
    // Reject fully outside map.
    if (x + tw <= MAP_X or y + th <= MAP_Y or x >= MAP_X + MAP_W or y >= MAP_Y + MAP_H) return;

    switch (s.state) {
        .empty => {},
        .queued => {
            fillRectClipped(pixels, fb_w, fb_h, x, y, tw, th, MAP_EMPTY);
            drawSpinner(pixels, fb_w, fb_h, x, y, tw, th, s.anim, QUEUED_SPINNER, 1);
        },
        .inflight => {
            fillRectClipped(pixels, fb_w, fb_h, x, y, tw, th, MAP_EMPTY);
            drawRectOutline(pixels, fb_w, fb_h, x + 2, y + 2, tw - 4, th - 4, INFLIGHT_BORDER);
            drawSpinner(pixels, fb_w, fb_h, x, y, tw, th, s.anim, INFLIGHT_SPINNER, 3);
        },
        .arriving => {
            const t = @as(f32, @floatFromInt(s.anim)) / @as(f32, @floatFromInt(tiles.ARRIVAL_FRAMES));
            blitTileClipped(pixels, fb_w, fb_h, x, y, &s.pixels, t);
        },
        .ready => {
            blitTileClipped(pixels, fb_w, fb_h, x, y, &s.pixels, 1.0);
        },
        .failed => {
            fillRectClipped(pixels, fb_w, fb_h, x, y, tw, th, FAILED_FILL);
            drawLine(pixels, fb_w, fb_h, x + 24, y + 24, x + tw - 24, y + th - 24, 0xFFFFFFFF);
            drawLine(pixels, fb_w, fb_h, x + tw - 24, y + 24, x + 24, y + th - 24, 0xFFFFFFFF);
        },
    }
}

fn blitTileClipped(
    pixels: []u32,
    fb_w: u32,
    fb_h: u32,
    x: i32,
    y: i32,
    src: *const [tiles.TILE_PX * tiles.TILE_PX]u32,
    alpha_t: f32,
) void {
    const a: u32 = @as(u32, @intFromFloat(@max(0.0, @min(1.0, alpha_t)) * 255.0));
    var py: i32 = 0;
    while (py < tiles.TILE_PX) : (py += 1) {
        var px: i32 = 0;
        while (px < tiles.TILE_PX) : (px += 1) {
            const sx = x + px;
            const sy = y + py;
            if (sx < MAP_X or sy < MAP_Y or sx >= MAP_X + MAP_W or sy >= MAP_Y + MAP_H) continue;
            const c = src[@intCast(py * @as(i32, @intCast(tiles.TILE_PX)) + px)];
            const out = if (a >= 255) c else fadeOver(MAP_EMPTY, c, a);
            put(pixels, fb_w, fb_h, sx, sy, out);
        }
    }
}

fn fadeOver(dst: u32, src: u32, a: u32) u32 {
    if (a >= 255) return src;
    if (a == 0) return dst;
    const dr = (dst >> 16) & 0xFF;
    const dg = (dst >> 8) & 0xFF;
    const db = dst & 0xFF;
    const sr = (src >> 16) & 0xFF;
    const sg = (src >> 8) & 0xFF;
    const sb = src & 0xFF;
    const r = (sr * a + dr * (255 - a)) / 255;
    const g = (sg * a + dg * (255 - a)) / 255;
    const b = (sb * a + db * (255 - a)) / 255;
    return 0xFF000000 | (r << 16) | (g << 8) | b;
}

fn drawSpinner(
    pixels: []u32,
    fb_w: u32,
    fb_h: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    anim: u16,
    color: u32,
    speed: u16,
) void {
    const cx = x + @divTrunc(w, 2);
    const cy = y + @divTrunc(h, 2);
    const radius: i32 = @divTrunc(@min(w, h), 2) - 18;
    drawRectOutline(pixels, fb_w, fb_h, cx - radius, cy - radius, radius * 2, radius * 2, dim(color, 120));
    const phase = anim *% speed;
    const lut_x = [_]i32{ 16, 15, 12, 6, 0, -6, -12, -15, -16, -15, -12, -6, 0, 6, 12, 15 };
    const lut_y = [_]i32{ 0, 6, 12, 15, 16, 15, 12, 6, 0, -6, -12, -15, -16, -15, -12, -6 };
    var spoke: i32 = 0;
    while (spoke < 8) : (spoke += 1) {
        const ang_i = phase +% @as(u16, @intCast(spoke * 2));
        const idx: usize = @intCast(ang_i % 16);
        const ox = @divTrunc(lut_x[idx] * radius, 16);
        const oy = @divTrunc(lut_y[idx] * radius, 16);
        const size: i32 = if (spoke == 0) 10 else 6;
        const bright = if (spoke == 0) color else dim(color, 40 + @as(u32, @intCast(spoke)) * 24);
        fillRectClipped(pixels, fb_w, fb_h, cx + ox - @divTrunc(size, 2), cy + oy - @divTrunc(size, 2), size, size, bright);
    }
}

fn dim(c: u32, amount: u32) u32 {
    const r = ((c >> 16) & 0xFF) *% (255 -% @min(amount, 200)) / 255;
    const g = ((c >> 8) & 0xFF) *% (255 -% @min(amount, 200)) / 255;
    const b = (c & 0xFF) *% (255 -% @min(amount, 200)) / 255;
    return 0xFF000000 | (r << 16) | (g << 8) | b;
}

fn drawQueueStrip(pixels: []u32, fb_w: u32, fb_h: u32, world: *const tiles.World) void {
    fillRect(pixels, fb_w, fb_h, QUEUE_X, QUEUE_Y, MAP_W, QUEUE_H, QUEUE_BG);
    drawRectOutline(pixels, fb_w, fb_h, QUEUE_X, QUEUE_Y, MAP_W, QUEUE_H, 0xFF3A3E48);
    drawTinyText(pixels, fb_w, fb_h, QUEUE_X + 6, QUEUE_Y + 4, "QUEUE (FIFO head left)", TEXT);

    const chip_w: i32 = 72;
    const chip_h: i32 = 28;
    const gap: i32 = 4;
    var i: usize = 0;
    while (i < world.queue_len and i < 8) : (i += 1) {
        const id = world.queue[i];
        const cx = QUEUE_X + 6 + @as(i32, @intCast(i)) * (chip_w + gap);
        const cy = QUEUE_Y + 24;
        const fill = if (i == 0) QUEUE_HEAD else QUEUE_CHIP;
        fillRect(pixels, fb_w, fb_h, cx, cy, chip_w, chip_h, fill);
        var buf: [24]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "{d}/{d}/{d}", .{ id.z, id.x, id.y }) catch "?";
        drawTinyText(pixels, fb_w, fb_h, cx + 4, cy + 10, label, 0xFF101010);
    }

    if (world.inflight_slot) |si| {
        const id = world.slots[si].id;
        var buf: [32]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "IN FLIGHT {d}/{d}/{d}", .{ id.z, id.x, id.y }) catch "IN FLIGHT";
        drawTinyText(pixels, fb_w, fb_h, QUEUE_X + MAP_W - 160, QUEUE_Y + 8, label, INFLIGHT_SPINNER);
    }
}

fn drawCounters(pixels: []u32, fb_w: u32, fb_h: u32, world: *const tiles.World) void {
    const c = world.counts();
    const ll = world.centerLonLat();
    var y: i32 = COUNTER_Y;
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, "TILES", TEXT);
    y += 16;
    drawCounterLine(pixels, fb_w, fb_h, COUNTER_X, y, "needed", c.needed);
    y += 14;
    drawCounterLine(pixels, fb_w, fb_h, COUNTER_X, y, "queued", c.queued);
    y += 14;
    drawCounterLine(pixels, fb_w, fb_h, COUNTER_X, y, "flight", c.inflight);
    y += 14;
    drawCounterLine(pixels, fb_w, fb_h, COUNTER_X, y, "arriv", c.arriving);
    y += 14;
    drawCounterLine(pixels, fb_w, fb_h, COUNTER_X, y, "ready", c.ready);
    y += 14;
    drawCounterLine(pixels, fb_w, fb_h, COUNTER_X, y, "failed", c.failed);
    y += 20;
    var buf: [48]u8 = undefined;
    const zline = std.fmt.bufPrint(&buf, "zoom {d}", .{world.zoom}) catch "";
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, zline, TEXT);
    y += 14;
    // Truncated lon/lat for the tiny font.
    const lon_i: i32 = @as(i32, @intFromFloat(@floor(ll.lon * 100.0)));
    const lat_i: i32 = @as(i32, @intFromFloat(@floor(ll.lat * 100.0)));
    const ll_line = std.fmt.bufPrint(&buf, "lon {d}.{d:0>2}", .{ @divTrunc(lon_i, 100), @mod(@abs(lon_i), 100) }) catch "";
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, ll_line, TEXT);
    y += 14;
    const la_line = std.fmt.bufPrint(&buf, "lat {d}.{d:0>2}", .{ @divTrunc(lat_i, 100), @mod(@abs(lat_i), 100) }) catch "";
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, la_line, TEXT);
    y += 14;
    const fr = std.fmt.bufPrint(&buf, "frame {d}", .{world.frame_index}) catch "";
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, fr, TEXT);
    y += 24;
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, "DRAG pan", TEXT);
    y += 14;
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, "WHEEL zoom", TEXT);
    y += 14;
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, "ARROWS nudge", TEXT);
    y += 14;
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, "ESC quit", TEXT);
    y += 14;
    drawTinyText(pixels, fb_w, fb_h, COUNTER_X, y, "Shin-Sapporo", TEXT);
    _ = geo.SHIN_SAPPORO_LON;
}

fn drawCounterLine(pixels: []u32, fb_w: u32, fb_h: u32, x: i32, y: i32, name: []const u8, n: u32) void {
    var buf: [32]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s} {d}", .{ name, n }) catch name;
    drawTinyText(pixels, fb_w, fb_h, x, y, line, TEXT);
}

fn put(pixels: []u32, fb_w: u32, fb_h: u32, x: i32, y: i32, c: u32) void {
    if (x < 0 or y < 0) return;
    const ux: u32 = @intCast(x);
    const uy: u32 = @intCast(y);
    if (ux >= fb_w or uy >= fb_h) return;
    pixels[uy * fb_w + ux] = c;
}

fn fillRect(pixels: []u32, fb_w: u32, fb_h: u32, x: i32, y: i32, w: i32, h: i32, c: u32) void {
    var py: i32 = 0;
    while (py < h) : (py += 1) {
        var px: i32 = 0;
        while (px < w) : (px += 1) put(pixels, fb_w, fb_h, x + px, y + py, c);
    }
}

fn fillRectClipped(pixels: []u32, fb_w: u32, fb_h: u32, x: i32, y: i32, w: i32, h: i32, c: u32) void {
    var py: i32 = 0;
    while (py < h) : (py += 1) {
        var px: i32 = 0;
        while (px < w) : (px += 1) {
            const sx = x + px;
            const sy = y + py;
            if (sx < MAP_X or sy < MAP_Y or sx >= MAP_X + MAP_W or sy >= MAP_Y + MAP_H) continue;
            put(pixels, fb_w, fb_h, sx, sy, c);
        }
    }
}

fn drawRectOutline(pixels: []u32, fb_w: u32, fb_h: u32, x: i32, y: i32, w: i32, h: i32, c: u32) void {
    var i: i32 = 0;
    while (i < w) : (i += 1) {
        put(pixels, fb_w, fb_h, x + i, y, c);
        put(pixels, fb_w, fb_h, x + i, y + h - 1, c);
    }
    i = 0;
    while (i < h) : (i += 1) {
        put(pixels, fb_w, fb_h, x, y + i, c);
        put(pixels, fb_w, fb_h, x + w - 1, y + i, c);
    }
}

fn drawLine(pixels: []u32, fb_w: u32, fb_h: u32, x0: i32, y0: i32, x1: i32, y1: i32, c: u32) void {
    var x = x0;
    var y = y0;
    const dx: i32 = @intCast(@abs(x1 - x0));
    const sx: i32 = if (x0 < x1) 1 else -1;
    const dy: i32 = -@as(i32, @intCast(@abs(y1 - y0)));
    const sy: i32 = if (y0 < y1) 1 else -1;
    var err = dx + dy;
    while (true) {
        put(pixels, fb_w, fb_h, x, y, c);
        if (x == x1 and y == y1) break;
        const e2 = 2 * err;
        if (e2 >= dy) {
            err += dy;
            x += sx;
        }
        if (e2 <= dx) {
            err += dx;
            y += sy;
        }
    }
}

fn drawTinyText(pixels: []u32, fb_w: u32, fb_h: u32, x: i32, y: i32, text: []const u8, c: u32) void {
    var cx = x;
    for (text) |ch| {
        const bits = glyph(ch);
        var row: usize = 0;
        while (row < 5) : (row += 1) {
            var col: usize = 0;
            while (col < 3) : (col += 1) {
                if ((bits[row] & (@as(u3, 4) >> @intCast(col))) != 0) {
                    put(pixels, fb_w, fb_h, cx + @as(i32, @intCast(col)), y + @as(i32, @intCast(row)), c);
                }
            }
        }
        cx += 4;
    }
}

fn glyph(ch: u8) [5]u3 {
    const c = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
    return switch (c) {
        '0' => .{ 0b111, 0b101, 0b101, 0b101, 0b111 },
        '1' => .{ 0b010, 0b110, 0b010, 0b010, 0b111 },
        '2' => .{ 0b111, 0b001, 0b111, 0b100, 0b111 },
        '3' => .{ 0b111, 0b001, 0b111, 0b001, 0b111 },
        '4' => .{ 0b101, 0b101, 0b111, 0b001, 0b001 },
        '5' => .{ 0b111, 0b100, 0b111, 0b001, 0b111 },
        '6' => .{ 0b111, 0b100, 0b111, 0b101, 0b111 },
        '7' => .{ 0b111, 0b001, 0b001, 0b001, 0b001 },
        '8' => .{ 0b111, 0b101, 0b111, 0b101, 0b111 },
        '9' => .{ 0b111, 0b101, 0b111, 0b001, 0b111 },
        'A' => .{ 0b010, 0b101, 0b111, 0b101, 0b101 },
        'B' => .{ 0b110, 0b101, 0b110, 0b101, 0b110 },
        'C' => .{ 0b011, 0b100, 0b100, 0b100, 0b011 },
        'D' => .{ 0b110, 0b101, 0b101, 0b101, 0b110 },
        'E' => .{ 0b111, 0b100, 0b110, 0b100, 0b111 },
        'F' => .{ 0b111, 0b100, 0b110, 0b100, 0b100 },
        'G' => .{ 0b011, 0b100, 0b101, 0b101, 0b011 },
        'H' => .{ 0b101, 0b101, 0b111, 0b101, 0b101 },
        'I' => .{ 0b111, 0b010, 0b010, 0b010, 0b111 },
        'L' => .{ 0b100, 0b100, 0b100, 0b100, 0b111 },
        'M' => .{ 0b101, 0b111, 0b111, 0b101, 0b101 },
        'N' => .{ 0b101, 0b111, 0b111, 0b101, 0b101 },
        'O' => .{ 0b010, 0b101, 0b101, 0b101, 0b010 },
        'P' => .{ 0b110, 0b101, 0b110, 0b100, 0b100 },
        'Q' => .{ 0b010, 0b101, 0b101, 0b111, 0b001 },
        'R' => .{ 0b110, 0b101, 0b110, 0b101, 0b101 },
        'S' => .{ 0b011, 0b100, 0b010, 0b001, 0b110 },
        'T' => .{ 0b111, 0b010, 0b010, 0b010, 0b010 },
        'U' => .{ 0b101, 0b101, 0b101, 0b101, 0b111 },
        'V' => .{ 0b101, 0b101, 0b101, 0b101, 0b010 },
        'W' => .{ 0b101, 0b101, 0b111, 0b111, 0b101 },
        'X' => .{ 0b101, 0b101, 0b010, 0b101, 0b101 },
        'Y' => .{ 0b101, 0b101, 0b010, 0b010, 0b010 },
        'Z' => .{ 0b111, 0b001, 0b010, 0b100, 0b111 },
        '/' => .{ 0b001, 0b001, 0b010, 0b100, 0b100 },
        '(' => .{ 0b001, 0b010, 0b010, 0b010, 0b001 },
        ')' => .{ 0b100, 0b010, 0b010, 0b010, 0b100 },
        ',' => .{ 0b000, 0b000, 0b000, 0b010, 0b100 },
        '.' => .{ 0b000, 0b000, 0b000, 0b000, 0b010 },
        ' ' => .{ 0b000, 0b000, 0b000, 0b000, 0b000 },
        '-' => .{ 0b000, 0b000, 0b111, 0b000, 0b000 },
        else => .{ 0b111, 0b101, 0b111, 0b101, 0b111 },
    };
}

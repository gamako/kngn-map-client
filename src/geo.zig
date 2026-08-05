//! Web Mercator helpers for OSM-style tiles.
//! Display space: one tile is TILE_PX screen pixels (half of the native 256).

const std = @import("std");
const tiles = @import("tiles.zig");

/// Shin-Sapporo Station (approx), WGS84.
pub const SHIN_SAPPORO_LON: f64 = 141.4731;
pub const SHIN_SAPPORO_LAT: f64 = 43.0387;
pub const DEFAULT_ZOOM: i32 = 14;
pub const MIN_ZOOM: i32 = 2;
pub const MAX_ZOOM: i32 = 18;

pub const LonLat = struct { lon: f64, lat: f64 };

/// Continuous world position in display pixels at integer zoom `z`
/// (tile (0,0) top-left is origin; +x east, +y south).
pub const WorldPx = struct { x: f64, y: f64 };

pub fn clampZoom(z: i32) i32 {
    return @max(MIN_ZOOM, @min(MAX_ZOOM, z));
}

pub fn lonLatToWorld(lon: f64, lat: f64, z: i32) WorldPx {
    const n = @as(f64, @floatFromInt(@as(u64, 1) << @intCast(z)));
    const tile_x = (lon + 180.0) / 360.0 * n;
    const lat_rad = lat * std.math.pi / 180.0;
    const tile_y = (1.0 - @log(@tan(lat_rad) + (1.0 / @cos(lat_rad))) / std.math.pi) / 2.0 * n;
    const tp: f64 = @floatFromInt(tiles.TILE_PX);
    return .{ .x = tile_x * tp, .y = tile_y * tp };
}

pub fn worldToLonLat(w: WorldPx, z: i32) LonLat {
    const n = @as(f64, @floatFromInt(@as(u64, 1) << @intCast(z)));
    const tp: f64 = @floatFromInt(tiles.TILE_PX);
    const tile_x = w.x / tp;
    const tile_y = w.y / tp;
    const lon = tile_x / n * 360.0 - 180.0;
    const n1 = std.math.pi - 2.0 * std.math.pi * tile_y / n;
    const lat = 180.0 / std.math.pi * std.math.atan(0.5 * (@exp(n1) - @exp(-n1)));
    return .{ .lon = lon, .lat = lat };
}

pub fn tileIndexAt(w: WorldPx, z: i32) tiles.TileId {
    const tp: f64 = @floatFromInt(tiles.TILE_PX);
    const max_t: i32 = @intCast((@as(u32, 1) << @intCast(z)) - 1);
    var tx: i32 = @as(i32, @intFromFloat(@floor(w.x / tp)));
    var ty: i32 = @as(i32, @intFromFloat(@floor(w.y / tp)));
    tx = @max(0, @min(max_t, tx));
    ty = @max(0, @min(max_t, ty));
    return .{ .z = z, .x = tx, .y = ty };
}

/// Rescale a world point when zoom changes by an integer delta (z_new - z_old).
pub fn rescaleWorld(w: WorldPx, z_old: i32, z_new: i32) WorldPx {
    if (z_old == z_new) return w;
    const scale = std.math.pow(f64, 2.0, @floatFromInt(z_new - z_old));
    return .{ .x = w.x * scale, .y = w.y * scale };
}

test "shin-sapporo at z14 is over Sapporo tiles" {
    const w = lonLatToWorld(SHIN_SAPPORO_LON, SHIN_SAPPORO_LAT, 14);
    const id = tileIndexAt(w, 14);
    // Rough sanity: Sapporo is in the eastern hemisphere, mid-latitudes.
    try std.testing.expect(id.x > 14000 and id.x < 15000);
    try std.testing.expect(id.y > 5000 and id.y < 7000);
}

//! Web Mercator helpers for OSM-style tiles.
//! Display space: one tile is TILE_PX screen pixels at its native integer zoom.
//! Camera zoom may be fractional; world size scales as 2^zoom.

const std = @import("std");
const tiles = @import("tiles.zig");

/// Shin-Sapporo Station (approx), WGS84.
pub const SHIN_SAPPORO_LON: f64 = 141.4731;
pub const SHIN_SAPPORO_LAT: f64 = 43.0387;
pub const DEFAULT_ZOOM: f64 = 14;
pub const MIN_ZOOM: f64 = 2;
pub const MAX_ZOOM: f64 = 18;

pub const LonLat = struct { lon: f64, lat: f64 };

/// Continuous world position in display pixels at camera zoom `z`
/// (tile (0,0) top-left is origin; +x east, +y south).
pub const WorldPx = struct { x: f64, y: f64 };

pub fn clampZoom(z: f64) f64 {
    return @max(MIN_ZOOM, @min(MAX_ZOOM, z));
}

pub fn clampZoomInt(z: i32) i32 {
    return @max(@as(i32, @intFromFloat(MIN_ZOOM)), @min(@as(i32, @intFromFloat(MAX_ZOOM)), z));
}

/// Number of tiles along one axis at integer zoom `z`.
pub fn tileCount(z: i32) i32 {
    const zi = clampZoomInt(z);
    return @as(i32, @intCast(@as(u32, 1) << @intCast(zi)));
}

pub fn lonLatToWorld(lon: f64, lat: f64, z: f64) WorldPx {
    const n = std.math.pow(f64, 2.0, z);
    const tile_x = (lon + 180.0) / 360.0 * n;
    const lat_rad = lat * std.math.pi / 180.0;
    const tile_y = (1.0 - @log(@tan(lat_rad) + (1.0 / @cos(lat_rad))) / std.math.pi) / 2.0 * n;
    const tp: f64 = @floatFromInt(tiles.TILE_PX);
    return .{ .x = tile_x * tp, .y = tile_y * tp };
}

pub fn worldToLonLat(w: WorldPx, z: f64) LonLat {
    const n = std.math.pow(f64, 2.0, z);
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
    const max_t = tileCount(z) - 1;
    var tx: i32 = @as(i32, @intFromFloat(@floor(w.x / tp)));
    var ty: i32 = @as(i32, @intFromFloat(@floor(w.y / tp)));
    tx = @max(0, @min(max_t, tx));
    ty = @max(0, @min(max_t, ty));
    return .{ .z = z, .x = tx, .y = ty };
}

/// Rescale a world point when camera zoom changes (supports fractional delta).
pub fn rescaleWorld(w: WorldPx, z_old: f64, z_new: f64) WorldPx {
    if (z_old == z_new) return w;
    const scale = std.math.pow(f64, 2.0, z_new - z_old);
    return .{ .x = w.x * scale, .y = w.y * scale };
}

/// Convert a camera-zoom world point into integer-zoom `z` tile space.
pub fn worldAtZoom(w: WorldPx, z_cam: f64, z_tile: i32) WorldPx {
    return rescaleWorld(w, z_cam, @floatFromInt(z_tile));
}

test "shin-sapporo at z14 is over Sapporo tiles" {
    const w = lonLatToWorld(SHIN_SAPPORO_LON, SHIN_SAPPORO_LAT, 14);
    const id = tileIndexAt(w, 14);
    try std.testing.expect(id.x > 14000 and id.x < 15000);
    try std.testing.expect(id.y > 5000 and id.y < 7000);
}

test "fractional rescale doubles across +1 zoom" {
    const w = WorldPx{ .x = 100, .y = 50 };
    const s = rescaleWorld(w, 14.0, 15.0);
    try std.testing.expect(@abs(s.x - 200.0) < 1e-9);
    try std.testing.expect(@abs(s.y - 100.0) < 1e-9);
}

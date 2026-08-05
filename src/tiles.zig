//! Continuous camera over a serial FIFO tile cache.
//!
//! Hot path: per frame — stretch-blit visible ready tiles (any retained z),
//! spinners for demand-z missing tiles, no allocation. Network/decode stay on
//! the fetch worker.
//!
//! Camera is (zoom, cam_x, cam_y): top-left of the map viewport in display-world
//! pixels at the (possibly fractional) camera zoom. Mouse drag pans; scroll
//! zooms about the cursor / centre.
//!
//! While zoom is fractional, ready tiles from nearby integer zooms stay on
//! screen (over/under-zoomed). Demand fetches the integer level being waited
//! for; obsolete queue entries are dropped before they hit the network.

const std = @import("std");
const fetch = @import("fetch.zig");
const geo = @import("geo.zig");

pub const TILE_PX: usize = 128;
/// Cache / draw capacity: demand grid at fractional zoom (~80) plus retained underlay.
pub const SLOT_COUNT: usize = 128;
pub const QUEUE_CAP: usize = 64;
pub const MIN_SPINNER_FRAMES: u16 = 5;
pub const ARRIVAL_FRAMES: u16 = 10;
/// How far (in integer zoom) a ready tile may drift from demand before eviction prefers it.
pub const RETAIN_ZOOM_SLACK: i32 = 2;

/// Map viewport size in screen pixels (matches draw.MAP_*).
pub const VIEW_W: i32 = 640;
pub const VIEW_H: i32 = 512;

pub const TileId = struct {
    z: i32 = @as(i32, @intFromFloat(geo.DEFAULT_ZOOM)),
    x: i32 = 0,
    y: i32 = 0,

    pub fn eql(a: TileId, b: TileId) bool {
        return a.z == b.z and a.x == b.x and a.y == b.y;
    }
};

pub const SlotState = enum {
    empty,
    queued,
    inflight,
    arriving,
    ready,
    failed,
};

pub const Slot = struct {
    state: SlotState = .empty,
    id: TileId = .{},
    pixels: [TILE_PX * TILE_PX]u32 = undefined,
    anim: u16 = 0,
};

pub const World = struct {
    /// Continuous camera zoom (Web Mercator). Tile fetches use integer demandZoom().
    zoom: f64 = geo.DEFAULT_ZOOM,
    /// Top-left of the map viewport in display-world pixels at `zoom`.
    cam_x: f64 = 0,
    cam_y: f64 = 0,

    slots: [SLOT_COUNT]Slot = [_]Slot{.{}} ** SLOT_COUNT,
    queue: [QUEUE_CAP]TileId = undefined,
    queue_len: usize = 0,
    inflight_slot: ?usize = null,
    force_fail: bool = false,
    frame_index: u64 = 0,
    backend: ?*fetch.Backend = null,
    fetch_started: bool = false,

    pub fn initCenteredOnShinSapporo(self: *World) void {
        self.* = .{};
        self.zoom = geo.DEFAULT_ZOOM;
        const center = geo.lonLatToWorld(geo.SHIN_SAPPORO_LON, geo.SHIN_SAPPORO_LAT, self.zoom);
        self.cam_x = center.x - @as(f64, @floatFromInt(VIEW_W)) / 2.0;
        self.cam_y = center.y - @as(f64, @floatFromInt(VIEW_H)) / 2.0;
        self.clampCamera();
    }

    pub fn centerLonLat(self: *const World) geo.LonLat {
        return geo.worldToLonLat(.{
            .x = self.cam_x + @as(f64, @floatFromInt(VIEW_W)) / 2.0,
            .y = self.cam_y + @as(f64, @floatFromInt(VIEW_H)) / 2.0,
        }, self.zoom);
    }

    /// Integer zoom whose tiles we currently demand (and show wait spinners for).
    /// At exact integers → that level. Between N and N+1 → N+1 (next detail while overzooming N).
    pub fn demandZoom(self: *const World) i32 {
        const z = geo.clampZoom(self.zoom);
        const flo = @floor(z);
        const base: i32 = @intFromFloat(flo);
        if (z - flo < 1e-9) return geo.clampZoomInt(base);
        return geo.clampZoomInt(base + 1);
    }

    /// Underlay integer zoom used for coverage while waiting on demandZoom (floor).
    pub fn coverZoom(self: *const World) i32 {
        return geo.clampZoomInt(@intFromFloat(@floor(geo.clampZoom(self.zoom))));
    }

    fn maxWorld(self: *const World) f64 {
        const n = std.math.pow(f64, 2.0, self.zoom);
        return n * @as(f64, @floatFromInt(TILE_PX));
    }

    pub fn clampCamera(self: *World) void {
        const max_w = self.maxWorld();
        const vw: f64 = @floatFromInt(VIEW_W);
        const vh: f64 = @floatFromInt(VIEW_H);
        if (max_w <= vw) {
            self.cam_x = (max_w - vw) / 2.0;
        } else {
            self.cam_x = @max(0.0, @min(max_w - vw, self.cam_x));
        }
        if (max_w <= vh) {
            self.cam_y = (max_w - vh) / 2.0;
        } else {
            self.cam_y = @max(0.0, @min(max_w - vh, self.cam_y));
        }
    }

    /// Pan by screen pixels (drag delta: positive dx moves content right → cam decreases).
    pub fn panPixels(self: *World, dx: f64, dy: f64) void {
        self.cam_x -= dx;
        self.cam_y -= dy;
        self.clampCamera();
        self.pruneQueue();
    }

    /// Zoom by `dz` (may be fractional), keeping the world point under pivot stable.
    pub fn zoomBy(self: *World, dz: f64, pivot_sx: f64, pivot_sy: f64) void {
        if (dz == 0) return;
        const old_z = self.zoom;
        const new_z = geo.clampZoom(old_z + dz);
        if (new_z == old_z) return;

        const world_under = geo.WorldPx{
            .x = self.cam_x + pivot_sx,
            .y = self.cam_y + pivot_sy,
        };
        const scaled = geo.rescaleWorld(world_under, old_z, new_z);
        self.zoom = new_z;
        self.cam_x = scaled.x - pivot_sx;
        self.cam_y = scaled.y - pivot_sy;
        self.clampCamera();

        // Keep ready tiles; drop obsolete queued work before it hits the network.
        // Abandon in-flight only when that job is no longer demanded.
        self.pruneQueue();
        self.dropObsoleteQueuedSlots();
        self.maybeAbandonInflight();
    }

    /// True if `id` is currently on-screen (margin 0) at its own integer z, under the camera.
    pub fn isVisibleAt(self: *const World, id: TileId, margin: i32) bool {
        const range = self.neededRangeAt(id.z, margin);
        return id.x >= range.x0 and id.x <= range.x1 and id.y >= range.y0 and id.y <= range.y1;
    }

    /// True if we still want this tile fetched (demand z + on screen).
    pub fn isDemanded(self: *const World, id: TileId) bool {
        if (id.z != self.demandZoom()) return false;
        return self.isVisibleAt(id, 0);
    }

    fn pruneQueue(self: *World) void {
        var i: usize = 0;
        while (i < self.queue_len) {
            if (!self.isDemanded(self.queue[i])) {
                var j = i;
                while (j + 1 < self.queue_len) : (j += 1) self.queue[j] = self.queue[j + 1];
                self.queue_len -= 1;
            } else i += 1;
        }
    }

    fn dropObsoleteQueuedSlots(self: *World) void {
        for (&self.slots) |*s| {
            if (s.state != .queued) continue;
            if (!self.isDemanded(s.id)) {
                s.* = .{};
            }
        }
    }

    fn maybeAbandonInflight(self: *World) void {
        const fi = self.inflight_slot orelse return;
        const s = &self.slots[fi];
        if (s.state != .inflight) return;
        if (self.isDemanded(s.id)) return;
        if (self.backend) |b| b.abandon();
        self.inflight_slot = null;
        self.fetch_started = false;
        s.* = .{};
    }

    pub fn findSlot(self: *const World, id: TileId) ?usize {
        for (self.slots, 0..) |s, i| {
            if (s.state != .empty and TileId.eql(s.id, id)) return i;
        }
        return null;
    }

    fn allocSlot(self: *World) ?usize {
        for (self.slots, 0..) |s, i| {
            if (s.state == .empty) return i;
        }
        const demand = self.demandZoom();
        // Prefer evicting ready/failed tiles far in zoom or outside a wide view.
        if (self.findEvictCandidate(demand, true)) |i| return i;
        if (self.findEvictCandidate(demand, false)) |i| return i;
        // Last resort: any ready/failed that does not cover the viewport.
        for (&self.slots, 0..) |*s, i| {
            if (s.state == .ready or s.state == .failed) {
                if (self.tileCoversViewport(s.id)) continue;
                s.* = .{};
                return i;
            }
        }
        return null;
    }

    fn findEvictCandidate(self: *World, demand: i32, require_far: bool) ?usize {
        for (&self.slots, 0..) |*s, i| {
            if (s.state != .ready and s.state != .failed) continue;
            // Never evict a tile that still covers the viewport (underlay during fractional zoom).
            if (self.tileCoversViewport(s.id)) continue;
            const z_dist = @abs(s.id.z - demand);
            const far_zoom = z_dist > RETAIN_ZOOM_SLACK;
            const offscreen = !self.isVisibleAt(s.id, 2);
            if (require_far) {
                if (far_zoom or (offscreen and z_dist >= 1)) {
                    s.* = .{};
                    return i;
                }
            } else if (offscreen) {
                s.* = .{};
                return i;
            }
        }
        return null;
    }

    /// True when the tile's scaled screen rect intersects the map viewport.
    pub fn tileCoversViewport(self: *const World, id: TileId) bool {
        const r = self.tileScreenRect(id);
        if (r.w <= 0 or r.h <= 0) return false;
        return r.x < @as(f64, @floatFromInt(VIEW_W)) and r.y < @as(f64, @floatFromInt(VIEW_H)) and
            r.x + r.w > 0 and r.y + r.h > 0;
    }

    pub const TileRange = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

    /// Inclusive tile index range at integer `z` covering the viewport + margin.
    pub fn neededRangeAt(self: *const World, z: i32, margin: i32) TileRange {
        const tp: f64 = @floatFromInt(TILE_PX);
        const max_t = geo.tileCount(z) - 1;
        const cam = geo.worldAtZoom(.{ .x = self.cam_x, .y = self.cam_y }, self.zoom, z);
        const cam_br = geo.worldAtZoom(.{
            .x = self.cam_x + @as(f64, @floatFromInt(VIEW_W)) - 1.0,
            .y = self.cam_y + @as(f64, @floatFromInt(VIEW_H)) - 1.0,
        }, self.zoom, z);
        var x0: i32 = @as(i32, @intFromFloat(@floor(cam.x / tp))) - margin;
        var y0: i32 = @as(i32, @intFromFloat(@floor(cam.y / tp))) - margin;
        var x1: i32 = @as(i32, @intFromFloat(@floor(cam_br.x / tp))) + margin;
        var y1: i32 = @as(i32, @intFromFloat(@floor(cam_br.y / tp))) + margin;
        x0 = @max(0, x0);
        y0 = @max(0, y0);
        x1 = @min(max_t, x1);
        y1 = @min(max_t, y1);
        return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
    }

    pub fn neededRange(self: *const World, margin: i32) TileRange {
        return self.neededRangeAt(self.demandZoom(), margin);
    }

    /// Screen position and size of a tile relative to the map viewport origin.
    pub fn tileScreenRect(self: *const World, id: TileId) struct { x: f64, y: f64, w: f64, h: f64 } {
        const scale = std.math.pow(f64, 2.0, self.zoom - @as(f64, @floatFromInt(id.z)));
        const tp: f64 = @floatFromInt(TILE_PX);
        const side = tp * scale;
        return .{
            .x = @as(f64, @floatFromInt(id.x)) * side - self.cam_x,
            .y = @as(f64, @floatFromInt(id.y)) * side - self.cam_y,
            .w = side,
            .h = side,
        };
    }

    /// Back-compat: top-left only (native-size assumption callers should prefer tileScreenRect).
    pub fn tileScreenPos(self: *const World, id: TileId) struct { x: f64, y: f64 } {
        const r = self.tileScreenRect(id);
        return .{ .x = r.x, .y = r.y };
    }

    pub const Counts = struct {
        needed: u32 = 0,
        queued: u32 = 0,
        inflight: u32 = 0,
        ready: u32 = 0,
        failed: u32 = 0,
        arriving: u32 = 0,
    };

    pub fn counts(self: *const World) Counts {
        var out: Counts = .{};
        const range = self.neededRange(0);
        var ty = range.y0;
        while (ty <= range.y1) : (ty += 1) {
            var tx = range.x0;
            while (tx <= range.x1) : (tx += 1) {
                out.needed += 1;
            }
        }
        for (self.slots) |s| {
            switch (s.state) {
                .empty => {},
                .queued => out.queued += 1,
                .inflight => out.inflight += 1,
                .arriving => out.arriving += 1,
                .ready => out.ready += 1,
                .failed => out.failed += 1,
            }
        }
        return out;
    }

    pub fn syncDemand(self: *World) void {
        self.pruneQueue();
        const z = self.demandZoom();
        const range = self.neededRangeAt(z, 0);
        var ty = range.y0;
        while (ty <= range.y1) : (ty += 1) {
            var tx = range.x0;
            while (tx <= range.x1) : (tx += 1) {
                const id: TileId = .{ .z = z, .x = tx, .y = ty };
                if (self.findSlot(id)) |idx| {
                    // Already have it (ready / in progress) — ensure queued ones stay queued.
                    _ = idx;
                    continue;
                }
                const idx = self.allocSlot() orelse continue;
                if (!self.enqueue(id)) {
                    self.slots[idx] = .{};
                    continue;
                }
                self.slots[idx] = .{
                    .state = .queued,
                    .id = id,
                    .anim = 0,
                };
            }
        }
    }

    fn enqueue(self: *World, id: TileId) bool {
        if (self.queueContains(id)) return true;
        if (self.queue_len >= QUEUE_CAP) return false;
        self.queue[self.queue_len] = id;
        self.queue_len += 1;
        return true;
    }

    fn queueContains(self: *const World, id: TileId) bool {
        var i: usize = 0;
        while (i < self.queue_len) : (i += 1) {
            if (TileId.eql(self.queue[i], id)) return true;
        }
        return false;
    }

    /// Pop the next demanded tile; skip obsolete entries without starting a fetch.
    fn dequeueDemanded(self: *World) ?TileId {
        while (self.queue_len > 0) {
            const id = self.queue[0];
            var j: usize = 0;
            while (j + 1 < self.queue_len) : (j += 1) self.queue[j] = self.queue[j + 1];
            self.queue_len -= 1;
            if (self.isDemanded(id)) return id;
            // Obsolete: clear matching queued slot if any.
            if (self.findSlot(id)) |idx| {
                if (self.slots[idx].state == .queued) self.slots[idx] = .{};
            }
        }
        return null;
    }

    pub fn tick(self: *World) void {
        self.frame_index +%= 1;
        self.syncDemand();
        self.driveFetch();
        self.advanceAnims();
    }

    fn driveFetch(self: *World) void {
        if (self.inflight_slot != null) return;
        const id = self.dequeueDemanded() orelse return;
        const idx = self.findSlot(id) orelse return;
        const s = &self.slots[idx];
        if (s.state != .queued) return;
        // Final check at network start.
        if (!self.isDemanded(id)) {
            s.* = .{};
            return;
        }
        s.state = .inflight;
        s.anim = 0;
        self.inflight_slot = idx;
        self.fetch_started = false;
    }

    fn clearInflight(self: *World, i: usize) void {
        if (self.inflight_slot) |fi| {
            if (fi == i) self.inflight_slot = null;
        }
        self.fetch_started = false;
    }

    fn completeInflight(self: *World, s: *Slot, i: usize, ok: bool) void {
        if (self.backend) |b| b.finish();
        s.state = if (ok) .arriving else .failed;
        s.anim = 0;
        self.clearInflight(i);
    }

    fn advanceAnims(self: *World) void {
        for (&self.slots, 0..) |*s, i| {
            switch (s.state) {
                .queued => s.anim +|= 1,
                .inflight => {
                    s.anim +|= 1;
                    // If demand moved away mid-flight, abandon without keeping a failed slot.
                    if (!self.isDemanded(s.id)) {
                        if (self.backend) |b| b.abandon();
                        self.clearInflight(i);
                        s.* = .{};
                        continue;
                    }
                    if (self.force_fail) {
                        if (s.anim >= MIN_SPINNER_FRAMES) {
                            self.force_fail = false;
                            if (self.backend) |b| b.abandon();
                            self.completeInflight(s, i, false);
                        }
                        continue;
                    }
                    if (self.backend) |b| {
                        if (!self.fetch_started) {
                            b.start(s.id) catch {
                                if (s.anim >= MIN_SPINNER_FRAMES) self.completeInflight(s, i, false);
                                continue;
                            };
                            self.fetch_started = true;
                        }
                        if (s.anim < MIN_SPINNER_FRAMES) continue;
                        switch (b.peek()) {
                            .pending => {},
                            .ok => {
                                if (!TileId.eql(b.job_id, s.id)) {
                                    b.abandon();
                                    self.fetch_started = false;
                                    continue;
                                }
                                b.copyPixels(&s.pixels);
                                self.completeInflight(s, i, true);
                            },
                            .err => self.completeInflight(s, i, false),
                        }
                    } else if (s.anim >= MIN_SPINNER_FRAMES) {
                        fillFakeTile(&s.pixels, s.id);
                        self.completeInflight(s, i, true);
                    }
                },
                .arriving => {
                    s.anim +|= 1;
                    if (s.anim >= ARRIVAL_FRAMES) {
                        s.state = .ready;
                        s.anim = 0;
                    }
                },
                .empty, .ready, .failed => {},
            }
        }
    }

    /// Whole-tile nudge (keyboard / harness). Positive dx pans view east.
    /// Uses demand-zoom tile size in screen pixels.
    pub fn panTiles(self: *World, dx: i32, dy: i32) void {
        const scale = std.math.pow(f64, 2.0, self.zoom - @as(f64, @floatFromInt(self.demandZoom())));
        const tp: f64 = @as(f64, @floatFromInt(TILE_PX)) * scale;
        self.panPixels(-@as(f64, @floatFromInt(dx)) * tp, -@as(f64, @floatFromInt(dy)) * tp);
    }
};

pub fn fillFakeTile(pixels: *[TILE_PX * TILE_PX]u32, id: TileId) void {
    const r: u32 = @intCast(@mod(id.x *% 37 + 40, 180) + 40);
    const g: u32 = @intCast(@mod(id.y *% 53 + 50, 180) + 40);
    const b: u32 = @intCast(@mod((id.x +% id.y) *% 17 + 60, 180) + 40);
    const color: u32 = 0xFF000000 | (r << 16) | (g << 8) | b;
    const accent: u32 = 0xFF000000 |
        (((r +% 40) & 0xFF) << 16) |
        (((g +% 40) & 0xFF) << 8) |
        ((b +% 40) & 0xFF);
    for (0..TILE_PX) |py| {
        for (0..TILE_PX) |px| {
            const check = ((px / 16) + (py / 16)) & 1;
            pixels[py * TILE_PX + px] = if (check == 0) color else accent;
        }
    }
}

test "shin-sapporo init centres camera" {
    const w = try std.testing.allocator.create(World);
    defer std.testing.allocator.destroy(w);
    w.initCenteredOnShinSapporo();
    try std.testing.expectEqual(@as(f64, geo.DEFAULT_ZOOM), w.zoom);
    const c = w.centerLonLat();
    try std.testing.expect(@abs(c.lon - geo.SHIN_SAPPORO_LON) < 0.05);
    try std.testing.expect(@abs(c.lat - geo.SHIN_SAPPORO_LAT) < 0.05);
}

test "pan pixels then syncDemand enqueues visible tiles" {
    const w = try std.testing.allocator.create(World);
    defer std.testing.allocator.destroy(w);
    w.initCenteredOnShinSapporo();
    w.syncDemand();
    try std.testing.expect(w.queue_len >= 1);
    const before = w.queue_len;
    w.panPixels(40, 0);
    w.syncDemand();
    try std.testing.expect(w.queue_len >= before or w.counts().ready + w.counts().queued + w.counts().inflight >= 1);
}

test "fractional zoom keeps ready tiles and demands next z" {
    const w = try std.testing.allocator.create(World);
    defer std.testing.allocator.destroy(w);
    w.initCenteredOnShinSapporo();
    w.syncDemand();
    // Simulate a ready tile at z14 covering the centre.
    const cover = w.coverZoom();
    try std.testing.expectEqual(@as(i32, 14), cover);
    const range = w.neededRangeAt(cover, 0);
    const id: TileId = .{ .z = cover, .x = range.x0, .y = range.y0 };
    const idx = w.allocSlot() orelse return error.SkipZigTest;
    fillFakeTile(&w.slots[idx].pixels, id);
    w.slots[idx] = .{ .state = .ready, .id = id, .anim = 0 };

    w.zoomBy(0.3, @as(f64, @floatFromInt(VIEW_W)) / 2.0, @as(f64, @floatFromInt(VIEW_H)) / 2.0);
    try std.testing.expect(w.zoom > 14.0 and w.zoom < 15.0);
    try std.testing.expectEqual(@as(i32, 15), w.demandZoom());
    try std.testing.expectEqual(@as(i32, 14), w.coverZoom());
    // Ready underlay survived.
    try std.testing.expect(w.findSlot(id) != null);
    try std.testing.expect(w.slots[w.findSlot(id).?].state == .ready);

    w.syncDemand();
    try std.testing.expectEqual(@as(i32, 15), w.demandZoom());
    // Underlay must survive even after demand tries to fill many z15 slots.
    try std.testing.expect(w.findSlot(id) != null);
    try std.testing.expect(w.slots[w.findSlot(id).?].state == .ready);
    // Queue should only hold z15 demand tiles.
    var i: usize = 0;
    while (i < w.queue_len) : (i += 1) {
        try std.testing.expectEqual(@as(i32, 15), w.queue[i].z);
    }
}

test "zoom away prunes obsolete queue before fetch" {
    const w = try std.testing.allocator.create(World);
    defer std.testing.allocator.destroy(w);
    w.initCenteredOnShinSapporo();
    w.syncDemand();
    try std.testing.expect(w.queue_len >= 1);
    const old_head = w.queue[0];
    try std.testing.expectEqual(@as(i32, 14), old_head.z);
    w.zoomBy(1.0, 0, 0);
    try std.testing.expectEqual(@as(i32, 15), w.demandZoom());
    // Old z14 queue entries must be gone.
    var i: usize = 0;
    while (i < w.queue_len) : (i += 1) {
        try std.testing.expect(w.queue[i].z != 14);
    }
}

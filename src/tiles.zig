//! Continuous camera over a serial FIFO tile cache.
//!
//! Hot path: per frame — blit visible ready tiles (≤ SLOT_COUNT), spinners for
//! in-flight/queued, no allocation. Network/decode stay on the fetch worker.
//!
//! Camera is (zoom, cam_x, cam_y): top-left of the map viewport in display-world
//! pixels. Mouse drag pans; scroll zooms about the cursor / centre.

const std = @import("std");
const fetch = @import("fetch.zig");
const geo = @import("geo.zig");

pub const TILE_PX: usize = 128;
/// Cache / draw capacity: map viewport (~5×4) plus one-tile margin while dragging.
pub const SLOT_COUNT: usize = 48;
pub const QUEUE_CAP: usize = 48;
pub const MIN_SPINNER_FRAMES: u16 = 20;
pub const ARRIVAL_FRAMES: u16 = 15;

/// Map viewport size in screen pixels (matches draw.MAP_*).
pub const VIEW_W: i32 = 640;
pub const VIEW_H: i32 = 512;

pub const TileId = struct {
    z: i32 = geo.DEFAULT_ZOOM,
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
    zoom: i32 = geo.DEFAULT_ZOOM,
    /// Top-left of the map viewport in display-world pixels.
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

    pub fn initCenteredOnShinSapporo() World {
        var w: World = .{};
        w.zoom = geo.DEFAULT_ZOOM;
        const center = geo.lonLatToWorld(geo.SHIN_SAPPORO_LON, geo.SHIN_SAPPORO_LAT, w.zoom);
        w.cam_x = center.x - @as(f64, @floatFromInt(VIEW_W)) / 2.0;
        w.cam_y = center.y - @as(f64, @floatFromInt(VIEW_H)) / 2.0;
        w.clampCamera();
        return w;
    }

    pub fn centerLonLat(self: *const World) geo.LonLat {
        return geo.worldToLonLat(.{
            .x = self.cam_x + @as(f64, @floatFromInt(VIEW_W)) / 2.0,
            .y = self.cam_y + @as(f64, @floatFromInt(VIEW_H)) / 2.0,
        }, self.zoom);
    }

    fn maxWorld(self: *const World) f64 {
        const n: f64 = @floatFromInt(@as(u64, 1) << @intCast(self.zoom));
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
        // Drop slots that no longer match zoom (always) or drifted far — syncDemand cleans.
        self.invalidateWrongZoom();
    }

    /// Zoom by `dz` steps, keeping the world point under `pivot_sx/sy` (map-local) stable.
    pub fn zoomBy(self: *World, dz: i32, pivot_sx: f64, pivot_sy: f64) void {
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

        // Zoom change invalidates every cached tile id.
        if (self.backend) |b| b.abandon();
        self.fetch_started = false;
        self.inflight_slot = null;
        self.queue_len = 0;
        for (&self.slots) |*s| s.* = .{};
    }

    fn invalidateWrongZoom(self: *World) void {
        var i: usize = 0;
        while (i < self.queue_len) {
            if (self.queue[i].z != self.zoom) {
                var j = i;
                while (j + 1 < self.queue_len) : (j += 1) self.queue[j] = self.queue[j + 1];
                self.queue_len -= 1;
            } else i += 1;
        }
        for (&self.slots, 0..) |*s, si| {
            if (s.state != .empty and s.id.z != self.zoom) {
                if (self.inflight_slot) |fi| {
                    if (fi == si) {
                        if (self.backend) |b| b.abandon();
                        self.inflight_slot = null;
                        self.fetch_started = false;
                    }
                }
                s.* = .{};
            }
        }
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
        // Evict a ready/failed tile outside the visible+margin region.
        const range = self.neededRange(1);
        for (&self.slots, 0..) |*s, i| {
            if (s.state != .ready and s.state != .failed) continue;
            if (s.id.x < range.x0 or s.id.x > range.x1 or s.id.y < range.y0 or s.id.y > range.y1) {
                s.* = .{};
                return i;
            }
        }
        // Last resort: evict any ready.
        for (&self.slots, 0..) |*s, i| {
            if (s.state == .ready or s.state == .failed) {
                s.* = .{};
                return i;
            }
        }
        return null;
    }

    pub const TileRange = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

    /// Inclusive tile index range covering the viewport expanded by `margin` tiles.
    pub fn neededRange(self: *const World, margin: i32) TileRange {
        const tp: f64 = @floatFromInt(TILE_PX);
        const max_t: i32 = @intCast((@as(u32, 1) << @intCast(self.zoom)) - 1);
        var x0: i32 = @as(i32, @intFromFloat(@floor(self.cam_x / tp))) - margin;
        var y0: i32 = @as(i32, @intFromFloat(@floor(self.cam_y / tp))) - margin;
        var x1: i32 = @as(i32, @intFromFloat(@floor((self.cam_x + @as(f64, @floatFromInt(VIEW_W)) - 1.0) / tp))) + margin;
        var y1: i32 = @as(i32, @intFromFloat(@floor((self.cam_y + @as(f64, @floatFromInt(VIEW_H)) - 1.0) / tp))) + margin;
        x0 = @max(0, x0);
        y0 = @max(0, y0);
        x1 = @min(max_t, x1);
        y1 = @min(max_t, y1);
        return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
    }

    /// Screen position of a tile's top-left relative to the map viewport origin.
    pub fn tileScreenPos(self: *const World, id: TileId) struct { x: f64, y: f64 } {
        const tp: f64 = @floatFromInt(TILE_PX);
        return .{
            .x = @as(f64, @floatFromInt(id.x)) * tp - self.cam_x,
            .y = @as(f64, @floatFromInt(id.y)) * tp - self.cam_y,
        };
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
        const range = self.neededRange(0); // fetch only what's on screen
        var ty = range.y0;
        while (ty <= range.y1) : (ty += 1) {
            var tx = range.x0;
            while (tx <= range.x1) : (tx += 1) {
                const id: TileId = .{ .z = self.zoom, .x = tx, .y = ty };
                if (self.findSlot(id)) |_| continue;
                const idx = self.allocSlot() orelse continue;
                if (!self.enqueue(id)) continue;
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

    fn dequeue(self: *World) ?TileId {
        if (self.queue_len == 0) return null;
        const id = self.queue[0];
        var j: usize = 0;
        while (j + 1 < self.queue_len) : (j += 1) self.queue[j] = self.queue[j + 1];
        self.queue_len -= 1;
        return id;
    }

    pub fn tick(self: *World) void {
        self.frame_index +%= 1;
        self.syncDemand();
        self.driveFetch();
        self.advanceAnims();
    }

    fn driveFetch(self: *World) void {
        if (self.inflight_slot != null) return;
        const id = self.dequeue() orelse return;
        const idx = self.findSlot(id) orelse return;
        const s = &self.slots[idx];
        if (s.state != .queued) return;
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
    pub fn panTiles(self: *World, dx: i32, dy: i32) void {
        const tp: f64 = @floatFromInt(TILE_PX);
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
    const w = World.initCenteredOnShinSapporo();
    try std.testing.expectEqual(@as(i32, geo.DEFAULT_ZOOM), w.zoom);
    const c = w.centerLonLat();
    try std.testing.expect(@abs(c.lon - geo.SHIN_SAPPORO_LON) < 0.05);
    try std.testing.expect(@abs(c.lat - geo.SHIN_SAPPORO_LAT) < 0.05);
}

test "pan pixels then syncDemand enqueues visible tiles" {
    var w = World.initCenteredOnShinSapporo();
    w.syncDemand();
    try std.testing.expect(w.queue_len >= 1);
    const before = w.queue_len;
    w.panPixels(40, 0);
    w.syncDemand();
    try std.testing.expect(w.queue_len >= before or w.counts().ready + w.counts().queued + w.counts().inflight >= 1);
}

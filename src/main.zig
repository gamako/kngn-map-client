//! Tile-fetch visualiser — real OSM tiles, serial FIFO, smooth pan/zoom.
//!
//! Hot path: per frame clipped tile blits + HUD. Network/PNG on a worker.
//! Initial view: Shin-Sapporo Station at zoom 14.

const std = @import("std");
const kit = @import("kit");
const platform = kit.platform;
const app_runtime = kit.app_runtime;
const tiles = @import("tiles.zig");
const draw = @import("draw.zig");
const fetch = @import("fetch.zig");

const App = struct {
    pub const window = .{
        .w = draw.WIN_W,
        .h = draw.WIN_H,
        .title = "tile fetch visualiser",
    };

    gpa: std.mem.Allocator,
    io: std.Io,
    backend: fetch.Backend,
    world: tiles.World,
    running: bool = true,
    dragging: bool = false,
    last_mx: i32 = 0,
    last_my: i32 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) !*App {
        const app = try gpa.create(App);
        errdefer gpa.destroy(app);
        const cfg = fetch.configFromEnv();
        // Initialise fields in place — World is multi-MB (tile pixel slots).
        app.gpa = gpa;
        app.io = io;
        app.backend = fetch.Backend.init(gpa, io, cfg);
        app.world = .{};
        app.running = true;
        app.dragging = false;
        app.last_mx = 0;
        app.last_my = 0;
        app.world.initCenteredOnShinSapporo();
        app.world.backend = &app.backend;
        app.world.syncDemand();
        registerHarness(app);
        return app;
    }

    pub fn deinit(self: *App) void {
        self.backend.deinit();
        self.gpa.destroy(self);
    }

    fn inMap(mx: i32, my: i32) bool {
        return mx >= draw.MAP_X and mx < draw.MAP_X + draw.MAP_W and
            my >= draw.MAP_Y and my < draw.MAP_Y + draw.MAP_H;
    }

    pub fn frame(self: *App, win: *platform.Window, now: f64) !bool {
        _ = now;
        while (win.nextEvent()) |ev| {
            switch (ev) {
                .quit => self.running = false,
                .key_down => |k| switch (k.key) {
                    .ESCAPE => self.running = false,
                    .LEFT => self.world.panTiles(-1, 0),
                    .RIGHT => self.world.panTiles(1, 0),
                    .UP => self.world.panTiles(0, -1),
                    .DOWN => self.world.panTiles(0, 1),
                    .KP_ADD => self.zoomAtCenter(1.0),
                    .KP_SUBTRACT => self.zoomAtCenter(-1.0),
                    else => {},
                },
                .mouse_down => |m| {
                    if (m.button == .left and inMap(m.x, m.y)) {
                        self.dragging = true;
                        self.last_mx = m.x;
                        self.last_my = m.y;
                    }
                },
                .mouse_up => |m| {
                    if (m.button == .left) self.dragging = false;
                },
                .mouse_move => |m| {
                    if (self.dragging) {
                        const dx = m.x - self.last_mx;
                        const dy = m.y - self.last_my;
                        self.last_mx = m.x;
                        self.last_my = m.y;
                        self.world.panPixels(@floatFromInt(dx), @floatFromInt(dy));
                    }
                },
                .mouse_scroll => |s| {
                    // Fractional zoom: one notch ≈ 1/4 level so tiles stretch between integer z.
                    const step: f64 = 0.25;
                    const dz: f64 = if (s.dy > 0) step else if (s.dy < 0) -step else 0;
                    if (dz != 0) {
                        const mx = s.x;
                        const my = s.y;
                        if (inMap(mx, my)) {
                            const pivot_sx = @as(f64, @floatFromInt(mx - draw.MAP_X));
                            const pivot_sy = @as(f64, @floatFromInt(my - draw.MAP_Y));
                            self.world.zoomBy(dz, pivot_sx, pivot_sy);
                        } else {
                            self.zoomAtCenter(dz);
                        }
                    }
                },
                else => {},
            }
        }

        self.world.tick();

        if (win.lockFramebuffer()) |fb| {
            defer fb.unlock();
            draw.draw(fb.pixels, fb.width, fb.height, &self.world, self.world.frame_index);
            win.present();
        }

        return self.running;
    }

    fn zoomAtCenter(self: *App, dz: f64) void {
        self.world.zoomBy(dz, @as(f64, @floatFromInt(draw.MAP_W)) / 2.0, @as(f64, @floatFromInt(draw.MAP_H)) / 2.0);
    }
};

fn registerHarness(app: *App) void {
    platform.registerProbe(.{
        .name = "tiles",
        .ctx = app,
        .ext = "txt",
        .digest = digestTiles,
        .desc = "tile queue and camera",
    });
    platform.registerAction(.{
        .name = "pan",
        .ctx = app,
        .args = &.{
            .{ .name = "dx", .kind = "int" },
            .{ .name = "dy", .kind = "int" },
        },
        .network_policy = .local_only,
        .run = runPan,
        .desc = "pan by whole tiles (dx, dy)",
    });
    platform.registerAction(.{
        .name = "pan_px",
        .ctx = app,
        .args = &.{
            .{ .name = "dx", .kind = "int" },
            .{ .name = "dy", .kind = "int" },
        },
        .network_policy = .local_only,
        .run = runPanPx,
        .desc = "pan by screen pixels (dx, dy)",
    });
    platform.registerAction(.{
        .name = "zoom",
        .ctx = app,
        .args = &.{.{ .name = "dz", .kind = "float" }},
        .network_policy = .local_only,
        .run = runZoom,
        .desc = "zoom by dz (float) about map centre",
    });
    platform.registerAction(.{
        .name = "fault",
        .ctx = app,
        .args = &.{},
        .network_policy = .local_only,
        .run = runFault,
        .desc = "force the next in-flight fetch to fail",
    });
}

fn digestTiles(ctx: *anyopaque, buf: []u8) []const u8 {
    const app: *App = @ptrCast(@alignCast(ctx));
    const c = app.world.counts();
    const ll = app.world.centerLonLat();
    var qbuf: [256]u8 = undefined;
    var qlen: usize = 0;
    var i: usize = 0;
    while (i < app.world.queue_len) : (i += 1) {
        const id = app.world.queue[i];
        const piece = std.fmt.bufPrint(qbuf[qlen..], "{s}{d}/{d}/{d}", .{
            if (qlen == 0) "" else ",",
            id.z,
            id.x,
            id.y,
        }) catch break;
        qlen += piece.len;
        if (qlen >= qbuf.len) break;
    }
    const mode: []const u8 = switch (app.backend.config.mode) {
        .fake => "fake",
        .https => "https",
    };
    return std.fmt.bufPrint(buf, "needed={d} queued={d} inflight={d} arriving={d} ready={d} failed={d} zoom={d:.2} demand={d} lon={d:.4} lat={d:.4} mode={s} offline={d} queue={s}", .{
        c.needed,
        c.queued,
        c.inflight,
        c.arriving,
        c.ready,
        c.failed,
        app.world.zoom,
        app.world.demandZoom(),
        ll.lon,
        ll.lat,
        mode,
        @as(u8, if (app.backend.config.offline) 1 else 0),
        qbuf[0..qlen],
    }) catch buf[0..0];
}

fn runPan(ctx: *anyopaque, args: []const u8, buf: []u8) ![]const u8 {
    const app: *App = @ptrCast(@alignCast(ctx));
    var it = std.mem.tokenizeScalar(u8, std.mem.trim(u8, args, " \t\r\n"), ' ');
    const dx_s = it.next() orelse return error.InvalidArgument;
    const dy_s = it.next() orelse return error.InvalidArgument;
    const dx = std.fmt.parseInt(i32, dx_s, 10) catch return error.InvalidArgument;
    const dy = std.fmt.parseInt(i32, dy_s, 10) catch return error.InvalidArgument;
    app.world.panTiles(dx, dy);
    return std.fmt.bufPrint(buf, "ok zoom={d:.2}", .{app.world.zoom}) catch error.BufferTooSmall;
}

fn runPanPx(ctx: *anyopaque, args: []const u8, buf: []u8) ![]const u8 {
    const app: *App = @ptrCast(@alignCast(ctx));
    var it = std.mem.tokenizeScalar(u8, std.mem.trim(u8, args, " \t\r\n"), ' ');
    const dx_s = it.next() orelse return error.InvalidArgument;
    const dy_s = it.next() orelse return error.InvalidArgument;
    const dx = std.fmt.parseInt(i32, dx_s, 10) catch return error.InvalidArgument;
    const dy = std.fmt.parseInt(i32, dy_s, 10) catch return error.InvalidArgument;
    app.world.panPixels(@floatFromInt(dx), @floatFromInt(dy));
    return std.fmt.bufPrint(buf, "ok", .{}) catch error.BufferTooSmall;
}

fn runZoom(ctx: *anyopaque, args: []const u8, buf: []u8) ![]const u8 {
    const app: *App = @ptrCast(@alignCast(ctx));
    const dz_s = std.mem.trim(u8, args, " \t\r\n");
    const dz = std.fmt.parseFloat(f64, dz_s) catch return error.InvalidArgument;
    app.zoomAtCenter(dz);
    return std.fmt.bufPrint(buf, "ok zoom={d:.2}", .{app.world.zoom}) catch error.BufferTooSmall;
}

fn runFault(ctx: *anyopaque, args: []const u8, buf: []u8) ![]const u8 {
    _ = args;
    const app: *App = @ptrCast(@alignCast(ctx));
    app.world.force_fail = true;
    return std.fmt.bufPrint(buf, "ok fault armed", .{}) catch error.BufferTooSmall;
}

const Rt = app_runtime.Runtime(App);

pub fn enableWasmRuntime() void {
    Rt.enableWasmExports();
}

pub fn main(init: std.process.Init) !void {
    try Rt.runNative(init);
}

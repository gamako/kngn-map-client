//! Serial tile fetch backend: cache → HTTPS → PNG decode → 128×128 pixels.
//!
//! Network and decode run on a worker thread. The frame loop only polls an
//! atomic result. One job at a time (matches the visualiser's FIFO discipline).

const std = @import("std");
const tiles = @import("tiles.zig");
const png_tile = @import("png_tile.zig");

pub const Mode = enum { fake, https };

pub const USER_AGENT = "kngn-map-client/0.1 (tile-fetch visualiser; https://github.com/gamako/kngn)";
/// OpenStreetMap raster tiles. Attribution required: © OpenStreetMap contributors.
pub const TILE_URL_FMT = "https://tile.openstreetmap.org/{d}/{d}/{d}.png";
pub const ATTRIBUTION = "© OpenStreetMap contributors";

pub const Config = struct {
    mode: Mode = .https,
    cache_dir: []const u8 = ".tile-cache",
    offline: bool = false,
};

const JobState = enum(u8) {
    idle,
    running,
    ok,
    err,
};

pub const Poll = enum { pending, ok, err };

pub const Backend = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    config: Config,

    job_state: std.atomic.Value(JobState) = .init(.idle),
    job_id: tiles.TileId = .{},
    job_pixels: [tiles.TILE_PX * tiles.TILE_PX]u32 = undefined,
    worker: ?std.Thread = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config) Backend {
        return .{
            .gpa = gpa,
            .io = io,
            .config = config,
        };
    }

    pub fn deinit(self: *Backend) void {
        self.abandon();
        self.* = undefined;
    }

    pub fn abandon(self: *Backend) void {
        if (self.worker) |t| {
            t.join();
            self.worker = null;
        }
        self.job_state.store(.idle, .release);
    }

    pub fn start(self: *Backend, id: tiles.TileId) !void {
        self.abandon();
        self.job_id = id;
        self.job_state.store(.running, .release);
        self.worker = try std.Thread.spawn(.{}, workerMain, .{self});
    }

    pub fn peek(self: *Backend) Poll {
        return switch (self.job_state.load(.acquire)) {
            .idle, .running => .pending,
            .ok => .ok,
            .err => .err,
        };
    }

    pub fn copyPixels(self: *const Backend, dst: *[tiles.TILE_PX * tiles.TILE_PX]u32) void {
        @memcpy(dst, &self.job_pixels);
    }

    pub fn finish(self: *Backend) void {
        if (self.worker) |t| {
            t.join();
            self.worker = null;
        }
        self.job_state.store(.idle, .release);
    }

    fn workerMain(self: *Backend) void {
        const ok = self.runJob() catch false;
        self.job_state.store(if (ok) .ok else .err, .release);
    }

    fn runJob(self: *Backend) !bool {
        const id = self.job_id;
        switch (self.config.mode) {
            .fake => {
                tiles.fillFakeTile(&self.job_pixels, id);
                return true;
            },
            .https => {
                const png_bytes = try self.loadOrFetchPng(id);
                defer self.gpa.free(png_bytes);
                var img = try png_tile.decode(self.gpa, png_bytes);
                defer img.deinit(self.gpa);
                png_tile.downscaleTo(
                    self.job_pixels[0..],
                    @intCast(tiles.TILE_PX),
                    @intCast(tiles.TILE_PX),
                    img.pixels,
                    img.width,
                    img.height,
                );
                return true;
            },
        }
    }

    fn loadOrFetchPng(self: *Backend, id: tiles.TileId) ![]u8 {
        if (try self.readCache(id)) |hit| return hit;
        if (self.config.offline) return error.CacheMissOffline;
        const body = try self.httpGet(id);
        errdefer self.gpa.free(body);
        self.writeCache(id, body) catch {};
        return body;
    }

    fn cachePath(self: *Backend, id: tiles.TileId, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{d}/{d}/{d}.png", .{
            self.config.cache_dir,
            id.z,
            id.x,
            id.y,
        });
    }

    fn readCache(self: *Backend, id: tiles.TileId) !?[]u8 {
        var path_buf: [512]u8 = undefined;
        const path = self.cachePath(id, &path_buf) catch return null;
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(2 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return bytes;
    }

    fn writeCache(self: *Backend, id: tiles.TileId, bytes: []const u8) !void {
        var dir_buf: [512]u8 = undefined;
        const dir_path = try std.fmt.bufPrint(&dir_buf, "{s}/{d}/{d}", .{
            self.config.cache_dir,
            id.z,
            id.x,
        });
        try std.Io.Dir.cwd().createDirPath(self.io, dir_path);
        var path_buf: [512]u8 = undefined;
        const path = try self.cachePath(id, &path_buf);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = bytes });
    }

    fn httpGet(self: *Backend, id: tiles.TileId) ![]u8 {
        var threaded = std.Io.Threaded.init(self.gpa, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var client: std.http.Client = .{ .allocator = self.gpa, .io = io };
        defer client.deinit();

        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, TILE_URL_FMT, .{ id.z, id.x, id.y });

        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();

        const result = try client.fetch(.{
            .location = .{ .url = url },
            .response_writer = &aw.writer,
            .headers = .{
                .user_agent = .{ .override = USER_AGENT },
            },
            .extra_headers = &.{
                .{ .name = "Accept", .value = "image/png" },
            },
        });
        if (result.status != .ok) return error.HttpStatusNotOk;
        const written = aw.written();
        if (written.len < 8) return error.EmptyBody;
        return try self.gpa.dupe(u8, written);
    }
};

pub fn configFromEnv() Config {
    var cfg: Config = .{};
    if (std.c.getenv("MAP_CLIENT_MODE")) |z| {
        const m = std.mem.span(z);
        if (std.mem.eql(u8, m, "fake")) cfg.mode = .fake;
        if (std.mem.eql(u8, m, "https")) cfg.mode = .https;
    }
    if (std.c.getenv("MAP_CLIENT_CACHE")) |z| {
        cfg.cache_dir = std.mem.span(z);
    }
    if (std.c.getenv("MAP_CLIENT_OFFLINE")) |z| {
        const o = std.mem.span(z);
        cfg.offline = std.mem.eql(u8, o, "1") or std.mem.eql(u8, o, "true");
    }
    return cfg;
}

const std = @import("std");
const sphtud = @import("sphtud");
const sys = sphtud.io.system;

dir: c_int,
spawner: *sphtud.io.tls.Spawner,
timer: *sphtud.io.TimerService,
wikipedia_rate_limiter: *sphtud.util.RateLimiter,
unlimited_rate_limiter: sphtud.util.RateLimiter,

const ImageCache = @This();

const user_agent = @import("user_agent.zig").user_agent;

// Thumbnails/posters served by TVMaze and Wikipedia's "preferred" rendition
// are typically well under 500 KiB; 2 MiB covers oversized poster art
// without being wasteful.
const fetch_response_buf_size = 2 * 1024 * 1024;

pub fn init(
    dir: c_int,
    spawner: *sphtud.io.tls.Spawner,
    timer: *sphtud.io.TimerService,
    wikipedia_rate_limiter: *sphtud.util.RateLimiter,
) ImageCache {
    return .{
        .dir = dir,
        .spawner = spawner,
        .timer = timer,
        .wikipedia_rate_limiter = wikipedia_rate_limiter,
        .unlimited_rate_limiter = .init(std.math.maxInt(u32), .fromSeconds(1), 1),
    };
}

pub const Get = struct {
    response_buf: [fetch_response_buf_size]u8 = undefined,
    state: union(enum) {
        fetching: struct {
            cache_dir: c_int,
            url: []const u8,
            fetcher: sphtud.io.LimitedHttpTls,
            service_id: usize,
        },
        finished: []const u8,
    },

    pub fn initPinned(self: *Get, image_cache: *ImageCache, url: []const u8, service_id: usize) !void {
        var name_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const filename = try encodeUrl(&name_buf, url);

        const file_fd = sphtud.io.openat(image_cache.dir, filename, .{}, 0) catch {
            self.state = .{
                .fetching = .{
                    .cache_dir = image_cache.dir,
                    .url = url,
                    .fetcher = undefined,
                    .service_id = service_id,
                },
            };
            const rate_limiter = if (std.mem.indexOf(u8, url, "wikipedia") != null) image_cache.wikipedia_rate_limiter else &image_cache.unlimited_rate_limiter;
            try self.state.fetching.fetcher.initPinned(&self.response_buf, try .parse(url), .{
                .user_agent = user_agent,
            }, image_cache.spawner, image_cache.timer, rate_limiter, service_id);
            return;
        };
        defer sphtud.io.close(file_fd);

        const content_len = try sphtud.io.lseek(file_fd, 0, std.os.linux.SEEK.END);
        _ = try sphtud.io.lseek(file_fd, 0, std.os.linux.SEEK.SET);

        if (content_len > self.response_buf.len) return error.CachedImageTooLarge;

        var file_reader = sphtud.io.Reader.init(file_fd, &.{});
        const content = self.response_buf[0..content_len];
        try file_reader.interface.readSliceAll(content);

        self.state = .{ .finished = content };
    }

    pub fn cancel(self: *Get) void {
        switch (self.state) {
            .fetching => |*f| f.fetcher.deinit(),
            .finished => {},
        }
    }

    pub fn poll(self: *Get, loop: *sphtud.io.Loop) !?[]const u8 {
        switch (self.state) {
            .fetching => |*params| {
                const data = try params.fetcher.poll(loop, params.service_id) orelse return null;

                writeToCache(params.cache_dir, params.url, data) catch {};

                params.fetcher.deinit();

                self.state = .{ .finished = data };
                return data;
            },
            .finished => |res| return res,
        }
    }
};

fn writeToCache(dir: c_int, url: []const u8, data: []const u8) !void {
    var name_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const filename = try encodeUrl(&name_buf, url);

    const file_fd = try sphtud.io.openat(
        dir,
        filename,
        .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true },
        0o664,
    );
    defer sphtud.io.close(file_fd);

    try sphtud.io.writeAll(data, file_fd);
}

fn encodeUrl(buf: []u8, url: []const u8) ![:0]const u8 {
    const hex = "0123456789ABCDEF";
    var i: usize = 0;
    for (url) |ch| {
        switch (ch) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', '~' => {
                if (i + 1 >= buf.len) return error.PathTooLong;
                buf[i] = ch;
                i += 1;
            },
            else => {
                if (i + 3 >= buf.len) return error.PathTooLong;
                buf[i] = '%';
                buf[i + 1] = hex[ch >> 4];
                buf[i + 2] = hex[ch & 0x0f];
                i += 3;
            },
        }
    }

    if (i >= buf.len) return error.PathTooLong;
    buf[i] = 0;
    return buf[0..i :0];
}

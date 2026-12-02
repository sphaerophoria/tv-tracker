const std = @import("std");
const sphtud = @import("sphtud");
const util = @import("util.zig");
const wikipedia = @import("../wikipedia.zig");
const SearchMovieResolver = @import("SearchMovieResolver.zig");
const BitSetLinear = sphtud.util.BitSetLinear;

base_id: usize,
concurrency: usize,
timer_service: *sphtud.io.TimerService,
rate_limiter: *sphtud.util.RateLimiter,

// Job queue, json parsing, results, url
alloc_buf: [16 * 1024]u8,
alloc: sphtud.alloc.BufAllocator,

// Just id/title pairs for up to `search_result_limit` pages; well under
// 16 KiB of JSON.
search_response_buf: [16 * 1024]u8,

in_flight: []SearchMovieResolver,
in_flight_names: [][]const u8,
complete_mask: BitSetLinear,

state: union(enum) {
    wait_search_res: sphtud.io.LimitedHttpTls,
    wait_movies: WaitMovies,
    finished: []const wikipedia.SearchMovie,
},

const Search = @This();

pub fn Buffers(comptime max_concurrency: usize) type {
    return struct {
        in_flight: [max_concurrency]SearchMovieResolver,
        in_flight_names: [max_concurrency][]const u8,
        complete_mask: BitSetLinear.Buffers(max_concurrency),
    };
}

const WaitMovies = struct {
    queue: std.ArrayList(Job),
    results: std.ArrayList(wikipedia.SearchMovie),
};

const Job = struct {
    title: []const u8,
    id: i64,
};

const search_result_limit = 10;

pub fn initPinned(
    self: *Search,
    comptime max_concurrency: usize,
    buffers: *Buffers(max_concurrency),
    query_percent_coded: []const u8,
    tls_spawner: *sphtud.io.tls.Spawner,
    timer_service: *sphtud.io.TimerService,
    rate_limiter: *sphtud.util.RateLimiter,
    base_id: usize,
    concurrency: usize,
) !void {
    if (concurrency < 2 or concurrency > max_concurrency) return error.ConcurrencyTooLow;

    self.* = .{
        .base_id = base_id,
        .concurrency = concurrency,
        .timer_service = timer_service,
        .rate_limiter = rate_limiter,
        .alloc_buf = undefined,
        .alloc = .init(&self.alloc_buf),
        .search_response_buf = undefined,
        .in_flight = &buffers.in_flight,
        .in_flight_names = &buffers.in_flight_names,
        .complete_mask = buffers.complete_mask.makeFull(),
        .state = .{ .wait_search_res = undefined },
    };

    const query_string = try std.fmt.allocPrint(self.alloc.allocator(), "q={s}&limit={d}", .{ query_percent_coded, search_result_limit });
    const uri = std.Uri{
        .scheme = "https",
        .host = .{ .raw = "en.wikipedia.org" },
        .path = .{ .percent_encoded = "/w/rest.php/v1/search/page" },
        .query = .{ .percent_encoded = query_string },
    };

    try self.state.wait_search_res.initPinned(
        &self.search_response_buf,
        uri,
        .{ .user_agent = util.user_agent },
        tls_spawner,
        timer_service,
        rate_limiter,
        base_id,
    );
}

pub fn deinit(self: *Search) void {
    switch (self.state) {
        .wait_search_res => |*f| f.deinit(),
        .wait_movies => {
            var it = self.complete_mask.iterator(.{ .kind = .unset });
            while (it.next()) |idx| {
                self.in_flight[idx].deinit();
            }
        },
        .finished => {},
    }
}

pub fn result(self: *Search) ?[]const wikipedia.SearchMovie {
    switch (self.state) {
        .finished => |r| return r,
        else => return null,
    }
}

pub fn poll(self: *Search, tls_spawner: *sphtud.io.tls.Spawner, loop: *sphtud.io.Loop, id: usize) !void {
    sw: switch (self.state) {
        .wait_search_res => |*f| {
            const body = try f.poll(loop, self.base_id) orelse return;

            const SearchResult = struct {
                pages: []const struct {
                    id: i64,
                    title: []const u8,
                },
            };
            const parsed = try std.json.parseFromSliceLeaky(SearchResult, self.alloc.allocator(), body, .{ .ignore_unknown_fields = true });

            var queue = std.ArrayList(Job).empty;
            for (parsed.pages) |page| {
                try queue.append(self.alloc.allocator(), .{ .id = page.id, .title = page.title });
            }

            var wm = WaitMovies{
                .queue = queue,
                .results = .empty,
            };
            errdefer {
                self.state = .{ .wait_movies = wm };
                self.deinit();
            }

            for (0..self.concurrency) |idx| {
                try self.queueMovieResolution(&wm, idx, tls_spawner);
            }

            f.deinit();
            self.state = .{ .wait_movies = wm };
            continue :sw self.state;
        },
        .wait_movies => |*ws| {
            const idx = id - self.base_id;

            if (self.complete_mask.isSet(idx)) return;

            if (self.in_flight[idx].poll(tls_spawner, loop)) |res| switch (res) {
                .movie => |movie| {
                    std.log.info("{s} was a movie", .{self.in_flight_names[idx]});
                    try ws.results.append(self.alloc.allocator(), movie);
                },
                .not_a_movie => {
                    std.log.info("{s} not a movie", .{self.in_flight_names[idx]});
                },
                .wait => return,
            } else |e| {
                std.log.err("failed to fetch movie info for {s} {t}", .{ self.in_flight_names[idx], e });
            }

            self.in_flight[idx].deinit();
            self.complete_mask.set(idx);
            try self.queueMovieResolution(ws, idx, tls_spawner);
        },
        .finished => {},
    }
}

fn queueMovieResolution(self: *Search, ws: *WaitMovies, idx: usize, tls_spawner: *sphtud.io.tls.Spawner) !void {
    const job = ws.queue.pop() orelse {
        if (self.complete_mask.count() == self.complete_mask.bitLen()) {
            self.state = .{
                .finished = ws.results.items,
            };
        }
        return;
    };

    self.in_flight_names[idx] = job.title;
    self.in_flight[idx] = undefined; // Maybe unnecessary, but defensive programming
    try self.in_flight[idx].initPinned(
        self.alloc.allocator(),
        job.id,
        job.title,
        tls_spawner,
        self.timer_service,
        self.rate_limiter,
        self.base_id + idx,
    );
    self.complete_mask.setValue(idx, false);
}

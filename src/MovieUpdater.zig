const std = @import("std");
const sphtud = @import("sphtud");
const wikipedia = @import("wikipedia.zig");
const Db = @import("Db.zig");
const types = @import("types.zig");

const MovieUpdater = @This();

pub const concurrency = 8;

// Allocations needed for one iteration of updates.
alloc_buf: [512 * 1024]u8,
alloc: sphtud.alloc.BufAllocator,

// IMDB ids are like 15 chars, a movie title is probably under like 300, a few
// bytes for quotes, separators, etc. Call it 325
// 5x safety factor for if we're stupid, round up to a power of 2. Call it 2K
// per item
sparql_response_buf: [2048 * max_batch]u8,

db: *Db,
spawner: *sphtud.io.tls.Spawner,
timer_service: *sphtud.io.TimerService,
rate_limiter: *sphtud.util.RateLimiter,
scratch: sphtud.alloc.LinearAllocator,
base_id: usize,

running: [concurrency]wikipedia.RemoteMovieResolver,
running_jobs: [concurrency]Job,
complete: std.StaticBitSet(concurrency),

state: union(enum) {
    idle,
    query_pages: struct {
        req: sphtud.io.LimitedHttpTls,
        movies: []const types.Movie,
    },
    resolve: ResolveState,
},

const ResolveState = struct {
    queue: []const Job,
    queue_idx: usize,

    fn pop(self: *ResolveState) ?Job {
        if (self.queue_idx >= self.queue.len) return null;
        defer self.queue_idx += 1;
        return self.queue[self.queue_idx];
    }

    fn isDone(self: *const ResolveState, parent: *const MovieUpdater) bool {
        return parent.complete.count() == concurrency and self.queue_idx >= self.queue.len;
    }
};

const Job = struct {
    db_id: usize,
    imdb_id: []const u8,
    title: []const u8,
};

pub fn initPinned(self: *MovieUpdater, db: *Db, spawner: *sphtud.io.tls.Spawner, timer_service: *sphtud.io.TimerService, rate_limiter: *sphtud.util.RateLimiter, scratch: sphtud.alloc.LinearAllocator, base_id: usize) void {
    self.* = .{
        .alloc_buf = undefined,
        .alloc = .init(&self.alloc_buf),
        .sparql_response_buf = undefined,
        .db = db,
        .spawner = spawner,
        .timer_service = timer_service,
        .rate_limiter = rate_limiter,
        .scratch = scratch,
        .base_id = base_id,
        .running = undefined,
        .running_jobs = undefined,
        .complete = .initFull(),
        .state = .idle,
    };
}

pub fn trigger(self: *MovieUpdater) !void {
    switch (self.state) {
        .idle => {},
        // Already running
        .query_pages, .resolve => return,
    }

    const alloc = self.alloc.allocator();
    const movies = try self.db.getMovies(alloc);
    const to_update = try selectMoviesToUpdate(movies);

    if (to_update.len == 0) {
        self.alloc.reset();
        return;
    }

    // Fixed boilerplate below is under 300 bytes; imdb ids are ~10 chars
    // (e.g. "tt1234567"). Even with a generous safety factor and up to
    // `max_batch` movies, this is far more than enough, and it never needs
    // to outlive this function, so a stack buffer is fine.
    var query_buf: [1024]u8 = undefined;
    var query_writer = std.Io.Writer.fixed(&query_buf);
    try query_writer.writeAll(
        "SELECT ?imdbId ?wikiTitle WHERE {" ++
            " VALUES ?imdbId {",
    );

    for (to_update) |movie| {
        try query_writer.print(" \"{s}\"", .{movie.imdb_id});
    }

    try query_writer.writeAll(
        " }" ++
            " ?movie p:P345 ?stmt ." ++
            " ?stmt ps:P345 ?imdbId ." ++
            " ?article schema:about ?movie ;" ++
            " schema:isPartOf <https://en.wikipedia.org/> ;" ++
            " schema:name ?wikiTitle ." ++
            " SERVICE wikibase:label { bd:serviceParam wikibase:language \"en\". }" ++
            " }",
    );
    const query = query_writer.buffered();

    var discarding = std.Io.Writer.Discarding.init(&.{});
    try sphtud.http.urlencode(query, &discarding.writer);

    const uri_query_buf = try alloc.alloc(u8, "query=".len + discarding.count);
    var uri_query_writer = std.Io.Writer.fixed(uri_query_buf);
    try uri_query_writer.writeAll("query=");
    try sphtud.http.urlencode(query, &uri_query_writer);

    const uri = std.Uri{
        .scheme = "https",
        .host = .{ .raw = "query.wikidata.org" },
        .path = .{ .percent_encoded = "/sparql" },
        .query = .{ .percent_encoded = uri_query_writer.buffered() },
    };

    self.state = .{ .query_pages = .{ .req = undefined, .movies = to_update } };

    // Wikidata only honors `format=json` on the query param; CSV/TSV
    // require asking via the `Accept` header instead.
    try self.state.query_pages.req.initPinned(
        &self.sparql_response_buf,
        uri,
        .{ .accept = "text/tab-separated-values" },
        self.spawner,
        self.timer_service,
        self.rate_limiter,
        self.base_id,
    );
}

pub fn poll(self: *MovieUpdater, loop: *sphtud.io.Loop, id: usize) !void {
    switch (self.state) {
        .idle => return,
        .query_pages => |*qp| {
            const result = qp.req.poll(loop, id) catch |e| {
                std.log.err("Failed to update movies\nFailed to make page query list: {t}", .{e});
                qp.req.deinit();
                self.alloc.reset();
                self.state = .idle;
                return;
            } orelse return;

            const alloc = self.alloc.allocator();
            const jobs = try makeJobQueue(alloc, result, qp.movies);

            qp.req.deinit();

            self.complete = .initFull();
            self.state = .{ .resolve = .{
                .queue = jobs,
                .queue_idx = 0,
            } };

            const rs = &self.state.resolve;
            for (0..concurrency) |i| {
                self.queueNextJob(rs, i);
            }
        },
        .resolve => |*rs| {
            const idx = id - self.base_id;
            if (self.complete.isSet(idx)) return;

            if (self.running[idx].poll(self.spawner, loop, self.scratch)) |res_opt| blk: {
                const res = res_opt orelse return;
                if (!std.mem.eql(u8, res.imdb_id, self.running_jobs[idx].imdb_id)) {
                    std.log.err("Parsed imdb id {s} does not match expected {s} for {s}", .{ res.imdb_id, self.running_jobs[idx].imdb_id, self.running_jobs[idx].title });
                    break :blk;
                }
                const now = try sphtud.io.clock_gettime(.REALTIME);
                _ = self.db.addMovie(res, now) catch |e| {
                    std.log.err("Failed to save movie {s}: {}", .{ self.running_jobs[idx].title, e });
                };
            } else |e| {
                std.log.err("Failed to resolve movie {s}: {}", .{ self.running_jobs[idx].title, e });
                if (@errorReturnTrace()) |st| {
                    std.debug.dumpErrorReturnTrace(st);
                }
            }

            self.running[idx].deinit();
            self.complete.set(idx);
            self.queueNextJob(rs, idx);

            if (rs.isDone(self)) {
                std.log.info("Finished movie DB update", .{});
                self.alloc.reset();
                self.state = .idle;
            }
        },
    }
}

fn queueNextJob(self: *MovieUpdater, rs: *ResolveState, idx: usize) void {
    std.debug.assert(self.complete.isSet(idx));

    while (rs.pop()) |job| {
        std.log.info("Retrieving movie info for {s}", .{job.title});
        self.running_jobs[idx] = job;
        self.running[idx].initTitlePinned(
            job.title,
            self.spawner,
            self.timer_service,
            self.rate_limiter,
            self.base_id + idx,
        ) catch |e| {
            std.log.err("Failed to start fetch for {s}: {t}", .{ job.title, e });
            continue;
        };
        self.complete.unset(idx);
        return;
    }
}

const TsvRows = struct {
    buf: sphtud.lex.Buf,

    fn init(data: []const u8) !TsvRows {
        var buf: sphtud.lex.Buf = .init(data);
        // Skip the header row (`?imdbId\t?wikiTitle`).
        _ = buf.takeUntilSequenceInclusive("\n") orelse return error.MissingTsvHeader;
        return .{ .buf = buf };
    }

    // One row of a TSV SPARQL response: `"<imdb id>"\t"<title>"@en`
    fn next(self: *TsvRows, alloc: std.mem.Allocator) !?Row {
        if (self.buf.empty()) return null;

        const imdb_cell = self.buf.takeUntilAny("\t") orelse return error.InvalidTsvRow;
        _ = self.buf.takeOne("\t") orelse return error.InvalidTsvRow;
        const title_cell = self.buf.takeUntilAny("\n") orelse return error.InvalidTsvRow;
        _ = self.buf.takeOne("\n");

        return .{
            .imdb_id = try parseTurtleLiteral(alloc, imdb_cell.data(self.buf)),
            .wiki_title = try parseTurtleLiteral(alloc, title_cell.data(self.buf)),
        };
    }

    const Row = struct {
        imdb_id: []const u8,
        wiki_title: []const u8,
    };
};

// Parses a Turtle-style quoted literal cell (e.g. `"Fast & Furious"@en`),
// ignoring any trailing language tag/datatype. Note that alloc may not be used
// if the data can be used as is
fn parseTurtleLiteral(alloc: std.mem.Allocator, cell: []const u8) ![]const u8 {
    if (cell.len == 0 or cell[0] != '"') return error.InvalidTsvCell;

    const end_quote = blk: {
        var i: usize = 1;
        while (i < cell.len) {
            switch (cell[i]) {
                '\\' => i += 2,
                '"' => break :blk i,
                else => i += 1,
            }
        }
        return error.InvalidTsvCell;
    };

    const inner = cell[1..end_quote];

    const num_backslashes = std.mem.count(u8, inner, "\\");
    if (num_backslashes == 0) return inner;

    var out = std.ArrayList(u8).initBuffer(try alloc.alloc(u8, inner.len - num_backslashes));
    var i: usize = 0;
    while (i < inner.len) {
        if (inner[i] == '\\' and i + 1 < inner.len) {
            out.appendBounded(switch (inner[i + 1]) {
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                else => |c| c,
            }) catch unreachable;
            i += 2;
        } else {
            out.appendBounded(inner[i]) catch unreachable;
            i += 1;
        }
    }
    return out.items;
}

fn makeJobQueue(alloc: std.mem.Allocator, response: []const u8, movies: []const types.Movie) ![]const Job {
    var ret: std.ArrayList(Job) = .empty;
    var rows = try TsvRows.init(response);
    while (try rows.next(alloc)) |row| {
        const db_id, const imdb_id = for (movies) |m| {
            if (std.mem.eql(u8, m.imdb_id, row.imdb_id)) break .{ m.id.inner, m.imdb_id };
        } else continue;

        try ret.append(alloc, .{
            .db_id = @intCast(db_id),
            .imdb_id = imdb_id,
            .title = row.wiki_title,
        });
    }
    return ret.items;
}

// A couple good reasons to limit number of movies we can update at once
// 1. We don't want to spam wikipedia
// 2. This lets us predict memory usage a lot better
const max_batch = 10;

fn selectMoviesToUpdate(movies: []types.Movie) ![]types.Movie {
    var split_idx: usize = 0;

    for (movies) |*movie| {
        const wants_update = blk: {
            const last_update = movie.last_update_time orelse break :blk true;

            if (movie.home_release_date == null) {
                const now = try sphtud.io.clock_gettime(.REALTIME);
                if (last_update.durationTo(now).toSeconds() > std.time.s_per_week) {
                    break :blk true;
                }
            }

            break :blk false;
        };

        if (wants_update) {
            std.mem.swap(types.Movie, &movies[split_idx], movie);
            split_idx += 1;
        }
    }

    std.sort.block(types.Movie, movies[split_idx..], {}, struct {
        fn f(_: void, a: types.Movie, b: types.Movie) bool {
            return a.last_update_time.?.nanoseconds < b.last_update_time.?.nanoseconds;
        }
    }.f);

    const iter_start = @min(split_idx, max_batch);
    for (iter_start..max_batch) |_| {
        if (split_idx >= movies.len) break;
        split_idx += 1;
    }

    return movies[0..@min(split_idx, max_batch)];
}

test "TsvRows parses a real wikidata response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const sample =
        "?imdbId\t?wikiTitle\n" ++
        "\"tt0322259\"\t\"2 Fast 2 Furious\"@en\n" ++
        "\"tt1013752\"\t\"Fast & Furious (2009 film)\"@en\n";

    var rows = try TsvRows.init(sample);

    const first = (try rows.next(alloc)).?;
    try std.testing.expectEqualStrings("tt0322259", first.imdb_id);
    try std.testing.expectEqualStrings("2 Fast 2 Furious", first.wiki_title);

    const second = (try rows.next(alloc)).?;
    try std.testing.expectEqualStrings("tt1013752", second.imdb_id);
    try std.testing.expectEqualStrings("Fast & Furious (2009 film)", second.wiki_title);

    try std.testing.expectEqual(null, try rows.next(alloc));
}

test "TsvRows handles a response with no trailing newline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const sample = "?imdbId\t?wikiTitle\n\"tt2820852\"\t\"Furious 7\"@en";

    var rows = try TsvRows.init(sample);
    const row = (try rows.next(alloc)).?;
    try std.testing.expectEqualStrings("tt2820852", row.imdb_id);
    try std.testing.expectEqualStrings("Furious 7", row.wiki_title);
    try std.testing.expectEqual(null, try rows.next(alloc));
}

test "parseTurtleLiteral returns a zero-copy slice when unescaped" {
    var fail_alloc = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const title = try parseTurtleLiteral(fail_alloc.allocator(), "\"Oppenheimer (film)\"@en");
    try std.testing.expectEqualStrings("Oppenheimer (film)", title);
}

test "parseTurtleLiteral unescapes a title containing a literal quote" {
    const title = try parseTurtleLiteral(std.testing.allocator, "\"The \\\"Real\\\" Deal\"@en");
    defer std.testing.allocator.free(title);
    try std.testing.expectEqualStrings("The \"Real\" Deal", title);
}

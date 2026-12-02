const std = @import("std");
const sphtud = @import("sphtud");
const wikipedia = @import("../wikipedia.zig");
const util = @import("util.zig");

// Long-lived allocator shared with the owning `wikipedia.Search`: used only
// for small, bounded-size scratch (page/poster URI strings, and the title
// string copied out below). It is *not* reset between jobs run on this same
// slot, unlike `page_response_buf`/`poster_meta_response_buf`, so anything
// that needs to outlive a job must be allocated from it rather than sliced
// out of a response buffer.
alloc: std.mem.Allocator,
service_id: usize,
page_id: i64,
title: []const u8,
page: sphtud.io.LimitedHttpTls,
timer_service: *sphtud.io.TimerService,
rate_limiter: *sphtud.util.RateLimiter,
state: union(enum) {
    wait_page,
    wait_poster_uri: struct {
        title: []const u8,
        released: sphtud.datetime.Date,
    },
},

// Raw wikitext for a film article. Sized via `util.page_response_buf_size`
// so this stays in lockstep with every other fetcher caching a whole
// article (see that constant for sizing rationale) rather than an
// independently-guessed size. Run with up to `concurrency` of these in
// flight at once (see wikipedia/Search.zig).
page_response_buf: [util.page_response_buf_size]u8 = undefined,

// The poster lookup response is a small file-metadata JSON object.
poster_meta_response_buf: [poster_meta_response_buf_size]u8 = undefined,

pub const PollRes = union(enum) {
    movie: wikipedia.SearchMovie,
    not_a_movie,
    wait,
};

const poster_meta_response_buf_size = 8 * 1024;

pub fn initPinned(self: *@This(), alloc: std.mem.Allocator, page_id: i64, title: []const u8, tls_spawner: *sphtud.io.tls.Spawner, timer_service: *sphtud.io.TimerService, rate_limiter: *sphtud.util.RateLimiter, service_id: usize) !void {
    const page_uri = try util.pageUriFromPageId(alloc, page_id);

    self.* = .{
        .alloc = alloc,
        .service_id = service_id,
        .page_id = page_id,
        .title = title,
        .timer_service = timer_service,
        .rate_limiter = rate_limiter,
        .state = .wait_page,
        .page = undefined,
    };

    try self.page.initPinned(&self.page_response_buf, page_uri, .{ .user_agent = util.user_agent }, tls_spawner, timer_service, rate_limiter, service_id);
    errdefer self.page.deinit();
}

pub fn deinit(self: *@This()) void {
    self.page.deinit();
}

pub fn poll(self: *@This(), spawner: *sphtud.io.tls.Spawner, loop: *sphtud.io.Loop) !PollRes {
    // Best effort attempt if we run out of data
    const page_body_opt: ?[]const u8 = self.page.poll(loop, self.service_id) catch |e| blk: {
        if (e != error.WriteFailed or self.state != .wait_page) return e;
        break :blk &self.page_response_buf;
    };
    const page_body = page_body_opt orelse return .wait;

    switch (self.state) {
        .wait_page => {
            const infobox = util.parseInfoboxFilm(self.title, page_body) catch |e| {
                if (e == error.NotAMovie) {
                    return .not_a_movie;
                }
                return e;
            };

            if (infobox.poster_filename.len == 0) return .not_a_movie;

            const poster_meta_uri = try util.posterMetaUriFromFilename(self.alloc, infobox.poster_filename);
            // `infobox.title` may point into `page_response_buf` (e.g. the
            // infobox's own "name" field); copy it out before the buffer
            // below is reused for the poster-meta response, since this slot
            // gets reused for another job once this one finishes and the
            // title must survive until the final response is serialized.
            const title = try self.alloc.dupe(u8, infobox.title);

            self.page.deinit();
            try self.page.initPinned(
                &self.poster_meta_response_buf,
                poster_meta_uri,
                .{ .user_agent = util.user_agent },
                spawner,
                self.timer_service,
                self.rate_limiter,
                self.service_id,
            );
            self.state = .{ .wait_poster_uri = .{ .title = title, .released = infobox.released } };
            return .wait;
        },
        .wait_poster_uri => |saved| {
            return .{
                .movie = .{
                    .name = saved.title,
                    .year = @intCast(saved.released.year),
                    .wikipedia_page_id = self.page_id,
                    .image = try util.posterUriFromMeta(self.alloc, page_body),
                },
            };
        },
    }
}

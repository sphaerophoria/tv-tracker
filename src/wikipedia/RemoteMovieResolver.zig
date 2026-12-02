const std = @import("std");
const sphtud = @import("sphtud");
const types = @import("../types.zig");
const util = @import("util.zig");
const wikipedia = @import("../wikipedia.zig");

const page_response_buf_size = util.page_response_buf_size + 256 * 1024;

service_id: usize,
page: sphtud.io.LimitedHttpTls,
wikidata: sphtud.io.LimitedHttpTls,
timer_service: *sphtud.io.TimerService,
rate_limiter: *sphtud.util.RateLimiter,

info: ?util.InfoboxFilm,
imdb_id: ?util.ImdbRef,
poster_uri: []const u8,

// Mostly just for fields pulled out of relatively small json responses
alloc_buf: [64 * 1024]u8,
alloc: sphtud.alloc.BufAllocator,

// The article fetch goes through the JSON-wrapped revisions API rather
// than action=raw (see `util.page_response_buf_size` for that path, used
// by SearchMovieResolver.zig) so that the title comes back alongside the
// wikitext instead of requiring a second request - see `poll` below. That
// means this buffer has to hold the JSON envelope and escaping overhead on
// top of the wikitext itself; real wikitext's escaping needs (mostly
// newlines and quotes, each adding one byte) are modest, so a comfortable
// margin over `util.page_response_buf_size` covers it without guessing a
// fresh number from scratch.
page_response_buf: [page_response_buf_size]u8 = undefined,
// Small id-lookup response (wikibase item id for the page).
wikipedia_pageprops_response_buf: [16 * 1024]u8 = undefined,
// Response to the scoped `action=wbgetclaims&property=P345` request (see
// `util.wikidataClaimsUri`) rather than a full wikidata entity dump - we
// only ever read the P345 (IMDb id) claim out of it (see
// `imdbFromWikiData`), and asking wikidata to filter server-side means
// there's no claims-graph-for-every-other-property/labels-in-every-language
// bulk to discard client-side.
wikipedia_entity_response_buf: [32 * 1024]u8 = undefined,
// Small file-metadata JSON object.
poster_meta_response_buf: [8 * 1024]u8 = undefined,

page_state: enum {
    wait,
    poster_uri,
    done,
},
wikidata_state: enum {
    wait_id,
    wait_data,
},

const page_query_base = "action=query&prop=revisions&format=json&formatversion=2&rvslots=*&rvprop=content&rvlimit=1";
const wikidata_query_base = "action=query&format=json&prop=pageprops";

pub fn initTitlePinned(self: *@This(), page_title: []const u8, spawner: *sphtud.io.tls.Spawner, timer_service: *sphtud.io.TimerService, rate_limiter: *sphtud.util.RateLimiter, service_id: usize) !void {
    self.initSelf(timer_service, rate_limiter, service_id);

    var page_query = std.Io.Writer.Allocating.init(self.alloc.allocator());
    try page_query.writer.writeAll(page_query_base ++ "&titles=");
    try sphtud.http.urlencode(page_title, &page_query.writer);

    const page_uri = wikipedia.makeApiQuery(page_query.written());

    var wikidata_query = std.Io.Writer.Allocating.init(self.alloc.allocator());
    try wikidata_query.writer.writeAll(wikidata_query_base ++ "&titles=");
    try sphtud.http.urlencode(page_title, &wikidata_query.writer);

    const pageprops_url = wikipedia.makeApiQuery(wikidata_query.written());

    try self.start(page_uri, pageprops_url, spawner);
}

pub fn initPinned(self: *@This(), page_id: i64, spawner: *sphtud.io.tls.Spawner, timer_service: *sphtud.io.TimerService, rate_limiter: *sphtud.util.RateLimiter, service_id: usize) !void {
    self.initSelf(timer_service, rate_limiter, service_id);

    const page_query = try std.fmt.allocPrint(self.alloc.allocator(), page_query_base ++ "&pageids={d}", .{page_id});
    const page_uri = wikipedia.makeApiQuery(page_query);

    const wikidata_query = try std.fmt.allocPrint(self.alloc.allocator(), wikidata_query_base ++ "&pageids={d}", .{page_id});
    const wikidata_uri = wikipedia.makeApiQuery(wikidata_query);

    try self.start(page_uri, wikidata_uri, spawner);
}

fn initSelf(self: *@This(), timer_service: *sphtud.io.TimerService, rate_limiter: *sphtud.util.RateLimiter, service_id: usize) void {
    self.* = .{
        .service_id = service_id,
        .page = undefined,
        .wikidata = undefined,
        .timer_service = timer_service,
        .rate_limiter = rate_limiter,
        .info = null,
        .imdb_id = null,
        .poster_uri = &.{},
        .page_state = .wait,
        .wikidata_state = .wait_id,
        .alloc_buf = undefined,
        .alloc = .init(&self.alloc_buf),
        .page_response_buf = undefined,
        .poster_meta_response_buf = undefined,
        .wikipedia_entity_response_buf = undefined,
        .wikipedia_pageprops_response_buf = undefined,
    };
}

fn start(self: *@This(), page_uri: std.Uri, pageprops_uri: std.Uri, spawner: *sphtud.io.tls.Spawner) !void {
    try self.page.initPinned(&self.page_response_buf, page_uri, .{ .user_agent = util.user_agent }, spawner, self.timer_service, self.rate_limiter, self.service_id);
    errdefer self.page.deinit();

    try self.wikidata.initPinned(&self.wikipedia_pageprops_response_buf, pageprops_uri, .{ .user_agent = util.user_agent }, spawner, self.timer_service, self.rate_limiter, self.service_id);
    errdefer self.wikidata.deinit();
}

pub fn deinit(self: *@This()) void {
    self.page.deinit();
    self.wikidata.deinit();
}

pub fn poll(self: *@This(), spawner: *sphtud.io.tls.Spawner, loop: *sphtud.io.Loop, scratch: sphtud.alloc.LinearAllocator) !?types.RemoteMovie {
    const page_opt = try self.page.poll(loop, self.service_id);
    var wikidata_opt = try self.wikidata.poll(loop, self.service_id);

    switch (self.wikidata_state) {
        .wait_id => blk: {
            const wikibase_id = try util.parseWikibaseIdFromPageProps(self.alloc.allocator(), wikidata_opt orelse break :blk);

            const data_uri = try util.wikidataClaimsUri(self.alloc.allocator(), wikibase_id);
            self.wikidata.deinit();
            wikidata_opt = null;
            try self.wikidata.initPinned(
                &self.wikipedia_entity_response_buf,
                data_uri,
                .{ .user_agent = util.user_agent },
                spawner,
                self.timer_service,
                self.rate_limiter,
                self.service_id,
            );

            self.wikidata_state = .wait_data;
        },
        // Only matters when imdb ref is not direct, no work to do
        .wait_data => {},
    }

    switch (self.page_state) {
        .wait => blk: {
            const source = page_opt orelse break :blk;

            const Parse = struct {
                query: struct {
                    pages: []const struct {
                        title: []const u8,
                        revisions: []const struct {
                            slots: struct {
                                main: struct {
                                    content: []const u8,
                                },
                            },
                        },
                    },
                },
            };

            const cp = scratch.checkpoint();
            defer scratch.restore(cp);

            const parsed = try std.json.parseFromSliceLeaky(Parse, scratch.allocator(), source, .{ .ignore_unknown_fields = true });

            if (parsed.query.pages.len == 0) return error.InvalidResposne;

            const title = parsed.query.pages[0].title;
            if (parsed.query.pages[0].revisions.len == 0) return error.InvalidResponse;

            const wikitext = parsed.query.pages[0].revisions[0].slots.main.content;
            const info = try util.parseInfoboxFilm(title, wikitext);
            const imdb_ref = try util.parseImdbId(title, wikitext);

            self.info = .{
                .title = try self.alloc.allocator().dupe(u8, info.title),
                .released = info.released,
                .poster_filename = try self.alloc.allocator().dupe(u8, info.poster_filename),
            };
            self.imdb_id = try util.dupeImdbRef(self.alloc.allocator(), imdb_ref);

            self.page.deinit();
            try self.page.initPinned(
                &self.poster_meta_response_buf,
                try util.posterMetaUriFromFilename(self.alloc.allocator(), self.info.?.poster_filename),
                .{ .user_agent = util.user_agent },
                spawner,
                self.timer_service,
                self.rate_limiter,
                self.service_id,
            );
            self.page_state = .poster_uri;
        },
        .poster_uri => blk: {
            const data = page_opt orelse break :blk;
            self.poster_uri = try util.posterUriFromMeta(self.alloc.allocator(), data);
            self.page_state = .done;
        },
        .done => {},
    }

    var imdb_ref = self.imdb_id orelse return null;
    const info = self.info orelse return null;
    if (self.poster_uri.len == 0) return null;

    switch (imdb_ref) {
        .direct, .direct_no_prefix => {},
        .wikidata_name, .wikidata_id => {
            switch (self.wikidata_state) {
                .wait_id => return null,
                .wait_data => {},
            }

            const wikidata = wikidata_opt orelse return null;
            self.imdb_id = .{ .direct = util.imdbFromWikiDataClaims(self.alloc.allocator(), wikidata) orelse return error.InvalidData };
            imdb_ref = self.imdb_id.?;
        },
    }

    const imdb_id: ?[]const u8 = switch (imdb_ref) {
        .direct => |id| id,
        .direct_no_prefix => |id| blk: {
            const zero_pad = 7 -| id.len;
            const zeros: [7]u8 = @splat('0');

            break :blk try std.fmt.allocPrint(self.alloc.allocator(), "tt{s}{s}", .{ zeros[0..zero_pad], id });
        },
        else => null,
    };

    if (imdb_id) |id| {
        return .{
            .imdb_id = id,
            .name = info.title,
            .year = @intCast(info.released.year),
            .image = self.poster_uri,
            .theater_release_date = .{ .inner = info.released },
            .home_release_date = null,
        };
    }

    return null;
}

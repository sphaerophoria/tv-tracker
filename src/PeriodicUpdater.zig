const std = @import("std");
const sphtud = @import("sphtud");
const Db = @import("Db.zig");
const tv_maze = @import("tv_maze.zig");
const types = @import("types.zig");

alloc_buf: [512 * 1024]u8,
alloc: sphtud.alloc.BufAllocator,
scratch: sphtud.alloc.LinearAllocator,

base_id: usize,
db: *Db,
spawner: *sphtud.io.tls.Spawner,

in_flight: [concurrency]tv_maze.Episodes,
in_flight_show: [concurrency]types.ShowId,
available: std.StaticBitSet(concurrency),

state: union(enum) {
    empty,
    updating: Updating,
},

const PeriodicUpdater = @This();

pub const concurrency = 8;

const Job = struct {
    id: types.ShowId,
    name: []const u8,
    remote_id: types.TvMazeShowId,
};

const Updating = struct {
    queue: std.ArrayList(Job),
};

pub fn initPinned(self: *PeriodicUpdater, db: *Db, spawner: *sphtud.io.tls.Spawner, scratch: sphtud.alloc.LinearAllocator, base_id: usize) void {
    self.* = .{
        .alloc_buf = undefined,
        .alloc = .init(&self.alloc_buf),
        .scratch = scratch,
        .base_id = base_id,
        .db = db,
        .spawner = spawner,
        .in_flight = undefined,
        .in_flight_show = undefined,
        .available = .initFull(),
        .state = .empty,
    };
}

pub fn trigger(self: *PeriodicUpdater) !void {
    switch (self.state) {
        .empty => {
            const alloc = self.alloc.allocator();

            const now = try sphtud.io.clock_gettime(.REALTIME);
            const shows = try self.db.getShows(alloc, now);

            // Nothing to update: stay empty rather than entering a run that
            // would never receive an event to complete it.
            if (shows.len == 0) return;

            var queue = std.ArrayList(Job).initBuffer(try alloc.alloc(Job, shows.len));
            for (shows) |show| {
                queue.appendBounded(.{ .id = show.id, .remote_id = show.remote_id, .name = show.name }) catch unreachable;
            }

            self.state = .{ .updating = .{ .queue = queue } };
            errdefer {
                self.deinitInFlight();
                self.state = .empty;
            }

            {
                var i: usize = 0;
                while (i < concurrency) {
                    const job = self.state.updating.queue.pop() orelse break;
                    self.startFetch(job, i) catch |e| {
                        std.log.err("Failed to start fetch for {s}: {t}", .{ job.name, e });
                        continue;
                    };
                    i += 1;
                }
            }
        },
        // Already running, no need to immediately re-run
        .updating => {},
    }
}

pub fn poll(self: *PeriodicUpdater, loop: *sphtud.io.Loop, id: usize) !void {
    const u = switch (self.state) {
        .empty => return,
        .updating => |*u| u,
    };

    const idx = id - self.base_id;

    // Avoid double update on spurious event
    if (self.available.isSet(idx)) return;

    const show_id = self.in_flight_show[idx];

    const episodes_opt = self.in_flight[idx].poll(loop, self.scratch) catch |e| blk: {
        std.log.err("Failed to fetch episodes for show {d}: {t}", .{ show_id.inner, e });
        break :blk &.{};
    };
    const episodes = episodes_opt orelse return;

    for (episodes) |episode| {
        _ = self.db.addEpisode(show_id, episode) catch |e| {
            std.log.err("Failed to update season {d}, episode {d} for {s}: {t}", .{
                episode.season,
                episode.episode,
                episode.name,
                e,
            });
        };
    }

    // All done. Mark available and queue a new one if there's more work to do
    self.in_flight[idx].deinit();
    self.available.set(idx);

    while (u.queue.pop()) |next| {
        self.startFetch(next, idx) catch |e| {
            std.log.err("Failed to start fetch for {s}: {t}", .{ next.name, e });
            continue;
        };
        break;
    }

    if (self.available.count() == concurrency) {
        std.log.info("Finished DB update", .{});
        self.state = .empty;
        self.alloc.reset();
    }
}

fn deinitInFlight(self: *PeriodicUpdater) void {
    for (0..concurrency) |i| {
        if (self.available.isSet(i)) continue;
        self.in_flight[i].deinit();
    }
}

fn startFetch(self: *PeriodicUpdater, job: Job, idx: usize) !void {
    self.in_flight_show[idx] = job.id;
    std.log.info("Fetching info for show {d} ({s})", .{ job.id.inner, job.name });

    try self.in_flight[idx].initPinned(
        job.remote_id,
        self.spawner,
        self.base_id + idx,
    );
    self.available.unset(idx);
}

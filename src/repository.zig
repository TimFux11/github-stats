//! A repository's statistics, and the time windows they are counted in
const std = @import("std");
const HttpClient = @import("http_client.zig");

pub const day = 24 * 60 * 60;
/// Length of the "last month" window
pub const month_seconds: i64 = 30 * day;
/// Length of the "last year" window
pub const year_seconds: i64 = 365 * day;

/// Activity within one time window
pub const Period = struct {
    commits: u32 = 0,
    additions: u64 = 0,
    deletions: u64 = 0,
};

pub const Repository = struct {
    name: []const u8,
    languages: ?[]Language,
    views: u32,
    private: bool,
    month: Period = .{},
    year: Period = .{},

    pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.languages) |languages| {
            for (languages) |language| {
                language.deinit(allocator);
            }
            allocator.free(languages);
        }
    }

    /// Buckets additions and deletions made at time `t` into the windows
    pub fn addAt(self: *@This(), now: i64, t: i64, a: u64, d: u64) void {
        if (t >= now - year_seconds) {
            self.year.additions += a;
            self.year.deletions += d;
        }
        if (t >= now - month_seconds) {
            self.month.additions += a;
            self.month.deletions += d;
        }
    }

    /// GitHub reports lines changed per week. A week counts towards a window
    /// if most of it falls inside the window.
    fn addWeek(self: *@This(), now: i64, week_start: i64, a: u64, d: u64) void {
        self.addAt(now, week_start + @divTrunc(7 * day, 2), a, d);
    }

    pub fn getLinesChanged(
        self: *@This(),
        arena: *std.heap.ArenaAllocator,
        client: *HttpClient,
        user: []const u8,
        now: i64,
    ) !std.http.Status {
        std.log.debug(
            "Trying to get lines of code changed for {s}...",
            .{self.name},
        );
        const response = try client.rest(
            try std.mem.concat(
                arena.allocator(),
                u8,
                &.{
                    "https://api.github.com/repos/",
                    self.name,
                    "/stats/contributors",
                },
            ),
        );
        defer client.allocator.free(response.body);
        if (response.status == .ok) {
            const authors = std.json.parseFromSliceLeaky(
                []struct {
                    author: ?struct { login: []const u8 },
                    weeks: []struct {
                        w: i64,
                        a: u64,
                        d: u64,
                    },
                },
                arena.allocator(),
                response.body,
                .{ .ignore_unknown_fields = true },
            ) catch {
                // GitHub sometimes returns malformed data from this endpoint
                std.log.info(
                    "Skipping lines changed by {s} in {s} due to invalid " ++
                        "response from GitHub.",
                    .{ user, self.name },
                );
                return response.status;
            };
            self.month.additions = 0;
            self.month.deletions = 0;
            self.year.additions = 0;
            self.year.deletions = 0;
            for (authors) |o| {
                const author = o.author orelse continue;
                if (!std.ascii.eqlIgnoreCase(author.login, user)) {
                    continue;
                }
                for (o.weeks) |week| {
                    self.addWeek(now, week.w, week.a, week.d);
                }
            }
            std.log.info(
                "Got +{d}/-{d} lines in the last year by {s} in {s}",
                .{ self.year.additions, self.year.deletions, user, self.name },
            );
        }
        return response.status;
    }
};

pub const Language = struct {
    name: []const u8,
    size: u32,
    color: ?[]const u8 = null,

    pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.color) |color| allocator.free(color);
    }
};

//! A repository's statistics, and the time windows they are counted in
const std = @import("std");
const HttpClient = @import("http_client.zig");

pub const day: i64 = 24 * 60 * 60;
/// Length of the "last month" window (30 UTC calendar days inclusive)
pub const month_days: i64 = 30;
/// Length of the "last year" window (365 UTC calendar days inclusive)
pub const year_days: i64 = 365;

/// Start (00:00:00Z) of the UTC calendar day containing `t`
pub fn utcDayStart(t: i64) i64 {
    return @divFloor(t, day) * day;
}

/// End (23:59:59Z) of the UTC calendar day containing `now`
pub fn todayEnd(now: i64) i64 {
    return utcDayStart(now) + day - 1;
}

/// Start (00:00:00Z) of the 30-day UTC calendar window ending on `now`'s UTC day
pub fn monthStart(now: i64) i64 {
    return utcDayStart(now) - (month_days - 1) * day;
}

/// Start (00:00:00Z) of the 365-day UTC calendar window ending on `now`'s UTC day
pub fn yearStart(now: i64) i64 {
    return utcDayStart(now) - (year_days - 1) * day;
}

pub const LinesResult = enum {
    ok,
    retry,
    failed,
};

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

    /// Safe label for warn/err logs so private repository names never leak
    /// into public GitHub Actions logs.
    pub fn logName(self: @This()) []const u8 {
        return if (self.private) "<private repo>" else self.name;
    }

    /// Buckets additions and deletions made at time `t` into the UTC windows
    pub fn addAt(self: *@This(), now: i64, t: i64, a: u64, d: u64) void {
        if (t >= yearStart(now)) {
            self.year.additions += a;
            self.year.deletions += d;
        }
        if (t >= monthStart(now)) {
            self.month.additions += a;
            self.month.deletions += d;
        }
    }

    /// Buckets one commit and its line changes at time `t` into the UTC windows
    pub fn addCommitAt(self: *@This(), now: i64, t: i64, a: u64, d: u64) void {
        if (t >= yearStart(now)) {
            self.year.commits += 1;
            self.year.additions += a;
            self.year.deletions += d;
        }
        if (t >= monthStart(now)) {
            self.month.commits += 1;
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
    ) !LinesResult {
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
        switch (response.status) {
            .ok => {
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
                    // GitHub sometimes returns `{}` or malformed data while
                    // computing stats; retry / fall back instead of recording 0
                    std.log.warn(
                        "Invalid contributor stats JSON for {s}; will retry or fall back.",
                        .{self.logName()},
                    );
                    return .retry;
                };
                self.month.additions = 0;
                self.month.deletions = 0;
                self.year.additions = 0;
                self.year.deletions = 0;
                var matched_author = false;
                for (authors) |o| {
                    const author = o.author orelse continue;
                    if (!std.ascii.eqlIgnoreCase(author.login, user)) {
                        continue;
                    }
                    matched_author = true;
                    for (o.weeks) |week| {
                        self.addWeek(now, week.w, week.a, week.d);
                    }
                }
                if (!matched_author and self.year.commits > 0) {
                    std.log.warn(
                        "Contributor stats for {s} had no matching author entry; will retry or fall back.",
                        .{self.logName()},
                    );
                    return .retry;
                }
                std.log.info(
                    "Got +{d}/-{d} lines in the last year by {s} in {s}",
                    .{ self.year.additions, self.year.deletions, user, self.name },
                );
                return .ok;
            },
            .no_content => {
                // Empty repository
                self.month.additions = 0;
                self.month.deletions = 0;
                self.year.additions = 0;
                self.year.deletions = 0;
                return .ok;
            },
            .accepted, .forbidden, .too_many_requests => return .retry,
            else => {
                std.log.err(
                    "Failed to get contribution data for {s} ({?s})",
                    .{ self.logName(), response.status.phrase() },
                );
                return .failed;
            },
        }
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

test "UTC calendar day windows are exact inclusive ranges" {
    // 2026-12-15 05:52:41 UTC = 1797313961
    const now: i64 = 1797313961;
    const day0 = utcDayStart(now);
    try std.testing.expectEqual(@as(i64, 1797292800), day0);
    try std.testing.expectEqual(day0 + day - 1, todayEnd(now));
    // Inclusive span: 30 days -> (todayEnd - monthStart + 1) == 30 * day
    try std.testing.expectEqual(30 * day, todayEnd(now) - monthStart(now) + 1);
    // Inclusive span: 365 days -> (todayEnd - yearStart + 1) == 365 * day
    try std.testing.expectEqual(365 * day, todayEnd(now) - yearStart(now) + 1);
}

test "addCommitAt buckets into month and year using UTC day starts" {
    const now: i64 = 1797313961;
    var repo: Repository = .{
        .name = "u/r",
        .languages = null,
        .views = 0,
        .private = false,
    };
    repo.addCommitAt(now, monthStart(now), 10, 2);
    repo.addCommitAt(now, monthStart(now) - 1, 20, 4);
    repo.addCommitAt(now, yearStart(now), 30, 6);
    repo.addCommitAt(now, yearStart(now) - 1, 40, 8);

    try std.testing.expectEqual(@as(u32, 1), repo.month.commits);
    try std.testing.expectEqual(@as(u64, 10), repo.month.additions);
    try std.testing.expectEqual(@as(u64, 2), repo.month.deletions);

    try std.testing.expectEqual(@as(u32, 3), repo.year.commits);
    try std.testing.expectEqual(@as(u64, 60), repo.year.additions);
    try std.testing.expectEqual(@as(u64, 12), repo.year.deletions);
}

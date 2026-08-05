const std = @import("std");
const build_options = @import("build_options");
const util = @import("util.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const tracy = @import("tracy.zig");

/// Float
pub const Score = f16;

pub const score_min = -std.math.inf(Score);
pub const score_max = std.math.inf(Score);

const MAX_SEARCH_LEN = build_options.MAX_SEARCH_LEN;

const SCORE_GAP_LEADING = -0.005;
const SCORE_GAP_TRAILING = -0.005;
const SCORE_GAP_INNER = -0.01;
const SCORE_MATCH_CONSECUTIVE = 1.0;
const SCORE_MATCH_SLASH = 0.9;
const SCORE_MATCH_WORD = 0.8;
const SCORE_MATCH_CAPITAL = 0.7;
const SCORE_MATCH_DOT = 0.6;

const Match = @This();

/// Not owned by this
original_str: []const u8,
idx: usize,
score: Score = score_min,
lower_str: []u8,
lower_str_calculated: bool = false,
positions: []bool,
bonus: []Score,
bonus_calculated: bool = false,

pub fn calculateBonus(bonus: []Score, haystack: []const u8) void {
    const tr = tracy.trace(@src());
    defer tr.end();

    assert(bonus.len == haystack.len);

    var last_char: u8 = '/';
    for (haystack, 0..) |c, i| {
        bonus[i] = switch (last_char) {
            '/' => SCORE_MATCH_SLASH,
            '-', '_', ' ' => SCORE_MATCH_WORD,
            '.' => SCORE_MATCH_DOT,
            'a'...'z' => if (std.ascii.isUpper(c))
                SCORE_MATCH_CAPITAL
            else
                0,
            else => 0,
        };

        last_char = c;
    }
}

pub const Work = struct {
    matches: []*Match,
    needle: []const u8,
    result_queue: *Io.Queue(usize),
};

const MatrixWorkspace = struct {
    gpa: Allocator,
    d: Matrix(Score),
    m: Matrix(Score),

    fn init(gpa: Allocator, max_needle_len: usize, max_candidate_len: usize) !MatrixWorkspace {
        const d = try Matrix(Score).init(gpa, max_needle_len, max_candidate_len);
        errdefer gpa.free(d.data);
        const m = try Matrix(Score).init(gpa, max_needle_len, max_candidate_len);
        return .{ .gpa = gpa, .d = d, .m = m };
    }

    fn deinit(self: *MatrixWorkspace) void {
        self.gpa.free(self.d.data);
        self.gpa.free(self.m.data);
    }
};

pub const Scorer = struct {
    workspace: MatrixWorkspace,

    pub fn init(gpa: Allocator, max_needle_len: usize, max_candidate_len: usize) !Scorer {
        return .{ .workspace = try .init(gpa, max_needle_len, max_candidate_len) };
    }

    pub fn deinit(self: *Scorer) void {
        self.workspace.deinit();
    }

    pub fn score(self: *Scorer, match: *Match, needle: []const u8) Score {
        match.updateScore(needle, &self.workspace.d, &self.workspace.m);
        return match.score;
    }
};

pub const FilterScorer = struct {
    gpa: Allocator,
    lower: []u8,
    bonus: []Score,
    scorer: Scorer,

    pub fn init(gpa: Allocator, needle_len: usize) !FilterScorer {
        const lower = try gpa.alloc(u8, MAX_SEARCH_LEN);
        errdefer gpa.free(lower);
        const bonus = try gpa.alloc(Score, MAX_SEARCH_LEN);
        errdefer gpa.free(bonus);
        const scorer = try Scorer.init(gpa, needle_len, MAX_SEARCH_LEN);

        return .{
            .gpa = gpa,
            .lower = lower,
            .bonus = bonus,
            .scorer = scorer,
        };
    }

    pub fn deinit(self: *FilterScorer) void {
        self.gpa.free(self.lower);
        self.gpa.free(self.bonus);
        self.scorer.deinit();
    }

    pub fn score(self: *FilterScorer, needle: []const u8, candidate: []const u8) Score {
        if (candidate.len > MAX_SEARCH_LEN) return score_min;

        var match: Match = .{
            .original_str = candidate,
            .idx = 0,
            .lower_str = self.lower[0..candidate.len],
            .positions = &.{},
            .bonus = self.bonus[0..candidate.len],
        };
        return self.scorer.score(&match, needle);
    }
};

pub const Highlighter = struct {
    workspace: MatrixWorkspace,

    pub fn init(gpa: Allocator, max_input_len: usize) !Highlighter {
        const cols = @min(max_input_len, MAX_SEARCH_LEN);
        return .{ .workspace = try .init(gpa, MAX_SEARCH_LEN, cols) };
    }

    pub fn deinit(self: *Highlighter) void {
        self.workspace.deinit();
    }

    pub fn highlight(self: *Highlighter, match: *Match, needle: []const u8) void {
        @memset(match.positions, false);
        if (needle.len == 0 or match.score == score_min) return;

        if (needle.len == match.lower_str.len) {
            @memset(match.positions, true);
            return;
        }

        self.workspace.d.resize(needle.len, match.lower_str.len);
        self.workspace.m.resize(needle.len, match.lower_str.len);
        match.updateMatrixes(needle, &self.workspace.d, &self.workspace.m);
        match.updatePositions(needle, &self.workspace.d, &self.workspace.m);
    }
};

/// Returns a slice into matches and update each match score
/// window is not allocated
pub fn updateMatches(
    io: Io,
    search_str: []const u8,
    matches: []*Match,
    work_queue: *Io.Queue(Work),
) ![]*Match {
    const tr = tracy.trace(@src());
    defer tr.end();

    if (matches.len == 0) return matches;

    if (search_str.len == 0) {
        // restore to original
        Match.sortMatches(matches, Match.orderByIdx);
        for (matches) |match| {
            match.score = Match.score_min;
            @memset(match.positions, false);
        }
        return matches[0..];
    }

    var buf: [MAX_SEARCH_LEN]u8 = undefined;
    const needle = util.lowerString(&buf, search_str);

    var result_queue_buf: [2048]usize = undefined;
    var result_queue: Io.Queue(usize) = .init(&result_queue_buf);

    var send_work = try io.concurrent(sendWork, .{ io, work_queue, &result_queue, needle, matches });
    defer send_work.cancel(io) catch {};

    var finnished: usize = 0;
    var result_buf: [64]usize = undefined;
    while (result_queue.get(io, &result_buf, 1)) |result_count| {
        for (result_buf[0..result_count]) |n| finnished += n;
        if (finnished >= matches.len) break;
    } else |err| return err;

    var len: usize = 0;
    for (matches, 0..) |match, i| {
        if (match.score <= 0) continue;
        std.mem.swap(*Match, &matches[len], &matches[i]);
        len += 1;
    }

    Match.sortMatches(matches[0..len], Match.orderByScore);
    return matches[0..len];
}

fn sendWork(
    io: Io,
    work_queue: *Io.Queue(Work),
    result_queue: *Io.Queue(usize),
    needle: []const u8,
    matches: []*Match,
) !void {
    const tr = tracy.trace(@src());
    defer tr.end();
    const batch_size = 512;
    var i: usize = 0;

    while (i < matches.len) : (i += batch_size) {
        const end = @min(i + batch_size, matches.len);
        try work_queue.putOne(io, .{
            .matches = matches[i..end],
            .needle = needle,
            .result_queue = result_queue,
        });
    }
}

pub fn worker(io: Io, gpa: Allocator, worker_queue: *Io.Queue(Work), max_input_len: usize) void {
    const tr = tracy.trace(@src());
    defer tr.end();

    var arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer arena_impl.deinit();

    const arena = arena_impl.allocator();

    const max_cols = @min(max_input_len, MAX_SEARCH_LEN);
    var scorer = Scorer.init(arena, MAX_SEARCH_LEN, max_cols) catch {
        std.log.err("Failed to initialize scorer", .{});
        return;
    };

    var work_buf: [256]Work = undefined;
    while (worker_queue.get(io, &work_buf, 1)) |n| {
        for (work_buf[0..n]) |work| {
            for (work.matches) |match| _ = scorer.score(match, work.needle);
            work.result_queue.putOne(io, work.matches.len) catch return;
        }
    } else |_| {
        tracy.message("worker got canceled");
    }
}

fn updateScore(self: *Match, needle: []const u8, d: *Matrix(Score), m: *Matrix(Score)) void {
    const tr = tracy.trace(@src());
    defer tr.end();

    // reset score
    self.score = score_min;
    if (self.original_str.len > MAX_SEARCH_LEN or !hasMatch(self.original_str, needle)) return;

    if (!self.lower_str_calculated) {
        self.lower_str = util.lowerString(self.lower_str, self.original_str);
        self.lower_str_calculated = true;
    }

    if (needle.len == self.lower_str.len) {
        self.score = score_max;
        return;
    }

    if (!self.bonus_calculated) {
        calculateBonus(self.bonus, self.original_str);
        self.bonus_calculated = true;
    }

    d.resize(needle.len, self.lower_str.len);
    m.resize(needle.len, self.lower_str.len);
    self.updateMatrixes(needle, d, m);
    self.score = m.row(needle.len - 1)[self.lower_str.len - 1];
}

fn updateMatrixes(match: *Match, needle: []const u8, d: *Matrix(Score), m: *Matrix(Score)) void {
    const tr = tracy.trace(@src());
    defer tr.end();

    match.updateRow(0, needle, d.row(0), m.row(0), d.row(0), m.row(0));
    for (1..needle.len) |i| {
        match.updateRow(i, needle, d.row(i), m.row(i), d.row(i - 1), m.row(i - 1));
    }
}

fn updateRow(
    match: *Match,
    i: usize,
    needle: []const u8,
    curr_d: []Score,
    curr_m: []Score,
    last_d: []Score,
    last_m: []Score,
) void {
    const haystack = match.lower_str;

    var prev_score: Score = score_min;
    const gap_score: Score = if (i == needle.len - 1)
        SCORE_GAP_TRAILING
    else
        SCORE_GAP_INNER;

    var j: usize = 0;
    if (i > 0) {
        curr_d[0] = score_min;
        curr_m[0] = score_min;
        j = 1;
    }

    if (build_options.use_simd) if (comptime std.simd.suggestVectorLength(Score)) |vec_len| {
        const ByteVec = @Vector(vec_len, u8);
        const ScoreVec = @Vector(vec_len, Score);
        const needle_vec: ByteVec = @splat(needle[i]);
        const consecutive_vec: ScoreVec = @splat(SCORE_MATCH_CONSECUTIVE);
        const min_vec: ScoreVec = @splat(score_min);

        while (j + vec_len <= haystack.len) : (j += vec_len) {
            const chars: ByteVec = haystack[j..][0..vec_len].*;
            const scores: ScoreVec = if (i == 0) leading: {
                var indices: @Vector(vec_len, u16) = undefined;
                inline for (0..vec_len) |lane| indices[lane] = @intCast(j + lane);
                break :leading @as(ScoreVec, @floatFromInt(indices)) *
                    @as(ScoreVec, @splat(SCORE_GAP_LEADING)) +
                    @as(ScoreVec, match.bonus[j..][0..vec_len].*);
            } else @max(
                @as(ScoreVec, last_m[j - 1 ..][0..vec_len].*) +
                    @as(ScoreVec, match.bonus[j..][0..vec_len].*),
                @as(ScoreVec, last_d[j - 1 ..][0..vec_len].*) + consecutive_vec,
            );

            curr_d[j..][0..vec_len].* = @select(Score, chars == needle_vec, scores, min_vec);
            for (curr_d[j..][0..vec_len], curr_m[j..][0..vec_len]) |score, *m_score| {
                prev_score = @max(score, prev_score + gap_score);
                m_score.* = prev_score;
            }
        }
    };

    for (j..haystack.len) |idx| {
        const score = if (needle[i] == haystack[idx]) score: {
            if (i == 0) {
                break :score (@as(Score, @floatFromInt(idx)) * SCORE_GAP_LEADING) + match.bonus[idx];
            }
            break :score @max(
                last_m[idx - 1] + match.bonus[idx],
                last_d[idx - 1] + SCORE_MATCH_CONSECUTIVE,
            );
        } else score_min;

        curr_d[idx] = score;
        prev_score = @max(score, prev_score + gap_score);
        curr_m[idx] = prev_score;
    }
}

/// Update Match.positions
fn updatePositions(match: *Match, needle: []const u8, d: *Matrix(Score), m: *Matrix(Score)) void {
    const tr = tracy.trace(@src());
    defer tr.end();

    var match_required: bool = false;
    var i = needle.len;
    var j = match.lower_str.len;
    while (i > 0) {
        i -= 1;
        const @"d[i]" = d.row(i);
        const @"m[i]" = m.row(i);
        const @"d[i - 1]" = if (i > 0) d.row(i - 1) else &.{};

        while (j > 0) {
            j -= 1;
            // There may be multiple paths which result in
            // the optimal weight.
            //
            // For simplicity, we will pick the first one
            // we encounter, the latest in the candidate
            // string.

            if ((@"d[i]"[j] != score_min) and
                (match_required or @"d[i]"[j] == @"m[i]"[j]))
            {
                // If this score was determined using
                // SCORE_MATCH_CONSECUTIVE, the
                // previous character MUST be a match
                if (i > 0 and j > 0) {
                    match_required = @"m[i]"[j] == @"d[i - 1]"[j - 1] + SCORE_MATCH_CONSECUTIVE;
                }

                match.positions[j] = true;

                break;
            }
        }
    }
}

fn hasMatch(haystack: []const u8, needle: []const u8) bool {
    const tr = tracy.trace(@src());
    defer tr.end();

    if (needle.len == 0) return true;

    if (needle.len <= 4) {
        var remaining = haystack;
        for (needle) |needle_char| {
            const idx = findAsciiCaseInsensitive(remaining, needle_char) orelse return false;
            remaining = remaining[idx + 1 ..];
        }
        return true;
    }

    var needle_idx: usize = 0;
    for (haystack) |c| {
        const needle_char = needle[needle_idx];
        if (c != needle_char and c != std.ascii.toUpper(needle_char)) continue;
        needle_idx += 1;
        if (needle_idx == needle.len) return true;
    }
    return false;
}

fn findAsciiCaseInsensitive(slice: []const u8, lower: u8) ?usize {
    var remaining = slice;
    var offset: usize = 0;
    if (build_options.use_simd) if (comptime std.simd.suggestVectorLength(u8)) |vec_len| {
        const Chunk = @Vector(vec_len, u8);
        const lower_vec: Chunk = @splat(lower);
        const upper_vec: Chunk = @splat(std.ascii.toUpper(lower));
        while (remaining.len >= vec_len) {
            const chunk: Chunk = remaining[0..vec_len].*;
            if (std.simd.firstTrue((chunk == lower_vec) | (chunk == upper_vec))) |idx| {
                return offset + idx;
            }
            offset += vec_len;
            remaining = remaining[vec_len..];
        }
    };

    for (remaining, offset..) |c, i| {
        if (c == lower or c == std.ascii.toUpper(lower)) return i;
    }
    return null;
}

fn Matrix(comptime T: type) type {
    return struct {
        const Self = @This();

        data: []T,
        rows: usize,
        cols: usize,

        fn init(gpa: Allocator, rows: usize, cols: usize) !Self {
            const data = try gpa.alloc(T, rows * cols);
            @memset(data, 0);
            return .{
                .data = data,
                .rows = rows,
                .cols = cols,
            };
        }

        /// Change rows and cols size
        /// doesnt change data buffer
        fn resize(self: *Self, rows: usize, cols: usize) void {
            assert(rows * cols <= self.data.len);
            self.rows = rows;
            self.cols = cols;
        }

        inline fn row(self: *Self, i: usize) []T {
            const tr = tracy.trace(@src());
            defer tr.end();

            const start = i * self.cols;
            const end = start + self.cols;
            return self.data[start..end];
        }
    };
}

/// ascending based on idx
pub fn orderByIdx(_: void, a: *Match, b: *Match) bool {
    return a.idx < b.idx;
}

/// descending based on score
pub fn orderByScore(_: void, a: *Match, b: *Match) bool {
    return a.score > b.score;
}

pub fn sortMatches(matches: []*Match, orderBy: fn (void, *Match, *Match) bool) void {
    const tr = tracy.trace(@src());
    defer tr.end();
    std.mem.sortUnstable(*Match, matches, {}, orderBy);
}

test hasMatch {
    try std.testing.expect(hasMatch("AxBxC", "abc"));
    try std.testing.expect(hasMatch("Abcdefghabcdefgh", "ab"));
    try std.testing.expect(!hasMatch("xabc", "abcc"));
}

test "filter and interactive scoring use the same implementation" {
    const candidates = [_][]const u8{ "ABC", "acb", "a/b/c", "xabcy" };
    var filter_scorer = try FilterScorer.init(std.testing.allocator, 3);
    defer filter_scorer.deinit();
    var interactive_scorer = try Scorer.init(std.testing.allocator, 3, 5);
    defer interactive_scorer.deinit();

    for (candidates) |candidate| {
        var lower: [5]u8 = undefined;
        var positions: [5]bool = undefined;
        var bonus: [5]Score = undefined;
        var match: Match = .{
            .original_str = candidate,
            .idx = 0,
            .lower_str = lower[0..candidate.len],
            .positions = positions[0..candidate.len],
            .bonus = bonus[0..candidate.len],
        };

        const interactive_score = interactive_scorer.score(&match, "abc");
        try std.testing.expectEqual(filter_scorer.score("abc", candidate), interactive_score);
    }
}

test "score" {
    try std.testing.expect(score_min < score_max);
}

test "partial highlighting" {
    var lower_str = "baab".*;
    var positions = [_]bool{false} ** lower_str.len;
    var match: Match = undefined;
    match.lower_str = &lower_str;
    match.positions = &positions;

    var d_data = [_]Score{
        score_min, 2,         2, score_min,
        score_min, score_min, 3, score_min,
    };
    var m_data = [_]Score{
        score_min, score_min, score_min, score_min,
        score_min, score_min, 3,         score_min,
    };
    var d: Matrix(Score) = .{ .data = &d_data, .rows = 2, .cols = lower_str.len };
    var m: Matrix(Score) = .{ .data = &m_data, .rows = 2, .cols = lower_str.len };

    match.updatePositions("aa", &d, &m);

    try std.testing.expectEqualSlices(bool, &.{ false, true, true, false }, match.positions);
}

test "interactive scoring defers highlighting" {
    const candidate = "a/b/c";
    var lower: [candidate.len]u8 = undefined;
    var positions = [_]bool{true} ** candidate.len;
    var bonus: [candidate.len]Score = undefined;
    var match: Match = .{
        .original_str = candidate,
        .idx = 0,
        .lower_str = &lower,
        .positions = &positions,
        .bonus = &bonus,
    };

    var scorer = try Scorer.init(std.testing.allocator, 3, candidate.len);
    defer scorer.deinit();
    _ = scorer.score(&match, "abc");
    try std.testing.expect(match.score > 0);
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, true, true }, match.positions);

    var highlighter = try Highlighter.init(std.testing.allocator, candidate.len);
    defer highlighter.deinit();
    highlighter.highlight(&match, "abc");
    try std.testing.expectEqualSlices(bool, &.{ true, false, true, false, true }, match.positions);
}

test "exact match is included in results" {
    const candidate = "foo";
    var lower_str: [candidate.len]u8 = undefined;
    var positions = [_]bool{false} ** candidate.len;
    var bonus: [candidate.len]Score = undefined;
    var matches = [_]Match{.{
        .original_str = candidate,
        .idx = 0,
        .lower_str = &lower_str,
        .positions = &positions,
        .bonus = &bonus,
    }};
    var match_ptrs = [_]*Match{&matches[0]};

    var work_queue_buf: [1]Work = undefined;
    var work_queue: Io.Queue(Work) = .init(&work_queue_buf);
    var group: Io.Group = .init;
    defer group.cancel(std.testing.io);
    try group.concurrent(std.testing.io, worker, .{
        std.testing.io,
        std.testing.allocator,
        &work_queue,
        candidate.len,
    });

    const results = try updateMatches(std.testing.io, candidate, &match_ptrs, &work_queue);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings(candidate, results[0].original_str);
}

test "empty candidate set returns immediately" {
    var work_queue_buf: [1]Work = undefined;
    var work_queue: Io.Queue(Work) = .init(&work_queue_buf);

    const results = try updateMatches(std.testing.io, "query", &.{}, &work_queue);

    try std.testing.expectEqual(@as(usize, 0), results.len);
}

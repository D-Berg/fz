const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const App = @import("App.zig");
const cli = @import("cli.zig");
const Match = @import("Match.zig");
const tracy = @import("tracy.zig");
const Tty = @import("Tty.zig");
const util = @import("util.zig");
const Input = util.Input;
const getInput = util.getInput;

pub fn main(init: std.process.Init) !void {
    const tr = tracy.trace(@src());
    defer tr.end();

    const gpa = init.gpa;
    const arena = init.arena.allocator();

    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);

    if (tracy.enable_allocation) {
        var gpa_tracy = tracy.tracyAllocator(gpa);
        return mainArgs(io, gpa_tracy.allocator(), arena, args, init.environ_map);
    }

    try mainArgs(io, gpa, arena, args, init.environ_map);
}

fn mainArgs(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    args: []const []const u8,
    env: *std.process.Environ.Map,
) !void {
    const tr = tracy.trace(@src());
    defer tr.end();

    const commands = try cli.parse(args, null);

    var child: ?std.process.Child = null;
    defer if (child) |*c| c.kill(io);

    var stdin_buf: [4 * 65_536]u8 = undefined;
    var stdin_reader = blk: {
        if (try Io.File.stdin().isTty(io)) {
            var child_argv: std.ArrayList([]const u8) = .empty;

            // TODO: use walkdir?
            const argv_str = env.get("FZF_DEFAULT_COMMAND") orelse "find . -type f";

            const space_count = std.mem.count(u8, argv_str, " ");
            try child_argv.ensureUnusedCapacity(arena, space_count);
            var it = std.mem.splitScalar(u8, argv_str, ' ');
            while (it.next()) |child_arg| {
                child_argv.appendAssumeCapacity(child_arg);
            }

            child = try std.process.spawn(io, .{
                .argv = child_argv.items,
                .stdout = .pipe,
            });

            break :blk child.?.stdout.?.reader(io, &stdin_buf);
        }

        break :blk std.Io.File.stdin().reader(io, &stdin_buf);
    };

    const stdin = &stdin_reader.interface;

    // TODO: change to std.Io.File when writing works

    switch (commands) {
        .run => |opts| {
            const input = try getInput(arena, stdin);
            var stdout_buf: [8192]u8 = undefined;
            var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
            const stdout = &stdout_writer.interface;
            if (try run(io, gpa, arena, input, opts)) |result| {
                try stdout.print("{s}\n", .{result});
                try stdout.flush();
            }
        },
        .filter => |opts| {
            try filter(io, gpa, arena, stdin, opts);
        },
        .version => |version| {
            var stdout_buf: [64]u8 = undefined;
            var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
            const stdout: *Io.Writer = &stdout_writer.interface;

            try stdout.print("{s}\n", .{version});
            try stdout.flush();
        },
    }

    if (builtin.mode == .ReleaseFast) std.process.exit(0);
}

fn run(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    input: Input,
    opts: cli.RunOptions,
) !?[]const u8 {
    const tr = tracy.trace(@src());
    defer tr.end();

    var tty_buf: [8192]u8 = undefined;

    var tty: Tty = try .init(io, "/dev/tty", &.{}, &tty_buf);
    defer tty.deinit();

    var app: App = .init(&tty, input, opts);

    var result: ?[]const u8 = null;

    try app.run(io, gpa, arena, &result);

    return result;
}

test "all" {
    std.testing.refAllDecls(@This());
}

const FilterResult = struct {
    line: []const u8,
    score: Match.Score,

    fn orderByScore(_: void, a: FilterResult, b: FilterResult) bool {
        return a.score > b.score;
    }
};

const FilterContext = struct {
    gpa: Allocator,
    data: []const u8,
    needle: []const u8,
    results: std.ArrayList(FilterResult) = .empty,
    failed: bool = false,
};

fn filterWorker(context: *FilterContext) void {
    var scorer = Match.FilterScorer.init(context.gpa, context.needle.len) catch {
        context.failed = true;
        return;
    };
    defer scorer.deinit();

    var lines = std.mem.splitScalar(u8, context.data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const score = scorer.score(context.needle, line);
        if (score <= 0) continue;
        context.results.append(context.gpa, .{ .line = line, .score = score }) catch {
            context.failed = true;
            return;
        };
    }
}

fn appendFilterResult(
    arena: Allocator,
    results: *std.ArrayList(FilterResult),
    scorer: *Match.FilterScorer,
    needle: []const u8,
    line: []const u8,
) !void {
    if (line.len == 0) return;
    const score = scorer.score(needle, line);
    if (score <= 0) return;
    try results.append(arena, .{
        .line = try arena.dupe(u8, line),
        .score = score,
    });
}

fn filter(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    input: *Io.Reader,
    opts: cli.FilterOptions,
) !void {
    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    if (opts.search_str.len == 0) {
        while (try input.takeDelimiter('\n')) |line| {
            if (line.len == 0) continue;
            if (opts.show_scores) try stdout.print("({d:.2}) ", .{Match.score_min});
            try stdout.print("{s}\n", .{line});
        }
        return stdout.flush();
    }
    if (opts.search_str.len > 1024) return;

    var needle_buf: [1024]u8 = undefined;
    const needle = util.lowerString(&needle_buf, opts.search_str);

    var results: std.ArrayList(FilterResult) = .empty;
    if (needle.len > 4) {
        const data = try input.allocRemaining(arena, .unlimited);
        const worker_count = @min(std.Thread.getCpuCount() catch 1, @max(data.len, 1));
        const contexts = try arena.alloc(FilterContext, worker_count);

        var start: usize = 0;
        for (contexts, 0..) |*context, i| {
            const end = if (i + 1 == worker_count)
                data.len
            else blk: {
                const approximate_end = data.len / worker_count * (i + 1);
                const newline = std.mem.indexOfScalar(u8, data[approximate_end..], '\n') orelse
                    break :blk data.len;
                break :blk approximate_end + newline + 1;
            };
            context.* = .{ .gpa = gpa, .data = data[start..end], .needle = needle };
            start = end;
        }

        var group: Io.Group = .init;
        defer group.cancel(io);
        for (contexts) |*context| try group.concurrent(io, filterWorker, .{context});
        try group.await(io);

        for (contexts) |*context| {
            defer context.results.deinit(gpa);
            if (context.failed) return error.OutOfMemory;
            try results.appendSlice(arena, context.results.items);
        }
    } else {
        var scorer = try Match.FilterScorer.init(gpa, needle.len);
        defer scorer.deinit();

        while (true) {
            const buffered = input.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return err,
            };
            if (std.mem.lastIndexOfScalar(u8, buffered, '\n')) |last_newline| {
                var lines = std.mem.splitScalar(u8, buffered[0..last_newline], '\n');
                while (lines.next()) |line| {
                    try appendFilterResult(arena, &results, &scorer, needle, line);
                }
                input.toss(last_newline + 1);
            } else {
                const line = (try input.takeDelimiter('\n')) orelse break;
                try appendFilterResult(arena, &results, &scorer, needle, line);
            }
        }
    }

    std.mem.sortUnstable(FilterResult, results.items, {}, FilterResult.orderByScore);

    for (results.items) |result| {
        if (opts.show_scores) {
            try stdout.print("({d:.2}) ", .{result.score});
        }
        try stdout.print("{s}\n", .{result.line});
    }
    try stdout.flush();
}

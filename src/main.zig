const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Tty = @import("Tty.zig");
const App = @import("App.zig");
const Match = @import("Match.zig");
const cli = @import("cli.zig");
const tracy = @import("tracy.zig");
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

    const input = try getInput(arena, stdin);

    switch (commands) {
        .run => |opts| {
            var stdout_buf: [8192]u8 = undefined;
            var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
            const stdout = &stdout_writer.interface;
            if (try run(io, gpa, input, opts)) |result| {
                try stdout.print("{s}\n", .{result});
                try stdout.flush();
            }
        },
        .filter => |opts| {
            try filter(io, gpa, arena, input, opts);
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

    try app.run(io, gpa, &result);

    return result;
}

test "all" {
    std.testing.refAllDecls(@This());
}

fn filter(io: Io, gpa: Allocator, arena: Allocator, input: Input, opts: cli.FilterOptions) !void {
    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    const work_queue_buf = try arena.alloc(Match.Work, input.matches.len);
    var work_queue: Io.Queue(Match.Work) = .init(work_queue_buf);

    var group: Io.Group = .init;
    defer group.cancel(io);

    const worker_count = std.Thread.getCpuCount() catch 1;
    for (0..worker_count) |_| {
        try group.concurrent(io, Match.worker, .{ io, gpa, &work_queue, input.max_input_len });
    }

    const window = try Match.updateMatches(io, opts.search_str, input.matches, &work_queue);
    for (window) |match| {
        if (opts.show_scores) {
            try stdout.print("({d:.2}) ", .{match.score});
        }
        try stdout.print("{s}\n", .{match.original_str});
    }
    try stdout.flush();
}

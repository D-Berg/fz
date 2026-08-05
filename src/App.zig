const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const builtin = @import("builtin");
const build_options = @import("build_options");
const MAX_SEARCH_LEN = build_options.MAX_SEARCH_LEN;

const cli = @import("cli.zig");
const Match = @import("Match.zig");
const updateMatches = Match.updateMatches;
const tracy = @import("tracy.zig");
const Tty = @import("Tty.zig");
const util = @import("util.zig");
const Input = util.Input;

const App = @This();
tty: *Tty,
matches: []Match,
all_matches: []*Match,
/// window into matches
window: []*Match,
selected: usize = 0,
search_str: []u8,
search_buf: [MAX_SEARCH_LEN]u8,
opts: cli.RunOptions,
max_input_len: usize,
search_duration_ms: ?i64,

pub fn init(tty: *Tty, input: Input, opts: cli.RunOptions) App {
    var app: App = undefined;
    app.tty = tty;
    app.selected = 0;
    app.matches = input.matches;
    app.search_buf = undefined;
    app.all_matches = &.{};
    app.window = &.{};
    app.opts = opts;
    app.max_input_len = input.max_input_len;
    app.search_duration_ms = null;
    return app;
}

pub fn run(app: *App, io: Io, gpa: Allocator, arena: Allocator, result: *?[]const u8) !void {
    const tr = tracy.trace(@src());
    defer tr.end();

    const tty = app.tty;
    app.search_str = app.search_buf[0..0];

    app.all_matches = try arena.alloc(*Match, app.matches.len);

    for (app.matches, app.all_matches) |*match, *match_ptr| match_ptr.* = match;
    app.window = app.all_matches;

    var highlighter = try Match.Highlighter.init(arena, app.max_input_len);

    try app.draw(&highlighter);

    const work_queue_buf = try arena.alloc(Match.Work, 2048);

    var work_queue: Io.Queue(Match.Work) = .init(work_queue_buf);

    var group: Io.Group = .init;
    defer group.cancel(io);

    const worker_count = 2 * (std.Thread.getCpuCount() catch 1);
    for (0..worker_count) |_| {
        try group.concurrent(io, Match.worker, .{ io, gpa, &work_queue, app.max_input_len });
    }

    var buf: [1]u8 = undefined;
    var search_dirty = false;
    var search_only_grew = true;
    while (true) {
        tracy.frameMark();
        const n_read = try tty.in.interface.readSliceShort(&buf);
        var search_changed = false;
        var search_refreshed = false;
        var submit = false;

        for (buf[0..n_read]) |c| switch (c) {
            util.ctrl('c') => return,
            util.ctrl('p') => {
                if (app.selected + 1 < app.window.len) {
                    app.selected += 1;
                } else {
                    app.selected = 0;
                }
            },
            util.ctrl('n') => {
                if (app.selected > 0) {
                    app.selected -= 1;
                } else {
                    app.selected = if (app.window.len > 0)
                        app.window.len - 1
                    else
                        0;
                }
            },
            127 => {
                if (app.search_str.len > 0) {
                    app.search_str.len -= 1;
                    search_changed = true;
                    search_only_grew = false;
                }
            },
            '\r', '\n' => {
                submit = true;
                break;
            },
            else => {
                const at = app.search_str.len;
                if (at < MAX_SEARCH_LEN) {
                    app.search_str.len += 1;
                    app.search_str[at] = c;
                    search_changed = true;
                }
            },
        };

        if (search_changed) {
            search_dirty = true;
            app.search_duration_ms = null;
            try app.drawPrompt();
        }

        if (search_dirty and (n_read == 0 or submit)) {
            const candidates = if (search_only_grew and app.search_str.len > 0)
                app.window
            else
                app.all_matches;
            const search_started = Io.Clock.awake.now(io);
            app.window = try updateMatches(io, app.search_str, candidates, &work_queue);
            app.search_duration_ms = search_started.untilNow(io, .awake).toMilliseconds();
            app.selected = 0;
            search_dirty = false;
            search_only_grew = true;
            search_refreshed = true;
        }

        if (submit) {
            if (app.selected < app.window.len) {
                result.* = app.window[app.selected].original_str;
            }
            return;
        }

        if (search_dirty or (n_read == 0 and !search_refreshed)) continue;
        try app.draw(&highlighter);
    }
}

const prompt = "> ";
fn drawPrompt(app: *App) !void {
    const tty = app.tty;
    tty.getWinSize();
    try tty.moveTo(tty.max_height, 1);
    try tty.clearLine();
    try tty.print("{s}{s}", .{ prompt, app.search_str });
    try tty.moveTo(tty.max_height, prompt.len + app.search_str.len + 1);
    try tty.flush();
}

pub fn draw(app: *App, highlighter: *Match.Highlighter) !void {
    const tr = tracy.trace(@src());
    defer tr.end();

    const show_scores = app.opts.show_scores;

    const tty = app.tty;
    tty.getWinSize();

    try tty.hideCursor();

    try tty.moveTo(tty.max_height, 1);
    try tty.clearLine();

    // TODO: handle input longer than tty width
    try tty.print("{s}{s}", .{ prompt, app.search_str });
    if (app.search_duration_ms) |duration_ms| {
        var duration_buf: [32]u8 = undefined;
        const duration = try std.fmt.bufPrint(&duration_buf, "{f}", .{std.Io.Duration.fromMilliseconds(duration_ms)});
        if (prompt.len + app.search_str.len + duration.len <= tty.max_width) {
            try tty.moveTo(tty.max_height, tty.max_width - duration.len + 1);
            try tty.setColor(.dim);
            try tty.print("{s}", .{duration});
            try tty.setColor(.reset);
        }
    }

    const max_window_height = @min(tty.max_height - 1, app.window.len);

    var start: usize = 0;
    if (app.selected >= max_window_height) {
        start = app.selected - max_window_height;
    }

    var end = start + max_window_height;
    if (end >= app.window.len) end = app.window.len;

    assert(end >= start);

    var needle_buf: [MAX_SEARCH_LEN]u8 = undefined;
    const needle = util.lowerString(&needle_buf, app.search_str);

    var row = tty.max_height - 1;
    for (start..end) |i| {
        const selected = app.selected == i;
        try tty.moveTo(row, 1);

        try tty.clearLine();

        const match = app.window[i];
        highlighter.highlight(match, needle);

        const str = match.original_str;
        const max_width = @min(tty.max_width - 10, str.len);

        if (selected) {
            try tty.setColor(.fzf_red);
            try tty.setColor(.highlight_gray);
        } else {
            try tty.setColor(.fzf_gray);
        }
        try tty.print("▌", .{});
        try tty.setColor(.reset);
        if (selected) try tty.setColor(.highlight_gray);
        if (builtin.mode == .Debug or show_scores) try tty.print("({d:.2})", .{match.score});

        try tty.print("  ", .{});
        for (0..max_width) |c_idx| {
            if (match.positions[c_idx]) {
                try tty.setColor(.green);
                try tty.setColor(.bold);
            } else {
                try tty.setColor(.reset);
                if (selected) try tty.setColor(.highlight_gray);
            }

            try tty.writeByte(str[c_idx]);
        }

        try tty.setColor(.reset);

        row -= 1;
    }
    while (row >= 1) : (row -= 1) {
        try tty.moveTo(row, 1);
        try tty.clearLine();
    }

    try tty.moveTo(tty.max_height, prompt.len + app.search_str.len + 1);

    // Show cursor
    try tty.showCursor();

    try tty.flush();
}

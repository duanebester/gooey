//! Debug-only touch replay for the iOS Simulator, which `simctl` cannot tap.
//!
//! Launch with `SIMCTL_CHILD_GOOEY_PLAY="<script>"` (simctl passes it as `GOOEY_PLAY`) and
//! the host injects the script's touches into the same path UIKit's touches take
//! (`Host.touch`), so routing, ids, the touch budget, and core's recognisers all run as
//! for a real finger. Commands, separated by `;`, in points and milliseconds:
//!
//!     wait MS                     pause before the next command
//!     tap X Y                     one finger down and up
//!     drag X0 Y0 X1 Y1 MS         one finger moves in a line, then lifts
//!     pinch CX CY D0 D1 MS        two fingers spread from distance D0 to D1 about CX,CY
//!     rotate portrait|landscape   ask the scene to rotate
//!     type TEXT                   commit TEXT, up to five words, as the software keyboard
//!     mark TEXT                   set uncommitted TEXT with its caret at the end
//!     unmark                      commit the marked text in place
//!     key KEYSTROKE               press and release a hardware key, such as `cmd-a` or
//!                                 `backspace`, through the same path as a UIPress
//!
//! Resource sketch: the script expands once, during initialization, into at most
//! `event_count_max` timed events held in the host; playback claims nothing and runs one
//! event per main-queue callback. Release builds compile none of it.

const std = @import("std");
const builtin = @import("builtin");
const platform_mod = @import("platform.zig");
const Keystroke = @import("../../input/keystroke.zig").Keystroke;
const metal_host = @import("../macos/metal_host.zig");

const assert = std.debug.assert;

pub const enabled = builtin.mode == .debug;

const env_name = "GOOEY_PLAY";
const event_count_max: u32 = 512;
const motion_step_ms: u32 = 16;
const motion_step_count_max: u32 = 120;
const tap_hold_ms: u32 = 60;
const token_count_max: u32 = 6;

/// Where replayed input goes: the host's own touch and rotation paths.
pub const Sink = struct {
    context: *anyopaque,
    touch: *const fn (
        context: *anyopaque,
        phase: platform_mod.TouchPhase,
        key: usize,
        x: f64,
        y: f64,
    ) void,
    rotate: *const fn (context: *anyopaque, landscape: bool) void,
    /// `text` lives in the process environment, so it outlives playback.
    text: *const fn (context: *anyopaque, edit: Text, text: []const u8) void,
    key: *const fn (context: *anyopaque, down: bool, keystroke: Keystroke) void,
};

pub const Text = enum { commit, mark, unmark };

const Kind = enum {
    down,
    move,
    up,
    rotate_portrait,
    rotate_landscape,
    text,
    mark,
    unmark,
    key_down,
    key_up,
};

const Event = struct {
    /// Wait before this event, after the previous one.
    delay_ms: u32,
    kind: Kind,
    /// The synthetic finger: 1 for the first, 2 for a pinch's second.
    key: usize,
    x: f64,
    y: f64,
    /// The committed text of a `.text` event; empty otherwise.
    text: []const u8 = "",
    /// The key of a `.key_down` or `.key_up` event.
    keystroke: Keystroke = .{ .key = .unknown, .modifiers = .{} },
};

pub const Player = struct {
    sink: Sink,
    events: [event_count_max]Event,
    count: u32,
    next: u32,
    delay_pending_ms: u32,

    /// Expands `GOOEY_PLAY` into events; a malformed script is reported and plays nothing.
    pub noinline fn initInPlace(self: *Player, sink: Sink) void {
        assert(@intFromPtr(sink.context) != 0);
        self.sink = sink;
        self.count = 0;
        self.next = 0;
        self.delay_pending_ms = 0;
        const script = std.c.getenv(env_name) orelse return;
        self.parse(std.mem.sliceTo(script, 0)) catch |err| {
            std.log.err("iOS play: script rejected ({t}); nothing plays", .{err});
            self.count = 0;
            return;
        };
        std.log.info("iOS play: {d} events scripted", .{self.count});
        assert(self.count <= event_count_max);
    }

    /// Starts playback on the main queue; call once initialization ended.
    pub fn start(self: *Player) void {
        assert(self.next == 0);
        if (self.count == 0) return;
        self.scheduleNext();
    }

    fn scheduleNext(self: *Player) void {
        assert(self.next < self.count);
        const delay_ns = @as(u64, self.events[self.next].delay_ms) * std.time.ns_per_ms;
        metal_host.dispatchMainAfter(delay_ns, self, fire);
    }

    fn fire(context: ?*anyopaque) callconv(.c) void {
        const self: *Player = @ptrCast(@alignCast(context.?));
        assert(self.next < self.count);
        const event = self.events[self.next];
        self.next += 1;
        const sink = self.sink;
        switch (event.kind) {
            .down => sink.touch(sink.context, .began, event.key, event.x, event.y),
            .move => sink.touch(sink.context, .moved, event.key, event.x, event.y),
            .up => sink.touch(sink.context, .ended, event.key, event.x, event.y),
            .rotate_portrait => sink.rotate(sink.context, false),
            .rotate_landscape => sink.rotate(sink.context, true),
            .text => sink.text(sink.context, .commit, event.text),
            .mark => sink.text(sink.context, .mark, event.text),
            .unmark => sink.text(sink.context, .unmark, ""),
            .key_down => sink.key(sink.context, true, event.keystroke),
            .key_up => sink.key(sink.context, false, event.keystroke),
        }
        if (self.next < self.count) {
            self.scheduleNext();
        } else {
            std.log.info("iOS play: script finished after {d} events", .{self.count});
        }
    }

    fn parse(self: *Player, script: []const u8) !void {
        var commands = std.mem.tokenizeScalar(u8, script, ';');
        var command_count: u32 = 0;
        while (commands.next()) |command| : (command_count += 1) {
            if (command_count >= event_count_max) return error.ScriptTooLong;
            var tokens: [token_count_max][]const u8 = undefined;
            var token_count: u32 = 0;
            var words = std.mem.tokenizeScalar(u8, command, ' ');
            while (words.next()) |word| : (token_count += 1) {
                if (token_count == token_count_max) return error.TooManyArguments;
                tokens[token_count] = word;
            }
            if (token_count == 0) continue;
            try self.parseCommand(tokens[0..token_count]);
        }
    }

    fn parseCommand(self: *Player, tokens: []const []const u8) !void {
        assert(tokens.len > 0);
        const name = tokens[0];
        const args = tokens[1..];
        if (std.mem.eql(u8, name, "wait")) {
            const values = try numbers(1, args);
            self.delay_pending_ms +|= @intFromFloat(values[0]);
        } else if (std.mem.eql(u8, name, "tap")) {
            const values = try numbers(2, args);
            try self.push(.down, 1, values[0], values[1], 0);
            try self.push(.up, 1, values[0], values[1], tap_hold_ms);
        } else if (std.mem.eql(u8, name, "drag")) {
            const values = try numbers(5, args);
            try self.pushDrag(values);
        } else if (std.mem.eql(u8, name, "pinch")) {
            const values = try numbers(5, args);
            try self.pushPinch(values);
        } else if (std.mem.eql(u8, name, "rotate")) {
            if (args.len != 1) return error.ArgumentCount;
            const landscape = std.mem.eql(u8, args[0], "landscape");
            if (!landscape and !std.mem.eql(u8, args[0], "portrait")) return error.Orientation;
            try self.push(if (landscape) .rotate_landscape else .rotate_portrait, 0, 0, 0, 0);
        } else if (std.mem.eql(u8, name, "type")) {
            if (args.len == 0) return error.ArgumentCount;
            try self.push(.text, 0, 0, 0, 0);
            self.events[self.count - 1].text = joined(args);
        } else if (std.mem.eql(u8, name, "mark")) {
            if (args.len == 0) return error.ArgumentCount;
            try self.push(.mark, 0, 0, 0, 0);
            self.events[self.count - 1].text = joined(args);
        } else if (std.mem.eql(u8, name, "unmark")) {
            if (args.len != 0) return error.ArgumentCount;
            try self.push(.unmark, 0, 0, 0, 0);
        } else if (std.mem.eql(u8, name, "key")) {
            if (args.len != 1) return error.ArgumentCount;
            const keystroke = Keystroke.parse(args[0]) orelse return error.UnknownKey;
            try self.push(.key_down, 0, 0, 0, 0);
            self.events[self.count - 1].keystroke = keystroke;
            try self.push(.key_up, 0, 0, 0, tap_hold_ms);
            self.events[self.count - 1].keystroke = keystroke;
        } else {
            return error.UnknownCommand;
        }
    }

    fn pushDrag(self: *Player, values: [5]f64) !void {
        const steps = motionSteps(values[4]);
        try self.push(.down, 1, values[0], values[1], 0);
        for (1..steps + 1) |step| {
            const t = @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(steps));
            const x = values[0] + (values[2] - values[0]) * t;
            const y = values[1] + (values[3] - values[1]) * t;
            try self.push(.move, 1, x, y, motion_step_ms);
        }
        try self.push(.up, 1, values[2], values[3], 0);
    }

    fn pushPinch(self: *Player, values: [5]f64) !void {
        const center_x = values[0];
        const center_y = values[1];
        const steps = motionSteps(values[4]);
        try self.push(.down, 1, center_x - values[2] / 2, center_y, 0);
        try self.push(.down, 2, center_x + values[2] / 2, center_y, 0);
        for (1..steps + 1) |step| {
            const t = @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(steps));
            const half = (values[2] + (values[3] - values[2]) * t) / 2;
            try self.push(.move, 1, center_x - half, center_y, motion_step_ms);
            try self.push(.move, 2, center_x + half, center_y, 0);
        }
        try self.push(.up, 1, center_x - values[3] / 2, center_y, 0);
        try self.push(.up, 2, center_x + values[3] / 2, center_y, 0);
    }

    fn push(self: *Player, kind: Kind, key: usize, x: f64, y: f64, delay_ms: u32) !void {
        assert(self.count <= event_count_max);
        if (self.count == event_count_max) return error.ScriptTooLong;
        self.events[self.count] = .{
            .delay_ms = self.delay_pending_ms +| delay_ms,
            .kind = kind,
            .key = key,
            .x = x,
            .y = y,
        };
        self.delay_pending_ms = 0;
        self.count += 1;
    }
};

/// The script text from the first word through the last, spaces included. The words are
/// slices of one script, so the span between them is the original text.
fn joined(words: []const []const u8) []const u8 {
    assert(words.len > 0);
    const first = words[0];
    const last = words[words.len - 1];
    assert(@intFromPtr(last.ptr) >= @intFromPtr(first.ptr));
    const len = @intFromPtr(last.ptr) + last.len - @intFromPtr(first.ptr);
    return first.ptr[0..len];
}

fn motionSteps(duration_ms: f64) u32 {
    const steps: u32 = @intFromFloat(@max(duration_ms, 0) / motion_step_ms);
    const bounded = std.math.clamp(steps, 1, motion_step_count_max);
    assert(bounded >= 1);
    assert(bounded <= motion_step_count_max);
    return bounded;
}

fn numbers(comptime count: u32, args: []const []const u8) ![count]f64 {
    if (args.len != count) return error.ArgumentCount;
    var values: [count]f64 = undefined;
    for (args, &values) |arg, *value| {
        value.* = try std.fmt.parseFloat(f64, arg);
        if (!std.math.isFinite(value.*)) return error.NotFinite;
        if (value.* < 0) return error.Negative;
    }
    return values;
}

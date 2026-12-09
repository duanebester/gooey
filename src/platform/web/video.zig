const std = @import("std");
const imports = @import("imports.zig");
const media = @import("../../core/media.zig");
const limits_mod = @import("../../core/limits.zig");
const texture_slots = @import("../../core/texture_slots.zig");

const assert = std.debug.assert;

pub const Command = enum(u32) { play, pause, seek, seek_exact, volume };

pub const Players = struct {
    reports: [limits_mod.MAX_VIDEO_PLAYERS]?*media.Report,
    count: u8,

    pub fn init(self: *Players, count: u32) void {
        assert(count <= limits_mod.MAX_VIDEO_PLAYERS);
        self.reports = @splat(null);
        self.count = @intCast(count);
        if (count > 0) imports.videoCreatePlayers(count);
        assert(self.reports[0] == null);
    }

    pub fn service(self: *Players) media.Service {
        return .{ .context = self, .open = open, .command = command, .close = close };
    }

    pub fn report(self: *Players, index: u32, sample: *const Sample) void {
        assert(index < self.count);
        assert(sample.status <= @backingInt(media.Status.failed));
        const target = self.reports[index] orelse return;
        assert(target.player == index);
        if (sample.duration_s > 0) target.setDuration(sample.duration_s);
        if (sample.width > 0 and sample.height > 0) target.setSize(sample.width, sample.height, 0);
        target.setPosition(sample.position_s);
        target.setStatus(@fromBackingInt(@intCast(sample.status)));
        target.notify();
    }
};

pub const Sample = struct {
    status: u32,
    position_s: f64,
    duration_s: f64,
    width: u32,
    height: u32,
};

pub fn playerOf(handoff: texture_slots.Handoff) u32 {
    assert(handoff != texture_slots.handoff_none);
    assert(handoff <= limits_mod.MAX_VIDEO_PLAYERS);
    return @intCast(handoff - 1);
}

fn open(context: *anyopaque, index: u8, path: []const u8, report: *media.Report) ?usize {
    const self: *Players = @ptrCast(@alignCast(context));
    assert(index < self.count);
    assert(report.player == index);
    assert(self.reports[index] == null);
    if (!imports.videoOpen(index, path.ptr, @intCast(path.len))) return null;
    self.reports[index] = report;
    const handoff: texture_slots.Handoff = @as(usize, index) + 1;
    assert(playerOf(handoff) == index);
    return handoff;
}

fn command(context: *anyopaque, index: u8, value: media.Command) void {
    const self: *Players = @ptrCast(@alignCast(context));
    assert(index < self.count);
    assert(self.reports[index] != null);
    switch (value) {
        .play => imports.videoCommand(index, @backingInt(Command.play), 0),
        .pause => imports.videoCommand(index, @backingInt(Command.pause), 0),
        .seek => |seek| {
            const kind: Command = if (seek.exact) .seek_exact else .seek;
            imports.videoCommand(index, @backingInt(kind), seek.position_s);
        },
        .volume => |volume| imports.videoCommand(index, @backingInt(Command.volume), volume),
    }
}

fn close(context: *anyopaque, index: u8) void {
    const self: *Players = @ptrCast(@alignCast(context));
    assert(index < self.count);
    imports.videoClose(index);
    self.reports[index] = null;
    assert(self.reports[index] == null);
}

comptime {
    assert(@backingInt(media.Status.opening) == 0);
    assert(@backingInt(media.Status.ready) == 1);
    assert(@backingInt(media.Status.playing) == 2);
    assert(@backingInt(media.Status.paused) == 3);
    assert(@backingInt(media.Status.buffering) == 4);
    assert(@backingInt(media.Status.ended) == 5);
    assert(@backingInt(media.Status.failed) == 6);
    assert(@backingInt(Command.volume) == 4);
}

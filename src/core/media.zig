//! A window's video players. The platform decodes, plays audio, and keeps audio and video
//! in sync (AVFoundation on Apple platforms); the core owns the bounded player table,
//! claims each player's texture slot, sets the slot's display demand from the player's
//! state, and delivers status to the app's `on_status` handler.
//!
//! Threads. The main thread opens, commands, and closes players and routes their status.
//! Platform callbacks on any thread (property observers, the render thread's frame pull)
//! write a player's `Report` and announce it through the completion ring. A player keeps
//! at most one announcement in the ring: `Report.posted` stays set from the push until the
//! main thread takes the report, so `video_player_count_max` entries bound the ring use.
//!
//! Resource sketch: at most `MAX_VIDEO_PLAYERS` (8) players stored inline (8 x 64 B), one
//! texture slot each. Nothing is allocated here. Status costs one ring entry and one
//! handler call per announcement; the platform announces a playing video's position once
//! per whole second, so a playing video wakes the main thread at about 1 Hz.

const std = @import("std");
const limits_mod = @import("limits.zig");
const events = @import("events.zig");
const handler_mod = @import("handler.zig");
const texture_slots_mod = @import("texture_slots.zig");

const assert = std.debug.assert;
const TextureSlot = texture_slots_mod.TextureSlot;
const TextureSlots = texture_slots_mod.TextureSlots;
const Handoff = texture_slots_mod.Handoff;
const Handler = handler_mod.Handler;
const WakeService = @import("images.zig").WakeService;

/// An open player and the texture slot its frames fill. The generation catches a handle
/// used after `closeVideo`.
pub const Video = packed struct(u32) {
    player: u8,
    generation: u8,
    texture: TextureSlot,
};

pub const Status = enum(u8) {
    /// Loading; size and duration are not known yet.
    opening,
    /// Loaded and paused; size and duration are known.
    ready,
    playing,
    paused,
    /// Playback waits for data.
    buffering,
    /// Reached the end; `playVideo` starts again from the beginning.
    ended,
    /// Could not be opened or played, or its frames exceed `ResourceLimits.textures`.
    failed,
};

/// A snapshot of a player, delivered to its `on_status` handler. Snapshots coalesce: a
/// handler sees the latest state, not every transition in between.
pub const Event = struct {
    video: Video,
    status: Status,
    position_s: f64,
    duration_s: f64,
    width: u32,
    height: u32,
};

pub const Seek = struct {
    position_s: f64,
    /// Seek to the exact frame. Inexact seeks may land on a nearby keyframe and are much
    /// cheaper while a scrub slider moves.
    exact: bool,
};

pub const Command = union(enum) {
    play,
    pause,
    seek: Seek,
    /// Linear gain, 0 to 1.
    volume: f32,
};

/// The platform's players. Every call runs on the main thread.
pub const Service = struct {
    context: *anyopaque,
    /// Starts loading `path` into player `player`, which reports through `report`.
    /// Returns the handoff the render thread pulls frames through, or null, after logging
    /// why, when the platform refuses the path outright.
    open: *const fn (context: *anyopaque, player: u8, path: []const u8, report: *Report) ?Handoff,
    command: *const fn (context: *anyopaque, player: u8, command: Command) void,
    /// Stops the player and drops its item. No report arrives for it afterwards.
    close: *const fn (context: *anyopaque, player: u8) void,
};

/// What a platform player last reported, written from any thread.
pub const Report = struct {
    players: *Players,
    player: u8,
    status: std.atomic.Value(Status),
    position_ms: std.atomic.Value(u32),
    duration_ms: std.atomic.Value(u32),
    /// Width in the high 16 bits, height in the low 16; zero until known.
    size: std.atomic.Value(u32),
    posted: std.atomic.Value(bool),

    fn reset(self: *Report, players: *Players, player: u8) void {
        assert(player < limits_mod.MAX_VIDEO_PLAYERS);
        self.players = players;
        self.player = player;
        self.status = .init(.opening);
        self.position_ms = .init(0);
        self.duration_ms = .init(0);
        self.size = .init(0);
        self.posted = .init(false);
        assert(self.player == player);
    }

    pub fn setStatus(self: *Report, status: Status) void {
        self.status.store(status, .release);
    }

    pub fn setPosition(self: *Report, position_s: f64) void {
        self.position_ms.store(millisecondsOf(position_s), .release);
    }

    pub fn setDuration(self: *Report, duration_s: f64) void {
        self.duration_ms.store(millisecondsOf(duration_s), .release);
    }

    /// Frame size in pixels. Sizes beyond 16 bits are clamped so the core refuses them
    /// against `ResourceLimits.textures` rather than wrapping.
    pub fn setSize(self: *Report, width: u32, height: u32) void {
        comptime assert(limits_mod.MAX_TEXTURE_FRAME_DIMENSION < (1 << 16));
        const width_kept: u32 = @min(width, 0xffff);
        const height_kept: u32 = @min(height, 0xffff);
        self.size.store(width_kept << 16 | height_kept, .release);
    }

    /// Announces the report to the main thread unless an announcement is still waiting.
    pub fn notify(self: *Report) void {
        if (self.posted.swap(true, .acq_rel)) return;
        const players = self.players;
        assert(self.player < players.count_max);
        players.ring.pushVideo(self.player);
        if (players.wake) |wake| wake.wake(wake.context);
    }
};

pub const Error = error{VideoPlayersExhausted};

pub const Players = struct {
    players: [limits_mod.MAX_VIDEO_PLAYERS]Player,
    count_max: u8,
    ring: *events.CompletionRing,
    textures: *TextureSlots,
    service: ?Service,
    /// Wakes the main thread after a report is announced; bound with the window's wake.
    wake: ?WakeService,

    const Player = struct {
        open: bool,
        generation: u8,
        playing: bool,
        texture: TextureSlot,
        on_status: Handler,
        report: Report,
    };

    pub const Delivery = struct { handler: Handler, event: Event };

    pub fn init(
        self: *Players,
        limits: *const limits_mod.MediaLimits,
        ring: *events.CompletionRing,
        textures: *TextureSlots,
    ) void {
        assert(limits.check() == null);
        assert(limits.video_player_count_max <= textures.count_max);
        self.count_max = @intCast(limits.video_player_count_max);
        self.ring = ring;
        self.textures = textures;
        self.service = null;
        self.wake = null;
        for (&self.players, 0..) |*player, index| {
            player.open = false;
            player.generation = 0;
            player.playing = false;
            player.report.reset(self, @intCast(index));
        }
        assert(self.openCount() == 0);
    }

    /// Opens `path` in a free player and claims its texture slot. Status, including a
    /// failure to load, arrives through `on_status`. Exhaustion is a capacity-planning
    /// error, so it panics.
    pub fn open(self: *Players, path: []const u8, on_status: Handler) Video {
        return self.openChecked(path, on_status) catch std.debug.panic("media pool 'video " ++
            "players' exhausted: capacity {d}, {d} open, 1 requested. Raise " ++
            "ResourceLimits.media.video_player_count_max.", .{ self.count_max, self.count_max });
    }

    pub fn openChecked(self: *Players, path: []const u8, on_status: Handler) Error!Video {
        assert(path.len > 0);
        assert(on_status.target.isRoot());
        const service = self.service orelse std.debug.panic("effects.openVideo: this " ++
            "platform has no video service (macOS and iOS only).", .{});
        const index = self.freePlayer() orelse return error.VideoPlayersExhausted;
        const player = &self.players[index];
        player.texture = self.textures.claim();
        player.open = true;
        player.playing = false;
        player.on_status = on_status;
        player.report.reset(self, index);
        const video: Video = .{
            .player = index,
            .generation = player.generation,
            .texture = player.texture,
        };
        if (service.open(service.context, index, path, &player.report)) |handoff| {
            self.textures.publish(player.texture, handoff);
        } else {
            player.report.setStatus(.failed);
            player.report.notify();
        }
        assert(self.playerOf(video) == player);
        return video;
    }

    pub fn play(self: *Players, video: Video) void {
        const player = self.playerOf(video);
        self.command(video, .play);
        player.playing = true;
        self.setDemand(player, .streaming);
    }

    pub fn pause(self: *Players, video: Video) void {
        const player = self.playerOf(video);
        self.command(video, .pause);
        player.playing = false;
        // The frame on screen is the one at the pause instant, so nothing new is due.
        self.setDemand(player, .idle);
    }

    /// Pauses every playing player, as an app moving to the background must. Each
    /// reports `paused` to its handler, so the app's controls follow.
    pub fn pauseAll(self: *Players) void {
        assert(self.count_max <= self.players.len);
        if (self.service == null) return;
        for (self.players[0..self.count_max], 0..) |*player, index| {
            if (!player.open) continue;
            if (!player.playing) continue;
            self.pause(.{
                .player = @intCast(index),
                .generation = player.generation,
                .texture = player.texture,
            });
        }
        assert(!self.textures.demanded());
    }

    pub fn seek(self: *Players, video: Video, target: Seek) void {
        assert(std.math.isFinite(target.position_s));
        assert(target.position_s >= 0);
        const player = self.playerOf(video);
        self.command(video, .{ .seek = target });
        player.report.setPosition(target.position_s);
        // A paused player shows the frame at the new position once it decodes.
        if (!player.playing) self.setDemand(player, .once);
    }

    pub fn setVolume(self: *Players, video: Video, volume: f32) void {
        assert(volume >= 0);
        assert(volume <= 1);
        self.command(video, .{ .volume = volume });
    }

    /// Stops the player and frees its slot. Waits at most one frame pull for the render
    /// thread to stop using the player's handoff.
    pub fn close(self: *Players, video: Video) void {
        const player = self.playerOf(video);
        const service = self.service.?;
        self.textures.withdraw(player.texture);
        service.close(service.context, video.player);
        self.textures.release(player.texture);
        player.open = false;
        player.playing = false;
        player.generation +%= 1;
        assert(!player.open);
    }

    /// Main thread, in the drain: takes player `index`'s report. Returns null for a
    /// player closed since it posted.
    pub fn take(self: *Players, index: u8) ?Delivery {
        assert(index < self.count_max);
        const player = &self.players[index];
        player.report.posted.store(false, .release);
        if (!player.open) return null;
        var event = self.snapshot(index);
        if (event.width > 0) event.status = self.admitSize(player, &event);
        switch (event.status) {
            .ready => if (!player.playing) self.setDemand(player, .once),
            .ended, .failed => {
                player.playing = false;
                self.setDemand(player, .idle);
            },
            .opening, .playing, .paused, .buffering => {},
        }
        assert(event.video.player == index);
        return .{ .handler = player.on_status, .event = event };
    }

    pub fn openCount(self: *const Players) u32 {
        var count: u32 = 0;
        for (self.players[0..self.count_max]) |*player| count += @intFromBool(player.open);
        assert(count <= self.count_max);
        return count;
    }

    fn snapshot(self: *Players, index: u8) Event {
        const player = &self.players[index];
        assert(player.open);
        const report = &player.report;
        const size = report.size.load(.acquire);
        return .{
            .video = .{
                .player = index,
                .generation = player.generation,
                .texture = player.texture,
            },
            .status = report.status.load(.acquire),
            .position_s = @as(f64, @floatFromInt(report.position_ms.load(.acquire))) / 1000,
            .duration_s = @as(f64, @floatFromInt(report.duration_ms.load(.acquire))) / 1000,
            .width = size >> 16,
            .height = size & 0xffff,
        };
    }

    /// Sizes the texture slot for the frames, or fails the player when they exceed the
    /// window's texture budget: the renderer would refuse every frame.
    fn admitSize(self: *Players, player: *Player, event: *const Event) Status {
        assert(event.width > 0);
        if (event.height == 0) return event.status;
        const textures = self.textures;
        if (event.width <= textures.width_max and event.height <= textures.height_max) {
            self.textures.setContentSize(player.texture, event.width, event.height);
            return event.status;
        }
        std.log.warn("video player {d}: frames are {d}x{d}, above ResourceLimits.textures " ++
            "frame_width_max x frame_height_max ({d}x{d}); the video fails.", .{
            event.video.player,
            event.width,
            event.height,
            textures.width_max,
            textures.height_max,
        });
        return .failed;
    }

    fn command(self: *Players, video: Video, value: Command) void {
        assert(video.player < self.count_max);
        const service = self.service.?;
        service.command(service.context, video.player, value);
    }

    fn setDemand(self: *Players, player: *Player, demand: texture_slots_mod.Demand) void {
        assert(player.open);
        // A refused open never published a handoff; nothing will arrive to show.
        if (self.textures.handoffAt(player.texture.index) == texture_slots_mod.handoff_none) {
            return;
        }
        self.textures.setDemand(player.texture, demand);
    }

    fn freePlayer(self: *const Players) ?u8 {
        assert(self.count_max <= self.players.len);
        for (self.players[0..self.count_max], 0..) |*player, index| {
            if (!player.open) return @intCast(index);
        }
        assert(self.openCount() == self.count_max);
        return null;
    }

    /// Asserts `video` names an open player of its current generation. A stale handle is
    /// a programmer error: the player was closed and may already play another file.
    fn playerOf(self: *Players, video: Video) *Player {
        assert(video.player < self.count_max);
        const player = &self.players[video.player];
        if (!player.open or player.generation != video.generation) {
            std.debug.panic("video player {d} generation {d} used after closeVideo.", .{
                video.player,
                video.generation,
            });
        }
        assert(player.texture == video.texture);
        return player;
    }
};

fn millisecondsOf(seconds: f64) u32 {
    if (!std.math.isFinite(seconds)) return 0;
    if (seconds <= 0) return 0;
    const ms = @round(seconds * 1000);
    if (ms >= std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intFromFloat(ms);
}

const TestService = struct {
    opened: u32 = 0,
    closed: u32 = 0,
    refuse: bool = false,
    last: ?Command = null,

    fn service(self: *TestService) Service {
        return .{ .context = self, .open = openFn, .command = commandFn, .close = closeFn };
    }

    fn openFn(context: *anyopaque, player: u8, path: []const u8, report: *Report) ?Handoff {
        const self: *TestService = @ptrCast(@alignCast(context));
        assert(path.len > 0);
        assert(report.player == player);
        if (self.refuse) return null;
        self.opened += 1;
        return 0x1000 + @as(Handoff, player);
    }

    fn commandFn(context: *anyopaque, _: u8, value: Command) void {
        const self: *TestService = @ptrCast(@alignCast(context));
        self.last = value;
    }

    fn closeFn(context: *anyopaque, _: u8) void {
        const self: *TestService = @ptrCast(@alignCast(context));
        self.closed += 1;
    }
};

const TestWindow = struct {
    ring: events.CompletionRing,
    textures: TextureSlots,
    players: Players,
    fake: TestService,

    fn init(self: *TestWindow, player_count: u32, slot_count: u8) !void {
        try self.ring.initInPlace(std.testing.allocator, .{
            .count_max = 16,
            .dialog_count_max = 1,
            .dialog_path_bytes_max = 8,
            .io = std.testing.io,
        });
        var texture_limits = limits_mod.TextureLimits.video_1080p;
        texture_limits.slot_count_max = slot_count;
        self.textures.init(&texture_limits);
        self.players.init(&.{ .video_player_count_max = player_count }, &self.ring, &self.textures);
        self.fake = .{};
        self.players.service = self.fake.service();
    }

    /// Drains the ring the way the window's drain does; returns the announced players.
    fn drain(self: *TestWindow) !u16 {
        var queue: events.EventQueue = undefined;
        try queue.initInPlace(std.testing.allocator, .{
            .event_count_max = 4,
            .text_bytes_max = 8,
            .dialog_count_max = 1,
            .dialog_path_bytes_max = 8,
        });
        defer queue.deinit(std.testing.allocator);
        var image: ?events.ImageDecoded = null;
        var job_entries: [16]events.JobEntry = undefined;
        var jobs: events.JobInbox = .{ .entries = &job_entries, .count = 0 };
        var actions: events.A11yActions = .{};
        var videos: u16 = 0;
        self.ring.drainInto(&queue, &image, &jobs, &actions, &videos);
        return videos;
    }
};

const test_handler: Handler = .{
    .invoke = struct {
        fn invoke(_: *anyopaque, _: handler_mod.Target, _: u64, _: *handler_mod.Effects) void {}
    }.invoke,
    .target = .{ .type_id = 1, .slot = handler_mod.Target.slot_root, .generation = 0 },
    .arg = 0,
};

test "video players fill exactly, refuse one more, and reuse a closed player" {
    // Each player claims a texture slot; closing frees both, and the reopened handle has
    // a new generation so the old one is caught.
    var window: TestWindow = undefined;
    try window.init(2, 3);
    defer window.ring.deinit(std.testing.allocator);
    const first = try window.players.openChecked("a.mp4", test_handler);
    const second = try window.players.openChecked("b.mp4", test_handler);
    try std.testing.expectEqual(@as(u32, 2), window.players.openCount());
    try std.testing.expect(first.texture.index != second.texture.index);
    try std.testing.expectError(error.VideoPlayersExhausted, window.players.openChecked(
        "c.mp4",
        test_handler,
    ));
    window.players.close(first);
    try std.testing.expectEqual(@as(u32, 1), window.fake.closed);
    const again = try window.players.openChecked("c.mp4", test_handler);
    try std.testing.expectEqual(first.player, again.player);
    try std.testing.expectEqual(first.generation +% 1, again.generation);
    try std.testing.expectEqual(@as(u32, 3), window.fake.opened);
    try std.testing.expectEqual(@as(u32, 2), window.players.openCount());
}

test "reports coalesce into one ring entry per player until taken" {
    var window: TestWindow = undefined;
    try window.init(2, 2);
    defer window.ring.deinit(std.testing.allocator);
    const video = window.players.open("a.mp4", test_handler);
    const report = &window.players.players[video.player].report;
    report.setStatus(.ready);
    report.notify();
    report.setPosition(1.5);
    report.notify();
    try std.testing.expectEqual(@as(u16, 1) << @intCast(video.player), try window.drain());
    // Until the main thread takes the report, further notifies post nothing.
    report.notify();
    try std.testing.expectEqual(@as(u16, 0), try window.drain());
    const delivery = window.players.take(video.player).?;
    try std.testing.expectEqual(Status.ready, delivery.event.status);
    try std.testing.expectEqual(@as(f64, 1.5), delivery.event.position_s);
    report.notify();
    try std.testing.expectEqual(@as(u16, 1) << @intCast(video.player), try window.drain());
}

test "player state drives texture demand and frame size admission" {
    var window: TestWindow = undefined;
    try window.init(1, 1);
    defer window.ring.deinit(std.testing.allocator);
    const video = window.players.open("a.mp4", test_handler);
    const report = &window.players.players[video.player].report;
    try std.testing.expect(!window.textures.demanded());
    report.setStatus(.ready);
    report.setSize(1920, 1080);
    report.notify();
    _ = window.players.take(video.player).?;
    // Ready and paused: one frame is due, then the link may park.
    try std.testing.expectEqual(texture_slots_mod.Demand.once, window.textures.demandAt(0));
    try std.testing.expectEqual([2]u32{ 1920, 1080 }, window.textures.contentSize(video.texture).?);
    window.players.play(video);
    try std.testing.expect(window.fake.last.? == .play);
    try std.testing.expectEqual(texture_slots_mod.Demand.streaming, window.textures.demandAt(0));
    window.players.play(video);
    window.players.pauseAll();
    try std.testing.expect(window.fake.last.? == .pause);
    try std.testing.expect(!window.textures.demanded());
    window.players.seek(video, .{ .position_s = 2, .exact = true });
    try std.testing.expectEqual(texture_slots_mod.Demand.once, window.textures.demandAt(0));
    // One pixel past the 1080p budget fails the video and stops demand.
    report.setStatus(.playing);
    report.setSize(1920, 1081);
    const delivery = window.players.take(video.player).?;
    try std.testing.expectEqual(Status.failed, delivery.event.status);
    try std.testing.expect(!window.textures.demanded());
}

test "a refused open reports failure and never demands frames" {
    var window: TestWindow = undefined;
    try window.init(1, 1);
    defer window.ring.deinit(std.testing.allocator);
    window.fake.refuse = true;
    const video = window.players.open("missing.mp4", test_handler);
    try std.testing.expectEqual(@as(u16, 1), try window.drain());
    const delivery = window.players.take(video.player).?;
    try std.testing.expectEqual(Status.failed, delivery.event.status);
    window.players.play(video);
    try std.testing.expect(!window.textures.demanded());
    window.players.close(video);
    try std.testing.expectEqual(@as(u32, 0), window.players.openCount());
}

test "millisecondsOf clamps non-finite, negative, and huge positions" {
    try std.testing.expectEqual(@as(u32, 0), millisecondsOf(std.math.nan(f64)));
    try std.testing.expectEqual(@as(u32, 0), millisecondsOf(-1));
    try std.testing.expectEqual(@as(u32, 1_500), millisecondsOf(1.5));
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), millisecondsOf(1e12));
}

const std = @import("std");
const limits_mod = @import("limits.zig");
const handler_mod = @import("handler.zig");
const texture_slots_mod = @import("texture_slots.zig");

const assert = std.debug.assert;
const TextureSlot = texture_slots_mod.TextureSlot;
const TextureSlots = texture_slots_mod.TextureSlots;
const Handoff = texture_slots_mod.Handoff;
const Handler = handler_mod.Handler;
const WakeService = @import("images.zig").WakeService;

pub const Video = packed struct(u32) {
    player: u8,
    generation: u8,
    texture: TextureSlot,
};

pub const Status = enum(u8) {
    opening,
    ready,
    playing,
    paused,
    buffering,
    ended,
    failed,
};

pub const Event = struct {
    video: Video,
    status: Status,
    position_s: f64,
    duration_s: f64,
    width: u32,
    height: u32,
    quarter_turns: u2,
};

pub const Seek = struct {
    position_s: f64,
    exact: bool,
};

pub const Command = union(enum) {
    play,
    pause,
    seek: Seek,
    volume: f32,
};

pub const Service = struct {
    context: *anyopaque,
    open: *const fn (context: *anyopaque, player: u8, path: []const u8, report: *Report) ?Handoff,
    command: *const fn (context: *anyopaque, player: u8, command: Command) void,
    close: *const fn (context: *anyopaque, player: u8) void,
};

pub const Report = struct {
    players: *Players,
    player: u8,
    status: std.atomic.Value(Status) = .init(.opening),
    position_ms: std.atomic.Value(u32) = .init(0),
    duration_ms: std.atomic.Value(u32) = .init(0),
    size: std.atomic.Value(u32) = .init(0),

    fn reset(self: *Report) void {
        assert(self.player < self.players.count_max);
        self.status.store(.opening, .monotonic);
        self.position_ms.store(0, .monotonic);
        self.duration_ms.store(0, .monotonic);
        self.size.store(0, .monotonic);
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

    pub fn setSize(self: *Report, width: u32, height: u32, quarter_turns: u2) void {
        comptime assert(limits_mod.MAX_TEXTURE_FRAME_DIMENSION < size_dimension_max);
        const width_kept: u32 = @min(width, size_dimension_max);
        const height_kept: u32 = @min(height, size_dimension_max);
        self.size.store(width_kept << 17 | height_kept << 2 | quarter_turns, .release);
    }

    pub fn notify(self: *Report) void {
        const players = self.players;
        assert(self.player < players.count_max);
        const bit = @as(u16, 1) << @intCast(self.player);
        if (players.pending_mask.fetchOr(bit, .acq_rel) & bit != 0) return;
        if (players.wake) |wake| wake.wake(wake.context);
    }
};

pub const Error = error{VideoPlayersExhausted};

const size_dimension_max: u32 = 0x7fff;

pub const Players = struct {
    players: [limits_mod.MAX_VIDEO_PLAYERS]Player,
    count_max: u8,
    pending_mask: std.atomic.Value(u16),
    textures: *TextureSlots,
    service: ?Service,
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
        textures: *TextureSlots,
    ) void {
        assert(limits.check() == null);
        assert(limits.video_player_count_max <= textures.count_max);
        comptime assert(limits_mod.MAX_VIDEO_PLAYERS < @bitSizeOf(u16));
        self.count_max = @intCast(limits.video_player_count_max);
        self.pending_mask = .init(0);
        self.textures = textures;
        self.service = null;
        self.wake = null;
        for (&self.players, 0..) |*player, index| {
            player.open = false;
            player.generation = 0;
            player.playing = false;
            player.report = .{ .players = self, .player = @intCast(index) };
        }
        assert(self.openCount() == 0);
    }

    pub fn open(self: *Players, path: []const u8, on_status: Handler) Video {
        return self.openChecked(path, on_status) catch std.debug.panic("media pool 'video " ++
            "players' exhausted: capacity {d}, {d} open, 1 requested. Raise " ++
            "ResourceLimits.media.video_player_count_max.", .{ self.count_max, self.count_max });
    }

    pub fn openChecked(self: *Players, path: []const u8, on_status: Handler) Error!Video {
        assert(path.len > 0);
        assert(on_status.target.isRoot());
        const service = self.service orelse std.debug.panic("effects.openVideo: this " ++
            "platform has no video service (macOS, iOS, and web only).", .{});
        const index = self.freePlayer() orelse return error.VideoPlayersExhausted;
        const player = &self.players[index];
        player.texture = self.textures.claim();
        player.open = true;
        player.playing = false;
        player.on_status = on_status;
        player.report.reset();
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
        self.setDemand(player, .idle);
    }

    pub fn pauseAll(self: *Players) void {
        assert(self.count_max <= self.players.len);
        if (self.service == null) return;
        for (self.players[0..self.count_max], 0..) |*player, index| {
            if (!player.open) continue;
            if (player.playing) {
                self.pause(.{
                    .player = @intCast(index),
                    .generation = player.generation,
                    .texture = player.texture,
                });
            } else {
                self.setDemand(player, .idle);
            }
        }
        assert(!self.textures.demanded());
    }

    pub fn seek(self: *Players, video: Video, target: Seek) void {
        assert(std.math.isFinite(target.position_s));
        assert(target.position_s >= 0);
        const player = self.playerOf(video);
        self.command(video, .{ .seek = target });
        player.report.setPosition(target.position_s);
        if (!player.playing) self.setDemand(player, .once);
    }

    pub fn setVolume(self: *Players, video: Video, volume: f32) void {
        assert(volume >= 0);
        assert(volume <= 1);
        self.command(video, .{ .volume = volume });
    }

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

    pub fn take(self: *Players, index: u8) ?Delivery {
        assert(index < self.count_max);
        const player = &self.players[index];
        const bit = @as(u16, 1) << @intCast(index);
        if (self.pending_mask.fetchAnd(~bit, .acq_rel) & bit == 0) return null;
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
        const quarter_turns: u2 = @truncate(size);
        const encoded_width = size >> 17;
        const encoded_height = (size >> 2) & size_dimension_max;
        const odd = quarter_turns & 1 == 1;
        return .{
            .video = .{
                .player = index,
                .generation = player.generation,
                .texture = player.texture,
            },
            .status = report.status.load(.acquire),
            .position_s = @as(f64, @floatFromInt(report.position_ms.load(.acquire))) / 1000,
            .duration_s = @as(f64, @floatFromInt(report.duration_ms.load(.acquire))) / 1000,
            .width = if (odd) encoded_height else encoded_width,
            .height = if (odd) encoded_width else encoded_height,
            .quarter_turns = quarter_turns,
        };
    }

    fn admitSize(self: *Players, player: *Player, event: *const Event) Status {
        assert(event.width > 0);
        if (event.height == 0) return event.status;
        const textures = self.textures;
        const odd = event.quarter_turns & 1 == 1;
        const encoded_width = if (odd) event.height else event.width;
        const encoded_height = if (odd) event.width else event.height;
        if (encoded_width <= textures.width_max and encoded_height <= textures.height_max) {
            textures.setContentSize(player.texture, event.width, event.height, event.quarter_turns);
            return event.status;
        }
        std.log.warn("video player {d}: frames are {d}x{d}, above ResourceLimits.textures " ++
            "frame_width_max x frame_height_max ({d}x{d}); the video fails.", .{
            event.video.player,
            encoded_width,
            encoded_height,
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
    textures: TextureSlots,
    players: Players,
    fake: TestService,

    fn init(self: *TestWindow, options: struct {
        player_count: u32,
        slot_count: u8,
        textures: *const limits_mod.TextureLimits = &limits_mod.TextureLimits.video_1080p,
    }) void {
        var texture_limits = options.textures.*;
        texture_limits.slot_count_max = options.slot_count;
        self.textures.init(&texture_limits);
        self.players.init(&.{ .video_player_count_max = options.player_count }, &self.textures);
        self.fake = .{};
        self.players.service = self.fake.service();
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
    var window: TestWindow = undefined;
    window.init(.{ .player_count = 2, .slot_count = 3 });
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

test "reports coalesce without clearing another player's report" {
    var window: TestWindow = undefined;
    window.init(.{ .player_count = 2, .slot_count = 2 });
    const video = window.players.open("a.mp4", test_handler);
    const other = window.players.open("b.mp4", test_handler);
    const report = &window.players.players[video.player].report;
    report.setStatus(.ready);
    report.notify();
    window.players.players[other.player].report.notify();
    report.setPosition(1.5);
    report.notify();
    const delivery = window.players.take(video.player).?;
    try std.testing.expectEqual(Status.ready, delivery.event.status);
    try std.testing.expectEqual(@as(f64, 1.5), delivery.event.position_s);
    try std.testing.expect(window.players.take(video.player) == null);
    try std.testing.expectEqual(other, window.players.take(other.player).?.event.video);
    report.notify();
    try std.testing.expect(window.players.take(video.player) != null);
}

test "reopening a player reuses its pending announcement" {
    var window: TestWindow = undefined;
    window.init(.{ .player_count = 1, .slot_count = 1 });
    window.fake.refuse = true;
    var video = window.players.open("first.mp4", test_handler);
    for (0..16) |_| {
        window.players.close(video);
        video = window.players.open("missing.mp4", test_handler);
    }
    const delivery = window.players.take(video.player).?;
    try std.testing.expectEqual(video, delivery.event.video);
    try std.testing.expectEqual(Status.failed, delivery.event.status);
    try std.testing.expect(window.players.take(video.player) == null);
}

test "player state drives texture demand and frame size admission" {
    var window: TestWindow = undefined;
    window.init(.{
        .player_count = 1,
        .slot_count = 1,
        .textures = &limits_mod.ResourceLimits.video_4k.textures,
    });
    const video = window.players.open("a.mp4", test_handler);
    const report = &window.players.players[video.player].report;
    try std.testing.expect(!window.textures.demanded());
    report.setStatus(.ready);
    report.setSize(4096, 2160, 0);
    report.notify();
    _ = window.players.take(video.player).?;
    try std.testing.expectEqual(texture_slots_mod.Demand.once, window.textures.demandAt(0));
    try std.testing.expectEqual([2]u32{ 4096, 2160 }, window.textures.contentSize(video.texture).?);
    window.players.play(video);
    try std.testing.expect(window.fake.last.? == .play);
    try std.testing.expectEqual(texture_slots_mod.Demand.streaming, window.textures.demandAt(0));
    window.players.play(video);
    window.players.pauseAll();
    try std.testing.expect(window.fake.last.? == .pause);
    try std.testing.expect(!window.textures.demanded());
    window.players.seek(video, .{ .position_s = 1, .exact = true });
    try std.testing.expectEqual(texture_slots_mod.Demand.once, window.textures.demandAt(0));
    window.players.pauseAll();
    try std.testing.expect(!window.textures.demanded());
    for ([_][2]u32{ .{ 4097, 2160 }, .{ 4096, 2161 } }) |size| {
        window.players.seek(video, .{ .position_s = 2, .exact = true });
        try std.testing.expectEqual(texture_slots_mod.Demand.once, window.textures.demandAt(0));
        report.setStatus(.playing);
        report.setSize(size[0], size[1], 0);
        report.notify();
        const delivery = window.players.take(video.player).?;
        try std.testing.expectEqual(Status.failed, delivery.event.status);
        try std.testing.expect(!window.textures.demanded());
    }
}

test "a refused open reports failure and never demands frames" {
    var window: TestWindow = undefined;
    window.init(.{ .player_count = 1, .slot_count = 1 });
    window.fake.refuse = true;
    const video = window.players.open("missing.mp4", test_handler);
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

test "a rotated video is admitted by its encoded size and reports its display size" {
    var window: TestWindow = undefined;
    window.init(.{ .player_count = 1, .slot_count = 1 });
    const video = window.players.open("portrait.mp4", test_handler);
    const report = &window.players.players[video.player].report;
    report.setStatus(.ready);
    report.setSize(1920, 1080, 1);
    report.notify();
    const delivery = window.players.take(video.player).?;
    try std.testing.expectEqual(Status.ready, delivery.event.status);
    try std.testing.expectEqual(@as(u32, 1080), delivery.event.width);
    try std.testing.expectEqual(@as(u32, 1920), delivery.event.height);
    try std.testing.expectEqual([2]u32{ 1080, 1920 }, window.textures.contentSize(video.texture).?);
    try std.testing.expectEqual(@as(u2, 1), window.textures.quarterTurns(video.texture));
}

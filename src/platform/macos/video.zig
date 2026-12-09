const std = @import("std");
const builtin = @import("builtin");
const objc = @import("objc");
const limits_mod = @import("../../core/limits.zig");
const media = @import("../../core/media.zig");
const texture_slots = @import("../../core/texture_slots.zig");
const texture_planes = @import("metal/texture_planes.zig");

const assert = std.debug.assert;

pub const CMTime = extern struct { value: i64, timescale: i32, flags: u32, epoch: i64 };
const CGSize = extern struct { width: f64, height: f64 };
const CGAffineTransform = extern struct { a: f64, b: f64, c: f64, d: f64, tx: f64, ty: f64 };
const CVPixelBufferRef = texture_planes.CVPixelBufferRef;

extern "c" fn CMTimeGetSeconds(time: CMTime) f64;
extern "c" fn CMTimeMakeWithSeconds(seconds: f64, preferred_timescale: i32) CMTime;
extern "c" var kCVPixelBufferPixelFormatTypeKey: objc.c.id;
extern "c" var kCVPixelBufferMetalCompatibilityKey: objc.c.id;
extern "c" var AVPlayerItemDidPlayToEndTimeNotification: objc.c.id;
extern "c" var AVAudioSessionCategoryPlayback: objc.c.id;
extern "c" var AVMediaTypeVideo: objc.c.id;

const time_zero: CMTime = .{ .value = 0, .timescale = 1, .flags = 1, .epoch = 0 };
const time_infinity: CMTime = .{ .value = 0, .timescale = 0, .flags = 1 | 4, .epoch = 0 };
const seek_timescale: i32 = 600;

const item_status_ready: c_long = 1;
const item_status_failed: c_long = 2;
const control_paused: c_long = 0;
const control_waiting: c_long = 1;
const control_playing: c_long = 2;
const kvo_new: c_ulong = 0x01;

pub const path_bytes_max: u32 = 1023;

const activity_video_playback: u64 = 0x00FFFFFF | (@as(u64, 1) << 20) | (@as(u64, 1) << 40);

const stall_recover_threshold_s: u8 = 2;
const stall_recover_cooldown_s: u8 = 5;

const StallTracker = struct {
    last_frames_pulled: u32 = 0,
    last_time_ms: u32 = 0,
    stall_seconds: u8 = 0,
    cooldown_s: u8 = 0,

    fn reset(self: *StallTracker, frames_pulled: u32) void {
        self.last_frames_pulled = frames_pulled;
        self.last_time_ms = 0;
        self.stall_seconds = 0;
        self.cooldown_s = 0;
    }

    const Sample = struct {
        frames_pulled: u32,
        time_ms: u32,
        playing_status: bool,
        at_end: bool,
    };

    fn step(self: *StallTracker, sample: Sample) bool {
        assert(self.cooldown_s <= stall_recover_cooldown_s);
        const progressed = sample.frames_pulled != self.last_frames_pulled or
            sample.time_ms != self.last_time_ms;
        if (progressed or !sample.playing_status or sample.at_end) {
            self.last_frames_pulled = sample.frames_pulled;
            self.last_time_ms = sample.time_ms;
            self.stall_seconds = 0;
            self.cooldown_s = 0;
            return false;
        }
        self.stall_seconds +|= 1;
        if (self.cooldown_s > 0) {
            self.cooldown_s -= 1;
            return false;
        }
        if (self.stall_seconds < stall_recover_threshold_s) return false;
        self.cooldown_s = stall_recover_cooldown_s;
        return true;
    }

    fn consumeWakeNudge(self: *StallTracker, playing_status: bool) bool {
        assert(self.cooldown_s <= stall_recover_cooldown_s);
        const needs_nudge = self.stall_seconds > 0 or !playing_status;
        if (!needs_nudge) return false;
        self.stall_seconds = 0;
        self.cooldown_s = stall_recover_cooldown_s;
        return true;
    }
};

const Player = struct {
    player: objc.Object,
    output: objc.Object,
    observer: objc.Object,
    item: ?objc.Object,
    report: ?*media.Report,
    ended: std.atomic.Value(bool),
    readied: std.atomic.Value(bool),
    second_reported: std.atomic.Value(u32),
    frames_pulled: std.atomic.Value(u32),
    playing_requested: bool,
    recovering: bool,
    stall: StallTracker,
    owner: *Players,
    index: u8,
};

pub const Players = struct {
    players: [limits_mod.MAX_VIDEO_PLAYERS]Player,
    count: u8,
    sleep_activity: ?objc.Object,
    idle_timer_disabled: bool,
    sleep_dirty: std.atomic.Value(bool),

    pub fn init(self: *Players, count: u32) !void {
        assert(count <= limits_mod.MAX_VIDEO_PLAYERS);
        self.count = 0;
        self.sleep_activity = null;
        self.idle_timer_disabled = false;
        self.sleep_dirty = .init(false);
        if (count == 0) return;
        if (builtin.os.tag == .ios) setPlaybackSession();
        const observer_class = try observerClass();
        const attributes = outputAttributes();
        errdefer self.deinit();
        while (self.count < count) : (self.count += 1) {
            try initPlayer(
                self,
                &self.players[self.count],
                self.count,
                observer_class,
                attributes,
            );
        }
        assert(self.count == count);
    }

    pub fn deinit(self: *Players) void {
        assert(self.count <= self.players.len);
        for (self.players[0..self.count], 0..) |*player, index| {
            close(self, @intCast(index));
            assert(player.report == null);
            player.player.msgSend(void, "removeObserver:forKeyPath:", .{
                player.observer.value,
                nsString("timeControlStatus"),
            });
            player.player.release();
            player.output.release();
            player.observer.release();
        }
        self.count = 0;
        self.syncDisplaySleep(false);
    }

    pub fn service(self: *Players) media.Service {
        return .{ .context = self, .open = open, .command = command, .close = close };
    }

    pub fn producer(self: *Players) texture_planes.Producer {
        return .{ .context = self, .copy_frame = copyFrame };
    }

    pub fn pollPlayback(self: *Players, link_stalled: bool) void {
        assert(self.count <= self.players.len);
        for (self.players[0..self.count]) |*player| {
            pollOnePlayer(player, link_stalled);
        }
        self.syncDisplaySleep(self.anyPlaying());
    }

    pub fn recoverAfterWake(self: *Players) void {
        assert(self.count <= self.players.len);
        for (self.players[0..self.count]) |*player| {
            if (player.item == null or !player.playing_requested) continue;
            if (player.ended.load(.acquire)) continue;
            const control = player.player.msgSend(c_long, "timeControlStatus", .{});
            if (player.stall.consumeWakeNudge(control == control_playing)) {
                nudgeStalledPlayer(player);
            }
        }
    }

    pub fn syncSleepIfDirty(self: *Players) void {
        assert(self.count <= self.players.len);
        if (!self.sleep_dirty.swap(false, .acq_rel)) return;
        self.syncDisplaySleep(self.anyPlaying());
    }

    fn anyPlaying(self: *const Players) bool {
        assert(self.count <= self.players.len);
        for (self.players[0..self.count]) |*player| {
            if (player.item == null or !player.playing_requested) continue;
            if (!player.ended.load(.acquire)) return true;
        }
        return false;
    }

    fn syncDisplaySleep(self: *Players, playing: bool) void {
        if (comptime builtin.os.tag == .ios) {
            if (self.idle_timer_disabled == playing) return;
            const app = objc.getClass("UIApplication").?.msgSend(
                objc.Object,
                "sharedApplication",
                .{},
            );
            app.msgSend(void, "setIdleTimerDisabled:", .{playing});
            self.idle_timer_disabled = playing;
            return;
        }
        const info = objc.getClass("NSProcessInfo").?.msgSend(objc.Object, "processInfo", .{});
        if (playing and self.sleep_activity == null) {
            const token = info.msgSend(objc.Object, "beginActivityWithOptions:reason:", .{
                activity_video_playback,
                nsString("Gooey video playback"),
            });
            if (token.value != null) {
                self.sleep_activity = token.msgSend(objc.Object, "retain", .{});
            }
        } else if (!playing) {
            const token = self.sleep_activity orelse return;
            self.sleep_activity = null;
            info.msgSend(void, "endActivity:", .{token.value});
            token.release();
        }
    }
};

fn pollOnePlayer(player: *Player, link_stalled: bool) void {
    assert(player.index < limits_mod.MAX_VIDEO_PLAYERS);
    const item = player.item orelse return;
    if (!player.playing_requested or player.ended.load(.acquire)) return;
    const pulled = player.frames_pulled.load(.acquire);
    if (!link_stalled and pulled != player.stall.last_frames_pulled) {
        player.stall.last_frames_pulled = pulled;
        player.stall.stall_seconds = 0;
        player.stall.cooldown_s = 0;
        return;
    }
    const current_s = CMTimeGetSeconds(player.player.msgSend(CMTime, "currentTime", .{}));
    if (link_stalled) reportSecond(player, current_s);
    const duration_s = CMTimeGetSeconds(item.msgSend(CMTime, "duration", .{}));
    const at_end = std.math.isFinite(duration_s) and duration_s > 0 and
        std.math.isFinite(current_s) and current_s + 0.1 >= duration_s;
    const control = player.player.msgSend(c_long, "timeControlStatus", .{});
    if (player.stall.step(.{
        .frames_pulled = pulled,
        .time_ms = millisecondsOf(current_s),
        .playing_status = control == control_playing,
        .at_end = at_end,
    })) {
        nudgeStalledPlayer(player);
    }
}

fn nudgeStalledPlayer(player: *Player) void {
    assert(player.item != null);
    assert(player.playing_requested);
    player.recovering = true;
    defer player.recovering = false;
    player.player.msgSend(void, "pause", .{});
    player.player.msgSend(void, "play", .{});
}

fn millisecondsOf(seconds: f64) u32 {
    if (!std.math.isFinite(seconds) or seconds <= 0) return 0;
    const ms = @round(seconds * 1000);
    if (ms >= std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intFromFloat(ms);
}

fn initPlayer(
    owner: *Players,
    player: *Player,
    index: u8,
    observer_class: objc.Class,
    attributes: objc.c.id,
) !void {
    assert(index < limits_mod.MAX_VIDEO_PLAYERS);
    assert(attributes != null);
    const output = objc.getClass("AVPlayerItemVideoOutput").?.msgSend(objc.Object, "alloc", .{})
        .msgSend(objc.Object, "initWithPixelBufferAttributes:", .{attributes});
    if (output.value == null) return error.VideoOutputUnavailable;
    errdefer output.release();

    const av_player = objc.getClass("AVPlayer").?.msgSend(objc.Object, "new", .{});
    if (av_player.value == null) return error.VideoPlayerUnavailable;
    errdefer av_player.release();
    av_player.msgSend(void, "setPreventsDisplaySleepDuringVideoPlayback:", .{true});

    const observer = observer_class.msgSend(objc.Object, "new", .{});
    if (observer.value == null) return error.VideoObserverUnavailable;
    observer.setInstanceVariable(player_ivar, objc.Object.fromId(@as(objc.c.id, @ptrCast(player))));
    player.* = .{
        .player = av_player,
        .output = output,
        .observer = observer,
        .item = null,
        .report = null,
        .ended = .init(false),
        .readied = .init(false),
        .second_reported = .init(0),
        .frames_pulled = .init(0),
        .playing_requested = false,
        .recovering = false,
        .stall = .{},
        .owner = owner,
        .index = index,
    };
    av_player.msgSend(void, "addObserver:forKeyPath:options:context:", .{
        observer.value,
        nsString("timeControlStatus"),
        kvo_new,
        @as(?*anyopaque, null),
    });
    assert(player.item == null);
}

fn open(context: *anyopaque, index: u8, path: []const u8, report: *media.Report) ?usize {
    const self: *Players = @ptrCast(@alignCast(context));
    assert(index < self.count);
    assert(report.player == index);
    const player = &self.players[index];
    assert(player.report == null);
    if (path.len > path_bytes_max) {
        std.log.err("video player {d}: path is {d} bytes, above {d}.", .{
            index,
            path.len,
            path_bytes_max,
        });
        return null;
    }
    var path_z: [path_bytes_max + 1]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const ns_path = objc.getClass("NSString").?.msgSend(objc.c.id, "stringWithUTF8String:", .{
        @as([*:0]const u8, path_z[0..path.len :0]),
    });
    const url = fileURL(ns_path, std.fs.path.isAbsolute(path));
    const item = objc.getClass("AVPlayerItem").?.msgSend(objc.Object, "playerItemWithURL:", .{url});
    if (item.value == null) return null;
    player.report = report;
    player.ended.store(false, .release);
    player.readied.store(false, .release);
    player.second_reported.store(0, .release);
    player.frames_pulled.store(0, .release);
    player.playing_requested = false;
    player.recovering = false;
    player.stall.reset(0);
    player.item = item.msgSend(objc.Object, "retain", .{});
    item.msgSend(void, "addOutput:", .{player.output.value});
    item.msgSend(void, "addObserver:forKeyPath:options:context:", .{
        player.observer.value,
        nsString("status"),
        kvo_new,
        @as(?*anyopaque, null),
    });
    notificationCenter().msgSend(void, "addObserver:selector:name:object:", .{
        player.observer.value,
        objc.sel("itemEnded:").value,
        AVPlayerItemDidPlayToEndTimeNotification,
        item.value,
    });
    player.player.msgSend(void, "replaceCurrentItemWithPlayerItem:", .{item.value});
    assert(player.item != null);
    return @intFromPtr(player);
}

fn command(context: *anyopaque, index: u8, value: media.Command) void {
    const self: *Players = @ptrCast(@alignCast(context));
    assert(index < self.count);
    const player = &self.players[index];
    if (player.item == null) return;
    switch (value) {
        .play => {
            if (player.ended.swap(false, .acq_rel)) seekTo(player, 0, true);
            player.playing_requested = true;
            player.stall.reset(player.frames_pulled.load(.acquire));
            player.player.msgSend(void, "play", .{});
            self.syncDisplaySleep(true);
        },
        .pause => {
            player.playing_requested = false;
            player.stall.reset(player.frames_pulled.load(.acquire));
            player.player.msgSend(void, "pause", .{});
            self.syncDisplaySleep(self.anyPlaying());
        },
        .seek => |target| {
            player.ended.store(false, .release);
            player.stall.reset(player.frames_pulled.load(.acquire));
            seekTo(player, target.position_s, target.exact);
        },
        .volume => |volume| player.player.msgSend(void, "setVolume:", .{volume}),
    }
}

fn seekTo(player: *Player, position_s: f64, exact: bool) void {
    assert(std.math.isFinite(position_s));
    assert(player.item != null);
    const time = CMTimeMakeWithSeconds(position_s, seek_timescale);
    const tolerance = if (exact) time_zero else time_infinity;
    player.player.msgSend(void, "seekToTime:toleranceBefore:toleranceAfter:", .{
        time,
        tolerance,
        tolerance,
    });
}

fn close(context: *anyopaque, index: u8) void {
    const self: *Players = @ptrCast(@alignCast(context));
    assert(index < self.count);
    const player = &self.players[index];
    const item = player.item orelse return;
    player.player.msgSend(void, "pause", .{});
    notificationCenter().msgSend(void, "removeObserver:name:object:", .{
        player.observer.value,
        AVPlayerItemDidPlayToEndTimeNotification,
        item.value,
    });
    item.msgSend(void, "removeObserver:forKeyPath:", .{
        player.observer.value,
        nsString("status"),
    });
    item.msgSend(void, "removeOutput:", .{player.output.value});
    player.player.msgSend(void, "replaceCurrentItemWithPlayerItem:", .{@as(?*anyopaque, null)});
    item.release();
    player.item = null;
    player.report = null;
    player.playing_requested = false;
    player.recovering = false;
    player.stall.reset(0);
    self.syncDisplaySleep(self.anyPlaying());
    assert(player.item == null);
}

fn copyFrame(
    context: *anyopaque,
    handoff: texture_slots.Handoff,
    host_time_s: f64,
) ?CVPixelBufferRef {
    const self: *Players = @ptrCast(@alignCast(context));
    assert(handoff != texture_slots.handoff_none);
    const player: *Player = @ptrFromInt(handoff);
    assert(player.index < self.count);
    const output = player.output;
    const item_time = output.msgSend(CMTime, "itemTimeForHostTime:", .{host_time_s});
    if (!output.msgSend(bool, "hasNewPixelBufferForItemTime:", .{item_time})) return null;
    var display_time: CMTime = undefined;
    const buffer = output.msgSend(
        ?CVPixelBufferRef,
        "copyPixelBufferForItemTime:itemTimeForDisplay:",
        .{ item_time, &display_time },
    ) orelse return null;
    _ = player.frames_pulled.fetchAdd(1, .release);
    reportSecond(player, CMTimeGetSeconds(display_time));
    return buffer;
}

fn reportSecond(player: *Player, shown_s: f64) void {
    if (!std.math.isFinite(shown_s)) return;
    if (shown_s < 0) return;
    const second: u32 = @intFromFloat(@min(shown_s, std.math.maxInt(u32)));
    if (player.second_reported.swap(second, .acq_rel) == second) return;
    const report = player.report orelse return;
    report.setPosition(shown_s);
    report.notify();
}

const player_ivar = "_gooeyPlayer";

fn observerClass() !objc.Class {
    if (objc.getClass("GooeyVideoObserver")) |class| return class;
    const NSObject = objc.getClass("NSObject") orelse return error.ClassNotFound;
    const class = objc.allocateClassPair(NSObject, "GooeyVideoObserver") orelse
        return error.ClassAllocationFailed;
    if (!class.addIvar(player_ivar)) return error.IvarAddFailed;
    if (!class.addMethod("observeValueForKeyPath:ofObject:change:context:", observeValue)) {
        return error.MethodAddFailed;
    }
    if (!class.addMethod("itemEnded:", itemEnded)) return error.MethodAddFailed;
    objc.registerClassPair(class);
    return class;
}

fn playerOf(observer: objc.c.id) *Player {
    const pointer = objc.Object.fromId(observer).getInstanceVariable(player_ivar);
    assert(pointer.value != null);
    return @ptrCast(@alignCast(pointer.value));
}

fn observeValue(
    observer: objc.c.id,
    _: objc.c.SEL,
    _: objc.c.id,
    _: objc.c.id,
    _: objc.c.id,
    _: ?*anyopaque,
) callconv(.c) void {
    const player = playerOf(observer);
    if (player.recovering) return;
    const report = player.report orelse return;
    const item = player.item orelse return;
    const item_status = item.msgSend(c_long, "status", .{});
    if (item_status == item_status_failed) {
        logFailure(player, item);
        report.setStatus(.failed);
        report.notify();
        return;
    }
    if (item_status != item_status_ready) return;
    if (player.readied.swap(true, .acq_rel)) {
        report.setStatus(statusOf(player));
        report.setPosition(CMTimeGetSeconds(player.player.msgSend(CMTime, "currentTime", .{})));
        report.notify();
        return;
    }
    const duration_s = CMTimeGetSeconds(item.msgSend(CMTime, "duration", .{}));
    if (std.math.isFinite(duration_s)) report.setDuration(duration_s);
    reportSize(report, item);
    report.setPosition(CMTimeGetSeconds(player.player.msgSend(CMTime, "currentTime", .{})));
    const status = statusOf(player);
    report.setStatus(if (status == .paused) .ready else status);
    report.notify();
}

fn reportSize(report: *media.Report, item: objc.Object) void {
    assert(item.value != null);
    const asset = item.msgSend(objc.Object, "asset", .{});
    const tracks = asset.msgSend(objc.Object, "tracksWithMediaType:", .{AVMediaTypeVideo});
    const track = tracks.msgSend(objc.Object, "firstObject", .{});
    if (track.value == null) {
        const size = item.msgSend(CGSize, "presentationSize", .{});
        report.setSize(dimensionOf(size.width), dimensionOf(size.height), 0);
        return;
    }
    const size = track.msgSend(CGSize, "naturalSize", .{});
    const transform = track.msgSend(CGAffineTransform, "preferredTransform", .{});
    report.setSize(dimensionOf(size.width), dimensionOf(size.height), quarterTurnsOf(transform));
}

fn dimensionOf(points: f64) u32 {
    if (!std.math.isFinite(points)) return 0;
    const clamped = std.math.clamp(@abs(points), 0, @as(f64, std.math.maxInt(u16)));
    assert(clamped >= 0);
    return @intFromFloat(clamped);
}

fn quarterTurnsOf(transform: CGAffineTransform) u2 {
    if (transform.b > 0.5) return 1;
    if (transform.a < -0.5) return 2;
    if (transform.b < -0.5) return 3;
    return 0;
}

fn statusOf(player: *const Player) media.Status {
    const control = player.player.msgSend(c_long, "timeControlStatus", .{});
    if (control == control_playing) return .playing;
    if (control == control_waiting) return .buffering;
    assert(control == control_paused);
    return if (player.ended.load(.acquire)) .ended else .paused;
}

fn itemEnded(observer: objc.c.id, _: objc.c.SEL, _: objc.c.id) callconv(.c) void {
    const player = playerOf(observer);
    player.ended.store(true, .release);
    player.owner.sleep_dirty.store(true, .release);
    const report = player.report orelse return;
    report.setStatus(.ended);
    report.notify();
}

fn logFailure(player: *const Player, item: objc.Object) void {
    const failure = item.msgSend(objc.Object, "error", .{});
    if (failure.value == null) {
        std.log.err("video player {d}: AVPlayerItem failed without an error.", .{player.index});
        return;
    }
    const description = failure.msgSend(objc.Object, "localizedDescription", .{});
    const text = description.msgSend(?[*:0]const u8, "UTF8String", .{}) orelse "?";
    std.log.err("video player {d}: {s}", .{ player.index, text });
}

fn outputAttributes() objc.c.id {
    const NSNumber = objc.getClass("NSNumber").?;
    const format = NSNumber.msgSend(objc.c.id, "numberWithUnsignedInt:", .{
        texture_planes.format_nv12_video,
    });
    const yes = NSNumber.msgSend(objc.c.id, "numberWithBool:", .{true});
    const keys = [_]objc.c.id{
        kCVPixelBufferPixelFormatTypeKey,
        kCVPixelBufferMetalCompatibilityKey,
    };
    const values = [_]objc.c.id{ format, yes };
    const dictionary = objc.getClass("NSDictionary").?.msgSend(
        objc.c.id,
        "dictionaryWithObjects:forKeys:count:",
        .{ &values, &keys, @as(c_ulong, keys.len) },
    );
    assert(dictionary != null);
    return dictionary;
}

fn fileURL(ns_path: objc.c.id, absolute: bool) objc.c.id {
    assert(ns_path != null);
    const NSURL = objc.getClass("NSURL").?;
    if (absolute or builtin.os.tag != .ios) {
        return NSURL.msgSend(objc.c.id, "fileURLWithPath:", .{ns_path});
    }
    const bundle = objc.getClass("NSBundle").?.msgSend(objc.Object, "mainBundle", .{});
    const resources = bundle.msgSend(objc.c.id, "resourceURL", .{});
    return NSURL.msgSend(objc.c.id, "fileURLWithPath:relativeToURL:", .{ ns_path, resources });
}

fn setPlaybackSession() void {
    comptime assert(builtin.os.tag == .ios);
    const session = objc.getClass("AVAudioSession").?.msgSend(objc.Object, "sharedInstance", .{});
    assert(session.value != null);
    var failure: objc.c.id = null;
    const category = AVAudioSessionCategoryPlayback;
    if (!session.msgSend(bool, "setCategory:error:", .{ category, &failure })) {
        std.log.warn("video: AVAudioSession playback category refused; audio follows the " ++
            "ringer switch.", .{});
    }
}

fn notificationCenter() objc.Object {
    return objc.getClass("NSNotificationCenter").?.msgSend(objc.Object, "defaultCenter", .{});
}

fn nsString(comptime text: [:0]const u8) objc.c.id {
    return objc.getClass("NSString").?.msgSend(objc.c.id, "stringWithUTF8String:", .{
        text.ptr,
    });
}

test "StallTracker nudges only a wedged playing clock and rate-limits retries" {
    var tracker: StallTracker = .{};
    try std.testing.expect(!tracker.step(.{
        .frames_pulled = 30,
        .time_ms = 1_000,
        .playing_status = true,
        .at_end = false,
    }));
    try std.testing.expect(!tracker.step(.{
        .frames_pulled = 30,
        .time_ms = 1_000,
        .playing_status = true,
        .at_end = false,
    }));
    try std.testing.expect(tracker.step(.{
        .frames_pulled = 30,
        .time_ms = 1_000,
        .playing_status = true,
        .at_end = false,
    }));
    var tick: u8 = 0;
    while (tick < stall_recover_cooldown_s) : (tick += 1) {
        try std.testing.expect(!tracker.step(.{
            .frames_pulled = 30,
            .time_ms = 1_000,
            .playing_status = true,
            .at_end = false,
        }));
    }
    try std.testing.expect(tracker.step(.{
        .frames_pulled = 30,
        .time_ms = 1_000,
        .playing_status = true,
        .at_end = false,
    }));
    try std.testing.expect(!tracker.step(.{
        .frames_pulled = 30,
        .time_ms = 1_000,
        .playing_status = false,
        .at_end = false,
    }));
    try std.testing.expect(!tracker.consumeWakeNudge(true));
    try std.testing.expect(!tracker.step(.{
        .frames_pulled = 30,
        .time_ms = 1_000,
        .playing_status = true,
        .at_end = false,
    }));
    try std.testing.expect(tracker.consumeWakeNudge(true));
    try std.testing.expect(!tracker.consumeWakeNudge(true));
}

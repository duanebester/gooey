//! AVFoundation video players behind `gooey.media`, shared by the macOS and iOS hosts.
//! AVPlayer decodes, plays audio, and keeps audio and video in sync; an
//! AVPlayerItemVideoOutput hands decoded NV12 frames to the render thread, which wraps
//! them as Metal textures without copying (see `metal/texture_planes.zig`).
//!
//! Threads. Open, commands, and close run on the main thread. Property observations and
//! the end-of-item notification may arrive on any thread and only write the core's
//! `media.Report`. The render thread calls `copyFrame` through a slot's handoff, which is
//! a pointer to the fixed `Player` below; `TextureSlots.withdraw` keeps it from running
//! during a close.
//!
//! Resource sketch (§2, §7). The AVPlayer, video output, and observer of every budgeted
//! player are created at init. Each open creates one AVPlayerItem: AVFoundation offers
//! no way to reuse an item for another file, so this OS allocation happens per open, not
//! per frame. Frames are decoder-owned IOSurfaces retained, never copied: per new frame
//! the render thread makes 3 Objective-C calls and no Gooey allocation. A 30 fps video
//! on a 120 Hz display costs 120 `hasNewPixelBuffer` checks and 30 frame retains per
//! second.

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
const CVPixelBufferRef = texture_planes.CVPixelBufferRef;

extern "c" fn CMTimeGetSeconds(time: CMTime) f64;
extern "c" fn CMTimeMakeWithSeconds(seconds: f64, preferred_timescale: i32) CMTime;
extern "c" var kCVPixelBufferPixelFormatTypeKey: objc.c.id;
extern "c" var kCVPixelBufferMetalCompatibilityKey: objc.c.id;
extern "c" var AVPlayerItemDidPlayToEndTimeNotification: objc.c.id;
// Referenced only from iOS code, so the macOS build, which lacks the symbol, links.
extern "c" var AVAudioSessionCategoryPlayback: objc.c.id;

const time_zero: CMTime = .{ .value = 0, .timescale = 1, .flags = 1, .epoch = 0 };
/// kCMTimeFlags_Valid | kCMTimeFlags_PositiveInfinity.
const time_infinity: CMTime = .{ .value = 0, .timescale = 0, .flags = 1 | 4, .epoch = 0 };
const seek_timescale: i32 = 600;

const item_status_ready: c_long = 1;
const item_status_failed: c_long = 2;
const control_paused: c_long = 0;
const control_waiting: c_long = 1;
const control_playing: c_long = 2;
/// NSKeyValueObservingOptionNew.
const kvo_new: c_ulong = 0x01;

/// Longest path accepted, in bytes, without its terminator.
pub const path_bytes_max: u32 = 1023;

/// NSActivityUserInitiated | NSActivityIdleDisplaySleepDisabled: keeps the display
/// awake and App Nap off while a video plays without an AVPlayerLayer.
const activity_video_playback: u64 = 0x00FFFFFF | (@as(u64, 1) << 20) | (@as(u64, 1) << 40);

/// Seconds a playing AVPlayer's clock must stay frozen before recovery nudges it.
const stall_recover_threshold_s: u8 = 2;
/// Minimum seconds between recovery nudges while a player remains stalled (e.g. while
/// CoreAudio stays suspended during display sleep).
const stall_recover_cooldown_s: u8 = 5;

/// Tracks whether a playing AVPlayer's clock is making progress, and rate-limits recovery
/// nudges when CoreAudio or display sleep wedges playback while `timeControlStatus` stays
/// `.playing`. Pure state, owned by the main thread.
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
        assert(self.stall_seconds == 0);
        assert(self.cooldown_s == 0);
    }

    const Sample = struct {
        frames_pulled: u32,
        time_ms: u32,
        playing_status: bool,
        at_end: bool,
    };

    /// Called at 1 Hz for a playing player that needs a health check. Returns true when
    /// playback is wedged and ready for a recovery nudge.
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
        assert(self.cooldown_s == stall_recover_cooldown_s);
        return true;
    }

    /// Returns true on display wake if the player stalled during sleep and needs a nudge.
    fn consumeWakeNudge(self: *StallTracker, playing_status: bool) bool {
        assert(self.cooldown_s <= stall_recover_cooldown_s);
        const needs_nudge = self.stall_seconds > 0 or !playing_status;
        if (!needs_nudge) return false;
        self.stall_seconds = 0;
        self.cooldown_s = stall_recover_cooldown_s;
        return true;
    }
};

/// Render-thread counters for `GOOEY_VIDEO_STATS=1`, logged once per second.
pub const Stats = struct {
    enabled: bool = false,
    ticks: u32 = 0,
    copies: u32 = 0,
    present_ns_total: u64 = 0,
    present_ns_max: u64 = 0,
    drift_us_max: u64 = 0,
    window_start_s: f64 = 0,
};

const Player = struct {
    player: objc.Object,
    output: objc.Object,
    observer: objc.Object,
    item: ?objc.Object,
    /// The core's report for the open file; null while closed. Main thread writes.
    report: ?*media.Report,
    /// Set by the end-of-item notification, cleared by play and seek.
    ended: std.atomic.Value(bool),
    /// Whether `.ready` was reported for the open item; observer callbacks only.
    readied: std.atomic.Value(bool),
    /// Whole second of the last position reported; written by render or stalled-link poll.
    second_reported: std.atomic.Value(u32),
    /// Frames copied on the render thread; main thread checks progress at 1 Hz.
    frames_pulled: std.atomic.Value(u32),
    /// Main thread: true between play and pause/close.
    playing_requested: bool,
    /// Main thread: suppresses the transient `.paused` KVO inside `nudgeStalledPlayer`.
    recovering: bool,
    /// Main thread: stall detection and recovery rate limit.
    stall: StallTracker,
    /// Owning players table, for `itemEnded` to flag display-sleep assertion cleanup.
    owner: *Players,
    index: u8,
};

pub const Players = struct {
    players: [limits_mod.MAX_VIDEO_PLAYERS]Player,
    count: u8,
    stats: Stats,
    /// Main thread: macOS NSProcessInfo activity preventing display sleep while playing.
    sleep_activity: ?objc.Object,
    /// Main thread: iOS UIApplication.idleTimerDisabled state while playing.
    idle_timer_disabled: bool,
    /// Set by `itemEnded` so the main thread releases the sleep assertion on its next tick.
    sleep_dirty: std.atomic.Value(bool),

    /// Creates `count` players. Initialization only: every later open reuses them.
    pub fn init(self: *Players, count: u32) !void {
        assert(count <= limits_mod.MAX_VIDEO_PLAYERS);
        self.count = 0;
        self.stats = .{ .enabled = statsRequested() };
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

    /// Call once the render thread stopped. A video still open at quit is closed here.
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

    /// Render thread, once per display tick that drew or re-presented: logs the
    /// counters once per second when `GOOEY_VIDEO_STATS=1`.
    pub fn noteTick(self: *Players, host_time_s: f64, present_ns: u64) void {
        const stats = &self.stats;
        if (!stats.enabled) return;
        stats.ticks += 1;
        stats.present_ns_total += present_ns;
        stats.present_ns_max = @max(stats.present_ns_max, present_ns);
        if (stats.window_start_s == 0) stats.window_start_s = host_time_s;
        if (host_time_s - stats.window_start_s < 1) return;
        std.log.info("video stats: {d} ticks, {d} frames, present mean {d} us max {d} us, " ++
            "frame offset max {d} us", .{
            stats.ticks,
            stats.copies,
            stats.present_ns_total / 1000 / @max(stats.ticks, 1),
            stats.present_ns_max / 1000,
            stats.drift_us_max,
        });
        stats.* = .{ .enabled = true, .window_start_s = host_time_s };
    }

    /// Main thread, at most 1 Hz while a slot demands frames: advances position reports
    /// when the display link is not ticking (display asleep or hidden window) and nudges
    /// a player whose AVPlayer clock wedged in `.playing` across display sleep or audio
    /// suspension.
    pub fn pollPlayback(self: *Players, link_stalled: bool) void {
        assert(self.count <= self.players.len);
        for (self.players[0..self.count]) |*player| {
            pollOnePlayer(player, link_stalled);
        }
        self.syncDisplaySleep(self.anyPlaying());
    }

    /// Main thread, after display wake or window visibility returns: nudges any playing
    /// player that stalled while asleep, leaving healthy players untouched.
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

    /// Main thread, after `tick_main`: releases the display-sleep assertion if a player
    /// reached end-of-item on a background notification.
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

    /// Prevents idle display sleep while any video plays (AVPlayer only does this on its
    /// own when attached to an AVPlayerLayer, not an AVPlayerItemVideoOutput).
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
    // Match AVPlayerView on macOS and iOS's default: keep the display awake while a
    // video plays; AVFoundation releases the assertion automatically on pause or close.
    av_player.msgSend(void, "setPreventsDisplaySleepDuringVideoPlayback:", .{true});

    const observer = observer_class.msgSend(objc.Object, "new", .{});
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

/// Render thread: the decoded frame due at `host_time_s`, retained once, or null when the
/// frame on screen is still the right one.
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
    const shown_s = CMTimeGetSeconds(display_time);
    if (self.stats.enabled) {
        self.stats.copies += 1;
        const drift_s = @abs(shown_s - CMTimeGetSeconds(item_time));
        if (std.math.isFinite(drift_s)) {
            const drift_us: u64 = @intFromFloat(drift_s * 1e6);
            self.stats.drift_us_max = @max(self.stats.drift_us_max, drift_us);
        }
    }
    reportSecond(player, shown_s);
    return buffer;
}

/// Announces the playing position once per whole second, so a time readout advances
/// at 1 Hz without the app rebuilding on every frame.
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
    const size = item.msgSend(CGSize, "presentationSize", .{});
    report.setSize(@intFromFloat(@max(size.width, 0)), @intFromFloat(@max(size.height, 0)));
    report.setPosition(CMTimeGetSeconds(player.player.msgSend(CMTime, "currentTime", .{})));
    const status = statusOf(player);
    report.setStatus(if (status == .paused) .ready else status);
    report.notify();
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

/// Asks for bi-planar 4:2:0 frames that Metal can wrap: video range is what H.264 and
/// HEVC decode to, so AVFoundation hands the decoder's IOSurfaces through unconverted.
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

/// A relative path names a file in the app bundle's resources on iOS, as image paths
/// do, and a file under the working directory on macOS.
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

/// Video audio plays with the ringer switch silenced, as users expect from a player.
/// Failure is logged, not fatal: the default category still plays audio.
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

fn statsRequested() bool {
    const value = std.c.getenv("GOOEY_VIDEO_STATS") orelse return false;
    return value[0] == '1';
}

test "StallTracker nudges only a wedged playing clock and rate-limits retries" {
    // Models normal progress, buffering, display-sleep clock freeze, cooldown, and wake.
    var tracker: StallTracker = .{};
    // Advancing time or frames resets stall count and never nudges.
    try std.testing.expect(!tracker.step(.{
        .frames_pulled = 30,
        .time_ms = 1_000,
        .playing_status = true,
        .at_end = false,
    }));
    // Frozen clock for 1 s is below threshold; 2nd s triggers one nudge.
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
    // Next `stall_recover_cooldown_s` seconds do not re-nudge; the one after does.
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
    // Buffering or end-of-clip never triggers a nudge and clears stall state.
    try std.testing.expect(!tracker.step(.{
        .frames_pulled = 30,
        .time_ms = 1_000,
        .playing_status = false,
        .at_end = false,
    }));
    try std.testing.expect(!tracker.consumeWakeNudge(true));
    // A stalled player gets an immediate wake nudge, and a second wake check does not.
    try std.testing.expect(!tracker.step(.{
        .frames_pulled = 30,
        .time_ms = 1_000,
        .playing_status = true,
        .at_end = false,
    }));
    try std.testing.expect(tracker.consumeWakeNudge(true));
    try std.testing.expect(!tracker.consumeWakeNudge(true));
}

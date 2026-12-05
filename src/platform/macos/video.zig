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
    /// Render thread: the whole second of the last frame it reported.
    second_reported: u32,
    index: u8,
};

pub const Players = struct {
    players: [limits_mod.MAX_VIDEO_PLAYERS]Player,
    count: u8,
    stats: Stats,

    /// Creates `count` players. Initialization only: every later open reuses them.
    pub fn init(self: *Players, count: u32) !void {
        assert(count <= limits_mod.MAX_VIDEO_PLAYERS);
        self.count = 0;
        self.stats = .{ .enabled = statsRequested() };
        if (count == 0) return;
        if (builtin.os.tag == .ios) setPlaybackSession();
        const observer_class = try observerClass();
        const attributes = outputAttributes();
        errdefer self.deinit();
        while (self.count < count) : (self.count += 1) {
            try initPlayer(&self.players[self.count], self.count, observer_class, attributes);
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
};

fn initPlayer(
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
        .second_reported = 0,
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
    player.second_reported = 0;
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
            player.player.msgSend(void, "play", .{});
        },
        .pause => player.player.msgSend(void, "pause", .{}),
        .seek => |target| {
            player.ended.store(false, .release);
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
    if (second == player.second_reported) return;
    player.second_reported = second;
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

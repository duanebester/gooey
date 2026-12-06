const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");

const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const Button = components.Button;
const media = gooey.media;
const assert = std.debug.assert;

const default_path = "assets/video/clip.mp4";

pub const State = struct {
    video: ?media.Video = null,
    status: media.Status = .opening,
    position_s: f64 = 0,
    duration_s: f64 = 0,
    scrubbing: bool = false,
    resume_after_scrub: bool = false,

    fn init(self: *State, init_options: gooey.Init, effects: *Effects) void {
        const path = init_options.environ.get("GOOEY_VIDEO") orelse default_path;
        assert(path.len > 0);
        self.video = effects.openVideo(path, effects.handler(State.onStatus));
    }

    pub fn onStatus(self: *State, effects: *Effects) void {
        const event = effects.videoEvent().?;
        assert(std.meta.eql(event.video, self.video.?));
        self.status = event.status;
        if (event.duration_s > 0) self.duration_s = event.duration_s;
        if (!self.scrubbing) self.position_s = event.position_s;
        if (event.status == .failed) std.log.err("video player: the video failed", .{});
    }

    pub fn togglePlay(self: *State, effects: *Effects) void {
        const video = self.video orelse return;
        switch (self.status) {
            .playing, .buffering => {
                effects.pauseVideo(video);
                self.status = .paused;
            },
            .ready, .paused, .ended => {
                effects.playVideo(video);
                self.status = .playing;
            },
            .opening, .failed => {},
        }
    }

    pub fn scrub(self: *State, track: gooey.ElementId, effects: *Effects) void {
        const video = self.video orelse return;
        if (self.duration_s <= 0) return;
        const drag = effects.pointerDrag().?;
        if (drag.button != .left) return;
        const bounds = effects.bounds(track) orelse return;
        assert(bounds.width > 0);
        const fraction = std.math.clamp((drag.x - bounds.x) / bounds.width, 0, 1);
        self.position_s = fraction * self.duration_s;
        switch (drag.phase) {
            .begin => {
                self.scrubbing = true;
                self.resume_after_scrub = self.status == .playing;
                if (self.resume_after_scrub) effects.pauseVideo(video);
                effects.seekVideo(video, .{ .position_s = self.position_s, .exact = false });
            },
            .move => effects.seekVideo(video, .{ .position_s = self.position_s, .exact = false }),
            .end, .cancel => {
                self.scrubbing = false;
                effects.seekVideo(video, .{ .position_s = self.position_s, .exact = true });
                if (self.resume_after_scrub) effects.playVideo(video);
            },
        }
        effects.requestRender();
    }
};

pub const App = gooey.App(State, render, .{
    .title = "Video Player",
    .width = 960,
    .height = 640,
    .limits = gooey.ResourceLimits.video_4k,
    .theme = &gooey.Theme.catppuccin_macchiato,
    .on_init = State.init,
});

pub const main = App.main;

pub fn render(cx: *Cx) void {
    const s = cx.state(State);
    cx.render(ui.box(.{ .style = .{
        .width = .{ .grow = 1 },
        .height = .{ .grow = 1 },
        .padding = .all(12),
        .gap = 10,
        .background = .bg,
    } }, .{
        ui.paint(State, s, paintVideo, .{ .width = .{ .grow = 1 }, .height = .{ .grow = 1 } }),
        Controls{},
    }));
}

fn paintVideo(s: *const State, painter: *ui.Painter) void {
    const video = s.video orelse return;
    painter.texture(video.texture, painter.bounds, .{ .fit = .contain });
}

const Controls = struct {
    pub fn render(_: Controls, cx: *Cx) void {
        const s = cx.state(State);
        const playing = s.status == .playing or s.status == .buffering;
        var buffer: [48]u8 = undefined;
        const readout = std.fmt.bufPrint(&buffer, "{d:0>2}:{d:0>2} / {d:0>2}:{d:0>2}", .{
            minutes(s.position_s), seconds(s.position_s),
            minutes(s.duration_s), seconds(s.duration_s),
        }) catch unreachable;
        const fraction: f32 = if (s.duration_s > 0) @floatCast(s.position_s / s.duration_s) else 0;
        cx.render(ui.box(.{ .style = .{
            .direction = .row,
            .width = .{ .grow = 1 },
            .gap = 12,
            .alignment = .center_cross,
        } }, .{
            Button{
                .key = "play",
                .label = if (playing) "Pause" else "Play",
                .on_click = cx.on(State.togglePlay, .{}),
            },
            Scrub{ .fraction = std.math.clamp(fraction, 0, 1) },
            ui.text(readout, .{ .size = 14, .color = .text }),
            ui.text(@tagName(s.status), .{ .size = 14, .color = .subtext }),
        }));
    }
};

const Scrub = struct {
    fraction: f32,

    pub fn render(self: Scrub, cx: *Cx) void {
        assert(self.fraction >= 0);
        assert(self.fraction <= 1);
        const track = cx.id(.{ .name = "scrub" });
        cx.render(ui.box(.{
            .key = .{ .name = "scrub" },
            .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .fixed = 24 },
                .alignment = .center_cross,
                .cursor = .pointer,
            },
            .on_pointer_drag = cx.on(State.scrub, .{ .arg = track }),
            .a11y = .{ .role = .slider, .label = "Position" },
        }, .{
            ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .height = .{ .fixed = 6 },
                .background = .surface,
                .corner_radius = .all(3),
            } }, .{
                ui.box(.{ .style = .{
                    .width = .{ .grow = @max(self.fraction, 0.001) },
                    .height = .{ .grow = 1 },
                    .background = .primary,
                    .corner_radius = .all(3),
                } }, .{}),
                ui.box(.{ .style = .{
                    .width = .{ .grow = @max(1 - self.fraction, 0.001) },
                } }, .{}),
            }),
        }));
    }
};

fn minutes(time_s: f64) u32 {
    return @intFromFloat(@min(@floor(@max(time_s, 0) / 60), 99));
}

fn seconds(time_s: f64) u32 {
    return @intFromFloat(@mod(@floor(@max(time_s, 0)), 60));
}

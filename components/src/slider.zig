const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const ElementId = gooey.ElementId;
const Key = gooey.Key;
const Theme = gooey.Theme;

pub const Slider = struct {
    key: []const u8,
    bind: *f32,
    min: f32 = 0,
    max: f32 = 100,
    step: ?f32 = null,
    disabled: bool = false,
    size: Theme.ControlSize = .medium,
    width: f32 = 200,
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,

    pub fn render(self: Slider, cx: *Cx) void {
        const theme = cx.theme();
        const thumb = sliderThumbSize(theme.controlMetrics(self.size));
        self.check(thumb);
        const key = Key{ .name = self.key };
        const id = cx.id(key);
        const handle = cx.retain(SliderState, id, .frame, SliderState.init);
        const state = cx.get(SliderState, handle);
        state.sync(id, &self, thumb);
        const value = self.bind.*;
        const control: Theme.ControlState = if (self.disabled) .disabled else if (state.dragging or
            cx.pressed(id)) .pressed else if (cx.hovered(id)) .hovered else .rest;
        var text: [slider_value_bytes_max]u8 = undefined;
        const decimals = sliderDecimals(self.step, self.max - self.min);
        cx.render(ui.box(.{
            .key = key,
            .style = .{
                .width = .{ .fixed = self.width },
                .height = .{ .fixed = thumb },
                .direction = .row,
                .alignment = .center_cross,
                .corner_radius = .all(thumb / 2),
                .cursor = if (self.disabled) null else .pointer,
            },
            .focusable = !self.disabled,
            .on_key = if (self.disabled) null else cx.on(SliderState.onKey, .{ .entity = handle }),
            .on_pointer_drag = if (self.disabled)
                null
            else
                cx.on(SliderState.onDrag, .{ .entity = handle }),
            .a11y = .{
                .role = .slider,
                .label = self.accessible_name,
                .description = self.accessible_description,
                .value = sliderValueText(&text, value, decimals),
                .range = .{
                    .min = self.min,
                    .max = self.max,
                    .now = value,
                    .orientation = .horizontal,
                },
                .disabled = self.disabled,
            },
        }, .{SliderTrack{
            .before = (self.width - thumb) * sliderFraction(value, self.min, self.max),
            .travel = self.width - thumb,
            .thumb = thumb,
            .state = control,
            .focused = !self.disabled and cx.focusVisibleWithin(id),
        }}));
    }

    fn check(self: *const Slider, thumb: f32) void {
        assert(self.key.len > 0);
        assert(self.accessible_name != null);
        assert(std.math.isFinite(self.min));
        assert(std.math.isFinite(self.max));
        assert(self.min < self.max);
        assert(thumb > 0);
        assert(self.width > thumb);
        if (self.step) |step| {
            assert(step > 0);
            assert(step <= self.max - self.min);
        }
        const value = self.bind.*;
        assert(value >= self.min);
        assert(value <= self.max);
    }
};

/// The thumb and track scale with the control row: 20 and 6 pixels at the medium size
/// of a 16-pixel theme, matching the Slider's original fixed proportions.
fn sliderThumbSize(metrics: Theme.ControlMetrics) f32 {
    assert(metrics.min_height > 0);
    assert(std.math.isFinite(metrics.min_height));
    const thumb = metrics.min_height * slider_thumb_row_fraction;
    assert(thumb < metrics.min_height);
    return thumb;
}

const slider_thumb_row_fraction: f32 = 5.0 / 9.0;
const slider_track_thumb_fraction: f32 = 0.3;
const slider_value_bytes_max: u32 = 48;
const slider_decimals_max: u8 = 3;

comptime {
    assert(slider_track_thumb_fraction > 0);
    assert(slider_track_thumb_fraction < 1);
    assert(slider_thumb_row_fraction < 1);
    assert(39 + 2 + slider_decimals_max <= slider_value_bytes_max);
}

const SliderState = struct {
    root: ElementId,
    bind: ?*f32,
    scale: SliderScale,
    drag_start: f32,
    /// The rendered thumb diameter; pointer positions map onto the travel beside it.
    thumb_size: f32,
    dragging: bool,
    disabled: bool,

    comptime {
        assert(@sizeOf(SliderState) <= 64);
    }

    fn init(self: *SliderState) void {
        self.* = .{
            .root = .root,
            .bind = null,
            .scale = .{ .min = 0, .max = 1, .step = 0 },
            .drag_start = 0,
            .thumb_size = 0,
            .dragging = false,
            .disabled = false,
        };
    }

    fn sync(self: *SliderState, id: ElementId, slider: *const Slider, thumb: f32) void {
        assert(id.isKeyed());
        assert(slider.min < slider.max);
        assert(thumb > 0);
        self.root = id;
        self.thumb_size = thumb;
        self.bind = slider.bind;
        self.scale = .{ .min = slider.min, .max = slider.max, .step = slider.step orelse 0 };
        self.disabled = slider.disabled;
        if (slider.disabled) self.dragging = false;
        assert(self.scale.step >= 0);
    }

    fn onKey(self: *SliderState, effects: *Effects) void {
        assert(self.root.isKeyed());
        assert(self.scale.min < self.scale.max);
        if (self.disabled) return;
        const event = effects.inputEvent() orelse return;
        if (event.* != .key_down) return;
        const key = event.key_down;
        if (key.modifiers.cmd or key.modifiers.ctrl or key.modifiers.alt) return;
        const bind = self.bind.?;
        const page = self.scale.pageStops();
        bind.* = switch (key.key) {
            .right, .up => self.scale.move(bind.*, 1),
            .left, .down => self.scale.move(bind.*, -1),
            .page_up => self.scale.move(bind.*, page),
            .page_down => self.scale.move(bind.*, -page),
            .home => self.scale.min,
            .end => self.scale.snap(self.scale.max),
            else => return,
        };
        assert(bind.* >= self.scale.min);
        assert(bind.* <= self.scale.max);
        effects.stopPropagation();
    }

    fn onDrag(self: *SliderState, effects: *Effects) void {
        assert(self.root.isKeyed());
        const drag = effects.pointerDrag() orelse return;
        if (drag.button != .left) return;
        if (self.disabled) return;
        const bind = self.bind.?;
        switch (drag.phase) {
            .begin => {
                self.drag_start = bind.*;
                self.dragging = true;
                bind.* = self.valueAt(effects, drag.x) orelse bind.*;
            },
            .move, .end => {
                if (!self.dragging) return;
                bind.* = self.valueAt(effects, drag.x) orelse bind.*;
                self.dragging = drag.phase == .move;
            },
            .cancel => {
                if (self.dragging) bind.* = self.drag_start;
                self.dragging = false;
            },
        }
        assert(bind.* >= self.scale.min);
        assert(bind.* <= self.scale.max);
    }

    fn valueAt(self: *const SliderState, effects: *const Effects, x: f32) ?f32 {
        assert(std.math.isFinite(x));
        const bounds = effects.bounds(self.root) orelse return null;
        assert(self.thumb_size > 0);
        const travel = bounds.width - self.thumb_size;
        if (travel <= 0) return null;
        const offset = x - bounds.x - self.thumb_size / 2;
        const fraction = std.math.clamp(offset / travel, 0, 1);
        return self.scale.snap(self.scale.min + fraction * (self.scale.max - self.scale.min));
    }
};

const SliderScale = struct {
    min: f32,
    max: f32,
    step: f32,

    const stop_tolerance: f32 = 1e-3;
    const continuous_stop_count: f32 = 100;

    fn unit(self: SliderScale) f32 {
        assert(self.min < self.max);
        assert(self.step >= 0);
        if (self.step > 0) return self.step;
        return (self.max - self.min) / continuous_stop_count;
    }

    fn last(self: SliderScale) f32 {
        const stops = @floor((self.max - self.min) / self.unit() + stop_tolerance);
        assert(stops >= 1);
        return stops;
    }

    fn pageStops(self: SliderScale) f32 {
        const stops = @max(1, @round(self.last() / 10));
        assert(stops <= self.last());
        return stops;
    }

    fn snap(self: SliderScale, value: f32) f32 {
        assert(std.math.isFinite(value));
        const clamped = std.math.clamp(value, self.min, self.max);
        if (self.step == 0) return clamped;
        const index = std.math.clamp(@round((clamped - self.min) / self.step), 0, self.last());
        return self.stop(index);
    }

    fn move(self: SliderScale, value: f32, count: f32) f32 {
        assert(std.math.isFinite(value));
        assert(count != 0);
        if (self.step == 0) {
            return std.math.clamp(value + count * self.unit(), self.min, self.max);
        }
        var position = (value - self.min) / self.step;
        if (@abs(position - @round(position)) < stop_tolerance) position = @round(position);
        const from = if (count > 0) @floor(position) else @ceil(position);
        return self.stop(std.math.clamp(from + count, 0, self.last()));
    }

    fn stop(self: SliderScale, index: f32) f32 {
        assert(self.step > 0);
        assert(index >= 0);
        assert(index <= self.last());
        const value = @min(self.min + index * self.step, self.max);
        assert(value >= self.min);
        return value;
    }
};

fn sliderFraction(value: f32, min: f32, max: f32) f32 {
    assert(min < max);
    assert(value >= min);
    assert(value <= max);
    const fraction = (value - min) / (max - min);
    assert(fraction >= 0);
    assert(fraction <= 1);
    return fraction;
}

fn sliderDecimals(step: ?f32, range: f32) u8 {
    assert(range > 0);
    const size = step orelse {
        if (range >= 100) return 0;
        return if (range >= 10) 1 else 2;
    };
    assert(size > 0);
    var scaled = size;
    var decimals: u8 = 0;
    while (decimals < slider_decimals_max) : (decimals += 1) {
        if (@abs(scaled - @round(scaled)) < 1e-3) break;
        scaled *= 10;
    }
    assert(decimals <= slider_decimals_max);
    return decimals;
}

fn sliderValueText(buffer: *[slider_value_bytes_max]u8, value: f32, decimals: u8) []const u8 {
    assert(std.math.isFinite(value));
    assert(decimals <= slider_decimals_max);
    comptime assert(std.fmt.count("{d:.[1]}", .{
        -std.math.floatMax(f32),
        slider_decimals_max,
    }) <= slider_value_bytes_max);
    const text = std.fmt.bufPrint(buffer, "{d:.[1]}", .{ value, decimals }) catch unreachable;
    assert(text.len > 0);
    return text;
}

const SliderTrack = struct {
    before: f32,
    travel: f32,
    thumb: f32,
    state: Theme.ControlState,
    focused: bool,

    pub fn render(self: SliderTrack, cx: *Cx) void {
        assert(self.travel > 0);
        assert(self.before >= 0);
        assert(self.before <= self.travel);
        assert(self.thumb > 0);
        const theme = cx.theme();
        const colors = theme.controlColors(.primary, self.state);
        const lit = self.state == .hovered or self.state == .pressed;
        const track = self.thumb * slider_track_thumb_fraction;
        const rest_alpha: f32 = if (self.state == .disabled) 0.2 else 0.35;
        const ring = if (self.focused) theme.controlFocusColor() else colors.background;
        cx.render(ui.box(.{ .style = .{
            .width = .{ .fixed = self.before },
            .height = .{ .fixed = track },
            .background = .{ .rgba = colors.background },
            .corner_radius = .all(track / 2),
        } }, .{}));
        cx.render(ui.box(.{ .style = .{
            .width = .{ .fixed = self.thumb },
            .height = .{ .fixed = self.thumb },
            .background = .{ .rgba = colors.foreground },
            .border = .{ .width = 2, .color = .{ .rgba = ring } },
            .corner_radius = .all(self.thumb / 2),
            .shadow = if (lit)
                .{ .blur = 8, .color = .{ .rgba = colors.background.withAlpha(0.45) } }
            else
                .{ .blur = 3, .offset_y = 1 },
        } }, .{}));
        cx.render(ui.box(.{ .style = .{
            .width = .{ .fixed = self.travel - self.before },
            .height = .{ .fixed = track },
            .background = .{ .rgba = theme.muted.withAlpha(rest_alpha) },
            .corner_radius = .all(track / 2),
        } }, .{}));
    }
};

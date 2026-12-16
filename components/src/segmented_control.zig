const std = @import("std");
const gooey = @import("gooey");
const selection = @import("selection.zig");
const checkbox = @import("checkbox.zig");

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Effects = gooey.Effects;
const ElementId = gooey.ElementId;
const Key = gooey.Key;
const Theme = gooey.Theme;

/// One choice of a few, drawn as a row of segments inside a muted track. Its semantics
/// match RadioGroup: a group of radios, one tab stop, and arrow keys that select and wrap.
pub const SegmentedControl = struct {
    key: []const u8,
    options: selection.Options,
    selected: ?usize = null,
    size: Theme.ControlSize = .medium,
    /// Null fits the segments to their labels; a width shares it equally between them.
    width: ?f32 = null,
    disabled: bool = false,
    /// Required; optional only so a FormField can supply its label.
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,

    pub fn render(self: SegmentedControl, cx: *Cx) void {
        assert(self.key.len > 0);
        const name = self.accessible_name orelse std.debug.panic(
            "SegmentedControl \"{s}\" needs an accessible_name",
            .{self.key},
        );
        assert(name.len > 0);
        const count = selection.option_labels(&self.options).len;
        assert(count > 0);
        if (self.selected) |index| assert(index < count);
        if (self.width) |width| assert(width > 0);
        if (count > segment_count_max) std.debug.panic(
            "SegmentedControl \"{s}\" of {d} options: capacity {d}",
            .{ self.key, count, segment_count_max },
        );
        const theme = cx.theme();
        const metrics = theme.controlMetrics(self.size);
        const key = Key{ .name = self.key };
        const id = cx.id(key);
        const handle = cx.retain(SegmentKeys, id, .frame, SegmentKeys.init);
        const keys = cx.get(SegmentKeys, handle);
        const options_key = keys.options.update(&self.options, cx.frame_number(), id);
        const track_state: Theme.ControlState = if (self.disabled) .disabled else .rest;
        const track = theme.controlColors(.secondary, track_state).background;
        cx.render(ui.box(.{
            .key = key,
            .style = .{ .width = if (self.width) |width| .{ .fixed = width } else .fit },
            .a11y = .{
                .role = .group,
                .label = name,
                .description = self.accessible_description,
                .disabled = self.disabled,
            },
        }, .{
            ui.box(.{ .key = options_key, .style = .{
                .direction = .row,
                .width = if (self.width != null) .fill else .fit,
                .height = .{ .fixed = metrics.min_height },
                .padding = .all(track_inset),
                .gap = track_inset,
                .alignment = .center_cross,
                .background = .{ .rgba = track },
                .corner_radius = .all(metrics.radius),
            } }, .{Segments{ .control = &self, .keys = handle }}),
        }));
    }
};

pub const segment_count_max: u32 = 16;

/// Space between the track edge and its segments, as in shadcn's 3 px tab list.
const track_inset: f32 = 3;

comptime {
    assert(segment_count_max <= selection.select_option_count_max);
    assert(segment_count_max <= std.math.maxInt(u16));
    assert(@sizeOf(SegmentKeys) <= 64);
}

const SegmentKeys = struct {
    options: selection.OptionKeys,

    const Arg = packed struct(u32) {
        index: u16,
        count: u16,
    };

    fn init(self: *SegmentKeys) void {
        self.options = .{};
    }

    fn segment(self: *const SegmentKeys, index: u16) ElementId {
        assert(self.options.parent.isKeyed());
        assert(index < segment_count_max);
        return self.options.parent.child(.{ .index = index });
    }

    fn onKey(self: *SegmentKeys, arg: Arg, effects: *Effects) void {
        assert(arg.count > 0);
        assert(arg.index < arg.count);
        const event = effects.inputEvent() orelse return;
        if (event.* != .key_down) return;
        const modifiers = event.key_down.modifiers;
        if (modifiers.cmd or modifiers.ctrl or modifiers.alt) return;
        const target: u16 = switch (event.key_down.key) {
            .down, .right => (arg.index + 1) % arg.count,
            .up, .left => (arg.index + arg.count - 1) % arg.count,
            else => return,
        };
        assert(target < arg.count);
        effects.click(self.segment(target));
        effects.focus(self.segment(target));
        effects.stopPropagation();
    }
};

const Segments = struct {
    control: *const SegmentedControl,
    keys: gooey.Handle(SegmentKeys),

    pub fn render(self: Segments, cx: *Cx) void {
        const control = self.control;
        const labels = selection.option_labels(&control.options);
        if (labels.len > segment_count_max) std.debug.panic(
            "SegmentedControl of {d} segments: capacity {d}",
            .{ labels.len, segment_count_max },
        );
        const count: u16 = @intCast(labels.len);
        const tab_stop = control.selected orelse 0;
        for (labels, 0..) |label, index| {
            const position: u16 = @intCast(index);
            const enabled = !control.disabled;
            cx.render(Segment{
                .label = label,
                .size = control.size,
                .fill = control.width != null,
                .position = position,
                .count = count,
                .selected = control.selected == index,
                .tab_stop = tab_stop == index,
                .disabled = control.disabled,
                .on_select = if (enabled)
                    selection.option_handler(&control.options, cx, position)
                else
                    null,
                .on_key = if (enabled) cx.on(SegmentKeys.onKey, .{
                    .entity = self.keys,
                    .arg = SegmentKeys.Arg{ .index = position, .count = count },
                }) else null,
            });
        }
    }
};

const Segment = struct {
    label: []const u8,
    size: Theme.ControlSize,
    fill: bool,
    position: u16,
    count: u16,
    selected: bool,
    tab_stop: bool,
    disabled: bool,
    on_select: ?Handler,
    on_key: ?Handler,

    pub fn render(self: Segment, cx: *Cx) void {
        assert(self.position < self.count);
        if (self.selected) assert(self.tab_stop);
        if (self.disabled) assert(self.on_select == null);
        const theme = cx.theme();
        const metrics = theme.controlMetrics(self.size);
        const key = Key{ .index = self.position };
        const id = cx.id(key);
        const state = checkbox.controlState(cx, id, self.disabled);
        const focused = !self.disabled and cx.focusVisibleWithin(id);
        // The selected segment lifts onto the input surface; the rest stay ghosts on
        // the track, so pointer feedback never hides which segment is chosen.
        const colors = theme.controlColors(if (self.selected) .input else .ghost, state);
        const rest_border = if (self.selected) colors.border else null;
        const border = if (focused) theme.controlFocusColor() else rest_border;
        const height = metrics.min_height - 2 * track_inset;
        assert(height > @as(f32, @floatFromInt(metrics.font_size)));
        cx.render(ui.box(.{
            .key = key,
            .style = .{
                .width = if (self.fill) .{ .grow = 1 } else .fit,
                .height = .{ .fixed = height },
                .padding = .symmetric(metrics.padding_x, 0),
                .alignment = .center,
                .background = .{ .rgba = colors.background },
                .border = if (border) |color| .{
                    .width = if (focused) 2 else 1,
                    .color = .{ .rgba = color },
                } else null,
                .corner_radius = .all(@max(metrics.radius - track_inset, 0)),
                .shadow = if (self.selected) .{ .blur = 2, .offset_y = 1 } else null,
                .cursor = if (self.disabled) .default else .pointer,
            },
            .focusable = !self.disabled,
            .tab_stop = self.tab_stop,
            .on_click = self.on_select,
            .on_key = self.on_key,
            .a11y = .{
                .role = .radio,
                .label = self.label,
                .checked = self.selected,
                .disabled = self.disabled,
                .pos_in_set = self.position + 1,
                .set_size = self.count,
            },
        }, .{
            ui.text(self.label, .{
                .size = metrics.font_size,
                .weight = .medium,
                .color = .{ .rgba = colors.foreground },
            }),
        }));
    }
};

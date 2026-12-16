const std = @import("std");
const gooey = @import("gooey");
const selection = @import("selection.zig");

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Effects = gooey.Effects;
const ElementId = gooey.ElementId;
const Key = gooey.Key;
const Theme = gooey.Theme;
const checkbox = @import("checkbox.zig");

pub const RadioGroup = struct {
    key: []const u8,
    options: selection.Options,
    selected: ?usize = null,
    size: Theme.ControlSize = .medium,
    label: ?[]const u8 = null,
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,

    pub fn render(self: RadioGroup, cx: *Cx) void {
        assert(self.key.len > 0);
        const count = selection.option_labels(&self.options).len;
        assert(count > 0);
        assert(self.accessible_name != null or self.label != null);
        if (self.selected) |index| assert(index < count);
        if (count > radio_option_count_max) std.debug.panic(
            "RadioGroup \"{s}\" of {d} options: capacity {d}",
            .{ self.key, count, radio_option_count_max },
        );
        const metrics = cx.theme().controlMetrics(self.size);
        const key = Key{ .name = self.key };
        const id = cx.id(key);
        const handle = cx.retain(RadioKeys, id, .frame, RadioKeys.init);
        const keys = cx.get(RadioKeys, handle);
        const options_key = keys.options.update(&self.options, cx.frame_number(), id);
        cx.render(ui.box(.{
            .key = key,
            .style = .{ .gap = metrics.gap / 2 },
            .a11y = .{
                .role = .group,
                .label = self.accessible_name orelse self.label,
                .description = self.accessible_description,
            },
        }, .{
            if (self.label) |label| ui.text(label, .{
                .size = metrics.font_size,
                .weight = .medium,
                .color = .text,
            }) else null,
            ui.box(.{
                .key = options_key,
                .style = .{ .gap = 0 },
            }, .{RadioOptions{ .group = &self, .keys = handle }}),
        }));
    }
};

pub const radio_option_count_max: u32 = 256;

comptime {
    assert(radio_option_count_max <= selection.select_option_count_max);
    assert(@sizeOf(RadioKeys) <= 64);
}

const RadioKeys = struct {
    options: selection.OptionKeys,

    const Arg = packed struct(u32) {
        index: u16,
        count: u16,
    };

    comptime {
        assert(radio_option_count_max <= std.math.maxInt(u16));
    }

    fn init(self: *RadioKeys) void {
        self.options = .{};
    }

    fn option(self: *const RadioKeys, index: u16) ElementId {
        assert(self.options.parent.isKeyed());
        assert(index < radio_option_count_max);
        return self.options.parent.child(.{ .index = index });
    }

    fn onKey(self: *RadioKeys, arg: Arg, effects: *Effects) void {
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
        effects.click(self.option(target));
        effects.focus(self.option(target));
        effects.stopPropagation();
    }
};

const RadioOptions = struct {
    group: *const RadioGroup,
    keys: gooey.Handle(RadioKeys),

    pub fn render(self: RadioOptions, cx: *Cx) void {
        const group = self.group;
        const labels = selection.option_labels(&group.options);
        assert(labels.len <= radio_option_count_max);
        const count: u16 = @intCast(labels.len);
        const tab_stop = group.selected orelse 0;
        for (labels, 0..) |label, index| {
            const position: u16 = @intCast(index);
            cx.render(RadioOption{
                .label = label,
                .size = group.size,
                .position = position,
                .count = count,
                .selected = group.selected == index,
                .tab_stop = tab_stop == index,
                .on_select = selection.option_handler(&group.options, cx, position),
                .on_key = cx.on(RadioKeys.onKey, .{
                    .entity = self.keys,
                    .arg = RadioKeys.Arg{ .index = position, .count = count },
                }),
            });
        }
    }
};

const RadioOption = struct {
    label: []const u8,
    size: Theme.ControlSize,
    position: u16,
    count: u16,
    selected: bool,
    tab_stop: bool,
    on_select: Handler,
    on_key: Handler,

    pub fn render(self: RadioOption, cx: *Cx) void {
        assert(self.position < self.count);
        if (self.selected) assert(self.tab_stop);
        const theme = cx.theme();
        const metrics = theme.controlMetrics(self.size);
        const key = Key{ .index = self.position };
        const id = cx.id(key);
        const state = checkbox.controlState(cx, id, false);
        const focused = cx.focusVisibleWithin(id);
        // The ring keeps the field surface; selection draws the primary fill as the
        // ring and dot so both stay legible against the surface in every theme.
        const field = theme.controlColors(.input, state);
        const mark = theme.controlColors(.primary, state).background;
        const rest_border = if (self.selected) mark else field.border orelse field.foreground;
        const border = if (focused) theme.controlFocusColor() else rest_border;
        const ring = checkbox.Checkbox.indicatorEdge(metrics);
        const dot = @round(ring * 0.55);
        assert(dot > 0);
        assert(dot < ring);
        cx.render(ui.box(.{
            .key = key,
            .style = .{
                .direction = .row,
                .height = .{ .fixed = metrics.min_height },
                .gap = metrics.gap,
                .alignment = .center_cross,
                .cursor = .pointer,
            },
            .focusable = true,
            .tab_stop = self.tab_stop,
            .on_click = self.on_select,
            .on_key = self.on_key,
            .a11y = .{
                .role = .radio,
                .label = self.label,
                .checked = self.selected,
                .pos_in_set = self.position + 1,
                .set_size = self.count,
            },
        }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = ring },
                .height = .{ .fixed = ring },
                .corner_radius = .all(ring / 2),
                .border = .{ .width = 2, .color = .{ .rgba = border } },
                .background = .{ .rgba = field.background },
                .alignment = .center,
            } }, .{
                if (self.selected) ui.box(.{ .style = .{
                    .width = .{ .fixed = dot },
                    .height = .{ .fixed = dot },
                    .corner_radius = .all(dot / 2),
                    .background = .{ .rgba = mark },
                } }, .{}) else null,
            }),
            ui.text(self.label, .{
                .size = metrics.font_size,
                .color = .{ .rgba = field.foreground },
            }),
        }));
    }
};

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

/// A row of tabs inside a muted track above one panel, as in shadcn's Tabs. The caller
/// passes only the selected tab's content as `panel`, so hidden panels never build and
/// never reach the accessibility tree. The list is one tab stop: Left and Right select
/// and wrap, Home and End jump to the ends, and focus follows the selection.
pub fn Tabs(comptime Panel: type) type {
    return struct {
        key: []const u8,
        options: selection.Options,
        selected: usize,
        panel: Panel,
        size: Theme.ControlSize = .medium,
        disabled: bool = false,
        /// Names the tab list; required, optional only so a FormField can supply it.
        accessible_name: ?[]const u8 = null,
        accessible_description: ?[]const u8 = null,

        const Self = @This();

        pub fn render(self: Self, cx: *Cx) void {
            assert(self.key.len > 0);
            const name = self.accessible_name orelse std.debug.panic(
                "Tabs \"{s}\" needs an accessible_name",
                .{self.key},
            );
            assert(name.len > 0);
            const labels = selection.option_labels(&self.options);
            if (labels.len > tab_count_max) std.debug.panic(
                "Tabs \"{s}\" of {d} tabs: capacity {d}",
                .{ self.key, labels.len, tab_count_max },
            );
            assert(labels.len > 0);
            assert(self.selected < labels.len);
            const theme = cx.theme();
            const metrics = theme.controlMetrics(self.size);
            const key = Key{ .name = self.key };
            const id = cx.id(key);
            const handle = cx.retain(TabKeys, id, .frame, TabKeys.init);
            const keys = cx.get(TabKeys, handle);
            const options_key = keys.options.update(&self.options, cx.frame_number(), id);
            const track_state: Theme.ControlState = if (self.disabled) .disabled else .rest;
            const track = theme.controlColors(.secondary, track_state).background;
            cx.render(ui.box(.{
                .key = key,
                .style = .{ .gap = metrics.gap },
            }, .{
                ui.box(.{
                    .key = options_key,
                    .style = .{
                        .direction = .row,
                        .height = .{ .fixed = metrics.min_height },
                        .padding = .all(track_inset),
                        .gap = track_inset,
                        .alignment = .center_cross,
                        .background = .{ .rgba = track },
                        .corner_radius = .all(metrics.radius),
                    },
                    .a11y = .{
                        .role = .tablist,
                        .label = name,
                        .description = self.accessible_description,
                        .disabled = self.disabled,
                    },
                }, .{TabList{
                    .options = &self.options,
                    .selected = @intCast(self.selected),
                    .size = self.size,
                    .disabled = self.disabled,
                    .keys = handle,
                }}),
                // The panel takes its tab's label: the model has no labelled-by relation.
                ui.box(.{
                    .key = .{ .name = "panel" },
                    .a11y = .{ .role = .tabpanel, .label = labels[self.selected] },
                }, .{self.panel}),
            }));
        }
    };
}

pub const tab_count_max: u32 = 16;

/// Space between the track edge and its tabs: shadcn's 3 px tab list padding.
const track_inset: f32 = 3;

comptime {
    assert(tab_count_max <= selection.select_option_count_max);
    assert(tab_count_max <= std.math.maxInt(u16));
    assert(@sizeOf(TabKeys) <= 64);
}

const TabKeys = struct {
    options: selection.OptionKeys,

    const Arg = packed struct(u32) {
        index: u16,
        count: u16,
    };

    fn init(self: *TabKeys) void {
        self.options = .{};
    }

    fn tab(self: *const TabKeys, index: u16) ElementId {
        assert(self.options.parent.isKeyed());
        assert(index < tab_count_max);
        return self.options.parent.child(.{ .index = index });
    }

    fn onKey(self: *TabKeys, arg: Arg, effects: *Effects) void {
        assert(arg.count > 0);
        assert(arg.index < arg.count);
        const event = effects.inputEvent() orelse return;
        if (event.* != .key_down) return;
        const modifiers = event.key_down.modifiers;
        if (modifiers.cmd or modifiers.ctrl or modifiers.alt) return;
        // A horizontal tab list leaves Up and Down to the page, per the WAI-ARIA pattern.
        const target: u16 = switch (event.key_down.key) {
            .right => (arg.index + 1) % arg.count,
            .left => (arg.index + arg.count - 1) % arg.count,
            .home => 0,
            .end => arg.count - 1,
            else => return,
        };
        assert(target < arg.count);
        effects.click(self.tab(target));
        effects.focus(self.tab(target));
        effects.stopPropagation();
    }
};

const TabList = struct {
    options: *const selection.Options,
    selected: u16,
    size: Theme.ControlSize,
    disabled: bool,
    keys: gooey.Handle(TabKeys),

    pub fn render(self: TabList, cx: *Cx) void {
        const labels = selection.option_labels(self.options);
        assert(labels.len <= tab_count_max);
        assert(self.selected < labels.len);
        const count: u16 = @intCast(labels.len);
        const enabled = !self.disabled;
        for (labels, 0..) |label, index| {
            const position: u16 = @intCast(index);
            cx.render(Tab{
                .label = label,
                .size = self.size,
                .position = position,
                .count = count,
                .selected = self.selected == position,
                .disabled = self.disabled,
                .on_select = if (enabled)
                    selection.option_handler(self.options, cx, position)
                else
                    null,
                .on_key = if (enabled) cx.on(TabKeys.onKey, .{
                    .entity = self.keys,
                    .arg = TabKeys.Arg{ .index = position, .count = count },
                }) else null,
            });
        }
    }
};

const Tab = struct {
    label: []const u8,
    size: Theme.ControlSize,
    position: u16,
    count: u16,
    selected: bool,
    disabled: bool,
    on_select: ?Handler,
    on_key: ?Handler,

    pub fn render(self: Tab, cx: *Cx) void {
        assert(self.position < self.count);
        if (self.disabled) assert(self.on_select == null);
        if (self.disabled) assert(self.on_key == null);
        const theme = cx.theme();
        const metrics = theme.controlMetrics(self.size);
        const key = Key{ .index = self.position };
        const id = cx.id(key);
        const state = checkbox.controlState(cx, id, self.disabled);
        const focused = !self.disabled and cx.focusVisibleWithin(id);
        // The selected tab lifts onto the input surface; the rest stay ghosts on the track.
        const colors = theme.controlColors(if (self.selected) .input else .ghost, state);
        const rest_border = if (self.selected) colors.border else null;
        const border = if (focused) theme.controlFocusColor() else rest_border;
        const height = metrics.min_height - 2 * track_inset;
        assert(height > @as(f32, @floatFromInt(metrics.font_size)));
        cx.render(ui.box(.{
            .key = key,
            .style = .{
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
            .tab_stop = self.selected,
            .on_click = self.on_select,
            .on_key = self.on_key,
            .a11y = .{
                .role = .tab,
                .label = self.label,
                .selected = self.selected,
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

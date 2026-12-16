const std = @import("std");
const gooey = @import("gooey");
const selection = @import("selection.zig");
const checkmark_path = @import("checkbox.zig").checkmark_path;
const Lucide = @import("lucide.zig").Lucide;

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Effects = gooey.Effects;
const ElementId = gooey.ElementId;
const Key = gooey.Key;
const KeyCode = gooey.input.KeyCode;
const Theme = gooey.Theme;
const select_option_count_max = selection.select_option_count_max;
const popup_gap = 4;

pub const Select = struct {
    key: []const u8,
    options: selection.Options,
    selected: ?usize = null,
    placeholder: []const u8 = "Select...",
    disabled: bool = false,
    size: Theme.ControlSize = .medium,
    width: f32 = 200,
    /// An explicit value keeps the custom trigger height and option insets.
    padding: ?f32 = null,
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,

    pub fn render(self: Select, cx: *Cx) void {
        assert(self.key.len > 0);
        const count = selection.option_labels(&self.options).len;
        if (self.selected) |index| assert(index < count);
        if (count > select_option_count_max) std.debug.panic(
            "Select \"{s}\" of {d} options: capacity {d}",
            .{ self.key, count, select_option_count_max },
        );
        const theme = cx.theme();
        const key = Key{ .name = self.key };
        const id = cx.id(key);
        const handle = cx.retain(SelectState, id, .frame, SelectState.init);
        const state = cx.get(SelectState, handle);
        state.root = id;
        const frame = cx.frame_number();
        if (frame - state.options.last_frame != 1) state.open = false;
        if (self.disabled) state.open = false;
        const open = state.open;
        // Down from the closed trigger focuses the next menu before it is rendered.
        if (!open) state.options.first_frame = 0;
        const menu_key = state.options.update(&self.options, frame, id);
        const metrics = theme.controlMetrics(self.size);
        const trigger_height = if (self.padding) |padding|
            @as(f32, @floatFromInt(metrics.font_size)) + padding * 2 + 4
        else
            metrics.min_height;
        cx.render(ui.box(.{
            .key = key,
            .style = .{
                .width = .{ .fixed = self.width },
                .corner_radius = .all(metrics.radius),
            },
            .focusable = !self.disabled,
            .on_key = if (self.disabled) null else cx.on(SelectState.onKey, .{
                .entity = handle,
                .arg = self.keyArg(SelectState.on_combobox, open),
            }),
            .on_click = if (open) cx.on(SelectState.close, .{ .entity = handle }) else null,
            .on_click_outside = if (open) cx.on(SelectState.close, .{ .entity = handle }) else null,
            .a11y = .{
                .role = .combobox,
                .label = self.accessible_name orelse self.placeholder,
                .description = self.accessible_description,
                .value = self.displayText(),
                .expanded = open,
                .has_popup = true,
                .disabled = self.disabled,
            },
        }, .{
            SelectTrigger{
                .select = &self,
                .open = open,
                .focused = !self.disabled and cx.focusVisibleWithin(id),
                .height = trigger_height,
                .keys = handle,
            },
            if (open) SelectMenu{
                .select = &self,
                .key = menu_key,
                .offset_y = trigger_height,
                .keys = handle,
            } else null,
        }));
    }

    fn displayText(self: *const Select) []const u8 {
        const index = self.selected orelse return self.placeholder;
        return selection.option_labels(&self.options)[index];
    }

    fn keyArg(self: *const Select, focused: u16, open: bool) SelectState.Arg {
        const count = selection.option_labels(&self.options).len;
        assert(count <= select_option_count_max);
        const start = self.selected orelse 0;
        return .{
            .focused = focused,
            .count = @intCast(count),
            .start = @intCast(start),
            .open = open,
        };
    }
};

comptime {
    assert(@sizeOf(SelectState) <= 64);
}

const SelectState = struct {
    root: ElementId,
    open: bool,
    options: selection.OptionKeys = .{},

    const on_combobox: u16 = std.math.maxInt(u16);

    const Arg = packed struct(u64) {
        focused: u16,
        count: u16,
        start: u16,
        open: bool,
        padding: u15 = 0,
    };

    comptime {
        assert(select_option_count_max < on_combobox);
    }

    fn init(self: *SelectState) void {
        self.* = .{ .root = .root, .open = false };
    }

    fn openMenu(self: *SelectState, effects: *Effects) void {
        assert(self.root.isKeyed());
        self.open = true;
        effects.requestRender();
    }

    fn close(self: *SelectState, effects: *Effects) void {
        self.open = false;
        effects.requestRender();
    }

    fn trigger(self: *const SelectState) ElementId {
        assert(self.root.isKeyed());
        return self.root.child(.{ .name = "trigger" });
    }

    fn option(self: *const SelectState, index: u16) ElementId {
        assert(self.root.isKeyed());
        assert(index < select_option_count_max);
        return self.options.parent.child(.{ .index = index });
    }

    fn onKey(self: *SelectState, arg: Arg, effects: *Effects) void {
        assert(self.root.isKeyed());
        assert(arg.start < @max(arg.count, 1));
        const event = effects.inputEvent() orelse return;
        if (event.* != .key_down) return;
        const key = event.key_down;
        if (key.modifiers.cmd or key.modifiers.ctrl or key.modifiers.alt) return;
        if (arg.focused == on_combobox) {
            self.comboboxKey(arg, key.key, effects);
        } else {
            assert(arg.open);
            assert(arg.focused < arg.count);
            self.optionKey(arg, key.key, effects);
        }
    }

    fn comboboxKey(self: *SelectState, arg: Arg, key: KeyCode, effects: *Effects) void {
        assert(arg.focused == on_combobox);
        assert(arg.start < @max(arg.count, 1));
        switch (key) {
            .@"return", .keypad_enter, .space, .down, .up => {
                const choosing = key != .down and key != .up;
                if (arg.open and choosing) {
                    effects.click(self.trigger());
                } else {
                    if (!arg.open) effects.click(self.trigger());
                    if (arg.count > 0) effects.focus(self.option(arg.start));
                }
                effects.stopPropagation();
            },
            .escape => if (arg.open) {
                effects.click(self.trigger());
                effects.focus(self.root);
                effects.stopPropagation();
            },
            .tab => if (arg.open) {
                effects.click(self.trigger());
                effects.focus(self.root);
            },
            else => {},
        }
    }

    fn optionKey(self: *SelectState, arg: Arg, key: KeyCode, effects: *Effects) void {
        assert(arg.count > 0);
        assert(arg.focused < arg.count);
        const last = arg.count - 1;
        const target: u16 = switch (key) {
            .down => @min(arg.focused + 1, last),
            .up => arg.focused -| 1,
            .home => 0,
            .end => last,
            .@"return", .keypad_enter, .space => {
                effects.click(self.option(arg.focused));
                self.close(effects);
                effects.focus(self.root);
                effects.stopPropagation();
                return;
            },
            else => return,
        };
        assert(target <= last);
        effects.focus(self.option(target));
        effects.stopPropagation();
    }
};

const SelectTrigger = struct {
    select: *const Select,
    open: bool,
    focused: bool,
    height: f32,
    keys: gooey.Handle(SelectState),

    pub fn render(self: SelectTrigger, cx: *Cx) void {
        const select = self.select;
        assert(self.height > 0);
        const theme = cx.theme();
        const metrics = theme.controlMetrics(select.size);
        const key = Key{ .name = "trigger" };
        const id = cx.id(key);
        const state: Theme.ControlState = if (select.disabled) .disabled else if (self.open or
            cx.pressed(id)) .pressed else if (cx.hovered(id)) .hovered else .rest;
        const colors = theme.controlColors(.input, state);
        const border = if (self.open or self.focused) theme.controlFocusColor() else colors.border;
        const chevron = &chevrons[@intFromBool(self.open)][@backingInt(state)];
        var on_click: ?Handler = null;
        if (!select.disabled) {
            on_click = if (self.open)
                cx.on(SelectState.close, .{ .entity = self.keys })
            else
                cx.on(SelectState.openMenu, .{ .entity = self.keys });
        }
        cx.render(ui.box(.{
            .key = key,
            .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .fixed = self.height },
                .padding = if (select.padding) |padding|
                    .symmetric(padding, padding / 2)
                else
                    .symmetric(metrics.padding_x, 0),
                .background = .{ .rgba = colors.background },
                .border = if (border) |color|
                    .{ .width = 1, .color = .{ .rgba = color } }
                else
                    null,
                .corner_radius = .all(metrics.radius),
                .direction = .row,
                .gap = metrics.gap,
                .alignment = .{ .main = .space_between, .cross = .center },
                .cursor = if (select.disabled) null else .pointer,
            },
            .on_click = on_click,
        }, .{
            // A long label shrinks to an ellipsis so the chevron keeps its slot.
            ui.box(.{ .style = .{ .width = .fill } }, .{
                ui.text(select.displayText(), .{
                    .size = metrics.font_size,
                    .color = .{ .rgba = colors.foreground },
                    .overflow = .ellipsis,
                }),
            }),
            ui.paint(SelectIcon, chevron, SelectIcon.paint, .{
                .width = .{ .fixed = 16 },
                .height = .{ .fixed = 16 },
            }),
        }));
    }
};

const SelectMenu = struct {
    select: *const Select,
    key: Key,
    offset_y: f32,
    keys: gooey.Handle(SelectState),

    pub fn render(self: SelectMenu, cx: *Cx) void {
        const select = self.select;
        assert(!select.disabled);
        assert(self.offset_y > 0);
        const theme = cx.theme();
        const colors = theme.controlColors(.input, .rest);
        cx.render(ui.box(.{
            .key = self.key,
            .layer = .{
                .kind = .popover,
                .anchor = .{ .parent = .{ .y = self.offset_y + popup_gap } },
                .clip = .escape,
            },
            .style = .{
                .width = .{ .fixed = select.width },
                .padding = .all(4),
                .background = .{ .rgba = colors.background },
                .border = if (colors.border) |color|
                    .{ .width = 1, .color = .{ .rgba = color } }
                else
                    null,
                .corner_radius = .all(theme.radius_md),
                .gap = 2,
                .shadow = .{ .blur = 12, .offset_y = 4 },
            },
            .a11y = .{
                .role = .listbox,
                .label = select.accessible_name orelse select.placeholder,
            },
        }, .{SelectOptions{ .select = select, .keys = self.keys }}));
    }
};

const SelectOptions = struct {
    select: *const Select,
    keys: gooey.Handle(SelectState),

    pub fn render(self: SelectOptions, cx: *Cx) void {
        const select = self.select;
        const labels = selection.option_labels(&select.options);
        assert(labels.len <= select_option_count_max);
        const set_size: u16 = @intCast(labels.len);
        for (labels, 0..) |label, index| {
            cx.render(SelectOption{
                .select = select,
                .keys = self.keys,
                .label = label,
                .position = @intCast(index),
                .set_size = set_size,
            });
        }
    }
};

/// One listbox row: its pointer state, colors, handlers and accessibility node.
const SelectOption = struct {
    select: *const Select,
    keys: gooey.Handle(SelectState),
    label: []const u8,
    position: u16,
    set_size: u16,

    pub fn render(self: SelectOption, cx: *Cx) void {
        const select = self.select;
        assert(self.position < self.set_size);
        const theme = cx.theme();
        const metrics = theme.controlMetrics(select.size);
        const key = Key{ .index = self.position };
        const id = cx.id(key);
        const chosen = select.selected == self.position;
        const state: Theme.ControlState = if (cx.pressed(id))
            .pressed
        else if (cx.hovered(id) or cx.focused(id)) .hovered else .rest;
        const colors = theme.controlColors(.input, state);
        const check = &select_checks[@backingInt(state)];
        cx.render(ui.box(.{
            .key = key,
            .style = .{
                .width = .{ .grow = 1 },
                .height = if (select.padding == null) .{ .fixed = metrics.min_height } else .fit,
                .padding = if (select.padding) |value|
                    .symmetric(value, value * 0.7)
                else
                    .symmetric(metrics.gap, 0),
                .background = if (state == .rest) null else .{ .rgba = colors.background },
                .corner_radius = .all(theme.radius_sm),
                .direction = .row,
                .gap = metrics.gap,
                .alignment = .{ .main = .space_between, .cross = .center },
                .cursor = .pointer,
            },
            .focusable = true,
            .tab_stop = false,
            .on_click = selection.option_handler(&select.options, cx, self.position),
            .on_key = cx.on(SelectState.onKey, .{
                .entity = self.keys,
                .arg = select.keyArg(self.position, true),
            }),
            .a11y = .{
                .role = .option,
                .label = self.label,
                .selected = chosen,
                .pos_in_set = self.position + 1,
                .set_size = self.set_size,
            },
        }, .{
            // The popup matches the trigger width, so long labels shrink to an ellipsis.
            ui.box(.{ .style = .{ .width = .fill } }, .{
                ui.text(self.label, .{
                    .size = metrics.font_size,
                    .color = .{ .rgba = colors.foreground },
                    .overflow = .ellipsis,
                }),
            }),
            ui.box(.{ .style = .{
                .width = .{ .fixed = 16 },
                .height = .{ .fixed = 16 },
                .alignment = .center,
            } }, .{
                if (chosen) ui.paint(SelectIcon, check, SelectIcon.paint, .{
                    .width = .{ .fixed = 14 },
                    .height = .{ .fixed = 14 },
                }) else null,
            }),
        }));
    }
};

const SelectIcon = struct {
    path: []const u8,
    state: Theme.ControlState,
    kind: enum { chevron, check },

    fn paint(self: *const SelectIcon, painter: *ui.Painter) void {
        assert(self.path.len > 0);
        // The row foreground keeps the icon legible on any custom input palette.
        const color = painter.theme().controlColors(.input, self.state).foreground;
        switch (self.kind) {
            .chevron => painter.svg(self.path, painter.bounds, .{
                .fill = null,
                .stroke = color.withAlpha(color.a * 0.65),
                .stroke_width = 2,
            }),
            .check => painter.svg(self.path, painter.bounds, .{ .fill = color }),
        }
    }
};

const control_states = std.enums.values(Theme.ControlState);

// Paint runs after the build; keep its data in static storage.
const chevrons = blk: {
    var icons: [2][control_states.len]SelectIcon = undefined;
    for ([_][]const u8{ Lucide.chevron_down, Lucide.chevron_up }, &icons) |path, *row| {
        for (control_states) |state| {
            row[@backingInt(state)] = .{ .path = path, .state = state, .kind = .chevron };
        }
    }
    break :blk icons;
};

const select_checks = blk: {
    var icons: [control_states.len]SelectIcon = undefined;
    for (control_states) |state| {
        icons[@backingInt(state)] = .{ .path = checkmark_path, .state = state, .kind = .check };
    }
    break :blk icons;
};

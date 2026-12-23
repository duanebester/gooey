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
const menu_padding = 4;
const menu_row_gap = 2;

/// Rows a menu shows before it scrolls; longer lists scroll inside this height.
pub const select_menu_rows_visible_max: u16 = 8;
/// Typeahead keeps at most this many bytes; further keys extend nothing until it resets.
const select_search_bytes_max: u8 = 32;
/// A pause this long between keys starts a new typeahead prefix, as native lists do.
const select_search_reset_ms: u32 = 1000;

comptime {
    assert(select_menu_rows_visible_max > 0);
    assert(select_menu_rows_visible_max <= select_option_count_max);
    assert(select_search_reset_ms > 0);
}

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
        state.labels = selection.option_labels(&self.options);
        state.expireSearch(cx, open);
        state.revealOnOpen(cx, open, self.selected);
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
            .selected = self.selected != null,
        };
    }
};

comptime {
    // Typeahead moves the state from the 64-byte retained class into the 256-byte one.
    assert(@sizeOf(SelectState) <= 128);
}

const SelectState = struct {
    root: ElementId,
    open: bool,
    options: selection.OptionKeys = .{},
    /// Whether the previous build drew the menu, to detect the build that opens it.
    shown: bool = false,
    /// The latest build's labels, which typeahead matches; see `Options.each`.
    labels: []const []const u8 = &.{},
    /// The typed prefix; a key handler appends, and the next build stamps its time.
    search: [select_search_bytes_max]u8 = undefined,
    search_len: u8 = 0,
    search_typed: bool = false,
    search_at_ns: u64 = 0,

    const on_combobox: u16 = std.math.maxInt(u16);

    const Arg = packed struct(u64) {
        focused: u16,
        count: u16,
        start: u16,
        open: bool,
        selected: bool,
        padding: u14 = 0,
    };

    comptime {
        assert(select_option_count_max < on_combobox);
    }

    fn init(self: *SelectState) void {
        self.* = .{ .root = .root, .open = false };
    }

    /// The menu's first build opens centered on the selection, however it was opened.
    fn revealOnOpen(self: *SelectState, cx: *Cx, open: bool, selected: ?usize) void {
        if (selected) |index| assert(index < self.labels.len);
        const opening = open and !self.shown;
        self.shown = open;
        if (!opening) return;
        assert(self.options.parent.isKeyed());
        const index = selected orelse return;
        cx.scrollTo(self.options.parent, .{ .child = .{
            .key = .{ .index = index },
            .alignment = .center,
        } });
    }

    /// Handlers have no clock, so the first build after a key stamps the prefix and
    /// schedules the build that clears it. A closed menu forgets its prefix.
    fn expireSearch(self: *SelectState, cx: *Cx, open: bool) void {
        assert(self.search_len <= select_search_bytes_max);
        if (!open) {
            self.search_len = 0;
            self.search_typed = false;
            return;
        }
        if (self.search_len == 0) return;
        const now = cx.now();
        if (self.search_typed) {
            self.search_at_ns = now;
            self.search_typed = false;
        }
        assert(now >= self.search_at_ns);
        const elapsed_ns = now - self.search_at_ns;
        const reset_ns = @as(u64, select_search_reset_ms) * std.time.ns_per_ms;
        if (elapsed_ns < reset_ns) {
            // Ceiling division: a nonzero remainder still waits its last partial millisecond.
            const remaining_ns = reset_ns - elapsed_ns;
            const remaining_ms = (remaining_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
            assert(remaining_ms <= select_search_reset_ms);
            cx.requestRenderAfter(@intCast(remaining_ms));
        } else {
            self.search_len = 0;
        }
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
        // Space chooses only while no prefix is pending; during typeahead it is a character.
        const characters = key.characters orelse "";
        const searching = key.key != .space or self.search_len > 0;
        if (searching and searchable(characters)) {
            const current: ?u16 = if (arg.focused != on_combobox)
                arg.focused
            else if (arg.selected) arg.start else null;
            self.searchKey(arg, current, characters, effects);
        } else if (arg.focused == on_combobox) {
            self.comboboxKey(arg, key.key, effects);
        } else {
            assert(arg.open);
            assert(arg.focused < arg.count);
            self.optionKey(arg, key.key, effects);
        }
    }

    /// Typeahead: focuses the next option whose label starts with the typed prefix. One
    /// letter typed again cycles through the options that start with it. On a closed
    /// combobox a match opens the menu on that option, as Down opens it on the selection.
    fn searchKey(
        self: *SelectState,
        arg: Arg,
        current: ?u16,
        characters: []const u8,
        effects: *Effects,
    ) void {
        assert(characters.len > 0);
        assert(self.search_len <= select_search_bytes_max);
        if (current) |index| assert(index < arg.count);
        effects.stopPropagation();
        if (arg.count == 0) return;
        if (self.labels.len != arg.count) return; // The list changed since this row was built.
        if (characters.len > select_search_bytes_max - self.search_len) return;
        @memcpy(self.search[self.search_len..][0..characters.len], characters);
        self.search_len += @intCast(characters.len);
        self.search_typed = true;
        const prefix = self.search[0..self.search_len];
        const repeated = std.mem.allEqual(u8, prefix, prefix[0]);
        const needle = if (repeated) prefix[0..characters.len] else prefix;
        // A fresh letter moves past the current row; a longer prefix may keep it.
        const after = needle.len == characters.len;
        const base = current orelse 0;
        const start = if (after and current != null) (base + 1) % arg.count else base;
        const index = findOption(self.labels, needle, start) orelse return;
        assert(index < arg.count);
        if (!arg.open) effects.click(self.trigger());
        effects.focus(self.option(index));
    }

    /// Visits each label at most once, from `start` and wrapping, so the first match is
    /// the nearest one after the current row. Bounded by `select_option_count_max`.
    fn findOption(labels: []const []const u8, needle: []const u8, start: u16) ?u16 {
        assert(needle.len > 0);
        assert(start < labels.len);
        assert(labels.len <= select_option_count_max);
        const count: u16 = @intCast(labels.len);
        var step: u16 = 0;
        while (step < count) : (step += 1) {
            const index = (start + step) % count;
            if (std.ascii.startsWithIgnoreCase(labels[index], needle)) return index;
        }
        return null;
    }

    /// One printable scalar. Controls such as Return and Tab are excluded, and so is the
    /// private-use plane, where macOS reports arrow, Home and End keys (U+F700-U+F8FF).
    fn searchable(characters: []const u8) bool {
        if (characters.len == 0) return false;
        const length = std.unicode.utf8ByteSequenceLength(characters[0]) catch return false;
        if (length != characters.len) return false;
        const scalar = std.unicode.utf8Decode(characters) catch return false;
        if (scalar < 0x20) return false;
        if (scalar >= 0x7f and scalar < 0xa0) return false;
        return scalar < 0xe000 or scalar > 0xf8ff;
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
        const metrics = theme.controlMetrics(select.size);
        const option_count: u16 = @intCast(selection.option_labels(&select.options).len);
        cx.render(ui.box(popup_box(theme, .{
            .key = self.key,
            .offset_y = self.offset_y,
            .width = select.width,
            .height = menu_height(select.padding, metrics, @max(option_count, 1)),
            .label = select.accessible_name orelse select.placeholder,
        }), .{SelectOptions{ .select = select, .keys = self.keys }}));
    }
};

pub const PopupOptions = struct {
    key: Key,
    /// The control height the popup opens below.
    offset_y: f32,
    width: f32,
    height: f32,
    label: []const u8,
};

/// The listbox popup that Select and Combobox share: trigger width, themed input
/// palette, shadow, and a scroll viewport capped at `select_menu_rows_visible_max` rows.
pub fn popup_box(theme: *const Theme, options: PopupOptions) ui.Box {
    assert(options.offset_y > 0);
    assert(options.width > 0);
    assert(options.height > 0);
    const colors = theme.controlColors(.input, .rest);
    return .{
        .key = options.key,
        .layer = .{
            .kind = .popover,
            .anchor = .{ .parent = .{ .y = options.offset_y + popup_gap } },
            .clip = .escape,
        },
        .style = .{
            .width = .{ .fixed = options.width },
            .height = .{ .fixed = options.height },
            .padding = .all(menu_padding),
            .background = .{ .rgba = colors.background },
            .border = if (colors.border) |color|
                .{ .width = 1, .color = .{ .rgba = color } }
            else
                null,
            .corner_radius = .all(theme.radius_md),
            .gap = menu_row_gap,
            .shadow = .{ .blur = 12, .offset_y = 4 },
            .scroll = .{},
        },
        .a11y = .{ .role = .listbox, .label = options.label },
    };
}

/// The menu fits its rows up to `select_menu_rows_visible_max` and scrolls past them. The height
/// is computed because layout gives a `.fit` box with a maximum that maximum, not its content.
pub fn menu_height(padding: ?f32, metrics: Theme.ControlMetrics, row_count: u16) f32 {
    assert(row_count > 0);
    assert(row_count <= select_option_count_max);
    const rows: f32 = @floatFromInt(@min(row_count, select_menu_rows_visible_max));
    const height = rows * row_height(padding, metrics) + (rows - 1) * menu_row_gap +
        menu_padding * 2;
    assert(height > menu_padding * 2);
    return height;
}

/// Custom padding sizes rows from the font size, as it does the trigger. Whole pixels keep the
/// sum of the rows equal to the menu's height, so a menu that fits never scrolls.
fn row_height(padding: ?f32, metrics: Theme.ControlMetrics) f32 {
    assert(metrics.min_height > 0);
    assert(metrics.font_size > 0);
    const value = padding orelse return metrics.min_height;
    assert(value >= 0);
    return @round(@as(f32, @floatFromInt(metrics.font_size)) + value * 1.4 + 4);
}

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

pub const RowOptions = struct {
    size: Theme.ControlSize,
    padding: ?f32,
    /// Rest, or hovered for the row that pointer, focus or the active option marks.
    state: Theme.ControlState,
};

/// A listbox row as Select and Combobox draw it: label left, check slot right.
pub fn option_row_style(theme: *const Theme, options: RowOptions) ui.Style {
    assert(options.state != .disabled);
    if (options.padding) |value| assert(value >= 0);
    const metrics = theme.controlMetrics(options.size);
    const colors = theme.controlColors(.input, options.state);
    return .{
        .width = .{ .grow = 1 },
        .height = .{ .fixed = row_height(options.padding, metrics) },
        .padding = .symmetric(options.padding orelse metrics.gap, 0),
        .background = if (options.state == .rest) null else .{ .rgba = colors.background },
        .corner_radius = .all(theme.radius_sm),
        .direction = .row,
        .gap = metrics.gap,
        .alignment = .{ .main = .space_between, .cross = .center },
        .cursor = .pointer,
    };
}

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
        cx.render(ui.box(.{
            .key = key,
            .style = option_row_style(theme, .{
                .size = select.size,
                .padding = select.padding,
                .state = state,
            }),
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
                if (chosen) option_check(state) else null,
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

/// The chosen row's check mark, colored for the row's state.
pub fn option_check(state: Theme.ControlState) ui.Paint(SelectIcon) {
    assert(state != .disabled);
    const check = &select_checks[@backingInt(state)];
    assert(check.kind == .check);
    return ui.paint(SelectIcon, check, SelectIcon.paint, .{
        .width = .{ .fixed = 14 },
        .height = .{ .fixed = 14 },
    });
}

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

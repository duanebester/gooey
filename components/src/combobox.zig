const std = @import("std");
const gooey = @import("gooey");
const selection = @import("selection.zig");
const select = @import("select.zig");
const text_field = @import("text_field.zig");
const TextInput = @import("text_input.zig").TextInput;
const IconButton = @import("icon_button.zig").IconButton;
const Lucide = @import("lucide.zig").Lucide;

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const ElementId = gooey.ElementId;
const Key = gooey.Key;
const Theme = gooey.Theme;
const select_option_count_max = selection.select_option_count_max;

/// The filtered list shows at most this many matches; typing narrows the rest into view.
/// It bounds the retained match table (2 bytes each) and the rows built per frame.
pub const combobox_match_count_max: u16 = 64;
const selected_none: u32 = std.math.maxInt(u32);
const active_none: u16 = std.math.maxInt(u16);

comptime {
    assert(combobox_match_count_max > 0);
    assert(combobox_match_count_max <= select_option_count_max);
    assert(select_option_count_max < selected_none);
    assert(combobox_match_count_max < active_none);
}

/// A text field whose typed text filters a listbox of options, case-insensitively by
/// substring. Typing or Down opens it; Up and Down move the active match while focus stays
/// in the field; Enter chooses it; Escape, Tab and clicks outside close it. Choosing an
/// option, or closing while one is chosen, replaces the typed text with its label.
pub const Combobox = struct {
    key: []const u8,
    options: selection.Options,
    /// The typed text, owned by the app as `TextInput.bind` is.
    query: gooey.TextBinding,
    selected: ?usize = null,
    placeholder: []const u8 = "Search...",
    empty_text: []const u8 = "No results found.",
    disabled: bool = false,
    size: Theme.ControlSize = .medium,
    width: f32 = 200,
    accessible_name: ?[]const u8 = null,

    pub fn render(self: Combobox, cx: *Cx) void {
        assert(self.key.len > 0);
        assert(self.width > 0);
        self.checkCapacity();
        const key = Key{ .name = self.key };
        const id = cx.id(key);
        const handle = cx.retain(ComboboxState, id, .frame, ComboboxState.init);
        const state = cx.get(ComboboxState, handle);
        const menu_key = state.update(cx, &self, id);
        const open = state.open;
        // Handlers from a frame that showed another document must not act on this one.
        const target = .{ .entity = handle, .arg = state.version };
        const theme = cx.theme();
        const metrics = theme.controlMetrics(self.size);
        const colors = theme.controlColors(.input, text_field.control_state(cx, id, self.disabled));
        const field_id = id.child(.{ .name = "input" });
        const height = if (cx.bounds(id)) |bounds| bounds.height else metrics.min_height + 2;
        const name = self.accessible_name orelse self.placeholder;
        cx.render(ui.box(.{
            .key = key,
            .style = text_field.affix_style(theme, .{
                .colors = &colors,
                .focused = open or (!self.disabled and cx.focused(field_id)),
                .disabled = self.disabled,
                .size = self.size,
                .width = self.width,
            }),
            .on_key = if (self.disabled)
                null
            else
                cx.on(ComboboxState.onKey, target),
            .on_click_outside = if (open)
                cx.on(ComboboxState.on_close, target)
            else
                null,
            .a11y = .{
                .role = .combobox,
                .label = name,
                .value = if (self.query.text().len > 0) self.query.text() else null,
                .expanded = open,
                .has_popup = true,
                .disabled = self.disabled,
            },
        }, .{
            TextInput{
                .key = "input",
                .bind = self.query,
                .placeholder = self.placeholder,
                .size = self.size,
                .width = null,
                .padding = 0,
                .framed = false,
                .disabled = self.disabled,
                .accessible_name = name,
            },
            IconButton{
                .icon = if (open) Lucide.chevron_up else Lucide.chevron_down,
                .accessible_name = if (open) "Hide options" else "Show options",
                .key = "toggle",
                .size = .small,
                .disabled = self.disabled,
                .on_click = cx.on(ComboboxState.toggle, target),
            },
            if (open) ComboboxMenu{
                .combobox = &self,
                .state = state,
                .key = menu_key,
                .offset_y = height,
                .keys = handle,
            } else null,
        }));
    }

    fn checkCapacity(self: *const Combobox) void {
        const count = selection.option_labels(&self.options).len;
        if (self.selected) |index| assert(index < count);
        if (count > select_option_count_max) std.debug.panic(
            "Combobox \"{s}\" of {d} options: capacity {d}",
            .{ self.key, count, select_option_count_max },
        );
    }
};

comptime {
    // The match table moves the state into the 256-byte retained class.
    assert(@sizeOf(ComboboxState) <= 256);
}

const ComboboxState = struct {
    root: ElementId,
    open: bool,
    options: selection.OptionKeys = .{},
    /// The latest build's binding and labels; key handlers choose through them.
    labels: []const []const u8 = &.{},
    /// The document the last build showed. Another one resets selection and restore.
    document: ?gooey.TextBinding.Identity = null,
    /// Advances with each document switch. Handlers carry the version they were built with.
    version: u32 = 0,
    query_hash: u64 = 0,
    /// False until the first build records the query, which must not open the menu.
    seen: bool = false,
    /// A close asks the next build to show the chosen label again.
    restore: bool = false,
    selected: u32 = selected_none,
    /// Position of the active row within `matches`.
    active: u16 = 0,
    /// The active position the list last scrolled to, so reveal runs once per move.
    revealed: u16 = active_none,
    match_count: u16 = 0,
    /// Option indexes whose labels contain the query, in option order.
    matches: [combobox_match_count_max]u16 = undefined,

    fn init(self: *ComboboxState) void {
        self.* = .{ .root = .root, .open = false };
    }

    fn update(self: *ComboboxState, cx: *Cx, combobox: *const Combobox, id: ElementId) Key {
        assert(id.isKeyed());
        self.root = id;
        self.labels = selection.option_labels(&combobox.options);
        const frame = cx.frame_number();
        if (frame - self.options.last_frame != 1) self.open = false;
        const document = combobox.query.identity();
        if (self.document) |previous| {
            if (!std.meta.eql(previous, document)) self.switch_document(combobox);
        }
        self.document = document;
        self.syncQuery(combobox);
        if (combobox.disabled) self.open = false;
        if (!self.open) {
            self.options.first_frame = 0;
            self.revealed = active_none;
        }
        const key = self.options.update(&combobox.options, frame, id);
        self.filter(combobox.query.text());
        self.reveal(cx);
        return key;
    }

    /// The query now edits another document. That document's text, not this one's
    /// selection or pending restore, decides what shows: adopt the current selection
    /// without writing its label, and record the new text without opening the list.
    fn switch_document(self: *ComboboxState, combobox: *const Combobox) void {
        assert(self.document != null);
        // The version may wrap: handlers carry only the displayed frame's version, which is
        // at most one switch behind.
        self.version +%= 1;
        self.open = false;
        self.restore = false;
        self.seen = false;
        self.selected = if (combobox.selected) |index| @intCast(index) else selected_none;
        self.active = 0;
        self.revealed = active_none;
        assert(self.selected == selected_none or self.selected < self.labels.len);
    }

    /// A new selection or a close writes the chosen label; any other change to the text
    /// came from typing, which opens the list on its first match.
    fn syncQuery(self: *ComboboxState, combobox: *const Combobox) void {
        const selected: u32 = if (combobox.selected) |index| @intCast(index) else selected_none;
        var wrote = false;
        if (selected != self.selected or self.restore) {
            if (combobox.selected) |index| {
                assert(index < self.labels.len);
                combobox.query.set(self.labels[index]);
                wrote = true;
            }
        }
        self.selected = selected;
        self.restore = false;
        const hash = std.hash.Wyhash.hash(0, combobox.query.text());
        if (self.seen and !wrote and hash != self.query_hash) {
            self.open = true;
            self.active = 0;
        }
        self.seen = true;
        self.query_hash = hash;
    }

    /// Visits each label once; bounded by `select_option_count_max`.
    fn filter(self: *ComboboxState, query: []const u8) void {
        assert(self.labels.len <= select_option_count_max);
        var count: u16 = 0;
        for (self.labels, 0..) |label, index| {
            if (count == combobox_match_count_max) break;
            if (std.ascii.findIgnoreCase(label, query) != null) {
                self.matches[count] = @intCast(index);
                count += 1;
            }
        }
        assert(count <= combobox_match_count_max);
        self.match_count = count;
        self.active = if (count == 0) 0 else @min(self.active, count - 1);
    }

    fn reveal(self: *ComboboxState, cx: *Cx) void {
        if (!self.open) return;
        if (self.match_count == 0) return;
        if (self.revealed == self.active) return;
        assert(self.active < self.match_count);
        self.revealed = self.active;
        cx.scrollTo(self.options.parent, .{ .child = .{
            .key = .{ .index = self.matches[self.active] },
            .alignment = .nearest,
        } });
    }

    fn option(self: *const ComboboxState, index: u16) ElementId {
        assert(self.options.parent.isKeyed());
        assert(index < self.labels.len);
        return self.options.parent.child(.{ .index = index }).child(.{ .name = "row" });
    }

    fn close(self: *ComboboxState, effects: *Effects) void {
        self.open = false;
        self.restore = true;
        effects.requestRender();
    }

    /// A click outside or on an option row closes the list it was built with.
    fn on_close(self: *ComboboxState, version: u32, effects: *Effects) void {
        // Handlers exist only after a build recorded the document they act on.
        assert(self.document != null);
        if (version != self.version) return;
        self.close(effects);
        assert(self.restore);
    }

    /// Focus moves to the field so arrow keys and typing continue from the button.
    fn toggle(self: *ComboboxState, version: u32, effects: *Effects) void {
        assert(self.root.isKeyed());
        assert(self.document != null);
        if (version != self.version) return;
        if (self.open) self.close(effects) else self.open = true;
        effects.focus(self.root.child(.{ .name = "input" }));
        effects.requestRender();
    }

    /// Keys bubble here from the field, whose keymap leaves arrows, Enter and Escape free.
    fn onKey(self: *ComboboxState, version: u32, effects: *Effects) void {
        assert(self.root.isKeyed());
        assert(self.match_count <= combobox_match_count_max);
        assert(self.document != null);
        if (version != self.version) return;
        const event = effects.inputEvent() orelse return;
        if (event.* != .key_down) return;
        const key = event.key_down;
        if (key.modifiers.cmd or key.modifiers.ctrl or key.modifiers.alt) return;
        switch (key.key) {
            .down => {
                if (self.open) {
                    self.active = @min(self.active + 1, self.match_count -| 1);
                } else {
                    self.open = true;
                }
            },
            .up => {
                if (!self.open) return;
                self.active -|= 1;
            },
            .@"return", .keypad_enter => {
                if (!self.open) return;
                self.choose(effects);
            },
            .escape => {
                if (!self.open) return;
                self.close(effects);
            },
            .tab => {
                // Tab still moves focus, so it does not stop propagation.
                if (self.open) self.close(effects);
                return;
            },
            else => return,
        }
        effects.requestRender();
        effects.stopPropagation();
    }

    /// Clicks the active row, which runs the option's handler as a pointer click would.
    fn choose(self: *ComboboxState, effects: *Effects) void {
        assert(self.open);
        if (self.match_count == 0) return;
        assert(self.active < self.match_count);
        effects.click(self.option(self.matches[self.active]));
        self.close(effects);
    }
};

const ComboboxMenu = struct {
    combobox: *const Combobox,
    state: *const ComboboxState,
    key: Key,
    offset_y: f32,
    keys: gooey.Handle(ComboboxState),

    pub fn render(self: ComboboxMenu, cx: *Cx) void {
        const combobox = self.combobox;
        assert(!combobox.disabled);
        assert(self.offset_y > 0);
        const theme = cx.theme();
        const metrics = theme.controlMetrics(combobox.size);
        const box = select.popup_box(theme, .{
            .key = self.key,
            .offset_y = self.offset_y,
            .width = combobox.width,
            // The empty message takes the place of one row.
            .height = select.menu_height(null, metrics, @max(self.state.match_count, 1)),
            .label = combobox.accessible_name orelse combobox.placeholder,
        });
        if (self.state.match_count == 0) {
            // The popup is filled with the resting input background, so its message uses
            // the paired foreground, which every theme keeps at AA contrast. `muted` is
            // for placeholders and measures about 2.2:1 on this surface in light themes.
            const colors = theme.controlColors(.input, .rest);
            assert(colors.foreground.a == 1);
            cx.render(ui.box(box, .{ui.box(.{ .style = .{
                .height = .{ .fixed = metrics.min_height },
                .padding = .symmetric(metrics.gap, 0),
                .direction = .row,
                .alignment = .{ .main = .start, .cross = .center },
            } }, .{ui.text(combobox.empty_text, .{
                .size = metrics.font_size,
                .color = .{ .rgba = colors.foreground },
            })})}));
        } else {
            cx.render(ui.box(box, .{ComboboxRows{
                .combobox = combobox,
                .state = self.state,
                .keys = self.keys,
            }}));
        }
    }
};

const ComboboxRows = struct {
    combobox: *const Combobox,
    state: *const ComboboxState,
    keys: gooey.Handle(ComboboxState),

    pub fn render(self: ComboboxRows, cx: *Cx) void {
        const state = self.state;
        assert(state.match_count > 0);
        assert(state.match_count <= combobox_match_count_max);
        for (state.matches[0..state.match_count], 0..) |index, position| {
            cx.render(ComboboxOption{
                .combobox = self.combobox,
                .index = index,
                .position = @intCast(position),
                .active = position == state.active,
                .set_size = state.match_count,
                .keys = self.keys,
                .version = state.version,
            });
        }
    }
};

/// One match: keyed by its option index, so a press that spans a filter change still
/// lands on the option it started on. The keyed wrapper closes the list and the row it
/// exactly covers runs the option's handler, so a row click runs both while the listbox's
/// padding and gaps stay inert, and every clickable record keeps an option node.
const ComboboxOption = struct {
    combobox: *const Combobox,
    index: u16,
    position: u16,
    active: bool,
    set_size: u16,
    keys: gooey.Handle(ComboboxState),
    version: u32,

    pub fn render(self: ComboboxOption, cx: *Cx) void {
        const combobox = self.combobox;
        assert(self.position < self.set_size);
        const labels = selection.option_labels(&combobox.options);
        assert(self.index < labels.len);
        const label = labels[self.index];
        const theme = cx.theme();
        const metrics = theme.controlMetrics(combobox.size);
        const key = Key{ .index = self.index };
        const id = cx.id(key);
        const state: Theme.ControlState = if (cx.pressed(id))
            .pressed
        else if (self.active or cx.hovered(id)) .hovered else .rest;
        const colors = theme.controlColors(.input, state);
        const chosen = combobox.selected == self.index;
        cx.render(ui.box(.{
            .key = key,
            .style = .{ .width = .fill },
            .on_click = cx.on(ComboboxState.on_close, .{
                .entity = self.keys,
                .arg = self.version,
            }),
        }, .{ui.box(.{
            .key = .{ .name = "row" },
            .style = select.option_row_style(theme, .{
                .size = combobox.size,
                .padding = null,
                .state = state,
            }),
            .on_click = selection.option_handler(&combobox.options, cx, self.index),
            // The field keeps focus; selected marks the active option, as ARIA comboboxes do.
            .a11y = .{
                .role = .option,
                .label = label,
                .selected = self.active,
                .pos_in_set = self.position + 1,
                .set_size = self.set_size,
            },
        }, .{
            ui.box(.{ .style = .{ .width = .fill } }, .{
                ui.text(label, .{
                    .size = metrics.font_size,
                    .color = .{ .rgba = colors.foreground },
                    .overflow = .ellipsis,
                }),
            }),
            ui.box(.{ .style = .{
                .width = .{ .fixed = 16 },
                .height = .{ .fixed = 16 },
                .alignment = .center,
            } }, .{if (chosen) select.option_check(state) else null}),
        })}));
    }
};

const TestState = struct {
    query: gooey.TextBuffer(256) = .{},
    picked: ?u32 = null,

    const fruits: []const []const u8 = &.{ "Apple", "Banana", "Cherry", "Mango", "Orange" };

    fn pick(self: *TestState, index: u32) void {
        assert(index < fruits.len);
        self.picked = index;
    }

    fn render(cx: *Cx) void {
        const state = cx.state(TestState);
        cx.render(ui.box(.{ .style = .{ .width = .fill, .height = .fill } }, .{
            Combobox{
                .key = "fruit",
                .options = selection.choices(fruits, pick),
                .query = state.query.binding(cx),
                .selected = if (state.picked) |index| index else null,
                .accessible_name = "Fruit",
            },
            ui.box(.{ .a11y = .{
                .role = .status,
                .value = if (state.picked) |index| fruits[index] else "none",
            } }, .{}),
        }));
    }
};

const TestApp = gooey.App(TestState, TestState.render, .{
    .title = "Combobox",
    .width = 300,
    .height = 400,
    .limits = .small,
    .keymap = gooey.keymaps.text_default,
});

// "an" leaves Banana, Mango and Orange. Down from Banana must reach Mango: moving within
// the full list would reach Cherry instead. Enter chooses it and writes its label back.
test "a combobox filters by typed text and chooses a match by keyboard" {
    try gooey.testing.simulate(TestApp, 5, &.{
        .{ .absent = .listbox },
        .{ .click = .{ .x = 40, .y = 18 } },
        .{ .text = "AN" },
        .{ .expect = .{ .role = .listbox } },
        .{ .key = .down },
        .{ .key = .@"return" },
        .{ .absent = .listbox },
        .{ .expect = .{ .role = .status, .value = "Mango" } },
        .{ .expect = .{ .role = .textbox, .focused = true, .value = "Mango" } },
        .{ .key = .down },
        .{ .expect = .{ .role = .listbox } },
        .{ .key = .escape },
        .{ .absent = .listbox },
    });
}

// Text that matches nothing keeps the list open with no options, Enter chooses nothing,
// and Escape closes it without a selection to restore.
test "a combobox with no matches shows an empty list and chooses nothing" {
    try gooey.testing.simulate(TestApp, 9, &.{
        .{ .click = .{ .x = 40, .y = 18 } },
        .{ .text = "zz" },
        .{ .expect = .{ .role = .listbox } },
        .{ .absent = .option },
        .{ .key = .@"return" },
        .{ .expect = .{ .role = .status, .value = "none" } },
        .{ .key = .escape },
        .{ .absent = .listbox },
        .{ .expect = .{ .role = .textbox, .value = "zz" } },
    });
}

// The popup starts 4 px below the 36 px field. One match makes it 44 px tall, so (100, 120) is
// outside it and closes the list. A popup as tall as its row limit would keep that click.
test "a combobox list is only as tall as its matches" {
    try gooey.testing.simulate(TestApp, 13, &.{
        .{ .click = .{ .x = 40, .y = 18 } },
        .{ .text = "Ban" },
        .{ .expect = .{ .role = .listbox } },
        .{ .click = .{ .x = 100, .y = 120 } },
        .{ .absent = .listbox },
        .{ .expect = .{ .role = .status, .value = "none" } },
    });
}

/// Holds two drafts; Tab moves the combobox's query from the first to the second.
const SwitchState = struct {
    first: gooey.TextBuffer(64) = .{},
    second: gooey.TextBuffer(64) = .init("second draft"),
    use_second: bool = false,
    picked: ?u32 = null,

    fn pick(self: *SwitchState, index: u32) void {
        self.picked = index;
    }

    fn on_key(self: *SwitchState, effects: *Effects) void {
        const event = effects.inputEvent() orelse return;
        if (event.* != .key_down) return;
        if (event.key_down.key != .tab) return;
        self.use_second = true;
        effects.requestRender();
    }

    fn render(cx: *Cx) void {
        const state = cx.state(SwitchState);
        const draft = if (state.use_second) &state.second else &state.first;
        cx.render(ui.box(.{
            .style = .{ .width = .fill, .height = .fill },
            .on_key = cx.on(SwitchState.on_key, .{}),
        }, .{
            Combobox{
                .key = "fruit",
                .options = selection.choices(TestState.fruits, pick),
                .query = draft.binding(cx),
                .selected = if (state.picked) |index| index else null,
                .accessible_name = "Fruit",
            },
            ui.box(.{ .a11y = .{ .role = .status, .value = state.second.text() } }, .{}),
        }));
    }
};

const SwitchApp = gooey.App(SwitchState, SwitchState.render, .{
    .title = "Combobox",
    .width = 300,
    .height = 400,
    .limits = .small,
    .keymap = gooey.keymaps.text_default,
});

// Tab closes the list, which asks the next build to restore "Banana", and the app's own Tab
// handler switches the query to another draft in the same drain. Restoring into the second
// draft would overwrite it; the switch must drop the pending restore instead.
test "switching the query's document drops a pending restore" {
    try gooey.testing.simulate(SwitchApp, 5, &.{
        .{ .click = .{ .x = 40, .y = 18 } },
        .{ .text = "Ban" },
        .{ .key = .@"return" },
        .{ .key = .down },
        .{ .expect = .{ .role = .listbox } },
        .{ .key = .tab },
        .{ .expect = .{ .role = .textbox, .value = "second draft" } },
        .{ .expect = .{ .role = .status, .value = "second draft" } },
    });
}

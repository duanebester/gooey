//! The Phase 6 component gallery, src/examples/components.zig, at its 760 by 540 window.
//! Scripted scenarios run one gesture per settled frame: theme and size switches, button
//! presses, a press whose button a filter removes mid-press, dismissing the focused toast,
//! Select typeahead, Combobox filtering (which reorders the menu's keyed rows), tabs, the
//! confirm dialog, and toast capacity and expiry.
//!
//! Resource sketch: under 1 KiB of model state, no heap. Each settled frame scans at most
//! the small profile's hit and accessibility records once per check, and the contrast
//! check pairs each enabled control (under 128) with the paint records behind its glyphs
//! (the small profile's paint budget), so the worst case is a fixed product of those two
//! limits. A scenario has at most nine stages and each stage at most `reach_attempt_max`
//! scrolls, so every gesture finishes in a bounded number of steps.
const std = @import("std");
const gooey = @import("gooey");
const gallery = @import("components_example");
const vopr = @import("vopr.zig");
const vopr_frame = @import("vopr_frame.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const records = internals.records;
const input = gooey.input;
const Theme = gooey.Theme;
const Role = gooey.accessibility.Role;
const Window = internals.window.Window;
const Frame = records.Frame;
const Rect = records.Rect;
const ElementId = records.ElementId;
const A11yNode = records.A11yNode;
const Action = vopr.Action;
const Smith = std.testing.Smith;

pub const App = gallery.App;

const reach_attempt_max: u32 = 12;
const scroll_x: f32 = 30;
const toast_count_max: u32 = 4;
const stage_count_max: u8 = 9;

/// Copies of the gallery's private label tables; the checks fail if they drift.
const palette_labels = [_][]const u8{
    "Light", "Dark", "Catppuccin Latte", "Catppuccin Macchiato", "Custom Mint",
};
const size_labels = [_][]const u8{ "Small", "Medium", "Large" };
const sample_labels = [_][]const u8{
    "Primary", "Secondary", "Outline", "Ghost", "Danger", "Disabled",
};
const sample_disabled: u32 = 5;
const tab_labels = [_][]const u8{ "Account", "Password", "Billing" };
const toast_labels = [_][]const u8{ "Success toast", "Warning toast", "Danger toast" };
const fruits = [_][]const u8{
    "Apple",      "Apricot",   "Banana",    "Blackberry",   "Blueberry", "Cherry",
    "Coconut",    "Cranberry", "Date",      "Dragon fruit", "Fig",       "Grape",
    "Grapefruit", "Guava",     "Kiwi",      "Lemon",        "Lime",      "Lychee",
    "Mango",      "Melon",     "Nectarine", "Orange",       "Papaya",    "Peach",
    "Pear",       "Pineapple", "Plum",      "Pomegranate",  "Raspberry", "Strawberry",
};
const typeahead_letters = [_][]const u8{ "a", "b", "c", "g", "l", "m", "p", "s" };
const combobox_queries = [_][]const u8{ "a", "n", "Ap", "e", "rr", "zz", "PE" };

comptime {
    assert(App.width == 760);
    assert(App.height == 540);
    for (typeahead_letters) |letter| assert(letter.len == 1);
    for (typeahead_letters) |letter| assert(letter[0] != 'i');
}

const Scenario = enum {
    theme,
    size,
    press,
    mid_press,
    dismiss,
    typeahead,
    combobox,
    tabs,
    dialog,
    toasts,
    wait,
};

/// The parts of app state the scenarios predict, copied in `check` after every step.
const Snapshot = struct {
    palette: u32 = 0,
    size: u32 = 1,
    last_pressed: ?u32 = null,
    settings_tab: u32 = 0,
    archive_open: bool = false,
    toast_count: u32 = 0,
    /// The earliest deadline among toasts already shown, or `maxInt` when none is.
    toast_deadline_ns: u64 = std.math.maxInt(u64),
    fruit: u32 = 28,
};

pub const ComponentsModel = struct {
    scenario: ?Scenario = null,
    stage: u8 = 0,
    /// Whether the last gesture finished a stage; a scroll toward a target does not.
    advanced: bool = false,
    reach_attempts: u32 = 0,
    choice: u32 = 0,
    target: ElementId = .root,
    press_point: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    holding: bool = false,
    before: Snapshot = .{},
    state: Snapshot = .{},
    /// The Apply button height per palette and size: sizes differ per theme.
    apply_height: [palette_labels.len][3]f32 = @splat(@splat(0)),
    pending: ?Action = null,
    drains: u32 = 0,
    counts: Stats = .{},

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .key, .text, .scroll, .wait_ns, .tick_main, .present,
    };

    pub const Stats = struct {
        theme_switches: u32 = 0,
        size_switches: u32 = 0,
        presses: u32 = 0,
        disabled_presses: u32 = 0,
        mid_press_disables: u32 = 0,
        focus_removals: u32 = 0,
        typeaheads: u32 = 0,
        combobox_filters: u32 = 0,
        option_reorders: u32 = 0,
        tab_switches: u32 = 0,
        dialogs_confirmed: u32 = 0,
        dialogs_cancelled: u32 = 0,
        toasts_full: u32 = 0,
        toast_refusals: u32 = 0,
        toast_expiries: u32 = 0,
        contrast_checks: u32 = 0,

        pub fn format(self: *const Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            inline for (comptime std.meta.fieldNames(Stats), 0..) |name, index| {
                if (index != 0) try writer.writeAll(", ");
                try writer.print("{s}={d}", .{ name, @field(self, name) });
            }
        }
    };

    pub fn init(self: *ComponentsModel) void {
        self.* = .{};
        assert(self.scenario == null);
        assert(self.pendingRoom() == 1);
    }

    pub fn stats(self: *const ComponentsModel) Stats {
        assert(self.state.toast_count <= toast_count_max);
        assert(self.state.fruit < fruits.len);
        return self.counts;
    }

    pub fn pendingRoom(self: *const ComponentsModel) u32 {
        assert(self.drains <= 64);
        assert(self.stage <= stage_count_max);
        return @intFromBool(self.pending == null);
    }

    pub fn queue(self: *ComponentsModel, action: Action) void {
        assert(self.pending == null);
        assert(action != .tick_main);
        self.pending = action;
        assert(self.pendingRoom() == 0);
    }

    pub fn beginDrain(self: *ComponentsModel, win: *Window) void {
        assert(win.phase == .idle);
        assert(self.drains <= 64);
        self.drains += 1;
        if (self.drains > 64) @panic("vopr components: still busy after 64 drains");
    }

    pub fn endDrain(self: *ComponentsModel, _: *Window, _: bool) void {
        assert(self.drains <= 64);
        self.pending = null;
        assert(self.pendingRoom() == 1);
    }

    pub fn check(self: *ComponentsModel, state: anytype, step: u64) void {
        _ = step;
        self.state = .{
            .palette = @backingInt(state.palette),
            .size = @backingInt(state.size),
            .last_pressed = if (state.last_pressed) |sample| @backingInt(sample) else null,
            .settings_tab = @backingInt(state.settings_tab),
            .archive_open = state.archive_open,
            .toast_count = state.toasts.count,
            .toast_deadline_ns = toastDeadline(&state.toasts),
            .fruit = state.fruit,
        };
        assert(self.state.toast_count <= toast_count_max);
        assert(self.state.fruit < fruits.len);
        assert(self.state.palette < palette_labels.len);
        assert(self.state.size < size_labels.len);
        assert(self.state.settings_tab < tab_labels.len);
        if (self.state.last_pressed) |sample| assert(sample < sample_labels.len);
    }

    pub fn checkQuiescent(self: *ComponentsModel, win: *Window, _: u64) void {
        assert(self.stage <= stage_count_max);
        assert(self.state.toast_count <= toast_count_max);
        self.drains = 0;
        checkSettledFrame(win, self.holding, &self.counts);
    }

    /// Checks the gesture that just settled, then chooses the next one.
    pub fn generateSettled(
        self: *ComponentsModel,
        smith: *Smith,
        win: *Window,
        now_ns: u64,
    ) Action {
        assert(self.pending == null);
        assert(self.reach_attempts <= reach_attempt_max);
        self.drains = 0;
        const view = win.rendered();
        if (self.scenario) |scenario| {
            if (self.advanced) {
                self.verify(scenario, win);
                self.stage += 1;
            }
        }
        checkSettledFrame(win, self.holding, &self.counts);
        // The Toaster renders at its next deadline rounded up to a whole millisecond, so a
        // settled queue can hold toasts that expired under 1 ms ago. The next render removes
        // them, whatever input caused it. Let it run first: a count taken now would predict
        // toasts that the gesture's own render then expires. The window's clock lags a wait
        // until the next tick, so compare with the simulation's clock.
        assert(win.now_ns <= now_ns);
        if (self.state.toast_deadline_ns <= now_ns) {
            assert(self.state.toast_count > 0);
            self.advanced = false;
            return .{ .wait_ns = std.time.ns_per_ms };
        }
        self.advanced = true;
        if (self.scenario == null) self.start(smith);
        const scenario = self.scenario.?;
        assert(self.stage <= stage_count_max);
        self.before = self.state;
        const action = self.next(scenario, smith, view) orelse {
            self.scenario = null;
            self.advanced = false;
            return .{ .wait_ns = 16_666_667 };
        };
        if (self.advanced) self.reach_attempts = 0;
        assert(action != .tick_main);
        assert(self.reach_attempts <= reach_attempt_max);
        return action;
    }

    fn start(self: *ComponentsModel, smith: *Smith) void {
        assert(self.scenario == null);
        assert(self.pending == null);
        const scenarios = std.enums.values(Scenario);
        self.scenario = scenarios[vopr.choose(smith, scenarios.len, "components scenario")];
        self.stage = 0;
        self.choice = 0;
        self.reach_attempts = 0;
        assert(!self.holding);
        assert(self.scenario != null);
    }

    /// The gesture for the current stage, or null when the scenario is complete.
    fn next(self: *ComponentsModel, scenario: Scenario, smith: *Smith, view: *const Frame) ?Action {
        assert(self.stage <= stage_count_max);
        assert(self.scenario == scenario);
        return switch (scenario) {
            .theme => self.nextSelect(smith, view, "Theme", &palette_labels),
            .size => self.nextSelect(smith, view, "Control size", &size_labels),
            .press => self.nextPress(smith, view),
            .mid_press => self.nextMidPress(view),
            .dismiss => self.nextDismiss(view),
            .typeahead => self.nextTypeahead(smith, view),
            .combobox => self.nextCombobox(smith, view),
            .tabs => self.nextTabs(smith, view),
            .dialog => self.nextDialog(smith, view),
            .toasts => self.nextToasts(smith, view),
            .wait => if (self.stage == 0) blk: {
                const gaps_ms = [_]u64{ 500, 1000, 3999, 4001, 6000 };
                const gap = gaps_ms[vopr.choose(smith, gaps_ms.len, "components wait")];
                break :blk .{ .wait_ns = gap * std.time.ns_per_ms };
            } else null,
        };
    }

    fn nextSelect(
        self: *ComponentsModel,
        smith: *Smith,
        view: *const Frame,
        name: []const u8,
        labels: []const []const u8,
    ) ?Action {
        assert(labels.len > 0);
        assert(labels.len <= palette_labels.len);
        assert(name.len > 0);
        switch (self.stage) {
            0 => {
                self.choice = vopr.choose(smith, labels.len, "components select option");
                assert(self.choice < labels.len);
                return self.clickNamed(view, .combobox, name);
            },
            1 => {
                assert(self.choice < labels.len);
                return self.clickNamed(view, .option, labels[self.choice]);
            },
            else => return null,
        }
    }

    fn nextPress(self: *ComponentsModel, smith: *Smith, view: *const Frame) ?Action {
        if (self.stage != 0) return null;
        assert(!self.holding);
        const first = vopr.choose(smith, sample_labels.len, "components sample");
        assert(first < sample_labels.len);
        var offset: u32 = 0;
        while (offset < sample_labels.len) : (offset += 1) {
            const index: u32 = @intCast((first + offset) % sample_labels.len);
            assert(index < sample_labels.len);
            if (findNamed(view, .button, sample_labels[index]) == null) continue;
            self.choice = index;
            return self.clickNamed(view, .button, sample_labels[index]);
        }
        return null;
    }

    /// Picks "Disabled" in the button-state filter, presses Primary, applies the filter
    /// from the keyboard while the button is held, releases, then restores every sample.
    fn nextMidPress(self: *ComponentsModel, view: *const Frame) ?Action {
        assert(self.stage <= stage_count_max);
        if (self.stage < 2) assert(!self.holding);
        if (self.stage == 5) assert(self.holding);
        return switch (self.stage) {
            0 => if (findNamed(view, .button, "Primary") == null)
                null
            else
                self.clickNamed(view, .combobox, "Button state"),
            1 => self.clickNamed(view, .option, "Disabled"),
            2 => self.pressNamed(view, "Primary"),
            3 => .{ .key = .{ .key = .tab, .modifiers = .{ .shift = true } } },
            4 => .{ .key = .{ .key = .@"return", .modifiers = .{} } },
            5 => pointer(.release, center(self.press_point)),
            6 => self.clickNamed(view, .combobox, "Button state"),
            7 => self.clickNamed(view, .option, "All states"),
            8 => self.clickNamed(view, .button, "Apply filters"),
            else => null,
        };
    }

    fn nextDismiss(self: *ComponentsModel, view: *const Frame) ?Action {
        assert(!self.holding);
        assert(self.state.toast_count <= toast_count_max);
        if (self.stage != 0) return null;
        if (findNamed(view, .button, "Dismiss notification") == null) return null;
        return self.clickNamed(view, .button, "Dismiss notification");
    }

    /// Opens the fruit Select, waits out any earlier typeahead prefix, types one letter,
    /// and chooses the row it lands on with Return.
    fn nextTypeahead(self: *ComponentsModel, smith: *Smith, view: *const Frame) ?Action {
        assert(!self.holding);
        assert(self.state.fruit < fruits.len);
        return switch (self.stage) {
            0 => self.clickNamed(view, .combobox, "Fruit"),
            1 => .{ .wait_ns = 1_100 * std.time.ns_per_ms },
            2 => blk: {
                self.choice = vopr.choose(smith, typeahead_letters.len, "components letter");
                assert(self.choice < typeahead_letters.len);
                self.target = currentFruitFocus(view, self.state.fruit);
                const letter = typeahead_letters[self.choice];
                assert(letter.len == 1);
                const key = std.meta.stringToEnum(input.KeyCode, letter).?;
                break :blk .{ .key = .{ .key = key, .modifiers = .{}, .characters = letter } };
            },
            3 => .{ .key = .{ .key = .@"return", .modifiers = .{} } },
            else => null,
        };
    }

    fn nextCombobox(self: *ComponentsModel, smith: *Smith, view: *const Frame) ?Action {
        assert(!self.holding);
        assert(self.stage <= stage_count_max);
        return switch (self.stage) {
            0 => self.clickNamed(view, .textbox, "Favorite fruit"),
            1 => blk: {
                const index = vopr.choose(smith, combobox_queries.len, "components query");
                assert(index < combobox_queries.len);
                assert(combobox_queries[index].len > 0);
                break :blk .{ .text = combobox_queries[index] };
            },
            2 => .{ .key = .{ .key = .a, .modifiers = .{ .ctrl = true } } },
            3 => .{ .key = .{ .key = .delete, .modifiers = .{} } },
            4 => .{ .key = .{ .key = .escape, .modifiers = .{} } },
            else => null,
        };
    }

    fn nextTabs(self: *ComponentsModel, smith: *Smith, view: *const Frame) ?Action {
        assert(!self.holding);
        assert(self.state.settings_tab < tab_labels.len);
        return switch (self.stage) {
            0 => blk: {
                self.choice = vopr.choose(smith, tab_labels.len, "components tab");
                assert(self.choice < tab_labels.len);
                break :blk self.clickNamed(view, .tab, tab_labels[self.choice]);
            },
            1 => .{ .key = .{ .key = .right, .modifiers = .{} } },
            else => null,
        };
    }

    fn nextDialog(self: *ComponentsModel, smith: *Smith, view: *const Frame) ?Action {
        assert(!self.holding);
        assert(self.stage <= stage_count_max);
        return switch (self.stage) {
            0 => blk: {
                const opener = findNamed(view, .button, "Archive project") orelse
                    @panic("vopr components: no Archive project button");
                self.target = opener.id;
                break :blk self.clickNamed(view, .button, "Archive project");
            },
            1 => blk: {
                self.choice = vopr.choose(smith, 3, "components dialog answer");
                assert(self.choice < 3);
                break :blk switch (self.choice) {
                    0 => .{ .key = .{ .key = .escape, .modifiers = .{} } },
                    1 => self.clickNamed(view, .button, "Cancel"),
                    2 => self.clickNamed(view, .button, "Archive"),
                    else => unreachable,
                };
            },
            else => null,
        };
    }

    fn nextToasts(self: *ComponentsModel, smith: *Smith, view: *const Frame) ?Action {
        assert(!self.holding);
        assert(self.state.toast_count <= toast_count_max);
        if (self.stage >= toast_count_max + 2) return null;
        const first = vopr.choose(smith, toast_labels.len, "components toast");
        assert(first < toast_labels.len);
        var offset: u32 = 0;
        while (offset < toast_labels.len) : (offset += 1) {
            const label = toast_labels[(first + offset) % toast_labels.len];
            const node = findNamed(view, .button, label) orelse continue;
            if (self.reach(view, node) == null) continue;
            return self.clickNamed(view, .button, label);
        }
        // Every toast button is out of view or covered: scroll toward the first one.
        return self.clickNamed(view, .button, toast_labels[first]);
    }

    fn clickNamed(self: *ComponentsModel, view: *const Frame, role: Role, name: []const u8) Action {
        assert(name.len > 0);
        assert(self.reach_attempts <= reach_attempt_max);
        const node = findNamed(view, role, name) orelse std.debug.panic(
            "vopr components: no {t} named \"{s}\" for {?t} stage {d}",
            .{ role, name, self.scenario, self.stage },
        );
        const bounds = self.reach(view, node) orelse return self.scrollToward(view, node);
        const action = pointer(.click, center(bounds));
        assert(action.pointer.kind == .click);
        assert(bounds.contains(action.pointer.x, action.pointer.y));
        return action;
    }

    fn pressNamed(self: *ComponentsModel, view: *const Frame, name: []const u8) Action {
        assert(name.len > 0);
        assert(!self.holding);
        const node = findNamed(view, .button, name) orelse
            std.debug.panic("vopr components: no button named \"{s}\" to press", .{name});
        const bounds = self.reach(view, node) orelse return self.scrollToward(view, node);
        self.press_point = bounds;
        self.target = node.id;
        self.holding = true;
        assert(bounds.width > 0);
        assert(bounds.height > 0);
        return pointer(.press, center(bounds));
    }

    /// The node's clickable bounds when it lies fully inside the viewport.
    fn reach(self: *ComponentsModel, view: *const Frame, node: *const A11yNode) ?Rect {
        assert(self.reach_attempts <= reach_attempt_max);
        assert(view.hit_count <= view.hits.len);
        assert(view.viewport_height > 0);
        const bounds = if (vopr_frame.findHit(view, node.id)) |index|
            view.hits[index].bounds
        else
            node.bounds;
        if (bounds.width <= 0) return null;
        if (bounds.height <= 0) return null;
        if (bounds.y < 0) return null;
        if (bounds.y + bounds.height > view.viewport_height) return null;
        // A toast or menu drawn over the target would take the click instead.
        if (!hitsNode(view, center(bounds), node.id)) return null;
        assert(std.math.isFinite(bounds.x));
        assert(bounds.y + bounds.height <= view.viewport_height);
        return bounds;
    }

    fn scrollToward(self: *ComponentsModel, view: *const Frame, node: *const A11yNode) Action {
        self.reach_attempts += 1;
        if (self.reach_attempts > reach_attempt_max) {
            std.debug.panic("vopr components: {t} \"{s}\" stays out of view", .{
                node.role, textOf(view, node.name),
            });
        }
        assert(self.reach_attempts <= reach_attempt_max);
        assert(view.viewport_height > 0);
        self.advanced = false;
        // The VOPR leaves wheel deltas uninverted: a positive delta moves content up.
        // Aim near the top: toasts stack in the bottom-right corner.
        const aim = view.viewport_height / 5;
        const distance = node.bounds.y + node.bounds.height / 2 - aim;
        assert(std.math.isFinite(distance));
        return .{ .scroll = .{
            .x = scroll_x,
            .y = aim,
            .delta_y = std.math.clamp(distance, -400, 400),
        } };
    }

    fn verify(self: *ComponentsModel, scenario: Scenario, win: *Window) void {
        assert(self.advanced);
        assert(self.stage <= stage_count_max);
        const view = win.rendered();
        switch (scenario) {
            .theme => if (self.stage == 1) self.verifyTheme(win),
            .size => if (self.stage == 1) self.verifySize(view),
            .press => self.verifyPress(),
            .mid_press => self.verifyMidPress(win),
            .dismiss => self.verifyDismiss(win),
            .typeahead => self.verifyTypeahead(view),
            .combobox => if (self.stage == 1) self.verifyCombobox(view),
            .tabs => self.verifyTabs(win),
            .dialog => self.verifyDialog(win),
            .toasts => self.verifyToast(),
            .wait => self.verifyWait(),
        }
    }

    fn verifyTheme(self: *ComponentsModel, win: *Window) void {
        assert(self.choice < palette_labels.len);
        assert(self.state.palette < palette_labels.len);
        expectEqual("theme", self.choice, self.state.palette);
        expectValue(win.rendered(), "Theme", palette_labels[self.choice]);
        const expected: ?*const Theme = switch (self.choice) {
            0 => &Theme.light,
            1 => &Theme.dark,
            2 => &Theme.catppuccin_latte,
            3 => &Theme.catppuccin_macchiato,
            else => null,
        };
        if (expected) |theme| {
            if (win.theme != theme) @panic("vopr components: window theme mismatch");
        } else {
            const mint = gooey.ui.Color.hex(0x06684f);
            if (!std.meta.eql(win.theme.primary, mint)) @panic("vopr components: custom theme");
        }
        self.counts.theme_switches += 1;
    }

    /// Each size keeps one control height; heights grow from small to large.
    fn verifySize(self: *ComponentsModel, view: *const Frame) void {
        assert(self.choice < size_labels.len);
        assert(self.state.palette < palette_labels.len);
        expectEqual("size", self.choice, self.state.size);
        expectValue(view, "Control size", size_labels[self.choice]);
        const apply = findNamed(view, .button, "Apply filters") orelse
            @panic("vopr components: no Apply filters button");
        const height = apply.bounds.height;
        assert(height > 0);
        const heights = &self.apply_height[self.state.palette];
        const known = &heights[self.choice];
        if (known.* != 0 and known.* != height) @panic("vopr components: size height drifted");
        known.* = height;
        if (heights[0] != 0 and heights[1] != 0) assert(heights[0] < heights[1]);
        if (heights[1] != 0 and heights[2] != 0) assert(heights[1] < heights[2]);
        self.counts.size_switches += 1;
    }

    fn verifyPress(self: *ComponentsModel) void {
        assert(self.stage == 0);
        assert(self.choice < sample_labels.len);
        if (self.choice == sample_disabled) {
            if (!std.meta.eql(self.state.last_pressed, self.before.last_pressed)) {
                @panic("vopr components: a disabled button changed the last press");
            }
            self.counts.disabled_presses += 1;
            return;
        }
        expectEqual("last pressed", self.choice, self.state.last_pressed orelse 99);
        self.counts.presses += 1;
    }

    fn verifyMidPress(self: *ComponentsModel, win: *Window) void {
        assert(self.stage <= stage_count_max);
        if (self.stage < 2) assert(!self.holding);
        const view = win.rendered();
        switch (self.stage) {
            2 => {
                assert(self.holding);
                if (win.press_len == 0) @panic("vopr components: Primary did not press");
                if (win.focus != self.target) @panic("vopr components: press did not focus");
            },
            3 => {
                assert(self.holding);
                const apply = findNamed(view, .button, "Apply filters").?;
                if (win.focus != apply.id) @panic("vopr components: Shift+Tab missed Apply");
            },
            4 => {
                assert(self.holding);
                if (findNamed(view, .button, "Primary") != null) {
                    @panic("vopr components: the filter kept Primary");
                }
                // The router leaves a vanished entry to release routing rather than ending
                // the press, so the check is that no surviving clickable shows pressed.
                for (view.hits[0..view.hit_count]) |*record| {
                    if (record.on_click == records.index_none) continue;
                    if (win.isPressed(record.id)) @panic("vopr components: stale pressed state");
                }
                if (self.state.last_pressed != null) @panic("vopr components: apply kept press");
            },
            5 => {
                assert(self.holding);
                self.holding = false;
                if (self.state.last_pressed != null) @panic("vopr components: removed click ran");
                self.counts.mid_press_disables += 1;
            },
            8 => if (findNamed(view, .button, "Primary") == null) {
                @panic("vopr components: Primary did not return");
            },
            else => {},
        }
    }

    fn verifyDismiss(self: *ComponentsModel, win: *Window) void {
        assert(self.before.toast_count > 0);
        assert(self.before.toast_count <= toast_count_max);
        expectEqual("toasts after dismiss", self.before.toast_count - 1, self.state.toast_count);
        const view = win.rendered();
        if (win.focus != .root) {
            if (vopr_frame.findHit(view, win.focus) == null) @panic("vopr components: dead focus");
        }
        self.counts.focus_removals += 1;
    }

    fn verifyTypeahead(self: *ComponentsModel, view: *const Frame) void {
        assert(self.stage <= 3);
        assert(!self.holding);
        if (self.stage == 2) {
            assert(self.choice < typeahead_letters.len);
            const letter = typeahead_letters[self.choice];
            const from = fruitIndex(textOf(view, findA11yOrRoot(view, self.target)));
            const expected = nextFruit(letter, from);
            assert(expected < fruits.len);
            const focused = focusedNode(view) orelse @panic("vopr components: typeahead focus");
            const name = textOf(view, focused.name);
            if (focused.role != .option or !std.mem.eql(u8, name, fruits[expected])) {
                std.debug.panic("vopr components: typed {s} from {d} reached \"{s}\"", .{
                    letter, from, name,
                });
            }
            self.choice = expected;
        }
        if (self.stage == 3) {
            assert(self.choice < fruits.len);
            expectEqual("fruit", self.choice, self.state.fruit);
            expectValue(view, "Fruit", fruits[self.choice]);
            self.counts.typeaheads += 1;
        }
    }

    /// Every open option row matches the field's text, in list order, and every match is
    /// listed. A narrower query moves keyed rows into new positions.
    fn verifyCombobox(self: *ComponentsModel, view: *const Frame) void {
        assert(self.stage == 1);
        assert(!self.holding);
        const field = findNamed(view, .textbox, "Favorite fruit").?;
        const query = textOf(view, field.value);
        var listed: u32 = 0;
        var position: u32 = 0;
        for (fruits, 0..) |fruit, index| {
            if (std.ascii.findIgnoreCase(fruit, query) == null) continue;
            const row = nthOption(view, listed) orelse break;
            if (!std.mem.eql(u8, textOf(view, row.name), fruit)) {
                std.debug.panic("vopr components: query \"{s}\" row {d} is not {s}", .{
                    query, listed, fruit,
                });
            }
            if (index != listed) position += 1;
            listed += 1;
        }
        assert(listed <= fruits.len);
        assert(position <= listed);
        if (nthOption(view, listed) != null) @panic("vopr components: unmatched option row");
        if (listed > 0) self.counts.combobox_filters += 1;
        if (position > 0) self.counts.option_reorders += 1;
    }

    fn verifyTabs(self: *ComponentsModel, win: *Window) void {
        assert(self.stage <= 1);
        assert(self.choice < tab_labels.len);
        const expected = if (self.stage == 0) self.choice else (self.choice + 1) % 3;
        assert(expected < tab_labels.len);
        expectEqual("tab", expected, self.state.settings_tab);
        const view = win.rendered();
        var panels: u32 = 0;
        for (view.a11y[0..view.a11y_count]) |*node| {
            if (node.role != .tabpanel) continue;
            panels += 1;
            if (!std.mem.eql(u8, textOf(view, node.name), tab_labels[expected])) {
                @panic("vopr components: tabpanel names another tab");
            }
        }
        if (panels != 1) @panic("vopr components: one tabpanel expected");
        const focused = focusedNode(view) orelse @panic("vopr components: tab lost focus");
        if (focused.role != .tab) @panic("vopr components: focus left the tab list");
        self.counts.tab_switches += 1;
    }

    fn verifyDialog(self: *ComponentsModel, win: *Window) void {
        assert(self.stage <= 1);
        assert(!self.holding);
        const view = win.rendered();
        if (self.stage == 0) {
            if (!self.state.archive_open) @panic("vopr components: dialog did not open");
            if (view.modal_hit_start == 0) @panic("vopr components: no modal layer");
            const focused = focusedNode(view) orelse @panic("vopr components: dialog focus");
            if (!std.mem.eql(u8, textOf(view, focused.name), "Cancel")) {
                @panic("vopr components: dialog did not focus Cancel");
            }
            const index = vopr_frame.findHit(view, win.focus).?;
            if (index < view.modal_hit_start) @panic("vopr components: focus behind dialog");
            return;
        }
        if (self.state.archive_open) @panic("vopr components: dialog stayed open");
        if (view.modal_hit_start != 0) @panic("vopr components: modal layer stayed");
        if (win.focus != self.target) @panic("vopr components: focus did not return");
        assert(self.choice < 3);
        if (self.choice == 2) {
            const expected = @min(self.before.toast_count + 1, toast_count_max);
            expectEqual("toasts after archive", expected, self.state.toast_count);
            self.counts.dialogs_confirmed += 1;
        } else {
            self.counts.dialogs_cancelled += 1;
        }
    }

    fn verifyToast(self: *ComponentsModel) void {
        assert(self.before.toast_count <= toast_count_max);
        assert(self.stage < toast_count_max + 2);
        const expected = @min(self.before.toast_count + 1, toast_count_max);
        expectEqual("toast count", expected, self.state.toast_count);
        if (self.before.toast_count == toast_count_max) self.counts.toast_refusals += 1;
        if (self.state.toast_count == toast_count_max) self.counts.toasts_full += 1;
    }

    fn verifyWait(self: *ComponentsModel) void {
        assert(self.stage == 0);
        assert(self.before.toast_count <= toast_count_max);
        if (self.state.toast_count > self.before.toast_count) {
            @panic("vopr components: a wait added a toast");
        }
        if (self.state.toast_count < self.before.toast_count) self.counts.toast_expiries += 1;
    }
};

/// The earliest expiry the Toaster will act on. A toast not yet rendered has no deadline:
/// its clock starts at the render that stamps it.
fn toastDeadline(queue: anytype) u64 {
    assert(queue.count <= toast_count_max);
    var deadline_ns: u64 = std.math.maxInt(u64);
    for (queue.toasts[0..queue.count]) |*toast| {
        assert(toast.duration_ms > 0);
        const shown_at_ns = toast.shown_at_ns orelse continue;
        const duration_ns = @as(u64, toast.duration_ms) * std.time.ns_per_ms;
        deadline_ns = @min(deadline_ns, shown_at_ns + duration_ns);
    }
    return deadline_ns;
}

/// Frame invariants after every settle: at most one focused node, named interactive
/// nodes, no press without a held button, and readable text on every enabled control.
fn checkSettledFrame(win: *Window, holding: bool, counts: *ComponentsModel.Stats) void {
    const view = win.rendered();
    assert(view.a11y_count <= view.a11y.len);
    var focused: u32 = 0;
    for (view.a11y[0..view.a11y_count]) |*node| {
        if (node.state.focused) focused += 1;
        if (!named(node.role)) continue;
        if (textOf(view, node.name).len == 0) {
            std.debug.panic("vopr components: frame {d} has an unnamed {t}", .{
                view.frame_number, node.role,
            });
        }
        if (node.state.disabled) continue;
        checkContrast(win, view, node, counts);
    }
    assert(focused <= view.a11y_count);
    assert(view.hit_count <= view.hits.len);
    if (focused > 1) @panic("vopr components: more than one focused node");
    if (win.focus != .root) {
        if (vopr_frame.findHit(view, win.focus) == null) @panic("vopr components: stale focus");
    }
    if (!holding) {
        if (win.press_len != 0) @panic("vopr components: press without a held button");
    }
}

fn named(role: Role) bool {
    return switch (role) {
        .button, .checkbox, .radio, .switch_, .tab, .combobox => true,
        .textbox, .textarea, .slider, .option, .tablist, .tabpanel => true,
        .alertdialog, .progressbar, .heading => true,
        else => false,
    };
}

/// Each opaque glyph inside an enabled control meets WCAG AA against the nearest opaque
/// quad painted under it, or the window's clear color when none is.
fn checkContrast(win: *Window, view: *const Frame, node: *const A11yNode, counts: anytype) void {
    switch (node.role) {
        .button, .tab, .radio, .checkbox, .switch_, .option => {},
        else => return,
    }
    assert(view.paint_count <= view.paint.len);
    // Hit bounds are clipped to the scroll viewport; scrolled-out controls have none.
    const hit = vopr_frame.findHit(view, node.id) orelse return;
    assert(hit < view.hit_count);
    assert(view.hits[hit].id == node.id);
    const visible = view.hits[hit].bounds;
    if (visible.width <= 0 or visible.height <= 0) return;
    for (view.paint[0..view.paint_count], 0..) |*record, index| {
        const sprite = switch (record.*) {
            .sprite => |sprite| sprite,
            else => continue,
        };
        if (sprite.atlas != .glyph) continue;
        if (sprite.tint.a != 1) continue;
        assert(index < view.paint_count);
        const point = center(sprite.bounds);
        if (!visible.contains(point.x, point.y)) continue;
        if (covered(view, @intCast(index), point)) continue;
        const background = backdrop(view, @intCast(index), point) orelse win.clear_color;
        const ratio = Theme.contrastRatio(sprite.tint, background);
        if (ratio < Theme.contrast_text_min) {
            std.debug.panic("vopr components: {t} \"{s}\" text contrast {d:.2}", .{
                node.role, textOf(view, node.name), ratio,
            });
        }
        counts.contrast_checks += 1;
    }
}

fn backdrop(view: *const Frame, sprite_index: u32, point: vopr.Action.Pointer) ?records.Color {
    assert(sprite_index < view.paint_count);
    assert(view.paint_count <= view.paint.len);
    assert(std.math.isFinite(point.x));
    assert(std.math.isFinite(point.y));
    var index = sprite_index;
    while (index > 0) {
        index -= 1;
        assert(index < sprite_index);
        const quad = switch (view.paint[index]) {
            .quad => |quad| quad,
            else => continue,
        };
        if (quad.fill.a != 1) continue;
        if (quad.bounds.contains(point.x, point.y)) return quad.fill;
    }
    return null;
}

/// Whether an opaque quad painted after the glyph hides it, as an open menu hides the
/// page text beneath it.
fn covered(view: *const Frame, sprite_index: u32, point: Action.Pointer) bool {
    assert(sprite_index < view.paint_count);
    assert(view.paint_count <= view.paint.len);
    assert(std.math.isFinite(point.x));
    assert(std.math.isFinite(point.y));
    for (view.paint[sprite_index + 1 .. view.paint_count]) |*record| {
        const quad = switch (record.*) {
            .quad => |quad| quad,
            else => continue,
        };
        if (quad.fill.a != 1) continue;
        if (quad.bounds.contains(point.x, point.y)) return true;
    }
    return false;
}

fn findNamed(view: *const Frame, role: Role, name: []const u8) ?*const A11yNode {
    assert(name.len > 0);
    assert(view.a11y_count <= view.a11y.len);
    for (view.a11y[0..view.a11y_count]) |*node| {
        if (node.role != role) continue;
        if (std.mem.eql(u8, textOf(view, node.name), name)) {
            assert(node.role == role);
            return node;
        }
    }
    return null;
}

fn focusedNode(view: *const Frame) ?*const A11yNode {
    assert(view.a11y_count <= view.a11y.len);
    assert(view.hit_count <= view.hits.len);
    for (view.a11y[0..view.a11y_count]) |*node| {
        if (node.state.focused) return node;
    }
    return null;
}

fn nthOption(view: *const Frame, n: u32) ?*const A11yNode {
    assert(view.a11y_count <= view.a11y.len);
    assert(n <= fruits.len);
    var seen: u32 = 0;
    for (view.a11y[0..view.a11y_count]) |*node| {
        if (node.role != .option) continue;
        assert(seen <= n);
        if (seen == n) return node;
        seen += 1;
    }
    return null;
}

/// The option a typeahead starts from: the focused row, else the selected fruit's row.
fn currentFruitFocus(view: *const Frame, fruit: u32) ElementId {
    assert(fruit < fruits.len);
    assert(view.a11y_count <= view.a11y.len);
    if (focusedNode(view)) |node| {
        if (node.role == .option) return node.id;
    }
    return (findNamed(view, .option, fruits[fruit]) orelse
        @panic("vopr components: the fruit menu is closed")).id;
}

fn findA11yOrRoot(view: *const Frame, id: ElementId) records.TextRange {
    assert(view.a11y_count <= view.a11y.len);
    const node = vopr_frame.findA11y(view, id) orelse @panic("vopr components: lost row");
    assert(node.id == id);
    return node.name;
}

fn fruitIndex(name: []const u8) u32 {
    assert(name.len > 0);
    assert(fruits.len <= std.math.maxInt(u32));
    for (fruits, 0..) |fruit, index| {
        if (std.mem.eql(u8, fruit, name)) return @intCast(index);
    }
    std.debug.panic("vopr components: \"{s}\" is not a fruit", .{name});
}

/// Native typeahead: the first label after `start`, wrapping, that starts with `letter`.
fn nextFruit(letter: []const u8, start: u32) u32 {
    assert(letter.len == 1);
    assert(start < fruits.len);
    var offset: u32 = 1;
    while (offset <= fruits.len) : (offset += 1) {
        const index: u32 = @intCast((start + offset) % fruits.len);
        assert(index < fruits.len);
        if (std.ascii.startsWithIgnoreCase(fruits[index], letter)) return index;
    }
    unreachable; // Every letter in `typeahead_letters` starts some fruit.
}

fn expectValue(view: *const Frame, name: []const u8, expected: []const u8) void {
    assert(name.len > 0);
    assert(expected.len > 0);
    const node = findNamed(view, .combobox, name) orelse
        std.debug.panic("vopr components: no combobox named {s}", .{name});
    const value = textOf(view, node.value);
    if (std.mem.eql(u8, value, expected)) return;
    std.debug.panic("vopr components: {s} shows \"{s}\", expected \"{s}\"", .{
        name, value, expected,
    });
}

fn expectEqual(what: []const u8, expected: u32, actual: u32) void {
    assert(what.len > 0);
    if (expected == actual) return;
    std.debug.panic("vopr components: {s} is {d}, expected {d}", .{ what, actual, expected });
}

fn center(bounds: Rect) vopr.Action.Pointer {
    assert(bounds.width > 0);
    assert(bounds.height > 0);
    assert(std.math.isFinite(bounds.x));
    assert(std.math.isFinite(bounds.y));
    const point = pointerAt(.move, bounds.x + bounds.width / 2, bounds.y + bounds.height / 2);
    assert(point.x >= bounds.x);
    assert(point.y >= bounds.y);
    return point;
}

fn pointerAt(kind: @FieldType(Action.Pointer, "kind"), x: f32, y: f32) Action.Pointer {
    assert(std.math.isFinite(x));
    assert(std.math.isFinite(y));
    return .{
        .kind = kind,
        .button = .left,
        .x = x,
        .y = y,
        .click_count = 1,
        .releases_held = false,
    };
}

fn pointer(kind: @FieldType(Action.Pointer, "kind"), at: Action.Pointer) Action {
    assert(std.math.isFinite(at.x));
    assert(std.math.isFinite(at.y));
    assert(at.button == .left);
    var event = at;
    event.kind = kind;
    assert(event.kind == kind);
    return .{ .pointer = event };
}

fn textOf(view: *const Frame, range: records.TextRange) []const u8 {
    const text: []const u8 = view.text(range) orelse return "";
    assert(text.len <= view.text_len);
    return text;
}

/// Whether a click at `point` lands on the node or inside it.
fn hitsNode(view: *const Frame, point: Action.Pointer, id: ElementId) bool {
    assert(view.hit_count <= view.hits.len);
    assert(std.math.isFinite(point.x));
    assert(std.math.isFinite(point.y));
    var index = vopr_frame.hitIndex(view, point.x, point.y) orelse return false;
    var depth: u32 = 0;
    while (index != records.index_none) : (depth += 1) {
        assert(depth <= view.hit_count);
        assert(index < view.hit_count);
        if (view.hits[index].id == id) return true;
        index = view.hits[index].parent;
    }
    return false;
}

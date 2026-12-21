const std = @import("std");
const gooey = @import("gooey");
const nested_overlay = @import("nested_overlay_example");
const vopr = @import("vopr.zig");
const events = @import("vopr_events.zig");
const vopr_frame = @import("vopr_frame.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const records = internals.records;
const Window = internals.window.Window;
const Action = vopr.Action;

const option_count = nested_overlay.options.len;

pub const NestedOverlayModel = struct {
    frame_number_seen: u64,
    menu_shown_last: bool,
    dialog_shown_last: bool,
    focus_before: records.ElementId,
    focus_event: ?events.Event,
    activates_initial_focus: bool,
    input_pending: bool,
    request: ?internals.accessibility.types.ActionRequest,
    expected_dialog: ?bool,
    dialog_drain: bool,
    dialog_open_last: bool,
    selected_last: ?usize,
    counts: Stats,

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .key, .scroll, .wait_ns, .tick_main, .present, .drag, .resize, .cancel,
    };

    pub const key_choices: []const gooey.input.KeyCode = &.{
        .tab, .@"return", .space, .escape, .up, .down, .home, .end, .a,
    };

    pub const Stats = struct {
        frames: u32,
        menu_frames: u32,
        menu_opens: u32,
        menu_flipped_frames: u32,
        menu_clipped_frames: u32,
        dialog_opens: u32,
        two_layer_frames: u32,
        closes_from_inside: u32,
        focus_returned: u32,
        dialog_input_drains: u32,
        blocked_activations: u32,
        choices: u32,
        accessible_opens: u32 = 0,
        accessible_closes: u32 = 0,
        background_presses: u32 = 0,
        background_focuses: u32 = 0,

        const zero: Stats = .{
            .frames = 0,
            .menu_frames = 0,
            .menu_opens = 0,
            .menu_flipped_frames = 0,
            .menu_clipped_frames = 0,
            .dialog_opens = 0,
            .two_layer_frames = 0,
            .closes_from_inside = 0,
            .focus_returned = 0,
            .dialog_input_drains = 0,
            .blocked_activations = 0,
            .choices = 0,
        };

        pub fn format(self: Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("{d} frames, {d} with the menu ({d} opens, {d} flipped, " ++
                "{d} past an edge); {d} dialog opens, {d} frames with both layers, " ++
                "{d} closes from inside ({d} returned focus); {d} dialog input drains, " ++
                "{d} blocked activations, {d} choices", .{
                self.frames,              self.menu_frames,         self.menu_opens,
                self.menu_flipped_frames, self.menu_clipped_frames, self.dialog_opens,
                self.two_layer_frames,    self.closes_from_inside,  self.focus_returned,
                self.dialog_input_drains, self.blocked_activations, self.choices,
            });
            try writer.print("; accessibility: {d} opens, {d} closes, " ++
                "{d} background presses, {d} background focus requests", .{
                self.accessible_opens,   self.accessible_closes,
                self.background_presses, self.background_focuses,
            });
        }
    };

    pub fn init(self: *NestedOverlayModel) void {
        self.frame_number_seen = 0;
        self.menu_shown_last = false;
        self.dialog_shown_last = false;
        self.focus_before = .root;
        self.focus_event = null;
        self.activates_initial_focus = false;
        self.input_pending = false;
        self.request = null;
        self.expected_dialog = null;
        self.dialog_drain = false;
        self.dialog_open_last = false;
        self.selected_last = null;
        self.counts = .zero;
        assert(option_count > 0);
    }

    pub fn stats(self: *const NestedOverlayModel) Stats {
        assert(self.counts.menu_frames <= self.counts.frames);
        return self.counts;
    }

    pub fn pendingRoom(self: *const NestedOverlayModel) u32 {
        // Isolate a request so another input cannot undo its effects before observation.
        if (self.request != null) return 0;
        return nested_overlay.App.limits.events.queue_count_max;
    }

    pub fn queue(self: *NestedOverlayModel, action: Action) void {
        assert(action != .tick_main);
        assert(action != .present);
        assert(self.request == null);
        if (action == .a11y) {
            assert(!self.input_pending);
            self.request = action.a11y;
        }
        // Close is the only tab stop. Only the last press or Tab determines focus,
        // so even a full queue needs one event and one hit test per drain.
        const lowered = events.lower(&action);
        for (lowered.slice()) |event| {
            switch (event) {
                .down => self.focus_event = event,
                .key_down => |chord| {
                    if (chord.key == .tab) self.focus_event = event;
                    if (self.focus_event == null and events.activates(chord)) {
                        self.activates_initial_focus = true;
                    }
                },
                else => {},
            }
        }
        if (action != .resize) self.input_pending = true;
    }

    pub fn beginDrain(self: *NestedOverlayModel, window: *Window) void {
        assert(window.phase == .idle);
        self.focus_before = window.focus;
    }

    pub fn endDrain(self: *NestedOverlayModel, window: *Window, published: bool) void {
        // The tick flips a presented frame before routing, even when it builds nothing.
        const frame = window.rendered();
        self.dialog_drain = nodeIndex(frame, .dialog, 1) != null;
        if (self.request) |request| {
            self.check_accessibility(window, request, published);
            self.request = null;
        }
        if (self.dialog_drain) {
            if (self.input_pending) self.counts.dialog_input_drains += 1;
            if (self.activates_initial_focus and !self.dialog_open_last) {
                const opener = buttonNamed(frame, "Open dialog").?;
                if (self.focus_before == frame.hits[opener].id) {
                    self.counts.blocked_activations += 1;
                }
            }
            if (published) self.checkFocusReturned(window);
        }
        self.focus_event = null;
        self.activates_initial_focus = false;
        self.input_pending = false;
        self.observe(window);
    }

    // Resolve against the frame used for dispatch, not the one the bridge saw when
    // posting. One request costs at most two bounded record and accessibility scans.
    fn check_accessibility(
        self: *NestedOverlayModel,
        window: *Window,
        request: internals.accessibility.types.ActionRequest,
        published: bool,
    ) void {
        const frame = window.rendered();
        const id: records.ElementId = @fromBackingInt(request.id);
        const index = vopr_frame.findHit(frame, id) orelse return;
        const hit = &frame.hits[index];
        assert(hit.id == id);
        assert(self.expected_dialog == null);
        if (index < frame.modal_hit_start) {
            self.expected_dialog = self.dialog_open_last;
            switch (request.action) {
                .focus => {
                    if (!hit.focusable) return;
                    // A closing build can legitimately restore focus to the opener.
                    if (published and !self.dialog_open_last) return;
                    if (self.focus_before == id) return;
                    if (window.focus == id) {
                        std.debug.panic("vopr nested_overlay: background focus {x} on frame {d}", .{
                            request.id, frame.frame_number,
                        });
                    }
                    self.counts.background_focuses += 1;
                },
                .press => {
                    if (hit.on_click != records.index_none) self.counts.background_presses += 1;
                },
            }
            return;
        }
        const node = vopr_frame.findA11y(frame, id) orelse return;
        if (request.action == .press) self.observeFallbackClick(hit, node);
        if (node.role != .button or node.state.disabled) return;
        if (request.action == .focus) {
            if (!hit.focusable) return;
            if (!published or self.dialog_drain == self.dialog_open_last) {
                assert(window.focus == id);
            }
            return;
        }
        const name = frame.text(node.name) orelse return;
        if (std.mem.eql(u8, name, "Open dialog")) self.expected_dialog = true;
        if (std.mem.eql(u8, name, "Close")) self.expected_dialog = false;
    }

    // A press on a node without `on_click`, such as the dialog container, becomes a click at
    // the center of its bounds. That click moves focus as a pointer press does, so record it
    // as this drain's focus event: an earlier Close activation no longer owns focus.
    fn observeFallbackClick(
        self: *NestedOverlayModel,
        hit: *const records.HitRecord,
        node: *const records.A11yNode,
    ) void {
        assert(hit.id == node.id);
        // Requests drain alone, so no queued press or Tab competes for focus.
        assert(self.focus_event == null);
        if (node.state.disabled) return;
        if (hit.on_click != records.index_none) return;
        if (node.bounds.width <= 0 or node.bounds.height <= 0) return;
        self.focus_event = .{ .down = .{
            .point = .{
                .x = @floatCast(node.bounds.x + node.bounds.width / 2),
                .y = @floatCast(node.bounds.y + node.bounds.height / 2),
            },
            .button = .left,
        } };
    }

    fn checkFocusReturned(self: *NestedOverlayModel, window: *Window) void {
        const frame = window.rendered();
        const close = buttonNamed(frame, "Close").?;
        const focused = if (self.focus_event) |event| switch (event) {
            .key_down => true,
            .down => |press| if (vopr_frame.hitIndex(frame, press.point.x, press.point.y)) |hit|
                inside(frame, hit, close)
            else
                false,
            else => unreachable,
        } else self.focus_before == frame.hits[close].id;
        if (!focused) return;
        const built = window.built();
        if (nodeIndex(built, .dialog, 1) != null) return;
        self.counts.closes_from_inside += 1;
        const opener = built.hits[buttonNamed(built, "Open dialog").?].id;
        if (window.focus != opener) {
            std.debug.panic("vopr nested_overlay: frame {d} returned focus to {x}, " ++
                "expected opener {x}", .{
                built.frame_number, @backingInt(window.focus), @backingInt(opener),
            });
        }
        self.counts.focus_returned += 1;
    }

    pub fn check(self: *NestedOverlayModel, state: *const nested_overlay.State, step: u64) void {
        if (state.selected) |index| assert(index < option_count);
        if (self.expected_dialog) |expected| {
            if (state.dialog_open != expected) {
                std.debug.panic("vopr nested_overlay: accessibility step {d}: expected open={}", .{
                    step, expected,
                });
            }
            if (expected != self.dialog_open_last) {
                if (expected) {
                    self.counts.accessible_opens += 1;
                } else {
                    self.counts.accessible_closes += 1;
                }
            }
            self.expected_dialog = null;
        }
        // A close can be awaiting presentation. Its opener is still behind the dialog
        // in the frame used for routing and cannot reopen it in that interval.
        if (self.dialog_drain and !self.dialog_open_last and state.dialog_open) {
            std.debug.panic("vopr nested_overlay: activated blocked opener at step {d}", .{step});
        }
        self.dialog_open_last = state.dialog_open;
        if (!std.meta.eql(state.selected, self.selected_last)) {
            if (self.dialog_drain) {
                std.debug.panic("vopr nested_overlay: selection behind dialog changed at " ++
                    "step {d}", .{step});
            }
            if (state.selected != null) self.counts.choices += 1;
            self.selected_last = state.selected;
        }
    }

    pub fn biasTarget(window: *Window) ?vopr.Bias {
        const frame = window.rendered();
        const layers = layersOf(frame) orelse return null;
        const combobox = nodeIndex(frame, .combobox, 0) orelse return null;
        const trigger = frame.hits[combobox].bounds;
        if (layers.dialog) |dialog| {
            const panel = firstChild(frame, dialog) orelse dialog;
            return .{ .area = frame.hits[panel].bounds, .alternate = trigger };
        }
        const opener = buttonNamed(frame, "Open dialog");
        const alternate = layers.menu orelse opener;
        return .{
            .area = trigger,
            .alternate = if (alternate) |index| frame.hits[index].bounds else null,
        };
    }

    fn observe(self: *NestedOverlayModel, window: *Window) void {
        const frame = window.rendered();
        if (frame.frame_number == self.frame_number_seen) return;
        self.frame_number_seen = frame.frame_number;
        self.counts.frames += 1;
        const layers = layersOf(frame) orelse std.debug.panic(
            "vopr nested_overlay: frame {d} shows no modal",
            .{frame.frame_number},
        );
        checkLayers(window, frame, &layers);
        self.countMenu(window, frame, layers.menu);
        const dialog_shown = layers.dialog != null;
        if (dialog_shown and !self.dialog_shown_last) self.counts.dialog_opens += 1;
        if (dialog_shown and layers.menu != null) self.counts.two_layer_frames += 1;
        self.dialog_shown_last = dialog_shown;
    }

    fn countMenu(
        self: *NestedOverlayModel,
        window: *const Window,
        frame: *const records.Frame,
        listbox: ?u32,
    ) void {
        const shown = listbox != null;
        if (shown and !self.menu_shown_last) self.counts.menu_opens += 1;
        self.menu_shown_last = shown;
        const menu = listbox orelse return;
        self.counts.menu_frames += 1;
        const menu_bounds = frame.hits[menu].bounds;
        const combobox = nodeIndex(frame, .combobox, 0).?;
        if (menu_bounds.y < frame.hits[combobox].bounds.y) self.counts.menu_flipped_frames += 1;
        const right = menu_bounds.x + menu_bounds.width;
        const bottom = menu_bounds.y + menu_bounds.height;
        if (right > window.width or bottom > window.height) self.counts.menu_clipped_frames += 1;
    }
};

test "a backdrop press dismisses only the top dialog, then the exposed menu" {
    // Use accessibility to open the dialog without an outside press closing the menu.
    // The same pointer position should dismiss one layer at a time across the flip.
    const Simulation = vopr.Vopr(nested_overlay.App, NestedOverlayModel);

    const instance = try std.testing.allocator.create(Simulation);
    defer std.testing.allocator.destroy(instance);

    const bytes: [256]u8 = @splat(0);
    var smith: std.testing.Smith = .{ .in = &bytes };
    try instance.initInPlace(std.testing.allocator, std.testing.io, &smith);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    const trigger = NestedOverlayModel.biasTarget(window).?.area;
    var click: Action = .{ .pointer = .{
        .kind = .click,
        .button = .left,
        .x = trigger.x + trigger.width / 2,
        .y = trigger.y + trigger.height / 2,
        .click_count = 1,
        .releases_held = false,
    } };
    instance.perform(click);
    instance.quiesce();
    const frame = window.rendered();
    const opener = frame.hits[buttonNamed(frame, "Open dialog").?].id;
    instance.perform(.{ .a11y = .{ .id = @backingInt(opener), .action = .press } });
    instance.quiesce();
    const both = layersOf(window.rendered()).?;
    try std.testing.expect(both.dialog != null);
    try std.testing.expect(both.menu != null);

    click.pointer.x = 1;
    click.pointer.y = 1;
    instance.perform(click);
    instance.quiesce();
    const exposed = layersOf(window.rendered()).?;
    try std.testing.expect(exposed.dialog == null);
    try std.testing.expect(exposed.menu != null);
    instance.perform(click);
    instance.quiesce();
    try std.testing.expect(layersOf(window.rendered()).?.menu == null);
}

test "accessibility can focus and press the top dialog buttons" {
    // Exercise both modal depths using only bridge requests. A router that blocks
    // every request while a modal is open must fail the positive control.
    const Simulation = vopr.Vopr(nested_overlay.App, NestedOverlayModel);

    const instance = try std.testing.allocator.create(Simulation);
    defer std.testing.allocator.destroy(instance);

    const bytes: [256]u8 = @splat(0);
    var smith: std.testing.Smith = .{ .in = &bytes };
    try instance.initInPlace(std.testing.allocator, std.testing.io, &smith);
    defer instance.deinit();

    const window = &instance.driver.app.window;
    for ([_][]const u8{ "Open dialog", "Close" }) |label| {
        const frame = window.rendered();
        const index = buttonNamed(frame, label) orelse return error.MissingButton;
        const id = frame.hits[index].id;
        if (instance.driver.app.state.dialog_open) {
            const opener = buttonNamed(frame, "Open dialog") orelse return error.MissingButton;
            const background = frame.hits[opener].id;
            const calls = window.handler_run_count;
            instance.perform(.{ .a11y = .{ .id = @backingInt(background), .action = .focus } });
            instance.quiesce();
            try std.testing.expect(window.focus != background);
            instance.perform(.{ .a11y = .{ .id = @backingInt(background), .action = .press } });
            instance.quiesce();
            try std.testing.expectEqual(calls, window.handler_run_count);
        }
        instance.perform(.{ .a11y = .{ .id = @backingInt(id), .action = .focus } });
        instance.quiesce();
        try std.testing.expectEqual(id, window.focus);
        instance.perform(.{ .a11y = .{ .id = @backingInt(id), .action = .press } });
        instance.quiesce();
    }
    const counts = instance.model.stats();
    try std.testing.expectEqual(1, counts.accessible_opens);
    try std.testing.expectEqual(1, counts.accessible_closes);
    try std.testing.expectEqual(1, counts.focus_returned);
    try std.testing.expect(!instance.driver.app.state.dialog_open);
}

const Layers = struct { modal: u32, dialog: ?u32, menu: ?u32 };

fn layersOf(frame: *const records.Frame) ?Layers {
    const modal = nodeIndex(frame, .dialog, 0) orelse return null;
    return .{
        .modal = modal,
        .dialog = nodeIndex(frame, .dialog, 1),
        .menu = nodeIndex(frame, .listbox, 0),
    };
}

fn checkLayers(window: *const Window, frame: *const records.Frame, layers: *const Layers) void {
    const top = layers.dialog orelse layers.modal;
    if (frame.modal_hit_start != top) {
        std.debug.panic("vopr nested_overlay: frame {d}: modal_hit_start is {d}, but the " ++
            "topmost modal's record is {d} (first modal {d}, dialog {?d})", .{
            frame.frame_number, frame.modal_hit_start, top, layers.modal, layers.dialog,
        });
    }
    if (layers.dialog) |dialog| {
        checkDialogOnTop(window, frame, dialog, layers.menu);
    } else {
        if (layers.menu) |menu| checkMenuOnTop(window, frame, menu);
    }
}

fn checkDialogOnTop(
    window: *const Window,
    frame: *const records.Frame,
    dialog: u32,
    menu: ?u32,
) void {
    assert(dialog < frame.hit_count);
    var index = dialog;
    while (index < frame.hit_count) : (index += 1) {
        if (!inside(frame, index, dialog)) {
            std.debug.panic("vopr nested_overlay: frame {d}: record {d}, after the dialog's " ++
                "record {d}, is not inside the dialog", .{ frame.frame_number, index, dialog });
        }
        if (frame.hits[index].on_click != records.index_none) {
            checkTopmostAtCentre(window, frame, index);
        }
    }
    const menu_index = menu orelse return;
    const fragment_order = frame.hits[menu_index].fragment < frame.hits[dialog].fragment;
    if (menu_index > dialog or !fragment_order) {
        std.debug.panic("vopr nested_overlay: frame {d}: the menu (record {d}, fragment " ++
            "{d}) is not below the dialog (record {d}, fragment {d})", .{
            frame.frame_number, menu_index,                  frame.hits[menu_index].fragment,
            dialog,             frame.hits[dialog].fragment,
        });
    }
}

fn checkMenuOnTop(window: *const Window, frame: *const records.Frame, menu: u32) void {
    assert(menu < frame.hit_count);
    const panel_last = panelLastIndex(frame, menu);
    var options_seen: u32 = 0;
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role != .option) continue;
        options_seen += 1;
        const index = vopr_frame.findHit(frame, node.id) orelse std.debug.panic(
            "vopr nested_overlay: frame {d}: option {x} has no hit record",
            .{ frame.frame_number, @backingInt(node.id) },
        );
        if (index < frame.modal_hit_start or index <= panel_last) {
            std.debug.panic("vopr nested_overlay: frame {d}: option record {d} is not above " ++
                "the modal (modal records from {d}, its panel's last at {d})", .{
                frame.frame_number, index, frame.modal_hit_start, panel_last,
            });
        }
        checkTopmostAtCentre(window, frame, index);
    }
    assert(options_seen == option_count);
}

fn checkTopmostAtCentre(window: *const Window, frame: *const records.Frame, target: u32) void {
    const bounds = frame.hits[target].bounds;
    if (bounds.width == 0 or bounds.height == 0) return;
    const x = bounds.x + bounds.width / 2;
    const y = bounds.y + bounds.height / 2;
    if (x < 0 or y < 0 or x >= window.width or y >= window.height) return;
    const top = vopr_frame.hitIndex(frame, x, y) orelse records.index_none;
    if (top != records.index_none and inside(frame, top, target)) return;
    std.debug.panic("vopr nested_overlay: frame {d}: the topmost record at record {d}'s " ++
        "centre ({d:.1}, {d:.1}) is {d}, which is not inside it", .{
        frame.frame_number, target, x, y, top,
    });
}

fn panelLastIndex(frame: *const records.Frame, menu: u32) u32 {
    const modal = nodeIndex(frame, .dialog, 0) orelse return 0;
    var last: u32 = modal;
    var start: u32 = 0;
    while (start < frame.hit_count) : (start += 1) {
        if (inside(frame, start, menu)) continue;
        if (inside(frame, start, modal)) last = @max(last, start);
    }
    assert(last < frame.hit_count);
    return last;
}

fn inside(frame: *const records.Frame, index: u32, root: u32) bool {
    assert(root < frame.hit_count);
    var current = index;
    var depth: u32 = 0;
    while (current != records.index_none) : (depth += 1) {
        assert(depth <= frame.hit_count);
        if (current == root) return true;
        current = frame.hits[current].parent;
    }
    return false;
}

fn firstChild(frame: *const records.Frame, parent: u32) ?u32 {
    assert(parent < frame.hit_count);
    var index = parent + 1;
    while (index < frame.hit_count) : (index += 1) {
        if (frame.hits[index].parent == parent) return index;
    }
    return null;
}

fn buttonNamed(frame: *const records.Frame, name: []const u8) ?u32 {
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role != .button) continue;
        const text = frame.text(node.name) orelse continue;
        if (std.mem.eql(u8, text, name)) return vopr_frame.findHit(frame, node.id);
    }
    return null;
}

fn nodeIndex(frame: *const records.Frame, role: anytype, rank: u32) ?u32 {
    var seen: u32 = 0;
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role != role) continue;
        if (seen == rank) return vopr_frame.findHit(frame, node.id);
        seen += 1;
    }
    return null;
}

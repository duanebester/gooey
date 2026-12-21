const std = @import("std");
const gooey = @import("gooey");
const vopr = @import("vopr.zig");
const vopr_frame = @import("vopr_frame.zig");

const assert = std.debug.assert;

const input = gooey.input;
const records = gooey.internals.records;
const ElementId = records.ElementId;
const Action = vopr.Action;
const press_path_len_max: u32 = gooey.internals.window.box_depth_ceiling;

pub const event_count_action_max: u32 = 5;

pub const Point = struct { x: f32, y: f32 };

pub const Press = struct { point: Point, button: input.MouseButton };

pub const Event = union(enum) {
    moved: Point,
    down: Press,
    up: Press,
    key_down: Action.Chord,
    key_up,
    pointer_cancelled,
    other,
};

pub const Events = struct {
    buffer: [event_count_action_max]Event,
    count: u32,

    fn push(self: *Events, event: Event) void {
        assert(self.count < event_count_action_max);
        self.buffer[self.count] = event;
        self.count += 1;
    }

    pub fn slice(self: *const Events) []const Event {
        assert(self.count <= event_count_action_max);
        return self.buffer[0..self.count];
    }
};

pub fn lower(action: *const Action) Events {
    var events: Events = .{ .buffer = undefined, .count = 0 };
    switch (action.*) {
        .pointer => |pointer| {
            const point: Point = .{ .x = pointer.x, .y = pointer.y };
            const held: Press = .{ .point = point, .button = pointer.button };
            if (pointer.releases_held) {
                assert(pointer.kind == .click);
                events.push(.{ .moved = point });
                events.push(.{ .up = held });
            }
            switch (pointer.kind) {
                .move => events.push(.{ .moved = point }),
                .press => {
                    events.push(.{ .moved = point });
                    events.push(.{ .down = held });
                },
                .release => {
                    events.push(.{ .moved = point });
                    events.push(.{ .up = held });
                },
                .click => {
                    events.push(.{ .moved = point });
                    events.push(.{ .down = held });
                    events.push(.{ .up = held });
                },
            }
        },
        .drag => |gesture| lowerGesture(&events, gesture),
        .key => |chord| {
            if (chord.phase != .up) events.push(.{ .key_down = chord });
            if (chord.phase == .tap or chord.phase == .up) events.push(.key_up);
        },
        .cancel => |cancel| events.push(switch (cancel.kind) {
            .pointer_cancelled, .touch_cancelled, .focus_lost_with_pointer => .pointer_cancelled,
            .focus_lost => .other,
        }),
        .text, .compose, .scroll, .resize, .image, .dialog => events.push(.other),
        .command, .text_edit, .a11y => events.push(.other),
        .query, .job => unreachable,
        .wait_ns, .tick_main, .present => unreachable,
    }
    assert(events.count > 0);
    return events;
}

fn lowerGesture(events: *Events, gesture: Action.Gesture) void {
    const point: Point = .{ .x = gesture.x, .y = gesture.y };
    const held: Press = .{ .point = point, .button = gesture.button };
    switch (gesture.kind) {
        .press => {
            if (gesture.releases_held) {
                events.push(.{ .moved = point });
                events.push(.{ .up = held });
            }
            events.push(.{ .moved = point });
            events.push(.{ .down = held });
        },
        .move => events.push(.{ .moved = point }),
        .release => {
            assert(!gesture.releases_held);
            events.push(.{ .moved = point });
            events.push(.{ .up = held });
        },
    }
}

pub fn activates(chord: Action.Chord) bool {
    assert(chord.phase != .up);
    if (chord.phase == .repeat) return false;
    const mods = chord.modifiers;
    if (mods.ctrl or mods.alt or mods.cmd) return false;
    return chord.key == .@"return" or chord.key == .space;
}

/// Predicts which clickable record each event activates, from the frame the drain hit
/// tests against, without asking the app: a left press and release that share a
/// clickable record, or Return or Space on the focused one. A press moves focus to the
/// innermost focusable record under it, except a left press a scrollbar takes, which
/// leaves focus and starts no click. Tab moves focus in tab order, and a pointer cancel
/// forgets the press. The press survives between drains, as a held button does.
pub const Clicks = struct {
    focus: ElementId,
    press_path: [press_path_len_max]ElementId,
    press_len: u32,

    pub const idle: Clicks = .{ .focus = .root, .press_path = undefined, .press_len = 0 };

    /// Takes the window's focus at the start of a drain; Gooey may have moved it while
    /// building, such as when the focused record disappeared.
    pub fn begin(self: *Clicks, focus: ElementId) void {
        assert(self.press_len <= press_path_len_max);
        self.focus = focus;
    }

    /// The index in `frame.hits` of the clickable record `event` activates, if any.
    /// `on_scrollbar` says whether the action's press landed on a scrollbar, which the
    /// caller decides with `vopr_frame.onScrollbar` before the drain moves anything.
    pub fn route(
        self: *Clicks,
        frame: *const records.Frame,
        event: *const Event,
        on_scrollbar: bool,
    ) ?u32 {
        assert(frame.hit_count <= frame.hits.len);
        switch (event.*) {
            .down => |down| {
                if (on_scrollbar and down.button == .left) {
                    self.press_len = 0;
                } else {
                    self.press(frame, down);
                }
            },
            .up => |up| if (up.button == .left) return self.release(frame, up.point),
            .key_down => |chord| return self.key(frame, chord),
            .pointer_cancelled => self.press_len = 0,
            .moved, .key_up, .other => {},
        }
        return null;
    }

    fn key(self: *Clicks, frame: *const records.Frame, chord: Action.Chord) ?u32 {
        if (chord.key == .tab) {
            self.focus = vopr_frame.nextTabStop(frame, self.focus, chord.modifiers.shift);
            return null;
        }
        if (!activates(chord)) return null;
        const index = vopr_frame.findHit(frame, self.focus) orelse return null;
        if (index < frame.modal_hit_start) return null;
        if (frame.hits[index].on_click == records.index_none) return null;
        return index;
    }

    fn press(self: *Clicks, frame: *const records.Frame, down: Press) void {
        const left = down.button == .left;
        if (left) self.press_len = 0;
        var focus_id: ElementId = .root;
        var index = vopr_frame.hitIndex(frame, down.point.x, down.point.y) orelse
            records.index_none;
        var depth: u32 = 0;
        while (index != records.index_none) : (depth += 1) {
            assert(depth < press_path_len_max);
            const record = &frame.hits[index];
            if (focus_id == .root and record.focusable) focus_id = record.id;
            if (left) self.press_path[depth] = record.id;
            index = record.parent;
        }
        if (left) self.press_len = depth;
        self.focus = focus_id;
    }

    fn release(self: *Clicks, frame: *const records.Frame, point: Point) ?u32 {
        const pressed = self.press_path[0..self.press_len];
        self.press_len = 0;
        if (pressed.len == 0) return null;
        var index = vopr_frame.hitIndex(frame, point.x, point.y) orelse return null;
        var depth: u32 = 0;
        while (index != records.index_none) : (depth += 1) {
            assert(depth <= frame.hit_count);
            const record = &frame.hits[index];
            const in_press = std.mem.indexOfScalar(ElementId, pressed, record.id) != null;
            if (in_press and record.on_click != records.index_none) return index;
            index = record.parent;
        }
        return null;
    }
};

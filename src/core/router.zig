const std = @import("std");
const builtin = @import("builtin");
const records = @import("records.zig");
const element = @import("element.zig");
const handler_mod = @import("handler.zig");
const events = @import("events.zig");
const window_mod = @import("window.zig");
const input = @import("../input/mod.zig");
const keymap = @import("keymap.zig");
const actions = @import("actions.zig");
const text_engine = @import("text_engine.zig");
const synthetic = @import("../text/mod.zig").is_synthetic;
const debugger = @import("debugger.zig");
const a11y_types = @import("../accessibility/types.zig");
const touch_mod = @import("touch.zig");

const assert = std.debug.assert;

const Window = window_mod.Window;
const Capture = window_mod.Capture;
const Drag = window_mod.Drag;
const PointerDrag = handler_mod.Effects.PointerDrag;
const ElementId = records.ElementId;
const index_none = records.index_none;

pub const Point = struct { x: f32, y: f32 };

pub const Query = struct {
    window: *const Window,

    pub fn hitTest(self: *const Query, point: Point) ?ElementId {
        const frame = self.window.rendered();
        const index = hitIndex(frame, point);
        if (index == index_none) return null;
        return frame.hits[index].id;
    }

    pub fn imeCursorRect(self: *const Query) ?records.Rect {
        const ime = self.window.rendered().ime orelse return null;
        assert(ime.cursor_rect.width >= 0);
        return ime.cursor_rect;
    }

    pub fn imeOwner(self: *const Query) ?ElementId {
        const ime = self.window.rendered().ime orelse return null;
        assert(ime.owner.isKeyed());
        return ime.owner;
    }

    pub fn imeSelectedRange(self: *const Query) ?records.TextRange {
        const ime = self.window.rendered().ime orelse return null;
        assert(ime.selected_start <= ime.selected_end);
        return .{ .offset = ime.selected_start, .len = ime.selected_end - ime.selected_start };
    }

    pub fn imeLayout(self: *const Query) ?records.ImeLayout {
        assert(self.window.phase == .idle);
        const ime = self.window.rendered().ime orelse return null;
        assert(ime.owner.isKeyed());
        return if (ime.owner == self.window.focus) ime.layout else null;
    }

    /// Borrows the focused engine only until the next tick. Unlike frame geometry,
    /// document bytes and selection reflect edits drained while a frame is in flight.
    pub fn imeDocument(self: *const Query) ?text_engine.ImeDocument {
        assert(self.window.phase == .idle);
        const frame = self.window.rendered();
        const owner = self.window.focus;
        const index = findRecord(frame, owner);
        if (index == index_none) return null;
        assert(owner.isKeyed());
        assert(index < frame.hit_count);
        const handler = frame.handlerAt(frame.hits[index].on_key) orelse return null;
        if (self.window.store.target_stale(handler.target, self.window.awaiting_flip)) return null;
        inline for (text_engines) |Engine| {
            if (handler.target.type_id == handler_mod.typeId(Engine)) {
                const engine = self.window.store.resolve(Engine, handler.target);
                const binding = engine.document() orelse return null;
                if (binding.header.revision != engine.observed_revision) return null;
                return engine.imeDocument(owner);
            }
        }
        return null;
    }

    /// Whether an `Event.action` for `action` would find a handler on the focus path.
    pub fn actionClaims(self: *const Query, action: u64) bool {
        assert(self.window.phase != .build);
        assert(action != 0);
        return findActionHandler(self.window, action, 0) != null;
    }

    pub fn keymapClaims(self: *const Query, key: input.KeyEvent) bool {
        assert(self.window.phase != .build);
        if (debugger.isToggle(&key)) return true;
        if (debugger.navigates(self.window, &key)) return true;
        if (focusComposing(self.window)) return false;
        return findAction(self.window, &key) != null;
    }

    pub fn titleBarContains(self: *const Query, point: Point) bool {
        assert(std.math.isFinite(point.x));
        assert(std.math.isFinite(point.y));
        const bar = self.window.rendered().title_bar orelse return false;
        return bar.contains(point.x, point.y);
    }

    pub fn pressClaims(self: *const Query, point: Point) bool {
        assert(self.window.phase != .build);
        assert(std.math.isFinite(point.x));
        assert(std.math.isFinite(point.y));
        const frame = self.window.rendered();
        var index = hitIndex(frame, point);
        var depth: u32 = 0;
        while (index != index_none) : (depth += 1) {
            assert(depth <= window_mod.box_depth_ceiling);
            const record = &frame.hits[index];
            if (record.on_click != index_none) return true;
            if (record.focusable) return true;
            if (record.on_pointer_drag != index_none) return true;
            if (record.drag_type != 0) return true;
            if (record.scroll) {
                const retained = &self.window.retained;
                if (retained.findConst(window_mod.ScrollState, record.id)) |state| {
                    if (state.scrollbarAt(point.x, point.y) != null) return true;
                }
            }
            index = modalParent(frame, record);
        }
        return false;
    }
};

pub fn hitIndex(frame: *const records.Frame, point: Point) u32 {
    assert(frame.hit_count <= frame.hits.len);
    assert(frame.modal_hit_start <= frame.hit_count);
    var index = frame.hit_count;
    while (index > frame.modal_hit_start) {
        index -= 1;
        const record = &frame.hits[index];
        if (record.pointer and record.bounds.contains(point.x, point.y)) return index;
    }
    return index_none;
}

fn findRecord(frame: *const records.Frame, id: ElementId) u32 {
    if (id == .root) return index_none;
    for (frame.hits[0..frame.hit_count], 0..) |*record, index| {
        if (record.id == id) return @intCast(index);
    }
    return index_none;
}

pub fn route(window: *Window, event: *const events.Event) void {
    window.assertPhase(.drain);
    switch (event.*) {
        .input => |*value| routeInput(window, value),
        .completion => |*completion| routeCompletion(window, completion),
        .window => |change| switch (change) {
            .resized => |size| {
                assert(size.scale_factor > 0);
                window.width = size.width;
                window.height = size.height;
                window.scale_factor = size.scale_factor;
                window.render_requested = true;
            },
            .title_bar => |inset| {
                assert(inset.top >= 0);
                assert(inset.left >= 0);
                assert(inset.right >= 0);
                window.title_bar_inset = inset;
                window.render_requested = true;
            },
            .safe_area => |inset| {
                assert(inset.top >= 0);
                assert(inset.right >= 0);
                assert(inset.bottom >= 0);
                assert(inset.left >= 0);
                window.safe_area = inset;
                window.render_requested = true;
            },
            .appearance => |appearance| {
                window.themes.system = appearance;
                window_mod.applyTheme(window);
            },
            .close_requested => window.quit_requested = true,
        },
        .action => |command| routeAction(window, command),
    }
}

/// Runs an action chosen outside the content, such as a menu item, with the handler that
/// the same action matched from a keystroke would run. With no handler on the focus path
/// it does nothing: the platform shows such an item disabled, so this is a stale choice.
fn routeAction(window: *Window, command: events.ActionCommand) void {
    window.assertPhase(.drain);
    assert(command.action != 0);
    const found = findActionHandler(window, command.action, command.arg) orelse return;
    assert(found.action == command.action);
    var effects = handler_mod.Effects.init(null, found.id);
    effects.action = found.action;
    effects.action_arg = found.arg;
    call(window, found.handler, &effects);
    if (effects.click_request) |id| clickRequested(window, id, null);
}

fn routeInput(window: *Window, event: *const input.InputEvent) void {
    switch (event.*) {
        .mouse_down => |mouse| {
            const point = pointOf(mouse.position);
            window.pointer = .{ .x = point.x, .y = point.y };
            debugger.press(window, point.x, point.y);
            if (window.drag.keyboard) cancelDrag(window);
            press(window, event, point);
            // A button event can be the first report of this mouse position.
            updateHover(window);
        },
        .mouse_up => |mouse| {
            const point = pointOf(mouse.position);
            window.pointer = .{ .x = point.x, .y = point.y };
            releasePointer(window, event, point);
        },
        .mouse_moved, .mouse_dragged, .mouse_entered => |mouse| {
            const point = pointOf(mouse.position);
            window.pointer = .{ .x = point.x, .y = point.y };
            movePointer(window, event, point, Capture.click_slop_px);
            updateHover(window);
            debugger.pointerMoved(window);
        },
        .mouse_exited => {
            window.pointer = null;
            updateHover(window);
            debugger.pointerMoved(window);
        },
        .key_down => keyDown(window, event),
        .key_up, .text_input => {
            if (!window.drag.keyboard) keyToFocus(window, event);
        },
        .composition => |composing| {
            if (composing.owner) |owner| {
                if (owner != window.focus) return;
            }
            if (!window.drag.keyboard) keyToFocus(window, event);
        },
        .text_edit => |edit| {
            if (edit.owner == window.focus and !window.drag.keyboard) keyToFocus(window, event);
        },
        .scroll => |scroll| {
            // A wheel or trackpad scroll takes over from a touch fling. The OS's own
            // momentum phases arrive as scroll events, so they never start one.
            stopFling(window);
            wheel(window, event, pointOf(scroll.position));
        },
        .touch_down => touchDown(window, event),
        .touch_moved => touchMoved(window, event),
        .touch_up => touchUp(window, event),
        .touch_cancelled => touchCancelled(window, event),
        .gesture => |*gesture| trackpadGesture(window, event, gesture),
        .pointer_cancelled => cancelPointer(window, event),
        .focus_lost => |*lost| focusLost(window, lost),
        .modifiers_changed => {},
    }
}

/// Ends a press of `event.mouse_up.button`: the scrollbar drag, capture, or drag it
/// started, and a click on the left button.
fn releasePointer(window: *Window, event: *const input.InputEvent, point: Point) void {
    const mouse = &event.mouse_up;
    if (window.scroll_drag != .root and mouse.button == .left) endScrollDrag(window);
    if (window.capture.id != .root and window.capture.button == mouse.button) {
        finishCapture(window, event, .end, point);
    }
    const pointer_drag = window.drag.phase != .idle and !window.drag.keyboard;
    if (pointer_drag and window.drag.button == mouse.button) {
        if (window.drag.phase == .active) {
            drop(window, event, point);
            return;
        }
        window.drag = Drag.idle;
    }
    if (mouse.button == .left) release(window, event, point);
    assert(window.capture.id == .root or window.capture.button != mouse.button);
}

/// Moves the scrollbar drag, capture, or drag a held button started.
fn movePointer(window: *Window, event: *const input.InputEvent, point: Point, slop: f32) void {
    assert(std.math.isFinite(point.x));
    assert(std.math.isFinite(point.y));
    assert(slop > 0);
    if (window.scroll_drag != .root) dragScrollbar(window, point);
    if (window.capture.id != .root) moveCapture(window, event, point, slop);
    if (window.drag.phase != .idle and !window.drag.keyboard) moveDrag(window, point, slop);
}

fn cancelPointer(window: *Window, event: *const input.InputEvent) void {
    assert(event.* == .pointer_cancelled);
    if (window.scroll_drag != .root) endScrollDrag(window);
    if (window.capture.id != .root) {
        finishCapture(window, event, .cancel, capturePoint(window));
    }
    if (window.drag.keyboard) {
        endKeyboardDrag(window);
    } else {
        if (window.drag.phase != .idle) cancelDrag(window);
    }
    setPressLength(window, 0);
    assert(window.capture.id == .root);
}

fn touchOf(event: *const input.TouchEvent) touch_mod.Touch {
    const point = pointOf(event.position);
    return .{ .id = event.id, .x = point.x, .y = point.y, .time_ns = event.time_ns };
}

/// The left-button mouse event a primary finger stands in for. Handlers read the press
/// as a mouse press, so text fields, buttons, captures, and drags work under a finger.
fn touchMouse(touch: *const touch_mod.Touch) input.MouseEvent {
    assert(std.math.isFinite(touch.x));
    assert(std.math.isFinite(touch.y));
    return .{
        .position = .{ .x = touch.x, .y = touch.y },
        .button = .left,
        .click_count = 1,
        .modifiers = .{},
    };
}

/// A finger goes down. The first acts as the pointer, or catches a fling it lands on; a
/// second turns the touch into a pinch; later fingers are tracked and ignored. Fingers
/// never set `Window.pointer`, so hover never applies under a finger.
fn touchDown(window: *Window, event: *const input.InputEvent) void {
    const tracker = &window.touch;
    const touch = touchOf(&event.touch_down);
    const caught = tracker.fling.id;
    stopFling(window);
    tracker.add(touch, window.frame_number);
    switch (tracker.mode) {
        .idle => {
            assert(tracker.count == 1);
            tracker.primary = touch.id;
            tracker.start_x = touch.x;
            tracker.start_y = touch.y;
            if (caught != .root) {
                tracker.mode = .scroll;
                tracker.scroll = .{ .id = caught, .velocity_x = 0, .velocity_y = 0 };
                return;
            }
            tracker.mode = .pointer;
            const mouse: input.InputEvent = .{ .mouse_down = touchMouse(&touch) };
            if (window.drag.keyboard) cancelDrag(window);
            press(window, &mouse, .{ .x = touch.x, .y = touch.y });
        },
        .pointer, .scroll => beginPinch(window, event),
        .gesture, .spent => {},
    }
    assert(tracker.mode != .idle);
}

fn touchMoved(window: *Window, event: *const input.InputEvent) void {
    const tracker = &window.touch;
    const touch = touchOf(&event.touch_moved);
    // A finger that went down before this window tracked it has nothing to move.
    const index = tracker.find(touch.id) orelse return;
    const previous = tracker.touches[index];
    tracker.touches[index] = touch;
    const primary = touch.id == tracker.primary;
    switch (tracker.mode) {
        .idle => unreachable,
        .pointer => if (primary) touchPointerMoved(window, &touch),
        .scroll => if (primary) touchScrollMoved(window, &previous, &touch),
        .gesture => {
            const pinch = &tracker.pinch;
            if (touch.id == pinch.ids[0] or touch.id == pinch.ids[1]) movePinch(window, event);
        },
        .spent => {},
    }
}

fn touchPointerMoved(window: *Window, touch: *const touch_mod.Touch) void {
    const tracker = &window.touch;
    assert(tracker.mode == .pointer);
    assert(touch.id == tracker.primary);
    const point: Point = .{ .x = touch.x, .y = touch.y };
    const idle = window.capture.id == .root and window.drag.phase == .idle;
    if (idle and window.scroll_drag == .root) {
        const dx = touch.x - tracker.start_x;
        const dy = touch.y - tracker.start_y;
        const slop = touch_mod.press_slop_points;
        if (dx * dx + dy * dy > slop * slop) {
            if (startTouchScroll(window, touch)) return;
        }
    }
    const mouse: input.InputEvent = .{ .mouse_dragged = touchMouse(touch) };
    movePointer(window, &mouse, point, touch_mod.press_slop_points);
    touchPressOver(window, point);
}

/// Turns a finger past the scroll slop into a scroll of the nearest scroll box under
/// where it went down that has room to scroll. The press then clicks nothing.
fn startTouchScroll(window: *Window, touch: *const touch_mod.Touch) bool {
    const tracker = &window.touch;
    assert(tracker.mode == .pointer);
    const frame = window.rendered();
    var index = hitIndex(frame, .{ .x = tracker.start_x, .y = tracker.start_y });
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        const record = &frame.hits[index];
        if (record.scroll) {
            if (window.retained.find(window_mod.ScrollState, record.id)) |state| {
                if (state.maxX() > 0 or state.maxY() > 0) {
                    tracker.mode = .scroll;
                    tracker.scroll = .{ .id = record.id, .velocity_x = 0, .velocity_y = 0 };
                    setPressLength(window, 0);
                    const dx = tracker.start_x - touch.x;
                    const dy = tracker.start_y - touch.y;
                    if (state.scrollBy(dx, dy)) window.render_requested = true;
                    return true;
                }
            }
        }
        index = modalParent(frame, record);
    }
    return false;
}

/// Drags the content with the finger and tracks its velocity for the fling at lift-off.
fn touchScrollMoved(
    window: *Window,
    previous: *const touch_mod.Touch,
    touch: *const touch_mod.Touch,
) void {
    const tracker = &window.touch;
    assert(tracker.mode == .scroll);
    assert(previous.id == touch.id);
    const scroll = &tracker.scroll;
    const state = window.retained.find(window_mod.ScrollState, scroll.id) orelse {
        tracker.mode = .spent;
        tracker.scroll = touch_mod.Scroll.none;
        return;
    };
    const dx = previous.x - touch.x;
    const dy = previous.y - touch.y;
    if (state.scrollBy(dx, dy)) window.render_requested = true;
    const elapsed_ns = touch.time_ns -| previous.time_ns;
    scroll.velocity_x = touch_mod.blendVelocity(scroll.velocity_x, dx, elapsed_ns);
    scroll.velocity_y = touch_mod.blendVelocity(scroll.velocity_y, dy, elapsed_ns);
}

/// A finger lifts. Its last tracked point stands for where it lifted, since some
/// platforms (Wayland) report no position with the lift.
fn touchUp(window: *Window, event: *const input.InputEvent) void {
    const tracker = &window.touch;
    const lifted = &event.touch_up;
    const index = tracker.find(lifted.id) orelse return;
    const touch = tracker.touches[index];
    const mode = tracker.mode;
    tracker.remove(index);
    var ended = false;
    switch (mode) {
        .idle => unreachable,
        .pointer => if (touch.id == tracker.primary) {
            const mouse: input.InputEvent = .{ .mouse_up = touchMouse(&touch) };
            releasePointer(window, &mouse, .{ .x = touch.x, .y = touch.y });
            ended = true;
        },
        .scroll => if (touch.id == tracker.primary) {
            startFling(window, lifted.time_ns -| touch.time_ns);
            ended = true;
        },
        .gesture => {
            const pinch = &tracker.pinch;
            if (touch.id == pinch.ids[0] or touch.id == pinch.ids[1]) {
                endPinch(window, event, .end);
                ended = true;
            }
        },
        .spent => {},
    }
    if (ended) tracker.mode = .spent;
    if (tracker.count == 0) tracker.clearFingers();
    assert((tracker.count == 0) == (tracker.mode == .idle));
}

/// The platform took the touches away, such as for a system gesture: the press, scroll,
/// or pinch they made ends as cancelled, and no fling starts.
fn touchCancelled(window: *Window, event: *const input.InputEvent) void {
    const tracker = &window.touch;
    assert(event.* == .touch_cancelled);
    const was_pointer = tracker.mode == .pointer;
    switch (tracker.mode) {
        .pointer => {
            const cancelled: input.InputEvent = .pointer_cancelled;
            cancelPointer(window, &cancelled);
        },
        .gesture => endPinch(window, event, .cancel),
        .idle, .scroll, .spent => {},
    }
    tracker.clearFingers();
    assert(tracker.mode == .idle);
    if (was_pointer) assert(window.capture.id == .root);
}

/// Starts the fling a touch scroll leaves behind, unless the finger rested before
/// lifting or moved too slowly to coast.
fn startFling(window: *Window, rested_ns: u64) void {
    const tracker = &window.touch;
    assert(tracker.mode == .scroll);
    assert(!tracker.fling.active());
    const scroll = tracker.scroll;
    tracker.scroll = touch_mod.Scroll.none;
    if (rested_ns > touch_mod.fling_hold_ns_max) return;
    const rest = touch_mod.fling_rest_px_s;
    if (@abs(scroll.velocity_x) < rest and @abs(scroll.velocity_y) < rest) return;
    if (window.retained.find(window_mod.ScrollState, scroll.id) == null) return;
    tracker.fling = .{
        .id = scroll.id,
        .velocity_x = scroll.velocity_x,
        .velocity_y = scroll.velocity_y,
        .last_ns = window.now_ns,
    };
    window.render_requested = true;
    assert(tracker.fling.active());
}

fn stopFling(window: *Window) void {
    window.touch.fling = touch_mod.Fling.none;
    assert(!window.touch.fling.active());
}

/// Advances a fling to `now_ns`. The tick calls it after draining input; the build
/// sets the next fling frame's deadline while it runs. It stops at rest, at the content's
/// edge, or when its scroll box leaves the frame.
pub fn stepFling(window: *Window, now_ns: u64) void {
    window.assertPhase(.idle);
    const fling = &window.touch.fling;
    if (!fling.active()) return;
    assert(now_ns >= fling.last_ns);
    const elapsed_ns = now_ns - fling.last_ns;
    if (elapsed_ns == 0) return;
    fling.last_ns = now_ns;
    const state = window.retained.find(window_mod.ScrollState, fling.id) orelse {
        return stopFling(window);
    };
    const x = touch_mod.flingStep(fling.velocity_x, elapsed_ns);
    const y = touch_mod.flingStep(fling.velocity_y, elapsed_ns);
    const moved = state.scrollBy(x.distance, y.distance);
    if (moved) window.render_requested = true;
    fling.velocity_x = x.velocity;
    fling.velocity_y = y.velocity;
    if (!moved) return stopFling(window);
    if (x.velocity == 0 and y.velocity == 0) stopFling(window);
}

/// A second finger lands: the pointer press or scroll the first made is cancelled, and
/// the two fingers pinch about their midpoint for the box with `on_gesture` under it.
fn beginPinch(window: *Window, event: *const input.InputEvent) void {
    const tracker = &window.touch;
    assert(tracker.count == touch_mod.Tracker.pinch_touch_count);
    if (tracker.mode == .pointer) {
        const cancelled: input.InputEvent = .pointer_cancelled;
        cancelPointer(window, &cancelled);
    }
    tracker.scroll = touch_mod.Scroll.none;
    tracker.mode = .gesture;
    const a = tracker.touches[0];
    const b = tracker.touches[1];
    tracker.pinch = .{
        .ids = .{ a.id, b.id },
        .focal_x = (a.x + b.x) / 2,
        .focal_y = (a.y + b.y) / 2,
        .distance = std.math.hypot(b.x - a.x, b.y - a.y),
        .target = .root,
    };
    const pinch = &tracker.pinch;
    pinch.target = gestureTargetAt(window, .{ .x = pinch.focal_x, .y = pinch.focal_y });
    _ = deliverGesture(window, pinch.target, event, .{
        .kind = .zoom_pan,
        .phase = .begin,
        .source = .touch,
        .focal_x = pinch.focal_x,
        .focal_y = pinch.focal_y,
        .scale = 1,
        .pan_x = 0,
        .pan_y = 0,
        .modifiers = .{},
    });
}

fn movePinch(window: *Window, event: *const input.InputEvent) void {
    const tracker = &window.touch;
    assert(tracker.mode == .gesture);
    const points = tracker.pinchPoints();
    const step = touch_mod.pinchStep(&tracker.pinch, points[0], points[1]);
    tracker.pinch.focal_x = step.focal_x;
    tracker.pinch.focal_y = step.focal_y;
    tracker.pinch.distance = step.distance;
    _ = deliverGesture(window, tracker.pinch.target, event, .{
        .kind = .zoom_pan,
        .phase = .move,
        .source = .touch,
        .focal_x = step.focal_x,
        .focal_y = step.focal_y,
        .scale = step.scale,
        .pan_x = step.pan_x,
        .pan_y = step.pan_y,
        .modifiers = .{},
    });
}

fn endPinch(window: *Window, event: *const input.InputEvent, phase: input.GesturePhase) void {
    const tracker = &window.touch;
    assert(tracker.mode == .gesture);
    assert(phase == .end or phase == .cancel);
    const pinch = tracker.pinch;
    tracker.pinch = touch_mod.Pinch.none;
    _ = deliverGesture(window, pinch.target, event, .{
        .kind = .zoom_pan,
        .phase = phase,
        .source = .touch,
        .focal_x = pinch.focal_x,
        .focal_y = pinch.focal_y,
        .scale = 1,
        .pan_x = 0,
        .pan_y = 0,
        .modifiers = .{},
    });
}

/// A gesture the trackpad recognised. A zoom and pan goes to the box it began over until
/// it ends; a smart zoom goes to the box under it.
fn trackpadGesture(
    window: *Window,
    event: *const input.InputEvent,
    gesture: *const input.GestureEvent,
) void {
    const point = pointOf(gesture.position);
    assert(gesture.scale > 0);
    var target = window.touch.trackpad_target;
    if (gesture.kind == .smart_zoom) {
        assert(gesture.phase == .end);
        target = gestureTargetAt(window, point);
    } else {
        if (gesture.phase == .begin) {
            target = gestureTargetAt(window, point);
            window.touch.trackpad_target = target;
        }
        const ends = gesture.phase == .end or gesture.phase == .cancel;
        if (ends) window.touch.trackpad_target = .root;
    }
    _ = deliverGesture(window, target, event, .{
        .kind = gesture.kind,
        .phase = gesture.phase,
        .source = .trackpad,
        .focal_x = point.x,
        .focal_y = point.y,
        .scale = @floatCast(gesture.scale),
        .pan_x = @floatCast(gesture.pan.x),
        .pan_y = @floatCast(gesture.pan.y),
        .modifiers = gesture.modifiers,
    });
}

/// The nearest box with `on_gesture` at or above the topmost hit under `point`.
fn gestureTargetAt(window: *const Window, point: Point) ElementId {
    const frame = window.rendered();
    var index = hitIndex(frame, point);
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        const record = &frame.hits[index];
        if (record.on_gesture != index_none) return record.id;
        index = record.parent;
    }
    return .root;
}

/// Runs `target`'s `on_gesture` with one step. A gesture over no such box, or whose box
/// left the frame since it began, runs nothing.
fn deliverGesture(
    window: *Window,
    target: ElementId,
    event: *const input.InputEvent,
    step: handler_mod.Effects.Gesture,
) bool {
    assert(std.math.isFinite(step.focal_x));
    assert(step.scale > 0);
    if (target == .root) return false;
    const frame = window.rendered();
    const index = findRecord(frame, target);
    if (index == index_none) return false;
    const handler = frame.handlerAt(frame.hits[index].on_gesture) orelse return false;
    var effects = handler_mod.Effects.init(event, target);
    effects.gesture = step;
    call(window, handler, &effects);
    if (effects.click_request) |id| clickRequested(window, id, event);
    return true;
}

fn focusLost(window: *Window, lost: *const input.FocusLostEvent) void {
    if (lost.pointer_cancelled) {
        const cancelled: input.InputEvent = .pointer_cancelled;
        cancelPointer(window, &cancelled);
        // The platform lost the input: fingers down are as gone as the mouse button.
        if (window.touch.count > 0) {
            const touch_cancelled: input.InputEvent = .touch_cancelled;
            touchCancelled(window, &touch_cancelled);
        }
        assert(window.touch.count == 0);
    }
    var keys = lost.keys_held.iterator(.{});
    var released: u32 = 0;
    while (keys.next()) |value| : (released += 1) {
        assert(released < input.held_key_count_max);
        const key: input.KeyCode = @fromBackingInt(@as(u16, @intCast(value)));
        assert(key != .unknown);
        const up: input.InputEvent = .{ .key_up = .{
            .key = key,
            .modifiers = .{},
            .characters = null,
            .characters_ignoring_modifiers = null,
            .is_repeat = false,
        } };
        if (!window.drag.keyboard) keyToFocus(window, &up);
    }
    assert(released == lost.keys_held.count());
}

fn keyDown(window: *Window, event: *const input.InputEvent) void {
    const key = &event.key_down;
    if (window.drag.keyboard) {
        keyboardDragKey(window, event);
    } else {
        if (key.key == .escape and window.capture.id != .root) {
            finishCapture(window, event, .cancel, capturePoint(window));
        } else {
            if (key.key == .escape and window.drag.phase != .idle) {
                cancelDrag(window);
            } else {
                keyToFocus(window, event);
            }
        }
    }
}

fn pointOf(position: anytype) Point {
    const point = Point{ .x = @floatCast(position.x), .y = @floatCast(position.y) };
    assert(std.math.isFinite(point.x));
    assert(std.math.isFinite(point.y));
    return point;
}

fn press(window: *Window, event: *const input.InputEvent, point: Point) void {
    const frame = window.rendered();
    const target = hitIndex(frame, point);
    const context = contextPress(&event.mouse_down);
    const left = event.mouse_down.button == .left and !context;
    const scrollbar_free = left and window.scroll_drag == .root;
    if (scrollbar_free and pressScrollbar(window, target, point)) return;
    assert(window.scroll_drag == .root or !scrollbar_free);
    if (left) {
        const len = pathOf(frame, target, window.press_path);
        setPressLength(window, len);
        window.press_clickable = clickableMask(frame, target);
    }
    const ctrl_click = context and event.mouse_down.button == .left;
    const idle = window.capture.id == .root and window.drag.phase == .idle and !ctrl_click;
    const gesture = if (idle) gestureIndex(frame, target) else index_none;
    var capturing = false;
    if (gesture != index_none) {
        const record = &frame.hits[gesture];
        if (record.on_pointer_drag != index_none) {
            capturing = true;
            window.capture = .{
                .id = record.id,
                .button = event.mouse_down.button,
                .start_x = point.x,
                .start_y = point.y,
                .moved = false,
                .cursor = cursorOf(frame, target),
                .click_count = event.mouse_down.click_count,
            };
        } else {
            armDrag(window, record, event.mouse_down.button, point);
        }
    }
    clickOutside(window, event, target);
    var focus_id: ElementId = .root;
    var index = target;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        if (frame.hits[index].focusable) {
            focus_id = frame.hits[index].id;
            break;
        }
        index = frame.hits[index].parent;
    }
    setFocus(window, focus_id, false);
    if (capturing) deliverCapture(window, event, .begin, point);
    if (context) contextMenu(window, event, target);
}

fn setPressLength(window: *Window, len: u32) void {
    assert(window.press_len <= window.press_path.len);
    assert(len <= window.press_path.len);
    // A new press can replace a path of the same length, even without a focus change.
    if (window.press_len != 0 or len != 0) window.render_requested = true;
    window.press_len = len;
    window.press_over_start = 0;
    window.press_clickable = 0;
}

/// Which entries of the press path, leaf first, have a click handler.
fn clickableMask(frame: *const records.Frame, target: u32) u128 {
    comptime assert(window_mod.box_depth_ceiling <= 128);
    var mask: u128 = 0;
    var index = target;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth < window_mod.box_depth_ceiling);
        if (frame.hits[index].on_click != index_none) mask |= @as(u128, 1) << @intCast(depth);
        index = frame.hits[index].parent;
    }
    return mask;
}

/// Tracks which pressed entries a finger is over, by the same hit test a release uses,
/// without touching hover: fingers never hover.
fn touchPressOver(window: *Window, point: Point) void {
    assert(window.touch.mode == .pointer);
    assert(window.press_len <= window.press_path.len);
    if (window.press_len == 0) return;
    const frame = window.rendered();
    const pressed = window.press_path[0..window.press_len];
    var start: u32 = window.press_len;
    var index = hitIndex(frame, point);
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        if (std.mem.indexOfScalar(ElementId, pressed, frame.hits[index].id)) |found| {
            start = @intCast(found);
            break;
        }
        index = frame.hits[index].parent;
    }
    assert(start <= window.press_len);
    if (start == window.press_over_start) return;
    window.press_over_start = start;
    window.render_requested = true;
}

/// Ends a held press when a pressed entry that had a click handler is presented without
/// one, as a control disabled mid-press is. Re-enabling it before release must not click.
/// Entries that moved or vanished are left to release routing, which already ignores
/// them. Cost: hit_count x press_len comparisons, only while a press is held.
pub fn revalidatePress(window: *Window) void {
    assert(window.press_len <= window.press_path.len);
    if (window.press_len == 0) return;
    const frame = window.rendered();
    const pressed = window.press_path[0..window.press_len];
    for (frame.hits[0..frame.hit_count]) |*record| {
        if (record.on_click != index_none) continue;
        const depth = std.mem.indexOfScalar(ElementId, pressed, record.id) orelse continue;
        assert(depth < window_mod.box_depth_ceiling);
        const bit = @as(u128, 1) << @intCast(depth);
        if (window.press_clickable & bit != 0) return setPressLength(window, 0);
    }
    assert(window.press_len > 0);
}

fn release(window: *Window, event: *const input.InputEvent, point: Point) void {
    assert(event.mouse_up.button == .left);
    const pressed = window.press_path[0..window.press_len];
    defer setPressLength(window, 0);
    if (pressed.len == 0) return;
    const frame = window.rendered();
    var index = hitIndex(frame, point);
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        const record = &frame.hits[index];
        if (std.mem.indexOfScalar(ElementId, pressed, record.id) != null) {
            if (frame.handlerAt(record.on_click)) |handler| {
                if (invoke(window, handler, event, null, record.id)) return;
            }
        }
        index = record.parent;
    }
}

fn gestureIndex(frame: *const records.Frame, target: u32) u32 {
    var index = target;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        const record = &frame.hits[index];
        if (record.on_pointer_drag != index_none) return index;
        if (record.drag_type != 0) return index;
        index = record.parent;
    }
    return index_none;
}

fn armDrag(
    window: *Window,
    record: *const records.HitRecord,
    button: input.MouseButton,
    point: Point,
) void {
    assert(window.drag.phase == .idle);
    assert(record.drag_type != 0);
    assert(record.id.isKeyed());
    window.drag = .{
        .phase = .armed,
        .keyboard = false,
        .source = record.id,
        .button = button,
        .type_id = record.drag_type,
        .payload = record.drag_payload,
        .start_x = point.x,
        .start_y = point.y,
        .x = point.x,
        .y = point.y,
        .over = .root,
    };
}

fn moveDrag(window: *Window, point: Point, slop: f32) void {
    const drag = &window.drag;
    assert(drag.phase != .idle);
    if (drag.phase == .armed) {
        const dx = point.x - drag.start_x;
        const dy = point.y - drag.start_y;
        if (dx * dx + dy * dy <= slop * slop) return;
        drag.phase = .active;
        if (drag.button == .left) setPressLength(window, 0);
    }
    drag.x = point.x;
    drag.y = point.y;
    window.render_requested = true;
    assert(drag.phase == .active);
}

fn dropTargetFrom(frame: *const records.Frame, index_start: u32, type_id: usize) u32 {
    assert(type_id != 0);
    var index = index_start;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        if (frame.hits[index].drop_type == type_id) return index;
        index = frame.hits[index].parent;
    }
    return index_none;
}

fn drop(window: *Window, event: *const input.InputEvent, point: Point) void {
    const drag = window.drag;
    assert(drag.phase == .active);
    assert(drag.type_id != 0);
    window.drag = Drag.idle;
    if (drag.button == .left) setPressLength(window, 0);
    window.render_requested = true;
    const frame = window.rendered();
    const target = dropTargetFrom(frame, hitIndex(frame, point), drag.type_id);
    updateHover(window);
    if (target != index_none) deliverDrop(window, event, &drag, target);
}

fn deliverDrop(
    window: *Window,
    event: *const input.InputEvent,
    drag: *const Drag,
    target: u32,
) void {
    assert(window.drag.phase == .idle);
    const frame = window.rendered();
    assert(target < frame.hit_count);
    const record = &frame.hits[target];
    assert(record.drop_type == drag.type_id);
    const handler = frame.handlerAt(record.on_drop).?;
    var effects = handler_mod.Effects.init(event, record.id);
    effects.drop = .{ .type_id = drag.type_id, .payload = drag.payload };
    call(window, handler, &effects);
    if (effects.click_request) |id| clickRequested(window, id, event);
}

fn cancelDrag(window: *Window) void {
    assert(window.drag.phase != .idle);
    if (window.drag.phase == .active) window.render_requested = true;
    window.drag = Drag.idle;
    setPressLength(window, 0);
    updateHover(window);
    assert(window.drag.over == .root);
}

fn applyDragStart(window: *Window, request: handler_mod.Effects.DragStart) void {
    const before = window.drag;
    startKeyboardDrag(window, request.id);
    if (request.started) {
        assert(window.drag.phase == .active);
        assert(window.drag.keyboard);
        assert(window.drag.source == request.id);
    } else {
        assert(window.drag.phase == before.phase);
        assert(window.drag.source == before.source);
        assert(window.drag.keyboard == before.keyboard);
    }
}

fn startKeyboardDrag(window: *Window, id: ElementId) void {
    assert(id.isKeyed());
    if (window.drag.phase != .idle) return;
    if (window.capture.id != .root) return;
    const frame = window.rendered();
    const index = findRecord(frame, id);
    if (index == index_none) return;
    const record = &frame.hits[index];
    assert(record.drag_type != 0);
    const centre = centreOf(record.bounds);
    window.drag = .{
        .phase = .active,
        .keyboard = true,
        .source = id,
        .button = .left,
        .type_id = record.drag_type,
        .payload = record.drag_payload,
        .start_x = centre.x,
        .start_y = centre.y,
        .x = centre.x,
        .y = centre.y,
        .over = .root,
    };
    setPressLength(window, 0);
    window.render_requested = true;
    assert(window.drag.over == .root);
}

fn centreOf(bounds: records.Rect) Point {
    assert(bounds.width >= 0);
    assert(bounds.height >= 0);
    return .{ .x = bounds.x + bounds.width / 2, .y = bounds.y + bounds.height / 2 };
}

fn keyboardDragKey(window: *Window, event: *const input.InputEvent) void {
    assert(window.drag.keyboard);
    assert(window.drag.phase == .active);
    const key = &event.key_down;
    switch (key.key) {
        .tab => moveKeyboardOver(window, key.modifiers.shift),
        .down, .right => moveKeyboardOver(window, false),
        .up, .left => moveKeyboardOver(window, true),
        .escape => endKeyboardDrag(window),
        else => if (activates(key)) keyboardDrop(window, event),
    }
}

fn moveKeyboardOver(window: *Window, backward: bool) void {
    const drag = &window.drag;
    assert(drag.keyboard);
    assert(drag.type_id != 0);
    const frame = window.rendered();
    const count = frame.hit_count;
    assert(count <= frame.hits.len);
    if (count == 0) return;
    const from = findRecord(frame, if (drag.over != .root) drag.over else drag.source);
    var index: u32 = from;
    if (from == index_none) index = if (backward) 0 else count - 1;
    var steps: u32 = 0;
    while (steps < count) : (steps += 1) {
        index = if (backward) (index + count - 1) % count else (index + 1) % count;
        const record = &frame.hits[index];
        if (record.drop_type != drag.type_id) continue;
        if (!record.pointer or index < frame.modal_hit_start) continue;
        setKeyboardOver(window, record);
        return;
    }
}

fn setKeyboardOver(window: *Window, record: *const records.HitRecord) void {
    const drag = &window.drag;
    assert(record.drop_type == drag.type_id);
    assert(record.id.isKeyed());
    const centre = centreOf(record.bounds);
    drag.over = record.id;
    drag.x = centre.x;
    drag.y = centre.y;
    setFocus(window, record.id, true);
    window.render_requested = true;
}

fn keyboardDrop(window: *Window, event: *const input.InputEvent) void {
    const drag = window.drag;
    assert(drag.keyboard);
    assert(drag.phase == .active);
    if (drag.over == .root) return;
    const frame = window.rendered();
    const target = findRecord(frame, drag.over);
    if (target == index_none) return;
    endKeyboardDrag(window);
    if (frame.hits[target].focusable) setFocus(window, drag.over, true);
    deliverDrop(window, event, &drag, target);
}

fn endKeyboardDrag(window: *Window) void {
    assert(window.drag.keyboard);
    const source = window.drag.source;
    cancelDrag(window);
    setFocus(window, source, true);
    assert(!window.drag.keyboard);
}

fn moveCapture(window: *Window, event: *const input.InputEvent, point: Point, slop: f32) void {
    const capture = &window.capture;
    assert(capture.id.isKeyed());
    if (!capture.moved) {
        const dx = point.x - capture.start_x;
        const dy = point.y - capture.start_y;
        if (dx * dx + dy * dy > slop * slop) {
            capture.moved = true;
            if (capture.button == .left) setPressLength(window, 0);
        }
    }
    deliverCapture(window, event, .move, point);
}

fn finishCapture(
    window: *Window,
    event: *const input.InputEvent,
    phase: PointerDrag.Phase,
    point: Point,
) void {
    assert(phase == .end or phase == .cancel);
    assert(window.capture.id.isKeyed());
    if (phase == .cancel) setPressLength(window, 0);
    deliverCapture(window, event, phase, point);
    window.capture = Capture.none;
    updateHover(window);
    assert(window.capture.id == .root);
}

fn capturePoint(window: *const Window) Point {
    assert(window.capture.id.isKeyed());
    const pointer = window.pointer orelse
        return .{ .x = window.capture.start_x, .y = window.capture.start_y };
    return .{ .x = pointer.x, .y = pointer.y };
}

fn deliverCapture(
    window: *Window,
    event: *const input.InputEvent,
    phase: PointerDrag.Phase,
    point: Point,
) void {
    const capture = window.capture;
    assert(capture.id.isKeyed());
    const frame = window.rendered();
    const index = findRecord(frame, capture.id);
    const handler = if (index == index_none)
        null
    else
        frame.handlerAt(frame.hits[index].on_pointer_drag);
    if (handler == null) {
        window.capture = Capture.none;
        return;
    }
    var effects = handler_mod.Effects.init(event, capture.id);
    effects.pointer_drag = .{
        .phase = phase,
        .x = point.x,
        .y = point.y,
        .start_x = capture.start_x,
        .start_y = capture.start_y,
        .button = capture.button,
        .modifiers = modifiersOf(event),
        .click_count = capture.click_count,
    };
    call(window, handler.?, &effects);
    if (effects.click_request) |id| clickRequested(window, id, event);
}

fn modifiersOf(event: *const input.InputEvent) input.Modifiers {
    return switch (event.*) {
        .mouse_down, .mouse_up, .mouse_moved, .mouse_dragged => |mouse| mouse.modifiers,
        .key_down, .key_up => |key| key.modifiers,
        .gesture => |gesture| gesture.modifiers,
        else => .{},
    };
}

fn pressScrollbar(window: *Window, target: u32, point: Point) bool {
    assert(window.scroll_drag == .root);
    const frame = window.rendered();
    var index = target;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        const record = &frame.hits[index];
        if (record.scroll) {
            if (window.retained.find(window_mod.ScrollState, record.id)) |state| {
                if (state.press(point.x, point.y)) {
                    if (state.dragging != null) window.scroll_drag = record.id;
                    assert((state.dragging != null) == window.scroll_drag.isKeyed());
                    window.render_requested = true;
                    setPressLength(window, 0);
                    return true;
                }
            }
        }
        index = record.parent;
    }
    return false;
}

fn dragScrollbar(window: *Window, point: Point) void {
    assert(window.scroll_drag.isKeyed());
    const state = window.retained.find(window_mod.ScrollState, window.scroll_drag) orelse {
        window.scroll_drag = .root;
        return;
    };
    assert(state.dragging != null);
    if (state.drag(point.x, point.y)) window.render_requested = true;
}

fn endScrollDrag(window: *Window) void {
    assert(window.scroll_drag.isKeyed());
    if (window.retained.find(window_mod.ScrollState, window.scroll_drag)) |state| {
        assert(state.dragging != null);
        state.dragging = null;
    }
    window.scroll_drag = .root;
    window.render_requested = true;
    assert(window.scroll_drag == .root);
}

fn pathOf(frame: *const records.Frame, index_start: u32, path: []ElementId) u32 {
    var index = index_start;
    var len: u32 = 0;
    while (index != index_none) : (len += 1) {
        assert(len < path.len);
        path[len] = frame.hits[index].id;
        index = frame.hits[index].parent;
    }
    assert(len <= path.len);
    return len;
}

fn clickOutside(window: *Window, event: *const input.InputEvent, target: u32) void {
    const frame = window.rendered();
    // A backdrop press can dismiss the top dialog, but not the menu underneath it.
    const start = frame.modal_hit_start;
    assert(start <= frame.hit_count);
    assert(frame.hit_count <= frame.hits.len);
    for (frame.hits[start..frame.hit_count], start..) |*record, index| {
        if (record.on_click_outside == index_none) continue;
        if (isAncestorOrSelf(frame, @intCast(index), target)) continue;
        _ = invoke(window, frame.handlerAt(record.on_click_outside).?, event, null, record.id);
    }
}

fn isAncestorOrSelf(frame: *const records.Frame, ancestor: u32, index_start: u32) bool {
    var index = index_start;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        if (index == ancestor) return true;
        index = frame.hits[index].parent;
    }
    return false;
}

const Slot = enum { click, key };

fn bubble(window: *Window, event: *const input.InputEvent, start: u32, slot: Slot) bool {
    const frame = window.rendered();
    var index = start;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        const record = &frame.hits[index];
        const handler_index = switch (slot) {
            .click => record.on_click,
            .key => record.on_key,
        };
        if (frame.handlerAt(handler_index)) |handler| {
            if (invoke(window, handler, event, null, record.id)) return true;
        }
        index = record.parent;
    }
    return false;
}

fn wheel(window: *Window, event: *const input.InputEvent, point: Point) void {
    assert(event.* == .scroll);
    const frame = window.rendered();
    const area_type = handler_mod.typeId(text_engine.AreaEngine);
    const editor_type = handler_mod.typeId(text_engine.EditorEngine);
    var index = hitIndex(frame, point);
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        const record = &frame.hits[index];
        if (frame.handlerAt(record.on_key)) |handler| {
            const type_id = handler.target.type_id;
            if (type_id == area_type or type_id == editor_type) {
                _ = invoke(window, handler, event, null, record.id);
                return;
            }
        }
        if (record.scroll) {
            if (scrollBox(window, record.id, &event.scroll)) return;
        }
        index = modalParent(frame, record);
    }
}

/// The record's parent for scrolling, or none when the parent lies behind the modal
/// layer. A modal anchored to the window keeps its build-tree parent, so a wheel or finger
/// over the modal must not scroll the content it covers.
fn modalParent(frame: *const records.Frame, record: *const records.HitRecord) u32 {
    assert(frame.modal_hit_start <= frame.hit_count);
    const parent = record.parent;
    if (parent == index_none) return index_none;
    assert(parent < frame.hit_count);
    if (parent < frame.modal_hit_start) {
        if (frameIndexOf(frame, record) >= frame.modal_hit_start) return index_none;
    }
    return parent;
}

fn frameIndexOf(frame: *const records.Frame, record: *const records.HitRecord) u32 {
    const base = @intFromPtr(frame.hits.ptr);
    const offset = @intFromPtr(record) - base;
    const index: u32 = @intCast(@divExact(offset, @sizeOf(records.HitRecord)));
    assert(index < frame.hit_count);
    return index;
}

fn scrollBox(window: *Window, id: ElementId, scroll: *const input.ScrollEvent) bool {
    assert(id.isKeyed());
    const state = window.retained.find(window_mod.ScrollState, id) orelse return false;
    const delta_x: f32 = @floatCast(scroll.delta.x);
    const delta_y: f32 = @floatCast(scroll.delta.y);
    if (!state.wheel(delta_x, delta_y)) return false;
    window.render_requested = true;
    return true;
}

fn keyToFocus(window: *Window, event: *const input.InputEvent) void {
    if (debugger.routeKey(window, event)) return;
    if (event.* == .key_down and !focusComposing(window)) {
        if (findAction(window, &event.key_down)) |found| {
            // A held Return submits once, as it presses a focused button once.
            if (found.action == actions.submit and event.key_down.is_repeat) return;
            var effects = handler_mod.Effects.init(event, found.id);
            effects.action = found.action;
            effects.action_arg = found.arg;
            call(window, found.handler, &effects);
            if (effects.click_request) |id| clickRequested(window, id, event);
            return;
        }
    }
    const frame = window.rendered();
    const target = findRecord(frame, window.focus);
    // A build can restore focus to the opener before the closing frame is presented.
    // Until the flip, Tab still traverses the dialog and its opener cannot take input.
    if (target == index_none or target < frame.modal_hit_start) {
        if (event.* == .key_down and event.key_down.key == .tab) {
            moveFocus(window, event.key_down.modifiers.shift);
        }
        return;
    }
    if (bubble(window, event, target, .key)) return;
    if (event.* != .key_down) return;
    const key = &event.key_down;
    assert(target < frame.hit_count);
    if (key.key == .tab) {
        moveFocus(window, key.modifiers.shift);
    } else {
        if (activates(key)) {
            if (frame.handlerAt(frame.hits[target].on_click)) |handler| {
                _ = invoke(window, handler, event, null, frame.hits[target].id);
            }
        } else {
            if (opensContextMenu(key)) contextMenu(window, event, target);
        }
    }
}

fn opensContextMenu(key: *const input.KeyEvent) bool {
    const modifiers = key.modifiers;
    if (key.is_repeat) return false;
    if (modifiers.cmd or modifiers.ctrl or modifiers.alt) return false;
    return key.key == .f10 and modifiers.shift;
}

fn contextPress(mouse: *const input.MouseEvent) bool {
    if (mouse.button == .right) return true;
    if (builtin.os.tag != .macos) return false;
    return mouse.button == .left and mouse.modifiers.ctrl;
}

fn contextMenu(window: *Window, event: *const input.InputEvent, target: u32) void {
    assert(event.* == .mouse_down or event.* == .key_down);
    const frame = window.rendered();
    var index = target;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        assert(index < frame.hit_count);
        const record = &frame.hits[index];
        if (frame.handlerAt(record.on_context_menu)) |handler| {
            _ = invoke(window, handler, event, null, record.id);
            return;
        }
        index = record.parent;
    }
}

fn activates(key: *const input.KeyEvent) bool {
    const modifiers = key.modifiers;
    if (key.is_repeat) return false;
    if (modifiers.cmd or modifiers.ctrl or modifiers.alt) return false;
    return switch (key.key) {
        .@"return", .keypad_enter, .space => true,
        else => false,
    };
}

const FocusPath = struct {
    frame: *const records.Frame,
    next_index: u32,
    focused: bool,
    steps: u32,

    fn init(window: *const Window) FocusPath {
        const frame = window.rendered();
        const focused = findRecord(frame, window.focus);
        if (focused != index_none) {
            // Block shortcut lookup as well as raw key delivery. A blocked control
            // must not fall back to the top-level handlers used when nothing has focus.
            const start = if (focused < frame.modal_hit_start) index_none else focused;
            return .{ .frame = frame, .next_index = start, .focused = true, .steps = 0 };
        }
        var path = FocusPath{ .frame = frame, .next_index = 0, .focused = false, .steps = 0 };
        path.next_index = path.nextTopLevel(frame.modal_hit_start);
        return path;
    }

    fn next(self: *FocusPath) ?*const records.HitRecord {
        if (self.next_index == index_none) return null;
        self.steps += 1;
        assert(self.steps <= self.frame.hit_count);
        const record = &self.frame.hits[self.next_index];
        if (self.focused) {
            self.next_index = modalParent(self.frame, record);
        } else {
            self.next_index = self.nextTopLevel(self.next_index + 1);
        }
        return record;
    }

    fn nextTopLevel(self: *const FocusPath, start: u32) u32 {
        var index = start;
        while (index < self.frame.hit_count) : (index += 1) {
            const record = &self.frame.hits[index];
            if (!record.focusable and modalParent(self.frame, record) == index_none) return index;
        }
        return index_none;
    }

    pub fn contains(self: FocusPath, context: u64) bool {
        var path = self;
        while (path.next()) |record| {
            if (record.key_context == context) return true;
        }
        return false;
    }
};

const FoundAction = struct {
    id: ElementId,
    handler: handler_mod.Handler,
    action: u64,
    arg: u64,
};

fn findAction(window: *const Window, key: *const input.KeyEvent) ?FoundAction {
    if (window.keymap.len == 0) return null;
    const start = FocusPath.init(window);
    const found = keymap.match(window.keymap, key, start) orelse return null;
    assert(found.action != 0);
    return findActionHandler(window, found.action, found.arg);
}

fn findActionHandler(window: *const Window, action: u64, arg: u64) ?FoundAction {
    assert(action != 0);
    var path = FocusPath.init(window);
    while (path.next()) |record| {
        const handler = path.frame.actionHandler(record, action) orelse continue;
        if (!action_target_enabled(window, action, handler.target)) continue;
        return .{ .id = record.id, .handler = handler, .action = action, .arg = arg };
    }
    return null;
}

const text_engines = .{ text_engine.InputEngine, text_engine.AreaEngine, text_engine.EditorEngine };

// Built-in fields cannot run actions while composing or after their document retires, and
// Copy/Cut need a live selection. An ancestor may provide its own command.
fn action_target_enabled(window: *const Window, action: u64, target: handler_mod.Target) bool {
    assert(action != 0);
    assert(target.type_id != 0);
    if (window.store.target_stale(target, window.awaiting_flip)) return false;
    inline for (text_engines) |Engine| {
        if (target.type_id == handler_mod.typeId(Engine)) {
            const engine = window.store.resolve(Engine, target);
            if (engine.document() == null) return false;
            if (engine.composingLive()) return false;
            if (action == actions.copy or action == actions.cut) return engine.selection_live();
            return true;
        }
    }
    return true;
}

fn focusComposing(window: *const Window) bool {
    const frame = window.rendered();
    const index = findRecord(frame, window.focus);
    if (index == index_none) return false;
    assert(index < frame.hit_count);
    const handler = frame.handlerAt(frame.hits[index].on_key) orelse return false;
    const type_id = handler.target.type_id;
    inline for (text_engines) |E| {
        if (type_id == handler_mod.typeId(E)) {
            if (window.store.target_stale(handler.target, window.awaiting_flip)) return false;
            return window.store.resolve(E, handler.target).composingLive();
        }
    }
    return false;
}

fn moveFocus(window: *Window, backward: bool) void {
    const frame = window.rendered();
    const start = frame.modal_hit_start;
    assert(start <= frame.hit_count);
    const count = frame.hit_count - start;
    if (count == 0) return;
    const found = findRecord(frame, window.focus);
    const current = if (found != index_none and found >= start) found - start else index_none;
    var step: u32 = 0;
    var index = if (current == index_none) (if (backward) count - 1 else 0) else current;
    while (step < count) : (step += 1) {
        if (current != index_none or step > 0) {
            index = if (backward) (index + count - 1) % count else (index + 1) % count;
        }
        assert(start + index < frame.hit_count);
        if (frame.hits[start + index].tab_stop) {
            setFocus(window, frame.hits[start + index].id, true);
            return;
        }
    }
}

fn routeCompletion(window: *Window, completion: *const events.Completion) void {
    assert(completion.request_id < window.dialog_handlers.len);
    const slot = &window.dialog_handlers[completion.request_id];
    const handler = slot.* orelse std.debug.panic("completion for unknown request {d}", .{
        completion.request_id,
    });
    slot.* = null;
    _ = invoke(window, handler, null, completion, .root);
}

pub fn routeJob(window: *Window, entry: *const events.JobEntry) void {
    window.assertPhase(.drain);
    const delivery = window.jobs.delivery(entry) orelse return;
    assert(delivery.handler.target.isRoot());
    var effects = handler_mod.Effects.init(null, .root);
    effects.job = delivery;
    call(window, delivery.handler, &effects);
    if (effects.click_request) |id| clickRequested(window, id, null);
    window.jobs.finishDelivery(entry);
    window.render_requested = true;
}

pub fn routeVideo(window: *Window, index: u8) void {
    window.assertPhase(.drain);
    assert(index < window.media.count_max);
    const delivery = window.media.take(index) orelse return;
    assert(delivery.handler.target.isRoot());
    var effects = handler_mod.Effects.init(null, .root);
    effects.video = delivery.event;
    call(window, delivery.handler, &effects);
    if (effects.click_request) |id| clickRequested(window, id, null);
    window.render_requested = true;
}

/// Runs an assistive technology's action the way gpui's `handle_a11y_action` does. A
/// press runs the node's `on_click` as keyboard activation does; a node with none, such as
/// a labelled container, gets a click at the center of its bounds, so the control drawn
/// there handles it. Focus moves keyboard focus, ring shown, as Tab does. A node gone
/// from the rendered frame ignores the action: the user acted on a tree one frame stale.
/// A disabled node ignores a press, as UIA's providers refuse one: its fallback click
/// would otherwise reach an enabled ancestor, such as the row around a disabled checkbox.
pub fn routeA11yAction(window: *Window, request: *const a11y_types.ActionRequest) void {
    window.assertPhase(.drain);
    assert(request.id != 0);
    const id: ElementId = @fromBackingInt(request.id);
    const frame = window.rendered();
    const index = findRecord(frame, id);
    if (index != index_none) {
        assert(frame.hits[index].id == id);
        if (index < frame.modal_hit_start) return;
    }
    switch (request.action) {
        .press => {
            const node = findA11yNode(frame, id);
            if (node) |found| {
                if (found.fragment < frame.modal_fragment) return;
                if (found.state.disabled) return;
            }
            if (index != index_none) {
                if (frame.handlerAt(frame.hits[index].on_click)) |handler| {
                    _ = invoke(window, handler, null, null, id);
                    return;
                }
            }
            clickAt(window, (node orelse return).bounds);
        },
        .focus => {
            if (index == index_none) return;
            if (frame.hits[index].focusable) {
                // Accessibility focus bypasses handler dispatch and can be undone by a build.
                if (synthetic) {
                    if (window.check_modal_delivery) |check| check(frame, id, .accessibility_focus);
                }
                setFocus(window, id, true);
            }
        },
    }
}

fn findA11yNode(frame: *const records.Frame, id: ElementId) ?*const records.A11yNode {
    assert(id != .root);
    assert(frame.a11y_count <= frame.a11y.len);
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.id == id) return node;
    }
    return null;
}

/// A left click at the center of `bounds`, routed as the platform's would be. The real
/// pointer has not moved, so its position and hover are restored afterwards.
fn clickAt(window: *Window, bounds: records.Rect) void {
    assert(std.math.isFinite(bounds.x));
    assert(std.math.isFinite(bounds.y));
    if (bounds.width <= 0 or bounds.height <= 0) return;
    const pointer = window.pointer;
    const mouse: input.MouseEvent = .{
        .position = .{
            .x = @floatCast(bounds.x + bounds.width / 2),
            .y = @floatCast(bounds.y + bounds.height / 2),
        },
        .button = .left,
        .click_count = 1,
        .modifiers = .{},
    };
    routeInput(window, &.{ .mouse_down = mouse });
    routeInput(window, &.{ .mouse_up = mouse });
    window.pointer = pointer;
    updateHover(window);
}

fn invoke(
    window: *Window,
    handler: handler_mod.Handler,
    event: ?*const input.InputEvent,
    completion: ?*const events.Completion,
    current: ElementId,
) bool {
    var effects = handler_mod.Effects.init(event, current);
    effects.completion = completion;
    call(window, handler, &effects);
    if (effects.click_request) |id| clickRequested(window, id, event);
    return effects.propagation_stopped;
}

fn queueWindowOpen(window: *Window, type_id: usize) void {
    assert(type_id != 0);
    assert(window.window_open_count <= window.window_opens.len);
    if (window.window_open_count == window.window_opens.len) {
        std.debug.panic("window open queue 'window_opens' exhausted: capacity {d}, {d} in " ++
            "use, 1 requested (frame {d}). At most window_count_ceiling windows can open.", .{
            window.window_opens.len,
            window.window_open_count,
            window.frame_number,
        });
    }
    window.window_opens[window.window_open_count] = type_id;
    window.window_open_count += 1;
}

fn clickRequested(window: *Window, id: ElementId, event: ?*const input.InputEvent) void {
    assert(id.isKeyed());
    const frame = window.rendered();
    const index = findRecord(frame, id);
    if (index == index_none) return;
    assert(index < frame.hit_count);
    const handler = frame.handlerAt(frame.hits[index].on_click) orelse return;
    var effects = handler_mod.Effects.init(event, id);
    call(window, handler, &effects);
    if (effects.click_request != null) std.debug.panic(
        "effects.click from a handler that effects.click ran, in frame {d}",
        .{window.frame_number},
    );
}

fn call(window: *Window, handler: handler_mod.Handler, effects: *handler_mod.Effects) void {
    assert(effects.click_request == null);
    assert(!effects.propagation_stopped);
    // The displayed frame can outlive an entity or a swept retained or text slot while the
    // next frame is in flight. Skip expired targets; same-drain removals still resolve, and
    // malformed handles reach the normal diagnostics.
    if (window.store.target_stale(handler.target, window.awaiting_flip)) return;
    effects.clipboard = &window.clipboard;
    effects.url_opener = &window.url_opener;
    effects.store = window.store;
    effects.jobs = &window.jobs;
    effects.media = &window.media;
    effects.rendered = window.rendered();
    effects.focused_id = window.focus;
    effects.gesture_idle = window.drag.phase == .idle and window.capture.id == .root;
    effects.dialogs = .{ .pending = &window.pending_dialog, .slots = window.dialog_handlers };
    if (synthetic) {
        if (window.check_modal_delivery) |check| {
            const delivery: window_mod.ModalDelivery = if (effects.action != 0)
                .action
            else if (effects.event == null) .accessibility_press else .handler;
            check(window.rendered(), effects.current, delivery);
        }
    }
    handler.call(window.store, effects);
    window.handler_run_count +%= 1;
    if (effects.render_requested) window.render_requested = true;
    if (effects.quit_requested) window.quit_requested = true;
    if (effects.window_action) |action| window.window_action = action;
    if (effects.window_open != 0) queueWindowOpen(window, effects.window_open);
    if (effects.close_window) {
        if (window.kind == window_mod.kind_main) {
            window.quit_requested = true;
        } else {
            window.close_window_requested = true;
        }
    }
    const from_keyboard = if (effects.event) |event| isKeyboard(event) else false;
    switch (effects.focus_request) {
        .none => {},
        .focus => |id| setFocus(window, id, from_keyboard),
        .blur => setFocus(window, .root, false),
    }
    if (effects.file_dialog) |request| requestDialog(window, request);
    if (effects.font_request) |request| requestFont(window, request);
    if (effects.theme_request) |request| {
        window.themes.chosen = switch (request) {
            .set => |theme| theme,
            .follow_system => null,
        };
        window_mod.applyTheme(window);
    }
    if (effects.announcement) |announcement| {
        window.announcements.push(
            announcement.text,
            announcement.politeness,
            window.frame_number,
        );
        window.render_requested = true;
    }
    if (effects.drag_start) |request| applyDragStart(window, request);
    if (effects.scroll_request) |request| requestScroll(window, request);
}

fn requestScroll(window: *Window, request: handler_mod.Effects.ScrollRequest) void {
    assert(request.id.isKeyed());
    const ScrollState = window_mod.ScrollState;
    const state = window.retained.find(ScrollState, request.id) orelse return;
    state.target = switch (request.target) {
        .start => .start,
        .end => .end,
        .offset => |offset| .{ .offset = offset },
        .child => |child| .{ .child = .{
            .id = request.id.child(child.key),
            .index = if (child.key == .index) child.key.index else null,
            .alignment = child.alignment,
        } },
    };
    window.render_requested = true;
    assert(state.target != null);
}

fn isKeyboard(event: *const input.InputEvent) bool {
    return switch (event.*) {
        .key_down, .key_up, .text_input, .composition, .text_edit => true,
        else => false,
    };
}

pub fn requestFont(window: *Window, request: handler_mod.Effects.FontRequest) void {
    assert(request.size > 0 and request.size < 1000);
    if (request.name.len == 0 or request.name.len > window_mod.PendingFont.name_bytes_max) {
        std.debug.panic("effects.setFont: family name of {d} bytes; 1 to {d} are allowed", .{
            request.name.len,
            window_mod.PendingFont.name_bytes_max,
        });
    }
    var pending: window_mod.PendingFont = .{
        .name_buffer = undefined,
        .name_len = @intCast(request.name.len),
        .size = request.size,
    };
    @memcpy(pending.name_buffer[0..request.name.len], request.name);
    window.pending_font = pending;
    window.render_requested = true;
    assert(window.pending_font.?.name_len == request.name.len);
}

fn requestDialog(window: *Window, request: handler_mod.FileDialogRequest) void {
    const target = request.on_complete.target;
    if (target.isRoot() and target.type_id != window.store.root_type_id) {
        std.debug.panic("file dialog on_complete targets {s}; the root state is {s}", .{
            handler_mod.typeName(target.type_id),
            handler_mod.typeName(window.store.root_type_id),
        });
    }
    assert(window.pending_dialog == null);
    var slot_free_count: u32 = 0;
    for (window.dialog_handlers) |slot| {
        if (slot == null) slot_free_count += 1;
    }
    assert(slot_free_count > 0);
    var copy = request;
    switch (copy.kind) {
        .open => {},
        .save => |*options| copySaveOptions(window, options),
    }
    window.pending_dialog = copy;
}

fn copySaveOptions(window: *Window, options: *handler_mod.SavePromptOptions) void {
    const capacity = window.dialog_request_bytes.len;
    const directory_len = if (options.directory) |directory| directory.len else 0;
    const name_len = if (options.suggested_name) |name| name.len else 0;
    if (directory_len + name_len > capacity) {
        std.debug.panic("file dialog request bytes exhausted: capacity {d} bytes, {d} " ++
            "requested in frame {d}. Raise ResourceLimits.events.dialog_path_bytes_max.", .{
            capacity,
            directory_len + name_len,
            window.frame_number,
        });
    }
    const target = window.dialog_request_bytes;
    if (options.directory) |directory| {
        @memcpy(target[0..directory_len], directory);
        options.directory = target[0..directory_len];
    }
    if (options.suggested_name) |name| {
        @memcpy(target[directory_len..][0..name_len], name);
        options.suggested_name = target[directory_len..][0..name_len];
    }
    assert(directory_len + name_len <= capacity);
}

pub fn setFocus(window: *Window, id: ElementId, visible: bool) void {
    if (window.focus == id and window.focus_visible == visible) return;
    window.focus = id;
    window.focus_visible = visible;
    window.focus_reveal = visible;
    window.render_requested = true;
}

pub fn updateFocusPath(window: *Window) void {
    window.assertPhase(.build);
    window.focus_len = 0;
    if (!window.focus_visible) return;
    const frame = window.rendered();
    const target = findRecord(frame, window.focus);
    if (target == index_none) {
        if (window.focus != .root) window.render_requested = true;
        return;
    }
    window.focus_len = pathOf(frame, target, window.focus_path);
    assert(window.focus_len > 0);
    assert(window.focus_path[0] == window.focus);
}

pub fn updateHover(window: *Window) void {
    const frame = window.rendered();
    var path: [window_mod.box_depth_ceiling]ElementId = undefined;
    var len: u32 = 0;
    var target: u32 = index_none;
    if (window.pointer) |pointer| {
        target = hitIndex(frame, .{ .x = pointer.x, .y = pointer.y });
        var index = target;
        while (index != index_none) : (len += 1) {
            assert(len < window.hover_path.len);
            path[len] = frame.hits[index].id;
            index = frame.hits[index].parent;
        }
    }
    const captured = window.capture.id != .root;
    window.cursor = if (captured) window.capture.cursor else cursorOf(frame, target);
    if (len == 0 and !captured) assert(window.cursor == .default);
    updateOver(window, frame, target);
    const same = len == window.hover_len and
        std.mem.eql(ElementId, path[0..len], window.hover_path[0..len]);
    if (same) return;
    @memcpy(window.hover_path[0..len], path[0..len]);
    window.hover_len = len;
    window.render_requested = true;
}

fn updateOver(window: *Window, frame: *const records.Frame, target: u32) void {
    const drag = &window.drag;
    if (drag.phase != .active) {
        assert(drag.over == .root);
        return;
    }
    if (drag.keyboard) return followKeyboardOver(window, frame);
    const found = dropTargetFrom(frame, target, drag.type_id);
    const over = if (found == index_none) .root else frame.hits[found].id;
    if (over == drag.over) return;
    drag.over = over;
    window.render_requested = true;
}

fn followKeyboardOver(window: *Window, frame: *const records.Frame) void {
    const drag = &window.drag;
    assert(drag.keyboard);
    if (drag.over != .root) {
        const index = findRecord(frame, drag.over);
        if (index != index_none and frame.hits[index].drop_type == drag.type_id) {
            moveKeyboardPoint(window, frame.hits[index].bounds);
            return;
        }
        drag.over = .root;
        setFocus(window, drag.source, true);
        window.render_requested = true;
    }
    const source = findRecord(frame, drag.source);
    if (source != index_none) moveKeyboardPoint(window, frame.hits[source].bounds);
}

fn moveKeyboardPoint(window: *Window, bounds: records.Rect) void {
    const centre = centreOf(bounds);
    const drag = &window.drag;
    if (centre.x == drag.x and centre.y == drag.y) return;
    drag.x = centre.x;
    drag.y = centre.y;
    window.render_requested = true;
}

fn cursorOf(frame: *const records.Frame, index_start: u32) element.CursorShape {
    var index = index_start;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth <= window_mod.box_depth_ceiling);
        if (frame.hits[index].cursor) |cursor| return cursor;
        index = frame.hits[index].parent;
    }
    return .default;
}

pub fn validateFocus(window: *Window) void {
    if (window.focus == .root) return;
    const frame = window.built();
    const index = findRecord(frame, window.focus);
    if (index != index_none) {
        const record = &frame.hits[index];
        if (record.focusable or window.isKeyboardDropTarget(record.id)) {
            if (index >= frame.modal_hit_start) return;
        }
    }
    const successor = focusSuccessor(window.rendered(), frame, window.focus);
    assert(successor != window.focus);
    window.focus = successor;
    if (successor == .root) window.focus_visible = false;
    window.focus_reveal = window.focus_visible;
    window.render_requested = true;
}

const successor_tab_stop_count_max: u32 = 32;
const successor_candidate_count_max: u32 =
    window_mod.box_depth_ceiling + 2 * successor_tab_stop_count_max;

fn focusSuccessor(
    rendered: *const records.Frame,
    built: *const records.Frame,
    lost: ElementId,
) ElementId {
    var candidates: [successor_candidate_count_max]ElementId = undefined;
    const count = successorCandidates(rendered, lost, &candidates);
    assert(count <= candidates.len);
    var best: u32 = count;
    var found: ElementId = .root;
    for (built.hits[built.modal_hit_start..built.hit_count]) |*record| {
        if (!record.focusable) continue;
        const rank = std.mem.indexOfScalar(ElementId, candidates[0..best], record.id) orelse
            continue;
        best = @intCast(rank);
        found = record.id;
        if (best == 0) break;
    }
    if (found != .root) assert(best < count);
    return found;
}

fn successorCandidates(frame: *const records.Frame, lost: ElementId, out: []ElementId) u32 {
    assert(out.len == successor_candidate_count_max);
    const start = findRecord(frame, lost);
    if (start == index_none) return 0;
    var count: u32 = 0;
    var index = frame.hits[start].parent;
    var depth: u32 = 0;
    while (index != index_none) : (index = frame.hits[index].parent) {
        depth += 1;
        assert(depth <= window_mod.box_depth_ceiling);
        if (frame.hits[index].focusable) {
            out[count] = frame.hits[index].id;
            count += 1;
        }
    }
    var tab_stops: u32 = 0;
    index = start + 1;
    while (index < frame.hit_count and tab_stops < successor_tab_stop_count_max) : (index += 1) {
        if (!frame.hits[index].tab_stop) continue;
        out[count] = frame.hits[index].id;
        count += 1;
        tab_stops += 1;
    }
    tab_stops = 0;
    index = start;
    while (index > 0 and tab_stops < successor_tab_stop_count_max) {
        index -= 1;
        if (!frame.hits[index].tab_stop) continue;
        out[count] = frame.hits[index].id;
        count += 1;
        tab_stops += 1;
    }
    assert(count <= out.len);
    return count;
}

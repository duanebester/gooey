//! Frame and window invariants the VOPR checks after every tick, and the semantic half of
//! its stable-rebuild check. A rebuild with no input and no clock advance must reproduce
//! the same paint, which the VOPR compares as a dump, and the same behavior, which this
//! file compares by value: hit order and records, handler and action ids, accessibility,
//! IME, and the window's focus, press path, capture and drag. A wrong focus target with
//! identical paint therefore fails here even though every pixel matches.

const std = @import("std");
const gooey = @import("gooey");
const vopr_frame = @import("vopr_frame.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const records = internals.records;
const window_mod = internals.window;
const text_engine = internals.text_engine;
const Window = window_mod.Window;
const ElementId = records.ElementId;
const Role = @TypeOf(@as(records.A11yNode, undefined).role);
const index_none = records.index_none;
const box_depth_ceiling = window_mod.box_depth_ceiling;
const findHit = vopr_frame.findHit;
const findA11y = vopr_frame.findA11y;

const interactive_roles = [_]Role{
    .button,   .checkbox,  .radio,      .switch_,  .link,   .textbox,
    .textarea, .searchbox, .spinbutton, .combobox, .option, .menuitem,
    .tab,      .treeitem,  .slider,
};

const bounds_slop_px: f32 = 0.01;

/// Bytes kept for each side of a reported difference. Longer values are cut short; the
/// subject, index, id and field still name the difference exactly.
const difference_value_bytes_max: u32 = 160;

fn interactive(node: *const records.A11yNode) bool {
    if (node.role == .separator) return node.range != null;
    return std.mem.indexOfScalar(Role, &interactive_roles, node.role) != null;
}

/// Checks one frame on its own: finite geometry, parents that precede their children,
/// modal content that never bubbles to records behind the modal, and agreement between
/// handlers, hit records and accessibility nodes.
pub fn checkFrame(window: *const Window, frame: *const records.Frame) void {
    assert(frame.hit_count <= frame.hits.len);
    assert(frame.a11y_count <= frame.a11y.len);
    checkGeometry(frame);
    checkPaintGeometry(frame);
    checkParents(frame);
    checkA11yHits(frame);
    checkHandlerRoles(window, frame);
}

fn checkA11yHits(frame: *const records.Frame) void {
    assert(frame.a11y_count <= frame.a11y.len);
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (!interactive(node)) continue;
        const index = findHit(frame, node.id) orelse std.debug.panic(
            "vopr: frame {d}: the {t} node {x} has no hit record",
            .{ frame.frame_number, node.role, @backingInt(node.id) },
        );
        const hit = frame.hits[index].bounds;
        if (!within(hit, node.bounds)) {
            std.debug.panic("vopr: frame {d}: the {t} node {x} has bounds {any}, but its " ++
                "hit record {any} lies outside them", .{
                frame.frame_number, node.role, @backingInt(node.id), node.bounds, hit,
            });
        }
    }
}

fn checkHandlerRoles(window: *const Window, frame: *const records.Frame) void {
    assert(frame.hit_count <= frame.hits.len);
    const drag_fragment = dragFragment(window, frame);
    for (frame.hits[0..frame.hit_count], 0..) |*record, index| {
        const handled = record.on_click != index_none or record.on_key != index_none;
        if (!handled) continue;
        if (drag_fragment) |fragment| {
            if (record.fragment == fragment) continue;
        }
        if (delegatesToDescendant(frame, @intCast(index))) continue;
        const node = findA11y(frame, record.id) orelse ownerNode(frame, record) orelse
            std.debug.panic(
                "vopr: frame {d}: hit record {x} has a {s} handler but no accessibility node",
                .{ frame.frame_number, @backingInt(record.id), handlerName(record) },
            );
        if (!interactive(node)) {
            std.debug.panic("vopr: frame {d}: hit record {x} has a {s} handler, but its " ++
                "accessibility node's role {t} is not interactive", .{
                frame.frame_number, @backingInt(record.id), handlerName(record), node.role,
            });
        }
    }
}

/// Geometry the router and the screen reader read: the viewport, hit and accessibility
/// bounds, slider ranges and the IME caret. A NaN compares false against every bound, so
/// one would silently drop a record from hit testing instead of failing.
fn checkGeometry(frame: *const records.Frame) void {
    assert(frame.hit_count <= frame.hits.len);
    assert(frame.a11y_count <= frame.a11y.len);
    if (!finite(frame.viewport_width) or !finite(frame.viewport_height) or
        !finite(frame.scale_factor) or !(frame.scale_factor > 0))
    {
        std.debug.panic("vopr: frame {d}: viewport {d}x{d} at scale {d} is not finite", .{
            frame.frame_number,    frame.viewport_width,
            frame.viewport_height, frame.scale_factor,
        });
    }
    for (frame.hits[0..frame.hit_count], 0..) |*record, index| {
        checkRect(frame, "hit record", index, record.bounds);
    }
    for (frame.a11y[0..frame.a11y_count], 0..) |*node, index| {
        checkRect(frame, "accessibility node", index, node.bounds);
        const range = node.range orelse continue;
        if (!finite(range.min) or !finite(range.max) or !finite(range.now)) {
            std.debug.panic("vopr: frame {d}: accessibility node {d} has range {any}", .{
                frame.frame_number, index, range,
            });
        }
    }
    if (frame.ime) |ime| {
        checkRect(frame, "IME caret", 0, ime.cursor_rect);
        if (ime.layout) |layout| {
            checkRect(frame, "IME viewport", 0, layout.viewport);
            assert(finite(layout.origin_x));
            assert(finite(layout.first_line_y));
        }
    }
}

fn checkPaintGeometry(frame: *const records.Frame) void {
    assert(frame.paint_count <= frame.paint.len);
    assert(frame.mesh_point_count <= frame.mesh_points.len);
    for (frame.paint[0..frame.paint_count], 0..) |*record, index| {
        const bounds = switch (record.*) {
            .quad => |quad| quad.bounds,
            .sprite => |sprite| sprite.bounds,
            .custom => |custom| custom.bounds,
            .texture => |texture| texture.bounds,
            .clip_push => |clip| clip,
            .mesh, .clip_pop => continue,
        };
        checkRect(frame, "paint record", index, bounds);
    }
    for (frame.mesh_points[0..frame.mesh_point_count], 0..) |point, index| {
        if (!finite(point.x) or !finite(point.y)) {
            std.debug.panic("vopr: frame {d}: mesh point {d} is ({d}, {d})", .{
                frame.frame_number, index, point.x, point.y,
            });
        }
    }
}

fn checkRect(frame: *const records.Frame, what: []const u8, index: usize, rect: records.Rect) void {
    assert(what.len > 0);
    assert(index < std.math.maxInt(u32));
    if (!vopr_frame.validBounds(rect)) {
        std.debug.panic("vopr: frame {d}: {s} {d} has bounds {any}", .{
            frame.frame_number, what, index, rect,
        });
    }
}

const finite = std.math.isFinite;

/// Every parent precedes its child, which makes each chain acyclic and bounded by the
/// record count. A modal fragment's root keeps its anchor behind the modal as parent, so
/// click-outside still treats a nested dialog as inside its opener; that anchor chain
/// must carry nothing the router delivers to by bubbling, or a click, key or wheel over
/// the modal would reach an element the pointer cannot.
fn checkParents(frame: *const records.Frame) void {
    assert(frame.hit_count <= frame.hits.len);
    assert(frame.modal_hit_start <= frame.hit_count);
    for (frame.hits[0..frame.hit_count], 0..) |*record, index| {
        if (record.parent == index_none) continue;
        if (record.parent < index) {
            if (index >= frame.modal_hit_start and record.parent < frame.modal_hit_start) {
                checkModalAnchor(frame, @intCast(index));
            }
        } else {
            std.debug.panic("vopr: frame {d}: hit record {d} ({x}) has parent {d}, which " ++
                "does not precede it", .{
                frame.frame_number, index, @backingInt(record.id), record.parent,
            });
        }
    }
}

/// Walks from a modal record's parent behind the modal start to the root. Each step moves
/// to a lower index, so the walk ends within `modal_hit_start` steps.
fn checkModalAnchor(frame: *const records.Frame, modal_index: u32) void {
    assert(modal_index >= frame.modal_hit_start);
    assert(modal_index < frame.hit_count);
    var index = frame.hits[modal_index].parent;
    var step: u32 = 0;
    while (index != index_none) : (step += 1) {
        assert(step < frame.modal_hit_start);
        assert(index < frame.modal_hit_start);
        const record = &frame.hits[index];
        // The router stops wheel and touch scrolls at the modal floor, so a scroll box
        // behind the modal may still be the modal's build-tree ancestor.
        var behind = record.*;
        behind.scroll = false;
        if (deliveredName(&behind)) |name| {
            std.debug.panic("vopr: frame {d}: hit record {d} ({x}) is behind the modal " ++
                "start {d}, but takes {s} bubbled from modal record {d} ({x})", .{
                frame.frame_number,                      index, @backingInt(record.id),
                frame.modal_hit_start,                   name,  modal_index,
                @backingInt(frame.hits[modal_index].id),
            });
        }
        index = record.parent;
    }
}

/// What the router delivers to an ancestor by walking parents from the target: click,
/// key, context menu, pointer drag, gesture and drop handlers, actions, drag sources and
/// scroll boxes. Click-outside handlers scan the active layer instead of bubbling.
fn deliveredName(record: *const records.HitRecord) ?[]const u8 {
    if (record.on_click != index_none) return "clicks";
    if (record.on_key != index_none) return "keys";
    if (record.on_context_menu != index_none) return "context menus";
    if (record.on_pointer_drag != index_none) return "pointer drags";
    if (record.on_gesture != index_none) return "gestures";
    if (record.on_drop != index_none) return "drops";
    if (record.actions_len > 0) return "actions";
    if (record.drag_type != 0) return "drag starts";
    if (record.scroll) return "wheel scrolls";
    return null;
}

/// A record that takes no focus may hand its events to an accessible descendant instead
/// of carrying a node itself:
/// - A key handler receives only keys that bubble from a focused descendant, such as
///   Escape from a search field to its wrapper.
/// - A click handler that a clickable descendant covers exactly is never the pointer's
///   target; the descendant forwards its press, as a confirm dialog's buttons do.
fn delegatesToDescendant(frame: *const records.Frame, wrapper: u32) bool {
    assert(wrapper < frame.hit_count);
    const record = &frame.hits[wrapper];
    if (record.focusable) return false;
    const clicks = record.on_click != index_none;
    // Children follow their parent, so only later records can descend from the wrapper.
    for (frame.hits[wrapper + 1 .. frame.hit_count]) |*descendant| {
        const node = findA11y(frame, descendant.id) orelse continue;
        if (!interactive(node)) continue;
        if (clicks) {
            if (descendant.on_click == index_none) continue;
            if (!std.meta.eql(descendant.bounds, record.bounds)) continue;
        } else {
            if (!descendant.focusable) continue;
        }
        if (descends(frame, descendant, wrapper)) return true;
    }
    return false;
}

fn descends(frame: *const records.Frame, record: *const records.HitRecord, ancestor: u32) bool {
    assert(ancestor < frame.hit_count);
    var index = record.parent;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth < frame.hit_count);
        if (index == ancestor) return true;
        index = frame.hits[index].parent;
    }
    return false;
}

fn ownerNode(
    frame: *const records.Frame,
    record: *const records.HitRecord,
) ?*const records.A11yNode {
    var index = record.parent;
    var depth: u32 = 0;
    while (index != index_none) : (depth += 1) {
        assert(depth < frame.hit_count);
        const ancestor = &frame.hits[index];
        if (findA11y(frame, ancestor.id)) |node| return if (interactive(node)) node else null;
        index = ancestor.parent;
    }
    return null;
}

fn dragFragment(window: *const Window, frame: *const records.Frame) ?u8 {
    if (window.drag.phase != .active) return null;
    var fragment_last: u8 = 0;
    for (frame.hits[0..frame.hit_count]) |*record| {
        fragment_last = @max(fragment_last, record.fragment);
    }
    return fragment_last;
}

fn handlerName(record: *const records.HitRecord) []const u8 {
    return if (record.on_click != index_none) "click" else "key";
}

/// Where a bound text slice points: outside every text pool (app-owned or static bytes),
/// into the text range of a live engine, or into the text range of a released slot.
pub const BoundText = union(enum) {
    outside,
    live: struct { kind: text_engine.Kind, slot: u32, id: ElementId },
    released: struct { kind: text_engine.Kind, slot: u32 },
};

pub fn boundText(window: *const Window, bytes: []const u8) BoundText {
    if (window.inputs.textSlotOf(bytes)) |slot| return slotState(&window.inputs, .input, slot);
    if (window.areas_reserved) {
        if (window.areas.textSlotOf(bytes)) |slot| return slotState(&window.areas, .area, slot);
    }
    if (window.editors_reserved) {
        if (window.editors.textSlotOf(bytes)) |slot| {
            return slotState(&window.editors, .editor, slot);
        }
    }
    return .outside;
}

fn slotState(pool: anytype, comptime kind: text_engine.Kind, slot: u32) BoundText {
    assert(slot < pool.slab.slotCount());
    const meta = &pool.slab.meta[slot];
    if (!meta.in_use) return .{ .released = .{ .kind = kind, .slot = slot } };
    assert(meta.id.isKeyed());
    return .{ .live = .{ .kind = kind, .slot = slot, .id = meta.id } };
}

/// A handler may have no visible effect, or another event may undo it in the same drain.
/// Check the displayed frame at dispatch, even while the closing frame is in flight.
/// One bounded hit scan per modal delivery, no history or allocation. Jobs, video and
/// file completions have no element; a button bound to app state still has its own id.
pub fn check_modal_delivery(
    frame: *const records.Frame,
    id: ElementId,
    delivery: window_mod.ModalDelivery,
) void {
    assert(frame.modal_hit_start <= frame.hit_count);
    if (frame.modal_hit_start == 0 or id == .root) return;
    const index = findHit(frame, id) orelse std.debug.panic(
        "vopr: frame {d}: {t} target {x} missing during modal delivery",
        .{ frame.frame_number, delivery, @backingInt(id) },
    );
    assert(frame.hits[index].id == id);
    if (index < frame.modal_hit_start) {
        std.debug.panic("vopr: frame {d}: {t} target {x} on record {d} behind modal start {d}", .{
            frame.frame_number, delivery, @backingInt(id), index, frame.modal_hit_start,
        });
    }
}

/// Only the target must be above the modal floor. Its structural ancestors can be below it.
pub fn checkFocusLive(window: *Window) void {
    assert(window.phase == .idle);
    if (window.frame_in_flight.load(.acquire)) return;
    if (window.awaiting_flip or window.render_requested) return;
    checkHoverLive(window);
    checkA11yFocusLive(window);
    const frame = window.rendered();
    if (frame.modal_hit_start > 0) {
        for ([_]ElementId{ window.capture.id, window.scroll_drag }) |id| {
            const target = findHit(frame, id) orelse continue;
            if (target < frame.modal_hit_start) {
                std.debug.panic("vopr: frame {d}: capture {x} behind modal start {d}", .{
                    frame.frame_number, @backingInt(id), frame.modal_hit_start,
                });
            }
        }
    }
    if (window.focus == .root) return;
    const index = findHit(frame, window.focus) orelse std.debug.panic(
        "vopr: frame {d}: focus {x} is not in the rendered frame",
        .{ frame.frame_number, @backingInt(window.focus) },
    );
    const record = &frame.hits[index];
    const takes_focus = record.focusable or window.isKeyboardDropTarget(record.id);
    if (!takes_focus or index < frame.modal_hit_start) {
        std.debug.panic("vopr: frame {d}: focus {x} is on record {d}, which takes focus " ++
            "{}, under a modal starting at {d}", .{
            frame.frame_number,    @backingInt(window.focus), index, takes_focus,
            frame.modal_hit_start,
        });
    }
}

/// A screen reader announces the node marked focused, and keys go to `window.focus`; once
/// the window is idle on its rendered frame the two must name the same element. Focus
/// moved after emit without a rebuild leaves the old node marked.
fn checkA11yFocusLive(window: *const Window) void {
    const frame = window.rendered();
    assert(frame.a11y_count <= frame.a11y.len);
    for (frame.a11y[0..frame.a11y_count], 0..) |*node, index| {
        const focused = node.id != .root and node.id == window.focus;
        if (node.state.focused != focused) {
            std.debug.panic("vopr: frame {d}: accessibility node {d} ({x}) is marked " ++
                "focused {}, but the window's focus is {x}", .{
                frame.frame_number, index,                     @backingInt(node.id),
                node.state.focused, @backingInt(window.focus),
            });
        }
    }
}

fn checkHoverLive(window: *const Window) void {
    const frame = window.rendered();
    assert(window.hover_len <= window.hover_path.len);
    assert(frame.modal_hit_start <= frame.hit_count);
    if (window.hover_len == 0) return;
    const target = findHit(frame, window.hover_path[0]) orelse frame.hit_count;
    if (target < frame.modal_hit_start or target == frame.hit_count) {
        std.debug.panic("vopr: frame {d}: hovered {x} is record {d}, not one at or above " ++
            "the modal start {d}", .{
            frame.frame_number,    @backingInt(window.hover_path[0]), target,
            frame.modal_hit_start,
        });
    }
    // Ancestors behind a modal stay hovered, as a dialog's opener contains the dialog.
    var index = target;
    for (window.hover_path[0..window.hover_len], 0..) |id, position| {
        if (index == index_none or frame.hits[index].id != id) {
            std.debug.panic("vopr: frame {d}: hover path entry {d} ({x}) is not the " ++
                "parent chain of record {d}", .{
                frame.frame_number, position, @backingInt(id), target,
            });
        }
        index = frame.hits[index].parent;
    }
    if (index != index_none) {
        std.debug.panic("vopr: frame {d}: hover path of {d} stops at record {d}, which " ++
            "has a parent", .{ frame.frame_number, window.hover_len, index });
    }
}

/// Each simulator reserves two paths of at most 128 ids (2 KiB) plus scalar state. No
/// frame copy: scan the two existing buffers once in order, bounded by hit and node
/// capacities, each hit's action range and four text ranges per node. No I/O on success.
pub const RebuildBaseline = struct {
    frame_number: u64,
    focus: ElementId,
    focus_visible: bool,
    focus_len: u32,
    focus_path: [box_depth_ceiling]ElementId,
    press_len: u32,
    press_path: [box_depth_ceiling]ElementId,
    scroll_drag: ElementId,
    pointer_capture: window_mod.Capture,
    drag: window_mod.Drag,

    /// Call with the window idle, its last frame flipped, and before requesting the
    /// rebuild.
    pub fn capture(self: *RebuildBaseline, window: *const Window) void {
        assert(window.phase == .idle);
        assert(!window.awaiting_flip);
        assert(!window.render_requested);
        assert(window.focus_len <= self.focus_path.len);
        assert(window.press_len <= self.press_path.len);
        self.frame_number = window.rendered().frame_number;
        self.focus = window.focus;
        self.focus_visible = window.focus_visible;
        self.focus_len = window.focus_len;
        @memcpy(self.focus_path[0..window.focus_len], window.focus_path[0..window.focus_len]);
        self.press_len = window.press_len;
        @memcpy(self.press_path[0..window.press_len], window.press_path[0..window.press_len]);
        self.scroll_drag = window.scroll_drag;
        self.pointer_capture = window.capture;
        self.drag = window.drag;
    }
};

/// The first behavioral difference between a frame and its stable rebuild.
pub const Difference = struct {
    frame_number_before: u64,
    frame_number_after: u64,
    subject: Subject,
    /// Record or path position, or `index_none` when the subject is a single value.
    index: u32,
    /// The element the differing record or node belongs to, or `.root`.
    id: ElementId,
    /// The differing field, or empty when the subject is compared whole.
    field: []const u8,
    before: Value,
    after: Value,

    pub const Subject = enum {
        focus,
        focus_visible,
        focus_path,
        press_path,
        scroll_drag,
        pointer_capture,
        drag,
        viewport,
        modal_hit_start,
        modal_fragment,
        hit_count,
        hit,
        action_id,
        a11y_count,
        a11y,
        ime,
    };

    pub const Value = struct {
        bytes: [difference_value_bytes_max]u8,
        len: u32,

        pub fn of(value: anytype) Value {
            var result: Value = .{ .bytes = undefined, .len = 0 };
            var writer: std.Io.Writer = .fixed(&result.bytes);
            // A full buffer cuts the value short; the subject and field still locate it.
            const format = if (@TypeOf(value) == []const u8) "{q}" else "{any}";
            writer.print(format, .{value}) catch {
                assert(writer.end == result.bytes.len);
                @memcpy(result.bytes[result.bytes.len - 3 ..], "...");
            };
            assert(writer.end <= result.bytes.len);
            result.len = @intCast(writer.end);
            return result;
        }

        pub fn slice(self: *const Value) []const u8 {
            assert(self.len <= self.bytes.len);
            return self.bytes[0..self.len];
        }
    };
};

/// Call after presentation but before the flip, while `rendered()` still holds the
/// baseline frame and `built()` holds the rebuild.
/// Returns the first difference, comparing window state before frame content so that a
/// wrong focus target is reported as focus rather than as the accessibility state it
/// also changes. Announcements are transient and differ by design; handler payloads hold
/// pointers, so handlers are compared by table index and action id instead.
pub fn stableRebuildDifference(window: *Window, baseline: *const RebuildBaseline) ?Difference {
    assert(window.phase == .idle);
    assert(window.awaiting_flip);
    assert(!window.frame_in_flight.load(.acquire));
    const before = window.rendered();
    const after: *const records.Frame = window.built();
    assert(before.frame_number == baseline.frame_number);
    assert(after.frame_number > before.frame_number);
    checkGeometry(after);
    const context: Context = .{ .before = before, .after = after };
    if (windowDifference(context, window, baseline)) |difference| return difference;
    if (layoutDifference(context)) |difference| return difference;
    if (hitsDifference(context)) |difference| return difference;
    return a11yDifference(context);
}

const Location = struct {
    index: u32 = index_none,
    id: ElementId = .root,
    field: []const u8 = "",
};

const Context = struct {
    before: *const records.Frame,
    after: *const records.Frame,

    // Compare only active fields, never padding. Drag and drop type ids encode addresses
    // of static type names. Text ranges belong to different frame buffers.
    fn fields(
        self: Context,
        subject: Difference.Subject,
        location: Location,
        before: anytype,
        after: @TypeOf(before),
    ) ?Difference {
        const T = @TypeOf(before.*);
        inline for (@typeInfo(T).@"struct".field_names) |name| {
            var at = location;
            at.field = name;
            const a = @field(before, name);
            const b = @field(after, name);
            if (@TypeOf(a) == records.TextRange) {
                const left = self.before.text(a) orelse "";
                const right = self.after.text(b) orelse "";
                if (!std.mem.eql(u8, left, right)) return self.differ(subject, at, left, right);
            } else if (comptime std.mem.eql(u8, name, "drag_type") or
                std.mem.eql(u8, name, "drop_type") or std.mem.eql(u8, name, "type_id"))
            {
                const left = if (a == 0) "" else internals.handler.typeName(a);
                const right = if (b == 0) "" else internals.handler.typeName(b);
                if (!std.mem.eql(u8, left, right)) return self.differ(subject, at, left, right);
            } else if (!std.meta.eql(a, b)) {
                return self.differ(subject, at, a, b);
            }
        }
        return null;
    }

    fn differ(
        self: Context,
        subject: Difference.Subject,
        location: Location,
        before: anytype,
        after: @TypeOf(before),
    ) Difference {
        return .{
            .frame_number_before = self.before.frame_number,
            .frame_number_after = self.after.frame_number,
            .subject = subject,
            .index = location.index,
            .id = location.id,
            .field = location.field,
            .before = .of(before),
            .after = .of(after),
        };
    }
};

fn windowDifference(
    context: Context,
    window: *const Window,
    baseline: *const RebuildBaseline,
) ?Difference {
    assert(window.focus_len <= window.focus_path.len);
    assert(window.press_len <= window.press_path.len);
    if (window.focus != baseline.focus) {
        return context.differ(.focus, .{}, baseline.focus, window.focus);
    }
    if (window.focus_visible != baseline.focus_visible) {
        return context.differ(.focus_visible, .{}, baseline.focus_visible, window.focus_visible);
    }
    const focus_before = baseline.focus_path[0..baseline.focus_len];
    const focus_after = window.focus_path[0..window.focus_len];
    if (pathDifference(focus_before, focus_after)) |position| {
        return context.differ(.focus_path, .{ .index = position }, focus_before, focus_after);
    }
    const press_before = baseline.press_path[0..baseline.press_len];
    const press_after = window.press_path[0..window.press_len];
    if (pathDifference(press_before, press_after)) |position| {
        return context.differ(.press_path, .{ .index = position }, press_before, press_after);
    }
    if (window.scroll_drag != baseline.scroll_drag) {
        return context.differ(.scroll_drag, .{}, baseline.scroll_drag, window.scroll_drag);
    }
    if (context.fields(.pointer_capture, .{}, &baseline.pointer_capture, &window.capture)) |diff| {
        return diff;
    }
    return context.fields(.drag, .{}, &baseline.drag, &window.drag);
}

fn pathDifference(before: []const ElementId, after: []const ElementId) ?u32 {
    assert(before.len <= box_depth_ceiling);
    assert(after.len <= box_depth_ceiling);
    const shorter = @min(before.len, after.len);
    for (before[0..shorter], after[0..shorter], 0..) |id_before, id_after, position| {
        if (id_before != id_after) return @intCast(position);
    }
    if (before.len != after.len) return @intCast(shorter);
    return null;
}

fn layoutDifference(context: Context) ?Difference {
    const before = context.before;
    const after = context.after;
    inline for (.{ "viewport_width", "viewport_height", "scale_factor" }) |name| {
        const a = @field(before, name);
        const b = @field(after, name);
        if (a != b) return context.differ(.viewport, .{ .field = name }, a, b);
    }
    if (before.modal_hit_start != after.modal_hit_start) {
        return context.differ(.modal_hit_start, .{}, before.modal_hit_start, after.modal_hit_start);
    }
    if (before.modal_fragment != after.modal_fragment) {
        return context.differ(.modal_fragment, .{}, before.modal_fragment, after.modal_fragment);
    }
    if (!std.meta.eql(before.ime, after.ime)) {
        return context.differ(.ime, .{}, before.ime, after.ime);
    }
    return null;
}

/// Hit records in order, field by field. Handler fields are indices into the frame's
/// handler table, which a deterministic build fills in the same order, so equal indices
/// mean the same handler slot; the action ids in each record's range name the action.
fn hitsDifference(context: Context) ?Difference {
    const before = context.before;
    const after = context.after;
    if (before.hit_count != after.hit_count) {
        return context.differ(.hit_count, .{}, before.hit_count, after.hit_count);
    }
    for (before.hits[0..before.hit_count], after.hits[0..after.hit_count], 0..) |*a, *b, index| {
        const location: Location = .{ .index = @intCast(index), .id = a.id };
        if (context.fields(.hit, location, a, b)) |diff| return diff;
        assert(a.actions_start <= before.handler_count);
        assert(a.actions_len <= before.handler_count - a.actions_start);
        assert(b.actions_start <= after.handler_count);
        assert(b.actions_len <= after.handler_count - b.actions_start);
        const actions_before = before.action_ids[a.actions_start..][0..a.actions_len];
        const actions_after = after.action_ids[b.actions_start..][0..b.actions_len];
        for (actions_before, actions_after) |left, right| {
            if (left != right) return context.differ(.action_id, location, left, right);
        }
    }
    return null;
}

/// Accessibility nodes in order. Text ranges are offsets into each frame's own text
/// storage, so names, values, links and descriptions are compared by their bytes.
fn a11yDifference(context: Context) ?Difference {
    const before = context.before;
    const after = context.after;
    if (before.a11y_count != after.a11y_count) {
        return context.differ(.a11y_count, .{}, before.a11y_count, after.a11y_count);
    }
    for (before.a11y[0..before.a11y_count], after.a11y[0..after.a11y_count], 0..) |*a, *b, index| {
        const location: Location = .{ .index = @intCast(index), .id = a.id };
        if (context.fields(.a11y, location, a, b)) |diff| return diff;
    }
    return null;
}

fn within(inner: records.Rect, outer: records.Rect) bool {
    assert(inner.width >= 0);
    assert(outer.width >= 0);
    if (inner.width == 0 or inner.height == 0) return true;
    if (inner.x < outer.x - bounds_slop_px) return false;
    if (inner.y < outer.y - bounds_slop_px) return false;
    if (inner.x + inner.width > outer.x + outer.width + bounds_slop_px) return false;
    return inner.y + inner.height <= outer.y + outer.height + bounds_slop_px;
}

const testing = std.testing;
const tick = internals.tick;
const NullRenderer = gooey.testing.NullRenderer;
const backend = internals.backend;
const ui = gooey.ui;

const settle_tick_count_max: u32 = 16;
const frame_interval_ns: u64 = 16_666_667;

const TwoButtonState = struct {
    press_count: u32 = 0,

    fn press(self: *TwoButtonState) void {
        self.press_count += 1;
    }
};

const TwoButtonApp = gooey.App(TwoButtonState, twoButtonRender, .{
    .title = "Two buttons",
    .width = 200,
    .height = 100,
    .limits = .nano,
});

/// Two focusable buttons that draw the same whichever holds pointer focus: focus without a
/// ring paints nothing, so moving it is invisible in the dump.
fn twoButtonRender(cx: *gooey.Cx) void {
    cx.render(ui.box(.{ .style = .{
        .direction = .row,
        .width = .{ .grow = 1 },
        .height = .{ .grow = 1 },
        .gap = 8,
        .padding = .all(8),
    } }, .{
        twoButton(cx, "minus", "-"),
        twoButton(cx, "plus", "+"),
    }));
}

fn twoButton(
    cx: *gooey.Cx,
    comptime key: []const u8,
    comptime label: []const u8,
) ui.Box.Element(@TypeOf(.{})) {
    return ui.box(.{
        .key = .{ .name = key },
        .style = .{
            .width = .{ .fixed = 40 },
            .height = .{ .fixed = 40 },
            .background = .{ .rgba = .rgb(0.2, 0.4, 0.8) },
        },
        .focusable = true,
        .on_click = cx.on(TwoButtonState.press, .{}),
        .a11y = .{ .role = .button, .label = label },
    }, .{});
}

/// The app beside a null renderer, so each present leaves the same dump the VOPR hashes.
const TwoButtonDriver = struct {
    app: TwoButtonApp,
    renderer: NullRenderer,
    baseline: RebuildBaseline,
    dump: [gooey.testing.test_backend.null_renderer_dump_bytes_max]u8,
    now_ns: u64,
    minus: ElementId,
    plus: ElementId,

    /// Starts the app and presses "-" with the pointer, so it holds focus without a ring.
    fn initInPlace(self: *TwoButtonDriver) !void {
        try self.app.initHeadless(testing.allocator, testing.io, .{ .scale_factor = 1 });
        errdefer self.app.deinitHeadless();
        const limits = backend.RenderLimits.fromResourceLimits(&TwoButtonApp.limits_reserved);
        const surface: backend.Surface = .{
            .native = null,
            .size_px = .{ .width = TwoButtonApp.width, .height = TwoButtonApp.height },
            .scale_factor = 1,
        };
        try self.renderer.initInPlace(&surface, &limits);
        errdefer self.renderer.deinit();
        const atlas = self.app.resources.text_system.getAtlas();
        self.renderer.observeGlyphAtlas(.{ .pixels = atlas.getData(), .size = atlas.size });
        self.app.window.presenter = .{ .context = &self.renderer, .draw = present };
        self.now_ns = 0;
        self.settle();
        self.minus = buttonNamed(self.app.window.rendered(), "-");
        self.plus = buttonNamed(self.app.window.rendered(), "+");
        assert(self.minus != self.plus);
        self.pressPointer(self.minus);
        try testing.expectEqual(self.minus, self.app.window.focus);
        try testing.expect(!self.app.window.focus_visible);
        try testing.expectEqual(@as(u32, 1), self.app.state.press_count);
    }

    fn deinit(self: *TwoButtonDriver) void {
        self.renderer.deinit();
        self.app.deinitHeadless();
    }

    fn pressPointer(self: *TwoButtonDriver, id: ElementId) void {
        const frame = self.app.window.rendered();
        const bounds = frame.hits[findHit(frame, id).?].bounds;
        assert(bounds.width > 0);
        assert(bounds.height > 0);
        const mouse: gooey.input.MouseEvent = .{
            .position = .{ .x = bounds.x + bounds.width / 2, .y = bounds.y + bounds.height / 2 },
            .button = .left,
            .click_count = 1,
            .modifiers = .{},
        };
        self.app.window.queue.push(.{ .input = .{ .mouse_down = mouse } });
        self.app.window.queue.push(.{ .input = .{ .mouse_up = mouse } });
        self.settle();
    }

    /// Ticks until the window is idle with its last frame flipped.
    fn settle(self: *TwoButtonDriver) void {
        const window = &self.app.window;
        var round: u32 = 0;
        while (round < settle_tick_count_max) : (round += 1) {
            self.now_ns += frame_interval_ns;
            self.app.tick(self.now_ns);
            if (!window.render_requested and window.queue.count == 0) break;
        }
        assert(round < settle_tick_count_max);
        assert(!window.awaiting_flip);
    }

    /// Rebuilds the idle frame with no input and no clock advance, as the VOPR's stable
    /// rebuild does, after `retarget` optionally moves focus as a defective build would.
    /// Requires an identical dump and returns the semantic difference.
    fn rebuild(self: *TwoButtonDriver, options: struct { retarget: ?ElementId }) !?Difference {
        const window = &self.app.window;
        const before = self.renderer.frameDump();
        try testing.expect(before.len > 0);
        const dump_before = self.dump[0..before.len];
        @memcpy(dump_before, before);
        self.baseline.capture(window);
        if (options.retarget) |id| window.focus = id;
        window.render_requested = true;
        try testing.expect(tick.tickMain(&self.app, window, self.now_ns));
        tick.presentBuilt(window);
        try testing.expectEqualStrings(dump_before, self.renderer.frameDump());
        checkFrame(window, window.built());
        return stableRebuildDifference(window, &self.baseline);
    }
};

fn present(
    context: *anyopaque,
    packed_frame: *const backend.PackedFrame,
    frame: *const records.Frame,
    clear: records.Color,
) void {
    const renderer: *NullRenderer = @ptrCast(@alignCast(context));
    assert(frame.scale_factor > 0);
    const viewport = backend.Viewport.fromLogical(
        frame.viewport_width,
        frame.viewport_height,
        frame.scale_factor,
    );
    renderer.draw(packed_frame, viewport, clear);
}

fn buttonNamed(frame: *const records.Frame, name: []const u8) ElementId {
    assert(name.len > 0);
    assert(frame.a11y_count <= frame.a11y.len);
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role != .button) continue;
        if (std.mem.eql(u8, frame.text(node.name) orelse "", name)) return node.id;
    }
    std.debug.panic("no button named {s} in frame {d}", .{ name, frame.frame_number });
}

// Goal: a rebuild that moves pointer focus to another focusable button fails as a focus
// difference although it draws the same dump. Method: focus "-" by a press, rebuild with
// focus moved to "+", require equal dumps, then show that the frame and live focus checks
// the VOPR already ran accept the wrong target, so only this comparison catches it.
test "a stable rebuild with a wrong focus target fails although its paint matches" {
    const driver = try testing.allocator.create(TwoButtonDriver);
    defer testing.allocator.destroy(driver);
    try driver.initInPlace();
    defer driver.deinit();

    const difference = (try driver.rebuild(.{ .retarget = driver.plus })) orelse
        return error.NotDetected;
    try testing.expectEqual(Difference.Subject.focus, difference.subject);
    const minus = Difference.Value.of(driver.minus);
    const plus = Difference.Value.of(driver.plus);
    try testing.expectEqualStrings(minus.slice(), difference.before.slice());
    try testing.expectEqualStrings(plus.slice(), difference.after.slice());
    driver.settle();
    try testing.expectEqual(driver.plus, driver.app.window.focus);
    checkFrame(&driver.app.window, driver.app.window.rendered());
    checkFocusLive(&driver.app.window);
}

// Goal: the control. The same app, focus and rebuild without the retarget compares equal,
// so the failure above comes from the wrong target alone.
test "a stable rebuild that keeps its focus target passes" {
    const driver = try testing.allocator.create(TwoButtonDriver);
    defer testing.allocator.destroy(driver);
    try driver.initInPlace();
    defer driver.deinit();

    try testing.expect(try driver.rebuild(.{ .retarget = null }) == null);
    driver.settle();
    try testing.expectEqual(driver.minus, driver.app.window.focus);
}

// Mutate only the new buffer between presentation and flip. Moving the same label and
// emitting a one-shot announcement are harmless; changing the label, order or capture is not.
test "a stable rebuild compares interaction values independently of frame storage" {
    const driver = try testing.allocator.create(TwoButtonDriver);
    defer testing.allocator.destroy(driver);
    try driver.initInPlace();
    defer driver.deinit();

    try testing.expect(try driver.rebuild(.{ .retarget = null }) == null);
    const window = &driver.app.window;
    const frame = window.built();
    const baseline = &driver.baseline;
    const name = &frame.a11y[0].name;
    const offset = name.offset;
    name.* = frame.copyText("-");
    try testing.expect(name.offset != offset);
    frame.announcements.push("Changed", .polite, frame.frame_number);
    try testing.expect(stableRebuildDifference(window, baseline) == null);

    frame.text_bytes[name.offset] = '+';
    const label = stableRebuildDifference(window, baseline).?;
    try testing.expectEqual(Difference.Subject.a11y, label.subject);
    try testing.expectEqualStrings("name", label.field);
    frame.text_bytes[name.offset] = '-';

    const minus = findHit(frame, driver.minus).?;
    const plus = findHit(frame, driver.plus).?;
    std.mem.swap(records.HitRecord, &frame.hits[minus], &frame.hits[plus]);
    const order = stableRebuildDifference(window, baseline).?;
    try testing.expectEqual(Difference.Subject.hit, order.subject);
    try testing.expectEqualStrings("id", order.field);
    std.mem.swap(records.HitRecord, &frame.hits[minus], &frame.hits[plus]);

    window.capture.id = driver.plus;
    const capture = stableRebuildDifference(window, baseline).?;
    try testing.expectEqual(Difference.Subject.pointer_capture, capture.subject);
    window.capture = .none;
    frame.modal_hit_start = plus;
    try testing.expectEqual(driver.plus, vopr_frame.nextTabStop(frame, driver.minus, false));
    try testing.expectEqual(driver.plus, vopr_frame.nextTabStop(frame, driver.minus, true));
    frame.modal_hit_start = 0;
    try testing.expect(stableRebuildDifference(window, baseline) == null);
}

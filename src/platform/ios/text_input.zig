//! The UIView's UITextInput protocol. UIKit reads the main-thread mirror synchronously;
//! edits go through core's bounded input queue and are reconciled after its next drain.

const std = @import("std");
const objc = @import("objc");
const uikit = @import("uikit.zig");
const objects = @import("text_objects.zig");
const offsets = @import("text_offsets.zig");
const Document = @import("text_document.zig").Document;
const input = @import("../../input/events.zig");
const Window = @import("../../core/window.zig").Window;
const WakeService = @import("../../core/window.zig").WakeService;
const Query = @import("../../core/router.zig").Query;
const text_geometry = @import("text_geometry.zig");
const actions = @import("../../core/actions.zig");
const clipboard = @import("../../core/clipboard.zig");

const assert = std.debug.assert;
const Id = objc.c.id;
const Sel = objc.c.SEL;
const NSRange = extern struct { location: c_ulong, length: c_ulong };
const ns_utf8_encoding: c_ulong = 4;

var bound: ?*State = null;

pub const static_reserved_bytes = @sizeOf(@TypeOf(bound));

pub const State = struct {
    view: objc.Object,
    core: *Window,
    wake: WakeService,
    document: Document,
    ingress: []u8,
    layout_scratch: std.heap.FixedBufferAllocator,
    delegate: Id = null,
    tokenizer: Id,
    empty_array: Id,
    interaction: objc.Object,
    empty_menu: objc.Object,
    empty_press: objc.Object,
    marked_style: Id = null,
    selection_affinity: c_long = 0,
    notifying: bool = false,
    pending_edit: bool = false,

    pub fn initInPlace(
        self: *State,
        gpa: std.mem.Allocator,
        view: objc.Object,
        core: *Window,
        wake: WakeService,
    ) !void {
        assert(bound == null);
        assert(pthread_main_np() != 0);
        assert(view.value != null);
        assert(core.frame_number == 0);
        const text_bytes_max = core.clipboard_bytes.len;
        const preedit_bytes_max = core.limits.text.preedit_bytes_max;
        // Reuse the editor and event budgets so UIKit queries need no Gooey heap allocation.

        const committed = try gpa.alloc(u8, text_bytes_max);
        errdefer gpa.free(committed);

        const composed = try gpa.alloc(u8, text_bytes_max + preedit_bytes_max);
        errdefer gpa.free(composed);

        const ingress = try gpa.alloc(u8, core.limits.events.text_bytes_max);
        errdefer gpa.free(ingress);

        const scratch = try gpa.alloc(u8, core.text_scratch.len);
        errdefer gpa.free(scratch);

        const tokenizer_object = objc.getClass("UITextInputStringTokenizer").?
            .msgSend(objc.Object, "alloc", .{})
            .msgSend(Id, "initWithTextInput:", .{view.value});
        if (tokenizer_object == null) return error.TextTokenizerUnavailable;
        errdefer objc.c.objc_release(tokenizer_object);
        const interaction = objc.getClass("UITextInteraction").?.msgSend(
            objc.Object,
            "textInteractionForMode:",
            .{@as(c_long, 0)},
        );
        if (interaction.value == null) return error.TextInteractionUnavailable;
        const menu = objc.getClass("UIEditMenuInteraction").?.msgSend(objc.Object, "alloc", .{})
            .msgSend(objc.Object, "initWithDelegate:", .{@as(Id, null)});
        if (menu.value == null) return error.EditMenuUnavailable;
        defer menu.release();
        const press = objc.getClass("UILongPressGestureRecognizer").?
            .msgSend(objc.Object, "alloc", .{})
            .msgSend(objc.Object, "initWithTarget:action:", .{
            view.value, objc.sel("emptyTextLongPress:").value,
        });
        if (press.value == null) return error.LongPressUnavailable;
        defer press.release();
        self.* = .{
            .view = view,
            .core = core,
            .wake = wake,
            .document = .{ .committed = committed, .composed = composed },
            .ingress = ingress,
            .layout_scratch = .init(scratch),
            .tokenizer = tokenizer_object,
            .empty_array = objc.getClass("NSArray").?.msgSend(Id, "new", .{}),
            .interaction = interaction,
            .empty_menu = menu,
            .empty_press = press,
        };
        assert(self.empty_array != null);
        bound = self;
        self.bindInteractions();
    }

    fn bindInteractions(self: *State) void {
        const view = self.view;
        assert(bound == self);
        assert(view.value != null);
        self.interaction.msgSend(void, "setTextInput:", .{view.value});
        self.interaction.msgSend(void, "setDelegate:", .{view.value});
        view.msgSend(void, "addInteraction:", .{self.interaction.value});
        self.empty_press.msgSend(void, "setDelegate:", .{view.value});
        view.msgSend(void, "addGestureRecognizer:", .{self.empty_press.value});
        view.msgSend(void, "addInteraction:", .{self.empty_menu.value});
    }

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        assert(bound == self);
        assert(!self.notifying);
        self.view.msgSend(void, "removeGestureRecognizer:", .{self.empty_press.value});
        self.view.msgSend(void, "removeInteraction:", .{self.empty_menu.value});
        self.view.msgSend(void, "removeInteraction:", .{self.interaction.value});
        bound = null;
        objc_destroyWeak(&self.delegate);
        objc.c.objc_release(self.tokenizer);
        objc.c.objc_release(self.empty_array);
        objc.c.objc_release(self.marked_style);
        gpa.free(self.layout_scratch.buffer);
        gpa.free(self.ingress);
        gpa.free(self.document.composed);
        gpa.free(self.document.committed);
    }

    pub fn sync(self: *State) void {
        assert(self.core.phase == .idle);
        assert(!self.notifying);
        const query: Query = .{ .window = self.core };
        const incoming = query.imeDocument();
        const source = if (incoming) |*document| document else null;
        const pending = self.pending_edit;
        self.pending_edit = false;
        if (self.document.snapshotMatches(source, pending)) return;
        const next_owner = if (source) |doc| doc.owner else .root;
        const owner_changed = self.document.owner != next_owner;
        const text_changed = if (source) |doc|
            doc.owner != self.document.owner or doc.revision != self.document.revision or
                doc.preedit.len != 0 or self.document.mark != null or (pending and
                !std.mem.eql(u8, self.document.committed[0..self.document.len], doc.bytes))
        else
            self.document.owner != .root;
        self.notifying = true;
        defer self.notifying = false;
        const delegate = objc.Object.fromId(objc_loadWeakRetained(&self.delegate));
        defer delegate.release();
        if (delegate.value != null) {
            if (text_changed) delegate.msgSend(void, "textWillChange:", .{self.view.value});
            delegate.msgSend(void, "selectionWillChange:", .{self.view.value});
        }
        self.document.sync(source);
        if (owner_changed) self.empty_menu.msgSend(void, "dismissMenu", .{});
        if (delegate.value != null) {
            if (text_changed) delegate.msgSend(void, "textDidChange:", .{self.view.value});
            delegate.msgSend(void, "selectionDidChange:", .{self.view.value});
        }
    }

    pub fn insert(self: *State, value: []const u8) void {
        assert(self.core.phase == .idle);
        if (self.document.owner == .root or self.notifying) return;
        self.replace(self.document.selection, value, self.document.mark == null);
    }

    pub fn delete(self: *State) void {
        if (self.document.owner == .root or self.notifying) return;
        if (self.document.marked()) |mark| {
            const selected = self.document.selected();
            assert(mark.start <= selected.start);
            assert(selected.end <= mark.end);
            const text = self.document.text()[mark.start..mark.end];
            const range = backspaceRange(text, .{
                .start = selected.start - mark.start,
                .end = selected.end - mark.start,
            }) orelse return;
            const tail = text[range.end..];
            const len = range.start + tail.len;
            assert(len < text.len);
            assert(len <= self.ingress.len);
            @memcpy(self.ingress[0..range.start], text[0..range.start]);
            @memcpy(self.ingress[range.start..len], tail);
            const caret = offsets.toUnits(text, range.start);
            self.setMark(self.ingress[0..len], .{ .start = caret, .end = caret });
            return;
        }
        const range = backspaceRange(self.document.text(), self.document.selection) orelse return;
        self.replace(range, "", true);
    }

    pub fn setMark(self: *State, value: []const u8, units: offsets.Range) void {
        assert(self.core.phase == .idle);
        assert(units.start <= units.end);
        if (self.document.owner == .root or self.notifying) return;
        const bytes_max = self.core.limits.text.preedit_bytes_max;
        const kept = value[0..clipboard.prefixFitting(value, bytes_max)];
        self.document.setMark(kept, units);
        self.push(.{ .composition = .{ .text = kept, .owner = self.document.owner } });
    }

    pub fn unmark(self: *State) void {
        if (self.notifying) return;
        const mark = self.document.marked() orelse return;
        const bytes = self.document.text()[mark.start..mark.end];
        assert(bytes.len <= self.ingress.len);
        @memcpy(self.ingress[0..bytes.len], bytes);
        self.replace(self.document.selection, self.ingress[0..bytes.len], false);
    }

    fn replace(self: *State, range: offsets.Range, value: []const u8, typing: bool) void {
        assert(range.start <= range.end);
        assert(self.document.owner.isKeyed());
        var edit = self.document.replace(range, value) orelse return;
        edit.typing = typing;
        self.push(.{ .text_edit = edit });
    }

    fn select(self: *State, range: offsets.Range) void {
        assert(range.start <= range.end);
        if (self.document.marked()) |mark| {
            if (range.start >= mark.start and range.end <= mark.end) {
                self.document.mark.?.selected = range;
                return;
            }
            self.unmark();
        }
        if (range.end > self.document.len) return;
        if (!offsets.isBoundary(self.document.text(), range.start)) return;
        if (!offsets.isBoundary(self.document.text(), range.end)) return;
        if (std.meta.eql(self.document.selection, range)) return;
        self.document.selection = range;
        self.push(.{ .text_edit = .{
            .owner = self.document.owner,
            .revision = self.document.revision,
            .range = .{ .start = range.start, .end = range.end },
        } });
    }

    fn push(self: *State, event: input.InputEvent) void {
        assert(self.core.phase == .idle);
        assert(!self.notifying);
        const queue = &self.core.queue;
        assert(queue.text_len <= queue.text_bytes.len);
        const bytes = switch (event) {
            .composition => |composition| composition.text.len,
            .text_edit => |edit| if (edit.replacement) |value| value.len else 0,
            else => unreachable,
        };
        if (bytes > queue.text_bytes.len - queue.text_len) std.debug.panic(
            "iOS text event queue: capacity {d} bytes, {d} used, {d} requested (frame {d})",
            .{ queue.text_bytes.len, queue.text_len, bytes, self.core.frame_number },
        );
        queue.push(.{ .input = event });
        self.pending_edit = true;
        self.wake.wake(self.wake.context);
    }
};

fn backspaceRange(text: []const u8, selection: offsets.Range) ?offsets.Range {
    assert(offsets.isBoundary(text, selection.start));
    assert(offsets.isBoundary(text, selection.end));
    if (selection.start != selection.end) return selection;
    if (selection.start == 0) return null;
    const min = selection.start -| 4;
    var start = selection.start - 1;
    while (start > min and !offsets.isBoundary(text, start)) start -= 1;
    assert(offsets.isBoundary(text, start));
    return .{ .start = start, .end = selection.end };
}

pub fn register(view_class: objc.Class) void {
    objects.register();
    const protocol = objc.getProtocol("UITextInput").?;
    assert(objc.c.class_addProtocol(view_class.value, protocol.value) != 0);
    registerDocumentMethods(view_class);
    registerPositionMethods(view_class);
    assert(view_class.addMethod("interactionShouldBegin:atPoint:", interactionShouldBegin));
    assert(view_class.addMethod("gestureRecognizerShouldBegin:", emptyPressShouldBegin));
    assert(view_class.addMethod("emptyTextLongPress:", emptyTextLongPress));
    assert(view_class.addMethod("canPerformAction:withSender:", canPerformAction));
    inline for (edit_actions) |entry| {
        assert(view_class.addMethod(entry.name, performAction));
    }
}

const edit_actions = .{
    .{ .name = "cut:", .action = actions.cut },
    .{ .name = "copy:", .action = actions.copy },
    .{ .name = "paste:", .action = actions.paste },
    .{ .name = "selectAll:", .action = actions.select_all },
};

fn interactionShouldBegin(
    view: Id,
    _: Sel,
    interaction: Id,
    point: uikit.CGPoint,
) callconv(.c) objc.c.BOOL {
    const self = state(view) orelse return 0;
    assert(interaction != null);
    if (self.document.text().len == 0) return 0;
    return @intFromBool(insideText(self, point));
}

fn insideText(self: *State, point: uikit.CGPoint) bool {
    const geometry = geometryOf(self) orelse return false;
    const bounds = geometry.layout.viewport;
    // The initial tap and gestures outside the active text viewport still belong to Gooey.
    return point.x >= bounds.x and point.x < bounds.x + bounds.width and
        point.y >= bounds.y and point.y < bounds.y + bounds.height;
}

fn emptyPressShouldBegin(view: Id, _: Sel, recognizer: Id) callconv(.c) objc.c.BOOL {
    const self = state(view) orelse return 0;
    assert(recognizer != null);
    // UIView receives this callback for UIKit recognizers too, even without delegation.
    if (recognizer != self.empty_press.value) return 1;
    if (self.document.text().len != 0) return 0;
    if (pasteboardHasText(self) == 0) return 0;
    const point = self.empty_press.msgSend(uikit.CGPoint, "locationInView:", .{view});
    return @intFromBool(insideText(self, point));
}

// UITextInteraction can select words but does not present a menu for an empty document.
// That case has no selection or loupe to compete with a separate UIKit long press.
fn emptyTextLongPress(view: Id, _: Sel, recognizer: Id) callconv(.c) void {
    const self = state(view) orelse return;
    assert(recognizer == self.empty_press.value);
    if (self.empty_press.msgSend(c_long, "state", .{}) != 1) return; // Began.
    if (emptyPressShouldBegin(view, null, recognizer) == 0) return;
    const geometry = geometryOf(self) orelse return;
    const caret = geometry.caret(0);
    const point: uikit.CGPoint = .{ .x = caret.origin.x, .y = caret.origin.y };
    const config = objc.getClass("UIEditMenuConfiguration").?.msgSend(
        Id,
        "configurationWithIdentifier:sourcePoint:",
        .{ @as(Id, null), point },
    );
    assert(config != null);
    self.empty_menu.msgSend(void, "presentEditMenuWithConfiguration:", .{config});
}

fn canPerformAction(view: Id, _: Sel, selector: Sel, _: Id) callconv(.c) objc.c.BOOL {
    const self = state(view) orelse return 0;
    const range = self.document.selected();
    const text_len = self.document.text().len;
    if (self.document.owner == .root or self.document.mark != null) return 0;
    inline for (edit_actions) |entry| {
        if (selector == objc.sel(entry.name).value) {
            // UIKit asks before core has painted the selection it just set.
            return switch (entry.action) {
                actions.cut, actions.copy => @intFromBool(range.start < range.end),
                actions.select_all => @intFromBool(text_len > 0 and
                    (range.start != 0 or range.end != text_len)),
                actions.paste => pasteboardHasText(self),
                else => comptime unreachable,
            };
        }
    }
    return 0;
}

fn pasteboardHasText(self: *const State) objc.c.BOOL {
    const service = self.core.clipboard.service orelse return 0;
    const pasteboard = objc.Object.fromId(service.context);
    return @intFromBool(pasteboard.msgSend(bool, "hasStrings", .{}));
}

fn performAction(view: Id, selector: Sel, sender: Id) callconv(.c) void {
    const self = state(view) orelse return;
    if (canPerformAction(view, null, selector, sender) == 0) return;
    assert(self.core.phase == .idle);
    inline for (edit_actions) |entry| {
        if (selector == objc.sel(entry.name).value) {
            self.core.queue.push(.{ .action = .{ .action = entry.action, .arg = 0 } });
            self.wake.wake(self.wake.context);
            return;
        }
    }
    unreachable;
}

fn registerDocumentMethods(class: objc.Class) void {
    assert(class.addMethod("hasText", hasText));
    assert(class.addMethod("isEditable", isEditable));
    assert(class.addMethod("textInRange:", textInRange));
    assert(class.addMethod("replaceRange:withText:", replaceRange));
    assert(class.addMethod("selectedTextRange", selectedRange));
    assert(class.addMethod("setSelectedTextRange:", selectRange));
    assert(class.addMethod("markedTextRange", markedRange));
    assert(class.addMethod("setMarkedText:selectedRange:", setMarkedText));
    assert(class.addMethod("unmarkText", unmarkText));
    assert(class.addMethod("markedTextStyle", markedStyle));
    assert(class.addMethod("setMarkedTextStyle:", setMarkedStyle));
    assert(class.addMethod("inputDelegate", inputDelegate));
    assert(class.addMethod("setInputDelegate:", setInputDelegate));
    assert(class.addMethod("tokenizer", tokenizer));
    assert(class.addMethod("autocorrectionType", autocorrectionType));
    assert(class.addMethod("selectionAffinity", selectionAffinity));
    assert(class.addMethod("setSelectionAffinity:", setSelectionAffinity));
}

fn registerPositionMethods(class: objc.Class) void {
    assert(class.addMethod("beginningOfDocument", beginning));
    assert(class.addMethod("endOfDocument", end));
    assert(class.addMethod("textRangeFromPosition:toPosition:", rangeFrom));
    assert(class.addMethod("positionFromPosition:offset:", positionFrom));
    assert(class.addMethod("positionFromPosition:inDirection:offset:", positionInDirection));
    assert(class.addMethod("positionWithinRange:farthestInDirection:", farthest));
    assert(class.addMethod("characterRangeByExtendingPosition:inDirection:", extendCharacter));
    assert(class.addMethod("comparePosition:toPosition:", compare));
    assert(class.addMethod("offsetFromPosition:toPosition:", distance));
    assert(class.addMethod("baseWritingDirectionForPosition:inDirection:", writingDirection));
    assert(class.addMethod("setBaseWritingDirection:forRange:", setWritingDirection));
    assert(class.addMethod("caretRectForPosition:", caretRect));
    assert(class.addMethod("firstRectForRange:", firstRect));
    assert(class.addMethod("selectionRectsForRange:", selectionRects));
    assert(class.addMethod("closestPositionToPoint:", closest));
    assert(class.addMethod("closestPositionToPoint:withinRange:", closestInRange));
    assert(class.addMethod("characterRangeAtPoint:", characterAt));
}

fn state(view: Id) ?*State {
    assert(view != null);
    assert(pthread_main_np() != 0);
    const current = bound orelse return null;
    assert(current.view.value == view);
    return current;
}

fn isEditable(view: Id, _: Sel) callconv(.c) objc.c.BOOL {
    const self = state(view) orelse return 0;
    return @intFromBool(self.document.owner != .root);
}

fn hasText(view: Id, _: Sel) callconv(.c) objc.c.BOOL {
    const self = state(view) orelse return 0;
    return @intFromBool(self.document.text().len > 0);
}

fn autocorrectionType(view: Id, _: Sel) callconv(.c) c_long {
    const self = state(view) orelse return uikit.autocorrection_type_no;
    // A code editor accepts literal tokens, not autocorrected prose.
    return if (self.document.kind == .editor)
        uikit.autocorrection_type_no
    else
        uikit.autocorrection_type_yes;
}

fn textInRange(view: Id, _: Sel, range: Id) callconv(.c) Id {
    const self = state(view) orelse return null;
    const bytes = readRange(self, range) orelse return null;
    assert(bytes.start <= bytes.end);
    assert(bytes.end <= self.document.text().len);
    const text = self.document.text()[bytes.start..bytes.end];
    // UIKit may retain this string across edits, so Foundation owns an immutable copy.
    const string = objc.getClass("NSString").?.msgSend(objc.Object, "alloc", .{})
        .msgSend(Id, "initWithBytes:length:encoding:", .{ text.ptr, text.len, ns_utf8_encoding });
    assert(string != null);
    return objc_autorelease(string);
}

fn replaceRange(view: Id, _: Sel, object: Id, string: Id) callconv(.c) void {
    const self = state(view) orelse return;
    if (self.document.owner == .root or self.notifying) return;
    var range = readRange(self, object) orelse return;
    if (self.document.marked()) |mark| {
        if (std.meta.eql(mark, range)) {
            range = self.document.selection;
        } else {
            self.unmark();
            range = readRange(self, object) orelse return;
        }
    }
    self.replace(range, uikit.readText(string, self.ingress), false);
}

fn selectedRange(view: Id, _: Sel) callconv(.c) Id {
    const self = state(view) orelse return null;
    if (self.document.owner == .root) return null;
    return makeRange(self, self.document.selected());
}

fn selectRange(view: Id, _: Sel, range: Id) callconv(.c) void {
    const self = state(view) orelse return;
    if (self.document.owner == .root or self.notifying) return;
    self.select(readRange(self, range) orelse return);
}

fn markedRange(view: Id, _: Sel) callconv(.c) Id {
    const self = state(view) orelse return null;
    return makeRange(self, self.document.marked() orelse return null);
}

fn setMarkedText(view: Id, _: Sel, string: Id, selection: NSRange) callconv(.c) void {
    const self = state(view) orelse return;
    const start = std.math.cast(u32, selection.location) orelse std.math.maxInt(u32);
    const len = std.math.cast(u32, selection.length) orelse std.math.maxInt(u32);
    self.setMark(uikit.readText(string, self.ingress), .{ .start = start, .end = start +| len });
}

fn unmarkText(view: Id, _: Sel) callconv(.c) void {
    if (state(view)) |self| self.unmark();
}

fn markedStyle(view: Id, _: Sel) callconv(.c) Id {
    const self = state(view) orelse return null;
    return self.marked_style;
}

fn setMarkedStyle(view: Id, _: Sel, value: Id) callconv(.c) void {
    const self = state(view) orelse return;
    const copied = if (value == null) null else objc.Object.fromId(value).msgSend(Id, "copy", .{});
    objc.c.objc_release(self.marked_style);
    self.marked_style = copied;
}

fn inputDelegate(view: Id, _: Sel) callconv(.c) Id {
    const self = state(view) orelse return null;
    return objc_autorelease(objc_loadWeakRetained(&self.delegate));
}

fn setInputDelegate(view: Id, _: Sel, delegate: Id) callconv(.c) void {
    const self = state(view) orelse return;
    _ = objc_storeWeak(&self.delegate, delegate);
}

fn tokenizer(view: Id, _: Sel) callconv(.c) Id {
    const self = state(view) orelse return null;
    return self.tokenizer;
}

fn selectionAffinity(view: Id, _: Sel) callconv(.c) c_long {
    const self = state(view) orelse return 0;
    return self.selection_affinity;
}

fn setSelectionAffinity(view: Id, _: Sel, affinity: c_long) callconv(.c) void {
    const self = state(view) orelse return;
    assert(affinity == 0 or affinity == 1);
    self.selection_affinity = affinity;
}

fn beginning(view: Id, _: Sel) callconv(.c) Id {
    const self = state(view) orelse return null;
    return makePosition(self, 0);
}

fn end(view: Id, _: Sel) callconv(.c) Id {
    const self = state(view) orelse return null;
    const text = self.document.text();
    return makePosition(self, @intCast(text.len));
}

fn rangeFrom(view: Id, _: Sel, from: Id, to: Id) callconv(.c) Id {
    const self = state(view) orelse return null;
    const first = readPosition(self, from) orelse return null;
    const last = readPosition(self, to) orelse return null;
    const units = offsets.Range.ordered(first, last);
    _ = offsets.toBytes(self.document.text(), units) orelse return null;
    return objects.range(.{ .document = self.document.serial, .offsets = units });
}

fn positionFrom(view: Id, _: Sel, object: Id, offset: c_long) callconv(.c) Id {
    const self = state(view) orelse return null;
    const units = readPosition(self, object) orelse return null;
    const moved = std.math.add(c_long, @intCast(units), offset) catch return null;
    const target = std.math.cast(u32, moved) orelse return null;
    const range: offsets.Range = .{ .start = target, .end = target };
    _ = offsets.toBytes(self.document.text(), range) orelse return null;
    return objects.position(.{ .document = self.document.serial, .offset = target });
}

fn positionInDirection(
    view: Id,
    selector: Sel,
    object: Id,
    direction: c_long,
    count: c_long,
) callconv(.c) Id {
    const self = state(view) orelse return null;
    if (count == 0) return object;
    if (direction == 2) return positionFrom(view, selector, object, count);
    if (direction == 3) {
        const backward = std.math.negate(count) catch return null;
        return positionFrom(view, selector, object, backward);
    }
    if (direction != 4 and direction != 5) return null;
    const byte = positionByte(self, object) orelse return null;
    const geometry = geometryOf(self) orelse return null;
    const caret = geometry.caret(byte);
    const rows: f64 = @floatFromInt(if (direction == 4) -@as(i128, count) else count);
    return makePosition(self, geometry.hit(.{
        .x = caret.origin.x,
        .y = caret.origin.y + caret.size.height * (rows + 0.5),
    }));
}

fn farthest(view: Id, _: Sel, object: Id, direction: c_long) callconv(.c) Id {
    const self = state(view) orelse return null;
    const range = readRange(self, object) orelse return null;
    return makePosition(self, if (direction == 3 or direction == 4) range.start else range.end);
}

fn extendCharacter(view: Id, selector: Sel, object: Id, direction: c_long) callconv(.c) Id {
    const next = positionInDirection(view, selector, object, direction, 1) orelse return null;
    return rangeFrom(view, selector, object, next);
}

fn compare(view: Id, selector: Sel, a: Id, b: Id) callconv(.c) c_long {
    return std.math.sign(-distance(view, selector, a, b));
}

fn distance(view: Id, _: Sel, from: Id, to: Id) callconv(.c) c_long {
    const self = state(view) orelse return 0;
    const a = readPosition(self, from) orelse return 0;
    const b = readPosition(self, to) orelse return 0;
    return @as(c_long, b) - @as(c_long, a);
}

fn writingDirection(_: Id, _: Sel, _: Id, _: c_long) callconv(.c) c_long {
    return -1; // NSWritingDirectionNatural
}

fn setWritingDirection(_: Id, _: Sel, _: c_long, _: Id) callconv(.c) void {}

fn caretRect(view: Id, _: Sel, object: Id) callconv(.c) uikit.CGRect {
    const self = state(view) orelse return text_geometry.empty_rect;
    const byte = positionByte(self, object) orelse return text_geometry.empty_rect;
    const geometry = geometryOf(self) orelse return text_geometry.empty_rect;
    return geometry.caret(byte);
}

fn firstRect(view: Id, _: Sel, object: Id) callconv(.c) uikit.CGRect {
    const self = state(view) orelse return text_geometry.empty_rect;
    const range = readRange(self, object) orelse return text_geometry.empty_rect;
    const geometry = geometryOf(self) orelse return text_geometry.empty_rect;
    return geometry.firstRect(range);
}

fn selectionRects(view: Id, _: Sel, object: Id) callconv(.c) Id {
    const self = state(view) orelse return null;
    const range = readRange(self, object) orelse return self.empty_array;
    if (range.start == range.end) return self.empty_array;
    const geometry = geometryOf(self) orelse return self.empty_array;
    var storage: [text_geometry.selection_row_count_max]text_geometry.Selection = undefined;
    const rectangles = geometry.selectionRects(range, &storage);
    return if (rectangles.len == 0) self.empty_array else objects.rects(rectangles);
}

fn closest(view: Id, _: Sel, point: uikit.CGPoint) callconv(.c) Id {
    const self = state(view) orelse return null;
    const geometry = geometryOf(self) orelse return null;
    return makePosition(self, geometry.hit(point));
}

fn closestInRange(view: Id, _: Sel, point: uikit.CGPoint, object: Id) callconv(.c) Id {
    const self = state(view) orelse return null;
    const geometry = geometryOf(self) orelse return null;
    const range = readRange(self, object) orelse return null;
    return makePosition(self, std.math.clamp(geometry.hit(point), range.start, range.end));
}

fn characterAt(view: Id, _: Sel, point: uikit.CGPoint) callconv(.c) Id {
    const self = state(view) orelse return null;
    const geometry = geometryOf(self) orelse return null;
    const text = self.document.text();
    const start = geometry.hit(point);
    if (start == text.len) return null;
    const size = std.unicode.utf8ByteSequenceLength(text[start]) catch unreachable;
    return makeRange(self, .{ .start = start, .end = start + size });
}

fn geometryOf(self: *State) ?text_geometry.Geometry {
    const query: Query = .{ .window = self.core };
    const layout = query.imeLayout() orelse return null;
    const caret = query.imeCursorRect() orelse return null;
    assert(caret.height > 0);
    return .{
        .layout = layout,
        .line_height = caret.height,
        .single_line = self.document.kind == .input,
        .text = self.document.text(),
        .system = self.core.resources.text_system,
        .scratch = &self.layout_scratch,
    };
}

fn makePosition(self: *const State, byte: u32) Id {
    return objects.position(.{
        .document = self.document.serial,
        .offset = offsets.toUnits(self.document.text(), byte),
    });
}

fn makeRange(self: *const State, bytes: offsets.Range) Id {
    const text = self.document.text();
    assert(bytes.start <= bytes.end);
    return objects.range(.{ .document = self.document.serial, .offsets = .{
        .start = offsets.toUnits(text, bytes.start),
        .end = offsets.toUnits(text, bytes.end),
    } });
}

fn readPosition(self: *const State, object: Id) ?u32 {
    const position = objects.readPosition(object) orelse return null;
    return if (position.document == self.document.serial) position.offset else null;
}

fn positionByte(self: *const State, object: Id) ?u32 {
    const units = readPosition(self, object) orelse return null;
    const bytes = offsets.toBytes(self.document.text(), .{ .start = units, .end = units });
    return if (bytes) |range| range.start else null;
}

fn readRange(self: *const State, object: Id) ?offsets.Range {
    const range = objects.readRange(object) orelse return null;
    if (range.document != self.document.serial) return null;
    return offsets.toBytes(self.document.text(), range.offsets);
}

extern "c" fn pthread_main_np() c_int;
extern "c" fn objc_autorelease(Id) Id;
extern "c" fn objc_storeWeak(*Id, Id) Id;
extern "c" fn objc_loadWeakRetained(*Id) Id;
extern "c" fn objc_destroyWeak(*Id) void;

const std = @import("std");
const assert = std.debug.assert;
const geometry = @import("../geometry/geometry.zig");

pub const KeyCode = enum(u16) {
    a = 0x00,
    s = 0x01,
    d = 0x02,
    f = 0x03,
    h = 0x04,
    g = 0x05,
    z = 0x06,
    x = 0x07,
    c = 0x08,
    v = 0x09,
    b = 0x0B,
    q = 0x0C,
    w = 0x0D,
    e = 0x0E,
    r = 0x0F,
    y = 0x10,
    t = 0x11,
    o = 0x1F,
    u = 0x20,
    i = 0x22,
    p = 0x23,
    l = 0x25,
    j = 0x26,
    k = 0x28,
    n = 0x2D,
    m = 0x2E,

    @"1" = 0x12,
    @"2" = 0x13,
    @"3" = 0x14,
    @"4" = 0x15,
    @"5" = 0x17,
    @"6" = 0x16,
    @"7" = 0x1A,
    @"8" = 0x1C,
    @"9" = 0x19,
    @"0" = 0x1D,

    minus = 0x1B,
    equal = 0x18,
    left_bracket = 0x21,
    right_bracket = 0x1E,
    backslash = 0x2A,
    semicolon = 0x29,
    quote = 0x27,
    comma = 0x2B,
    period = 0x2F,
    slash = 0x2C,
    grave = 0x32,

    @"return" = 0x24,
    tab = 0x30,
    space = 0x31,
    delete = 0x33,
    escape = 0x35,
    forward_delete = 0x75,

    keypad_0 = 0x52,
    keypad_1 = 0x53,
    keypad_2 = 0x54,
    keypad_3 = 0x55,
    keypad_4 = 0x56,
    keypad_5 = 0x57,
    keypad_6 = 0x58,
    keypad_7 = 0x59,
    keypad_8 = 0x5B,
    keypad_9 = 0x5C,
    keypad_decimal = 0x41,
    keypad_multiply = 0x43,
    keypad_plus = 0x45,
    keypad_clear = 0x47,
    keypad_divide = 0x4B,
    keypad_enter = 0x4C,
    keypad_minus = 0x4E,
    keypad_equals = 0x51,

    command = 0x37,
    shift = 0x38,
    caps_lock = 0x39,
    option = 0x3A,
    control = 0x3B,
    right_command = 0x36,
    right_shift = 0x3C,
    right_option = 0x3D,
    right_control = 0x3E,

    left = 0x7B,
    right = 0x7C,
    down = 0x7D,
    up = 0x7E,

    f1 = 0x7A,
    f2 = 0x78,
    f3 = 0x63,
    f4 = 0x76,
    f5 = 0x60,
    f6 = 0x61,
    f7 = 0x62,
    f8 = 0x64,
    f9 = 0x65,
    f10 = 0x6D,
    f11 = 0x67,
    f12 = 0x6F,
    f13 = 0x69,
    f14 = 0x6B,
    f15 = 0x71,
    f16 = 0x6A,
    f17 = 0x40,
    f18 = 0x4F,
    f19 = 0x50,
    f20 = 0x5A,

    home = 0x73,
    end = 0x77,
    page_up = 0x74,
    page_down = 0x79,

    unknown = 0xFFFF,
    _,

    pub fn from(code: u16) KeyCode {
        const result: KeyCode = @fromBackingInt(@intCast(code));
        if (std.enums.tagName(KeyCode, result) == null) return .unknown;
        return result;
    }
};

pub const MouseButton = enum(u8) {
    left = 0,
    right = 1,
    middle = 2,
};

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    cmd: bool = false,
    _pad: u4 = 0,
};

pub const MouseEvent = struct {
    position: geometry.Point(f64),
    button: MouseButton,
    click_count: u32,
    modifiers: Modifiers,
};

/// A wheel or trackpad scroll. `delta` is in points on every platform: a platform that
/// reads wheel lines scales them to points before it queues the event.
pub const ScrollEvent = struct {
    position: geometry.Point(f64),
    delta: geometry.Point(f64),
    modifiers: Modifiers,
    /// Whether `delta` is the device's own pixel-accurate motion, such as a trackpad's,
    /// rather than wheel lines scaled to points. The reviewed default is a wheel.
    precise: bool = false,
    /// Where the event falls in a trackpad scroll. The reviewed default is `.none`, a
    /// wheel detent outside any gesture.
    phase: ScrollPhase = .none,
};

/// The phase of a trackpad scroll. `.momentum` events are the operating system's own
/// inertia after the fingers lift: core applies them as they come and never adds a fling
/// of its own to a scroll, so the motion is never applied twice.
pub const ScrollPhase = enum(u8) {
    none,
    began,
    changed,
    ended,
    cancelled,
    momentum,
    momentum_ended,
};

/// A trackpad gesture the platform recognised itself, such as macOS `magnifyWithEvent:`.
/// Touch screens send `touch_*` events instead, and core recognises pinch and pan from
/// them; both reach an app as the same `Effects.Gesture`.
pub const GestureEvent = struct {
    kind: GestureKind,
    phase: GesturePhase,
    /// The focal point, in window points.
    position: geometry.Point(f64),
    /// The zoom since the previous event of this gesture, multiplicative: 1 is none.
    scale: f64,
    /// The focal point's motion since the previous event of this gesture, in points.
    pan: geometry.Point(f64),
    modifiers: Modifiers,
};

pub const GestureKind = enum(u8) {
    /// A continuous zoom and pan, phased `.begin`, `.move`, then `.end` or `.cancel`.
    zoom_pan,
    /// A discrete "zoom to fit or back" request, such as a two-finger double tap. It
    /// arrives alone, phased `.end`, with `scale` 1 and no pan.
    smart_zoom,
};

pub const GesturePhase = enum(u8) { begin, move, end, cancel };

pub const KeyEvent = struct {
    key: KeyCode,
    modifiers: Modifiers,
    characters: ?[]const u8,
    characters_ignoring_modifiers: ?[]const u8,
    is_repeat: bool,
};

pub const TextInputEvent = struct {
    text: []const u8,
};

pub const CompositionEvent = struct {
    text: []const u8,
    owner: ?@import("../core/id.zig").ElementId = null,
};

/// A native input service edits the field it queried, never whichever one gains focus
/// before this event drains. Ranges are half-open offsets in committed UTF-8 text.
pub const TextEditEvent = struct {
    owner: @import("../core/id.zig").ElementId,
    revision: u64,
    range: Range,
    /// Null moves the selection only; an empty string deletes the range.
    replacement: ?[]const u8 = null,
    /// A keyboard keystroke may coalesce with the previous undo step.
    typing: bool = false,

    pub const Range = struct { start: u32, end: u32 };
};

/// One finger on a touch screen. `id` stays the same from `touch_down` to `touch_up`.
pub const TouchEvent = struct {
    position: geometry.Point(f64),
    id: i32,
    /// When the platform saw the touch, on a monotonic clock in nanoseconds. Only
    /// differences between one touch's events are read, to estimate fling velocity, so
    /// the clock's origin does not matter. A platform without timestamps passes 0 for
    /// every event, and its touch scrolls then stop where the finger lifts.
    time_ns: u64,
};

pub const held_key_count_max: u32 = 128;

pub const HeldKeys = std.StaticBitSet(held_key_count_max);

pub const FocusLostEvent = struct {
    pointer_cancelled: bool,
    keys_held: HeldKeys,
};

comptime {
    @setEvalBranchQuota(4096);
    for (std.enums.values(KeyCode)) |key| {
        if (key != .unknown) assert(@backingInt(key) < held_key_count_max);
    }
}

pub const InputEvent = union(enum) {
    mouse_down: MouseEvent,
    mouse_up: MouseEvent,
    mouse_moved: MouseEvent,
    mouse_dragged: MouseEvent,
    mouse_entered: MouseEvent,
    mouse_exited: MouseEvent,
    scroll: ScrollEvent,
    key_down: KeyEvent,
    key_up: KeyEvent,
    modifiers_changed: Modifiers,
    text_input: TextInputEvent,
    composition: CompositionEvent,
    text_edit: TextEditEvent,
    touch_down: TouchEvent,
    touch_up: TouchEvent,
    touch_moved: TouchEvent,
    touch_cancelled,
    gesture: GestureEvent,
    pointer_cancelled,
    focus_lost: FocusLostEvent,
};

test "KeyCode.from resolves named codes and collapses unnamed ones" {
    const testing = std.testing;

    try testing.expectEqual(KeyCode.a, KeyCode.from(0x00));
    try testing.expectEqual(KeyCode.@"5", KeyCode.from(0x17));
    try testing.expectEqual(KeyCode.@"return", KeyCode.from(0x24));

    try testing.expectEqual(KeyCode.minus, KeyCode.from(0x1B));
    try testing.expectEqual(KeyCode.left_bracket, KeyCode.from(0x21));
    try testing.expectEqual(KeyCode.grave, KeyCode.from(0x32));

    try testing.expectEqual(KeyCode.keypad_enter, KeyCode.from(0x4C));
    try testing.expectEqual(KeyCode.keypad_0, KeyCode.from(0x52));
    try testing.expectEqual(KeyCode.keypad_9, KeyCode.from(0x5C));
    try testing.expectEqual(KeyCode.keypad_clear, KeyCode.from(0x47));

    try testing.expectEqual(KeyCode.f13, KeyCode.from(0x69));
    try testing.expectEqual(KeyCode.f20, KeyCode.from(0x5A));

    try testing.expectEqual(KeyCode.unknown, KeyCode.from(0x42));
    try testing.expectEqual(KeyCode.unknown, KeyCode.from(0xFFFF));
    try testing.expectEqual(KeyCode.unknown, KeyCode.from(0x1234));
}

//! Hardware keyboard translation for iOS: `UIKey.keyCode` is a USB HID keyboard usage
//! (`UIKeyboardHIDUsage`), while Gooey's `input.KeyCode` uses macOS virtual key codes, so
//! every key passes through `keyCode`. Modifier flags need no table: UIKit's
//! `UIKeyModifierFlags` uses the same bits as AppKit's `NSEventModifierFlags`.

const std = @import("std");
const input = @import("../../input/events.zig");

const assert = std.debug.assert;

/// HID usages past the last one the table names map to `.unknown`.
const usage_count_max: u16 = 232;

const modifier_shift: u64 = 1 << 17;
const modifier_control: u64 = 1 << 18;
const modifier_alternate: u64 = 1 << 19;
const modifier_command: u64 = 1 << 20;

/// What a HID usage means to the host: a key core routes, or a modifier key, which
/// reaches core only as the new modifier state, as AppKit's `flagsChanged:` does.
pub const Usage = enum { key, modifier };

pub fn usageKind(usage: u16) Usage {
    if (usage == hid_caps_lock) return .modifier;
    if (usage >= hid_left_control and usage < usage_count_max) return .modifier;
    return .key;
}

/// The modifier state after modifier key `usage` goes down or up. UIKit's flags on the
/// modifier's own press may or may not include it yet, so its bit is set from the phase.
pub fn applyModifierKey(state: input.Modifiers, usage: u16, down: bool) input.Modifiers {
    assert(usageKind(usage) == .modifier);
    var result = state;
    switch (keyCode(usage)) {
        .shift, .right_shift => result.shift = down,
        .control, .right_control => result.ctrl = down,
        .option, .right_option => result.alt = down,
        .command, .right_command => result.cmd = down,
        else => {},
    }
    assert(result._pad == 0);
    return result;
}

/// The key behind a control character UIKit types through `insertText:`: the software
/// keyboard's return key sends "\n". Core treats these as keys, as AppKit's
/// `insertNewline:` and `insertTab:` commands do, so text fields never receive them as text.
pub fn controlKey(text: []const u8) ?input.KeyCode {
    assert(text.len > 0);
    if (text.len != 1) return null;
    return switch (text[0]) {
        '\n', '\r' => .@"return",
        '\t' => .tab,
        else => null,
    };
}

pub fn keyCode(usage: u16) input.KeyCode {
    if (usage < usage_count_max) {
        const key = usage_table[usage];
        if (key != .unknown) assert(@backingInt(key) < input.held_key_count_max);
        return key;
    }
    return .unknown;
}

pub fn modifiers(flags: u64) input.Modifiers {
    return .{
        .shift = flags & modifier_shift != 0,
        .ctrl = flags & modifier_control != 0,
        .alt = flags & modifier_alternate != 0,
        .cmd = flags & modifier_command != 0,
    };
}

const hid_caps_lock: u16 = 0x39;
const hid_left_control: u16 = 0xE0;

const usage_table: [usage_count_max]input.KeyCode = table: {
    var table: [usage_count_max]input.KeyCode = @splat(.unknown);
    const letters = "abcdefghijklmnopqrstuvwxyz";
    for (letters, 0x04..) |letter, usage| table[usage] = @field(input.KeyCode, &.{letter});
    const digits = "1234567890";
    for (digits, 0x1E..) |digit, usage| table[usage] = @field(input.KeyCode, &.{digit});
    for (named) |entry| table[entry[0]] = entry[1];
    for (0..12) |index| {
        table[0x3A + index] = @field(input.KeyCode, std.fmt.comptimePrint("f{d}", .{index + 1}));
    }
    for (0..8) |index| {
        table[0x68 + index] = @field(input.KeyCode, std.fmt.comptimePrint("f{d}", .{index + 13}));
    }
    for (1..10) |digit| {
        table[0x59 + digit - 1] = @field(
            input.KeyCode,
            std.fmt.comptimePrint("keypad_{d}", .{digit}),
        );
    }
    break :table table;
};

const named = [_]struct { u16, input.KeyCode }{
    .{ 0x28, .@"return" },      .{ 0x29, .escape },          .{ 0x2A, .delete },
    .{ 0x2B, .tab },            .{ 0x2C, .space },           .{ 0x2D, .minus },
    .{ 0x2E, .equal },          .{ 0x2F, .left_bracket },    .{ 0x30, .right_bracket },
    .{ 0x31, .backslash },      .{ 0x33, .semicolon },       .{ 0x34, .quote },
    .{ 0x35, .grave },          .{ 0x36, .comma },           .{ 0x37, .period },
    .{ 0x38, .slash },          .{ 0x39, .caps_lock },       .{ 0x4A, .home },
    .{ 0x4B, .page_up },        .{ 0x4C, .forward_delete },  .{ 0x4D, .end },
    .{ 0x4E, .page_down },      .{ 0x4F, .right },           .{ 0x50, .left },
    .{ 0x51, .down },           .{ 0x52, .up },              .{ 0x53, .keypad_clear },
    .{ 0x54, .keypad_divide },  .{ 0x55, .keypad_multiply }, .{ 0x56, .keypad_minus },
    .{ 0x57, .keypad_plus },    .{ 0x58, .keypad_enter },    .{ 0x62, .keypad_0 },
    .{ 0x63, .keypad_decimal }, .{ 0x67, .keypad_equals },   .{ 0xE0, .control },
    .{ 0xE1, .shift },          .{ 0xE2, .option },          .{ 0xE3, .command },
    .{ 0xE4, .right_control },  .{ 0xE5, .right_shift },     .{ 0xE6, .right_option },
    .{ 0xE7, .right_command },
};

// Goal: the table agrees with independently known HID usages (USB HID Usage Tables, page
// 7) and macOS key codes at both ends of every contiguous run, and outside the table.
test "HID usages map to macOS key codes" {
    const expect = std.testing.expectEqual;
    try expect(input.KeyCode.a, keyCode(0x04));
    try expect(input.KeyCode.z, keyCode(0x1D));
    try expect(input.KeyCode.@"1", keyCode(0x1E));
    try expect(input.KeyCode.@"0", keyCode(0x27));
    try expect(input.KeyCode.delete, keyCode(0x2A));
    try expect(input.KeyCode.f1, keyCode(0x3A));
    try expect(input.KeyCode.f12, keyCode(0x45));
    try expect(input.KeyCode.f13, keyCode(0x68));
    try expect(input.KeyCode.f20, keyCode(0x6F));
    try expect(input.KeyCode.keypad_1, keyCode(0x59));
    try expect(input.KeyCode.keypad_9, keyCode(0x61));
    try expect(input.KeyCode.keypad_0, keyCode(0x62));
    try expect(input.KeyCode.left, keyCode(0x50));
    try expect(input.KeyCode.up, keyCode(0x52));
    try expect(input.KeyCode.right_command, keyCode(0xE7));
    try expect(input.KeyCode.unknown, keyCode(0x00));
    try expect(input.KeyCode.unknown, keyCode(0x46)); // Print Screen has no macOS key.
    try expect(input.KeyCode.unknown, keyCode(usage_count_max));
    try expect(input.KeyCode.unknown, keyCode(0xFFFF));
}

test "modifier keys and flags" {
    try std.testing.expectEqual(Usage.modifier, usageKind(0xE0));
    try std.testing.expectEqual(Usage.modifier, usageKind(0xE7));
    try std.testing.expectEqual(Usage.modifier, usageKind(0x39));
    try std.testing.expectEqual(Usage.key, usageKind(0xDF));
    try std.testing.expectEqual(Usage.key, usageKind(usage_count_max));
    try std.testing.expectEqual(Usage.key, usageKind(0x04));
    const command_shift = modifiers(modifier_command | modifier_shift | 1 << 16);
    try std.testing.expect(command_shift.cmd and command_shift.shift);
    try std.testing.expect(!command_shift.ctrl and !command_shift.alt);
    const control_option = modifiers(modifier_control | modifier_alternate);
    try std.testing.expect(control_option.ctrl and control_option.alt);
    try std.testing.expect(!control_option.cmd and !control_option.shift);
}

test "control characters become keys and other text stays text" {
    try std.testing.expectEqual(@as(?input.KeyCode, .@"return"), controlKey("\n"));
    try std.testing.expectEqual(@as(?input.KeyCode, .@"return"), controlKey("\r"));
    try std.testing.expectEqual(@as(?input.KeyCode, .tab), controlKey("\t"));
    try std.testing.expectEqual(@as(?input.KeyCode, null), controlKey("\n\n"));
    try std.testing.expectEqual(@as(?input.KeyCode, null), controlKey("a"));
    try std.testing.expectEqual(@as(?input.KeyCode, null), controlKey(" "));
}

// Goal: a modifier key's own bit follows its phase whatever UIKit's flags said, other bits
// are kept, and caps lock, which has no Gooey modifier, changes nothing.
test "a modifier key sets and clears only its own bit" {
    const shift_held: input.Modifiers = .{ .shift = true };
    const command_down = applyModifierKey(shift_held, 0xE7, true);
    try std.testing.expect(command_down.cmd and command_down.shift);
    const command_up = applyModifierKey(command_down, 0xE3, false);
    try std.testing.expect(!command_up.cmd and command_up.shift);
    const control_up = applyModifierKey(.{ .ctrl = true }, 0xE4, false);
    try std.testing.expect(!control_up.ctrl);
    const option_down = applyModifierKey(.{}, 0xE2, true);
    try std.testing.expect(option_down.alt and !option_down.ctrl);
    try std.testing.expectEqual(shift_held, applyModifierKey(shift_held, 0x39, true));
}

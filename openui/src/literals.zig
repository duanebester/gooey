//! Literal decoding (language.md, section 1.3). Escapes only shrink text, and a `\uXXXX`
//! escape of six bytes encodes to at most three, so a string's decoded bytes never exceed
//! its raw token. Callers size output buffers by the raw token length.
const std = @import("std");

const assert = std.debug.assert;

pub const Error = error{StringCapacityExhausted};

/// Decodes a string token, quotes included. An unterminated token, closed implicitly while
/// streaming, keeps a trailing lone backslash as text (section 4, rule 2).
pub fn decodeString(raw: []const u8, unterminated: bool, out: []u8) Error![]const u8 {
    const decoded = decodePrefix(raw, unterminated, out);
    if (decoded.cut) return error.StringCapacityExhausted;
    assert(decoded.text.len <= out.len);
    assert(decoded.text.len <= raw.len);
    return decoded.text;
}

/// As much of the string as fits in `out`, cut at a whole codepoint, and whether it was
/// cut. `text` covers only bytes written by this call, so no stale bytes leak.
pub fn decodePrefix(raw: []const u8, unterminated: bool, out: []u8) Prefix {
    assert(raw.len >= 1);
    const quote = raw[0];
    assert(quote == '"' or quote == '\'');
    const body = if (unterminated) raw[1..] else raw[1 .. raw.len - 1];
    if (!unterminated) assert(raw.len >= 2 and raw[raw.len - 1] == quote);
    var length: u32 = 0;
    var index: u32 = 0;
    while (index < body.len) {
        const decoded = decodeOne(body, index, quote == '"');
        assert(decoded.next > index);
        const bytes = decoded.bytes.slice();
        if (bytes.len > out.len - length) return .{ .text = out[0..length], .cut = true };
        @memcpy(out[length..][0..bytes.len], bytes);
        length += @intCast(bytes.len);
        index = decoded.next;
    }
    assert(length <= body.len);
    return .{ .text = out[0..length], .cut = false };
}

pub const Prefix = struct { text: []const u8, cut: bool };

/// At most one UTF-8 encoded codepoint.
const Bytes = struct {
    buffer: [4]u8 = undefined,
    len: u8 = 0,

    fn append(self: *Bytes, byte: u8) void {
        assert(self.len < self.buffer.len);
        self.buffer[self.len] = byte;
        self.len += 1;
    }

    fn slice(self: *const Bytes) []const u8 {
        assert(self.len <= self.buffer.len);
        return self.buffer[0..self.len];
    }
};

const Decoded = struct { bytes: Bytes, next: u32 };

fn decodeOne(body: []const u8, index: u32, json: bool) Decoded {
    assert(index < body.len);
    var result: Decoded = .{ .bytes = .{}, .next = index + 1 };
    const c = body[index];
    // A trailing backslash, left by implicit closing mid-escape, is text.
    if (c != '\\' or index + 1 == body.len) {
        result.bytes.append(c);
        return result;
    }
    const escaped = body[index + 1];
    result.next = index + 2;
    const simple: ?u8 = switch (escaped) {
        'n' => '\n',
        't' => '\t',
        '\\' => '\\',
        '\'' => '\'',
        '"' => '"',
        'r' => if (json) '\r' else null,
        'b' => if (json) 0x08 else null,
        'f' => if (json) 0x0c else null,
        '/' => if (json) '/' else null,
        else => null,
    };
    if (simple) |byte| {
        result.bytes.append(byte);
        return result;
    }
    if (json and escaped == 'u') {
        if (unicode(body, index)) |decoded| return decoded;
    }
    // Any other escaped character is kept, without its backslash.
    result.bytes.append(escaped);
    return result;
}

/// `\uXXXX`, with a following low surrogate joined to a high one. A partial or invalid
/// escape returns null and is kept as text (implementation-defined in 1.0).
fn unicode(body: []const u8, index: u32) ?Decoded {
    assert(body[index] == '\\');
    assert(body[index + 1] == 'u');
    const high = hex4(body, index + 2) orelse return null;
    var codepoint: u21 = high;
    var next = index + 6;
    if (high >= 0xd800 and high <= 0xdbff) {
        const low_ok = next + 1 < body.len and body[next] == '\\' and body[next + 1] == 'u';
        const low = if (low_ok) hex4(body, next + 2) else null;
        if (low == null or low.? < 0xdc00 or low.? > 0xdfff) return null;
        codepoint = 0x10000 + ((@as(u21, high) - 0xd800) << 10) + (low.? - 0xdc00);
        next += 6;
    } else if (high >= 0xdc00 and high <= 0xdfff) {
        return null;
    }
    var result: Decoded = .{ .bytes = .{}, .next = next };
    var encoded: [4]u8 = undefined;
    // utf8Encode fails only on surrogates and values past U+10FFFF. Lone surrogates
    // returned null above, and a joined pair lies in U+10000..U+10FFFF.
    assert(codepoint < 0xd800 or codepoint > 0xdfff);
    assert(codepoint <= 0x10ffff);
    const count = std.unicode.utf8Encode(codepoint, &encoded) catch unreachable;
    for (encoded[0..count]) |byte| result.bytes.append(byte);
    return result;
}

fn hex4(body: []const u8, start: u32) ?u16 {
    if (start + 4 > body.len) return null;
    return std.fmt.parseInt(u16, body[start..][0..4], 16) catch null;
}

/// Parses a number token. A dangling exponent (`1e`) is implementation-defined in 1.0;
/// this takes the value of the digits before it.
pub fn decodeNumber(raw: []const u8) f64 {
    assert(raw.len >= 1);
    var end = raw.len;
    while (end > 0) : (end -= 1) {
        const last = raw[end - 1];
        if (last >= '0' and last <= '9') break;
        assert(last == 'e' or last == 'E' or last == '+' or last == '-');
    }
    assert(end > 0);
    // The lexer's number rule, `-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?`, minus a dangling
    // exponent marker, is always a valid float: it starts with a digit or `-` and a digit,
    // and now ends with a digit.
    assert(raw[0] == '-' or (raw[0] >= '0' and raw[0] <= '9'));
    return std.fmt.parseFloat(f64, raw[0..end]) catch unreachable;
}

fn expectDecoded(raw: []const u8, unterminated: bool, expected: []const u8) !void {
    var out: [64]u8 = undefined;
    assert(raw.len <= out.len);
    try std.testing.expectEqualStrings(expected, try decodeString(raw, unterminated, &out));
}

// Goal: grammar/005. JSON escapes in double quotes; single quotes take only four.
test "double and single quoted escapes" {
    try expectDecoded("\"q\\\"d\\\\b\\tt\\u0041\"", false, "q\"d\\b\ttA");
    try expectDecoded("'it\\'s'", false, "it's");
    try expectDecoded("'x\\ny'", false, "x\ny");
    try expectDecoded("'a\\rb'", false, "arb");
}

test "unicode escapes join surrogate pairs and keep partial ones as text" {
    try expectDecoded("\"\\u00e9\\ud83d\\ude00\"", false, "\u{e9}\u{1f600}");
    try expectDecoded("\"\\u12\"", false, "u12");
    try expectDecoded("\"\\ude00\"", false, "ude00");
}

// Goal: streaming/006. A string cut after a backslash keeps it as text.
test "an unterminated string keeps a trailing backslash" {
    try expectDecoded("\"a\\", true, "a\\");
    try expectDecoded("\"ab", true, "ab");
}

test "a cut prefix keeps whole codepoints and only written bytes" {
    var out: [3]u8 = @splat('X');
    const cut = decodePrefix("\"a\u{e9}\u{e9}\"", false, &out);
    try std.testing.expect(cut.cut);
    try std.testing.expectEqualStrings("a\u{e9}", cut.text);
}

test "decoded text fills the buffer exactly and fails one past it" {
    var out: [2]u8 = undefined;
    try std.testing.expectEqualStrings("ab", try decodeString("\"ab\"", false, &out));
    const over = decodeString("\"abc\"", false, &out);
    try std.testing.expectError(error.StringCapacityExhausted, over);
}

test "numbers, including negatives, exponents, and a dangling exponent" {
    try std.testing.expectEqual(@as(f64, -5), decodeNumber("-5"));
    try std.testing.expectEqual(@as(f64, 1.5e3), decodeNumber("1.5e3"));
    try std.testing.expectEqual(@as(f64, 2), decodeNumber("2e"));
    try std.testing.expectEqual(@as(f64, 2), decodeNumber("2e+"));
}

//! OpenUI Lang lexer (language.md, section 1.3). Lexing never fails: a character that
//! matches no rule is skipped. Tokens are byte ranges into the source, written into a
//! caller-owned fixed-capacity slice, so lexing never allocates.
const std = @import("std");

const assert = std.debug.assert;

pub const TokenKind = enum(u8) {
    identifier,
    state_name, // `$name`; the `$` is part of the name.
    function_name, // `@name`; the range excludes the `@`.
    string,
    number,
    keyword_true,
    keyword_false,
    keyword_null,
    newline,
    equal, // `=`
    equal_equal,
    bang_equal,
    greater,
    less,
    greater_equal,
    less_equal,
    plus,
    minus,
    star,
    slash,
    percent,
    and_and, // `&&` or `&`
    or_or, // `||` or `|`
    bang,
    question,
    colon,
    dot,
    comma,
    paren_open,
    paren_close,
    bracket_open,
    bracket_close,
    brace_open,
    brace_close,
};

pub const Token = struct {
    kind: TokenKind,
    start: u32,
    end: u32,
    /// Strings only: the input ended before the closing quote.
    unterminated: bool = false,
};

pub const Error = error{TokenCapacityExhausted};

pub const Result = struct {
    count: u32,
    /// True when the source ended inside a string (spec Appendix B `incomplete`).
    incomplete: bool,
};

/// Lexes `source` into `tokens`. Fails fast when `tokens` cannot hold every token: a
/// generated program larger than the configured budget is an operating error the caller
/// reports, never a reason to grow.
pub fn lex(source: []const u8, tokens: []Token) Error!Result {
    assert(source.len <= std.math.maxInt(u32));
    var count: u32 = 0;
    var incomplete = false;
    var index: u32 = 0;
    const length: u32 = @intCast(source.len);
    // Each iteration consumes at least one byte, so the loop is bounded by the source length.
    while (index < length) {
        const index_before = index;
        const scanned = scan(source, index, previousIsValue(tokens[0..count]));
        index = scanned.next;
        assert(index > index_before);
        assert(index <= length);
        const token = scanned.token orelse continue;
        if (token.unterminated) incomplete = true;
        if (count == tokens.len) return error.TokenCapacityExhausted;
        tokens[count] = token;
        count += 1;
    }
    assert(count <= tokens.len);
    return .{ .count = count, .incomplete = incomplete };
}

const Scanned = struct { token: ?Token, next: u32 };

fn scan(source: []const u8, start: u32, after_value: bool) Scanned {
    assert(start < source.len);
    assert(source.len <= std.math.maxInt(u32));
    const c = source[start];
    switch (c) {
        ' ', '\t', '\r' => return .{ .token = null, .next = start + 1 },
        '\n' => return single(.newline, start, 1),
        '"', '\'' => return scanString(source, start),
        '$', '@' => {
            const name_end = identifierEnd(source, start + 1);
            if (name_end == start + 1) return .{ .token = null, .next = start + 1 };
            const kind: TokenKind = if (c == '$') .state_name else .function_name;
            const name_start = if (c == '$') start else start + 1;
            const token: Token = .{ .kind = kind, .start = name_start, .end = name_end };
            return .{ .token = token, .next = name_end };
        },
        else => {},
    }
    if (isDigit(c)) return scanNumber(source, start, start);
    if (c == '-' and !after_value and start + 1 < source.len and isDigit(source[start + 1])) {
        return scanNumber(source, start, start + 1);
    }
    if (isIdentifierStart(c)) {
        const end = identifierEnd(source, start);
        const kind = keywordKind(source[start..end]);
        const token: Token = .{ .kind = kind, .start = start, .end = end };
        return .{ .token = token, .next = end };
    }
    return scanOperator(source, start);
}

fn scanOperator(source: []const u8, start: u32) Scanned {
    assert(start < source.len);
    assert(source.len <= std.math.maxInt(u32));
    const c = source[start];
    const next: u8 = if (start + 1 < source.len) source[start + 1] else 0;
    return switch (c) {
        '=' => if (next == '=') single(.equal_equal, start, 2) else single(.equal, start, 1),
        '!' => if (next == '=') single(.bang_equal, start, 2) else single(.bang, start, 1),
        '>' => if (next == '=') single(.greater_equal, start, 2) else single(.greater, start, 1),
        '<' => if (next == '=') single(.less_equal, start, 2) else single(.less, start, 1),
        '&' => if (next == '&') single(.and_and, start, 2) else single(.and_and, start, 1),
        '|' => if (next == '|') single(.or_or, start, 2) else single(.or_or, start, 1),
        '+' => single(.plus, start, 1),
        '-' => single(.minus, start, 1),
        '*' => single(.star, start, 1),
        '/' => single(.slash, start, 1),
        '%' => single(.percent, start, 1),
        '?' => single(.question, start, 1),
        ':' => single(.colon, start, 1),
        '.' => single(.dot, start, 1),
        ',' => single(.comma, start, 1),
        '(' => single(.paren_open, start, 1),
        ')' => single(.paren_close, start, 1),
        '[' => single(.bracket_open, start, 1),
        ']' => single(.bracket_close, start, 1),
        '{' => single(.brace_open, start, 1),
        '}' => single(.brace_close, start, 1),
        // A character that matches no rule is skipped (section 1.3).
        else => .{ .token = null, .next = start + 1 },
    };
}

fn single(kind: TokenKind, start: u32, width: u32) Scanned {
    assert(width == 1 or width == 2);
    assert(start <= std.math.maxInt(u32) - width);
    const token: Token = .{ .kind = kind, .start = start, .end = start + width };
    return .{ .token = token, .next = start + width };
}

/// The token range includes both quotes; an escaped quote never ends the string.
fn scanString(source: []const u8, start: u32) Scanned {
    assert(start < source.len);
    const quote = source[start];
    assert(quote == '"' or quote == '\'');
    var index = start + 1;
    while (index < source.len) : (index += 1) {
        if (source[index] == '\\') {
            index += 1;
            continue;
        }
        if (source[index] == quote) {
            const end = index + 1;
            return .{ .token = .{ .kind = .string, .start = start, .end = end }, .next = end };
        }
    }
    const end: u32 = @intCast(source.len);
    assert(end > start);
    return .{
        .token = .{ .kind = .string, .start = start, .end = end, .unterminated = true },
        .next = end,
    };
}

/// `-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?`. A `.` joins only when a digit follows; an
/// `e` always joins, even with no digits after it (a dangling exponent).
fn scanNumber(source: []const u8, start: u32, digits_start: u32) Scanned {
    assert(isDigit(source[digits_start]));
    var index = digitsEnd(source, digits_start);
    if (index + 1 < source.len and source[index] == '.' and isDigit(source[index + 1])) {
        index = digitsEnd(source, index + 1);
    }
    if (index < source.len and (source[index] == 'e' or source[index] == 'E')) {
        index += 1;
        if (index < source.len and (source[index] == '+' or source[index] == '-')) index += 1;
        index = digitsEnd(source, index);
    }
    assert(index > digits_start);
    assert(index <= source.len);
    return .{ .token = .{ .kind = .number, .start = start, .end = index }, .next = index };
}

/// A `-` starts a number only after a non-value: not a literal, reference, call, `)`, or `]`.
fn previousIsValue(tokens: []const Token) bool {
    if (tokens.len == 0) return false;
    const last = tokens[tokens.len - 1];
    // Every rule consumes at least one byte into its range, so no token is empty.
    assert(last.start < last.end);
    assert(tokens.len <= std.math.maxInt(u32));
    return switch (last.kind) {
        .identifier, .state_name, .string, .number, .keyword_true, .keyword_false => true,
        .keyword_null, .paren_close, .bracket_close => true,
        else => false,
    };
}

fn keywordKind(word: []const u8) TokenKind {
    assert(word.len > 0);
    assert(isIdentifierStart(word[0]));
    if (std.mem.eql(u8, word, "true")) return .keyword_true;
    if (std.mem.eql(u8, word, "false")) return .keyword_false;
    if (std.mem.eql(u8, word, "null")) return .keyword_null;
    return .identifier;
}

fn digitsEnd(source: []const u8, start: u32) u32 {
    assert(start <= source.len);
    var index = start;
    while (index < source.len and isDigit(source[index])) index += 1;
    assert(index >= start);
    assert(index <= source.len);
    return index;
}

fn identifierEnd(source: []const u8, start: u32) u32 {
    assert(start <= source.len);
    var index = start;
    if (index < source.len and isIdentifierStart(source[index])) {
        index += 1;
        while (index < source.len) : (index += 1) {
            const c = source[index];
            if (!isIdentifierStart(c) and !isDigit(c)) break;
        }
    }
    assert(index >= start);
    assert(index <= source.len);
    return index;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isIdentifierStart(c: u8) bool {
    const result = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
    // `scan` tries numbers before identifiers, which relies on the two sets being disjoint.
    if (result) assert(c < '0' or c > '9');
    return result;
}

fn expectKinds(source: []const u8, expected: []const TokenKind) !void {
    var tokens: [64]Token = undefined;
    assert(expected.len <= tokens.len);
    const result = try lex(source, &tokens);
    assert(result.count <= tokens.len);
    try std.testing.expectEqual(expected.len, result.count);
    for (expected, tokens[0..result.count]) |kind, token| {
        try std.testing.expectEqual(kind, token.kind);
    }
}

// Goal: the minus rule from grammar/006. `[1 -2]` is subtraction after a value, while a
// `-` after `,` or `[` begins a negative number. `;` matches no rule and is skipped.
test "a minus after a value subtracts; after punctuation it starts a number" {
    try expectKinds("[1 -2, -5];", &.{
        .bracket_open, .number, .minus, .number, .comma, .number, .bracket_close,
    });
}

test "names, keywords, and two-character operators" {
    try expectKinds("$t = @Count(x) >= 1 & true", &.{
        .state_name,    .equal,  .function_name, .paren_open,   .identifier, .paren_close,
        .greater_equal, .number, .and_and,       .keyword_true,
    });
}

// Goal: an escaped quote does not end a string, and a string still open at the end of the
// input is one token flagged unterminated, which marks the program incomplete.
test "escaped quotes stay inside strings; an open string marks incomplete" {
    var tokens: [8]Token = undefined;
    const closed = try lex("'it\\'s'", &tokens);
    try std.testing.expectEqual(@as(u32, 1), closed.count);
    try std.testing.expect(!closed.incomplete);
    const open = try lex("Text(\"a\\", &tokens);
    try std.testing.expectEqual(@as(u32, 3), open.count);
    try std.testing.expect(open.incomplete);
    try std.testing.expect(tokens[2].unterminated);
}

test "a dot joins a number only before a digit" {
    try expectKinds("1.5 1.x m.0", &.{
        .number, .number, .dot, .identifier, .identifier, .dot, .number,
    });
}

// Goal: capacity exhaustion fails fast. Fill the slice exactly, then add one token.
test "lexing fills the token slice exactly and fails one past it" {
    var tokens: [3]Token = undefined;
    const full = try lex("a b c", &tokens);
    try std.testing.expectEqual(@as(u32, 3), full.count);
    try std.testing.expectError(error.TokenCapacityExhausted, lex("a b c d", &tokens));
}

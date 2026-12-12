//! Source preparation (language.md, section 1.2): take the program out of markdown
//! fences, strip comments, and trim. Each pass writes into a caller-owned buffer, so
//! preparation never allocates. A buffer of `bytesNeeded(source.len)` always suffices.
const std = @import("std");

const assert = std.debug.assert;

pub const Error = error{PrepareCapacityExhausted};

/// Fence joining adds at most one newline per block, and a block needs at least one
/// fence line of four bytes, so this bound is never exceeded.
pub fn bytesNeeded(source_len: u32) u32 {
    assert(source_len < std.math.maxInt(u32));
    const needed = source_len + 1;
    assert(needed > source_len);
    return needed;
}

/// The prepared program: fences extracted into `fenced`, then comments stripped and the
/// result trimmed inside `stripped`. The returned slice points into `stripped`.
pub fn prepare(source: []const u8, fenced: []u8, stripped: []u8) Error![]const u8 {
    assert(source.len <= std.math.maxInt(u32) - 1);
    const program = try extractFences(source, fenced);
    assert(program.len <= fenced.len);
    const without_comments = try stripComments(program, stripped);
    const trimmed = std.mem.trim(u8, without_comments, " \t\r\n");
    assert(trimmed.len <= without_comments.len);
    return trimmed;
}

const Line = struct { start: u32, end: u32, next: u32 };

fn lineAt(source: []const u8, start: u32) Line {
    assert(start < source.len);
    const newline = std.mem.indexOfScalarPos(u8, source, start, '\n');
    const end: u32 = if (newline) |position| @intCast(position) else @intCast(source.len);
    const next: u32 = if (newline != null) end + 1 else end;
    assert(start <= end);
    assert(end <= source.len);
    assert(next > start);
    return .{ .start = start, .end = end, .next = next };
}

/// A fence line starts with three backticks. Backticks that close again on the same
/// line are inline code, not a fence.
fn isFence(line: []const u8) bool {
    assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    if (!std.mem.startsWith(u8, line, "```")) return false;
    return std.mem.indexOf(u8, line[3..], "```") == null;
}

/// `name =` or `$name =`, but not `name ==`.
pub fn startsStatement(line_raw: []const u8) bool {
    assert(std.mem.indexOfScalar(u8, line_raw, '\n') == null);
    const line = std.mem.trimStart(u8, line_raw, " \t");
    assert(line.len <= line_raw.len);
    var index: u32 = 0;
    if (index < line.len and line[index] == '$') index += 1;
    const name_start = index;
    while (index < line.len and isNameByte(line[index], index == name_start)) index += 1;
    if (index == name_start) return false;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    if (index == line.len or line[index] != '=') return false;
    return index + 1 == line.len or line[index + 1] != '=';
}

fn isNameByte(c: u8, first: bool) bool {
    const letter = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
    const result = letter or (!first and c >= '0' and c <= '9');
    // Names are ASCII only, so a byte of a multi-byte UTF-8 sequence never joins one.
    if (result) assert(c < 0x80);
    return result;
}

const Writer = struct {
    buffer: []u8,
    len: u32 = 0,

    fn write(self: *Writer, bytes: []const u8) Error!void {
        assert(self.len <= self.buffer.len);
        if (bytes.len > self.buffer.len - self.len) return error.PrepareCapacityExhausted;
        @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
        self.len += @intCast(bytes.len);
        assert(self.len <= self.buffer.len);
    }

    fn slice(self: *const Writer) []const u8 {
        assert(self.len <= self.buffer.len);
        return self.buffer[0..self.len];
    }
};

const Scan = struct {
    has_blocks: bool = false,
    /// The first code line of the blocks, after comment lines, starts a statement.
    blocks_start_statement: bool = false,
    first_code_seen: bool = false,
    outside_has_statement: bool = false,
};

/// The opening fence line's code after the tag, as in ```` ```openui root = Stack([ ````.
fn openingCode(line: []const u8) struct { code: []const u8, script: bool } {
    assert(std.mem.startsWith(u8, line, "```"));
    var index: u32 = 3;
    while (index < line.len and line[index] != ' ' and line[index] != '\t') index += 1;
    assert(index <= line.len);
    const tag = line[3..index];
    const code = std.mem.trimStart(u8, line[index..], " \t");
    return .{ .code = code, .script = std.mem.eql(u8, tag, "openui-js") };
}

/// Walks the lines once. `out` is null for the scan pass, which only classifies; the
/// emit pass writes the chosen text. Keeping one walker keeps both passes in agreement on
/// where blocks start and end.
fn walkFences(source: []const u8, scan: *Scan, emit: ?Emit) Error!void {
    assert(source.len <= std.math.maxInt(u32));
    var in_block = false;
    var script = false;
    var in_string = false;
    var start: u32 = 0;
    while (start < source.len) {
        const line = lineAt(source, start);
        const text = source[line.start..line.end];
        const whole = source[line.start..line.next];
        assert(line.next > line.start);
        start = line.next;
        assert(start <= source.len);
        if (!in_string and isFence(text)) {
            if (in_block) {
                in_block = false;
                continue;
            }
            in_block = true;
            scan.has_blocks = true;
            const opening = openingCode(text);
            script = opening.script;
            if (opening.code.len > 0 and !script) {
                noteBlockLine(scan, opening.code);
                in_string = updateString(opening.code, false);
                if (emit) |e| if (e.blocks) {
                    try e.out.write(opening.code);
                    try e.out.write("\n");
                };
            }
            continue;
        }
        if (in_block) {
            if (script) continue;
            if (!in_string) noteBlockLine(scan, text);
            in_string = updateString(text, in_string);
            if (emit) |e| if (e.blocks) try e.out.write(whole);
        } else {
            // Outside blocks a string opens only on a statement line.
            const statement = in_string or startsStatement(text);
            if (startsStatement(text)) scan.outside_has_statement = true;
            if (statement) in_string = updateString(text, in_string);
            if (emit) |e| if (!e.blocks) try e.out.write(whole);
        }
    }
}

const Emit = struct { out: *Writer, blocks: bool };

fn noteBlockLine(scan: *Scan, line: []const u8) void {
    assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    if (scan.first_code_seen) return;
    const trimmed = std.mem.trim(u8, line, " \t\r");
    assert(trimmed.len <= line.len);
    if (trimmed.len == 0) return;
    if (std.mem.startsWith(u8, trimmed, "//") or trimmed[0] == '#') return;
    scan.first_code_seen = true;
    scan.blocks_start_statement = startsStatement(trimmed);
}

/// Only double-quoted strings shield a fence (section 1.2).
fn updateString(line: []const u8, open: bool) bool {
    var in_string = open;
    var index: u32 = 0;
    while (index < line.len) : (index += 1) {
        const c = line[index];
        if (in_string and c == '\\') {
            index += 1;
        } else if (c == '"') {
            in_string = !in_string;
        }
    }
    // A backslash on the last byte skips one past the end, never further.
    assert(index >= line.len);
    assert(index <= line.len + 1);
    return in_string;
}

pub fn extractFences(source: []const u8, out: []u8) Error![]const u8 {
    assert(source.len <= std.math.maxInt(u32));
    var scan: Scan = .{};
    try walkFences(source, &scan, null);
    var writer: Writer = .{ .buffer = out };
    if (!scan.has_blocks) {
        try writer.write(source);
        assert(writer.len == source.len);
        return writer.slice();
    }
    // Blocks win when they start a statement; otherwise outside text that holds one is
    // the program, which covers a stray closing fence or `js` helper blocks.
    const blocks = scan.blocks_start_statement or !scan.outside_has_statement;
    var ignored: Scan = .{};
    try walkFences(source, &ignored, .{ .out = &writer, .blocks = blocks });
    assert(ignored.has_blocks == scan.has_blocks);
    assert(writer.len <= out.len);
    return writer.slice();
}

/// `//` and `#` start a comment to the end of the line, except inside a string, which
/// may span lines.
pub fn stripComments(source: []const u8, out: []u8) Error![]const u8 {
    var writer: Writer = .{ .buffer = out };
    var quote: u8 = 0;
    var index: u32 = 0;
    while (index < source.len) {
        const c = source[index];
        if (quote != 0) {
            const width: u32 = if (c == '\\' and index + 1 < source.len) 2 else 1;
            try writer.write(source[index..][0..width]);
            if (c == quote) quote = 0;
            index += width;
            continue;
        }
        const slash = c == '/' and index + 1 < source.len and source[index + 1] == '/';
        if (slash or c == '#') {
            index = @intCast(std.mem.indexOfScalarPos(u8, source, index, '\n') orelse source.len);
            continue;
        }
        if (c == '"' or c == '\'') quote = c;
        try writer.write(source[index..][0..1]);
        index += 1;
    }
    // Comments end at a newline or the end, and escapes never step past the end.
    assert(index == source.len);
    // Stripping only removes bytes.
    assert(writer.len <= source.len);
    return writer.slice();
}

fn expectPrepared(source: []const u8, expected: []const u8) !void {
    var fenced: [512]u8 = undefined;
    var stripped: [512]u8 = undefined;
    assert(bytesNeeded(@intCast(source.len)) <= fenced.len);
    assert(fenced.len <= stripped.len);
    try std.testing.expectEqualStrings(expected, try prepare(source, &fenced, &stripped));
}

// Goal: grammar/003. Two blocks join, the second never closed, and backticks inside a
// double-quoted string are text. Prose outside the blocks is dropped.
test "fenced blocks join, and a fence inside a string is text" {
    try expectPrepared(
        "First part:\n```openui\nroot = Stack([a, b])\na = Text(\"use ``` here\")\n```\n" ++
            "And the rest:\n```openui\nb = Text(\"B\")\n",
        "root = Stack([a, b])\na = Text(\"use ``` here\")\nb = Text(\"B\")",
    );
}

// Goal: grammar/004. Comments end at the line, but markers inside single, double, and
// multi-line strings stay.
test "comments strip outside strings only" {
    try expectPrepared(
        "root = Stack([t]) // the page\n# a note\nt = Text(\"a // no\")\n" ++
            "u = Text('b # no')\nv = Text(\"one\n// still\")",
        "root = Stack([t]) \n\nt = Text(\"a // no\")\nu = Text('b # no')\n" ++
            "v = Text(\"one\n// still\")",
    );
}

test "code after the tag on the opening line, and openui-js blocks are skipped" {
    try expectPrepared(
        "```openui root = Stack([])\n```\n```openui-js\nx = 1\n```",
        "root = Stack([])",
    );
}

test "outside text holds the program when blocks do not start a statement" {
    try expectPrepared("root = Stack([])\n```js\nconsole.log(1)\n```", "root = Stack([])");
}

test "a full output buffer fails fast" {
    var small: [4]u8 = undefined;
    try std.testing.expectError(error.PrepareCapacityExhausted, stripComments("abcde", &small));
    try std.testing.expectEqualStrings("abcd", try stripComments("abcd", &small));
}

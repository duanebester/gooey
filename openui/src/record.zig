//! Transcript records: one finished reply in a conversation's append-only file.
//!
//! A record is a 32-byte header, the reply's text as streamed, then its `@Set` values:
//!
//!   magic "OUIT" (4) · version (2) · flags, zero (2) · reply_id (8) · text_bytes (4)
//!   override_count (4) · overrides_bytes (4) · crc32 of text and overrides (4)
//!
//! Integers are little-endian. Each override is a name length (1), the `$` name, a tag
//! (1), and a payload: nothing for null and booleans, an f64's 8 bytes for a number, or a
//! length (4) and bytes for a string. The header has no padding, so a record has no
//! unused bytes to leak (CLAUDE.md rule 21).
//!
//! An edit saves over its reply: a later record with the same `reply_id` supersedes the
//! earlier one, and `find` returns the newest. Superseded records stay until compaction.
//!
//! Resource sketch, for `GenUILimits.standard`: a record is at most 64 KiB of text plus
//! 256 overrides of at most 1,094 bytes, about 344 KiB, written from a buffer the caller
//! reserves at init. A file scan reads it once through a fixed chunk, checks one CRC, and
//! writes one 16-byte index entry per record, at most `index_count_max` (16,384) of them.
const std = @import("std");
const evaluate = @import("evaluate.zig");

const assert = std.debug.assert;
const GenUILimits = std.meta.Child(@FieldType(@import("gooey").ResourceLimits, "openui"));
const Crc32 = std.hash.Crc32;

pub const header_bytes: u32 = 32;
pub const magic = "OUIT".*;
pub const version: u16 = 1;

/// What one record may hold, from the app's openui budget.
pub const Bounds = struct {
    text_bytes_max: u32,
    override_count_max: u32,
    override_text_bytes_max: u32,

    pub fn of(comptime limits: GenUILimits) Bounds {
        return .{
            .text_bytes_max = limits.program.source_bytes_max,
            .override_count_max = limits.evaluate.state_count_max,
            .override_text_bytes_max = limits.evaluate.override_text_bytes_max,
        };
    }

    /// The largest override: name length, name, tag, and the larger payload.
    fn overrideBytesMax(self: Bounds) u32 {
        assert(self.override_text_bytes_max > 0);
        const payload = @max(8, 4 + self.override_text_bytes_max);
        return 1 + evaluate.override_name_bytes_max + 1 + payload;
    }

    /// The largest record, for sizing the write and recall buffers at init.
    pub fn recordBytesMax(self: Bounds) u32 {
        assert(self.text_bytes_max > 0);
        const overrides = self.override_count_max * self.overrideBytesMax();
        return header_bytes + self.text_bytes_max + overrides;
    }
};

pub const Header = struct {
    reply_id: u64,
    text_bytes: u32,
    override_count: u32,
    overrides_bytes: u32,
    crc: u32,

    pub fn payloadBytes(self: Header) u32 {
        return self.text_bytes + self.overrides_bytes;
    }
};

pub const Scalar = union(enum) { null_value, boolean: bool, number: f64, string: []const u8 };
pub const Override = struct { name: []const u8, value: Scalar };

const Tag = enum(u8) { null_value, false_value, true_value, number, string };

pub const EncodeError = error{
    TextTooLarge,
    OverrideCapacityExhausted,
    OverrideInvalid,
    OutputTooLarge,
};

/// Writes one record to `out` and returns the written part.
pub fn encode(
    bounds: Bounds,
    reply_id: u64,
    text: []const u8,
    overrides: []const Override,
    out: []u8,
) EncodeError![]const u8 {
    assert(bounds.recordBytesMax() > header_bytes);
    if (text.len > bounds.text_bytes_max) return error.TextTooLarge;
    if (overrides.len > bounds.override_count_max) return error.OverrideCapacityExhausted;
    if (out.len < header_bytes + text.len) return error.OutputTooLarge;
    @memcpy(out[header_bytes..][0..text.len], text);
    var used: u32 = header_bytes + @as(u32, @intCast(text.len));
    for (overrides) |override| {
        used = try encodeOverride(bounds, override, out, used);
    }
    const payload = out[header_bytes..used];
    const header: Header = .{
        .reply_id = reply_id,
        .text_bytes = @intCast(text.len),
        .override_count = @intCast(overrides.len),
        .overrides_bytes = used - header_bytes - @as(u32, @intCast(text.len)),
        .crc = Crc32.hash(payload),
    };
    writeHeader(header, out[0..header_bytes]);
    assert(used == header_bytes + header.payloadBytes());
    assert(used <= bounds.recordBytesMax());
    return out[0..used];
}

fn encodeOverride(bounds: Bounds, override: Override, out: []u8, start: u32) EncodeError!u32 {
    assert(start <= out.len);
    const name = override.name;
    const named = name.len >= 2 and name.len <= evaluate.override_name_bytes_max;
    if (!named or name[0] != '$') return error.OverrideInvalid;
    const string_bytes: u32 = switch (override.value) {
        .string => |text| if (text.len <= bounds.override_text_bytes_max)
            @intCast(text.len)
        else
            return error.OverrideInvalid,
        else => 0,
    };
    const payload: u32 = switch (override.value) {
        .null_value, .boolean => 0,
        .number => 8,
        .string => 4 + string_bytes,
    };
    const size = 1 + @as(u32, @intCast(name.len)) + 1 + payload;
    if (out.len - start < size) return error.OutputTooLarge;
    var at = start;
    out[at] = @intCast(name.len);
    @memcpy(out[at + 1 ..][0..name.len], name);
    at += 1 + @as(u32, @intCast(name.len));
    out[at] = @backingInt(switch (override.value) {
        .null_value => Tag.null_value,
        .boolean => |truth| if (truth) Tag.true_value else Tag.false_value,
        .number => Tag.number,
        .string => Tag.string,
    });
    at += 1;
    switch (override.value) {
        .null_value, .boolean => {},
        .number => |number| std.mem.writeInt(u64, out[at..][0..8], @bitCast(number), .little),
        .string => |text| {
            std.mem.writeInt(u32, out[at..][0..4], string_bytes, .little);
            @memcpy(out[at + 4 ..][0..text.len], text);
        },
    }
    assert(at + payload == start + size);
    return start + size;
}

fn writeHeader(header: Header, out: *[header_bytes]u8) void {
    assert(header.override_count == 0 or header.overrides_bytes > 0);
    out[0..4].* = magic;
    std.mem.writeInt(u16, out[4..6], version, .little);
    std.mem.writeInt(u16, out[6..8], 0, .little);
    std.mem.writeInt(u64, out[8..16], header.reply_id, .little);
    std.mem.writeInt(u32, out[16..20], header.text_bytes, .little);
    std.mem.writeInt(u32, out[20..24], header.override_count, .little);
    std.mem.writeInt(u32, out[24..28], header.overrides_bytes, .little);
    std.mem.writeInt(u32, out[28..32], header.crc, .little);
    assert(std.mem.eql(u8, out[0..4], &magic));
}

/// The header, or null when it is not one this version wrote within `bounds`.
pub fn parseHeader(bounds: Bounds, bytes: *const [header_bytes]u8) ?Header {
    assert(bounds.text_bytes_max > 0);
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return null;
    if (std.mem.readInt(u16, bytes[4..6], .little) != version) return null;
    if (std.mem.readInt(u16, bytes[6..8], .little) != 0) return null;
    const header: Header = .{
        .reply_id = std.mem.readInt(u64, bytes[8..16], .little),
        .text_bytes = std.mem.readInt(u32, bytes[16..20], .little),
        .override_count = std.mem.readInt(u32, bytes[20..24], .little),
        .overrides_bytes = std.mem.readInt(u32, bytes[24..28], .little),
        .crc = std.mem.readInt(u32, bytes[28..32], .little),
    };
    if (header.text_bytes > bounds.text_bytes_max) return null;
    if (header.override_count > bounds.override_count_max) return null;
    const overrides_max = header.override_count * bounds.overrideBytesMax();
    if (header.overrides_bytes > overrides_max) return null;
    assert(header_bytes + header.payloadBytes() <= bounds.recordBytesMax());
    return header;
}

pub const DecodeError = error{Corrupt};

pub const Record = struct {
    header: Header,
    text: []const u8,
    overrides: OverrideIterator,
};

/// Reads one whole record, as a recall does, checking its CRC and every override.
pub fn decode(bounds: Bounds, bytes: []const u8) DecodeError!Record {
    assert(bounds.text_bytes_max > 0);
    if (bytes.len < header_bytes) return error.Corrupt;
    const header = parseHeader(bounds, bytes[0..header_bytes]) orelse return error.Corrupt;
    if (bytes.len != header_bytes + header.payloadBytes()) return error.Corrupt;
    const payload = bytes[header_bytes..];
    if (Crc32.hash(payload) != header.crc) return error.Corrupt;
    const record: Record = .{
        .header = header,
        .text = payload[0..header.text_bytes],
        .overrides = .{
            .bounds = bounds,
            .bytes = payload[header.text_bytes..],
            .remaining = header.override_count,
        },
    };
    // Validate every override now, so a recall never applies half a record.
    var check = record.overrides;
    var count: u32 = 0;
    while (try check.next()) |_| count += 1;
    if (check.bytes.len != 0) return error.Corrupt;
    assert(count == header.override_count);
    return record;
}

pub const OverrideIterator = struct {
    bounds: Bounds,
    bytes: []const u8,
    remaining: u32,

    pub fn next(self: *OverrideIterator) DecodeError!?Override {
        assert(self.remaining <= self.bounds.override_count_max);
        if (self.remaining == 0) return null;
        const bytes = self.bytes;
        if (bytes.len < 1) return error.Corrupt;
        const name_len = bytes[0];
        if (name_len < 2 or name_len > evaluate.override_name_bytes_max) return error.Corrupt;
        if (bytes.len < 2 + @as(usize, name_len)) return error.Corrupt;
        const name = bytes[1..][0..name_len];
        if (name[0] != '$') return error.Corrupt;
        const tag = std.enums.fromInt(Tag, bytes[1 + name_len]) orelse return error.Corrupt;
        const rest = bytes[2 + name_len ..];
        const value, const payload = try decodeScalar(self.bounds, tag, rest);
        self.bytes = rest[payload..];
        self.remaining -= 1;
        return .{ .name = name, .value = value };
    }
};

fn decodeScalar(bounds: Bounds, tag: Tag, rest: []const u8) DecodeError!struct { Scalar, usize } {
    assert(bounds.override_text_bytes_max > 0);
    switch (tag) {
        .null_value => return .{ .null_value, 0 },
        .false_value => return .{ .{ .boolean = false }, 0 },
        .true_value => return .{ .{ .boolean = true }, 0 },
        .number => {
            if (rest.len < 8) return error.Corrupt;
            const bits = std.mem.readInt(u64, rest[0..8], .little);
            return .{ .{ .number = @bitCast(bits) }, 8 };
        },
        .string => {
            if (rest.len < 4) return error.Corrupt;
            const len = std.mem.readInt(u32, rest[0..4], .little);
            if (len > bounds.override_text_bytes_max) return error.Corrupt;
            if (rest.len - 4 < len) return error.Corrupt;
            return .{ .{ .string = rest[4..][0..len] }, 4 + len };
        },
    }
}

/// One record's place in the file. A record is read back by its offset; its header
/// holds the length.
pub const Entry = struct { reply_id: u64, offset: u64 };

comptime {
    assert(@sizeOf(Entry) == 16);
}

/// The newest record for `reply_id`: a later record supersedes an earlier one. A linear
/// scan from the end, at most `index.len` comparisons, run only on a recall.
pub fn find(index: []const Entry, reply_id: u64) ?Entry {
    assert(index.len <= std.math.maxInt(u32));
    var position = index.len;
    while (position > 0) {
        position -= 1;
        if (index[position].reply_id == reply_id) return index[position];
    }
    return null;
}

pub const Stop = enum { end, truncated, corrupt };

pub const Scan = struct {
    count: u32,
    /// Bytes from the start through the last whole, valid record; appends go here.
    valid_bytes: u64,
    stop: Stop,
};

pub const ScanError = error{ IndexCapacityExhausted, ReadFailed };

/// Indexes a file's records in order, streaming each payload through `chunk` to check
/// its CRC. Stops at the end, at a cut-off record (a crash mid-append), or at the first
/// invalid one; records after that are ignored. A full index is a capacity error.
pub fn scan(
    bounds: Bounds,
    reader: *std.Io.Reader,
    chunk: []u8,
    index: []Entry,
) ScanError!Scan {
    assert(chunk.len > 0);
    assert(index.len > 0);
    var result: Scan = .{ .count = 0, .valid_bytes = 0, .stop = .end };
    while (true) {
        var header_buffer: [header_bytes]u8 = undefined;
        const got = try readShort(reader, &header_buffer);
        if (got == 0) break;
        if (got < header_bytes) {
            result.stop = .truncated;
            break;
        }
        const header = parseHeader(bounds, &header_buffer) orelse {
            result.stop = .corrupt;
            break;
        };
        const verdict = try checkPayload(reader, chunk, header);
        if (verdict != .valid) {
            result.stop = if (verdict == .short) .truncated else .corrupt;
            break;
        }
        if (result.count == index.len) return error.IndexCapacityExhausted;
        index[result.count] = .{ .reply_id = header.reply_id, .offset = result.valid_bytes };
        result.count += 1;
        result.valid_bytes += header_bytes + header.payloadBytes();
    }
    assert(result.count <= index.len);
    return result;
}

fn readShort(reader: *std.Io.Reader, buffer: []u8) ScanError!usize {
    assert(buffer.len > 0);
    const got = reader.readSliceShort(buffer) catch return error.ReadFailed;
    assert(got <= buffer.len);
    return got;
}

const Verdict = enum { valid, short, mismatch };

/// Reads the payload in chunks, at most `ceil(payload / chunk)` reads, hashing as it goes.
fn checkPayload(reader: *std.Io.Reader, chunk: []u8, header: Header) ScanError!Verdict {
    assert(chunk.len > 0);
    var crc: Crc32 = .init();
    var remaining: u64 = header.payloadBytes();
    const reads_max = std.math.divCeil(u64, remaining, chunk.len) catch unreachable;
    var reads: u64 = 0;
    while (remaining > 0) : (reads += 1) {
        assert(reads < reads_max);
        const want: usize = @intCast(@min(remaining, chunk.len));
        const got = try readShort(reader, chunk[0..want]);
        crc.update(chunk[0..got]);
        if (got < want) return .short;
        remaining -= got;
    }
    return if (crc.final() == header.crc) .valid else .mismatch;
}

const test_bounds: Bounds = .{
    .text_bytes_max = 32,
    .override_count_max = 3,
    .override_text_bytes_max = 8,
};

// Goal: every scalar kind survives a round trip, bit for bit. Method: encode a reply with
// one override of each kind, including a negative zero, decode it, and compare.
test "a record round-trips its text and every override kind" {
    var buffer: [512]u8 = undefined;
    const overrides = [_]Override{
        .{ .name = "$n", .value = .{ .number = -0.0 } },
        .{ .name = "$team", .value = .{ .string = "Mine" } },
        .{ .name = "$on", .value = .{ .boolean = true } },
    };
    const bytes = try encode(test_bounds, 7, "root = Text(\"x\")", &overrides, &buffer);
    var record = try decode(test_bounds, bytes);
    try std.testing.expectEqual(@as(u64, 7), record.header.reply_id);
    try std.testing.expectEqualStrings("root = Text(\"x\")", record.text);
    const n = (try record.overrides.next()).?;
    try std.testing.expectEqualStrings("$n", n.name);
    const negative_zero: u64 = @bitCast(@as(f64, -0.0));
    try std.testing.expectEqual(negative_zero, @as(u64, @bitCast(n.value.number)));
    const team = (try record.overrides.next()).?;
    try std.testing.expectEqualStrings("Mine", team.value.string);
    try std.testing.expect((try record.overrides.next()).?.value.boolean);
    try std.testing.expectEqual(@as(?Override, null), try record.overrides.next());
}

// Goal: limits fill exactly and fail one past. Method: text at the cap, three overrides,
// an override string at its cap, and an output buffer exactly the record's size all
// work; one more of each fails with its own error.
test "encode fills each bound exactly and fails one past" {
    var buffer: [512]u8 = undefined;
    const text: [33]u8 = @splat('a');
    _ = try encode(test_bounds, 1, text[0..32], &.{}, &buffer);
    try std.testing.expectError(error.TextTooLarge, encode(test_bounds, 1, &text, &.{}, &buffer));
    const one: Override = .{ .name = "$s", .value = .{ .string = "12345678" } };
    const full = try encode(test_bounds, 1, "t", &.{ one, one, one }, &buffer);
    const four = encode(test_bounds, 1, "t", &.{ one, one, one, one }, &buffer);
    try std.testing.expectError(error.OverrideCapacityExhausted, four);
    const long: Override = .{ .name = "$s", .value = .{ .string = "123456789" } };
    const too_long = encode(test_bounds, 1, "t", &.{long}, &buffer);
    try std.testing.expectError(error.OverrideInvalid, too_long);
    const full_len = full.len;
    var exact: [512]u8 = undefined;
    _ = try encode(test_bounds, 1, "t", &.{ one, one, one }, exact[0..full_len]);
    const over = encode(test_bounds, 1, "t", &.{ one, one, one }, exact[0 .. full_len - 1]);
    try std.testing.expectError(error.OutputTooLarge, over);
    try std.testing.expect(full.len <= test_bounds.recordBytesMax());
}

// Goal: a scan indexes whole records and stops at damage. Method: three records, the
// third an edit of the first; a whole file indexes all three and `find` returns the edit.
// The file cut mid-record stops as truncated after two, and a flipped payload byte stops
// as corrupt; both report where the next append goes.
test "scan indexes records, finds edits, and stops at a cut or corrupt record" {
    var file: [512]u8 = undefined;
    var used: usize = 0;
    const items = [_]struct { u64, []const u8 }{
        .{ 1, "a = 1" },
        .{ 2, "b = 2" },
        .{ 1, "a = 3" },
    };
    for (items) |item| {
        used += (try encode(test_bounds, item[0], item[1], &.{}, file[used..])).len;
    }
    const record_bytes = header_bytes + 5;
    var chunk: [3]u8 = undefined;
    var index: [3]Entry = undefined;
    var whole: std.Io.Reader = .fixed(file[0..used]);
    const all = try scan(test_bounds, &whole, &chunk, &index);
    try std.testing.expectEqual(Stop.end, all.stop);
    try std.testing.expectEqual(@as(u32, 3), all.count);
    try std.testing.expectEqual(@as(u64, record_bytes * 2), find(&index, 1).?.offset);
    var cut: std.Io.Reader = .fixed(file[0 .. used - 1]);
    const short = try scan(test_bounds, &cut, &chunk, &index);
    try std.testing.expectEqual(Stop.truncated, short.stop);
    try std.testing.expectEqual(@as(u64, record_bytes * 2), short.valid_bytes);
    file[record_bytes + header_bytes] ^= 1;
    var flipped: std.Io.Reader = .fixed(file[0..used]);
    const bad = try scan(test_bounds, &flipped, &chunk, &index);
    try std.testing.expectEqual(Stop.corrupt, bad.stop);
    try std.testing.expectEqual(@as(u32, 1), bad.count);
    const second = file[record_bytes..][0..record_bytes];
    try std.testing.expectError(error.Corrupt, decode(test_bounds, second));
}

// Goal: a full index fails fast. Method: an index of two holds two records exactly and
// the third fails with the capacity error instead of being dropped.
test "scan fills the index exactly and fails one past" {
    var file: [256]u8 = undefined;
    var used: usize = 0;
    for (0..3) |id| used += (try encode(test_bounds, id, "x = 1", &.{}, file[used..])).len;
    var chunk: [64]u8 = undefined;
    var index: [3]Entry = undefined;
    var two: std.Io.Reader = .fixed(file[0 .. used / 3 * 2]);
    const fits = try scan(test_bounds, &two, &chunk, index[0..2]);
    try std.testing.expectEqual(@as(u32, 2), fits.count);
    var three: std.Io.Reader = .fixed(file[0..used]);
    const over = scan(test_bounds, &three, &chunk, index[0..2]);
    try std.testing.expectError(error.IndexCapacityExhausted, over);
}

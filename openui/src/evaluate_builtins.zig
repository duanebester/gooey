//! Eager built-ins share the evaluator's per-run comparison and scan budget.
const std = @import("std");
const assert = std.debug.assert;
const evaluate = @import("evaluate.zig");
const Value = evaluate.Value;
const Store = evaluate.Store;
const dropped = evaluate.dropped;
const null_value = evaluate.null_value;
const isNull = evaluate.isNull;
const toNumber = evaluate.toNumber;
const finite = evaluate.finite;
const numberValue = evaluate.numberValue;
const parseNumber = evaluate.parseNumber;
const looseEqual = evaluate.looseEqual;
const compare = evaluate.compare;

const Builtin = enum(u8) {
    count,
    first,
    last,
    sum,
    avg,
    min,
    max,
    filter,
    sort,
    round,
    abs,
    floor,
    ceil,
};

/// Built-in functions (section 3.4). `@Each` (section 3.5) is not here: its template is
/// evaluated once per element, so the evaluator runs it as its own steps.
const builtin_functions = [_]struct { name: []const u8, builtin: Builtin }{
    .{ .name = "Count", .builtin = .count }, .{ .name = "First", .builtin = .first },
    .{ .name = "Last", .builtin = .last },   .{ .name = "Sum", .builtin = .sum },
    .{ .name = "Avg", .builtin = .avg },     .{ .name = "Min", .builtin = .min },
    .{ .name = "Max", .builtin = .max },     .{ .name = "Filter", .builtin = .filter },
    .{ .name = "Sort", .builtin = .sort },   .{ .name = "Round", .builtin = .round },
    .{ .name = "Abs", .builtin = .abs },     .{ .name = "Floor", .builtin = .floor },
    .{ .name = "Ceil", .builtin = .ceil },
};

pub fn find(name: []const u8) ?Builtin {
    assert(name.len > 0);
    assert(builtin_functions.len > 0);
    for (builtin_functions) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.builtin;
    }
    return null;
}

fn argAt(args: []const Value, index: usize) Value {
    assert(index < 8);
    return if (index < args.len) args[index] else null_value;
}

pub fn call(store: *Store, builtin: Builtin, args: []const Value, indices: *const [2][]u32) Value {
    assert(indices[0].len == indices[1].len);
    assert(indices[0].len <= store.values.len);
    assert(store.value_count <= store.values.len);
    const first = argAt(args, 0);
    return switch (builtin) {
        .count => numberValue(if (first.tag == .array) @floatFromInt(first.b) else 0),
        .first => if (first.tag == .array and first.b > 0) store.values[first.a] else null_value,
        .last => if (first.tag == .array and first.b > 0)
            store.values[first.a + first.b - 1]
        else
            null_value,
        .sum, .avg, .min, .max => aggregate(store, builtin, first),
        .round => numberValue(finite(@round(toNumber(store, first)))),
        .abs => numberValue(@abs(toNumber(store, first))),
        .floor => numberValue(finite(@floor(toNumber(store, first)))),
        .ceil => numberValue(finite(@ceil(toNumber(store, first)))),
        .filter => filter(store, first, argAt(args, 1), argAt(args, 2), argAt(args, 3)),
        .sort => sort(store, first, argAt(args, 1), argAt(args, 2), indices),
    };
}

fn aggregate(store: *Store, builtin: Builtin, list: Value) Value {
    assert(builtin == .sum or builtin == .avg or builtin == .min or builtin == .max);
    if (list.tag != .array) return null_value;
    if (list.b == 0) return if (builtin == .sum) numberValue(0) else null_value;
    var total: f64 = 0;
    var low = std.math.inf(f64);
    var high = -std.math.inf(f64);
    for (store.span(list)) |element| {
        if (!store.charge_comparison(element, null_value)) return dropped;
        const number = toNumber(store, element);
        total += number;
        low = @min(low, number);
        high = @max(high, number);
    }
    assert(low <= high);
    const count: f64 = @floatFromInt(list.b);
    return numberValue(finite(switch (builtin) {
        .sum => total,
        .avg => total / count,
        .min => low,
        .max => high,
        else => unreachable,
    }));
}

/// The element's sort or filter key: the element itself, or its field.
fn keyOf(store: *Store, element: Value, name: Value) Value {
    if (name.tag != .string or name.b == 0) return element;
    if (element.tag != .object) return null_value;
    return evaluate.member(store, element, store.text(name));
}

fn filter(store: *Store, list: Value, name: Value, op: Value, wanted: Value) Value {
    if (list.tag != .array) return null_value;
    const operator = if (op.tag == .string) store.text(op) else "==";
    const start = store.reserveValues(list.b) orelse return dropped;
    assert(list.a + list.b <= start);
    var used: u32 = 0;
    for (0..list.b) |offset| {
        const element = store.values[list.a + offset];
        const key = keyOf(store, element, name);
        if (store.limit != null) return dropped;
        if (!store.charge_comparison(key, wanted)) return dropped;
        const keep = if (std.mem.eql(u8, operator, "!="))
            !looseEqual(store, key, wanted)
        else if (std.mem.eql(u8, operator, ">"))
            compare(store, key, wanted) == .gt
        else if (std.mem.eql(u8, operator, "<"))
            compare(store, key, wanted) == .lt
        else if (std.mem.eql(u8, operator, ">="))
            compare(store, key, wanted) != .lt
        else if (std.mem.eql(u8, operator, "<="))
            compare(store, key, wanted) != .gt
        else
            looseEqual(store, key, wanted);
        if (!keep) continue;
        store.values[start + used] = element;
        used += 1;
    }
    assert(used <= list.b);
    store.shrinkValues(start, used);
    return .{ .tag = .array, .a = start, .b = used };
}

/// Bottom-up stable merge sort. Two index buffers cost 8 bytes per configured
/// element. Each of ceil(log2(n)) sequential passes compares fewer than n pairs.
fn sort(store: *Store, list: Value, name: Value, direction: Value, indices: *const [2][]u32) Value {
    if (list.tag != .array) return list;
    if (list.b > indices[0].len) return store.notice(.sort);
    assert(list.b <= indices[1].len);
    const elements = store.span(list);
    const start = store.reserveValues(list.b) orelse return dropped;
    assert(list.a + list.b <= start);
    const descending = direction.tag == .string and std.mem.eql(u8, store.text(direction), "desc");
    var source = indices[0][0..list.b];
    var target = indices[1][0..list.b];
    for (source, 0..) |*slot, index| slot.* = @intCast(index);
    var width: u32 = 1;
    while (width < list.b) : (width *= 2) {
        assert(width <= std.math.maxInt(u32) / 2);
        var start_run: u32 = 0;
        while (start_run < list.b) {
            const middle = start_run + @min(width, list.b - start_run);
            const end = middle + @min(width, list.b - middle);
            var left = start_run;
            var right = middle;
            for (target[start_run..end]) |*slot| {
                var take_left = right == end;
                if (left < middle and right < end) {
                    const a = keyOf(store, elements[source[left]], name);
                    if (store.limit != null) return dropped;
                    const b = keyOf(store, elements[source[right]], name);
                    if (store.limit != null) return dropped;
                    if (!store.charge_comparison(a, b)) return dropped;
                    const order = sortOrder(store, a, b);
                    // Always take the earlier run on a tie, even when descending.
                    take_left = if (descending) order != .lt else order != .gt;
                }
                if (take_left) {
                    assert(left < middle);
                    slot.* = source[left];
                    left += 1;
                } else {
                    assert(right < end);
                    slot.* = source[right];
                    right += 1;
                }
            }
            assert(left == middle);
            assert(right == end);
            start_run = end;
        }
        std.mem.swap([]u32, &source, &target);
    }
    const result = store.values[start..][0..list.b];
    for (result, source) |*slot, index| slot.* = elements[index];
    return .{ .tag = .array, .a = start, .b = list.b };
}

/// Numbers and numeric strings compare as numbers; other text by locale collation;
/// null sorts as "".
fn sortOrder(store: *const Store, left: Value, right: Value) std.math.Order {
    const a = if (isNull(left)) "" else if (left.tag == .string) store.text(left) else null;
    const b = if (isNull(right)) "" else if (right.tag == .string) store.text(right) else null;
    if (a == null or b == null) {
        return std.math.order(toNumber(store, left), toNumber(store, right));
    }
    const x = parseNumber(a.?);
    const y = parseNumber(b.?);
    if (x != null and y != null and a.?.len > 0 and b.?.len > 0) return std.math.order(x.?, y.?);
    return collate(a.?, b.?);
}

/// An approximation of root locale collation: compare base letters (case and common
/// Latin-1 accents folded) first, then lowercase before uppercase, then bytes.
fn collate(a: []const u8, b: []const u8) std.math.Order {
    var buffer_a: [256]u8 = undefined;
    var buffer_b: [256]u8 = undefined;
    const base_a = fold(a, &buffer_a);
    const base_b = fold(b, &buffer_b);
    assert(base_a.len <= a.len);
    assert(base_b.len <= b.len);
    const base = std.mem.order(u8, base_a, base_b);
    if (base != .eq) return base;
    // Accents next, unaccented first: compare case-folded bytes in forward order, where
    // ASCII `e` sorts below the UTF-8 lead byte of `é`.
    const accent = orderLower(a, b);
    if (accent != .eq) return accent;
    // Case last, lowercase first: ASCII uppercase is below lowercase, so reverse.
    return std.mem.order(u8, b, a);
}

fn orderLower(a: []const u8, b: []const u8) std.math.Order {
    assert(a.len <= std.math.maxInt(u32));
    assert(b.len <= std.math.maxInt(u32));
    for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
        const order = std.math.order(std.ascii.toLower(x), std.ascii.toLower(y));
        if (order != .eq) return order;
    }
    return std.math.order(a.len, b.len);
}

fn fold(text: []const u8, out: *[256]u8) []const u8 {
    var length: usize = 0;
    var index: usize = 0;
    while (index < text.len and length < out.len) {
        var byte = std.ascii.toLower(text[index]);
        index += 1;
        // Two-byte UTF-8 for U+00C0..U+00FF folds to its base letter.
        if (byte == 0xC3 and index < text.len) {
            byte = latinBase(text[index] | 0x20);
            index += 1;
        }
        out[length] = byte;
        length += 1;
    }
    // Each output byte consumes at least one input byte.
    assert(length <= index);
    assert(index <= text.len);
    return out[0..length];
}

fn latinBase(second: u8) u8 {
    // The caller lowercases the continuation byte by setting bit 0x20.
    assert(second & 0x20 != 0);
    return switch (second) {
        0xA0...0xA6 => 'a',
        0xA7 => 'c',
        0xA8...0xAB => 'e',
        0xAC...0xAF => 'i',
        0xB1 => 'n',
        0xB2...0xB6, 0xB8 => 'o',
        0xB9...0xBC => 'u',
        0xBD, 0xBF => 'y',
        else => second,
    };
}

test "reverse order at capacity needs only half a comparison per element per pass" {
    // Eight passes of merging disjoint runs exhaust exactly 128 * 8 units. An
    // insertion sort would run out of work before finishing the first 46 items.
    var values: [512]Value = undefined;
    var store: Store = .{ .values = &values, .bytes = &.{}, .comparison_work_left = 1024 };
    const start = store.reserveValues(256).?;
    for (values[0..256], 0..) |*slot, index| slot.* = numberValue(@floatFromInt(256 - index));
    const list: Value = .{ .tag = .array, .a = start, .b = 256 };
    var indices: [2][256]u32 = undefined;
    const result = sort(&store, list, null_value, null_value, &.{ &indices[0], &indices[1] });
    try std.testing.expectEqual(@as(?evaluate.Limit, null), store.limit);
    try std.testing.expectEqual(0, store.comparison_work_left);
    try std.testing.expectEqual(256, result.b);
    for (store.span(result), 1..) |item, index| {
        try std.testing.expectEqual(@as(f64, @floatFromInt(index)), item.number());
    }
}

// Goal: review finding 4. Base letters first, then unaccented before accented, then
// lowercase before uppercase.
test "collation orders accents and case after base letters" {
    try std.testing.expectEqual(std.math.Order.lt, collate("e", "\u{e9}"));
    try std.testing.expectEqual(std.math.Order.lt, collate("\u{e9}", "f"));
    try std.testing.expectEqual(std.math.Order.lt, collate("b", "B"));
    try std.testing.expectEqual(std.math.Order.lt, collate("B", "c"));
}

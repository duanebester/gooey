//! Tree JSON expands shared references. Bound both emitted bytes and traversal work,
//! even when the caller supplies a growing writer. Discard partial output on error.
const std = @import("std");
const catalog = @import("catalog.zig");
const evaluate = @import("evaluate.zig");
const Store = evaluate.Store;
const Value = evaluate.Value;
const assert = std.debug.assert;

const Emit = union(enum) { value: Value, raw: []const u8, text: []const u8 };
pub const write_stack_max: u32 = 1024;

const Output = struct {
    target: *std.Io.Writer,
    bytes_left: u64,
    work_left: u64,

    fn writeAll(self: *Output, bytes: []const u8) !void {
        if (bytes.len > self.bytes_left) return error.JsonBytesExhausted;
        self.bytes_left -= bytes.len;
        try self.target.writeAll(bytes);
    }

    fn visit(self: *Output) !void {
        if (self.work_left == 0) return error.JsonWorkExhausted;
        self.work_left -= 1;
    }
};

/// Writes a value as the fixtures' tree JSON (Appendix B): a component is
/// `{type, props}` without null props, an action `{actions:[{action, args}]}`, and a
/// binding `{"$binding": name}`. Iterative, with a fixed stack of `write_stack_max`.
pub fn writeJson(
    store: *const Store,
    specs: []const catalog.ComponentSpec,
    root: Value,
    target: *std.Io.Writer,
) !void {
    // Components index `specs`, so a writer without the catalog cannot name them.
    assert(specs.len > 0);
    assert(store.values.len <= std.math.maxInt(u32));
    assert(store.bytes.len <= std.math.maxInt(u32));
    // Allow one number-sized token per slot plus root, and worst-case escaping of
    // each arena byte. An action pair schedules at most seven tasks plus its close.
    const slots = @as(u64, store.values.len) + 1;
    var output: Output = .{
        .target = target,
        .bytes_left = slots * evaluate.number_text_bytes_max + 6 * @as(u64, store.bytes.len),
        .work_left = 2 + 8 * @as(u64, store.values.len),
    };
    const writer = &output;
    var stack: [write_stack_max]Emit = undefined;
    stack[0] = .{ .value = root };
    var count: u32 = 1;
    // Every push is either popped or still on the fixed stack at failure. Props
    // skipped without a push are charged separately by scheduleComponent.
    while (count > 0) {
        try writer.visit();
        count -= 1;
        switch (stack[count]) {
            .raw => |raw| try writer.writeAll(raw),
            .text => |text| try writeString(writer, text),
            .value => |value| count = try writeValue(store, specs, value, writer, &stack, count),
        }
    }
    assert(count == 0);
}

fn pushEmit(stack: *[write_stack_max]Emit, count: *u32, item: Emit) !void {
    assert(count.* <= write_stack_max);
    if (count.* == write_stack_max) return error.WriteStackExhausted;
    stack[count.*] = item;
    count.* += 1;
    assert(count.* <= write_stack_max);
}

/// Writes scalars and schedules a container's parts in reverse; returns the new count.
fn writeValue(
    store: *const Store,
    specs: []const catalog.ComponentSpec,
    value: Value,
    writer: *Output,
    stack: *[write_stack_max]Emit,
    start_count: u32,
) !u32 {
    // The caller popped this value, so its slot is free.
    assert(start_count < write_stack_max);
    var count = start_count;
    switch (value.tag) {
        .null_value, .dropped => try writer.writeAll("null"),
        .boolean => try writer.writeAll(if (value.a != 0) "true" else "false"),
        .number => {
            var buffer: [evaluate.number_text_bytes_max]u8 = undefined;
            try writer.writeAll(evaluate.formatNumber(value.number(), &buffer));
        },
        .string => try writeString(writer, store.text(value)),
        .binding => {
            try writer.writeAll("{\"$binding\":");
            try writeString(writer, store.text(value));
            try writer.writeAll("}");
        },
        .array => {
            const items = store.span(value);
            try pushEmit(stack, &count, .{ .raw = "]" });
            var index = items.len;
            while (index > 0) {
                index -= 1;
                try pushEmit(stack, &count, .{ .value = items[index] });
                if (index > 0) try pushEmit(stack, &count, .{ .raw = "," });
            }
            try writer.writeAll("[");
        },
        .object => try schedulePairs(store, value, writer, stack, &count, "{", "}"),
        .action => try schedulePairs(store, value, writer, stack, &count, "{\"actions\":[", "]}"),
        .component => try scheduleComponent(store, specs, value, writer, stack, &count),
    }
    assert(count <= write_stack_max);
    return count;
}

fn schedulePairs(
    store: *const Store,
    value: Value,
    writer: *Output,
    stack: *[write_stack_max]Emit,
    count: *u32,
    open: []const u8,
    close: []const u8,
) !void {
    assert(value.tag == .object or value.tag == .action);
    const pairs = store.span(value);
    assert(pairs.len == @as(usize, value.b) * 2);
    const steps = value.tag == .action;
    try pushEmit(stack, count, .{ .raw = close });
    var pair = value.b;
    while (pair > 0) {
        pair -= 1;
        if (steps) try pushEmit(stack, count, .{ .raw = "}" });
        try pushEmit(stack, count, .{ .value = pairs[pair * 2 + 1] });
        if (steps) try pushEmit(stack, count, .{ .raw = ",\"args\":" });
        try pushEmit(stack, count, .{ .raw = if (steps) "" else ":" });
        try pushEmit(stack, count, .{ .text = store.text(pairs[pair * 2]) });
        if (steps) try pushEmit(stack, count, .{ .raw = "{\"action\":" });
        if (pair > 0) try pushEmit(stack, count, .{ .raw = "," });
    }
    try writer.writeAll(open);
}

fn scheduleComponent(
    store: *const Store,
    specs: []const catalog.ComponentSpec,
    value: Value,
    writer: *Output,
    stack: *[write_stack_max]Emit,
    count: *u32,
) !void {
    assert(value.tag == .component);
    assert(value.component < specs.len);
    const spec = specs[value.component];
    const props = store.span(value);
    try pushEmit(stack, count, .{ .raw = "}}" });
    var index = props.len;
    var later = false;
    while (index > 0) {
        index -= 1;
        if (evaluate.isNull(props[index])) {
            try writer.visit();
            continue;
        }
        if (later) try pushEmit(stack, count, .{ .raw = "," });
        try pushEmit(stack, count, .{ .value = props[index] });
        try pushEmit(stack, count, .{ .raw = ":" });
        try pushEmit(stack, count, .{ .text = spec.props[index].name });
        later = true;
    }
    // Pushed in reverse, so each comma pops before the prop it follows.
    try writer.writeAll("{\"type\":");
    try writeString(writer, spec.name);
    try writer.writeAll(",\"props\":{");
}

fn writeString(writer: *Output, text: []const u8) !void {
    const hex = "0123456789abcdef";
    try writer.writeAll("\"");
    for (text) |byte| {
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            0...0x1F => try writer.writeAll(&.{
                '\\', 'u', '0', '0', hex[byte >> 4], hex[byte & 15],
            }),
            else => try writer.writeAll(&.{byte}),
        }
    }
    try writer.writeAll("\"");
}

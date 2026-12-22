//! Renders an assembled OpenUI program as native Gooey UI. The walk is iterative: one
//! fixed work stack of node visits and box closes, opened and closed with `cx.beginBox`
//! and `cx.endBox`. Generated content must never crash the host (language.md, section 10),
//! so every bound here degrades output instead of panicking:
//!
//! - Box depth stops at `box_depth_max`, below core's `ResourceLimits.build.box_depth_max`.
//!   Leaves drawn as a box (Tag, Metric, Button) count toward it like containers.
//! - A value reused in many places is visited once per use (section 2.3), which can
//!   grow exponentially, so at most `visit_count_max` components render per frame.
//! - The work stack holds `stack_count_max` items and takes at most `push_count_max`
//!   pushes per frame, which bounds the walk loop.
//! - A string longer than `text_bytes_max` is cut.
//!
//! Every degradation counts in `Stats.truncated`, and `Stats.bound` names the first limit
//! reached, so the app can report it. Raising the named limit removes it.
//!
//! The renderer draws the evaluator's value tree (evaluate.zig), built with `specs`. The
//! evaluator resolves references, cycles, state, and expressions once per rebuild; the
//! renderer only lays out components and runs every frame.
//!
//! Each visit emits at most three elements. A button spends two elements, one key, one
//! handler and two label copies. Check the whole component before emitting any of it.
//! The reply owns the walk stack (at most 2048 × 16 bytes), off the WASM call stack.
const std = @import("std");
const test_limits = @import("test_limits.zig").limits;
const gooey = @import("gooey");
const catalog = @import("catalog.zig");
const evaluate = @import("evaluate.zig");

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Theme = gooey.Theme;
const Value = evaluate.Value;

/// The renderer's capacities, from the app's `Budget.openui.render`.
pub const Limits = @import("limits.zig").GenUILimits.Render;

/// Relationships among these limits. The one with core's box depth is checked by
/// `Budget`, and again by `render` against `cx.limits()`.
pub fn validate(comptime self: Limits) void {
    assert(self.box_depth_max > 0);
    // A visit pushes its own close plus its children; one stack slot per box is the floor.
    assert(self.stack_count_max >= self.box_depth_max * 2);
    assert(self.push_count_max >= self.stack_count_max);
    assert(self.text_bytes_max > 0);
    if (self.text_bytes_max > self.text_bytes_frame_max) {
        @compileError(std.fmt.comptimePrint(
            "OpenUI.render.text_bytes_max = {d} exceeds text_bytes_frame_max = {d}",
            .{ self.text_bytes_max, self.text_bytes_frame_max },
        ));
    }
}

pub const Bound = enum(u8) {
    box_depth,
    visit_count,
    stack_count,
    push_count,
    text_bytes,
    text_bytes_frame,
    element_count_frame,
    button_count,
};

/// The standard catalog. Field order is positional argument order.
pub const Stack = struct {
    pub const openui_name = "Stack";
    children: catalog.Children,
    direction: ?enum { row, column } = null,
};
pub const Card = struct {
    pub const openui_name = "Card";
    title: []const u8,
    children: ?catalog.Children = null,
};
pub const Text = struct {
    pub const openui_name = "Text";
    text: []const u8,
    variant: ?enum { body, heading } = null,
};
pub const Tag = struct {
    pub const openui_name = "Tag";
    text: []const u8,
    color: ?enum { gray, green, red } = null,
};
pub const Metric = struct {
    pub const openui_name = "Metric";
    label: []const u8,
    value: f64,
};
pub const Button = struct {
    pub const openui_name = "Button";
    label: []const u8,
    action: ?catalog.Action = null,
    variant: ?enum { primary, secondary } = null,
};

pub const components = [_]type{ Stack, Card, Text, Tag, Metric, Button };
pub const specs = catalog.specsOf(&components);
pub const root_component = "Stack";

const Kind = enum(u8) { stack, card, text, tag, metric, button };

comptime {
    // `Kind` follows `components`, so a spec index is its kind.
    assert(specs.len == @typeInfo(Kind).@"enum".field_names.len);
    for (specs, @typeInfo(Kind).@"enum".field_names) |spec, name| {
        assert(std.ascii.eqlIgnoreCase(spec.name, name));
    }
}

pub const Options = struct {
    stack: []Item,
    /// Bound by the app with a `u32` argument; a click sends the button's ordinal in tree
    /// order among this frame's buttons.
    on_button: ?gooey.Handler,
    /// Filled with each rendered button's evaluated action, by ordinal, so a click can
    /// run it with `Evaluator.runAction`. Buttons past its length get null.
    button_actions: []Value = &.{},
    /// Filled with each rendered button's label, by ordinal, beside `button_actions`, so
    /// a button without an action can send its label (upstream's `@ToAssistant(label)`).
    button_labels: []Value = &.{},
};

pub const Stats = struct {
    elements: u32 = 0,
    text_bytes: u32 = 0,
    visits: u32 = 0,
    pushes: u32 = 0,
    /// Buttons rendered, in tree order; a click sends the button's ordinal.
    buttons: u32 = 0,
    /// Components skipped or strings cut because a bound was reached.
    truncated: u32 = 0,
    /// The first bound reached this frame, the limit to raise.
    bound: ?Bound = null,
};

pub const Item = struct {
    tag: enum(u8) { visit, close },
    /// `visit`: the value to render. `close`: unused.
    value: Value,
};

/// Renders `root`, a value the evaluator built with `specs`, from `store`.
pub fn render(
    cx: *Cx,
    comptime limits: Limits,
    store: *const evaluate.Store,
    root: Value,
    options: *const Options,
) Stats {
    comptime validate(limits);
    // The root box and the app's own boxes need room above the generated tree.
    assert(limits.box_depth_max + Limits.app_box_depth_reserve <= cx.limits().build.box_depth_max);
    assert(root.tag == .component or root.tag == .null_value);
    assert(options.stack.len == limits.stack_count_max);
    const window = gooey.internals.cx.windowOf(cx);
    const frame = window.built();
    const host = cx.limits();
    const used = usedButtonRecords(window);
    var walker: Walker(limits) = .{
        .cx = cx,
        .store = store,
        .options = options,
        .depth_max = @min(limits.box_depth_max, host.build.box_depth_max - window.open_depth),
        .elements_max = @min(limits.element_count_frame_max, window.nodes.len - window.node_count),
        .bytes_max = @min(limits.text_bytes_frame_max, frame.text_bytes.len - frame.text_len),
        .buttons_max = @min(
            host.build.key_count_frame_max -| window.keys.count,
            frame.handlers.len - frame.handler_count,
            host.records.hit_record_count_frame_max -| used.hits,
            host.a11y.element_count_max -| used.a11y,
        ),
    };
    const start_nodes = window.node_count;
    const start_bytes = frame.text_len;
    if (root.tag != .component) return walker.stats;
    _ = walker.push(.{ .tag = .visit, .value = root });
    var guard: u32 = 0;
    while (walker.count > 0) : (guard += 1) {
        // Every iteration pops one item, and only `push_count_max` pushes ever happen.
        assert(guard < limits.push_count_max);
        walker.count -= 1;
        walker.step(options.stack[walker.count]);
    }
    assert(window.node_count - start_nodes == walker.stats.elements);
    assert(frame.text_len - start_bytes == walker.stats.text_bytes);
    assert(walker.depth == 0);
    assert(walker.stats.pushes <= limits.push_count_max);
    if (walker.stats.truncated > 0) assert(walker.stats.bound != null);
    return walker.stats;
}

const UsedRecords = struct { hits: u32, a11y: u32 };

// `frame.hit_count` and `frame.a11y_count` stay zero until emit, so count what the host
// already built before this reply to bound generated buttons against remaining capacity.
fn usedButtonRecords(window: *const gooey.internals.window.Window) UsedRecords {
    assert(window.node_count <= window.nodes.len);
    var hits: u32 = 0;
    var a11y: u32 = 0;
    for (window.nodes[0..window.node_count]) |*node| {
        if (node.hit) hits += 1;
        if (node.a11y != null) a11y += 1;
    }
    assert(hits <= window.node_count);
    assert(a11y <= window.node_count);
    return .{ .hits = hits, .a11y = a11y };
}

fn Walker(comptime limits: Limits) type {
    return struct {
        cx: *Cx,
        store: *const evaluate.Store,
        options: *const Options,
        depth_max: u32,
        elements_max: u32,
        bytes_max: u32,
        buttons_max: u32,
        count: u32 = 0,
        depth: u32 = 0,
        stats: Stats = .{},

        const Self = @This();

        fn note(self: *Self, bound: Bound) void {
            self.stats.truncated += 1;
            if (self.stats.bound == null) self.stats.bound = bound;
            assert(self.stats.bound != null);
            assert(self.stats.truncated > 0);
        }

        fn push(self: *Self, item: Item) bool {
            assert(self.count <= limits.stack_count_max);
            assert(self.stats.pushes <= limits.push_count_max);
            if (self.stats.pushes == limits.push_count_max) {
                self.note(.push_count);
                return false;
            }
            if (self.count == limits.stack_count_max) {
                self.note(.stack_count);
                return false;
            }
            self.options.stack[self.count] = item;
            self.count += 1;
            self.stats.pushes += 1;
            assert(self.count <= limits.stack_count_max);
            assert(self.stats.pushes <= limits.push_count_max);
            return true;
        }

        fn step(self: *Self, item: Item) void {
            // The caller popped `item`, so its slot is free.
            assert(self.count < limits.stack_count_max);
            assert(self.depth <= limits.box_depth_max);
            switch (item.tag) {
                .close => {
                    assert(self.depth > 0);
                    self.cx.endBox();
                    self.depth -= 1;
                },
                .visit => self.visit(item.value),
            }
        }

        /// Children lists hold components and nulls only (the evaluator filters them), so
        /// anything else renders nothing.
        fn visit(self: *Self, value: Value) void {
            if (value.tag != .component) return;
            assert(value.component < specs.len);
            assert(self.stats.visits <= limits.visit_count_max);
            if (self.stats.visits == limits.visit_count_max) {
                self.note(.visit_count);
                return;
            }
            self.stats.visits += 1;
            const props = self.store.span(value);
            assert(props.len == specs[value.component].props.len);
            const kind: Kind = @fromBackingInt(@intCast(value.component));
            self.emit(kind, props, value.a);
        }

        fn pushList(self: *Self, list: Value) void {
            if (list.tag != .array) return;
            const children = self.store.span(list);
            assert(children.len <= self.store.value_count);
            var index = children.len;
            while (index > 0) {
                index -= 1;
                if (!self.push(.{ .tag = .visit, .value = children[index] })) return;
            }
        }

        fn emit(self: *Self, kind: Kind, props: []const Value, id: u32) void {
            assert(props.len == specs[@backingInt(kind)].props.len);
            // A component's props are its span in the store, and every kind has a prop.
            assert(id < self.store.value_count);
            switch (kind) {
                .stack => {
                    const row = (self.choice(kind, 1, props[1]) orelse 1) == 0;
                    const box: ui.Box = .{
                        .style = .{
                            .direction = if (row) .row else .column,
                            .gap = 12,
                            // Fill the parent's width, so wrapped text has a width to wrap at.
                            .width = .{ .grow = 1 },
                        },
                    };
                    if (!self.open(&box, null)) return;
                    self.pushList(props[0]);
                },
                .card => self.emitCard(props),
                .text => {
                    const heading = (self.choice(kind, 1, props[1]) orelse 0) == 1;
                    const content = self.string(props[0]) orelse return;
                    if (!self.claim(.{ .elements = 1, .bytes = content.len })) return;
                    self.cx.render(ui.text(content, .{
                        .size = if (heading) 20 else 14,
                        .weight = if (heading) .semibold else .regular,
                        .wrap = .words,
                    }));
                },
                .tag => self.emitTag(props),
                .metric => self.emitMetric(props),
                .button => self.emitButton(props, id),
            }
        }

        /// Opens a box and queues its close. At full depth, or with a full work stack, the
        /// component is skipped instead of exceeding core's limit.
        fn open(self: *Self, box: *const ui.Box, title: ?[]const u8) bool {
            if (!self.box_fits()) return false;
            if (!self.push(.{ .tag = .close, .value = evaluate.null_value })) return false;
            const elements: u32 = if (title == null) 1 else 2;
            const bytes = if (title) |text| text.len else 0;
            if (!self.claim(.{ .elements = elements, .bytes = bytes })) {
                self.count -= 1;
                return false;
            }
            self.cx.beginBox(box);
            self.depth += 1;
            assert(self.depth <= limits.box_depth_max);
            return true;
        }

        fn claim(self: *Self, cost: struct { elements: u32, bytes: usize }) bool {
            assert(self.stats.elements <= self.elements_max);
            assert(self.stats.text_bytes <= self.bytes_max);
            if (cost.elements > self.elements_max - self.stats.elements) {
                self.note(.element_count_frame);
                return false;
            }
            if (cost.bytes > self.bytes_max - self.stats.text_bytes) {
                self.note(.text_bytes_frame);
                return false;
            }
            self.stats.elements += cost.elements;
            self.stats.text_bytes += @intCast(cost.bytes);
            return true;
        }

        fn box_fits(self: *Self) bool {
            assert(self.depth <= self.depth_max);
            if (self.depth < self.depth_max) return true;
            self.note(.box_depth);
            return false;
        }

        fn emitCard(self: *Self, props: []const Value) void {
            assert(props.len == 2);
            const title = self.string(props[0]) orelse return;
            const box: ui.Box = .{ .style = .{
                .padding = .all(16),
                .gap = 10,
                .background = .surface,
                .border = .{ .width = 1 },
                .corner_radius = .all(10),
                .width = .{ .grow = 1 },
            } };
            if (!self.open(&box, title)) return;
            assert(self.depth > 0);
            self.cx.render(ui.text(title, .{ .size = 16, .weight = .semibold }));
            self.pushList(props[1]);
        }

        fn emitTag(self: *Self, props: []const Value) void {
            assert(props.len == 2);
            const content = self.string(props[0]) orelse return;
            assert(content.len <= limits.text_bytes_max);
            // Status hues are too light for small text on some themes. Alert colors keep the
            // hue in the fill and border, and the label in the theme's text color.
            const tone: Theme.AlertTone = switch (self.choice(.tag, 1, props[1]) orelse 0) {
                1 => .success,
                2 => .danger,
                else => .default,
            };
            const colors = self.cx.theme().alertColors(tone);
            if (!self.box_fits()) return;
            if (!self.claim(.{ .elements = 2, .bytes = content.len })) return;
            self.cx.render(ui.box(.{ .style = .{
                .padding = .symmetric(8, 3),
                .background = .{ .rgba = colors.background },
                .border = .{ .width = 1, .color = .{ .rgba = colors.border } },
                .corner_radius = .all(6),
            } }, .{ui.text(content, .{ .size = 12, .color = .{ .rgba = colors.foreground } })}));
        }

        fn emitMetric(self: *Self, props: []const Value) void {
            assert(props.len == 2);
            const label = self.string(props[0]) orelse return;
            assert(label.len <= limits.text_bytes_max);
            if (props[1].tag != .number) return;
            var number_text: [evaluate.number_text_bytes_max]u8 = undefined;
            const value = evaluate.formatNumber(props[1].number(), &number_text);
            assert(value.len <= number_text.len);
            if (!self.box_fits()) return;
            if (!self.claim(.{ .elements = 3, .bytes = label.len + value.len })) return;
            self.cx.render(ui.box(.{ .style = .{ .gap = 2, .width_min = 120 } }, .{
                ui.text(label, .{ .size = 12 }),
                ui.text(value, .{ .size = 28, .weight = .semibold }),
            }));
        }

        fn emitButton(self: *Self, props: []const Value, id: u32) void {
            assert(props.len == 3);
            assert(id < self.store.value_count);
            const label = self.string(props[0]) orelse return;
            const secondary = (self.choice(.button, 2, props[2]) orelse 0) == 1;
            // A skipped button takes no ordinal, so later buttons keep theirs.
            if (!self.box_fits()) return;
            if (self.stats.buttons == self.buttons_max) {
                self.note(.button_count);
                return;
            }
            if (!self.claim(.{ .elements = 2, .bytes = label.len * 2 })) return;
            // The button's ordinal in tree order: stable while text streams in after it,
            // unlike a store index, which every rebuild reuses. A click handled after a
            // rebuild names a button by position, never a stale or out-of-range index.
            const ordinal = self.stats.buttons;
            self.stats.buttons += 1;
            assert(self.options.button_labels.len == self.options.button_actions.len);
            if (ordinal < self.options.button_actions.len) {
                self.options.button_actions[ordinal] = props[1];
                self.options.button_labels[ordinal] = props[0];
            }
            var handler = self.options.on_button;
            if (handler) |*bound| bound.arg = ordinal;
            // Keyed by ordinal too, so hover and focus stay on a button when streamed
            // components appear in other parts of the tree.
            const key: gooey.Key = .{ .index = ordinal };
            const colors = self.cx.theme().controlColors(
                if (secondary) .secondary else .primary,
                if (self.cx.hovered(self.cx.id(key))) .hovered else .rest,
            );
            self.cx.render(ui.box(.{
                .key = key,
                .style = .{
                    .padding = .symmetric(14, 7),
                    .background = .{ .rgba = colors.background },
                    .border = if (colors.border) |border|
                        .{ .width = 1, .color = .{ .rgba = border } }
                    else
                        null,
                    .corner_radius = .all(6),
                },
                .on_click = handler,
                .focusable = handler != null,
                .a11y = .{ .role = .button, .label = label },
            }, .{ui.text(label, .{ .size = 14, .color = .{ .rgba = colors.foreground } })}));
        }

        /// A string prop, cut at a codepoint boundary past `text_bytes_max`.
        fn string(self: *Self, value: Value) ?[]const u8 {
            if (value.tag != .string) return null;
            const text = self.store.text(value);
            if (text.len <= limits.text_bytes_max) return text;
            self.note(.text_bytes);
            assert(limits.text_bytes_max < text.len);
            var cut: usize = limits.text_bytes_max;
            // A continuation byte is `10xxxxxx`; back up to the codepoint's first byte.
            while (cut > 0 and text[cut] & 0xC0 == 0x80) cut -= 1;
            assert(cut <= limits.text_bytes_max);
            return text[0..cut];
        }

        /// The index of a choice among the prop's enum tags, from the catalog.
        fn choice(self: *Self, kind: Kind, prop: u8, value: Value) ?u32 {
            assert(prop < specs[@backingInt(kind)].props.len);
            const choices = specs[@backingInt(kind)].props[prop].choices;
            assert(choices.len > 0);
            if (value.tag != .string) return null;
            const text = self.store.text(value);
            for (choices, 0..) |name, index| {
                if (std.mem.eql(u8, name, text)) return @intCast(index);
            }
            return null;
        }
    };
}

const program_mod = @import("program.zig");
const TestProgram = program_mod.Program(test_limits.program);

const TestEvaluator = evaluate.Evaluator(test_limits.evaluate, TestProgram);
const test_options: evaluate.Options = .{ .specs = specs, .functions = &.{}, .actions = &.{} };

const TestState = struct {
    stack: [test_limits.render.stack_count_max]Item = undefined,
    evaluator: *TestEvaluator = undefined,
    root: Value = evaluate.null_value,
    stats: Stats = .{},
};

/// The app holds its whole `app_box_depth_reserve`, the root included, and core's box depth
/// is exactly the generated tree's plus that reserve, so one box past the budget panics.
fn testRender(cx: *Cx) void {
    const state = cx.state(TestState);
    const store = &state.evaluator.store;
    const app_boxes = Limits.app_box_depth_reserve - 1;
    for (0..app_boxes) |_| cx.beginBox(&.{});
    state.stats = render(cx, test_limits.render, store, state.root, &.{
        .on_button = null,
        .stack = &state.stack,
    });
    for (0..app_boxes) |_| cx.endBox();
}

const test_app_limits: gooey.ResourceLimits = blk: {
    var limits: gooey.ResourceLimits = .small;
    limits.build.box_depth_max = test_limits.render.box_depth_max + Limits.app_box_depth_reserve;
    break :blk limits;
};

const TestApp = gooey.App(TestState, testRender, .{
    .title = "openui render test",
    .width = 400,
    .height = 400,
    .limits = test_app_limits,
});

const Harness = struct {
    app: *TestApp,
    program: *TestProgram,
    evaluator: *TestEvaluator,

    fn init() !Harness {
        const program = try std.testing.allocator.create(TestProgram);
        errdefer std.testing.allocator.destroy(program);
        program.initInPlace();
        const evaluator = try std.testing.allocator.create(TestEvaluator);
        errdefer std.testing.allocator.destroy(evaluator);
        evaluator.initInPlace();
        const app = try std.testing.allocator.create(TestApp);
        errdefer std.testing.allocator.destroy(app);
        try app.initHeadless(std.testing.allocator, std.testing.io, .{ .scale_factor = 1 });
        app.state.evaluator = evaluator;
        return .{ .app = app, .program = program, .evaluator = evaluator };
    }

    fn deinit(self: *Harness) void {
        self.app.deinitHeadless();
        std.testing.allocator.destroy(self.app);
        std.testing.allocator.destroy(self.evaluator);
        std.testing.allocator.destroy(self.program);
    }

    /// Builds `source` and renders one frame; a panic anywhere fails the test.
    fn frame(self: *Harness, source: []const u8) !Stats {
        try self.program.build(source, root_component);
        const result = self.evaluator.run(self.program, &test_options);
        try std.testing.expectEqual(@as(?evaluate.Limit, null), result.limit);
        self.app.state.root = result.root;
        self.app.window.render_requested = true;
        self.app.tick(0);
        return self.app.state.stats;
    }
};

/// `Stack([Stack([... Text("x") ...])])`, `levels` stacks deep.
fn nested(levels: u32, buffer: []u8) []const u8 {
    return nestedLeaf(levels, "Text(\"x\")", buffer);
}

/// `levels` stacks deep around `leaf`.
fn nestedLeaf(levels: u32, leaf: []const u8, buffer: []u8) []const u8 {
    assert(levels <= test_limits.render.box_depth_max + 1);
    assert(leaf.len > 0);
    var writer = std.Io.Writer.fixed(buffer);
    writer.writeAll("root = ") catch unreachable;
    for (0..levels) |_| writer.writeAll("Stack([") catch unreachable;
    writer.writeAll(leaf) catch unreachable;
    for (0..levels) |_| writer.writeAll("])") catch unreachable;
    return writer.buffered();
}

// Goal: generated nesting never reaches core's box limit. Method: exactly
// `box_depth_max` stacks render whole; one more is skipped and names `box_depth`.
test "box depth renders the last level and skips one past it" {
    var harness = try Harness.init();
    defer harness.deinit();
    var buffer: [1024]u8 = undefined;
    const full = try harness.frame(nested(test_limits.render.box_depth_max, &buffer));
    try std.testing.expectEqual(@as(u32, 0), full.truncated);
    try std.testing.expectEqual(test_limits.render.box_depth_max + 1, full.visits);
    const over = try harness.frame(nested(test_limits.render.box_depth_max + 1, &buffer));
    try std.testing.expectEqual(Bound.box_depth, over.bound.?);
    try std.testing.expectEqual(@as(u32, 1), over.truncated);
}

// Goal: a leaf drawn as a box counts toward `box_depth_max`, so it never opens a box past
// core's limit. Method: the app holds its full reserve and core's depth is exactly the
// budget; under one level of headroom each boxed leaf renders, and at full depth each is
// skipped with `box_depth`. Before the fix the full-depth leaf panicked in core.
test "a boxed leaf at full box depth is skipped, one level up it renders" {
    var harness = try Harness.init();
    defer harness.deinit();
    var buffer: [1024]u8 = undefined;
    const depth_max = test_limits.render.box_depth_max;
    const leaves = [_][]const u8{
        "Tag(\"x\")",
        "Metric(\"x\", 1)",
        "Button(\"x\")",
    };
    for (leaves) |leaf| {
        const fits = try harness.frame(nestedLeaf(depth_max - 1, leaf, &buffer));
        try std.testing.expectEqual(@as(u32, 0), fits.truncated);
        const full = try harness.frame(nestedLeaf(depth_max, leaf, &buffer));
        try std.testing.expectEqual(@as(u32, 1), full.truncated);
        try std.testing.expectEqual(Bound.box_depth, full.bound.?);
        try std.testing.expectEqual(depth_max + 1, full.visits);
        try std.testing.expectEqual(@as(u32, 0), full.buttons);
    }
}

// A button copies its label twice. Six uses of the same 256-byte label fill 3072 bytes;
// the next byte cannot fit, even though evaluation stored the label only once.
test "frame text charges every use and both button label copies" {
    var harness = try Harness.init();
    defer harness.deinit();

    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll("b = Button(\"");
    try writer.splatByteAll('x', 256);
    try writer.writeAll("\")\nroot = Stack([b,b,b,b,b,b,Text(\"!\")])");
    const stats = try harness.frame(writer.buffered());
    try std.testing.expectEqual(6, stats.buttons);
    try std.testing.expectEqual(13, stats.elements);
    try std.testing.expectEqual(3072, stats.text_bytes);
    try std.testing.expectEqual(1, stats.truncated);
    try std.testing.expectEqual(Bound.text_bytes_frame, stats.bound.?);
}

// Three Stacks, 126 Metrics (three nodes each), a Tag and a Text fill all 384 elements.
test "the element budget charges compound leaves before emission" {
    var harness = try Harness.init();
    defer harness.deinit();

    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll("m = Metric(\"a\", 42)\ngroup = Stack([m");
    for (0..62) |_| try writer.writeAll(",m");
    try writer.writeAll("])\nroot = Stack([group,group,Tag(\"ok\"),Text(\"a\"),Text(\"!\")])");
    const stats = try harness.frame(writer.buffered());
    try std.testing.expectEqual(384, stats.elements);
    try std.testing.expectEqual(381, stats.text_bytes);
    try std.testing.expectEqual(1, stats.truncated);
    try std.testing.expectEqual(Bound.element_count_frame, stats.bound.?);
}

// Goal: reuse that doubles per level (2^12 = 4096 leaves) stops at the visit cap.
// Method: each statement lists the next one twice.
test "exponential reuse stops at visit_count_max" {
    var harness = try Harness.init();
    defer harness.deinit();
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll("root = Stack([s0])\n");
    for (0..12) |level| {
        try writer.print("s{d} = Stack([s{d}, s{d}])\n", .{ level, level + 1, level + 1 });
    }
    try writer.writeAll("s12 = Text(\"leaf\")\n");
    const stats = try harness.frame(writer.buffered());
    try std.testing.expectEqual(test_limits.render.visit_count_max, stats.visits);
    try std.testing.expect(stats.bound != null);
    try std.testing.expect(stats.pushes <= test_limits.render.push_count_max);
}

// Goal: evaluation/003. A cycle renders each statement once on the path, then stops.
test "a reference cycle renders once and terminates" {
    var harness = try Harness.init();
    defer harness.deinit();
    const source = "root = Stack([a])\na = Card(\"A\", [b])\nb = Card(\"B\", [a])";
    const stats = try harness.frame(source);
    try std.testing.expectEqual(@as(u32, 3), stats.visits);
    try std.testing.expectEqual(@as(u32, 0), stats.truncated);
}

// Goal: streaming must give a valid render after every chunk (section 4). Method: render
// every byte prefix of a response with fences, strings, and nesting; none may panic, and
// the full text renders every component.
test "every prefix of a streamed response renders" {
    var harness = try Harness.init();
    defer harness.deinit();
    const response =
        \\Sure:
        \\```openui
        \\root = Stack([head, Card("Totals", [Metric("Open", 4), row])])
        \\head = Text("Tickets \"today\"", "heading")
        \\row = Stack([Tag("Late", "red"), Button("Go")], "row")
        \\```
    ;
    var visits_max: u32 = 0;
    for (0..response.len + 1) |length| {
        const stats = try harness.frame(response[0..length]);
        try std.testing.expectEqual(@as(u32, 0), stats.truncated);
        visits_max = @max(visits_max, stats.visits);
    }
    try std.testing.expectEqual(@as(u32, 7), visits_max);
}

// Goal: a string past `text_bytes_max` is cut and reported, never a crash.
test "a long string is cut and names text_bytes" {
    var harness = try Harness.init();
    defer harness.deinit();
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll("root = Stack([Text(\"");
    try writer.splatByteAll('a', test_limits.render.text_bytes_max + 1);
    try writer.writeAll("\")])");
    const stats = try harness.frame(writer.buffered());
    try std.testing.expectEqual(Bound.text_bytes, stats.bound.?);
}

// Goal: props come from evaluation. Method: a required prop given by an expression keeps
// its component, and one that evaluates to null drops it, so one Text of two renders.
test "evaluated props render and a null required prop drops its component" {
    var harness = try Harness.init();
    defer harness.deinit();
    const stats = try harness.frame("root = Stack([Text(\"a\" + 1), Text($unset)])\n");
    try std.testing.expectEqual(@as(u32, 2), stats.visits);
    try std.testing.expectEqual(@as(u32, 0), stats.truncated);
}

// Goal: generated UI is readable on every built-in theme. Method: draw every component and
// variant, on the page and inside a card, then compare each text's color with the nearest
// fill behind it. Before the fix, cards were white on dark themes, under near-white text.
test "every component's text meets AA contrast on every built-in theme" {
    var harness = try Harness.init();
    defer harness.deinit();
    const themes = [_]*const Theme{
        &.light,
        &.dark,
        &.catppuccin_latte,
        &.catppuccin_macchiato,
    };
    for (themes) |theme| {
        harness.app.window.theme = theme;
        const stats = try harness.frame(
            \\root = Stack([all, Card("Card", [all])])
            \\all = Stack([body, head, Metric("Label", 7), tags, buttons])
            \\body = Text("Body")
            \\head = Text("Head", "heading")
            \\tags = Stack([Tag("Gray"), Tag("Green", "green"), Tag("Red", "red")], "row")
            \\buttons = Stack([Button("Primary"), Button("Secondary", null, "secondary")], "row")
        );
        try std.testing.expectEqual(@as(u32, 0), stats.truncated);
        const window = &harness.app.window;
        var text_count: u32 = 0;
        for (window.nodes[0..window.node_count]) |*node| {
            if (node.text.len == 0) continue;
            text_count += 1;
            var fill = theme.bg;
            var parent = node.parent;
            while (parent != gooey.internals.records.index_none) {
                assert(parent < window.node_count);
                if (window.nodes[parent].background) |background| {
                    fill = background;
                    break;
                }
                parent = window.nodes[parent].parent;
            }
            try std.testing.expect(
                Theme.contrastRatio(node.text_color, fill) >= Theme.contrast_text_min,
            );
        }
        // Nine texts on the page, nine in the card, and the card's title.
        try std.testing.expectEqual(@as(u32, 19), text_count);
    }
}

fn TightButtonApp(comptime hit_max: u32, comptime a11y_max: u32) type {
    const State = struct {
        stack: [test_limits.render.stack_count_max]Item = undefined,
        evaluator: *TestEvaluator = undefined,
        root: Value = evaluate.null_value,
        host_hits: u32 = 0,
        host_a11y: u32 = 0,
        stats: Stats = .{},
    };
    const renderFn = struct {
        fn run(cx: *Cx) void {
            const state = cx.state(State);
            for (0..state.host_hits) |index| {
                cx.render(ui.box(.{ .key = .{ .index = index } }, .{}));
            }
            for (0..state.host_a11y) |_| {
                cx.render(ui.box(.{ .a11y = .{ .role = .group, .label = "host" } }, .{}));
            }
            state.stats = render(cx, test_limits.render, &state.evaluator.store, state.root, &.{
                .on_button = null,
                .stack = &state.stack,
            });
        }
    }.run;
    const app_limits: gooey.ResourceLimits = blk: {
        var limits = test_app_limits;
        limits.records.hit_record_count_frame_max = hit_max;
        limits.a11y.element_count_max = a11y_max;
        break :blk limits;
    };
    return gooey.App(State, renderFn, .{
        .title = "openui tight button test",
        .width = 400,
        .height = 400,
        .limits = app_limits,
    });
}

// Goal: buttons truncate against remaining hit-record and accessibility capacity, even
// when keys and handlers have ample room and the host already emitted records before the
// reply. Method: run a full tick including emit under tight hit and a11y caps.
test "button cap honors remaining hit-record and accessibility headroom" {
    const source = "root = Stack([Button(\"a\"), Button(\"b\"), Button(\"c\"), Button(\"d\")])";
    const program = try std.testing.allocator.create(TestProgram);
    defer std.testing.allocator.destroy(program);
    program.initInPlace();
    try program.build(source, root_component);

    const evaluator = try std.testing.allocator.create(TestEvaluator);
    defer std.testing.allocator.destroy(evaluator);
    evaluator.initInPlace();
    const eval = evaluator.run(program, &test_options);
    try std.testing.expectEqual(@as(?evaluate.Limit, null), eval.limit);

    // Hit-record bound: 3 total, 1 used by host -> 2 reply buttons fit, 2 truncate.
    const HitApp = TightButtonApp(3, 16);
    const hit_app = try std.testing.allocator.create(HitApp);
    defer std.testing.allocator.destroy(hit_app);
    try hit_app.initHeadless(std.testing.allocator, std.testing.io, .{ .scale_factor = 1 });
    defer hit_app.deinitHeadless();
    hit_app.state.evaluator = evaluator;
    hit_app.state.root = eval.root;
    hit_app.state.host_hits = 1;
    hit_app.window.render_requested = true;
    hit_app.tick(0);
    try std.testing.expectEqual(@as(u32, 2), hit_app.state.stats.buttons);
    try std.testing.expectEqual(@as(u32, 2), hit_app.state.stats.truncated);
    try std.testing.expectEqual(Bound.button_count, hit_app.state.stats.bound.?);
    try std.testing.expectEqual(@as(u32, 3), hit_app.window.rendered().hit_count);

    // Accessibility bound: 3 total, 2 used by host -> 1 reply button fits, 3 truncate.
    const A11yApp = TightButtonApp(16, 3);
    const a11y_app = try std.testing.allocator.create(A11yApp);
    defer std.testing.allocator.destroy(a11y_app);
    try a11y_app.initHeadless(std.testing.allocator, std.testing.io, .{ .scale_factor = 1 });
    defer a11y_app.deinitHeadless();
    a11y_app.state.evaluator = evaluator;
    a11y_app.state.root = eval.root;
    a11y_app.state.host_a11y = 2;
    a11y_app.window.render_requested = true;
    a11y_app.tick(0);
    try std.testing.expectEqual(@as(u32, 1), a11y_app.state.stats.buttons);
    try std.testing.expectEqual(@as(u32, 3), a11y_app.state.stats.truncated);
    try std.testing.expectEqual(Bound.button_count, a11y_app.state.stats.bound.?);
    try std.testing.expectEqual(@as(u32, 3), a11y_app.window.rendered().a11y_count);
}

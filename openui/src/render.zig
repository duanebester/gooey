//! Renders an assembled OpenUI program as native Gooey UI. The walk is iterative: one
//! fixed work stack of node visits and box closes, opened and closed with `cx.beginBox`
//! and `cx.endBox`. Generated content must never crash the host (language.md, section 10),
//! so every bound here degrades output instead of panicking:
//!
//! - Box depth stops at `box_depth_max`, below core's `ResourceLimits.build.box_depth_max`.
//!   Leaves drawn as a box (Tag, Metric, Button, Image) count toward it like containers.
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
//! Resource sketch, for this package's test budget: per frame at most 512 components, each one
//! validation pass over at most 16 props and one box or text node, so at most 512 Gooey
//! elements and 512 × 256 text bytes read from the evaluator's store, copied by Gooey
//! into frame storage. The walker lives on the native stack: 1024 work items of 32 bytes,
//! 32 KiB. At most 4096 pushes run.
const std = @import("std");
const test_limits = @import("test_limits.zig").limits;
const gooey = @import("gooey");
const catalog = @import("catalog.zig");
const evaluate = @import("evaluate.zig");

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Color = ui.Color;
const Value = evaluate.Value;

/// The renderer's capacities, from the app's `ResourceLimits.openui.render`.
pub const Limits = std.meta.Child(@FieldType(@import("gooey").ResourceLimits, "openui")).Render;

/// Relationships among these limits. The one with core's box depth is checked by
/// `ResourceLimits.check`, and again by `render` against `cx.limits()`.
pub fn validate(comptime self: Limits) void {
    assert(self.box_depth_max > 0);
    // A visit pushes its own close plus its children; one stack slot per box is the floor.
    assert(self.stack_count_max >= self.box_depth_max * 2);
    assert(self.push_count_max >= self.stack_count_max);
    assert(self.text_bytes_max > 0);
}

pub const Bound = enum(u8) {
    box_depth,
    visit_count,
    stack_count,
    push_count,
    text_bytes,
    /// More images than the options' `image_keys` slots.
    image_count,
};

/// The standard catalog. Field order is positional argument order.
pub const Stack = struct {
    pub const openui_name = "Stack";
    pub const openui_description =
        "Lays out its children in a column, or a row; every reply's root";
    children: catalog.Children,
    direction: ?enum { row, column } = null,
};
pub const Card = struct {
    pub const openui_name = "Card";
    pub const openui_description = "A titled panel that groups related content";
    title: []const u8,
    children: ?catalog.Children = null,
};
pub const Text = struct {
    pub const openui_name = "Text";
    pub const openui_description = "A paragraph of prose, or a heading";
    text: []const u8,
    variant: ?enum { body, heading } = null,
};
pub const Tag = struct {
    pub const openui_name = "Tag";
    pub const openui_description = "A short colored label, such as a status";
    text: []const u8,
    color: ?enum { gray, green, red } = null,
};
pub const Metric = struct {
    pub const openui_name = "Metric";
    pub const openui_description = "A labeled number, such as a KPI";
    label: []const u8,
    value: f64,
};
pub const Button = struct {
    pub const openui_name = "Button";
    pub const openui_description = "A clickable button";
    label: []const u8,
    action: ?catalog.Action = null,
    variant: ?enum { primary, secondary } = null,
};

/// A picture by source, such as a URL. Gooey never fetches it: the app reads the sources
/// `render` records, fetches the bytes, and calls `Effects.feedImage` under
/// `gooey.images.keyOf(src)`. Until then the image's box stays empty.
pub const Image = struct {
    pub const openui_name = "Image";
    pub const openui_description = "A picture by URL, fit inside a 320x200 box";
    src: []const u8,
    alt: ?[]const u8 = null,
};

pub const components = [_]type{ Stack, Card, Text, Tag, Metric, Button, Image };
pub const specs = catalog.specsOf(&components);
pub const root_component = "Stack";

const Kind = enum(u8) { stack, card, text, tag, metric, button, image };

/// The box a generated image draws in; images keep their aspect ratio inside it.
const image_width: f32 = 320;
const image_height: f32 = 200;

comptime {
    // `Kind` follows `components`, so a spec index is its kind.
    assert(specs.len == @typeInfo(Kind).@"enum".field_names.len);
    for (specs, @typeInfo(Kind).@"enum".field_names) |spec, name| {
        assert(std.ascii.eqlIgnoreCase(spec.name, name));
    }
}

pub const Options = struct {
    /// Bound by the app with a `u32` argument; a click sends the button's ordinal in tree
    /// order among this frame's buttons.
    on_button: ?gooey.Handler,
    /// Filled with each rendered button's evaluated action, by ordinal, so a click can
    /// run it with `Evaluator.runAction`. Buttons past its length get null.
    button_actions: []Value = &.{},
    /// Filled with each rendered button's label, by ordinal, beside `button_actions`, so
    /// a button without an action can send its label (upstream's `@ToAssistant(label)`).
    button_labels: []Value = &.{},
    /// Filled with each rendered Image's key, by ordinal. The paint callback reads it
    /// after the walk, so it must outlive the frame's build. Images past its length are
    /// skipped and counted in `Stats.truncated`.
    image_keys: []gooey.images.Key = &.{},
    /// Filled with each rendered Image's `src` value, by ordinal, so the app can fetch it.
    image_sources: []Value = &.{},
};

pub const Stats = struct {
    visits: u32 = 0,
    pushes: u32 = 0,
    /// Buttons rendered, in tree order; a click sends the button's ordinal.
    buttons: u32 = 0,
    /// Images rendered, in tree order, each with a key and source in the options' arrays.
    images: u32 = 0,
    /// Components skipped or strings cut because a bound was reached.
    truncated: u32 = 0,
    /// The first bound reached this frame, the limit to raise.
    bound: ?Bound = null,
};

const Item = struct {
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
    options: Options,
) Stats {
    comptime validate(limits);
    // The root box and the app's own boxes need room above the generated tree.
    assert(limits.box_depth_max + Limits.app_box_depth_reserve <= cx.limits().build.box_depth_max);
    assert(root.tag == .component or root.tag == .null_value);
    const W = Walker(limits);
    var walker: W = .{ .cx = cx, .store = store, .options = options };
    if (root.tag != .component) return walker.stats;
    _ = walker.push(.{ .tag = .visit, .value = root });
    var guard: u32 = 0;
    while (walker.count > 0) : (guard += 1) {
        // Every iteration pops one item, and only `push_count_max` pushes ever happen.
        assert(guard < limits.push_count_max);
        walker.count -= 1;
        walker.step(walker.stack[walker.count]);
    }
    assert(walker.depth == 0);
    assert(walker.stats.pushes <= limits.push_count_max);
    if (walker.stats.truncated > 0) assert(walker.stats.bound != null);
    return walker.stats;
}

fn paintImage(key: *const gooey.images.Key, painter: *ui.Painter) void {
    assert(painter.bounds.width > 0);
    assert(painter.bounds.height > 0);
    painter.imageKey(key.*, painter.bounds, .{ .fit = .contain });
}

fn Walker(comptime limits: Limits) type {
    return struct {
        cx: *Cx,
        store: *const evaluate.Store,
        options: Options,
        stack: [limits.stack_count_max]Item = undefined,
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
            self.stack[self.count] = item;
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
                    if (!self.open(&box)) return;
                    self.pushList(props[0]);
                },
                .card => self.emitCard(props),
                .text => {
                    const heading = (self.choice(kind, 1, props[1]) orelse 0) == 1;
                    const content = self.string(props[0]) orelse return;
                    self.cx.render(ui.text(content, .{
                        .size = if (heading) 20 else 14,
                        .weight = if (heading) .semibold else .regular,
                        .wrap = .words,
                    }));
                },
                .tag => self.emitTag(props),
                .metric => self.emitMetric(props),
                .button => self.emitButton(props, id),
                .image => self.emitImage(props),
            }
        }

        /// Opens a box and queues its close. At full depth, or with a full work stack, the
        /// component is skipped instead of exceeding core's limit.
        fn open(self: *Self, box: *const ui.Box) bool {
            assert(self.depth <= limits.box_depth_max);
            if (self.depth == limits.box_depth_max) {
                self.note(.box_depth);
                return false;
            }
            if (!self.push(.{ .tag = .close, .value = evaluate.null_value })) return false;
            self.cx.beginBox(box);
            self.depth += 1;
            assert(self.depth <= limits.box_depth_max);
            return true;
        }

        /// Whether a leaf drawn as one box (Tag, Metric, Button, Image) fits. Leaves count
        /// toward `box_depth_max` like containers: a leaf under a container at full depth
        /// would open one box past core's limit, so it is skipped instead.
        fn leafFits(self: *Self) bool {
            assert(self.depth <= limits.box_depth_max);
            if (self.depth < limits.box_depth_max) return true;
            self.note(.box_depth);
            return false;
        }

        fn emitCard(self: *Self, props: []const Value) void {
            assert(props.len == 2);
            const title = self.string(props[0]) orelse return;
            const box: ui.Box = .{ .style = .{
                .padding = .all(16),
                .gap = 10,
                .background = .{ .rgba = .white },
                .border = .{ .width = 1, .color = .{ .rgba = .rgb(0.88, 0.88, 0.9) } },
                .corner_radius = .all(10),
                .width = .{ .grow = 1 },
            } };
            if (!self.open(&box)) return;
            assert(self.depth > 0);
            self.cx.render(ui.text(title, .{ .size = 16, .weight = .semibold }));
            self.pushList(props[1]);
        }

        fn emitTag(self: *Self, props: []const Value) void {
            assert(props.len == 2);
            const content = self.string(props[0]) orelse return;
            assert(content.len <= limits.text_bytes_max);
            const color: Color = switch (self.choice(.tag, 1, props[1]) orelse 0) {
                1 => .rgb(0.13, 0.55, 0.3),
                2 => .rgb(0.75, 0.2, 0.2),
                else => .rgb(0.4, 0.4, 0.45),
            };
            if (!self.leafFits()) return;
            self.cx.render(ui.box(.{ .style = .{
                .padding = .symmetric(8, 3),
                .background = .{ .rgba = color.withAlpha(0.12) },
                .corner_radius = .all(6),
            } }, .{ui.text(content, .{ .size = 12, .color = .{ .rgba = color } })}));
        }

        fn emitMetric(self: *Self, props: []const Value) void {
            assert(props.len == 2);
            const label = self.string(props[0]) orelse return;
            assert(label.len <= limits.text_bytes_max);
            if (props[1].tag != .number) return;
            var number_text: [evaluate.number_text_bytes_max]u8 = undefined;
            const value = evaluate.formatNumber(props[1].number, &number_text);
            assert(value.len <= number_text.len);
            if (!self.leafFits()) return;
            self.cx.render(ui.box(.{ .style = .{ .gap = 2, .width_min = 120 } }, .{
                ui.text(label, .{ .size = 12, .color = .{ .rgba = .rgb(0.45, 0.45, 0.5) } }),
                ui.text(value, .{ .size = 28, .weight = .semibold }),
            }));
        }

        fn emitImage(self: *Self, props: []const Value) void {
            assert(props.len == 2);
            assert(self.options.image_keys.len == self.options.image_sources.len);
            if (props[0].tag != .string) return;
            const source = self.store.text(props[0]);
            if (source.len == 0) return;
            const ordinal = self.stats.images;
            if (ordinal == self.options.image_keys.len) {
                self.note(.image_count);
                return;
            }
            if (!self.leafFits()) return;
            self.stats.images += 1;
            self.options.image_keys[ordinal] = gooey.images.keyOf(source);
            self.options.image_sources[ordinal] = props[0];
            const alt = if (props[1].tag == .string) self.string(props[1]) else null;
            self.cx.render(ui.box(.{
                .style = .{
                    .width = .{ .fixed = image_width },
                    .height = .{ .fixed = image_height },
                },
                .a11y = .{ .role = .img, .label = alt orelse "" },
            }, .{ui.paint(gooey.images.Key, &self.options.image_keys[ordinal], paintImage, .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
            })}));
            assert(self.stats.images <= self.options.image_keys.len);
        }

        fn emitButton(self: *Self, props: []const Value, id: u32) void {
            assert(props.len == 3);
            assert(id < self.store.value_count);
            const label = self.string(props[0]) orelse return;
            const primary = (self.choice(.button, 2, props[2]) orelse 0) == 0;
            // A skipped button takes no ordinal, so later buttons keep theirs.
            if (!self.leafFits()) return;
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
            const hovered = self.cx.hovered(self.cx.id(key));
            const base: Color = if (primary) .rgb(0.2, 0.4, 0.9) else .rgb(0.9, 0.9, 0.93);
            self.cx.render(ui.box(.{
                .key = key,
                .style = .{
                    .padding = .symmetric(14, 7),
                    .background = .{ .rgba = if (hovered) base.withAlpha(0.85) else base },
                    .corner_radius = .all(6),
                },
                .on_click = handler,
                .focusable = handler != null,
                .a11y = .{ .role = .button, .label = label },
            }, .{ui.text(label, .{
                .size = 14,
                .color = .{ .rgba = if (primary) .white else .rgb(0.15, 0.15, 0.2) },
            })}));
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
    state.stats = render(cx, test_limits.render, store, state.root, .{ .on_button = null });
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
        const result = self.evaluator.run(self.program, test_options);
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
        "Image(\"x.png\")",
    };
    for (leaves) |leaf| {
        const fits = try harness.frame(nestedLeaf(depth_max - 1, leaf, &buffer));
        // Image has no slots in this harness, so it reports its own bound instead.
        if (std.mem.startsWith(u8, leaf, "Image")) {
            try std.testing.expectEqual(Bound.image_count, fits.bound.?);
        } else {
            try std.testing.expectEqual(@as(u32, 0), fits.truncated);
        }
        const full = try harness.frame(nestedLeaf(depth_max, leaf, &buffer));
        try std.testing.expectEqual(@as(u32, 1), full.truncated);
        if (!std.mem.startsWith(u8, leaf, "Image")) {
            try std.testing.expectEqual(Bound.box_depth, full.bound.?);
        }
        try std.testing.expectEqual(depth_max + 1, full.visits);
        try std.testing.expectEqual(@as(u32, 0), full.buttons);
    }
}

// Goal: an Image past the caller's `image_keys` slots degrades and names its bound. Method:
// the harness passes no slots, so one Image is one past full; it used to trip render's
// own `bound != null` assertion.
test "an Image past image_keys slots is skipped and names image_count" {
    var harness = try Harness.init();
    defer harness.deinit();
    const stats = try harness.frame("root = Stack([Image(\"a.png\", \"alt\"), Text(\"x\")])");
    try std.testing.expectEqual(Bound.image_count, stats.bound.?);
    try std.testing.expectEqual(@as(u32, 1), stats.truncated);
    try std.testing.expectEqual(@as(u32, 0), stats.images);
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

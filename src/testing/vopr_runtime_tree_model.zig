//! A VOPR workload for runtime trees: the app renders a tree that exists only as data,
//! opening and closing each box with `cx.beginBox` and `cx.endBox`. Every click on a node
//! reseeds the tree, so the simulation builds many shapes, from flat lists to one chain
//! that fills `ResourceLimits.build.box_depth_max` exactly. After every published frame
//! the model derives each node's ID and parent from the tree and finds them in the frame.
const std = @import("std");
const gooey = @import("gooey");
const vopr = @import("vopr.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const records = internals.records;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Window = internals.window.Window;
const ElementId = records.ElementId;
const Action = vopr.Action;

pub const App = gooey.App(State, render, .{
    .title = "Runtime tree",
    .width = 800,
    .height = 900,
    .limits = .small,
});

/// Nodes per tree. A column of this many minimum-size leaves still fits the window, so
/// every node keeps a hit record.
const node_count_max: u32 = 96;
/// The root holds one open slot, so a chain this deep fills the open stack exactly.
const depth_max: u32 = App.limits.build.box_depth_max - 1;
const leaf_side: f32 = 6;
const seed_text_len: u32 = 16;

comptime {
    assert(depth_max > 0);
    assert(depth_max <= node_count_max);
    assert(node_count_max * (leaf_side + 2) <= 900);
    assert(seed_text_len <= App.limits.a11y.value_bytes_max);
}

/// A tree in preorder: each node's depth is at most one more than the previous node's.
pub const Tree = struct {
    count: u32,
    depth: [node_count_max]u8,

    /// A pure function of the seed, so the app and the model build the same tree. Every
    /// fourth seed starts with a chain of `depth_max` boxes to exercise the full stack.
    pub fn generate(seed: u64) Tree {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var tree: Tree = .{
            .count = random.intRangeAtMost(u32, 1, node_count_max),
            .depth = @splat(0),
        };
        var index: u32 = 0;
        if (seed % 4 == 0) {
            tree.count = @max(tree.count, depth_max);
            while (index < depth_max) : (index += 1) tree.depth[index] = @intCast(index);
        } else {
            index = 1;
        }
        while (index < tree.count) : (index += 1) {
            const deepest = @min(@as(u32, tree.depth[index - 1]) + 1, depth_max - 1);
            tree.depth[index] = @intCast(random.intRangeAtMost(u32, 0, deepest));
        }
        assert(tree.depth[0] == 0);
        assert(tree.count <= node_count_max);
        return tree;
    }
};

pub const State = struct {
    seed: u64 = 0,
    clicks: u32 = 0,

    pub fn click(self: *State, node: u32) void {
        assert(node < node_count_max);
        self.seed = std.hash.Wyhash.hash(self.seed, std.mem.asBytes(&node));
        self.clicks += 1;
    }
};

pub fn render(cx: *Cx) void {
    const seed = cx.state(State).seed;
    const tree = Tree.generate(seed);
    // A click changes the seed before the frame that shows it is built, so the frame
    // carries its own seed: node 0's a11y value, which the model reads back.
    var seed_text: [seed_text_len]u8 = undefined;
    _ = std.fmt.bufPrint(&seed_text, "{x:0>16}", .{seed}) catch unreachable;
    var open: u32 = 0;
    for (tree.depth[0..tree.count], 0..) |depth, index| {
        // Close back up to this node's parent; preorder never needs more closes than opens.
        while (open > depth) : (open -= 1) cx.endBox();
        assert(open == depth);
        const node: u32 = @intCast(index);
        cx.beginBox(&.{
            .key = .{ .index = node },
            .style = .{ .padding = .all(1), .width_min = leaf_side, .height_min = leaf_side },
            .on_click = cx.on(State.click, .{ .arg = node }),
            // VOPR's shared invariants require every clickable record to be accessible.
            .a11y = .{
                .role = .button,
                .label = "Tree node",
                .value = if (node == 0) &seed_text else null,
            },
        });
        open += 1;
        assert(open <= depth_max);
    }
    while (open > 0) : (open -= 1) cx.endBox();
}

pub const RuntimeTreeModel = struct {
    frame_number_seen: u64,
    clicks_seen: u32,
    counts: Stats,

    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .key, .scroll, .wait_ns, .tick_main, .present,
    };

    pub const Stats = struct {
        frames: u32,
        clicks: u32,
        nodes_frame_max: u32,
        depth_seen_max: u32,
        full_depth_frames: u32,

        const zero: Stats = .{
            .frames = 0,
            .clicks = 0,
            .nodes_frame_max = 0,
            .depth_seen_max = 0,
            .full_depth_frames = 0,
        };

        pub fn format(self: Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("{d} frames checked, {d} reseeding clicks; up to {d} nodes and " ++
                "depth {d}; {d} frames at the full box depth", .{
                self.frames,
                self.clicks,
                self.nodes_frame_max,
                self.depth_seen_max,
                self.full_depth_frames,
            });
        }
    };

    pub fn init(self: *RuntimeTreeModel) void {
        self.frame_number_seen = 0;
        self.clicks_seen = 0;
        self.counts = .zero;
        assert(self.counts.frames == 0);
    }

    pub fn stats(self: *const RuntimeTreeModel) Stats {
        assert(self.counts.depth_seen_max <= depth_max);
        assert(self.counts.nodes_frame_max <= node_count_max);
        return self.counts;
    }

    pub fn pendingRoom(_: *const RuntimeTreeModel) u32 {
        return App.limits.events.queue_count_max;
    }

    pub fn queue(_: *RuntimeTreeModel, action: Action) void {
        assert(action != .tick_main);
        assert(action != .present);
    }

    pub fn beginDrain(_: *RuntimeTreeModel, window: *Window) void {
        assert(window.phase == .idle);
    }

    pub fn endDrain(self: *RuntimeTreeModel, window: *Window, published: bool) void {
        _ = published;
        self.observe(window.rendered());
    }

    pub fn check(self: *RuntimeTreeModel, state: *const State, step: u64) void {
        if (state.clicks < self.clicks_seen) {
            std.debug.panic("vopr runtime tree: after step {d} clicks fell from {d} to {d}", .{
                step, self.clicks_seen, state.clicks,
            });
        }
        self.clicks_seen = state.clicks;
        self.counts.clicks = state.clicks;
    }

    fn observe(self: *RuntimeTreeModel, frame: *const records.Frame) void {
        if (frame.frame_number == self.frame_number_seen) return;
        if (frame.hit_count == 0) return; // Before the first build.
        self.frame_number_seen = frame.frame_number;
        const tree = Tree.generate(frameSeed(frame));
        var ids: [node_count_max]ElementId = undefined;
        var deepest: u32 = 0;
        // `last_at_depth[d]` is the latest node at depth d: the parent of the next node at d + 1.
        var last_at_depth: [depth_max]u32 = undefined;
        for (tree.depth[0..tree.count], 0..) |depth, index| {
            const parent_id = if (depth == 0) ElementId.root else ids[last_at_depth[depth - 1]];
            ids[index] = parent_id.child(.{ .index = index });
            last_at_depth[depth] = @intCast(index);
            checkNode(frame, ids[index], parent_id, depth);
            deepest = @max(deepest, @as(u32, depth) + 1);
        }
        checkNodeCount(frame, tree.count);
        self.counts.frames += 1;
        self.counts.nodes_frame_max = @max(self.counts.nodes_frame_max, tree.count);
        self.counts.depth_seen_max = @max(self.counts.depth_seen_max, deepest);
        if (deepest == depth_max) self.counts.full_depth_frames += 1;
    }
};

/// The seed the frame was built from, read from node 0's a11y value.
fn frameSeed(frame: *const records.Frame) u64 {
    const first = ElementId.root.child(.{ .index = 0 });
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.id != first) continue;
        const text = frame.text(node.value) orelse break;
        assert(text.len == seed_text_len);
        return std.fmt.parseInt(u64, text, 16) catch unreachable;
    }
    std.debug.panic("vopr runtime tree: frame {d} has no seed on node 0", .{frame.frame_number});
}

/// The node's hit record exists, and its parent record is the node's tree parent.
fn checkNode(frame: *const records.Frame, id: ElementId, parent_id: ElementId, depth: u8) void {
    const index = findHit(frame, id) orelse std.debug.panic(
        "vopr runtime tree: frame {d} has no hit record for a node at depth {d}",
        .{ frame.frame_number, depth },
    );
    if (depth == 0) return;
    const parent = frame.hits[index].parent;
    assert(parent != records.index_none);
    if (frame.hits[parent].id == parent_id) return;
    std.debug.panic("vopr runtime tree: frame {d} puts a node at depth {d} under the wrong " ++
        "parent", .{ frame.frame_number, depth });
}

/// Exactly one clickable record per node: a stray `endBox` or a missed one would merge,
/// drop, or misparent nodes.
fn checkNodeCount(frame: *const records.Frame, count: u32) void {
    var clickable: u32 = 0;
    for (frame.hits[0..frame.hit_count]) |*record| {
        if (record.on_click != records.index_none) clickable += 1;
    }
    if (clickable == count) return;
    std.debug.panic("vopr runtime tree: frame {d} has {d} clickable nodes; the tree has {d}", .{
        frame.frame_number, clickable, count,
    });
}

fn findHit(frame: *const records.Frame, id: ElementId) ?u32 {
    assert(frame.hit_count <= frame.hits.len);
    for (frame.hits[0..frame.hit_count], 0..) |*record, index| {
        if (record.id == id) return @intCast(index);
    }
    return null;
}

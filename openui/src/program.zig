//! Program assembly (language.md, section 2): prepare, lex, split, and parse a response,
//! then classify statements, choose the entry, and find references that do not resolve
//! and statements the entry never reaches.
//!
//! Resource sketch, for this package's test budget (a long chat response, 16 KiB of source):
//! - Resident: about 210 KiB per program, all reserved when the program is created:
//!   two prepare buffers (32 KiB), tokens (48 KiB), nodes (64 KiB), child lists and the
//!   walk and edge buffers (16 KiB each), statement tables and bit sets (under 12 KiB).
//! - The name index reuses split storage. One in-place heap sort per build takes
//!   O(statements log statements) comparisons, then at most nine binary search
//!   steps per lookup at 256 statements. Pending propagation queues each statement once
//!   and follows at most 4096 reverse edges, reusing the walk, edge and DFS buffers.
const std = @import("std");
const lexer = @import("lexer.zig");
const prepare = @import("prepare.zig");
const statements = @import("statements.zig");
const expression = @import("expression.zig");

const assert = std.debug.assert;
const Token = lexer.Token;
const Node = expression.Node;

/// One program's capacities, from the app's `ResourceLimits.openui.program`.
pub const Limits = std.meta.Child(@FieldType(@import("gooey").ResourceLimits, "openui")).Program;

/// Relationships among a program's limits, checked where the program type is built.
pub fn validate(comptime self: Limits) void {
    assert(self.statement_count_max > 0);
    assert(self.unresolved_count_max > 0);
    // A statement takes a name, `=`, and at least one value token.
    assert(self.statement_count_max * 3 <= self.token_count_max);
    // Each token makes at most one node, so the node pool cannot run out first.
    assert(self.node_count_max >= self.token_count_max);
    // Each node is a child in at most one list, so child lists cannot run out first.
    assert(self.extra_count_max >= self.node_count_max);
}

pub const Kind = enum(u8) { value, state, query, mutation };

pub const Statement = struct {
    /// The name token: an identifier or a `$` name.
    name: u32,
    kind: Kind,
    /// The root node of the right-hand side.
    value: u32,
    /// One past the statement's last token.
    end: u32,
};

pub const Error = error{
    SourceTooLarge,
    UnresolvedCapacityExhausted,
} || prepare.Error || lexer.Error || statements.Error || error{NestingTooDeep};

pub fn Program(comptime limits: Limits) type {
    comptime validate(limits);
    const bytes = prepare.bytesNeeded(limits.source_bytes_max);
    return struct {
        fenced: [bytes]u8,
        stripped: [bytes]u8,
        tokens: [limits.token_count_max]Token,
        names: union {
            splits: [limits.statement_count_max]statements.Statement,
            sorted: [limits.statement_count_max]u32,
        },
        nodes: [limits.node_count_max]Node,
        extra: [limits.extra_count_max]u32,
        walk: [limits.node_count_max]u32,
        /// Per node, for `holdPending`: its value is computed with, not just placed.
        value_use: std.StaticBitSet(limits.node_count_max),
        /// Reference nodes that name an `@Each` loop variable, not a statement (3.5).
        scoped: std.StaticBitSet(limits.node_count_max),
        statement_table: [limits.statement_count_max]Statement,
        unresolved: [limits.unresolved_count_max]u32,
        reachable: std.StaticBitSet(limits.statement_count_max),
        /// Reference tokens per statement, for the cycle search: statement `i` owns
        /// `edges[edge_start[i]..edge_start[i + 1]]`. Each reference node adds one edge.
        edges: [limits.node_count_max]u32,
        edge_start: [limits.statement_count_max + 1]u32,
        dfs: [limits.statement_count_max]Frame,
        pool: expression.Pool,
        text: []const u8,
        token_count: u32,
        statement_count: u32,
        unresolved_count: u32,
        /// The input ended inside a string (Appendix B `incomplete`).
        incomplete: bool,
        entry: ?u32,
        /// The entry is the first call to the library's root component, not `root`.
        entry_fallback: bool,

        const Self = @This();
        const Frame = struct { statement: u32, edge: u32 };
        pub const statement_count_max = limits.statement_count_max;
        pub const node_count_max = limits.node_count_max;

        /// Large: create it on the heap during initialization and initialize it here.
        pub noinline fn initInPlace(self: *Self) void {
            self.pool = .{ .nodes = &self.nodes, .extra = &self.extra };
            self.value_use = .empty;
            self.reset();
            assert(self.pool.nodes.len == limits.node_count_max);
            assert(self.statement_count == 0);
        }

        fn reset(self: *Self) void {
            assert(self.pool.nodes.ptr == &self.nodes);
            self.pool.node_count = 0;
            self.pool.extra_count = 0;
            self.reachable = .empty;
            self.scoped = .empty;
            self.text = "";
            self.token_count = 0;
            self.statement_count = 0;
            self.names = .{ .sorted = undefined };
            self.unresolved_count = 0;
            self.incomplete = false;
            self.entry = null;
            self.entry_fallback = false;
        }

        /// Builds the program from a complete response. `root_component` is the library's
        /// root component, for the entry fallback; null means only `root` is an entry.
        pub fn build(self: *Self, source: []const u8, root_component: ?[]const u8) Error!void {
            return self.buildMode(source, root_component, .all);
        }

        /// Builds only the statements that are complete (section 4, rule 1), so a
        /// streaming UI shows each component once, whole, instead of reflowing as its
        /// text arrives. The pending tail is ignored; call `build` when the stream ends.
        pub fn buildCompleted(
            self: *Self,
            source: []const u8,
            root_component: ?[]const u8,
        ) Error!void {
            return self.buildMode(source, root_component, .completed);
        }

        const Mode = enum { all, completed };

        fn buildMode(
            self: *Self,
            source: []const u8,
            root_component: ?[]const u8,
            mode: Mode,
        ) Error!void {
            assert(self.pool.nodes.ptr == &self.nodes);
            self.reset();
            if (source.len > limits.source_bytes_max) return error.SourceTooLarge;
            self.text = try prepare.prepare(source, &self.fenced, &self.stripped);
            const lexed = try lexer.lex(self.text, &self.tokens);
            self.token_count = lexed.count;
            // Appendix B: the input ended inside an unclosed string or bracket.
            self.incomplete = lexed.incomplete or bracketsOpen(self.tokens[0..lexed.count]);
            self.names = .{ .splits = undefined };
            const split = try statements.split(self.tokens[0..lexed.count], &self.names.splits);
            const used = if (mode == .completed) split.complete_count else split.count;
            // Only the ignored tail can be open; what is built is whole.
            if (mode == .completed) self.incomplete = false;
            assert(used <= split.count);
            try self.parseStatements(used);
            self.index_names();
            self.markScoped();
            if (mode == .completed) self.holdPending();
            self.findEntry(root_component);
            try self.markReachable();
            assert(self.statement_count <= split.count);
            if (self.entry) |entry| assert(entry < self.statement_count);
        }

        pub fn statementSlice(self: *const Self) []const Statement {
            assert(self.statement_count <= limits.statement_count_max);
            return self.statement_table[0..self.statement_count];
        }

        pub fn tokenText(self: *const Self, token: u32) []const u8 {
            assert(token < self.token_count);
            const range = self.tokens[token];
            assert(range.end <= self.text.len);
            return self.text[range.start..range.end];
        }

        pub fn nameOf(self: *const Self, index: u32) []const u8 {
            assert(index < self.statement_count);
            const name = self.tokenText(self.statement_table[index].name);
            // A statement name is an identifier or `$` name token, never empty.
            assert(name.len > 0);
            return name;
        }

        /// The statement's text from its name to its last token, for an edit merge.
        pub fn sourceOf(self: *const Self, index: u32) []const u8 {
            assert(index < self.statement_count);
            const statement = self.statement_table[index];
            assert(statement.name + 2 < statement.end);
            assert(statement.end <= self.token_count);
            const start = self.tokens[statement.name].start;
            return self.text[start..self.tokens[statement.end - 1].end];
        }

        /// Sort equal names newest first so a lower bound finds the live definition.
        fn index_names(self: *Self) void {
            assert(self.statement_count <= limits.statement_count_max);
            self.names = .{ .sorted = undefined };
            const sorted = self.names.sorted[0..self.statement_count];
            for (sorted, 0..) |*slot, index| slot.* = @intCast(index);
            std.sort.heap(u32, sorted, @as(*const Self, self), index_names_less);
        }

        fn index_names_less(self: *const Self, left: u32, right: u32) bool {
            assert(left < self.statement_count);
            assert(right < self.statement_count);
            return switch (std.mem.order(u8, self.nameOf(left), self.nameOf(right))) {
                .lt => true,
                .eq => left > right,
                .gt => false,
            };
        }

        /// The statement a name refers to: the last definition wins (section 2.4).
        pub fn lookup(self: *const Self, name: []const u8) ?u32 {
            assert(name.len > 0);
            assert(self.statement_count <= limits.statement_count_max);
            var start: u32 = 0;
            var end = self.statement_count;
            var found: ?u32 = null;
            while (start < end) {
                const middle = start + @divFloor(end - start, 2);
                const index = self.names.sorted[middle];
                switch (std.mem.order(u8, self.nameOf(index), name)) {
                    .lt => start = middle + 1,
                    .gt => end = middle,
                    .eq => {
                        found = index;
                        end = middle;
                    },
                }
            }
            return found;
        }

        /// The current definition of its name: no later statement redefines it.
        pub fn isLive(self: *const Self, index: u32) bool {
            assert(index < self.statement_count);
            const found = self.lookup(self.nameOf(index)).?;
            assert(found >= index);
            return found == index;
        }

        /// A value statement the entry cannot reach. Redefined statements, which no name
        /// reaches, are not orphans, and with no entry there are none (section 2.3).
        pub fn isOrphan(self: *const Self, index: u32) bool {
            assert(index < self.statement_count);
            if (self.entry) |entry| assert(entry < self.statement_count);
            if (self.entry == null) return false;
            if (self.statement_table[index].kind != .value) return false;
            if (!self.isLive(index)) return false;
            return !self.reachable.isSet(index);
        }

        pub fn unresolvedSlice(self: *const Self) []const u32 {
            assert(self.unresolved_count <= limits.unresolved_count_max);
            return self.unresolved[0..self.unresolved_count];
        }

        /// A statement whose value is missing an operand is dropped (section 4, rule 2).
        fn parseStatements(self: *Self, split_count: u32) Error!void {
            assert(self.statement_count == 0);
            assert(split_count <= self.names.splits.len);
            for (self.names.splits[0..split_count]) |split| {
                if (split.value_start == split.value_end) continue;
                const range: expression.Range = .{
                    .start = split.value_start,
                    .end = split.value_end,
                };
                const tokens = self.tokens[0..self.token_count];
                const value = expression.parse(self.text, tokens, range, &self.pool) catch |err| {
                    switch (err) {
                        error.Incomplete => continue,
                        error.NestingTooDeep => return error.NestingTooDeep,
                        // `Limits.validate` proves both pools outlast the token array.
                        error.NodeCapacityExhausted, error.ExtraCapacityExhausted => unreachable,
                    }
                };
                const kind = self.classify(split.name, value);
                assert(self.statement_count < self.statement_table.len);
                self.statement_table[self.statement_count] = .{
                    .name = split.name,
                    .kind = kind,
                    .value = value,
                    .end = split.value_end,
                };
                self.statement_count += 1;
            }
            assert(self.statement_count <= split_count);
        }

        /// Section 2.1, in order: Query, Mutation, a `$` name, then everything else.
        fn classify(self: *const Self, name: u32, value: u32) Kind {
            assert(value < self.pool.node_count);
            assert(name < self.token_count);
            const node = self.nodes[value];
            if (node.kind == .call and self.tokens[node.c].kind == .identifier) {
                const head = self.tokenText(node.c);
                if (std.mem.eql(u8, head, "Query")) return .query;
                if (std.mem.eql(u8, head, "Mutation")) return .mutation;
            }
            if (self.tokens[name].kind == .state_name) return .state;
            assert(self.tokens[name].kind == .identifier);
            return .value;
        }

        /// Section 2.2: the statement named `root`; otherwise the first live value
        /// statement whose value calls the library's root component.
        fn findEntry(self: *Self, root_component: ?[]const u8) void {
            assert(self.entry == null);
            assert(!self.entry_fallback);
            if (self.lookup("root")) |index| {
                self.entry = index;
                return;
            }
            const component = root_component orelse return;
            for (self.statementSlice(), 0..) |statement, index| {
                if (statement.kind != .value) continue;
                if (!self.isLive(@intCast(index))) continue;
                const node = self.nodes[statement.value];
                if (node.kind != .call) continue;
                if (!std.mem.eql(u8, self.tokenText(node.c), component)) continue;
                self.entry = @intCast(index);
                self.entry_fallback = true;
                return;
            }
        }

        /// Walks from the entry and from every query and mutation, whose arguments make
        /// statements reachable too. With no entry there are no orphans to find.
        fn markReachable(self: *Self) Error!void {
            assert(self.unresolved_count == 0);
            const entry = self.entry orelse return;
            assert(entry < self.statement_count);
            try self.walkFrom(entry);
            assert(self.reachable.isSet(entry));
            self.collectEdges();
            try self.findCycles(entry);
            for (self.statementSlice(), 0..) |statement, index| {
                const data = statement.kind == .query or statement.kind == .mutation;
                if (!data) continue;
                if (!self.isLive(@intCast(index))) continue;
                try self.walkFrom(@intCast(index));
            }
        }

        /// Every node is pushed at most once: each statement's tree is walked once, and
        /// trees share no nodes. So the stack never holds more than the node count.
        fn walkFrom(self: *Self, start: u32) Error!void {
            assert(start < self.statement_count);
            if (self.reachable.isSet(start)) return;
            self.reachable.set(start);
            var count: u32 = 1;
            self.walk[0] = self.statement_table[start].value;
            while (count > 0) {
                assert(count <= self.pool.node_count);
                count -= 1;
                const at = self.walk[count];
                const node = self.nodes[at];
                if (node.kind == .reference) {
                    if (!self.scoped.isSet(at)) count = try self.follow(node.a, count);
                    continue;
                }
                count = self.pushChildren(node, count);
            }
        }

        /// Records each statement's reference tokens, in tree order.
        fn collectEdges(self: *Self) void {
            var edge_count: u32 = 0;
            assert(self.statement_count < self.edge_start.len);
            for (self.statementSlice(), 0..) |statement, index| {
                self.edge_start[index] = edge_count;
                var count: u32 = 1;
                self.walk[0] = statement.value;
                while (count > 0) {
                    assert(count <= self.pool.node_count);
                    count -= 1;
                    const at = self.walk[count];
                    const node = self.nodes[at];
                    if (node.kind == .reference and !self.scoped.isSet(at)) {
                        // Each reference node is one edge, so edges never outnumber nodes.
                        assert(edge_count < self.edges.len);
                        self.edges[edge_count] = node.a;
                        edge_count += 1;
                    }
                    count = self.pushChildren(node, count);
                }
            }
            self.edge_start[self.statement_count] = edge_count;
            assert(edge_count <= self.pool.node_count);
        }

        /// A reference back to a statement on the current path closes a cycle and is
        /// unresolved there (section 2.3). One search from the entry visits each statement
        /// once; a cycle met only through a second path to a finished statement is not
        /// reported, an approximation of the per-path rule the renderer applies exactly.
        fn findCycles(self: *Self, entry: u32) Error!void {
            var on_path: std.StaticBitSet(limits.statement_count_max) = .empty;
            var done: std.StaticBitSet(limits.statement_count_max) = .empty;
            var depth: u32 = 1;
            assert(entry < self.statement_count);
            self.dfs[0] = .{ .statement = entry, .edge = self.edge_start[entry] };
            on_path.set(entry);
            while (depth > 0) {
                const top = &self.dfs[depth - 1];
                if (top.edge == self.edge_start[top.statement + 1]) {
                    on_path.unset(top.statement);
                    done.set(top.statement);
                    depth -= 1;
                    continue;
                }
                const token = self.edges[top.edge];
                top.edge += 1;
                const target = self.lookup(self.tokenText(token)) orelse continue;
                if (on_path.isSet(target)) {
                    try self.noteUnresolved(token);
                    continue;
                }
                if (done.isSet(target)) continue;
                // A statement joins the path once, so the depth never passes the count.
                assert(depth < self.statement_count);
                self.dfs[depth] = .{ .statement = target, .edge = self.edge_start[target] };
                on_path.set(target);
                depth += 1;
            }
        }

        fn follow(self: *Self, token: u32, count: u32) Error!u32 {
            const name = self.tokenText(token);
            const index = self.lookup(name) orelse {
                try self.noteUnresolved(token);
                return count;
            };
            assert(index < self.statement_count);
            if (self.reachable.isSet(index)) return count;
            self.reachable.set(index);
            assert(count < self.walk.len);
            self.walk[count] = self.statement_table[index].value;
            return count + 1;
        }

        fn pushChildren(self: *Self, node: Node, count_start: u32) u32 {
            assert(count_start <= self.walk.len);
            var count = count_start;
            var operands: [3]u32 = undefined;
            const direct: []const u32 = switch (node.kind) {
                .unary, .member => blk: {
                    operands[0] = node.a;
                    break :blk operands[0..1];
                },
                .binary, .index => blk: {
                    operands[0] = node.a;
                    operands[1] = node.b;
                    break :blk operands[0..2];
                },
                .ternary => blk: {
                    operands = .{ node.a, node.b, node.c };
                    break :blk operands[0..3];
                },
                .array, .object, .call => self.pool.children(node),
                else => &.{},
            };
            assert(count + direct.len <= self.walk.len);
            for (direct) |child| {
                self.walk[count] = child;
                count += 1;
            }
            return count;
        }

        /// Marks the references that name an `@Each` loop variable: inside its template,
        /// the name is the element, not a statement (section 3.5), so it is neither
        /// unresolved nor an edge. The name argument itself is marked too when it is a
        /// bare name. An outer loop's name stays visible in an inner template, so marking
        /// each loop on its own covers nesting.
        ///
        /// Work: one walk of every node to find the loops, kept in `edges`, which
        /// `collectEdges` rebuilds later; then one walk of each loop's template. Nested
        /// loops rewalk inner templates, so the cost is nodes times nesting depth.
        fn markScoped(self: *Self) void {
            assert(self.scoped.count() == 0);
            assert(self.statement_count <= limits.statement_count_max);
            var loop_count: u32 = 0;
            for (self.statementSlice()) |statement| {
                var count: u32 = 1;
                self.walk[0] = statement.value;
                while (count > 0) {
                    assert(count <= self.pool.node_count);
                    count -= 1;
                    const at = self.walk[count];
                    if (self.loopName(at) != null) {
                        // Each loop is one call node, so loops never outnumber nodes.
                        assert(loop_count < self.edges.len);
                        self.edges[loop_count] = at;
                        loop_count += 1;
                    }
                    count = self.pushChildren(self.nodes[at], count);
                }
            }
            for (self.edges[0..loop_count]) |call| self.markLoop(call);
            assert(loop_count <= self.pool.node_count);
        }

        /// The loop variable of `@Each(array, name, template)`, given as a bare name or a
        /// string; null for any other node. Upstream accepts both forms.
        pub fn loopName(self: *const Self, at: u32) ?[]const u8 {
            assert(at < self.pool.node_count);
            const node = self.nodes[at];
            if (node.kind != .call) return null;
            if (self.tokens[node.c].kind != .function_name) return null;
            if (!std.mem.eql(u8, self.tokenText(node.c), "Each")) return null;
            const args = self.pool.children(node);
            if (args.len < 3) return null;
            const name = self.nodes[args[1]];
            const text = switch (name.kind) {
                .reference => self.tokenText(name.a),
                .string => std.mem.trim(u8, self.tokenText(name.a), "\""),
                else => return null,
            };
            if (text.len == 0) return null;
            assert(text.len <= self.text.len);
            return text;
        }

        fn markLoop(self: *Self, call: u32) void {
            const name = self.loopName(call).?;
            const args = self.pool.children(self.nodes[call]);
            assert(args.len >= 3);
            if (self.nodes[args[1]].kind == .reference) self.scoped.set(args[1]);
            var count: u32 = 1;
            self.walk[0] = args[2];
            while (count > 0) {
                assert(count <= self.pool.node_count);
                count -= 1;
                const at = self.walk[count];
                const node = self.nodes[at];
                if (node.kind == .reference and std.mem.eql(u8, self.tokenText(node.a), name)) {
                    self.scoped.set(at);
                }
                count = self.pushChildren(node, count);
            }
        }

        /// Streaming only: drops each statement that computes with a name not yet defined,
        /// so `note.length < 30 ? Card(...) : null` waits for `note` instead of showing a
        /// branch that flips when `note` arrives. A missing name in a component or list
        /// slot is the normal top-down placeholder and holds nothing back. Only cycles
        /// downstream of a missing name are held. Each dependent is queued at most once.
        fn holdPending(self: *Self) void {
            assert(self.unresolved_count == 0);
            assert(self.entry == null);
            var pending: Pending = .{};
            self.collectValueUses(&pending);
            if (pending.count == 0) return;
            var head: u32 = 0;
            while (head < pending.count) : (head += 1) {
                assert(pending.count <= self.statement_count);
                const target = self.dfs[head].statement;
                assert(pending.held.isSet(target));
                var edge = self.edge_start[target];
                while (edge < self.pool.node_count) : (edge = self.edges[edge]) {
                    // Edges are prepended in descending slot order, so links only advance.
                    assert(self.edges[edge] > edge);
                    self.enqueue_held(&pending, self.walk[edge]);
                }
            }
            self.dropHeld(&pending.held);
        }

        const Pending = struct {
            held: std.StaticBitSet(limits.statement_count_max) = .empty,
            count: u32 = 0,
        };

        fn enqueue_held(self: *Self, pending: *Pending, index: u32) void {
            assert(index < self.statement_count);
            if (pending.held.isSet(index)) return;
            assert(pending.count < self.statement_count);
            pending.held.set(index);
            self.dfs[pending.count].statement = index;
            pending.count += 1;
        }

        /// Each computed reference either seeds the queue or prepends a dependent to
        /// its target's list. The walk stack holds unvisited nodes at the front; each
        /// reverse edge consumes one visited node's space at the back. `collectEdges`
        /// rebuilds the forward graph after propagation.
        fn collectValueUses(self: *Self, pending: *Pending) void {
            var first_edge = self.pool.node_count;
            assert(self.statement_count < self.edge_start.len);
            @memset(self.edge_start[0..self.statement_count], first_edge);
            for (self.statementSlice(), 0..) |statement, index| {
                self.value_use.unset(statement.value);
                var count: u32 = 1;
                assert(count <= first_edge);
                self.walk[0] = statement.value;
                while (count > 0) {
                    assert(count <= first_edge);
                    count -= 1;
                    const at = self.walk[count];
                    const node = self.nodes[at];
                    const computed = self.value_use.isSet(at) and !self.scoped.isSet(at);
                    if (node.kind == .reference and computed) {
                        const target = self.lookup(self.tokenText(node.a)) orelse {
                            self.enqueue_held(pending, @intCast(index));
                            continue;
                        };
                        assert(count < first_edge);
                        first_edge -= 1;
                        self.walk[first_edge] = @intCast(index);
                        self.edges[first_edge] = self.edge_start[target];
                        self.edge_start[target] = first_edge;
                        continue;
                    }
                    count = self.pushValueChildren(at, count);
                    assert(count <= first_edge);
                }
            }
        }

        /// Pushes a node's children, marking those whose value is computed with: operands,
        /// a ternary condition, and `@` function arguments. Others inherit the parent's mark.
        fn pushValueChildren(self: *Self, at: u32, count_start: u32) u32 {
            assert(at < self.pool.node_count);
            const node = self.nodes[at];
            const inherited = self.value_use.isSet(at);
            const count = self.pushChildren(node, count_start);
            assert(count >= count_start);
            const function_call = node.kind == .call and
                self.tokens[node.c].kind == .function_name;
            for (self.walk[count_start..count]) |child| {
                const computed = switch (node.kind) {
                    .unary, .binary, .member, .index => true,
                    .ternary => child == node.a or inherited,
                    .call => function_call or inherited,
                    else => inherited,
                };
                self.value_use.setValue(child, computed);
            }
            return count;
        }

        /// Stable compaction preserves the relative order of duplicate definitions.
        /// Reuse the spent list heads as an old-to-new map to avoid sorting again.
        fn dropHeld(self: *Self, held: *const std.StaticBitSet(limits.statement_count_max)) void {
            const count_before = self.statement_count;
            var kept: u32 = 0;
            for (0..count_before) |index| {
                if (held.isSet(index)) continue;
                assert(kept <= index);
                self.edge_start[index] = kept;
                self.statement_table[kept] = self.statement_table[index];
                kept += 1;
            }
            var sorted_count: u32 = 0;
            for (self.names.sorted[0..count_before]) |index| {
                if (held.isSet(index)) continue;
                assert(sorted_count < kept);
                self.names.sorted[sorted_count] = self.edge_start[index];
                sorted_count += 1;
            }
            assert(sorted_count == kept);
            self.statement_count = kept;
            assert(kept <= count_before);
        }

        fn noteUnresolved(self: *Self, token: u32) Error!void {
            const name = self.tokenText(token);
            for (self.unresolvedSlice()) |seen| {
                if (std.mem.eql(u8, self.tokenText(seen), name)) return;
            }
            if (self.unresolved_count == limits.unresolved_count_max) {
                return error.UnresolvedCapacityExhausted;
            }
            assert(self.unresolved_count < self.unresolved.len);
            self.unresolved[self.unresolved_count] = token;
            self.unresolved_count += 1;
            assert(self.unresolved_count <= limits.unresolved_count_max);
        }
    };
}

/// Whether a bracket is still open at the end. A closer with nothing open is skipped, as
/// implicit closing skips it (section 4, rule 2).
fn bracketsOpen(tokens: []const Token) bool {
    var depth: u32 = 0;
    for (tokens) |token| {
        switch (token.kind) {
            .paren_open, .bracket_open, .brace_open => depth += 1,
            .paren_close, .bracket_close, .brace_close => depth -|= 1,
            else => {},
        }
        assert(depth <= tokens.len);
    }
    return depth > 0;
}

const test_limits: Limits = .{
    .source_bytes_max = 1024,
    .token_count_max = 512,
    .statement_count_max = 64,
    .node_count_max = 512,
    .extra_count_max = 512,
    .unresolved_count_max = 4,
};
const TestProgram = Program(test_limits);
/// The package-wide test budget, shared with the evaluator and renderer tests.
const PackageProgram = Program(@import("test_limits.zig").limits.program);

const Summary = struct {
    entry: []const u8 = "",
    fallback: bool = false,
    unresolved: []const u8 = "",
    orphans: []const u8 = "",
};

/// Builds `source` and compares the entry name and the comma-joined unresolved and orphan
/// names, which come out in walk and statement order.
fn expectSummary(source: []const u8, expected: Summary) !void {
    assert(source.len > 0);
    assert(source.len <= test_limits.source_bytes_max);
    const program = try std.testing.allocator.create(TestProgram);
    defer std.testing.allocator.destroy(program);
    program.initInPlace();
    try program.build(source, "Stack");
    const entry = if (program.entry) |index| program.nameOf(index) else "";
    try std.testing.expectEqualStrings(expected.entry, entry);
    try std.testing.expectEqual(expected.fallback, program.entry_fallback);
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    for (program.unresolvedSlice(), 0..) |token, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll(program.tokenText(token));
    }
    try std.testing.expectEqualStrings(expected.unresolved, writer.buffered());
    writer = std.Io.Writer.fixed(&buffer);
    var orphan_count: u32 = 0;
    for (0..program.statement_count) |index| {
        if (!program.isOrphan(@intCast(index))) continue;
        if (orphan_count > 0) try writer.writeAll(",");
        try writer.writeAll(program.nameOf(@intCast(index)));
        orphan_count += 1;
    }
    try std.testing.expectEqualStrings(expected.orphans, writer.buffered());
}

// Goal: entry/001 to entry/007. `root` wins wherever it is; without it the first value
// statement calling the root component is the entry, never a state declaration.
test "the entry is root, else the first call to the root component" {
    try expectSummary("root = Stack([t])\nt = Text(\"Hi\")", .{ .entry = "root" });
    try expectSummary("title = Text(\"O\")\npage = Stack([title])", .{
        .entry = "page",
        .fallback = true,
    });
    try expectSummary("$tab = Stack([])\npage = Stack([Text(\"A\")])", .{
        .entry = "page",
        .fallback = true,
    });
    try expectSummary("root = \"hello\"", .{ .entry = "root" });
    try expectSummary("title = Text(\"Orders\")", .{});
}

// Goal: errors/003 and evaluation/001. An unknown name is unresolved; a value statement
// the entry misses is an orphan, but state, queries, and what queries read are not.
test "unresolved names and orphans" {
    try expectSummary("root = main\nother = Stack([Text(\"x\")])", .{
        .entry = "root",
        .unresolved = "main",
        .orphans = "other",
    });
    try expectSummary(
        "root = Stack([Text(label)])\n$count = 2\nlabel = \"N: \" + $count\n" ++
            "data = Query(\"list\", {s: filter}, {})\nfilter = \"open\"\nunused = Text(\"x\")",
        .{ .entry = "root", .orphans = "unused" },
    );
}

// Goal: evaluation/004 and evaluation/003. A redefined statement is neither used nor an
// orphan, and a reference cycle ends instead of looping.
test "later definitions win and cycles terminate" {
    try expectSummary("root = Stack([t])\nt = Text(\"first\")\nt = Text(\"second\")", .{
        .entry = "root",
    });
    try expectSummary("root = Stack([a])\na = Card(\"A\", [b])\nb = Card(\"B\", [a])", .{
        .entry = "root",
        .unresolved = "a",
    });
}

test "a statement missing an operand is dropped and its name unresolved" {
    try expectSummary("root = Stack([a])\na = 1 +", .{ .entry = "root", .unresolved = "a" });
}

test "Query and Mutation classify ahead of a dollar name" {
    const program = try std.testing.allocator.create(TestProgram);
    defer std.testing.allocator.destroy(program);
    program.initInPlace();
    try program.build("$q = Query(\"t\", {}, {})\nm = Mutation(\"t\", {})\n$s = 1\nv = 2", null);
    const kinds = [_]Kind{ .query, .mutation, .state, .value };
    for (kinds, program.statementSlice()) |kind, statement| {
        try std.testing.expectEqual(kind, statement.kind);
    }
}

// Goal: capacity boundaries fail fast. Source at exactly the limit builds, one byte more
// is refused; four unresolved names fit, a fifth fails.
test "source and unresolved limits fill exactly and fail one past" {
    const program = try std.testing.allocator.create(TestProgram);
    defer std.testing.allocator.destroy(program);
    program.initInPlace();
    var source: [test_limits.source_bytes_max + 1]u8 = @splat(' ');
    try program.build(source[0..test_limits.source_bytes_max], null);
    try std.testing.expectError(error.SourceTooLarge, program.build(&source, null));
    try program.build("root = [a, b, c, d]", null);
    try std.testing.expectEqual(@as(u32, 4), program.unresolved_count);
    const over = program.build("root = [a, b, c, d, e]", null);
    try std.testing.expectError(error.UnresolvedCapacityExhausted, over);
}

// Goal: a streaming UI sees each statement once and whole. Method: a prefix that ends inside
// the second statement builds one statement with `buildCompleted`, which reports it whole,
// and two with `build`, which closes the tail implicitly.
test "buildCompleted ignores the pending tail" {
    const program = try std.testing.allocator.create(PackageProgram);
    defer std.testing.allocator.destroy(program);

    program.initInPlace();
    const prefix = "root = Stack([a, b])\na = Text(\"x\")\nb = Text(\"partial";
    try program.buildCompleted(prefix, null);
    try std.testing.expectEqual(@as(u32, 2), program.statement_count);
    try std.testing.expect(!program.incomplete);
    try std.testing.expectEqual(@as(?u32, null), program.lookup("b"));
    try program.build(prefix, null);
    try std.testing.expectEqual(@as(u32, 3), program.statement_count);
    try std.testing.expect(program.incomplete);
}

// Goal: while streaming, a statement that computes with a missing name waits, and so does
// one that computes with a waiting statement, while a missing child slot holds nothing back.
// Method: `banner` tests `note`, `size` tests `banner`, and `root` places `body`, all
// before their targets arrive; then `note` arrives and both computed statements return.
test "buildCompleted holds statements until computed-with names resolve" {
    const program = try std.testing.allocator.create(PackageProgram);
    defer std.testing.allocator.destroy(program);

    program.initInPlace();
    const head =
        \\root = Stack([banner, body])
        \\banner = note.length < 30 ? Text("short") : null
        \\size = @Count([banner])
        \\label = Text(title)
        \\pad = 1
    ;
    try program.buildCompleted(head, null);
    try std.testing.expectEqual(@as(u32, 2), program.statement_count);
    try std.testing.expect(program.lookup("root") != null);
    try std.testing.expect(program.lookup("label") != null);
    try std.testing.expectEqual(@as(?u32, null), program.lookup("banner"));
    try std.testing.expectEqual(@as(?u32, null), program.lookup("size"));
    // The newline and the next line's first token complete `pad` and `note`.
    try program.buildCompleted(head ++ "\nnote = \"hi\"\nend", null);
    try std.testing.expectEqual(@as(u32, 6), program.statement_count);
    try std.testing.expect(program.lookup("size") != null);
    // A complete `build` never holds back: missing names stay unresolved, as upstream.
    try program.build(head, null);
    try std.testing.expectEqual(@as(u32, 5), program.statement_count);
}

// The last statement strands every predecessor, one per pass in a forward rescan.
// Duplicate edges must not enqueue a statement twice even when the queue fills exactly.
test "a full forward chain propagates from its tail and reuses the entire index" {
    const program = try std.testing.allocator.create(TestProgram);
    defer std.testing.allocator.destroy(program);

    program.initInPlace();
    var source: [test_limits.source_bytes_max]u8 = undefined;
    var writer = std.Io.Writer.fixed(&source);
    const last = test_limits.statement_count_max - 1;
    for (0..last) |index| {
        try writer.print("v{d}=v{d}+v{d}\n", .{ index, index + 1, index + 1 });
    }
    const prefix = writer.buffered().len;
    try writer.print("v{d}=missing+missing\nend", .{last});
    try program.buildCompleted(writer.buffered(), null);
    try std.testing.expectEqual(0, program.statement_count);
    try std.testing.expect(program.lookup("v0") == null);

    writer.end = prefix;
    try writer.print("v{d}=1\nend", .{last});
    try program.buildCompleted(writer.buffered(), null);
    try std.testing.expectEqual(test_limits.statement_count_max, program.statement_count);
    for (0..program.statement_count) |index| {
        try std.testing.expect(program.isLive(@intCast(index)));
    }
    try writer.writeAll("=2");
    const over = program.build(writer.buffered(), null);
    try std.testing.expectError(error.StatementCapacityExhausted, over);
}

// Resolve against the original winners, then expose surviving definitions in compacted
// order. Only the cycle with a missing operand should be held.
test "pending cycles and shadowed names survive stable index compaction" {
    const program = try std.testing.allocator.create(TestProgram);
    defer std.testing.allocator.destroy(program);

    program.initInPlace();
    try program.buildCompleted(
        \\a = b + missing
        \\b = a + a
        \\x = 1
        \\y = x + 1
        \\x = b + 1
        \\root = Stack([x, c])
        \\c = d + 1
        \\d = c + 1
        \\end
    , null);
    try std.testing.expectEqual(4, program.statement_count);
    try std.testing.expectEqual(0, program.lookup("x").?);
    try std.testing.expectEqual(1, program.entry.?);
    try std.testing.expect(program.lookup("y") == null);
    try std.testing.expectEqual(1, program.unresolved_count);
    try std.testing.expectEqualStrings("c", program.tokenText(program.unresolved[0]));
}

//! VOPR workloads for entity slot reuse. `dynamic_counters` drives the example app, whose
//! Add and Remove buttons create and remove `Counter` entities and whose cards bind `+` and
//! `-` to one entity each. `retained_counters` is a fixture that renders the same state
//! and gives every card retained UI state keyed by its entity's `key()`.
//!
//! The model mirrors the entity pool independently: its LIFO free stack, each slot's
//! generation, removals that wait for the end of the drain, and the storage a removal
//! clears. It predicts every press from the frame the drain hit-tests, so it sees a press on
//! a card whose entity was removed, and whose slot may already hold a replacement, exactly
//! as a user acting on a stale frame does. A handler for a removed entity must not reach its
//! replacement, and a recycled slot must start a new key, so its card's retained state
//! starts fresh while the old card's state lingers until the sweep releases it.
//!
//! Per instance, two snapshots of ten handles and at most 256 queued actions. A drain
//! lowers at most five events per action. Each check scans 140 example slots or three fixture
//! slots and 128 slab slots (at most 8 KiB of released card bytes). A full Add probes one
//! pool claim and records its result in a single u32. No runtime allocation.
const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");
const dynamic_counters = @import("dynamic_counters_example");
const vopr = @import("vopr.zig");
const vopr_events = @import("vopr_events.zig");
const vopr_frame = @import("vopr_frame.zig");

const assert = std.debug.assert;

const internals = gooey.internals;
const records = internals.records;
const input = gooey.input;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Entity = gooey.Entity;
const Window = internals.window.Window;
const Action = vopr.Action;
const Button = components.Button;

pub const Counter = dynamic_counters.Counter;
pub const State = dynamic_counters.State;
const counter_count_max: u32 = dynamic_counters.counter_count_max;

pub const App = dynamic_counters.App;

const retained_limits = blk: {
    var budget = gooey.ResourceLimits.nano;
    budget.entities.count_per_type_max = 3;
    break :blk budget;
};

const RetainedState = struct {
    counters: State = .{},
    refusals: u32 = 0,

    pub fn add(self: *RetainedState, effects: *gooey.Effects) void {
        const pool = effects.store.?.appPool(Counter).app_pool.?;
        assert(self.counters.counter_count + pool.removed_count <= pool.capacity());
        if (pool.free_count == 0) {
            // Probe the fallible boundary. The fail-fast child covers Effects.create here.
            if (pool.claim() != null) @panic("full counter pool accepted another claim");
            self.refusals += 1;
            return;
        }
        self.counters.addCounter(effects);
        assert(self.counters.counter_count <= pool.capacity());
    }

    pub fn remove(self: *RetainedState, effects: *gooey.Effects) void {
        self.counters.removeCounter(effects);
    }
};

pub const RetainedApp = gooey.App(RetainedState, renderRetained, .{
    .title = "Retained counters",
    .width = 600,
    .height = 400,
    .limits = retained_limits,
    .entities = &.{Counter},
});

/// A card's retained UI state. `owner` records the key it was created under, one more than
/// the key's index so that zeroed storage never names a key.
pub const Card = struct {
    owner: u64,
    taps: u32,

    fn init(self: *Card) void {
        self.owner = 0;
        self.taps = 0;
    }

    pub fn tap(self: *Card) void {
        assert(self.owner != 0);
        self.taps += 1;
    }
};

const add_label = "+ Add Counter";
const remove_label = "- Remove Counter";
const cards_per_row: u32 = 5;
const card_row_count: u32 = @divExact(counter_count_max, cards_per_row);

const drain_activations_max: u32 =
    App.limits.events.queue_count_max + internals.events.a11y_action_pending_max;

comptime {
    assert(RetainedApp.limits.entities.count_per_type_max < counter_count_max);
    assert(counter_count_max + @divFloor(drain_activations_max, 2) <=
        App.limits.entities.count_per_type_max);
    assert(@sizeOf(Card) <= internals.retained.size_classes[0]);
}

fn renderRetained(cx: *Cx) void {
    const s = cx.state(RetainedState);
    cx.render(ui.row(.{ .gap = 8 }, .{
        Button{ .label = add_label, .size = .small, .on_click = cx.on(RetainedState.add, .{}) },
        Button{
            .label = remove_label,
            .size = .small,
            .variant = .secondary,
            .on_click = cx.on(RetainedState.remove, .{}),
        },
    }));
    const live = s.counters.live();
    var row: u32 = 0;
    while (row < card_row_count) : (row += 1) {
        cx.beginBox(&.{
            .key = .{ .index = row },
            .style = .{ .direction = .row, .gap = 4 },
        });
        const first = row * cards_per_row;
        const end = @min(first + cards_per_row, @as(u32, @intCast(live.len)));
        var index = first;
        while (index < end) : (index += 1) renderCard(cx, live[index]);
        cx.endBox();
    }
}

fn renderCard(cx: *Cx, counter: Entity(Counter)) void {
    const data = cx.get(Counter, counter);
    const key = counter.key();
    cx.beginBox(&.{ .key = key, .style = .{ .padding = .all(4), .gap = 4 } });
    const handle = cx.retain(Card, cx.id(.{ .name = "card" }), .frame, Card.init);
    const card = cx.get(Card, handle);
    // The first build that retains the state stamps it with the key it was created under.
    // The model, not the app, checks that the state belongs to this key.
    if (card.owner == 0) card.owner = key.index + 1;
    const text = cx.fmt("{s}: {d}, {d} taps", .{ data.label, data.count, card.taps });
    cx.render(ui.text(text, .{ .size = 11 }));
    cx.render(ui.row(.{ .gap = 4 }, .{
        Button{
            .label = "-",
            .size = .small,
            .on_click = cx.on(Counter.decrement, .{ .entity = counter }),
        },
        Button{
            .label = "+",
            .size = .small,
            .on_click = cx.on(Counter.increment, .{ .entity = counter }),
        },
        Button{
            .label = "Tap",
            .size = .small,
            .on_click = cx.on(Card.tap, .{ .entity = handle }),
        },
    }));
    cx.endBox();
}

pub const Fixture = enum { example, retained };

pub const DynamicCountersModel = CountersModel(.example);
pub const RetainedCountersModel = CountersModel(.retained);

const pending_count_max: u32 = App.limits.events.queue_count_max;
const card_count_max: u32 = RetainedApp.limits.retained.slot_count_64;
const sweep_delay_frames: u32 = RetainedApp.limits.retained.sweep_delay_frames;
const label_prefix = "Counter ";

const AppPool = @typeInfo(@FieldType(App, "entity_pools")).array.child;
const SlotState = @typeInfo(@FieldType(AppPool, "states")).pointer.child;
const Slab = internals.retained.Slab;
const Handle = Entity(Counter);

comptime {
    assert(pending_count_max == RetainedApp.limits.events.queue_count_max);
    // Claim before sweep: this build, the previous build and the full grace period.
    assert(counter_count_max * (sweep_delay_frames + 2) <= card_count_max);
}

/// The counters one built frame shows, in render order: a press on that frame's n-th `+`
/// belongs to its n-th handle, whatever the pool has done since.
const Shown = struct {
    frame_number: u64,
    count: u32,
    handles: [counter_count_max]Handle,
};

/// A card whose retained state the slab must hold, by the key it was created under.
const CardEntry = struct {
    key_index: u64 = 0,
    taps: u32 = 0,
    touched_frame: u64 = 0,
    generation: u32 = 0,
};

/// The first disagreement between the model and the app, pool, or retained slab.
pub const Problem = struct {
    kind: Kind,
    slot: u32,
    expected: i64,
    actual: i64,

    pub const Kind = enum {
        counter_count,
        pool_refusals,
        counter_handle,
        free_count,
        removal_pending,
        generation,
        slot_state,
        free_order,
        value_count,
        value_label,
        storage_not_cleared,
        card_owner,
        card_taps,
        card_count,
        card_generation,
        card_touched,
        card_storage_not_cleared,
    };
};

pub const CountersStats = struct {
    adds: u32,
    adds_reused: u32,
    adds_refused: u32,
    pool_fills: u32,
    pool_refusals: u32,
    pending_refusals: u32,
    pool_refills: u32,
    removes: u32,
    removes_refused: u32,
    reclaims: u32,
    writes: u32,
    writes_removed: u32,
    presses_stale: u32,
    presses_stale_reused: u32,
    taps: u32,
    cards_created: u32,
    cards_reused: u32,
    cards_released: u32,
    cards_live_max: u32,

    const zero: CountersStats = std.mem.zeroes(CountersStats);

    pub fn format(self: CountersStats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d} adds ({d} into a reused slot, {d} refused by UI), {d} removes " ++
            "({d} refused empty), {d} slots reclaimed; {d} writes to live counters, {d} to " ++
            "counters removed in the same drain; {d} stale presses ({d} on a reused slot)", .{
            self.adds,                 self.adds_reused,     self.adds_refused,
            self.removes,              self.removes_refused, self.reclaims,
            self.writes,               self.writes_removed,  self.presses_stale,
            self.presses_stale_reused,
        });
        if (self.cards_created == 0) return;
        try writer.print("; {d} pool fills ({d} refills), {d} rejected claims " ++
            "({d} with removals pending)", .{
            self.pool_fills, self.pool_refills, self.pool_refusals, self.pending_refusals,
        });
        try writer.print("; {d} taps, {d} cards retained ({d} recycled), {d} released, " ++
            "up to {d} held", .{
            self.taps,           self.cards_created, self.cards_reused, self.cards_released,
            self.cards_live_max,
        });
    }
};

pub fn CountersModel(comptime fixture: Fixture) type {
    const FixtureState = if (fixture == .retained) RetainedState else State;
    const FixtureApp = if (fixture == .retained) RetainedApp else App;
    const slot_count = FixtureApp.limits.entities.count_per_type_max;
    return struct {
        pool: ?*const AppPool,
        slab: ?*const Slab,
        generations: [slot_count]u32,
        states: [slot_count]SlotState,
        values: [slot_count]i32,
        labels: [slot_count]u8,
        free: [slot_count]u32,
        free_count: u32,
        removed: [slot_count]u32,
        removed_count: u32,
        counters: [counter_count_max]Handle,
        counter_count: u32,
        /// The last two built frames, indexed by frame number: the rendered one and the
        /// one in flight or awaiting its flip.
        shown: [2]Shown,
        cards: [card_count_max]CardEntry,
        card_free: [card_count_max]u32,
        card_count: u32,
        clicks: vopr_events.Clicks,
        pending: [pending_count_max]Action,
        pending_count: u32,
        counts: CountersStats,

        const Self = @This();

        pub const Stats = CountersStats;

        pub const action_kinds: []const vopr.ActionKind = &.{
            .pointer, .key, .wait_ns, .tick_main, .present, .resize, .cancel,
        };

        pub const key_choices: []const input.KeyCode = &.{
            .tab, .@"return", .space, .escape, .left, .a,
        };

        pub fn init(self: *Self) void {
            self.pool = null;
            self.slab = null;
            self.generations = @splat(0);
            self.states = @splat(.free);
            self.values = @splat(0);
            self.labels = @splat(0);
            // The pool hands out slot 0 first: its free stack starts in descending order.
            for (&self.free, 0..) |*slot, index| slot.* = @intCast(slot_count - 1 - index);
            self.free_count = slot_count;
            self.removed_count = 0;
            self.counter_count = 0;
            self.shown = @splat(.{ .frame_number = 0, .count = 0, .handles = undefined });
            self.card_count = 0;
            self.cards = @splat(.{});
            for (&self.card_free, 0..) |*slot, index| slot.* = @intCast(card_count_max - 1 - index);
            self.clicks = .idle;
            self.pending_count = 0;
            self.counts = .zero;
            assert(self.free[slot_count - 1] == 0);
        }

        pub fn attach(self: *Self, window: *Window) void {
            assert(self.pool == null);
            self.pool = window.store.appPool(Counter).app_pool.?;
            self.slab = &window.retained.slabs[comptime internals.retained.classOf(Card)];
            assert(self.pool.?.capacity() == slot_count);
        }

        pub fn stats(self: *const Self) Stats {
            assert(self.counter_count <= counter_count_max);
            assert(self.card_count <= card_count_max);
            return self.counts;
        }

        pub fn pendingRoom(self: *const Self) u32 {
            assert(self.pending_count <= pending_count_max);
            return pending_count_max - self.pending_count;
        }

        pub fn queue(self: *Self, action: Action) void {
            assert(self.pending_count < pending_count_max);
            assert(action != .tick_main);
            assert(action != .present);
            self.pending[self.pending_count] = action;
            self.pending_count += 1;
        }

        pub fn beginDrain(self: *Self, window: *Window) void {
            assert(window.phase == .idle);
            assert(self.removed_count == 0);
            self.clicks.begin(window.focus);
        }

        /// Replays the drain's input against the frame it hit-tested, frees the drain's
        /// removals as `Store.freeRemoved` does, and records what a new frame shows.
        pub fn endDrain(self: *Self, window: *Window, published: bool) void {
            const frame = window.rendered();
            const shown = self.shownFor(frame.frame_number);
            for (self.pending[0..self.pending_count]) |*action| {
                const events = vopr_events.lower(action);
                for (events.slice()) |*event| {
                    const index = self.clicks.route(frame, event, false) orelse continue;
                    self.press(frame, shown, index);
                }
            }
            self.pending_count = 0;
            self.reclaim();
            if (published) self.noteBuild(window.built().frame_number);
            assert(self.removed_count == 0);
        }

        pub fn check(self: *const Self, state: *const FixtureState, step: u64) void {
            const problem = self.findProblem(state) orelse return;
            std.debug.panic("vopr {t} model: after step {d}: {t} at slot {d}: the model " ++
                "expects {d}, found {d}", .{
                fixture, step, problem.kind, problem.slot, problem.expected, problem.actual,
            });
        }

        /// The first disagreement, or null. Tests call this directly to show that a
        /// deliberate defect fails the intended check.
        pub fn findProblem(self: *const Self, state: *const FixtureState) ?Problem {
            if (fixture == .retained) {
                const expected = self.counts.pool_refusals;
                if (state.refusals != expected) {
                    return problemAt(.pool_refusals, 0, expected, state.refusals);
                }
            }
            const counters = if (fixture == .retained) &state.counters else state;
            if (self.findStateProblem(counters)) |problem| return problem;
            if (self.findPoolProblem()) |problem| return problem;
            if (self.findValueProblem()) |problem| return problem;
            if (fixture == .retained) return self.findCardProblem();
            return null;
        }

        fn shownFor(self: *const Self, frame_number: u64) *const Shown {
            const shown = &self.shown[frame_number % 2];
            if (shown.frame_number != frame_number) std.debug.panic(
                "vopr {t} model: no record of what frame {d} shows (have {d} and {d})",
                .{ fixture, frame_number, self.shown[0].frame_number, self.shown[1].frame_number },
            );
            assert(shown.count <= counter_count_max);
            return shown;
        }

        fn press(self: *Self, frame: *const records.Frame, shown: *const Shown, index: u32) void {
            assert(index < frame.hit_count);
            const record = &frame.hits[index];
            const name = buttonName(frame, record);
            if (std.mem.eql(u8, name, add_label)) return self.add();
            if (std.mem.eql(u8, name, remove_label)) return self.remove();
            const card = cardRank(frame, index, name);
            if (card >= shown.count) std.debug.panic(
                "vopr {t} model: frame {d} shows {d} cards but its {d}th \"{s}\" was pressed",
                .{ fixture, frame.frame_number, shown.count, card, name },
            );
            const handle = shown.handles[card];
            if (std.mem.eql(u8, name, "+")) return self.write(frame, record, handle, 1);
            if (std.mem.eql(u8, name, "-")) return self.write(frame, record, handle, -1);
            if (fixture == .retained) {
                if (std.mem.eql(u8, name, "Tap")) return self.tap(frame, record, handle);
            }
            std.debug.panic("vopr {t} model: a button named \"{s}\"", .{ fixture, name });
        }

        fn add(self: *Self) void {
            assert(self.counter_count <= counter_count_max);
            if (self.counter_count == counter_count_max) {
                self.counts.adds_refused += 1;
                return;
            }
            // Removals in this drain hold their slots until it ends, so live and removed
            // counters together must fit the app's entity budget.
            if (self.free_count == 0) {
                if (fixture == .example) std.debug.panic("vopr {t} model: Add needs a slot, " ++
                    "but {d} counters are live and {d} wait for the drain to end ({d} slots)", .{
                    fixture, self.counter_count, self.removed_count, slot_count,
                });
                self.counts.pool_refusals += 1;
                if (self.removed_count > 0) self.counts.pending_refusals += 1;
                return;
            }
            self.free_count -= 1;
            const slot = self.free[self.free_count];
            assert(self.states[slot] == .free);
            self.states[slot] = .live;
            self.values[slot] = 0;
            self.labels[slot] = @intCast(self.counter_count);
            if (self.generations[slot] > 0) self.counts.adds_reused += 1;
            self.counters[self.counter_count] = .{
                .slot = slot,
                .generation = self.generations[slot],
            };
            self.counter_count += 1;
            self.counts.adds += 1;
            if (self.counter_count == slot_count) {
                self.counts.pool_fills += 1;
                if (self.generations[slot] > 0) self.counts.pool_refills += 1;
            }
        }

        fn remove(self: *Self) void {
            assert(self.counter_count <= counter_count_max);
            if (self.counter_count == 0) {
                self.counts.removes_refused += 1;
                return;
            }
            self.counter_count -= 1;
            const handle = self.counters[self.counter_count];
            assert(self.states[handle.slot] == .live);
            assert(self.generations[handle.slot] == handle.generation);
            assert(self.removed_count < slot_count);
            self.states[handle.slot] = .removed;
            self.removed[self.removed_count] = handle.slot;
            self.removed_count += 1;
            self.counts.removes += 1;
        }

        /// A press on `+` or `-` names the entity its frame showed. It reaches that entity
        /// while the generation still matches, even after a removal earlier in the same
        /// drain, whose storage the end of the drain clears. Once the slot is freed, the
        /// press is stale and must change nothing, even when the slot holds a replacement.
        fn write(
            self: *Self,
            frame: *const records.Frame,
            record: *const records.HitRecord,
            handle: Handle,
            delta: i32,
        ) void {
            assert(delta == 1 or delta == -1);
            checkTarget(frame, record, .{
                .type_id = internals.handler.typeId(Counter),
                .slot = handle.slot,
                .generation = handle.generation,
            });
            const slot = handle.slot;
            if (self.generations[slot] != handle.generation) {
                self.counts.presses_stale += 1;
                if (self.states[slot] != .free) self.counts.presses_stale_reused += 1;
                return;
            }
            switch (self.states[slot]) {
                .live => self.counts.writes += 1,
                .removed => self.counts.writes_removed += 1,
                .free => std.debug.panic("vopr {t} model: slot {d} is free at the " ++
                    "generation {d} a frame showed", .{ fixture, slot, handle.generation }),
            }
            self.values[slot] += delta;
        }

        /// A card's retained state outlives every frame a press can hit-test, because the
        /// sweep keeps it `sweep_delay_frames` past its last build.
        fn tap(
            self: *Self,
            frame: *const records.Frame,
            record: *const records.HitRecord,
            handle: Handle,
        ) void {
            const slot = self.findCard(cardKey(handle)) orelse std.debug.panic(
                "vopr {t} model: Tap on frame {d} names a card the sweep released",
                .{ fixture, frame.frame_number },
            );
            checkTarget(frame, record, .{
                .type_id = internals.handler.typeId(Card),
                .slot = slot,
                .generation = self.cards[slot].generation,
            });
            self.cards[slot].taps += 1;
            self.counts.taps += 1;
        }

        /// Mirrors `Store.freeRemoved` at the end of every drain: each removed slot is
        /// cleared, moves one generation on, and returns to the top of the free stack.
        fn reclaim(self: *Self) void {
            assert(self.removed_count <= slot_count);
            for (self.removed[0..self.removed_count]) |slot| {
                assert(self.states[slot] == .removed);
                assert(self.free_count < slot_count);
                self.values[slot] = 0;
                self.labels[slot] = 0;
                self.generations[slot] +%= 1;
                self.states[slot] = .free;
                self.free[self.free_count] = slot;
                self.free_count += 1;
            }
            self.counts.reclaims += self.removed_count;
            self.removed_count = 0;
        }

        fn noteBuild(self: *Self, frame_number: u64) void {
            assert(frame_number > 0);
            const shown = &self.shown[frame_number % 2];
            assert(shown.frame_number < frame_number);
            shown.frame_number = frame_number;
            shown.count = self.counter_count;
            @memcpy(shown.handles[0..self.counter_count], self.counters[0..self.counter_count]);
            if (fixture == .retained) self.noteCards(frame_number);
        }

        /// Mirrors the build's retain and sweep: each shown card touches or creates the
        /// state under its key, then state untouched for more than the delay is released.
        fn noteCards(self: *Self, frame_number: u64) void {
            for (self.counters[0..self.counter_count]) |handle| {
                const key_index = cardKey(handle);
                if (self.findCard(key_index)) |slot| {
                    self.cards[slot].touched_frame = frame_number;
                    continue;
                }
                assert(self.card_count < card_count_max);
                const entry = &self.cards[self.card_free[card_count_max - self.card_count - 1]];
                assert(entry.touched_frame == 0);
                entry.key_index = key_index;
                entry.touched_frame = frame_number;
                if (entry.generation > 0) self.counts.cards_reused += 1;
                self.card_count += 1;
                self.counts.cards_created += 1;
            }
            for (&self.cards, 0..) |*entry, slot| {
                if (entry.touched_frame == 0) continue;
                assert(entry.touched_frame <= frame_number);
                if (frame_number - entry.touched_frame <= sweep_delay_frames) continue;
                assert(self.card_count > 0);
                self.card_free[card_count_max - self.card_count] = @intCast(slot);
                self.card_count -= 1;
                entry.* = .{ .generation = entry.generation +% 1 };
                self.counts.cards_released += 1;
            }
            self.counts.cards_live_max = @max(self.counts.cards_live_max, self.card_count);
        }

        fn findCard(self: *const Self, key_index: u64) ?u32 {
            assert(self.card_count <= card_count_max);
            for (&self.cards, 0..) |*entry, slot| {
                if (entry.touched_frame == 0) continue;
                if (entry.key_index == key_index) return @intCast(slot);
            }
            return null;
        }

        fn findStateProblem(self: *const Self, state: *const State) ?Problem {
            if (state.counter_count != self.counter_count) return .{
                .kind = .counter_count,
                .slot = 0,
                .expected = self.counter_count,
                .actual = state.counter_count,
            };
            for (state.live(), self.counters[0..self.counter_count], 0..) |actual, expected, i| {
                const same = actual.slot == expected.slot and
                    actual.generation == expected.generation;
                if (!same) return .{
                    .kind = .counter_handle,
                    .slot = @intCast(i),
                    .expected = @bitCast(expected.key().index),
                    .actual = @bitCast(actual.key().index),
                };
            }
            return null;
        }

        fn findPoolProblem(self: *const Self) ?Problem {
            const pool = self.pool.?;
            if (pool.free_count != self.free_count) {
                return problemAt(.free_count, 0, self.free_count, pool.free_count);
            }
            assert(self.counter_count + self.removed_count + self.free_count == slot_count);
            if (pool.removed_count != self.removed_count) {
                return problemAt(.removal_pending, 0, self.removed_count, pool.removed_count);
            }
            var slot: u32 = 0;
            while (slot < slot_count) : (slot += 1) {
                const generation = pool.generations[slot];
                if (generation != self.generations[slot]) {
                    return problemAt(.generation, slot, self.generations[slot], generation);
                }
                const state = pool.states[slot];
                if (state != self.states[slot]) {
                    const expected = @backingInt(self.states[slot]);
                    return problemAt(.slot_state, slot, expected, @backingInt(state));
                }
            }
            for (pool.free[0..self.free_count], self.free[0..self.free_count], 0..) |a, e, i| {
                if (a != e) return problemAt(.free_order, @intCast(i), e, a);
            }
            return null;
        }

        /// Live values match the model. A slot freed at least once holds zeroes: the
        /// removal cleared it, and nothing may write it until it is claimed again.
        fn findValueProblem(self: *const Self) ?Problem {
            const pool = self.pool.?;
            var slot: u32 = 0;
            while (slot < slot_count) : (slot += 1) {
                const bytes = pool.valueBytes(slot);
                switch (self.states[slot]) {
                    .live => {
                        const value: *const Counter = @ptrCast(@alignCast(bytes.ptr));
                        if (value.count != self.values[slot]) {
                            return problemAt(.value_count, slot, self.values[slot], value.count);
                        }
                        const letter = labelLetter(value.label);
                        if (letter != 'A' + @as(i64, self.labels[slot])) {
                            return problemAt(.value_label, slot, 'A' + self.labels[slot], letter);
                        }
                    },
                    .free => if (self.generations[slot] > 0) {
                        const dirty = std.mem.indexOfNone(u8, bytes, &.{0});
                        if (dirty) |offset| {
                            return problemAt(.storage_not_cleared, slot, 0, bytes[offset]);
                        }
                    },
                    .removed => unreachable,
                }
            }
            return null;
        }

        /// Each `Card` in the slab belongs to exactly one expected key and holds that
        /// key's taps; released slots hold zeroes.
        fn findCardProblem(self: *const Self) ?Problem {
            const slab = self.slab.?;
            const type_id = internals.handler.typeId(Card);
            const free = card_count_max - self.card_count;
            if (slab.free_count != free) return problemAt(.free_count, 0, free, slab.free_count);
            for (slab.meta, 0..) |*meta, slot_index| {
                const slot: u32 = @intCast(slot_index);
                const expected = &self.cards[slot];
                const generation = slab.generations[slot];
                if (generation != expected.generation) {
                    return problemAt(.card_generation, slot, expected.generation, generation);
                }
                const live = expected.touched_frame != 0;
                if (meta.in_use != live) {
                    const actual = @intFromBool(meta.in_use);
                    return problemAt(.card_count, slot, @intFromBool(live), actual);
                }
                const bytes = slab.slotBytes(slot);
                if (!meta.in_use) {
                    if (slab.generations[slot] == 0) continue;
                    const dirty = std.mem.indexOfNone(u8, bytes, &.{0}) orelse continue;
                    return problemAt(.card_storage_not_cleared, slot, 0, bytes[dirty]);
                }
                assert(meta.type_id == type_id);
                if (meta.touched_frame != expected.touched_frame) {
                    return problemAt(
                        .card_touched,
                        slot,
                        @intCast(expected.touched_frame),
                        @intCast(meta.touched_frame),
                    );
                }
                const card: *const Card = @ptrCast(bytes.ptr);
                const owner = expected.key_index + 1;
                if (card.owner != owner) {
                    return problemAt(.card_owner, slot, @bitCast(owner), @bitCast(card.owner));
                }
                const taps = expected.taps;
                if (card.taps != taps) return problemAt(.card_taps, slot, taps, card.taps);
            }
            return null;
        }
    };
}

// Predict identity independently of the key the fixture passed to the builder.
fn cardKey(handle: Handle) u64 {
    assert(handle.slot < RetainedApp.limits.entities.count_per_type_max);
    return (@as(u64, handle.generation) << 32) | handle.slot;
}

fn problemAt(kind: Problem.Kind, slot: u32, expected: i64, actual: i64) Problem {
    return .{ .kind = kind, .slot = slot, .expected = expected, .actual = actual };
}

/// The letter of a "Counter X" label, or -1 for any other text.
fn labelLetter(label: []const u8) i64 {
    if (label.len != label_prefix.len + 1) return -1;
    if (!std.mem.startsWith(u8, label, label_prefix)) return -1;
    return label[label_prefix.len];
}

fn buttonName(frame: *const records.Frame, record: *const records.HitRecord) []const u8 {
    assert(record.on_click != records.index_none);
    const node = vopr_frame.findA11y(frame, record.id) orelse std.debug.panic(
        "vopr counters model: frame {d}: a clickable record has no accessibility node",
        .{frame.frame_number},
    );
    assert(node.role == .button);
    return frame.text(node.name) orelse "";
}

/// Which card a per-card button belongs to: buttons are emitted in render order, so the
/// n-th button with this name sits on the n-th card.
fn cardRank(frame: *const records.Frame, index: u32, name: []const u8) u32 {
    assert(index < frame.hit_count);
    var rank: u32 = 0;
    for (frame.hits[0..index]) |*record| {
        if (record.on_click == records.index_none) continue;
        if (std.mem.eql(u8, buttonName(frame, record), name)) rank += 1;
    }
    assert(rank < counter_count_max);
    return rank;
}

/// The frame's handler targets the entity the model says the card showed, so the model
/// predicts from the display, not from the handler it then checks.
fn checkTarget(
    frame: *const records.Frame,
    record: *const records.HitRecord,
    expected: internals.handler.Target,
) void {
    const target = (frame.handlerAt(record.on_click) orelse unreachable).target;
    const same = target.type_id == expected.type_id and target.slot == expected.slot and
        target.generation == expected.generation;
    if (same) return;
    std.debug.panic("vopr counters model: frame {d} binds a card button to slot {d} " ++
        "generation {d}; the card showed slot {d} generation {d}", .{
        frame.frame_number, target.slot, target.generation, expected.slot, expected.generation,
    });
}

const testing = std.testing;
const swarm_bytes: [64]u8 = @splat(0);

fn buttonCenter(frame: *const records.Frame, name: []const u8, nth: u32) vopr_events.Point {
    var seen: u32 = 0;
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role != .button) continue;
        if (!std.mem.eql(u8, frame.text(node.name) orelse "", name)) continue;
        if (seen == nth) {
            const bounds = node.bounds;
            return .{ .x = bounds.x + bounds.width / 2, .y = bounds.y + bounds.height / 2 };
        }
        seen += 1;
    }
    std.debug.panic("no button \"{s}\" #{d} in frame {d}", .{ name, nth, frame.frame_number });
}

fn clickButton(v: anytype, name: []const u8, nth: u32) void {
    const point = buttonCenter(v.driver.app.window.rendered(), name, nth);
    v.perform(.{ .pointer = .{
        .kind = .click,
        .button = .left,
        .x = point.x,
        .y = point.y,
        .click_count = 1,
        .releases_held = false,
    } });
}

fn counterValue(app: anytype, handle: Handle) *Counter {
    const bytes = app.entity_pools[0].valueBytes(handle.slot);
    return @ptrCast(@alignCast(bytes.ptr));
}

// Goal: a press from a frame built before a counter's removal skips that expired target,
// by pointer and by keyboard, and never writes the replacement in its slot, while presses
// on the replacement still land. Method: remove the last card and add a counter while the
// next frame is still in flight, so the rendered frame shows the removed card over a
// recycled slot. Click its `+`, press Return on it, then use the replacement's own `+`.
// Last, deliver the old handler as a runtime that ignored generations would, and require
// the model's value check, not a crash, to name the replacement's slot.
test "a stale press skips the expired target and never writes the replacement" {
    const V = vopr.Vopr(App, DynamicCountersModel);
    const v = try testing.allocator.create(V);
    defer testing.allocator.destroy(v);
    var smith: std.testing.Smith = .{ .in = &swarm_bytes };
    try v.initInPlace(testing.allocator, testing.io, &smith);
    defer v.deinit();
    const app = &v.driver.app;
    for (0..3) |_| {
        clickButton(v, add_label, 0);
        v.quiesce();
    }
    const old = app.state.counters[2];
    const stale_frame = app.window.rendered();
    const plus = buttonCenter(stale_frame, "+", 2);
    const plus_index = vopr_frame.hitIndex(stale_frame, plus.x, plus.y).?;
    const old_handler = stale_frame.handlerAt(stale_frame.hits[plus_index].on_click).?;
    try testing.expectEqual(old.slot, old_handler.target.slot);

    clickButton(v, remove_label, 0);
    v.perform(.tick_main);
    try testing.expect(app.window.frame_in_flight.load(.acquire));
    clickButton(v, add_label, 0);
    v.perform(.tick_main);
    const replacement = app.state.counters[2];
    try testing.expectEqual(old.slot, replacement.slot);
    try testing.expectEqual(old.generation + 1, replacement.generation);
    try testing.expectEqual(stale_frame, app.window.rendered());

    const runs = app.window.handler_run_count;
    clickButton(v, "+", 2);
    v.perform(.tick_main);
    v.perform(.{ .key = .{ .key = .@"return", .modifiers = .{} } });
    v.perform(.tick_main);
    try testing.expectEqual(@as(i32, 0), counterValue(app, replacement).count);
    try testing.expectEqual(@as(u32, 2), v.model.stats().presses_stale_reused);
    try testing.expectEqual(runs, app.window.handler_run_count);
    // A different card on that same frame still owns its slot.
    clickButton(v, "+", 0);
    v.perform(.tick_main);
    try testing.expectEqual(1, counterValue(app, app.state.counters[0]).count);
    try testing.expectEqual(runs + 1, app.window.handler_run_count);
    v.quiesce();

    clickButton(v, "+", 2);
    v.perform(.tick_main);
    v.perform(.{ .key = .{ .key = .@"return", .modifiers = .{} } });
    v.quiesce();
    try testing.expectEqual(@as(i32, 2), counterValue(app, replacement).count);
    try testing.expectEqual(@as(?Problem, null), v.model.findProblem(&app.state));

    var target = old_handler.target;
    target.generation = replacement.generation;
    var effects = internals.handler.Effects.init(null, .root);
    effects.store = &app.store;
    old_handler.invoke(@ptrCast(&app.store), target, old_handler.arg, &effects);
    const expected: ?Problem = problemAt(.value_count, replacement.slot, 2, 3);
    try testing.expectEqual(expected, v.model.findProblem(&app.state));
    counterValue(app, replacement).count -= 1;
}

// Stop between handlers and cleanup to observe the pending count that a full tick hides.
test "pending removals keep their slots until the drain ends" {
    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);

    try app.initHeadless(testing.allocator, testing.io, .{ .scale_factor = 1 });
    defer app.deinitHeadless();

    var model: DynamicCountersModel = undefined;
    model.init();
    model.attach(&app.window);
    var effects = gooey.Effects.init(null, .root);
    effects.store = &app.store;
    for (0..counter_count_max + 1) |_| {
        app.state.addCounter(&effects);
        model.add();
    }
    try testing.expectEqual(1, model.stats().adds_refused);
    const pairs_max = @divFloor(drain_activations_max, 2);
    var pair: u32 = 0;
    while (pair < pairs_max) : (pair += 1) {
        const old = app.state.counters[counter_count_max - 1];
        app.state.removeCounter(&effects);
        model.remove();
        try testing.expectEqual(pair + 1, model.removed_count);
        try testing.expectEqual(null, model.findPoolProblem());
        app.state.addCounter(&effects);
        model.add();
        try testing.expect(old.slot != app.state.counters[counter_count_max - 1].slot);
        try testing.expectEqual(null, model.findPoolProblem());
    }
    try testing.expectEqual(pairs_max, app.entity_pools[0].removed_count);
    app.store.freeRemoved();
    model.reclaim();
    try testing.expectEqual(null, model.findProblem(&app.state));
}

fn cardCount(app: anytype) u32 {
    const slab = &app.window.retained.slabs[comptime internals.retained.classOf(Card)];
    var count: u32 = 0;
    for (slab.meta) |*meta| {
        if (meta.in_use and meta.type_id == internals.handler.typeId(Card)) count += 1;
    }
    return count;
}

// Goal: a removed card's retained state lasts exactly the sweep delay, its storage is
// cleared, and the counter that recycles its entity slot starts with fresh state. Method:
// dirty the last slot, try one over before and during removal, then advance one build at
// a time through the sweep. Refill both pools' released slots and inject the old tap count.
test "retained card state is released after the sweep delay and starts fresh on reuse" {
    const V = vopr.Vopr(RetainedApp, RetainedCountersModel);

    const v = try testing.allocator.create(V);
    defer testing.allocator.destroy(v);

    var smith: std.testing.Smith = .{ .in = &swarm_bytes };
    try v.initInPlace(testing.allocator, testing.io, &smith);
    defer v.deinit();

    const app = &v.driver.app;
    const window = &app.window;
    const capacity = RetainedApp.limits.entities.count_per_type_max;
    const last = capacity - 1;
    for (0..capacity) |_| {
        clickButton(v, add_label, 0);
        v.quiesce();
    }
    try testing.expectEqual(0, app.entity_pools[0].free_count);
    const removed = app.state.counters.live()[last];
    clickButton(v, add_label, 0);
    clickButton(v, "+", last);
    clickButton(v, "Tap", last);
    v.quiesce();
    try testing.expectEqual(1, app.state.refusals);
    try testing.expectEqual(1, counterValue(app, removed).count);
    try testing.expectEqual(1, v.model.stats().taps);

    const touched = window.rendered().frame_number;
    clickButton(v, remove_label, 0);
    clickButton(v, add_label, 0);
    var offset: u32 = 1;
    while (offset <= sweep_delay_frames + 1) : (offset += 1) {
        window.render_requested = true;
        v.perform(.tick_main);
        v.perform(.present);
        try testing.expectEqual(touched + offset, window.built().frame_number);
        const expected: u32 = if (offset > sweep_delay_frames) capacity - 1 else capacity;
        try testing.expectEqual(expected, cardCount(app));
    }
    try testing.expectEqual(2, app.state.refusals);
    try testing.expectEqual(1, v.model.stats().pending_refusals);
    try testing.expectEqual(1, app.entity_pools[0].free_count);
    try testing.expectEqual(1, v.model.stats().cards_released);

    clickButton(v, add_label, 0);
    v.quiesce();
    const reused = app.state.counters.live()[last];
    try testing.expectEqual(removed.slot, reused.slot);
    try testing.expectEqual(removed.generation + 1, reused.generation);
    try testing.expectEqual(0, counterValue(app, reused).count);
    try testing.expectEqual(1, v.model.stats().pool_refills);
    try testing.expectEqual(capacity, cardCount(app));
    try testing.expectEqual(1, v.model.stats().cards_reused);
    try testing.expectEqual(@as(?Problem, null), v.model.findProblem(&app.state));

    const slot = v.model.findCard(cardKey(reused)).?;
    const card: *Card = @ptrCast(v.model.slab.?.slotBytes(slot).ptr);
    card.taps = 1;
    defer card.taps = 0;
    const leak: ?Problem = problemAt(.card_taps, slot, 0, 1);
    try testing.expectEqual(leak, v.model.findProblem(&app.state));
}

// Goal: keep the seeds that first pressed a removed card's button on a stale frame, by
// pointer and keyboard, which crashed the app before handlers skipped expired targets,
// plus the soak seed whose queued remove+add burst exhausted a 16-slot pool in one drain.
// Method: replay each as the CLI does and require the critical transitions: stale presses,
// adds into a reused slot, reclaimed slots and, for the fixture, released cards.
test "seeds that pressed a removed card on a stale frame replay with every transition" {
    for ([_]u64{ 12, 14248939516777183585 }) |seed| {
        const counters = try vopr.runSeed(
            .dynamic_counters,
            testing.allocator,
            testing.io,
            seed,
            false,
        );
        try testing.expect(counters.stats.presses_stale > 0);
        try testing.expect(counters.stats.adds_reused > 0);
        try testing.expect(counters.stats.reclaims > 0);
    }
    var stale_reused: u32 = 0;
    for ([_]u64{ 5, 7 }) |seed| {
        const result = try vopr.runSeed(
            .retained_counters,
            testing.allocator,
            testing.io,
            seed,
            false,
        );
        try testing.expect(result.stats.presses_stale > 0);
        try testing.expect(result.stats.adds_reused > 0);
        try testing.expect(result.stats.cards_released > 0);
        try testing.expect(result.stats.taps > 0);
        stale_reused += result.stats.presses_stale_reused;
    }
    try testing.expect(stale_reused > 0);
}

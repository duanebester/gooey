//! Fixed CLI replays. Check model transitions after quiescence, never generated inputs.
const std = @import("std");
const Workload = @import("vopr_workload.zig").Workload;

pub fn seed(workload: Workload) u64 {
    return switch (workload) {
        .virtual_list => 284,
        .nested_overlay => 6,
        .text_area => 26,
        .jobs => 2,
        .dynamic_counters => 12,
        .retained_counters => 7,
        else => 1,
    };
}

const scoped_mounts_minimum = .{
    .remounts = 10,
    .foreign_reuses = 10,
    .swaps = 10,
    .trims = 10,
    .replacements = 10,
    .edits_a = 10,
    .edits_b = 10,
    .fills = 10,
    .full_refusals = 10,
    .inserts_inside = 10,
    .moves_left = 10,
    .erases = 10,
    .erases_inside = 10,
    .counter_resets = 10,
};

const nested_overlay_minimum = .{
    .menu_opens = 10,
    .dialog_opens = 1,
    .two_layer_frames = 5,
    .blocked_activations = 1,
    .focus_returned = 1,
    .closes_from_inside = 1,
    .dialog_input_drains = 100,
};

const text_area_minimum = .{
    .vertical_moves = 1,
    .multiline_pastes = 1,
    .commits_on_blur = 1,
    .unicode_inputs = 100,
    .ime_updates = 20,
    .ime_commits = 20,
    .ime_cancels = 3,
    .repeats = 3,
    .held_losses = 5,
    .mac_shortcuts = 5,
    .capture_releases = 10,
};

const chat_minimum = .{
    .restored = 10,
    .blocked_returns = 10,
    .kept = 10,
    .discarded = 10,
    .backdrops = 10,
    .sent = 30,
    .busy_refusals = 1,
    .full_refusals = 1,
    .partial_updates = 10,
    .switched_streams = 5,
    .away_completions = 5,
    .anchored_updates = 5,
    .anchored_completions = 1,
    .idle = 30,
    .loading_views = 1,
    .partial_views = 1,
    .completed_views = 1,
    .other_station_views = 1,
};

const components_minimum = .{
    .theme_switches = 10,
    .size_switches = 10,
    .presses = 10,
    .disabled_presses = 1,
    .mid_press_disables = 5,
    .focus_removals = 5,
    .typeaheads = 10,
    .combobox_filters = 10,
    .option_reorders = 10,
    .tab_switches = 10,
    .dialogs_confirmed = 5,
    .dialogs_cancelled = 5,
    .toasts_full = 5,
    .toast_refusals = 5,
    .toast_expiries = 5,
    .contrast_checks = 1000,
};

const scroll_axes_minimum = .{
    .touch_cancels = 10,
    .recoveries = 10,
    .horizontal = 10,
    .vertical = 10,
    .diagonal = 10,
    .left_clamps = 10,
    .right_clamps = 10,
};

const jobs_minimum = .{
    .results_delivered = 10,
    .results_dropped = 1,
    .cancels_interrupting = 1,
    .cancels_stale_reused = 1,
    .posts_refused = 1,
    .results_ascending = 1,
    .results_descending = 1,
    .ends_ascending = 1,
    .ends_descending = 1,
    .input_before_result = 1,
    .input_after_result = 1,
    .cross_job_cancels = 1,
};

// One comparison per named counter after each 12,000-step replay. No frame work or storage.
pub fn check(comptime workload: Workload, replay_seed: u64, stats: anytype) !void {
    const minimum = comptime switch (workload) {
        .scroll_axes => scroll_axes_minimum,
        .mixed_pointer => .{
            .touch_cancels = 10,
            .recoveries = 10,
            .mouse_preserved = 10,
            .mouse_completed = 10,
        },
        .animation => .{
            .before = 100,
            .exact = 100,
            .after = 100,
            .repeated = 100,
            .deferred = 100,
        },
        .todo => .{ .toggles = 1, .deletes = 1 },
        .scoped_mounts => scoped_mounts_minimum,
        .chat => chat_minimum,
        .components => components_minimum,
        .drag_drop => .{ .drags_completed = 10, .drags_cancelled = 10, .clicks = 10 },
        .virtual_list => .{ .tops = 1, .bottoms = 1, .jumps = 1, .frames_covered = 10 },
        .splitter => .{ .drags_moved = 10, .cancels = 10, .presses_during_capture = 1 },
        .actions => .{ .save_outside = 1, .field_history = 1 },
        .nested_overlay => nested_overlay_minimum,
        .nested_overlay_a11y => .{
            .accessible_opens = 1,
            .accessible_closes = 1,
            .background_presses = 1,
            .background_focuses = 1,
        },
        .text_area => text_area_minimum,
        .text_edit_races => .{
            .accepted = 10,
            .stale = 10,
            .unfocused = 1,
            .swept = 1,
            .reused = 1,
            .split_start = 1,
            .split_end = 1,
            .past_end = 1,
            .selections = 1,
            .deletions = 1,
            .composing = 1,
            .in_flight = 1,
        },
        .text_area_native => .{
            .native_edits = 1,
            .stale_edits = 1,
            .native_commands = 1,
            .composing_commands = 1,
            .pending_queries = 1,
        },
        .images => .{ .landed = 1, .failed = 1, .landed_offscreen = 1, .scale_clears = 1 },
        .file_dialog => .{ .selected_many = 1, .cancelled = 1, .failed = 1, .refused_full = 1 },
        .jobs => jobs_minimum,
        .jobs_main_thread => .{
            .results_delivered = 10,
            .cancelled = 1,
            .runs_deferred = 1,
            .runs_batched = 1,
        },
        .runtime_tree => .{ .clicks = 10, .full_depth_frames = 1 },
        .openui_stream => .{
            .partial_frames = 10,
            .complete_frames = 1,
            .presses_stale = 1,
            .resets = 1,
            .documents = 2,
            .ordered_plans = 1,
        },
        .dynamic_counters => .{
            .adds_reused = 10,
            .reclaims = 10,
            .writes = 10,
            .presses_stale = 1,
        },
        .retained_counters => .{
            .pool_fills = 10,
            .pool_refusals = 10,
            .pending_refusals = 1,
            .reclaims = 10,
            .pool_refills = 10,
            .adds_reused = 10,
            .presses_stale_reused = 1,
            .taps = 10,
            .cards_released = 10,
            .cards_reused = 10,
        },
    };
    const fields = comptime std.meta.fieldNames(@TypeOf(minimum));
    comptime std.debug.assert(fields.len > 0);
    inline for (fields) |name| {
        const required = @field(minimum, name);
        comptime std.debug.assert(required > 0);
        const observed = @field(stats.*, name);
        if (observed < required) {
            std.debug.print("coverage: {t} seed {d} {s}={d}, minimum={d}\n", .{
                workload, replay_seed, name, observed, required,
            });
            return error.InsufficientCoverage;
        }
    }
}

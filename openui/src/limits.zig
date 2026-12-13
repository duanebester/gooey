const std = @import("std");
const assert = std.debug.assert;
const ResourceLimits = @import("gooey").ResourceLimits;
const box_depth_ceiling = ResourceLimits.ceiling.build.box_depth_max;
const a11y_element_count_ceiling = ResourceLimits.ceiling.a11y.element_count_max;
const MAX_GLYPHS_PER_FRAME = ResourceLimits.ceiling.paint.glyph_count_frame_max;

/// One streamed reply. The host owns the rest of the frame, including any surrounding UI.
pub const GenUILimits = struct {
    program: Program,
    evaluate: Evaluate,
    render: Render,

    /// A 64 KiB source reply with room for the surrounding UI on ResourceLimits.standard.
    pub const chat: GenUILimits = .{
        .program = .{
            .source_bytes_max = 64 * 1024,
            .token_count_max = 16 * 1024,
            .statement_count_max = 1024,
            .node_count_max = 16 * 1024,
            .extra_count_max = 16 * 1024,
            .unresolved_count_max = 256,
        },
        .evaluate = .{
            .value_count_max = 16 * 1024,
            .string_bytes_max = 256 * 1024,
            .work_count_max = 4096,
            .stack_count_max = 4096,
            .step_count_max = 64 * 1024,
            .state_count_max = 256,
            .sort_count_max = 1024,
            .override_text_bytes_max = 1024,
            .loop_depth_max = 16,
        },
        .render = .{
            .box_depth_max = 48,
            .visit_count_max = 2048,
            .stack_count_max = 2048,
            .push_count_max = 16 * 1024,
            .text_bytes_max = 4096,
            .text_bytes_frame_max = 6144,
            .element_count_frame_max = 1024,
        },
    };

    pub const Program = struct {
        source_bytes_max: u32,
        token_count_max: u32,
        statement_count_max: u32,
        node_count_max: u32,
        extra_count_max: u32,
        unresolved_count_max: u32,

        pub const ceiling: Program = .{
            .source_bytes_max = 16 * 1024 * 1024,
            .token_count_max = 4 * 1024 * 1024,
            .statement_count_max = 64 * 1024,
            .node_count_max = 4 * 1024 * 1024,
            .extra_count_max = 4 * 1024 * 1024,
            .unresolved_count_max = 64 * 1024,
        };
    };

    pub const Evaluate = struct {
        /// Elements, object pairs, component props, and action steps across one run.
        value_count_max: u32,
        string_bytes_max: u32,
        /// Pending tasks of the post-order walk; bounds nesting depth times fan-out.
        work_count_max: u32,
        /// Operands waiting for their parent; bounds nesting depth times arity.
        stack_count_max: u32,
        /// Tasks per evaluation, and independently lists and arguments per click.
        step_count_max: u32,
        /// `$` names, declared or read.
        state_count_max: u32,
        /// Elements one `@Sort` call may sort.
        sort_count_max: u32,
        /// Bytes of one user-set string value kept across runs (`@Set`).
        override_text_bytes_max: u32,
        /// `@Each` loops open at once, counting loops in referenced statements.
        loop_depth_max: u32,

        /// The string arena can hold the overrides of every state name at the ceiling.
        pub const ceiling: Evaluate = .{
            .value_count_max = 4 * 1024 * 1024,
            .string_bytes_max = 64 * 1024 * 1024,
            .work_count_max = 1024 * 1024,
            .stack_count_max = 1024 * 1024,
            .step_count_max = 16 * 1024 * 1024,
            .state_count_max = 16 * 1024,
            .sort_count_max = 16 * 1024,
            .override_text_bytes_max = 4 * 1024,
            .loop_depth_max = 256,
        };
    };

    pub const Render = struct {
        box_depth_max: u32,
        visit_count_max: u32,
        stack_count_max: u32,
        push_count_max: u32,
        text_bytes_max: u32,
        /// Charge every use of a shared value, including accessibility label copies.
        text_bytes_frame_max: u32,
        element_count_frame_max: u32,

        /// Boxes the app keeps open around the generated tree, root included. Both
        /// the budget and the renderer's frame assert use it.
        pub const app_box_depth_reserve: u32 = 8;

        pub const ceiling: Render = .{
            .box_depth_max = box_depth_ceiling - app_box_depth_reserve,
            .visit_count_max = 1024 * 1024,
            .stack_count_max = 2048,
            .push_count_max = 4 * 1024 * 1024,
            .text_bytes_max = MAX_GLYPHS_PER_FRAME,
            .text_bytes_frame_max = MAX_GLYPHS_PER_FRAME,
            .element_count_frame_max = a11y_element_count_ceiling - app_box_depth_reserve,
        };
    };

    pub const ceiling: GenUILimits = .{
        .program = Program.ceiling,
        .evaluate = Evaluate.ceiling,
        .render = Render.ceiling,
    };

    pub fn demand(comptime self: GenUILimits) ResourceLimits.FrameDemand {
        return comptime blk: {
            for (.{ "program", "evaluate", "render" }) |stage| {
                const limits = @field(self, stage);
                const Stage = @TypeOf(limits);
                for (@typeInfo(Stage).@"struct".field_names) |name| {
                    const value = @field(limits, name);
                    const bound = @field(Stage.ceiling, name);
                    if (value == 0 or value > bound) {
                        @compileError(std.fmt.comptimePrint(
                            "OpenUI.{s}.{s} = {d}, expected 1...{d}",
                            .{ stage, name, value, bound },
                        ));
                    }
                }
            }
            @import("program.zig").validate(self.program);
            @import("evaluate.zig").validate(self.evaluate);
            @import("render.zig").validate(self.render);
            const reserve = Render.app_box_depth_reserve;
            const elements = self.render.element_count_frame_max;
            const buttons = @divFloor(elements, 2);
            if (buttons == 0) @compileError("OpenUI needs at least two elements for a button");
            break :blk .{
                .box_depth = self.render.box_depth_max + reserve,
                .elements = elements + reserve,
                .accessible_elements = elements + reserve,
                .keys = buttons,
                // Every keyed button emits a hit record, even without a click handler.
                .hit_records = buttons,
                .handlers = buttons,
                .text_bytes = self.render.text_bytes_frame_max,
                .glyphs = self.render.text_bytes_frame_max,
            };
        };
    }

    comptime {
        assert(Program.ceiling.node_count_max < 1 << 31);
        assert(Render.ceiling.box_depth_max + Render.app_box_depth_reserve == box_depth_ceiling);
    }
};

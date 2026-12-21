const std = @import("std");
const ios_build = @import("build/ios.zig");

pub const LinuxBackend = enum {
    wayland_vulkan,
    wayland_cpu,
    fbdev,
    eve,
};

pub const TextBackend = enum {
    platform,
    synthetic,
};

pub const WindowsRenderer = enum {
    vulkan,
    dx11,
};

pub const FrameTrace = enum {
    off,
    passive,
    redraw,
    scroll,
    typing,
};

const FrameTraceChoice = struct {
    scenario: FrameTrace,
    seconds: u32,
};

const ExampleDefinition = struct {
    name: []const u8,
    source: []const u8,
};

/// The examples `zig build` builds on macOS; `zig build ios-sim -Dexample=<name>` takes
/// any of these names too, since iOS runs the same app code.
const apple_examples = [_]ExampleDefinition{
    .{ .name = "animation", .source = "src/examples/animation.zig" },
    .{ .name = "counter", .source = "src/examples/counter.zig" },
    .{ .name = "todo", .source = "src/examples/todo.zig" },
    .{ .name = "core-file-dialog", .source = "src/examples/core_file_dialog.zig" },
    .{ .name = "layout", .source = "src/examples/layout.zig" },
    .{ .name = "nested-overlay", .source = "src/examples/nested_overlay.zig" },
    .{ .name = "dynamic-counters", .source = "src/examples/dynamic_counters.zig" },
    .{ .name = "actions", .source = "src/examples/actions.zig" },
    .{ .name = "images", .source = "src/examples/images.zig" },
    .{ .name = "virtual-list", .source = "src/examples/virtual_list_example.zig" },
    .{ .name = "data-table", .source = "src/examples/data_table_example.zig" },
    .{ .name = "accessible-form", .source = "src/examples/accessible_form.zig" },
    .{ .name = "components", .source = "src/examples/components.zig" },
    .{ .name = "title-bar", .source = "src/examples/title_bar.zig" },
    .{ .name = "lucide-demo", .source = "src/examples/lucide_demo.zig" },
    .{ .name = "code-editor", .source = "src/examples/code_editor.zig" },
    .{ .name = "dashboard", .source = "src/examples/dashboard.zig" },
    .{ .name = "canvas-zoom", .source = "src/examples/canvas_zoom.zig" },
    .{ .name = "splitter", .source = "src/examples/splitter.zig" },
    .{ .name = "text-area", .source = "src/examples/text_area.zig" },
    .{ .name = "context-menu", .source = "src/examples/context_menu.zig" },
    .{ .name = "drag-drop", .source = "src/examples/drag_drop.zig" },
    .{ .name = "background", .source = "src/examples/background.zig" },
    .{ .name = "logo", .source = "src/examples/logo.zig" },
    .{ .name = "layout-gallery", .source = "src/examples/layout_gallery.zig" },
    .{ .name = "grid-layout", .source = "src/examples/grid_layout.zig" },
    .{ .name = "text-truncation", .source = "src/examples/text_truncation.zig" },
    .{ .name = "rich-text", .source = "src/examples/rich_text.zig" },
    .{ .name = "shaders", .source = "src/examples/shaders.zig" },
    .{ .name = "shader-button-hover", .source = "src/examples/shader_button_hover.zig" },
    .{ .name = "video-player", .source = "src/examples/video_player.zig" },
    .{ .name = "openui-demo", .source = "src/examples/openui_demo.zig" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const frame_trace = FrameTraceChoice{
        .scenario = b.option(
            FrameTrace,
            "frame-trace",
            "Record per-frame phase times to frame-trace.csv: off (default), passive, " ++
                "redraw, scroll, or typing",
        ) orelse .off,
        .seconds = b.option(
            u32,
            "frame-trace-seconds",
            "Seconds a frame trace runs before it writes its file and quits (default 30)",
        ) orelse 30,
    };

    const bench_json_dir = b.option([]const u8, "bench-json-dir", "Directory to write benchmark JSON results");

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/json_writer.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("bench_options", benchOptionsModule(b, .{ .fixed_iterations = false }));

    const bench_threshold = b.option(f64, "bench-threshold", "Regression threshold percent for bench-compare (default: 15)");

    const compare_exe = b.addExecutable(.{
        .name = "bench-compare",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench/compare.zig"),
            .target = target,
            .optimize = .fast,
        }),
    });

    const compare_step = b.step("bench-compare", "Compare two benchmark JSON files for regressions");
    const compare_run = b.addRunArtifact(compare_exe);
    if (bench_threshold) |threshold| {
        var threshold_buf: [32]u8 = undefined;
        const threshold_str = std.fmt.bufPrint(&threshold_buf, "{d:.1}", .{threshold}) catch "15.0";
        compare_run.addArgs(&.{ "--threshold", threshold_str });
    }
    compare_run.addPassthruArgs();
    compare_step.dependOn(&compare_run.step);

    const trace_report_exe = b.addExecutable(.{
        .name = "frame-trace-report",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/frame_trace_report.zig"),
            .target = target,
            .optimize = .fast,
        }),
    });
    const trace_report_run = b.addRunArtifact(trace_report_exe);
    trace_report_run.addPassthruArgs();
    b.step(
        "frame-trace-report",
        "Summarize -Dframe-trace files: zig build frame-trace-report -- frame-trace.csv",
    ).dependOn(&trace_report_run.step);
    const trace_report_tests = b.addTest(.{ .root_module = trace_report_exe.root_module });
    const run_trace_report_tests = b.addRunArtifact(trace_report_tests);

    const compare_tests = b.addTest(.{
        .root_module = compare_exe.root_module,
    });
    const run_compare_tests = b.addRunArtifact(compare_tests);

    const bench_tests = b.addTest(.{
        .root_module = bench_mod,
    });
    const run_bench_tests = b.addRunArtifact(bench_tests);

    const is_native_macos = target.result.os.tag == .macos;
    const is_native_linux = target.result.os.tag == .linux;
    const is_native_windows = target.result.os.tag == .windows;

    if (is_native_windows) addWindowsBuilds(b, target, optimize, frame_trace);
    if (is_native_macos) {
        ios_build.addSteps(b, optimize, &apple_examples, gooeyBuildOptionsModule(b, .{}));
    }

    if (is_native_macos) {
        const objc_mod = b.addModule("objc", .{
            .root_source_file = b.path("src/platform/macos/objc/main.zig"),
            .target = target,
            .optimize = optimize,
        });
        objc_mod.linkSystemLibrary("objc", .{});
        objc_mod.linkFramework("Foundation", .{});

        const mod = b.addModule("gooey", .{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        mod.addImport("objc", objc_mod);
        mod.addImport("gooey_build_options", gooeyBuildOptionsModule(b, .{
            .frame_trace = frame_trace.scenario,
            .frame_trace_seconds = frame_trace.seconds,
        }));
        linkMacosFrameworks(mod);

        const bench_gooey_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .fast,
        });
        bench_gooey_mod.addImport("objc", objc_mod);
        bench_gooey_mod.addImport("gooey_build_options", gooeyBuildOptionsModule(b, .{}));
        linkMacosFrameworks(bench_gooey_mod);

        const components_mod = b.addModule("gooey-components", .{
            .root_source_file = b.path("components/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        components_mod.addImport("gooey", mod);

        const charts_mod = b.addModule("gooey-charts", .{
            .root_source_file = b.path("charts/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        charts_mod.addImport("gooey", mod);

        const openui_mod = b.addModule("gooey-openui", .{
            .root_source_file = b.path("openui/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        openui_mod.addImport("gooey", mod);

        _ = addChat(b, target, optimize, mod, components_mod, openui_mod);
        var todo_exe: ?*std.Build.Step.Compile = null;
        for (apple_examples) |example| {
            const example_exe = addNativeExample(
                b,
                mod,
                components_mod,
                charts_mod,
                objc_mod,
                target,
                optimize,
                example.name,
                example.source,
            );
            if (std.mem.eql(u8, example.name, "todo")) todo_exe = example_exe;
            if (std.mem.eql(u8, example.name, "openui-demo")) {
                example_exe.root_module.addImport("gooey-openui", openui_mod);
            }
        }
        const exe = todo_exe.?;
        // CI builds only this example in release modes, where optimizing every example
        // costs about ten minutes per mode.
        const todo_step = b.step("todo", "Build the todo example");
        todo_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

        const run_step = b.step("run", "Run the todo example");
        const run_cmd = b.addRunArtifact(exe);
        run_cmd.addPassthruArgs();
        run_cmd.step.dependOn(b.getInstallStep());
        run_step.dependOn(&run_cmd.step);

        const mod_tests = b.addTest(.{
            .root_module = mod,
        });
        const run_mod_tests = b.addRunArtifact(mod_tests);

        const components_tests = b.addTest(.{
            .root_module = components_mod,
        });
        const run_components_tests = b.addRunArtifact(components_tests);

        const watcher_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tools/watcher.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const run_watcher_tests = b.addRunArtifact(watcher_tests);

        const exe_tests = b.addTest(.{
            .root_module = exe.root_module,
        });
        const run_exe_tests = b.addRunArtifact(exe_tests);

        const charts_tests = b.addTest(.{
            .root_module = charts_mod,
        });
        const run_charts_tests = b.addRunArtifact(charts_tests);

        const openui_tests = b.addTest(.{ .root_module = openui_mod });
        const run_openui_tests = b.addRunArtifact(openui_tests);
        // The conformance runner reads openui/fixtures relative to the repository root.
        run_openui_tests.setCwd(b.path("."));

        const objc_tests = b.addTest(.{ .root_module = objc_mod });
        const run_objc_tests = b.addRunArtifact(objc_tests);

        const test_step = b.step("test", "Run tests");
        test_step.dependOn(&run_mod_tests.step);
        test_step.dependOn(&run_components_tests.step);
        test_step.dependOn(&run_watcher_tests.step);
        test_step.dependOn(&run_exe_tests.step);
        addGoldens(b, target, optimize, .{ .objc = objc_mod }, test_step);
        test_step.dependOn(&run_charts_tests.step);
        test_step.dependOn(&run_openui_tests.step);
        add_budget_check(b, mod, openui_mod, test_step);
        test_step.dependOn(&run_objc_tests.step);
        test_step.dependOn(&run_compare_tests.step);
        test_step.dependOn(&run_bench_tests.step);
        test_step.dependOn(&run_trace_report_tests.step);

        addFuzz(b, mod, target, optimize, test_step);

        const bench_exe = b.addExecutable(.{
            .name = "layout-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/layout/benchmarks.zig"),
                .target = target,
                .optimize = .fast,
                .imports = &.{
                    .{ .name = "gooey", .module = bench_gooey_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });

        const bench_step = b.step("bench", "Run layout engine benchmarks");
        const bench_run = b.addRunArtifact(bench_exe);
        if (bench_json_dir) |dir| {
            bench_run.addArgs(&.{ "--json-dir", dir });
        }
        bench_step.dependOn(&bench_run.step);

        const core_bench_exe = b.addExecutable(.{
            .name = "core-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/core/benchmarks.zig"),
                .target = target,
                .optimize = .fast,
                .imports = &.{
                    .{ .name = "gooey", .module = bench_gooey_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });

        const core_bench_step = b.step("bench-core", "Run core module benchmarks");
        const core_bench_run = b.addRunArtifact(core_bench_exe);
        if (bench_json_dir) |dir| {
            core_bench_run.addArgs(&.{ "--json-dir", dir });
        }
        core_bench_step.dependOn(&core_bench_run.step);

        const core_bench_tests = b.addTest(.{
            .root_module = core_bench_exe.root_module,
        });
        const run_core_bench_tests = b.addRunArtifact(core_bench_tests);
        test_step.dependOn(&run_core_bench_tests.step);

        const text_bench_exe = b.addExecutable(.{
            .name = "text-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/text/benchmarks.zig"),
                .target = target,
                .optimize = .fast,
                .imports = &.{
                    .{ .name = "gooey", .module = bench_gooey_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });

        const text_bench_step = b.step("bench-text", "Run text module benchmarks");
        const text_bench_run = b.addRunArtifact(text_bench_exe);
        if (bench_json_dir) |dir| {
            text_bench_run.addArgs(&.{ "--json-dir", dir });
        }
        text_bench_step.dependOn(&text_bench_run.step);

        _ = addFailFastChecks(b, mod, components_mod, charts_mod, target, optimize, test_step);
        addImportBan(b, test_step);

        const accessibility_bench_exe = b.addExecutable(.{
            .name = "accessibility-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/accessibility/benchmarks.zig"),
                .target = target,
                .optimize = .fast,
                .imports = &.{
                    .{ .name = "gooey", .module = bench_gooey_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });

        const accessibility_bench_step = b.step("bench-accessibility", "Run accessibility module benchmarks");
        const accessibility_bench_run = b.addRunArtifact(accessibility_bench_exe);
        if (bench_json_dir) |dir| {
            accessibility_bench_run.addArgs(&.{ "--json-dir", dir });
        }
        accessibility_bench_step.dependOn(&accessibility_bench_run.step);

        const accessibility_bench_tests = b.addTest(.{
            .root_module = accessibility_bench_exe.root_module,
        });
        const run_accessibility_bench_tests = b.addRunArtifact(accessibility_bench_tests);
        test_step.dependOn(&run_accessibility_bench_tests.step);

        const bench_all_step = b.step("bench-all", "Run all benchmark suites");
        bench_all_step.dependOn(&bench_run.step);
        bench_all_step.dependOn(&core_bench_run.step);
        bench_all_step.dependOn(&text_bench_run.step);
        bench_all_step.dependOn(&accessibility_bench_run.step);
        addOpenUIBench(b, .{
            .target = target,
            .gooey = bench_gooey_mod,
            .bench = bench_mod,
            .all = bench_all_step,
            .json_dir = bench_json_dir,
            .linux_backend = null,
        });

        const watcher_exe = b.addExecutable(.{
            .name = "gooey-hot",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tools/watcher.zig"),
                .target = target,
                .optimize = .debug,
            }),
        });

        b.installArtifact(watcher_exe);

        const hot_step = b.step("hot", "Run with hot reload");

        const watcher_cmd = b.addRunArtifact(watcher_exe);
        watcher_cmd.addArg("src");
        watcher_cmd.addArg("components/src");
        watcher_cmd.addArg("--");

        watcher_cmd.addArg("zig");
        watcher_cmd.addArg("build");
        watcher_cmd.addPassthruArgs();

        hot_step.dependOn(&watcher_cmd.step);
    }

    if (is_native_linux) {
        const linux_backend = b.option(
            LinuxBackend,
            "linux-backend",
            "Linux display/renderer: wayland_vulkan (default), wayland_cpu, fbdev, or eve",
        ) orelse .wayland_vulkan;
        const eve_options = EveOptions{
            .device = b.option(
                []const u8,
                "eve-device",
                "EVE backend: spidev node of the display controller (default /dev/spidev1.0)",
            ) orelse EveOptions.default.device,
            .spi_hz = b.option(
                u32,
                "eve-spi-hz",
                "EVE backend: SPI clock in Hz, 1000000 to 30000000 (default 10000000)",
            ) orelse EveOptions.default.spi_hz,
        };
        if (eve_options.spi_hz < 1_000_000 or eve_options.spi_hz > 30_000_000) {
            std.debug.panic(
                "-Deve-spi-hz must be 1000000 to 30000000, not {d}",
                .{eve_options.spi_hz},
            );
        }
        const gpu_timing = b.option(
            bool,
            "gpu-timing",
            "Vulkan backend: log the render pass's GPU time every 120 frames (default false)",
        ) orelse false;
        const gooey_options_mod = gooeyBuildOptionsModule(b, .{
            .linux_backend = linux_backend,
            .frame_trace = frame_trace.scenario,
            .frame_trace_seconds = frame_trace.seconds,
            .gpu_timing = gpu_timing,
            .eve = eve_options,
        });
        const untraced_options_mod = gooeyBuildOptionsModule(b, .{
            .linux_backend = linux_backend,
            .eve = eve_options,
        });

        const skip_shader_compile = b.option(
            bool,
            "skip-shader-compile",
            "Skip shader compilation (use pre-compiled .spv files)",
        ) orelse (linux_backend != .wayland_vulkan);

        const compile_shaders_step = b.step("compile-shaders", "Compile GLSL shaders to SPIR-V (requires glslc)");

        if (!skip_shader_compile) {
            const shader_dir = "src/platform/linux/shaders";
            const shaders = [_]struct { source: []const u8, output: []const u8, stage: []const u8 }{
                .{ .source = "unified.vert", .output = "unified.vert.spv", .stage = "vertex" },
                .{ .source = "unified.frag", .output = "unified.frag.spv", .stage = "fragment" },
                .{ .source = "text.vert", .output = "text.vert.spv", .stage = "vertex" },
                .{ .source = "text.frag", .output = "text.frag.spv", .stage = "fragment" },
                .{ .source = "svg.vert", .output = "svg.vert.spv", .stage = "vertex" },
                .{ .source = "svg.frag", .output = "svg.frag.spv", .stage = "fragment" },
                .{ .source = "image.vert", .output = "image.vert.spv", .stage = "vertex" },
                .{ .source = "image.frag", .output = "image.frag.spv", .stage = "fragment" },
                .{ .source = "opaque.vert", .output = "opaque.vert.spv", .stage = "vertex" },
                .{ .source = "opaque.frag", .output = "opaque.frag.spv", .stage = "fragment" },
                .{
                    .source = "triangles.vert",
                    .output = "triangles.vert.spv",
                    .stage = "vertex",
                },
                .{
                    .source = "strip_expanded.vert",
                    .output = "strip_expanded.vert.spv",
                    .stage = "vertex",
                },
                .{
                    .source = "point_instanced.vert",
                    .output = "point_instanced.vert.spv",
                    .stage = "vertex",
                },
                .{ .source = "mesh.frag", .output = "mesh.frag.spv", .stage = "fragment" },
            };

            inline for (shaders) |shader| {
                const compile_cmd = b.addSystemCommand(&.{
                    "glslc",
                    "-fshader-stage=" ++ shader.stage,
                    "-o",
                    shader_dir ++ "/" ++ shader.output,
                });
                compile_cmd.addFileArg(b.path(shader_dir ++ "/" ++ shader.source));
                compile_cmd.addFileInput(b.path(shader_dir ++ "/packed.glsl"));
                compile_cmd.addFileInput(b.path(shader_dir ++ "/mesh.glsl"));
                compile_shaders_step.dependOn(&compile_cmd.step);
            }
        }

        const mod = b.addModule("gooey", .{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        mod.addImport("gooey_build_options", gooey_options_mod);

        linkLinuxGooeyLibraries(mod, linux_backend);

        const bench_gooey_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .fast,
        });
        bench_gooey_mod.addImport("gooey_build_options", untraced_options_mod);
        linkLinuxGooeyLibraries(bench_gooey_mod, linux_backend);

        const components_mod = b.addModule("gooey-components", .{
            .root_source_file = b.path("components/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        components_mod.addImport("gooey", mod);

        const charts_mod = b.addModule("gooey-charts", .{
            .root_source_file = b.path("charts/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        charts_mod.addImport("gooey", mod);

        const openui_mod = b.addModule("gooey-openui", .{
            .root_source_file = b.path("openui/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        openui_mod.addImport("gooey", mod);

        if (linux_backend != .eve) {
            const chat = addChat(b, target, optimize, mod, components_mod, openui_mod);
            linkLinuxLibraries(chat, linux_backend);
            if (!skip_shader_compile) chat.step.dependOn(compile_shaders_step);
        }
        const linux_examples = [_]ExampleDefinition{
            .{ .name = "lucide-demo", .source = "src/examples/lucide_demo.zig" },
            .{ .name = "animation", .source = "src/examples/animation.zig" },
            .{ .name = "counter", .source = "src/examples/counter.zig" },
            .{ .name = "todo", .source = "src/examples/todo.zig" },
            .{ .name = "core-file-dialog", .source = "src/examples/core_file_dialog.zig" },
            .{ .name = "title-bar", .source = "src/examples/title_bar.zig" },
            .{ .name = "code-editor", .source = "src/examples/code_editor.zig" },
            .{ .name = "dynamic-counters", .source = "src/examples/dynamic_counters.zig" },
            .{ .name = "layout", .source = "src/examples/layout.zig" },
            .{ .name = "actions", .source = "src/examples/actions.zig" },
            .{ .name = "nested-overlay", .source = "src/examples/nested_overlay.zig" },
            .{ .name = "images", .source = "src/examples/images.zig" },
            .{ .name = "accessible-form", .source = "src/examples/accessible_form.zig" },
            .{ .name = "components", .source = "src/examples/components.zig" },
            .{ .name = "virtual-list", .source = "src/examples/virtual_list_example.zig" },
            .{ .name = "data-table", .source = "src/examples/data_table_example.zig" },
            .{ .name = "dashboard", .source = "src/examples/dashboard.zig" },
            .{ .name = "splitter", .source = "src/examples/splitter.zig" },
            .{ .name = "text-area", .source = "src/examples/text_area.zig" },
            .{ .name = "context-menu", .source = "src/examples/context_menu.zig" },
            .{ .name = "drag-drop", .source = "src/examples/drag_drop.zig" },
            .{ .name = "background", .source = "src/examples/background.zig" },
            .{ .name = "logo", .source = "src/examples/logo.zig" },
            .{ .name = "layout-gallery", .source = "src/examples/layout_gallery.zig" },
            .{ .name = "grid-layout", .source = "src/examples/grid_layout.zig" },
            .{ .name = "text-truncation", .source = "src/examples/text_truncation.zig" },
            .{ .name = "rich-text", .source = "src/examples/rich_text.zig" },
        };
        const default_name = if (linux_backend == .eve) "counter" else "todo";
        var default_install: ?*std.Build.Step.InstallArtifact = null;
        for (linux_examples) |example| {
            if (linux_backend == .eve and !fitsEveChip(example.name)) continue;
            const install = addLinuxExample(
                b,
                mod,
                components_mod,
                charts_mod,
                target,
                optimize,
                compile_shaders_step,
                skip_shader_compile,
                linux_backend,
                example.name,
                example.source,
            );
            if (std.mem.eql(u8, example.name, default_name)) default_install = install;
        }
        addLinuxDefaultSteps(b, default_install.?, default_name);

        const bench_exe = b.addExecutable(.{
            .name = "layout-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/layout/benchmarks.zig"),
                .target = target,
                .optimize = .fast,
                .imports = &.{
                    .{ .name = "gooey", .module = bench_gooey_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });
        linkLinuxLibraries(bench_exe, linux_backend);

        const bench_step = b.step("bench", "Run layout engine benchmarks");
        const bench_run = b.addRunArtifact(bench_exe);
        if (bench_json_dir) |dir| {
            bench_run.addArgs(&.{ "--json-dir", dir });
        }
        bench_step.dependOn(&bench_run.step);

        const core_bench_exe = b.addExecutable(.{
            .name = "core-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/core/benchmarks.zig"),
                .target = target,
                .optimize = .fast,
                .imports = &.{
                    .{ .name = "gooey", .module = bench_gooey_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });
        linkLinuxLibraries(core_bench_exe, linux_backend);

        const core_bench_step = b.step("bench-core", "Run core module benchmarks");
        const core_bench_run = b.addRunArtifact(core_bench_exe);
        if (bench_json_dir) |dir| {
            core_bench_run.addArgs(&.{ "--json-dir", dir });
        }
        core_bench_step.dependOn(&core_bench_run.step);

        const core_bench_tests = b.addTest(.{
            .root_module = core_bench_exe.root_module,
            .use_llvm = true,
        });
        linkLinuxLibraries(core_bench_tests, linux_backend);
        if (!skip_shader_compile) {
            core_bench_tests.step.dependOn(compile_shaders_step);
        }
        const run_core_bench_tests = b.addRunArtifact(core_bench_tests);

        const text_bench_exe = b.addExecutable(.{
            .name = "text-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/text/benchmarks.zig"),
                .target = target,
                .optimize = .fast,
                .imports = &.{
                    .{ .name = "gooey", .module = bench_gooey_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });
        linkLinuxLibraries(text_bench_exe, linux_backend);

        const text_bench_step = b.step("bench-text", "Run text module benchmarks");
        const text_bench_run = b.addRunArtifact(text_bench_exe);
        if (bench_json_dir) |dir| {
            text_bench_run.addArgs(&.{ "--json-dir", dir });
        }
        text_bench_step.dependOn(&text_bench_run.step);

        const accessibility_bench_exe = b.addExecutable(.{
            .name = "accessibility-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/accessibility/benchmarks.zig"),
                .target = target,
                .optimize = .fast,
                .imports = &.{
                    .{ .name = "gooey", .module = bench_gooey_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });
        linkLinuxLibraries(accessibility_bench_exe, linux_backend);

        const accessibility_bench_step = b.step("bench-accessibility", "Run accessibility module benchmarks");
        const accessibility_bench_run = b.addRunArtifact(accessibility_bench_exe);
        if (bench_json_dir) |dir| {
            accessibility_bench_run.addArgs(&.{ "--json-dir", dir });
        }
        accessibility_bench_step.dependOn(&accessibility_bench_run.step);

        const accessibility_bench_tests = b.addTest(.{
            .root_module = accessibility_bench_exe.root_module,
            .use_llvm = true,
        });
        linkLinuxLibraries(accessibility_bench_tests, linux_backend);
        if (!skip_shader_compile) {
            accessibility_bench_tests.step.dependOn(compile_shaders_step);
        }
        const run_accessibility_bench_tests = b.addRunArtifact(accessibility_bench_tests);

        const bench_all_step = b.step("bench-all", "Run all benchmark suites");
        bench_all_step.dependOn(&bench_run.step);
        bench_all_step.dependOn(&core_bench_run.step);
        bench_all_step.dependOn(&text_bench_run.step);
        bench_all_step.dependOn(&accessibility_bench_run.step);
        addOpenUIBench(b, .{
            .target = target,
            .gooey = bench_gooey_mod,
            .bench = bench_mod,
            .all = bench_all_step,
            .json_dir = bench_json_dir,
            .linux_backend = linux_backend,
        });

        const mod_tests = b.addTest(.{
            .root_module = mod,
            .use_llvm = true,
        });
        linkLinuxLibraries(mod_tests, linux_backend);
        if (!skip_shader_compile) {
            mod_tests.step.dependOn(compile_shaders_step);
        }

        const run_mod_tests = b.addRunArtifact(mod_tests);

        const components_tests = b.addTest(.{
            .root_module = components_mod,
            .use_llvm = true,
        });
        linkLinuxLibraries(components_tests, linux_backend);
        if (!skip_shader_compile) components_tests.step.dependOn(compile_shaders_step);
        const run_components_tests = b.addRunArtifact(components_tests);

        const charts_tests = b.addTest(.{ .root_module = charts_mod, .use_llvm = true });
        linkLinuxLibraries(charts_tests, linux_backend);
        if (!skip_shader_compile) charts_tests.step.dependOn(compile_shaders_step);
        const run_charts_tests = b.addRunArtifact(charts_tests);

        const openui_tests = b.addTest(.{ .root_module = openui_mod, .use_llvm = true });
        linkLinuxLibraries(openui_tests, linux_backend);
        if (!skip_shader_compile) openui_tests.step.dependOn(compile_shaders_step);
        const run_openui_tests = b.addRunArtifact(openui_tests);
        // The conformance runner reads openui/fixtures relative to the repository root.
        run_openui_tests.setCwd(b.path("."));

        const watcher_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tools/watcher.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_llvm = true,
        });
        const run_watcher_tests = b.addRunArtifact(watcher_tests);

        const test_step = b.step("test", "Run tests");
        test_step.dependOn(&run_mod_tests.step);
        test_step.dependOn(&run_components_tests.step);
        test_step.dependOn(&run_charts_tests.step);
        test_step.dependOn(&run_openui_tests.step);
        add_budget_check(b, mod, openui_mod, test_step);
        test_step.dependOn(&run_watcher_tests.step);
        addGoldens(b, target, optimize, .{
            .linux_backend = linux_backend,
            .compile_dependency = if (skip_shader_compile) null else compile_shaders_step,
        }, test_step);
        test_step.dependOn(&run_compare_tests.step);
        test_step.dependOn(&run_bench_tests.step);
        test_step.dependOn(&run_trace_report_tests.step);
        test_step.dependOn(&run_core_bench_tests.step);
        test_step.dependOn(&run_accessibility_bench_tests.step);
        const fail_fast_exe = addFailFastChecks(
            b,
            mod,
            components_mod,
            charts_mod,
            target,
            optimize,
            test_step,
        );
        addImportBan(b, test_step);
        addFuzz(b, mod, target, optimize, test_step);
        linkLinuxLibraries(fail_fast_exe, linux_backend);
        if (!skip_shader_compile) {
            fail_fast_exe.step.dependOn(compile_shaders_step);
        }

        const valgrind_target = b.resolveTargetQuery(.{
            .cpu_model = .baseline,
        });

        const valgrind_mod = b.addModule("gooey-valgrind", .{
            .root_source_file = b.path("src/root.zig"),
            .target = valgrind_target,
            .optimize = .safe,
        });
        valgrind_mod.addImport("gooey_build_options", untraced_options_mod);

        const valgrind_tests = b.addTest(.{
            .root_module = valgrind_mod,
            .use_llvm = true,
        });
        linkLinuxLibraries(valgrind_tests, linux_backend);
        if (!skip_shader_compile) {
            valgrind_tests.step.dependOn(compile_shaders_step);
        }

        const test_valgrind_step = b.step("test-valgrind", "Run tests under valgrind");
        const valgrind_run = b.addSystemCommand(&.{
            "valgrind",
            "--leak-check=full",
            "--show-leak-kinds=definite,indirect,possible",
            "--errors-for-leak-kinds=definite,indirect,possible",
            "--num-callers=15",
            "--error-exitcode=1",
            "--max-stackframe=4000000",
        });
        valgrind_run.addFileArg2(b.path("valgrind.supp"), .{ .prefix = "--suppressions=" });
        valgrind_run.addArtifactArg(valgrind_tests);
        test_valgrind_step.dependOn(&valgrind_run.step);

        addBenchIrGate(b, .{
            .valgrind_target = valgrind_target,
            .gooey_options = untraced_options_mod,
            .linux_backend = linux_backend,
            .test_step = test_step,
        });
    }

    addWasmBuilds(b, frame_trace);
    addLinuxTypecheck(b);
    addWindowsTypecheck(b);
    addMacosTypecheck(b);
}

fn addWindowsBuilds(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    frame_trace: FrameTraceChoice,
) void {
    std.debug.assert(target.result.os.tag == .windows);
    std.debug.assert(target.result.cpu.arch == .x86_64);

    const windows_renderer = b.option(
        WindowsRenderer,
        "windows-renderer",
        "Windows renderer: vulkan (default) or dx11",
    ) orelse .vulkan;
    const vulkan_import_library = addVulkanImportLibrary(b);
    const mod = b.addModule("gooey", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addObjectFile(vulkan_import_library);
    mod.addImport("gooey_build_options", gooeyBuildOptionsModule(b, .{
        .windows_renderer = windows_renderer,
        .frame_trace = frame_trace.scenario,
        .frame_trace_seconds = frame_trace.seconds,
    }));
    addHlslCompile(b);

    const components_mod = b.addModule("gooey-components", .{
        .root_source_file = b.path("components/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    components_mod.addImport("gooey", mod);

    const charts_mod = b.addModule("gooey-charts", .{
        .root_source_file = b.path("charts/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    charts_mod.addImport("gooey", mod);

    const openui_mod = b.addModule("gooey-openui", .{
        .root_source_file = b.path("openui/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    openui_mod.addImport("gooey", mod);
    _ = addChat(b, target, optimize, mod, components_mod, openui_mod);

    const examples = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "counter", .source = "src/examples/counter.zig" },
        .{ .name = "todo", .source = "src/examples/todo.zig" },
        .{ .name = "core-file-dialog", .source = "src/examples/core_file_dialog.zig" },
        .{ .name = "code-editor", .source = "src/examples/code_editor.zig" },
        .{ .name = "actions", .source = "src/examples/actions.zig" },
        .{ .name = "nested-overlay", .source = "src/examples/nested_overlay.zig" },
        .{ .name = "accessible-form", .source = "src/examples/accessible_form.zig" },
        .{ .name = "components", .source = "src/examples/components.zig" },
        .{ .name = "title-bar", .source = "src/examples/title_bar.zig" },
        .{ .name = "virtual-list", .source = "src/examples/virtual_list_example.zig" },
        .{ .name = "data-table", .source = "src/examples/data_table_example.zig" },
        .{ .name = "images", .source = "src/examples/images.zig" },
        .{ .name = "dashboard", .source = "src/examples/dashboard.zig" },
        .{ .name = "animation", .source = "src/examples/animation.zig" },
        .{ .name = "layout", .source = "src/examples/layout.zig" },
        .{ .name = "dynamic-counters", .source = "src/examples/dynamic_counters.zig" },
        .{ .name = "splitter", .source = "src/examples/splitter.zig" },
        .{ .name = "text-area", .source = "src/examples/text_area.zig" },
        .{ .name = "context-menu", .source = "src/examples/context_menu.zig" },
        .{ .name = "drag-drop", .source = "src/examples/drag_drop.zig" },
        .{ .name = "background", .source = "src/examples/background.zig" },
        .{ .name = "layout-gallery", .source = "src/examples/layout_gallery.zig" },
        .{ .name = "grid-layout", .source = "src/examples/grid_layout.zig" },
        .{ .name = "text-truncation", .source = "src/examples/text_truncation.zig" },
        .{ .name = "rich-text", .source = "src/examples/rich_text.zig" },
    };
    for (examples) |example| {
        addWindowsExample(
            b,
            mod,
            components_mod,
            charts_mod,
            target,
            optimize,
            example.name,
            example.source,
        );
    }

    const shared_tests = b.addTest(.{ .root_module = mod });
    const backend_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/windows_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    backend_tests.root_module.addImport("gooey_build_options", gooeyBuildOptionsModule(b, .{
        .windows_renderer = windows_renderer,
    }));
    const step = b.step("test-windows", "Run the shared and Windows backend tests");
    step.dependOn(&b.addRunArtifact(shared_tests).step);
    step.dependOn(&b.addRunArtifact(backend_tests).step);
}

fn addWindowsExample(
    b: *std.Build,
    gooey_module: *std.Build.Module,
    components_module: *std.Build.Module,
    charts_module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    name: []const u8,
    source: []const u8,
) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(target.result.os.tag == .windows);

    const exe = b.addExecutable(.{
        .name = b.fmt("gooey-{s}", .{name}),
        .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gooey", .module = gooey_module },
                .{ .name = "gooey-components", .module = components_module },
                .{ .name = "gooey-charts", .module = charts_module },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.setCwd(b.path("."));
    run_cmd.addPassthruArgs();
    run_cmd.step.dependOn(b.getInstallStep());
    b.step(b.fmt("run-{s}", .{name}), b.fmt("Run the {s} example", .{name}))
        .dependOn(&run_cmd.step);
}

fn addFuzz(
    b: *std.Build,
    gooey_module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_step: *std.Build.Step,
) void {
    std.debug.assert(target.result.os.tag != .freestanding);
    std.debug.assert(test_step.owner == b);

    const fuzz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/layout/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gooey", .module = gooey_module },
            },
        }),
    });
    const run_fuzz = b.addRunArtifact(fuzz_tests);
    run_fuzz.addPassthruArgs();
    const fuzz_step = b.step("fuzz", "Run layout-engine fuzz targets (pass --fuzz for infinite mode)");
    fuzz_step.dependOn(&run_fuzz.step);
    test_step.dependOn(&b.addRunArtifact(fuzz_tests).step);
}

fn addVulkanImportLibrary(b: *std.Build) std.Build.LazyPath {
    const dlltool = b.addSystemCommand(&.{ b.graph.zig_exe, "dlltool", "-m", "i386:x86-64" });
    dlltool.addArg("-d");
    dlltool.addFileArg(b.path("src/platform/windows/vulkan-1.def"));
    dlltool.addArg("-l");
    return dlltool.addOutputFileArg("vulkan-1.lib");
}

fn addHlslCompile(b: *std.Build) void {
    const step = b.step("compile-hlsl", "Compile the DirectX 11 HLSL shaders to DXBC");
    if (b.graph.host.result.os.tag != .windows) return;
    const exe = b.addExecutable(.{
        .name = "compile-hlsl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/compile_hlsl.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const shader_dir = "src/platform/windows/shaders/";
    const shaders = [_]struct { source: []const u8, entry: []const u8, profile: []const u8 }{
        .{ .source = "quad", .entry = "vs_main", .profile = "vs_5_0" },
        .{ .source = "quad", .entry = "ps_main", .profile = "ps_5_0" },
        .{ .source = "sprite", .entry = "vs_main", .profile = "vs_5_0" },
        .{ .source = "sprite", .entry = "ps_glyph", .profile = "ps_5_0" },
        .{ .source = "sprite", .entry = "ps_svg", .profile = "ps_5_0" },
        .{ .source = "sprite", .entry = "ps_image", .profile = "ps_5_0" },
        .{ .source = "mesh", .entry = "vs_triangles", .profile = "vs_5_0" },
        .{ .source = "mesh", .entry = "vs_strip", .profile = "vs_5_0" },
        .{ .source = "mesh", .entry = "vs_points", .profile = "vs_5_0" },
        .{ .source = "mesh", .entry = "ps_mesh", .profile = "ps_5_0" },
        .{ .source = "upload", .entry = "vs_glyph", .profile = "vs_5_0" },
        .{ .source = "upload", .entry = "vs_svg", .profile = "vs_5_0" },
        .{ .source = "upload", .entry = "vs_image", .profile = "vs_5_0" },
        .{ .source = "upload", .entry = "ps_r8", .profile = "ps_5_0" },
        .{ .source = "upload", .entry = "ps_rgba8", .profile = "ps_5_0" },
    };
    for (shaders) |shader| {
        std.debug.assert(shader.entry.len > 3);
        const run = b.addRunArtifact(exe);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.addArgs(&.{
            b.fmt("{s}{s}.hlsl", .{ shader_dir, shader.source }),
            shader.entry,
            shader.profile,
            b.fmt("{s}{s}.{s}.dxbc", .{ shader_dir, shader.source, shader.entry }),
        });
        step.dependOn(&run.step);
    }
}

fn addWindowsTypecheck(b: *std.Build) void {
    const step = b.step(
        "typecheck-windows",
        "Semantically analyze the Windows backend from any host",
    );
    const windows_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .windows,
        .abi = .gnu,
    });
    std.debug.assert(windows_target.result.os.tag == .windows);
    for ([_]WindowsRenderer{ .vulkan, .dx11 }) |windows_renderer| {
        addWindowsTypecheckRoots(b, step, windows_target, windows_renderer);
    }
}

fn addWindowsTypecheckRoots(
    b: *std.Build,
    step: *std.Build.Step,
    windows_target: std.Build.ResolvedTarget,
    windows_renderer: WindowsRenderer,
) void {
    std.debug.assert(windows_target.result.os.tag == .windows);
    const options = gooeyBuildOptionsModule(b, .{ .windows_renderer = windows_renderer });
    const gooey_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = windows_target,
        .optimize = .debug,
    });
    gooey_mod.addImport("gooey_build_options", options);
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/windows_tests.zig"),
            .target = windows_target,
            .optimize = .debug,
            .imports = &.{.{ .name = "gooey_build_options", .module = options }},
        }),
    });
    const shared_tests = b.addTest(.{ .root_module = gooey_mod });

    const components_mod = b.createModule(.{
        .root_source_file = b.path("components/src/root.zig"),
        .target = windows_target,
        .optimize = .debug,
        .imports = &.{.{ .name = "gooey", .module = gooey_mod }},
    });
    const core_app = b.addExecutable(.{
        .name = b.fmt("typecheck-windows-todo-{s}", .{@tagName(windows_renderer)}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/examples/todo.zig"),
            .target = windows_target,
            .optimize = .debug,
            .imports = &.{
                .{ .name = "gooey", .module = gooey_mod },
                .{ .name = "gooey-components", .module = components_mod },
            },
        }),
    });

    step.dependOn(&tests.step);
    step.dependOn(&core_app.step);
    if (windows_renderer == .vulkan) step.dependOn(&shared_tests.step);
}

fn addMacosTypecheck(b: *std.Build) void {
    const step = b.step("typecheck-macos", "Semantically analyze the macOS backend from any host");
    const macos_target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .macos });
    std.debug.assert(macos_target.result.os.tag == .macos);

    const objc_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/macos/objc/main.zig"),
        .target = macos_target,
        .optimize = .debug,
    });
    for ([_]TextBackend{ .platform, .synthetic }) |text_backend| {
        const gooey_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = macos_target,
            .optimize = .debug,
            .link_libc = true,
        });
        gooey_mod.addImport("objc", objc_mod);
        gooey_mod.addImport("gooey_build_options", gooeyBuildOptionsModule(b, .{
            .text_backend = text_backend,
        }));
        const tests = b.addTest(.{
            .name = b.fmt("typecheck-macos-{t}", .{text_backend}),
            .root_module = gooey_mod,
        });
        step.dependOn(&tests.step);
        if (text_backend == .platform) addMacosCoreExampleTypecheck(b, step, gooey_mod);
    }
}

fn addMacosCoreExampleTypecheck(
    b: *std.Build,
    step: *std.Build.Step,
    gooey_mod: *std.Build.Module,
) void {
    const target = gooey_mod.resolved_target.?;
    const components_mod = b.createModule(.{
        .root_source_file = b.path("components/src/root.zig"),
        .target = target,
        .optimize = .debug,
    });
    components_mod.addImport("gooey", gooey_mod);
    const charts_mod = b.createModule(.{
        .root_source_file = b.path("charts/src/root.zig"),
        .target = target,
        .optimize = .debug,
    });
    charts_mod.addImport("gooey", gooey_mod);
    const examples = [_][]const u8{
        "counter",
        "todo",
        "actions",
        "core_file_dialog",
        "nested_overlay",
        "virtual_list_example",
        "data_table_example",
        "dashboard",
        "lucide_demo",
        "images",
        "animation",
        "splitter",
        "context_menu",
        "drag_drop",
        "text_area",
        "background",
        "shaders",
        "shader_button_hover",
    };
    for (examples) |name| {
        const exe = b.addExecutable(.{
            .name = b.fmt("typecheck-macos-{s}", .{name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/examples/{s}.zig", .{name})),
                .target = target,
                .optimize = .debug,
                .imports = &.{
                    .{ .name = "gooey", .module = gooey_mod },
                    .{ .name = "gooey-components", .module = components_mod },
                    .{ .name = "gooey-charts", .module = charts_mod },
                },
            }),
        });
        step.dependOn(&exe.step);
    }
}

pub fn linkSystemDeps(step: *std.Build.Step.Compile) void {
    const mod = step.root_module;
    const os = step.rootModuleTarget().os.tag;

    if (os == .macos) {
        mod.linkFramework("AppKit", .{});
        mod.linkFramework("Foundation", .{});
        mod.linkFramework("Metal", .{});
        mod.linkFramework("QuartzCore", .{});
        mod.linkFramework("CoreFoundation", .{});
        mod.linkFramework("CoreText", .{});
        mod.linkFramework("CoreGraphics", .{});
        mod.link_libc = true;
    }

    if (os == .linux) {
        linkLinuxLibraries(step, .wayland_vulkan);
    }
}

fn add_budget_check(
    b: *std.Build,
    gooey: *std.Build.Module,
    openui: *std.Build.Module,
    tests: *std.Build.Step,
) void {
    const invalid = b.addObject(.{
        .name = "over_budget",
        .root_module = b.createModule(.{
            .root_source_file = b.path("openui/fixtures/over_budget.zig"),
            .target = gooey.resolved_target.?,
            .imports = &.{
                .{ .name = "gooey", .module = gooey },
                .{ .name = "gooey-openui", .module = openui },
            },
        }),
    });
    invalid.expect_errors = .{
        .contains = "ResourceLimits.paint.glyph_count_frame_max = 8192 is below " ++
            "the required minimum 8193",
    };
    tests.dependOn(&invalid.step);
}

// Keep the reference build isolated so timing it doesn't build the other examples.
fn addChat(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    gooey: *std.Build.Module,
    components: *std.Build.Module,
    openui: *std.Build.Module,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "chat",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/examples/chat.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gooey", .module = gooey },
                .{ .name = "gooey-components", .module = components },
                .{ .name = "gooey-openui", .module = openui },
            },
        }),
    });
    b.step("chat", "Build the reference chat").dependOn(&b.addInstallArtifact(exe, .{}).step);
    b.step("run-chat", "Run the reference chat").dependOn(&b.addRunArtifact(exe).step);
    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test-chat", "Check the chat baseline").dependOn(&b.addRunArtifact(tests).step);
    return exe;
}

fn addNativeExample(
    b: *std.Build,
    gooey_module: *std.Build.Module,
    components_module: *std.Build.Module,
    charts_module: *std.Build.Module,
    objc_module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    name: []const u8,
    source: []const u8,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gooey", .module = gooey_module },
                .{ .name = "gooey-components", .module = components_module },
                .{ .name = "gooey-charts", .module = charts_module },
                .{ .name = "objc", .module = objc_module },
            },
        }),
    });

    b.installArtifact(exe);

    const step_name = b.fmt("run-{s}", .{name});
    const step_desc = b.fmt("Run the {s} example", .{name});
    const step = b.step(step_name, step_desc);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    return exe;
}

fn addImportBan(b: *std.Build, test_step: *std.Build.Step) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/tools/import_ban.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const exe = b.addExecutable(.{ .name = "import-ban", .root_module = module });
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    const description = "Fail on deleted 0.3.1 paths and on internals in components or charts";
    b.step("import-ban", description).dependOn(&run.step);
    test_step.dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = module });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// Each fail-fast mode of `src/testing/fail_fast_check.zig` and the panic it must print.
const fail_fast_checks = [_]struct { mode: []const u8, stderr: []const u8 }{
    .{ .mode = "font-variant", .stderr = "TextSystem: font variant 'light' (font_id 4) " ++
        "is not loaded; ResourceLimits.text.fonts.variants loads 6 faces: regular, medium, " ++
        "semibold, bold, italic, bold_italic. Add it there." },
    .{ .mode = "atlas-item", .stderr = "Atlas pool 'text' cannot hold one item: " ++
        "capacity 64x64 px, requested 65x6 px (1 px border included), frame 2." },
    .{ .mode = "atlas-live-set", .stderr = "Atlas pool 'svg' exhausted: capacity 64x64 px, " ++
        "64 rows held by items in use since frame 2, requested 64x16 px " ++
        "(1 px border included), frame 2." },
    .{ .mode = "glyph-cache", .stderr = "text pool 'glyph cache' exhausted: capacity 512, " ++
        "512 in use, 1 requested, every glyph used since frame 2. " ++
        "Raise ResourceLimits.text.glyph_cache_count_max." },
    .{ .mode = "core-allocation", .stderr = "allocation after initialization: alloc of " ++
        "16 bytes while the lifecycle is running" },
    .{ .mode = "core-duplicate-key", .stderr = "duplicate key \"twin\" under element" },
    .{ .mode = "core-opacity-range", .stderr = "Style.opacity 1.01 is outside 0 to 1" },
    .{ .mode = "core-fmt-full", .stderr = "in use, 1 requested, frame 1" },
    .{ .mode = "core-grow-weight", .stderr = "Sizing.grow weight 0: a weight must be " ++
        "finite and greater than 0" },
    .{ .mode = "core-wrap-column", .stderr = "Style.wrap: only a .row wraps; " ++
        "a .column cannot" },
    .{ .mode = "core-aspect-ratio", .stderr = "Style.aspect_ratio 0: a ratio must be " ++
        "finite and greater than 0" },
    .{ .mode = "core-aspect-height", .stderr = "Style.aspect_ratio: the height follows " ++
        "the width, so `height` must be .fit, with no height_min or height_max" },
    .{ .mode = "core-grid-columns", .stderr = "Grid.columns: 0 columns; a grid has 1 to 32" },
    .{ .mode = "core-grid-rows", .stderr = "Grid.rows: 33 rows; a grid lists at most 32" },
    .{ .mode = "core-grid-track", .stderr = "Grid track 0: min 10 and max 5 must satisfy " ++
        "0 <= min <= max" },
    .{ .mode = "core-grid-wrap", .stderr = "Style.grid: a grid box does not also wrap" },
    .{ .mode = "core-grid-alignment", .stderr = "Style.alignment.main .space_between: a " ++
        "grid places a child in its cell with start, center, or end" },
    .{ .mode = "core-grid-span", .stderr = "Cell.column_span 0: the grid has 2 columns" },
    .{ .mode = "core-grid-column", .stderr = "Cell.column 1 with span 2: the grid has " ++
        "2 columns" },
    .{ .mode = "core-grid-cell-outside", .stderr = "Style.cell: only a child of a grid " ++
        "box sits in a cell" },
    .{ .mode = "core-grid-row-box", .stderr = "Cell.row: a row box spans every column " ++
        "and holds only cells" },
    .{ .mode = "core-grid-row-box-cells", .stderr = "Cell.column 2 with span 1: a row box " ++
        "holds one row of 2 columns" },
    .{ .mode = "core-grid-count", .stderr = "layout pool 'grids' exhausted: capacity 8, " ++
        "8 in use, 1 requested. Raise ResourceLimits.build.grid_count_frame_max." },
    .{ .mode = "core-span-count", .stderr = "build pool 'spans' exhausted: capacity 128, " ++
        "127 in use, 2 requested, frame " },
    .{ .mode = "core-span-boundary", .stderr = "Span 1 of \"caf\" starts inside a " ++
        "UTF-8 sequence; a span starts on a codepoint boundary" },
    .{ .mode = "core-link-empty", .stderr = "Span 1 of \"Open\" is a link with no " ++
        "text; a link needs bytes to click and to read" },
    .{ .mode = "core-link-key-duplicate", .stderr = "duplicate link key \"docs\" in text " },
    .{ .mode = "core-span-input", .stderr = "Text \"\" has 129 spans; a text has at most " ++
        "128. Raise ResourceLimits.build.span_count_frame_max." },
    .{ .mode = "core-rich-label", .stderr = "richLabel: span 1 needs 2 bytes, 1 of 6 are free" },
    .{ .mode = "core-text-line-count-zero", .stderr = "Text.line_count_max 0 " ++
        "(\"Quarterly report\"): a text shows 1 to 255 lines" },
    .{ .mode = "core-text-line-count-none", .stderr = "Text.line_count_max " ++
        "(\"Quarterly report\"): a .none text is one line; wrap at .words or .newlines" },
    .{ .mode = "core-pointer-drag-unkeyed", .stderr = "Box.on_pointer_drag needs a key " ++
        "(contract §5): box at fail_fast_check.zig:" },
    .{ .mode = "core-drag-unkeyed", .stderr = "Box.draggable needs a key " ++
        "(contract §5): box at fail_fast_check.zig:" },
    .{ .mode = "core-drag-both", .stderr = "Box.draggable and Box.on_pointer_drag on one " ++
        "box; a press starts one gesture (contract §5): box at fail_fast_check.zig:" },
    .{ .mode = "core-touch-count", .stderr = "touch pool " ++
        "'ResourceLimits.events.touch_count_max' exhausted: capacity 2, 2 in use, 1 " ++
        "requested (touch id 2, frame 1)" },
    .{ .mode = "core-start-drag-target", .stderr = "effects.startDrag: element " },
    .{ .mode = "core-dialog-target", .stderr = "file dialog on_complete targets " ++
        "fail_fast_check.CoreApp.Stranger; the root state is fail_fast_check.CoreState" },
    .{ .mode = "core-dialog-paths", .stderr = "file dialog selected 17 paths: " ++
        "capacity 16. Raise ResourceLimits.events.dialog_path_count_max." },
    .{ .mode = "core-entity-full", .stderr = "effects.create: entity pool " ++
        "'fail_fast_check.Counter' exhausted: capacity 3, requested 1" },
    .{ .mode = "core-entity-generations", .stderr = "entity slot 0 exhausted its generations" },
    .{ .mode = "core-retained-generations", .stderr = "slot 0 exhausted its generations" },
    .{ .mode = "text-stale-binding", .stderr = "mounts a TextBinding that outlived its " ++
        "owner, frame " },
    .{ .mode = "text-duplicate-key", .stderr = "mounted twice in frame 1" },
    .{ .mode = "text-shared-buffer", .stderr = "binds a TextBuffer another editor mounted " ++
        "in frame 1" },
    .{ .mode = "text-budget", .stderr = "TextBuffer(1025) exceeds " ++
        "ResourceLimits.text.input.bytes_max (1024), key " },
    .{ .mode = "core-job-posts", .stderr = "job fail_fast_check.Overpost posted more than " ++
        "its posts_max 1 in one run; without threads a post cannot wait for a drain. " ++
        "Raise fail_fast_check.Overpost.posts_max (at most " ++
        "ResourceLimits.events.job_result_count_max 8)." },
    .{ .mode = "core-component-depth", .stderr = "component depth 65 exceeds " ++
        "build.component_depth_max 64 rendering fail_fast_check.CoreApp.Nest" },
    .{ .mode = "core-box-depth", .stderr = "build pool 'box depth' exhausted: capacity 64, " ++
        "64 in use, 1 requested, frame 1. Raise ResourceLimits.build.box_depth_max." },
    .{ .mode = "core-begin-box-depth", .stderr = "build pool 'box depth' exhausted: " ++
        "capacity 64, 64 in use, 1 requested, frame 1. Raise ResourceLimits.build.box_depth_max." },
    .{ .mode = "core-begin-box-unclosed", .stderr = "build ended with 1 boxes open: " ++
        "a cx.beginBox has no cx.endBox" },
    .{ .mode = "core-layout-elements", .stderr = "build pool 'elements' exhausted: " ++
        "capacity 512, 512 in use, 1 requested, frame 1. Raise " ++
        "ResourceLimits.build.element_count_frame_max." },
    .{ .mode = "core-layer-count", .stderr = "layout pool 'floating roots' exhausted: " ++
        "capacity 8, 8 in use, 1 requested. Raise " ++
        "ResourceLimits.build.layer_count_frame_max." },
    .{ .mode = "core-a11y-elements", .stderr = "a11y pool 'elements' exhausted: " ++
        "capacity 128, 128 in use, 1 requested, frame 1. Raise " ++
        "ResourceLimits.a11y.element_count_max." },
    .{ .mode = "core-a11y-announcement-bytes", .stderr = "a11y announcement of 129 " ++
        "bytes is longer than its slot: capacity 128 bytes, frame 1. Raise " ++
        "ResourceLimits.a11y.announcement_message_bytes_max." },
    .{ .mode = "core-mono-unset", .stderr = "text uses family .mono, but no second " ++
        "family is loaded; set Config.fonts.mono and " ++
        "ResourceLimits.text.fonts.mono_variants" },
    .{ .mode = "core-wrap-text", .stderr = "wrapped lines exhausted: capacity 1024 " ++
        "(paint.glyph_count_frame_max), 1024 in use by one text, 1 requested" },
    .{ .mode = "core-wrap-frame", .stderr = "wrapped lines exhausted: capacity 1024 " ++
        "(paint.glyph_count_frame_max), 1000 in use, 25 requested" },
    .{ .mode = "core-deinit-running", .stderr = "App.deinit on a running app: " ++
        "call App.stop first, before any teardown frees" },
    .{ .mode = "core-list-count", .stderr = "List \"rows\" of 65 rows: capacity 64. " ++
        "Raise fail_fast_check.CoreApp.TallRow.count_max." },
    .{ .mode = "core-mesh-points", .stderr = "mesh points exhausted: capacity 1024 " ++
        "(paint.polyline_point_count_frame_max), 0 in use, 1025 requested, frame 1." },
    .{ .mode = "core-image-requests", .stderr = "image loader pool 'requests' exhausted: " ++
        "capacity 4 images waiting or failed, 1 requested (\"assets/missing-4.png\") in " ++
        "frame 1. Raise ResourceLimits.atlas.image_request_count_max." },
    .{ .mode = "core-image-path", .stderr = "Painter.image path of 1025 bytes exceeds " ++
        "ResourceLimits.atlas.image_path_bytes_max 1024, frame 1" },
    .{ .mode = "svg-cache", .stderr = "SvgAtlas pool 'cache' exhausted: capacity 8, " ++
        "8 in use, 1 requested, every icon used since frame 2. " ++
        "Raise ResourceLimits.atlas.svg_entry_count_max." },
    .{ .mode = "image-cache", .stderr = "ImageAtlas pool 'cache' exhausted: capacity 8, " ++
        "8 in use, 1 requested, every image used since frame 2. " ++
        "Raise ResourceLimits.atlas.image_entry_count_max." },
    .{ .mode = "core-pack-polylines", .stderr = "Packed pool 'polylines' exhausted: " ++
        "capacity 4 (ResourceLimits.paint.polyline_count_frame_max), 4 in use, " ++
        "1 requested, frame 1." },
    .{ .mode = "core-pack-draws", .stderr = "Packed pool 'draws' exhausted: capacity 8 " ++
        "(ResourceLimits.records.paint_record_count_frame_max + 0), 8 in use, 1 requested, " ++
        "frame 1." },
    .{ .mode = "core-pack-clips", .stderr = "Packed pool 'clips' exhausted: capacity 9 " ++
        "(ResourceLimits.records.paint_record_count_frame_max + 1), 9 in use, 1 requested, " ++
        "frame 1." },
    .{ .mode = "core-shader-params", .stderr = "record frame pool 'shader params' " ++
        "exhausted: capacity 64 (ResourceLimits.paint.custom_draw_count_frame_max), " ++
        "64 in use, 1 requested, frame 1." },
    .{ .mode = "core-capabilities-meshes", .stderr = "Packed frame 1 holds 1 meshes, but " ++
        "its renderer reports Capabilities.meshes = false." },
    .{ .mode = "core-texture-slots", .stderr = "texture pool 'slots' exhausted: " ++
        "capacity 2, 2 in use, 1 requested. Raise ResourceLimits.textures.slot_count_max." },
    .{ .mode = "core-pack-textures", .stderr = "Packed pool 'textures' exhausted: capacity 2 " ++
        "(ResourceLimits.textures.draw_count_frame_max), 2 in use, 1 requested, frame 1." },
    .{ .mode = "core-capabilities-textures", .stderr = "Packed frame 1 draws 1 texture " ++
        "slots, but its renderer reports Capabilities.textures = false." },
    .{ .mode = "chart-points", .stderr = "chart series 'rev' full: capacity 4 points, " ++
        "1 requested. Raise the chart's point_count_max." },
    .{ .mode = "chart-categories", .stderr = "chart series 'sales' full: capacity 2 " ++
        "categories, 3 requested. Raise the chart's category_count_max." },
    .{ .mode = "chart-slices", .stderr = "pie chart of 3 slices: capacity 2. " ++
        "Raise the chart's slice_count_max." },
};

fn addFailFastChecks(
    b: *std.Build,
    gooey_module: *std.Build.Module,
    components_module: *std.Build.Module,
    charts_module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_step: *std.Build.Step,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "fail-fast-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/fail_fast_check.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gooey", .module = gooey_module },
                .{ .name = "gooey-components", .module = components_module },
                .{ .name = "gooey-charts", .module = charts_module },
            },
        }),
    });

    for (fail_fast_checks) |check| {
        const run = b.addRunArtifact(exe);
        run.addArg(check.mode);
        run.addCheck(.{ .expect_stderr_match = check.stderr });
        run.addCheck(.{ .expect_term = .{ .signal = .ABRT } });
        test_step.dependOn(&run.step);
    }
    return exe;
}

const typecheck_linux_root_count_max: usize = 8;

const TypecheckRoot = struct {
    source: []const u8,
    as_test: bool,
    linux_backend: LinuxBackend = .wayland_vulkan,
    cpu_arch: std.Target.Cpu.Arch = .x86_64,
};

fn addLinuxTypecheck(b: *std.Build) void {
    const step = b.step(
        "typecheck-linux",
        "Semantically analyze the Linux backend from any host",
    );

    const roots = [_]TypecheckRoot{
        .{ .source = "src/root.zig", .as_test = true },
        .{ .source = "src/examples/todo.zig", .as_test = false },
        .{
            .source = "src/examples/todo.zig",
            .as_test = false,
            .linux_backend = .wayland_cpu,
        },
        .{ .source = "src/root.zig", .as_test = true, .linux_backend = .fbdev },
        .{
            .source = "src/examples/todo.zig",
            .as_test = false,
            .linux_backend = .fbdev,
            .cpu_arch = .aarch64,
        },
        .{ .source = "src/root.zig", .as_test = true, .linux_backend = .fbdev, .cpu_arch = .arm },
        .{ .source = "src/root.zig", .as_test = true, .linux_backend = .eve, .cpu_arch = .arm },
        .{
            .source = "src/examples/counter.zig",
            .as_test = false,
            .linux_backend = .eve,
            .cpu_arch = .arm,
        },
    };
    comptime std.debug.assert(roots.len <= typecheck_linux_root_count_max);

    for (roots) |root| {
        const linux_target = b.resolveTargetQuery(.{
            .cpu_arch = root.cpu_arch,
            .os_tag = .linux,
            .abi = if (root.cpu_arch == .arm) .gnueabihf else .gnu,
        });
        std.debug.assert(linux_target.result.os.tag == .linux);
        std.debug.assert(linux_target.result.cpu.arch == root.cpu_arch);
        addLinuxTypecheckRoot(b, step, linux_target, root);
    }
}

fn addLinuxTypecheckRoot(
    b: *std.Build,
    step: *std.Build.Step,
    target: std.Build.ResolvedTarget,
    root: TypecheckRoot,
) void {
    std.debug.assert(root.source.len > 0);
    std.debug.assert(target.result.os.tag == .linux);

    const gooey_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .debug,
        .link_libc = true,
    });
    gooey_mod.addImport("gooey_build_options", gooeyBuildOptionsModule(b, .{
        .linux_backend = root.linux_backend,
    }));

    const compile = if (root.as_test) b.addTest(.{
        .root_module = gooey_mod,
    }) else blk: {
        const components_mod = b.createModule(.{
            .root_source_file = b.path("components/src/root.zig"),
            .target = target,
            .optimize = .debug,
        });
        components_mod.addImport("gooey", gooey_mod);

        const root_mod = b.createModule(.{
            .root_source_file = b.path(root.source),
            .target = target,
            .optimize = .debug,
            .link_libc = true,
            .imports = &.{
                .{ .name = "gooey", .module = gooey_mod },
                .{ .name = "gooey-components", .module = components_mod },
            },
        });

        break :blk b.addExecutable(.{
            .name = b.fmt("typecheck-linux-{s}-{t}-{t}", .{
                std.fs.path.stem(root.source),
                root.linux_backend,
                root.cpu_arch,
            }),
            .root_module = root_mod,
        });
    };

    step.dependOn(&compile.step);
}

fn addWasmBuilds(b: *std.Build, frame_trace: FrameTraceChoice) void {
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const gooey_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = wasm_target,
        .optimize = .small,
    });
    addWasmShaderImports(b, gooey_module);
    gooey_module.addImport("gooey_build_options", gooeyBuildOptionsModule(b, .{
        .frame_trace = frame_trace.scenario,
        .frame_trace_seconds = frame_trace.seconds,
    }));
    const components_module = b.createModule(.{
        .root_source_file = b.path("components/src/root.zig"),
        .target = wasm_target,
        .optimize = .small,
    });
    components_module.addImport("gooey", gooey_module);
    const charts_module = b.createModule(.{
        .root_source_file = b.path("charts/src/root.zig"),
        .target = wasm_target,
        .optimize = .small,
    });
    charts_module.addImport("gooey", gooey_module);
    const modules = WasmModules{
        .gooey = gooey_module,
        .components = components_module,
        .charts = charts_module,
    };

    std.debug.assert(wasm_target.result.cpu.arch == .wasm32);
    std.debug.assert(wasm_target.result.os.tag == .freestanding);

    addWasmExample(b, modules, wasm_target, .{
        .step_name = "wasm",
        .description = "Build the todo example for web",
        .source = "src/examples/todo.zig",
        .output_dir = "web",
    });
    addWasmExample(b, modules, wasm_target, .{
        .step_name = "wasm-counter",
        .description = "Build the counter example for web",
        .source = "src/examples/counter.zig",
        .output_dir = "web/counter",
    });
    addWasmExample(b, modules, wasm_target, .{
        .step_name = "wasm-components",
        .description = "Build the interactive components gallery for web",
        .source = "src/examples/components.zig",
        .output_dir = "web/components",
    });
    const example_source = b.option(
        []const u8,
        "wasm-example",
        "Source of the example `wasm-example` builds into web/example (default: todo)",
    ) orelse "src/examples/todo.zig";
    addWasmExample(b, modules, wasm_target, .{
        .step_name = "wasm-example",
        .description = "Build the -Dwasm-example example for web into web/example",
        .source = example_source,
        .output_dir = "web/example",
    });
    addWasmExample(b, modules, wasm_target, .{
        .step_name = "wasm-background",
        .description = "Build the background example for web",
        .source = "src/examples/background.zig",
        .output_dir = "web/background",
    });
    addWasmExample(b, modules, wasm_target, .{
        .step_name = "wasm-splitter",
        .description = "Build the splitter example for web",
        .source = "src/examples/splitter.zig",
        .output_dir = "web/splitter",
    });
}

const WasmModules = struct {
    gooey: *std.Build.Module,
    components: *std.Build.Module,
    charts: *std.Build.Module,
};

fn addWasmShaderImports(b: *std.Build, module: *std.Build.Module) void {
    const path = "src/platform/wgpu/shaders/packed.wgsl";
    std.debug.assert(std.mem.endsWith(u8, path, ".wgsl"));
    module.addAnonymousImport("packed_wgsl", .{ .root_source_file = b.path(path) });
}

fn addWasmExample(
    b: *std.Build,
    modules: WasmModules,
    wasm_target: std.Build.ResolvedTarget,
    options: struct {
        step_name: []const u8,
        description: []const u8,
        source: []const u8,
        output_dir: []const u8,
    },
) void {
    std.debug.assert(options.step_name.len > 0);
    std.debug.assert(options.output_dir.len > 0);

    const application_module = b.createModule(.{
        .root_source_file = b.path(options.source),
        .target = wasm_target,
        .optimize = .small,
        .imports = &.{
            .{ .name = "gooey", .module = modules.gooey },
            .{ .name = "gooey-components", .module = modules.components },
            .{ .name = "gooey-charts", .module = modules.charts },
        },
    });
    const executable = b.addExecutable(.{
        .name = "app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/platform/web/entry.zig"),
            .target = wasm_target,
            .optimize = .small,
            .imports = &.{
                .{ .name = "application", .module = application_module },
                .{ .name = "gooey", .module = modules.gooey },
            },
        }),
    });
    executable.entry = .disabled;
    executable.rdynamic = true;
    executable.stack_size = 1024 * 1024;

    const step = b.step(options.step_name, options.description);
    step.dependOn(&b.addInstallArtifact(executable, .{
        .dest_dir = .{ .override = .{ .custom = options.output_dir } },
    }).step);
    step.dependOn(&b.addInstallFile(
        b.path("web/index.html"),
        b.fmt("{s}/index.html", .{options.output_dir}),
    ).step);
}

fn addLinuxExample(
    b: *std.Build,
    gooey_module: *std.Build.Module,
    components_module: *std.Build.Module,
    charts_module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    compile_shaders_step: *std.Build.Step,
    skip_shader_compile: bool,
    linux_backend: LinuxBackend,
    name: []const u8,
    source: []const u8,
) *std.Build.Step.InstallArtifact {
    const exe = b.addExecutable(.{
        .name = b.fmt("gooey-{s}", .{name}),
        .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gooey", .module = gooey_module },
                .{ .name = "gooey-components", .module = components_module },
                .{ .name = "gooey-charts", .module = charts_module },
            },
        }),
    });

    linkLinuxLibraries(exe, linux_backend);

    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    if (!skip_shader_compile) {
        exe.step.dependOn(compile_shaders_step);
    }

    const step_name = b.fmt("run-{s}", .{name});
    const step_desc = b.fmt("Run the {s} example", .{name});
    const step = b.step(step_name, step_desc);
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.setCwd(b.path("."));
    run_cmd.addPassthruArgs();
    step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    return install;
}

fn addLinuxDefaultSteps(
    b: *std.Build,
    install: *std.Build.Step.InstallArtifact,
    name: []const u8,
) void {
    std.debug.assert(name.len > 0);
    const run_step = b.step("run", b.fmt("Run the {s} example", .{name}));
    const only_step = b.step(name, b.fmt("Build only the {s} example", .{name}));
    only_step.dependOn(&install.step);
    const run_cmd = b.addRunArtifact(install.artifact);
    run_cmd.setCwd(b.path("."));
    run_cmd.addPassthruArgs();
    run_cmd.step.dependOn(&install.step);
    run_step.dependOn(&run_cmd.step);
}

fn addOpenUIBench(b: *std.Build, options: struct {
    target: std.Build.ResolvedTarget,
    gooey: *std.Build.Module,
    bench: *std.Build.Module,
    all: *std.Build.Step,
    json_dir: ?[]const u8,
    linux_backend: ?LinuxBackend,
}) void {
    const exe = b.addExecutable(.{
        .name = "openui-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("openui/src/benchmarks.zig"),
            .target = options.target,
            .optimize = .fast,
            .imports = &.{
                .{ .name = "gooey", .module = options.gooey },
                .{ .name = "bench", .module = options.bench },
            },
        }),
    });
    if (options.linux_backend) |backend| linkLinuxLibraries(exe, backend);
    const run = b.addRunArtifact(exe);
    if (options.json_dir) |dir| run.addArgs(&.{ "--json-dir", dir });
    b.step("bench-openui", "Run headless OpenUI frame benchmarks").dependOn(&run.step);
    options.all.dependOn(&run.step);
}

fn benchOptionsModule(b: *std.Build, values: struct { fixed_iterations: bool }) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "fixed_iterations", values.fixed_iterations);
    return options.createModule();
}

fn addBenchIrGate(b: *std.Build, config: struct {
    valgrind_target: std.Build.ResolvedTarget,
    gooey_options: *std.Build.Module,
    linux_backend: LinuxBackend,
    test_step: *std.Build.Step,
}) void {
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/json_writer.zig"),
        .target = config.valgrind_target,
        .optimize = .fast,
        .valgrind = true,
    });
    bench_mod.addImport("bench_options", benchOptionsModule(b, .{ .fixed_iterations = true }));

    const gooey_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = config.valgrind_target,
        .optimize = .fast,
        .valgrind = true,
    });
    gooey_mod.addImport("gooey_build_options", config.gooey_options);
    linkLinuxGooeyLibraries(gooey_mod, config.linux_backend);

    const build_step = b.step("bench-ir-build", "Build the benchmarks for the Cachegrind gate");
    const harnesses = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "layout-bench", .source = "src/layout/benchmarks.zig" },
        .{ .name = "core-bench", .source = "src/core/benchmarks.zig" },
        .{ .name = "text-bench", .source = "src/text/benchmarks.zig" },
        .{ .name = "accessibility-bench", .source = "src/accessibility/benchmarks.zig" },
    };
    for (harnesses) |harness| {
        const exe = b.addExecutable(.{
            .name = harness.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(harness.source),
                .target = config.valgrind_target,
                .optimize = .fast,
                .valgrind = true,
                .imports = &.{
                    .{ .name = "gooey", .module = gooey_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });
        linkLinuxLibraries(exe, config.linux_backend);
        const install = b.addInstallArtifact(exe, .{
            .dest_dir = .{ .override = .{ .custom = "bench-ir" } },
        });
        build_step.dependOn(&install.step);
    }

    const gate_exe = b.addExecutable(.{
        .name = "bench-ir-gate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench/cachegrind_gate.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const gate_run = b.addRunArtifact(gate_exe);
    gate_run.addPassthruArgs();
    b.step(
        "bench-ir-gate",
        "Compare instruction counts: zig build bench-ir-gate -- --base <dir> --head <dir>",
    ).dependOn(&gate_run.step);

    const gate_tests = b.addTest(.{ .root_module = gate_exe.root_module });
    config.test_step.dependOn(&b.addRunArtifact(gate_tests).step);
}

fn linkMacosFrameworks(mod: *std.Build.Module) void {
    mod.linkFramework("AppKit", .{});
    mod.linkFramework("Foundation", .{});
    mod.linkFramework("Metal", .{});
    mod.linkFramework("QuartzCore", .{});
    mod.linkFramework("CoreFoundation", .{});
    mod.linkFramework("CoreText", .{});
    mod.linkFramework("CoreGraphics", .{});
    mod.linkFramework("CoreVideo", .{});
    mod.linkFramework("CoreMedia", .{});
    mod.linkFramework("AVFoundation", .{});
    mod.link_libc = true;
}

fn linkLinuxGooeyLibraries(mod: *std.Build.Module, linux_backend: LinuxBackend) void {
    linkLinuxBackendLibraries(mod, linux_backend);
    mod.linkSystemLibrary("freetype", .{});
    mod.linkSystemLibrary("harfbuzz", .{});
    mod.linkSystemLibrary("fontconfig", .{});
    mod.linkSystemLibrary("png", .{});
    mod.linkSystemLibrary("dbus-1", .{});
    mod.link_libc = true;
}

fn linkLinuxLibraries(step: *std.Build.Step.Compile, linux_backend: LinuxBackend) void {
    const mod = step.root_module;
    linkLinuxBackendLibraries(mod, linux_backend);
    mod.linkSystemLibrary("freetype", .{});
    mod.linkSystemLibrary("harfbuzz", .{});
    mod.linkSystemLibrary("fontconfig", .{});
    mod.linkSystemLibrary("png", .{});
    mod.linkSystemLibrary("dbus-1", .{});
    mod.link_libc = true;
}

fn linkLinuxBackendLibraries(mod: *std.Build.Module, linux_backend: LinuxBackend) void {
    switch (linux_backend) {
        .wayland_vulkan => {
            mod.linkSystemLibrary("vulkan", .{});
            linkWaylandLibraries(mod);
        },
        .wayland_cpu => linkWaylandLibraries(mod),
        .fbdev, .eve => {},
    }
}

fn linkWaylandLibraries(mod: *std.Build.Module) void {
    mod.linkSystemLibrary("wayland-client", .{});
    mod.linkSystemLibrary("wayland-cursor", .{});
}

const GoldensWiring = struct {
    objc: ?*std.Build.Module = null,
    linux_backend: ?LinuxBackend = null,
    compile_dependency: ?*std.Build.Step = null,
};

fn add_chat_simulation(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    wiring: GoldensWiring,
    goldens_imports: []const std.Build.Module.Import,
    test_step: *std.Build.Step,
) void {
    const simulation = b.addTest(.{
        .name = "chat-simulation",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/examples/chat_simulation.zig"),
            .target = target,
            .optimize = optimize,
            .imports = goldens_imports,
        }),
    });
    const options = b.addOptions();
    options.addOption(?u64, "seed", b.option(u64, "simulation-seed", "Replay chat inputs"));
    simulation.root_module.addOptions("simulation_options", options);
    if (wiring.compile_dependency) |dependency| simulation.step.dependOn(dependency);
    const replay = b.addRunArtifact(simulation);
    b.step("simulate-chat", "Replay Fieldnotes headlessly").dependOn(&replay.step);
    test_step.dependOn(&replay.step);

    const invalid = b.addTest(.{
        .name = "invalid-simulation-key",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/invalid_simulation_key.zig"),
            .target = target,
            .optimize = optimize,
            .imports = goldens_imports,
        }),
    });
    if (wiring.compile_dependency) |dependency| invalid.step.dependOn(dependency);
    invalid.expect_errors = .{ .contains = "unknown simulation key" };
    test_step.dependOn(&invalid.step);
}

fn addGoldens(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    wiring: GoldensWiring,
    test_step: *std.Build.Step,
) void {
    const goldens_imports = goldensImports(b, target, optimize, wiring);
    add_chat_simulation(b, target, optimize, wiring, goldens_imports, test_step);

    const tests = b.addTest(.{
        .name = "goldens-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/goldens/goldens_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = goldens_imports,
        }),
    });
    const capture = b.addExecutable(.{
        .name = "goldens-capture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/goldens/capture.zig"),
            .target = target,
            .optimize = optimize,
            .imports = goldens_imports,
        }),
    });
    const vopr_tests = b.addTest(.{
        .name = "vopr-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/vopr.zig"),
            .target = target,
            .optimize = optimize,
            .imports = goldens_imports,
        }),
    });
    const vopr = b.addExecutable(.{
        .name = "vopr",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/vopr.zig"),
            .target = target,
            .optimize = optimize,
            .imports = goldens_imports,
        }),
    });
    if (wiring.compile_dependency) |dependency| {
        tests.step.dependOn(dependency);
        capture.step.dependOn(dependency);
        vopr_tests.step.dependOn(dependency);
        vopr.step.dependOn(dependency);
    }
    const run_tests = b.addRunArtifact(tests);
    run_tests.setCwd(b.path("."));
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&b.addRunArtifact(vopr_tests).step);

    addJobsMainThreadTests(b, target, optimize, wiring, test_step);

    const run_capture = b.addRunArtifact(capture);
    run_capture.setCwd(b.path("."));
    b.step("goldens", "Rewrite the golden files in src/testing/goldens").dependOn(&run_capture.step);

    const run_vopr = b.addRunArtifact(vopr);
    run_vopr.addPassthruArgs();
    const vopr_description = "Simulate an example app for one seed: vopr -- " ++
        "[--app NAME] [seed] [--steps N] [--verbose]";
    b.step("vopr", vopr_description).dependOn(&run_vopr.step);

    addVoprSoak(b, target, wiring, test_step);
    addVoprCoverage(b, target, wiring);
}

fn addVoprCoverage(b: *std.Build, target: std.Build.ResolvedTarget, wiring: GoldensWiring) void {
    const vopr = b.addExecutable(.{
        .name = "vopr-llvm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/vopr.zig"),
            .target = target,
            .optimize = .debug,
            .imports = goldensImports(b, target, .debug, wiring),
        }),
        .use_llvm = true,
    });
    if (wiring.compile_dependency) |dependency| vopr.step.dependOn(dependency);
    const install = b.addInstallArtifact(vopr, .{});
    b.step("vopr-llvm", "Install a Debug, LLVM-built VOPR for kcov").dependOn(&install.step);
}

fn addJobsMainThreadTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    wiring: GoldensWiring,
    test_step: *std.Build.Step,
) void {
    const single_threaded_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    single_threaded_mod.addImport("gooey_build_options", gooeyBuildOptionsModule(b, .{
        .linux_backend = wiring.linux_backend orelse .wayland_vulkan,
        .text_backend = .synthetic,
    }));
    if (wiring.objc) |objc_mod| {
        single_threaded_mod.addImport("objc", objc_mod);
        linkMacosFrameworks(single_threaded_mod);
    }
    if (wiring.linux_backend) |linux_backend| {
        linkLinuxGooeyLibraries(single_threaded_mod, linux_backend);
    }
    const main_thread_tests = b.addTest(.{
        .name = "jobs-main-thread-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/goldens/jobs_main_thread_checks.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .imports = &.{.{ .name = "gooey", .module = single_threaded_mod }},
        }),
    });
    if (wiring.compile_dependency) |dependency| main_thread_tests.step.dependOn(dependency);
    test_step.dependOn(&b.addRunArtifact(main_thread_tests).step);
}

fn addVoprGate(b: *std.Build, vopr: *std.Build.Step.Compile) void {
    const coverage = @import("src/testing/vopr_coverage.zig");
    const Workload = @import("src/testing/vopr_workload.zig").Workload;
    const gate = b.step("vopr-gate", "Require critical transitions in fixed VOPR replays");

    // A successful simulation alone must not turn a coverage miss green.
    const miss = b.addRunArtifact(vopr);
    miss.addArgs(&.{ "--app", "dynamic_counters", "1", "--require-coverage" });
    miss.expectExitCode(1);
    miss.expectStdErrMatch("dynamic_counters seed 1 passed: 12000 steps");
    miss.expectStdErrMatch("coverage: dynamic_counters seed 1 presses_stale=0, minimum=1");

    // Keep only one pair of simulated applications resident at a time.
    var previous = &miss.step;
    for (std.enums.values(Workload)) |workload| {
        const run = b.addRunArtifact(vopr);
        run.addArgs(&.{
            "--app",              @tagName(workload), b.fmt("{d}", .{coverage.seed(workload)}),
            "--require-coverage",
        });
        run.step.dependOn(previous);
        previous = &run.step;
    }
    gate.dependOn(previous);
}

fn addVoprSoak(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    wiring: GoldensWiring,
    test_step: *std.Build.Step,
) void {
    const vopr = b.addExecutable(.{
        .name = "vopr-safe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/vopr.zig"),
            .target = target,
            .optimize = .safe,
            .imports = goldensImports(b, target, .safe, wiring),
        }),
    });
    if (wiring.compile_dependency) |dependency| vopr.step.dependOn(dependency);
    addVoprGate(b, vopr);
    const reduce = b.addRunArtifact(vopr);
    reduce.addArg("--reduce");
    reduce.addPassthruArgs();
    reduce.has_side_effects = true;
    b.step("vopr-reduce", "Shrink a failing seed: vopr-reduce -- --app NAME SEED [--steps N]")
        .dependOn(&reduce.step);
    const soak = b.addExecutable(.{
        .name = "vopr-soak",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/vopr_soak.zig"),
            .target = target,
            .optimize = .safe,
        }),
    });
    const run_soak = b.addRunArtifact(soak);
    run_soak.addArtifactArg(vopr);
    run_soak.addPassthruArgs();
    run_soak.setCwd(b.path("."));
    run_soak.has_side_effects = true;
    const description = "Run the VOPR on random seeds: vopr-soak -- " ++
        "[--app NAME|all] [--hours H | --minutes M] [--seeds N] [--jobs N] [--out DIR]";
    b.step("vopr-soak", description).dependOn(&run_soak.step);
    addVoprSoakChecks(b, target, soak, test_step);
}

/// Runs the soak against stand-in children that always pass or always fail: a passing
/// soak exits 0, a failing one exits 1 and names each seed's replay, and an unknown
/// workload is refused before any seed runs.
fn addVoprSoakChecks(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    soak: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
) void {
    const report_tests = b.addTest(.{ .root_module = soak.root_module });
    test_step.dependOn(&b.addRunArtifact(report_tests).step);

    const seed_count = "3";
    for ([_]bool{ false, true }) |fails| {
        const child_options = b.addOptions();
        child_options.addOption(bool, "fails", fails);
        const child = b.addExecutable(.{
            .name = if (fails) "vopr-soak-child-fails" else "vopr-soak-child-passes",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/testing/vopr_soak_child.zig"),
                .target = target,
                .optimize = .safe,
                .imports = &.{.{
                    .name = "vopr_soak_child_options",
                    .module = child_options.createModule(),
                }},
            }),
        });
        const run = b.addRunArtifact(soak);
        run.addArtifactArg(child);
        run.addArgs(&.{ "--app", if (fails) "all" else "actions" });
        run.addArgs(&.{ "--seeds", seed_count, "--jobs", "2", "--out" });
        _ = run.addOutputDirectoryArg("vopr-soak");
        if (fails) {
            run.expectExitCode(1);
            run.expectStdErrMatch("0 seeds passed, " ++ seed_count ++ " failed, done");
            const replay = "replay: zig build vopr -Doptimize=safe -- --app ";
            run.expectStdErrMatch(replay ++ "todo ");
            run.expectStdErrMatch(replay ++ "drag_drop ");
            run.expectStdErrMatch(replay ++ "virtual_list ");
        } else {
            run.expectExitCode(0);
            run.expectStdErrMatch(seed_count ++ " seeds passed, 0 failed, done");
        }
        test_step.dependOn(&run.step);
    }
    const unknown = b.addRunArtifact(soak);
    unknown.addArgs(&.{ "no-such-vopr", "--app", "todoo", "--seeds", "1", "--out" });
    _ = unknown.addOutputDirectoryArg("vopr-soak");
    unknown.expectExitCode(1);
    unknown.expectStdErrMatch("workloads: todo drag_drop");
    test_step.dependOn(&unknown.step);
}

fn goldensImports(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    wiring: GoldensWiring,
) []const std.Build.Module.Import {
    const gooey_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    gooey_mod.addImport("gooey_build_options", gooeyBuildOptionsModule(b, .{
        .linux_backend = wiring.linux_backend orelse .wayland_vulkan,
        .text_backend = .synthetic,
    }));
    if (wiring.objc) |objc_mod| {
        gooey_mod.addImport("objc", objc_mod);
        linkMacosFrameworks(gooey_mod);
    }
    if (wiring.linux_backend) |linux_backend| linkLinuxGooeyLibraries(gooey_mod, linux_backend);

    const components_mod = b.createModule(.{
        .root_source_file = b.path("components/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gooey", .module = gooey_mod }},
    });
    const example_imports: []const std.Build.Module.Import = &.{
        .{ .name = "gooey", .module = gooey_mod },
        .{ .name = "gooey-components", .module = components_mod },
    };
    const counter_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/counter.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const todo_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/todo.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const actions_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/actions.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const accessible_form_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/accessible_form.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const code_editor_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/code_editor.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const nested_overlay_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/nested_overlay.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const virtual_list_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/virtual_list_example.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const data_table_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/data_table_example.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const grid_layout_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/grid_layout.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const text_truncation_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/text_truncation.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const shaders_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/shaders.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const charts_mod = b.createModule(.{
        .root_source_file = b.path("charts/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gooey", .module = gooey_mod }},
    });
    const dashboard_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/dashboard.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gooey", .module = gooey_mod },
            .{ .name = "gooey-charts", .module = charts_mod },
        },
    });
    const lucide_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/lucide_demo.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const images_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/images.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const animation_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/animation.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const dynamic_counters_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/dynamic_counters.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const splitter_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/splitter.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const context_menu_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/context_menu.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const drag_drop_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/drag_drop.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const background_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/background.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const text_area_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/text_area.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const core_file_dialog_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/core_file_dialog.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const openui_mod = b.createModule(.{
        .root_source_file = b.path("openui/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gooey", .module = gooey_mod }},
    });
    const chat_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/chat.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    chat_mod.addImport("gooey-openui", openui_mod);
    const components_example_mod = b.createModule(.{
        .root_source_file = b.path("src/examples/components.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const vopr_invariants_mod = b.createModule(.{
        .root_source_file = b.path("src/testing/vopr_invariants.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gooey", .module = gooey_mod }},
    });
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "vopr_invariants", .module = vopr_invariants_mod },
        .{ .name = "gooey-openui", .module = openui_mod },
        .{ .name = "chat_example", .module = chat_mod },
        .{ .name = "components_example", .module = components_example_mod },
        .{ .name = "accessible_form_example", .module = accessible_form_mod },
        .{ .name = "background_example", .module = background_mod },
        .{ .name = "actions_example", .module = actions_mod },
        .{ .name = "animation_example", .module = animation_mod },
        .{ .name = "code_editor_example", .module = code_editor_mod },
        .{ .name = "data_table_example", .module = data_table_mod },
        .{ .name = "dashboard_example", .module = dashboard_mod },
        .{ .name = "dynamic_counters_example", .module = dynamic_counters_mod },
        .{ .name = "grid_layout_example", .module = grid_layout_mod },
        .{ .name = "text_truncation_example", .module = text_truncation_mod },
        .{ .name = "shaders_example", .module = shaders_mod },
        .{ .name = "gooey", .module = gooey_mod },
        .{ .name = "gooey-components", .module = components_mod },
        .{ .name = "counter_example", .module = counter_mod },
        .{ .name = "drag_drop_example", .module = drag_drop_mod },
        .{ .name = "images_example", .module = images_mod },
        .{ .name = "lucide_example", .module = lucide_mod },
        .{ .name = "nested_overlay_example", .module = nested_overlay_mod },
        .{ .name = "splitter_example", .module = splitter_mod },
        .{ .name = "text_area_example", .module = text_area_mod },
        .{ .name = "context_menu_example", .module = context_menu_mod },
        .{ .name = "core_file_dialog_example", .module = core_file_dialog_mod },
        .{ .name = "todo_example", .module = todo_mod },
        .{ .name = "virtual_list_example", .module = virtual_list_mod },
    }) catch @panic("OOM");
}

const GooeyBuildOptions = struct {
    linux_backend: LinuxBackend = .wayland_vulkan,
    text_backend: TextBackend = .platform,
    windows_renderer: WindowsRenderer = .vulkan,
    frame_trace: FrameTrace = .off,
    frame_trace_seconds: u32 = 30,
    gpu_timing: bool = false,
    eve: EveOptions = .default,
};

fn fitsEveChip(name: []const u8) bool {
    std.debug.assert(name.len > 0);
    const board_demos = [_][]const u8{ "counter", "logo" };
    for (board_demos) |board_demo| {
        if (std.mem.eql(u8, name, board_demo)) return true;
    }
    return false;
}

const EveOptions = struct {
    device: []const u8,
    spi_hz: u32,

    const default = EveOptions{ .device = "/dev/spidev1.0", .spi_hz = 10_000_000 };
};

fn gooeyBuildOptionsModule(b: *std.Build, choices: GooeyBuildOptions) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(LinuxBackend, "linux_backend", choices.linux_backend);
    options.addOption(TextBackend, "text_backend", choices.text_backend);
    options.addOption(WindowsRenderer, "windows_renderer", choices.windows_renderer);
    options.addOption(FrameTrace, "frame_trace", choices.frame_trace);
    options.addOption(u32, "frame_trace_seconds", choices.frame_trace_seconds);
    options.addOption(bool, "gpu_timing", choices.gpu_timing);
    options.addOption([]const u8, "eve_device", choices.eve.device);
    options.addOption(u32, "eve_spi_hz", choices.eve.spi_hz);
    return options.createModule();
}

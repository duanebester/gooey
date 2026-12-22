const std = @import("std");
const builtin = @import("builtin");
const limits_mod = @import("limits.zig");
const handler_mod = @import("handler.zig");
const element = @import("element.zig");
const window_mod = @import("window.zig");
const tick_mod = @import("tick.zig");
const debugger = @import("debugger.zig");
const tree_dump = @import("tree_dump.zig");
const lifecycle = @import("lifecycle.zig");
const cx_mod = @import("cx.zig");
const keymap_mod = @import("keymap.zig");
const keymaps = @import("keymaps.zig");
const app_resources = @import("app_resources.zig");
const text_mod = @import("../text/mod.zig");
const web_host = @import("../platform/web/core_host.zig");
const entities_mod = @import("entities.zig");
const text_engine = @import("text_engine.zig");
const jobs_mod = @import("jobs.zig");
const images = @import("images.zig");
const shader_mod = @import("shader.zig");
const menu_mod = @import("menu.zig");

const assert = std.debug.assert;

pub const ResourceLimits = limits_mod.ResourceLimits;
pub const FontLimits = limits_mod.FontLimits;
pub const FontSource = text_mod.TextSystem.FaceSource;
pub const Theme = element.Theme;
pub const TitleBar = @import("events.zig").TitleBar;
pub const Effects = handler_mod.Effects;
pub const Window = window_mod.Window;
pub const Cx = cx_mod.Cx;

pub const Init = struct {
    io: std.Io,
    environ: *const std.process.Environ.Map,
};

const environ_empty: std.process.Environ.Map = .{
    .array_hash_map = .empty,
    .allocator = std.mem.Allocator.failing,
};

pub const Binding = keymap_mod.Binding;

pub fn Config(comptime State: type) type {
    return struct {
        title: []const u8,
        width: u32,
        height: u32,
        limits: ResourceLimits,
        theme: *const Theme = &Theme.light,
        /// Shown instead of `theme` while the system is in dark mode, until a handler calls
        /// `effects.setTheme`. Null shows `theme` always.
        dark_theme: ?*const Theme = null,
        /// The app's bindings. They follow `keymaps.text_default`, which every app has, so they
        /// win over it; bind `actions.Unbind` to remove a default.
        keymap: []const Binding = &.{},
        entities: []const type = &.{},
        fonts: Fonts = .{},
        title_bar: TitleBar = .standard,
        min_width: u32 = 0,
        min_height: u32 = 0,
        jobs: []const type = &.{},
        shaders: []const type = &.{},
        /// Menu-bar menus after the app menu, which the framework adds (macOS only).
        menus: []const menu_mod.Item(State) = &.{.edit},
        /// Window kinds `effects.openWindow` opens beside the main window (macOS only).
        /// Each declares `title`, `width`, `height`, and `render(cx)`; together they share
        /// `limits.window.count_max - 1` slots.
        windows: []const type = &.{},
        on_init: ?*const fn (state: *State, init: Init, effects: *Effects) void = null,
        on_deinit: ?*const fn (state: *State) void = null,
    };
}

pub const Fonts = struct {
    name: ?[]const u8 = null,
    size: ?f32 = null,
    mono: ?FontSource = null,
};

fn fontSize(comptime State: type, comptime config: Config(State)) f32 {
    return config.fonts.size orelse @floatFromInt(config.theme.font_size_base);
}

/// A color read with `.app` must exist in both themes, or the app would panic only for users
/// whose system is set the other way.
fn checkThemes(comptime State: type, comptime config: Config(State)) void {
    comptime {
        const dark = config.dark_theme orelse return;
        const light_hash = if (config.theme.app_colors) |colors| colors.enum_hash else null;
        const dark_hash = if (dark.app_colors) |colors| colors.enum_hash else null;
        if (light_hash != dark_hash) {
            @compileError("gooey.App: theme and dark_theme need app_colors from the same enum");
        }
    }
}

fn checkFonts(comptime State: type, comptime config: Config(State)) void {
    comptime {
        const size = fontSize(State, config);
        if (!(size > 0 and size < 1000)) {
            @compileError("gooey.App: fonts.size must be in (0, 1000) points");
        }
        if (config.fonts.name) |name| {
            if (name.len == 0) {
                @compileError("gooey.App: fonts.name is empty; use null for sans-serif");
            }
            if (name.len > text_mod.TextSystem.family_name_bytes_max) {
                @compileError("gooey.App: fonts.name names a family longer than 255 bytes");
            }
        }
        const mono_faces = config.limits.text.fonts.mono_variants.len;
        if (config.fonts.mono != null and mono_faces == 0) {
            @compileError("gooey.App: fonts.mono is set but limits.text.fonts.mono_variants " ++
                "is empty; list the mono variants to load there");
        }
        if (config.fonts.mono == null and mono_faces > 0) {
            @compileError("gooey.App: limits.text.fonts.mono_variants reserves faces but " ++
                "fonts.mono is null");
        }
    }
}

fn checkMinSize(comptime State: type, comptime config: Config(State)) void {
    comptime {
        const window = config.limits.window;
        if (config.min_width > config.width) {
            @compileError(std.fmt.comptimePrint("gooey.App: min_width {d} is above " ++
                "width {d}", .{ config.min_width, config.width }));
        }
        if (config.min_height > config.height) {
            @compileError(std.fmt.comptimePrint("gooey.App: min_height {d} is above " ++
                "height {d}", .{ config.min_height, config.height }));
        }
        if (config.min_width > window.framebuffer_width_max) {
            @compileError(std.fmt.comptimePrint("gooey.App: min_width {d} is above " ++
                "ResourceLimits.window.framebuffer_width_max {d}", .{
                config.min_width,
                window.framebuffer_width_max,
            }));
        }
        if (config.min_height > window.framebuffer_height_max) {
            @compileError(std.fmt.comptimePrint("gooey.App: min_height {d} is above " ++
                "ResourceLimits.window.framebuffer_height_max {d}", .{
                config.min_height,
                window.framebuffer_height_max,
            }));
        }
    }
}

fn checkJobs(comptime types: []const type, comptime limits: *const ResourceLimits) void {
    comptime {
        for (types, 0..) |T, index| {
            jobs_mod.checkSpec(T);
            const name = @typeName(T);
            if (@sizeOf(T.Input) > limits.events.job_input_bytes_max) {
                @compileError(std.fmt.comptimePrint("gooey.App: job {s}'s Input is {d} " ++
                    "bytes, above ResourceLimits.events.job_input_bytes_max {d}", .{
                    name,
                    @sizeOf(T.Input),
                    limits.events.job_input_bytes_max,
                }));
            }
            if (@sizeOf(T.Result) > limits.events.job_result_bytes_max) {
                @compileError(std.fmt.comptimePrint("gooey.App: job {s}'s Result is {d} " ++
                    "bytes, above ResourceLimits.events.job_result_bytes_max {d}", .{
                    name,
                    @sizeOf(T.Result),
                    limits.events.job_result_bytes_max,
                }));
            }
            if (T.posts_max > limits.events.job_result_count_max) {
                @compileError(std.fmt.comptimePrint("gooey.App: job {s}'s posts_max is {d}, " ++
                    "above ResourceLimits.events.job_result_count_max {d}: on the main " ++
                    "thread one run could never start", .{
                    name,
                    T.posts_max,
                    limits.events.job_result_count_max,
                }));
            }
            for (types[0..index]) |Earlier| {
                if (Earlier == T) {
                    @compileError("gooey.App: job type " ++ name ++ " is listed twice");
                }
            }
        }
    }
}

const engine_pool_count_max: u32 = 3;

fn checkEntities(comptime State: type, comptime types: []const type) void {
    comptime {
        if (types.len + engine_pool_count_max > handler_mod.entity_pool_count_max) {
            @compileError("gooey.App: more entity types than entity_pool_count_max " ++
                "allows beside the text-engine pools");
        }
        for (types, 0..) |T, index| {
            const name = @typeName(T);
            if (@typeInfo(T) != .@"struct") {
                @compileError("gooey.App: entity type " ++ name ++ " is not a struct");
            }
            if (T == State) @compileError("gooey.App: the root State cannot be an entity");
            if (T == text_engine.InputEngine or T == text_engine.AreaEngine or
                T == text_engine.EditorEngine)
            {
                @compileError("gooey.App: " ++ name ++ " is a text engine, not an entity");
            }
            if (@alignOf(T) > entities_mod.value_alignment) {
                @compileError("gooey.App: entity type " ++ name ++ " needs alignment above 16");
            }
            for (types[0..index]) |Earlier| {
                if (Earlier == T) {
                    @compileError("gooey.App: entity type " ++ name ++ " is listed twice");
                }
            }
        }
    }
}

fn checkWindows(comptime types: []const type, comptime limits: *const ResourceLimits) void {
    comptime {
        if (types.len > 0 and limits.window.count_max < 2) {
            @compileError("gooey.App: Config.windows declares window kinds but " ++
                "ResourceLimits.window.count_max is 1; raise it to the most windows open " ++
                "at once, the main window included");
        }
        if (types.len >= std.math.maxInt(u8)) @compileError("gooey.App: too many window kinds");
        for (types, 0..) |T, index| {
            const name = @typeName(T);
            for (.{ "title", "width", "height", "render" }) |decl| {
                if (!@hasDecl(T, decl)) @compileError("gooey.App: window kind " ++ name ++
                    " lacks pub " ++ decl ++ "; declare title, width, height, and render");
            }
            const title: []const u8 = T.title;
            if (title.len == 0 or title.len > 255) {
                @compileError("gooey.App: window kind " ++ name ++ "'s title is empty or " ++
                    "above 255 bytes");
            }
            if (T.width == 0 or T.height == 0) {
                @compileError("gooey.App: window kind " ++ name ++ " has a zero size");
            }
            if (T.width > limits.window.framebuffer_width_max or
                T.height > limits.window.framebuffer_height_max)
            {
                @compileError("gooey.App: window kind " ++ name ++ " is larger than " ++
                    "ResourceLimits.window's framebuffer");
            }
            for (types[0..index]) |Earlier| {
                if (Earlier == T) @compileError("gooey.App: window kind " ++ name ++
                    " is listed twice");
            }
        }
    }
}

/// A declared window kind's title and size, for the host that opens it.
pub const WindowKind = struct { title: [:0]const u8, width: u32, height: u32 };

fn hostBackend() shader_mod.Backend {
    return switch (builtin.os.tag) {
        .macos, .ios => .metal,
        .linux => switch (@import("../platform/linux_backend.zig").selected) {
            .wayland_vulkan => .vulkan,
            .wayland_cpu, .fbdev => .cpu,
            .eve => .eve,
        },
        .windows => switch (@import("../platform/windows/renderer.zig").selected) {
            .vulkan => .vulkan,
            .dx11 => .d3d11,
        },
        else => unreachable,
    };
}

pub fn App(
    comptime State: type,
    comptime render_fn: fn (cx: *Cx) void,
    comptime config: Config(State),
) type {
    comptime {
        if (config.limits.check()) |violation| @compileError(violation.describe());
        if (debugger.withHeadroom(&config.limits).check()) |violation| {
            @compileError(std.fmt.comptimePrint("the budget must leave the debugger " ++
                "overlay's headroom ({d} quads, {d} glyphs, {d} paint records) below the " ++
                "framework ceilings; Debug and ReleaseSafe reserve it on top of the app's " ++
                "limits, so `.ceiling` leaves no room for the overlay: {s}", .{
                debugger.overlay_quad_count_max,
                debugger.overlay_glyph_count_max,
                debugger.overlay_paint_record_count_max,
                violation.describe(),
            }));
        }
        checkEntities(State, config.entities);
        checkJobs(config.jobs, &config.limits);
        checkWindows(config.windows, &config.limits);
        shader_mod.checkList(config.shaders, &config.limits.paint);
        assert(config.width > 0);
        assert(config.height > 0);
        checkFonts(State, config);
        checkThemes(State, config);
        checkMinSize(State, config);
    }
    return struct {
        guard: lifecycle.LifecycleGuard,
        state: State,
        store: handler_mod.Store,
        store_pools: [store_pool_count]handler_mod.EntityPool,
        entity_pools: [config.entities.len]entities_mod.Pool,
        resources: app_resources.AppResources,
        window: Window,
        /// Reserved slots for windows past the main one, each with its own store over the
        /// shared entity pools.
        extra_windows: [extra_window_count]Window,
        extra_stores: [extra_window_count]handler_mod.Store,
        extra_store_pools: [extra_window_count][store_pool_count]handler_mod.EntityPool,
        process: Init,
        job_type_ids: [config.jobs.len]usize,

        const Self = @This();

        pub const extra_window_count: u32 = config.limits.window.count_max - 1;
        const store_pool_count = config.entities.len + engine_pool_count_max;
        pub const window_count: u32 = config.limits.window.count_max;

        pub const window_kinds: [config.windows.len]WindowKind = blk: {
            var kinds: [config.windows.len]WindowKind = undefined;
            for (config.windows, 0..) |T, index| kinds[index] = .{
                .title = T.title ++ "",
                .width = T.width,
                .height = T.height,
            };
            break :blk kinds;
        };

        comptime {
            // Every platform checks the menus against the budget, not only macOS.
            _ = menu_table;
            if (builtin.cpu.arch.isWasm()) {
                shader_mod.requireSources(config.shaders, .webgpu);
                _ = web_host.Exports(Self);
            }
        }

        pub const limits = config.limits;
        pub const limits_reserved = debugger.reservedLimits(&config.limits);
        pub const title = config.title;
        pub const theme = config.theme;
        pub const follows_system_theme = config.dark_theme != null;
        pub const title_bar = config.title_bar;
        pub const min_width = config.min_width;
        pub const min_height = config.min_height;
        pub const width = config.width;
        pub const height = config.height;
        pub const font_limits = config.limits.text.fonts;
        // An app that lists only its own shortcuts must not lose Backspace in its text fields,
        // so the defaults are always present. Without a text field no box handles their
        // actions, and the keys reach `on_key`.
        pub const keymap = keymap_mod.compileBoth(keymaps.text_default ++ config.keymap);
        pub const shaders = shader_mod.specList(config.shaders);
        pub const menu_table = menu_mod.table(
            State,
            config.title,
            config.menus,
            keymap.mac,
            &config.limits.menu,
        );

        pub fn render(cx: *Cx) void {
            render_fn(cx);
        }

        /// Builds a window of `kind`: `window_mod.kind_main` or 1 + a `Config.windows` index.
        pub fn renderKind(kind: u8, cx: *Cx) void {
            assert(kind <= config.windows.len);
            if (kind == window_mod.kind_main) return render_fn(cx);
            inline for (config.windows, 1..) |T, index| {
                if (kind == index) return T.render(cx);
            }
            unreachable;
        }

        /// The kind `effects.openWindow(T)` names; panics for a type not in Config.windows.
        pub fn windowKindOf(type_id: usize) u8 {
            assert(type_id != 0);
            inline for (config.windows, 1..) |T, index| {
                if (handler_mod.typeId(T) == type_id) return index;
            }
            std.debug.panic("effects.openWindow({s}): not in Config.windows", .{
                handler_mod.typeName(type_id),
            });
        }

        /// Window slot `index`: 0 is the main window, 1 and up the reserved extra windows.
        pub fn coreWindow(self: *Self, index: u32) *Window {
            assert(index < window_count);
            if (index == 0) return &self.window;
            if (comptime extra_window_count == 0) unreachable;
            return &self.extra_windows[index - 1];
        }

        pub const HeadlessOptions = struct {
            scale_factor: f32,
            image_decodes: images.Mode = .worker,
            job_runs: jobs_mod.Mode = .host,
        };

        pub noinline fn initHeadless(
            self: *Self,
            backing: std.mem.Allocator,
            io: std.Io,
            options: HeadlessOptions,
        ) !void {
            assert(options.scale_factor > 0);
            self.process = .{ .io = io, .environ = &environ_empty };
            self.beginInit(backing);
            try self.initCoreWith(io, &options);
            self.finishInit();
        }

        pub fn main(init: std.process.Init) !void {
            if (comptime builtin.cpu.arch.isWasm()) return;
            const host = switch (comptime builtin.os.tag) {
                .macos => @import("../platform/macos/core_host.zig"),
                .ios => @import("../platform/ios/core_host.zig"),
                .linux => switch (@import("../platform/linux_backend.zig").selected) {
                    .wayland_vulkan, .wayland_cpu => @import("../platform/linux/core_host.zig"),
                    .fbdev => @import("../platform/fbdev/core_host.zig"),
                    .eve => @import("../platform/eve/core_host.zig"),
                },
                .windows => @import("../platform/windows/core_host.zig"),
                else => @compileError("gooey.App.main runs on macOS, iOS, Linux, " ++
                    "Windows, and the web"),
            };
            comptime shader_mod.requireSources(config.shaders, hostBackend());
            if (comptime debugger.enabled) {
                if (try tree_dump.run(Self, init)) return;
            }
            const self = try init.gpa.create(Self);
            defer init.gpa.destroy(self);
            self.process = .{ .io = init.io, .environ = init.environ_map };
            try host.run(Self, self, init.gpa, init.io);
        }

        pub fn beginInit(self: *Self, backing: std.mem.Allocator) void {
            self.guard = lifecycle.LifecycleGuard.init(backing);
            assert(self.guard.lifecycle == .initializing);
        }

        pub fn initCore(self: *Self, io: std.Io, scale_factor: f32) !void {
            assert(scale_factor > 0);
            try self.initCoreWith(io, &.{
                .scale_factor = scale_factor,
                .image_decodes = .worker,
                .job_runs = .host,
            });
        }

        fn initCoreWith(self: *Self, io: std.Io, options: *const HeadlessOptions) !void {
            assert(self.guard.lifecycle == .initializing);
            assert(options.scale_factor > 0);
            const scale_factor = options.scale_factor;
            const gpa = self.guard.allocator();
            self.state = .{};
            inline for (config.jobs, 0..) |T, index| {
                self.job_type_ids[index] = handler_mod.typeId(T);
            }
            self.store = handler_mod.Store.init(State, &self.state, &self.store_pools);
            try self.initEntityPools(gpa);
            errdefer self.deinitEntityPools(gpa);
            try self.resources.initOwnedInPlace(gpa, io, scale_factor, .{
                .font_name = config.fonts.name,
                .font_size = fontSize(State, config),
                .text = &config.limits.text,
                .mono = config.fonts.mono,
            }, &config.limits.atlas, window_count);
            errdefer self.resources.deinit();
            try self.initWindow(gpa, &self.window, &self.store, options);
            errdefer window_mod.deinit(&self.window);
            for (0..extra_window_count) |index| {
                errdefer for (self.extra_windows[0..index]) |*done| window_mod.deinit(done);
                const store = &self.extra_stores[index];
                const pools = &self.extra_store_pools[index];
                store.* = handler_mod.Store.init(State, &self.state, pools);
                self.registerEntityPools(store);
                try self.initWindow(gpa, &self.extra_windows[index], store, options);
            }
            assert(self.window.kind == window_mod.kind_main);
        }

        fn initWindow(
            self: *Self,
            gpa: std.mem.Allocator,
            window: *Window,
            store: *handler_mod.Store,
            options: *const HeadlessOptions,
        ) !void {
            assert(store.root_state == @as(*anyopaque, &self.state));
            assert(store.retained == null);
            try window_mod.initInPlace(window, gpa, &.{
                .width = @floatFromInt(config.width),
                .height = @floatFromInt(config.height),
                .scale_factor = options.scale_factor,
                .limits = &config.limits,
                .theme = config.theme,
                .dark_theme = config.dark_theme orelse config.theme,
                .keymap = keymap,
                .store = store,
                .resources = &self.resources,
                .job_types = &self.job_type_ids,
                .shaders = shaders,
                .image_decodes = options.image_decodes,
                .job_runs = options.job_runs,
            });
            assert(window.store == store);
        }

        pub fn setBrowserProcess(self: *Self, io: std.Io) void {
            assert(comptime builtin.cpu.arch.isWasm());
            self.process = .{ .io = io, .environ = &environ_empty };
        }

        pub fn finishInit(self: *Self) void {
            assert(self.guard.lifecycle == .initializing);
            if (config.on_init) |on_init| {
                var effects = Effects.init(null, .root);
                effects.store = &self.store;
                effects.jobs = &self.window.jobs;
                effects.media = &self.window.media;
                on_init(&self.state, self.process, &effects);
                assert(effects.file_dialog == null);
                self.store.freeRemoved();
            }
            self.guard.enterRunning();
            assert(self.guard.lifecycle == .running);
        }

        pub fn deinitHeadless(self: *Self) void {
            self.stop();
            self.deinit();
            assert(self.guard.lifecycle == .deinitializing);
        }

        pub fn stop(self: *Self) void {
            assert(self.guard.lifecycle == .running);
            assert(self.window.phase == .idle);
            self.window.jobs.stop();
            for (&self.extra_windows) |*extra| {
                assert(extra.phase == .idle);
                extra.jobs.stop();
            }
            self.guard.enterDeinitializing();
            if (config.on_deinit) |on_deinit| on_deinit(&self.state);
            assert(self.window.jobs.stopped);
        }

        pub fn deinit(self: *Self) void {
            if (self.guard.lifecycle == .running) std.debug.panic("App.deinit on a " ++
                "running app: call App.stop first, before any teardown frees", .{});
            if (self.guard.lifecycle == .initializing) self.guard.enterDeinitializing();
            assert(self.guard.lifecycle == .deinitializing);
            // Extra windows tear down in reverse of their init order.
            const extras = &self.extra_windows;
            for (0..extra_window_count) |offset| {
                window_mod.deinit(&extras[extras.len - 1 - offset]);
            }
            window_mod.deinit(&self.window);
            self.resources.deinit();
            self.deinitEntityPools(self.guard.allocator());
        }

        fn initEntityPools(self: *Self, gpa: std.mem.Allocator) !void {
            const count = config.limits.entities.count_per_type_max;
            comptime assert(count > 0);
            inline for (config.entities, 0..) |T, index| {
                const pool = &self.entity_pools[index];
                errdefer for (self.entity_pools[0..index]) |*done| done.deinit(gpa);
                const stride: u32 = @sizeOf(T);
                try pool.initInPlace(gpa, @typeName(T), stride, count);
            }
            self.registerEntityPools(&self.store);
            assert(self.store.pool_count == config.entities.len);
        }

        /// Every window's store resolves the same app entity pools.
        fn registerEntityPools(self: *Self, store: *handler_mod.Store) void {
            assert(store.pool_count == 0);
            inline for (config.entities, 0..) |T, index| {
                const pool = &self.entity_pools[index];
                store.registerPool(.{
                    .type_id = handler_mod.typeId(T),
                    .name = pool.name,
                    .base = pool.bytes.ptr,
                    .stride = @sizeOf(T),
                    .generations = pool.generations,
                    .app_pool = pool,
                });
            }
            assert(store.pool_count == config.entities.len);
        }

        fn deinitEntityPools(self: *Self, gpa: std.mem.Allocator) void {
            for (&self.entity_pools) |*pool| pool.deinit(gpa);
        }

        pub fn tick(self: *Self, now_ns: u64) void {
            assert(self.store.root_state == @as(*anyopaque, &self.state));
            assert(self.guard.lifecycle == .running);
            tick_mod.tick(self, &self.window, now_ns);
        }

        /// Whether menu entry `index`'s `checked` reads true; false when it has none.
        pub fn menuCheckedErased(context: *const anyopaque, index: u16) bool {
            const self: *const Self = @ptrCast(@alignCast(context));
            assert(self.guard.lifecycle == .running);
            assert(index < menu_table.entries.len);
            const checked = menu_table.checked[index] orelse return false;
            assert(menu_table.entries[index].checkable);
            return checked(&self.state);
        }

        /// Ticks one window slot's main-thread side; the macOS host runs one per window.
        pub fn tickWindowMainErased(context: *anyopaque, window: *Window, now_ns: u64) void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.guard.lifecycle == .running);
            assert(window.store.root_state == @as(*anyopaque, &self.state));
            _ = tick_mod.tickMain(self, window, now_ns);
        }

        pub fn tickMainErased(context: *anyopaque, now_ns: u64) void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.guard.lifecycle == .running);
            _ = tick_mod.tickMain(self, &self.window, now_ns);
        }
    };
}

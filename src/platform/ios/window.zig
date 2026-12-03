//! The iOS window: a UIWindow on the app's window scene whose root view is a `GooeyMetalView`,
//! a UIView backed by a CAMetalLayer that the shared Metal renderer draws into.
//!
//! The window fills its scene. Its size is in points and its drawable in pixels, at the
//! screen's scale factor, clamped to `ResourceLimits.window` as on macOS. The size is read
//! once at creation: rotation, safe-area insets, and keyboard insets update `size` through
//! a later resize path, the same way macOS's `handleResize` does.

const std = @import("std");
const objc = @import("objc");
const geometry = @import("../../geometry/geometry.zig");
const backend = @import("../../core/backend.zig");
const limits_mod = @import("../../core/limits.zig");
const shader_mod = @import("../../core/shader.zig");
const metal = @import("../macos/metal/metal.zig");
const metal_host = @import("../macos/metal_host.zig");
const platform = @import("platform.zig");
const uikit = @import("uikit.zig");

const assert = std.debug.assert;

pub const Window = struct {
    allocator: std.mem.Allocator,
    ui_window: objc.Object,
    view: objc.Object,
    metal_layer: objc.Object,
    renderer: metal.Renderer,
    /// Logical size in points.
    size: geometry.Size(f64),
    /// Pixels per point of the scene's screen.
    scale_factor: f64,

    pub const Options = struct {
        limits: limits_mod.ResourceLimits,
        shaders: []const *const shader_mod.Spec,
    };

    /// Creates the window on `scene`, a connecting UIWindowScene, and makes it key and
    /// visible. The renderer's storage is reserved here, during initialization.
    pub fn init(
        allocator: std.mem.Allocator,
        scene: objc.Object,
        options: *const Options,
    ) !*Window {
        assert(scene.value != null);
        assert(options.limits.window.count_max >= 1);
        const self = try allocator.create(Window);
        errdefer allocator.destroy(self);

        self.allocator = allocator;
        try self.createViews(scene);
        errdefer self.releaseViews();

        var render_limits = backend.RenderLimits.fromResourceLimits(&options.limits);
        render_limits.shaders = options.shaders;
        const viewport = metal_host.framebufferViewport(.{
            .width = self.size.width,
            .height = self.size.height,
            .scale_factor = self.scale_factor,
        }, &render_limits.window);
        try self.renderer.initInPlace(&.{
            .native = self.metal_layer.value,
            .size_px = viewport.size_px,
            .scale_factor = viewport.scale_factor,
        }, &render_limits);

        self.ui_window.msgSend(void, "makeKeyAndVisible", .{});
        assert(self.size.width >= 1);
        assert(self.size.height >= 1);
        return self;
    }

    fn createViews(self: *Window, scene: objc.Object) !void {
        assert(scene.value != null);
        const UIWindow = objc.getClass("UIWindow") orelse return error.ClassNotFound;
        const window = UIWindow.msgSend(objc.Object, "alloc", .{})
            .msgSend(objc.Object, "initWithWindowScene:", .{scene.value});
        if (window.value == null) return error.WindowCreationFailed;
        errdefer window.release();

        const screen = scene.msgSend(objc.Object, "screen", .{});
        assert(screen.value != null);
        const scale_factor = screen.msgSend(f64, "scale", .{});
        assert(scale_factor >= 1);
        const bounds = window.msgSend(uikit.CGRect, "bounds", .{});
        if (bounds.size.width < 1 or bounds.size.height < 1) return error.WindowSizeEmpty;

        const view = try createMetalView(bounds, scale_factor);
        errdefer view.release();
        const UIViewController = objc.getClass("UIViewController") orelse
            return error.ClassNotFound;
        const controller = UIViewController.msgSend(objc.Object, "new", .{});
        if (controller.value == null) return error.WindowCreationFailed;
        controller.msgSend(void, "setView:", .{view.value});
        // The window retains its root view controller, which retains the view.
        window.msgSend(void, "setRootViewController:", .{controller.value});
        controller.release();

        self.ui_window = window;
        self.view = view;
        self.metal_layer = view.msgSend(objc.Object, "layer", .{});
        self.size = geometry.Size(f64).init(bounds.size.width, bounds.size.height);
        self.scale_factor = scale_factor;
        assert(self.metal_layer.value != null);
    }

    fn createMetalView(bounds: uikit.CGRect, scale_factor: f64) !objc.Object {
        assert(bounds.size.width >= 1);
        assert(scale_factor >= 1);
        const view_class = objc.getClass(platform.metal_view_class_name) orelse
            return error.ClassNotFound;
        const view = view_class.msgSend(objc.Object, "alloc", .{})
            .msgSend(objc.Object, "initWithFrame:", .{bounds});
        if (view.value == null) return error.ViewCreationFailed;
        // UIView propagates its content scale to its backing layer's contentsScale.
        view.msgSend(void, "setContentScaleFactor:", .{scale_factor});
        const layer = view.msgSend(objc.Object, "layer", .{});
        const CAMetalLayer = objc.getClass("CAMetalLayer").?;
        assert(layer.msgSend(bool, "isKindOfClass:", .{CAMetalLayer.value}));
        layer.msgSend(void, "setPixelFormat:", .{uikit.pixel_format_bgra8_unorm});
        // Every core frame clears the whole drawable, so the layer composites as opaque.
        layer.msgSend(void, "setOpaque:", .{true});
        return view;
    }

    pub fn deinit(self: *Window) void {
        assert(self.ui_window.value != null);
        assert(self.view.value != null);
        self.renderer.deinit();
        self.releaseViews();
        self.allocator.destroy(self);
    }

    fn releaseViews(self: *Window) void {
        assert(self.ui_window.value != null);
        self.ui_window.msgSend(void, "setHidden:", .{true});
        self.view.release();
        self.ui_window.release();
        self.view = .{ .value = null };
        self.ui_window = .{ .value = null };
    }
};

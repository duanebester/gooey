//! The iOS build steps: `zig build ios-sim` and `zig build ios-device`. They compile an
//! example for iOS, bundle it with a generated Info.plist, sign it, and install and launch
//! it with `xcrun`. `build.zig` calls `addSteps` on a macOS host, the only one with the
//! iOS SDKs.

const std = @import("std");

/// `zig build ios-sim -Dexample=<name>` builds an example for the Simulator, bundles it,
/// ad-hoc signs it, and installs and launches it on the booted simulator.
/// `zig build ios-device -Dexample=<name> -Dios-profile=<path>` does the same for a
/// connected device, signed with an Apple Development identity and its profile. The
/// example's code is the same as on macOS. Zig 0.17.1's std builds for iOS as shipped.
///
/// `examples` is the list `-Dexample` chooses from: any array or slice whose items have
/// `name` and `source`, so `build.zig` passes its own list. `build_options` is Gooey's
/// `gooey_build_options` module with the defaults iOS builds take.
pub fn addSteps(
    b: *std.Build,
    optimize: std.lang.Optimize,
    examples: anytype,
    build_options: *std.Build.Module,
) void {
    const sim_step = b.step("ios-sim", "Build, install, and launch -Dexample=<name> in the " ++
        "booted iOS Simulator");
    const device_step = b.step("ios-device", "Build, sign, install, and launch " ++
        "-Dexample=<name> on a connected iPhone (-Dios-profile=<path>)");
    const example_name = b.option(
        []const u8,
        "example",
        "The example `ios-sim` or `ios-device` builds, by its `run-<name>` name",
    );
    const signing: Signing = .{
        .identity = b.option([]const u8, "ios-identity", "Signing identity for " ++
            "ios-device (default \"Apple Development\")") orelse "Apple Development",
        .profile = b.option([]const u8, "ios-profile", "The .mobileprovision ios-device " ++
            "embeds; it must cover the bundle ID and the device"),
        .device = b.option([]const u8, "ios-device-id", "The device ios-device installs " ++
            "on, as `xcrun devicectl list devices` names it (default: the only one)"),
    };
    const metadata = Bundle.options(b, example_name orelse "todo");
    const example = switch (chooseExample(b, examples, example_name)) {
        .found => |found| found,
        .missing => |message| {
            sim_step.dependOn(&b.addFail(message).step);
            device_step.dependOn(&b.addFail(message).step);
            return;
        },
    };
    const bundle = metadata orelse {
        const message = "ios: bundle ID must contain dot-separated ASCII letters, " ++
            "numbers, or hyphens and be at most 255 bytes";
        sim_step.dependOn(&b.addFail(message).step);
        device_step.dependOn(&b.addFail(message).step);
        return;
    };
    addSim(b, sim_step, optimize, build_options, example, &bundle);
    addDevice(b, device_step, optimize, build_options, example, &bundle, &signing);
}

/// The example `-Dexample` names.
const Example = struct {
    name: []const u8,
    source: []const u8,
};

const Bundle = struct {
    id: []const u8,
    name: []const u8,
    icon: std.Build.LazyPath,
    launch: ?std.Build.LazyPath,
    assets: std.Build.LazyPath,

    fn options(b: *std.Build, example: []const u8) ?Bundle {
        const id = b.option([]const u8, "ios-bundle-id", "Bundle ID (default dev.gooey.<example>)") orelse b.fmt("dev.gooey.{s}", .{example});
        const name = b.option([]const u8, "ios-app-name", "Home Screen name (default example)") orelse example;
        const icon = b.option([]const u8, "ios-icon", "Square PNG (default assets/gooey.png)") orelse "assets/gooey.png";
        const assets = b.option([]const u8, "ios-assets", "Directory copied into .app/assets") orelse "assets";
        const launch = b.option([]const u8, "ios-launch-storyboard", "Launch .storyboard source");
        if (!validBundleId(id)) return null;
        return .{
            .id = id,
            .name = xmlName(b, name),
            .icon = filePath(b, icon),
            .launch = if (launch) |path| filePath(b, path) else null,
            .assets = filePath(b, assets),
        };
    }
};

fn validBundleId(id: []const u8) bool {
    if (id.len > 255 or std.mem.indexOfScalar(u8, id, '.') == null) return false;
    var labels = std.mem.splitScalar(u8, id, '.');
    while (labels.next()) |label| {
        if (label.len == 0) return false;
        for (label) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
        }
    }
    return true;
}

fn xmlName(b: *std.Build, name: []const u8) []const u8 {
    const ampersands = std.mem.replaceOwned(u8, b.allocator, name, "&", "&amp;") catch @panic("OOM");
    const less = std.mem.replaceOwned(u8, b.allocator, ampersands, "<", "&lt;") catch @panic("OOM");
    return std.mem.replaceOwned(u8, b.allocator, less, ">", "&gt;") catch @panic("OOM");
}

fn filePath(b: *std.Build, path: []const u8) std.Build.LazyPath {
    if (std.fs.path.isAbsolute(path)) return .{ .cwd_relative = path };
    return b.path(path);
}

/// Where an iOS build runs: the booted Simulator, or a connected iPhone or iPad.
const Destination = enum {
    simulator,
    device,

    fn sdkName(self: Destination) []const u8 {
        return switch (self) {
            .simulator => "iphonesimulator",
            .device => "iphoneos",
        };
    }

    fn abi(self: Destination) std.Target.Abi {
        return switch (self) {
            .simulator => .simulator,
            .device => .none,
        };
    }

    fn plistPlatform(self: Destination) []const u8 {
        return switch (self) {
            .simulator => "iPhoneSimulator",
            .device => "iPhoneOS",
        };
    }
};

const Signing = struct {
    identity: []const u8,
    profile: ?[]const u8,
    device: ?[]const u8,
};

/// The example `-Dexample` names, or the message an iOS step fails with.
const ExampleChoice = union(enum) { found: Example, missing: []const u8 };

fn chooseExample(b: *std.Build, examples: anytype, name: ?[]const u8) ExampleChoice {
    const wanted = name orelse return .{ .missing = "ios: pass -Dexample=<name>, such as " ++
        "-Dexample=lucide-demo; any run-<name> example on macOS works" };
    for (examples) |candidate| {
        if (std.mem.eql(u8, candidate.name, wanted)) {
            return .{ .found = .{ .name = candidate.name, .source = candidate.source } };
        }
    }
    return .{ .missing = b.fmt("ios: no example named '{s}'; use a run-<name> example " ++
        "name, such as lucide-demo", .{wanted}) };
}

/// The SDK path for `destination`; null on a Mac without it, which fails only iOS steps.
fn sdkPath(b: *std.Build, destination: Destination) ?[]const u8 {
    var code: u8 = 0;
    const output = b.runAllowFail(
        &.{ "xcrun", "--sdk", destination.sdkName(), "--show-sdk-path" },
        &code,
        .ignore,
    ) catch return null;
    return std.mem.trim(u8, output, " \n");
}

fn addSim(
    b: *std.Build,
    step: *std.Build.Step,
    optimize: std.lang.Optimize,
    build_options: *std.Build.Module,
    example: Example,
    metadata: *const Bundle,
) void {
    const sdk = sdkPath(b, .simulator) orelse {
        step.dependOn(&b.addFail("ios-sim: no iPhoneSimulator SDK (xcrun failed)").step);
        return;
    };
    const exe = addExecutable(b, optimize, build_options, sdk, .simulator, example);
    const bundle = addBundleFiles(b, exe, .simulator, example.name, metadata);
    const app = addSignedCopy(b, bundle, example.name, &.{ "--sign", "-" }, null);

    const install_app = b.addSystemCommand(&.{ "xcrun", "simctl", "install", "booted" });
    install_app.addDirectoryArg(app);
    const launch = b.addSystemCommand(&.{
        "xcrun",                       "simctl", "launch",
        "--terminate-running-process", "booted", metadata.id,
    });
    launch.step.dependOn(&install_app.step);
    step.dependOn(&launch.step);
}

/// Signs with the profile's own entitlements, which carry the team's application
/// identifier; a device refuses an app whose signature and profile disagree.
fn addDevice(
    b: *std.Build,
    step: *std.Build.Step,
    optimize: std.lang.Optimize,
    build_options: *std.Build.Module,
    example: Example,
    metadata: *const Bundle,
    signing: *const Signing,
) void {
    const profile = signing.profile orelse {
        step.dependOn(&b.addFail("ios-device: pass -Dios-profile=<path to a " ++
            ".mobileprovision> for the bundle ID that lists this device").step);
        return;
    };
    const sdk = sdkPath(b, .device) orelse {
        step.dependOn(&b.addFail("ios-device: no iPhoneOS SDK (xcrun failed)").step);
        return;
    };
    const exe = addExecutable(b, optimize, build_options, sdk, .device, example);
    const bundle = addBundleFiles(b, exe, .device, example.name, metadata);
    _ = bundle.addCopyFile(.{ .cwd_relative = profile }, "embedded.mobileprovision");

    const decode = b.addSystemCommand(&.{ "security", "cms", "-D", "-i", profile, "-o" });
    const profile_plist = decode.addOutputFileArg("profile.plist");
    const extract = b.addSystemCommand(&.{ "plutil", "-extract", "Entitlements", "xml1" });
    extract.addArg("-o");
    const entitlements = extract.addOutputFileArg("entitlements.plist");
    extract.addFileArg(profile_plist);
    const sign_args = [_][]const u8{ "--sign", signing.identity };
    const app = addSignedCopy(b, bundle, example.name, &sign_args, entitlements);

    const install_app = b.addSystemCommand(&.{ "xcrun", "devicectl", "device", "install", "app" });
    addDeviceArg(install_app, signing.device);
    install_app.addDirectoryArg(app);
    const launch = b.addSystemCommand(&.{
        "xcrun", "devicectl", "device", "process", "launch", "--terminate-existing",
    });
    addDeviceArg(launch, signing.device);
    launch.addArg(metadata.id);
    launch.step.dependOn(&install_app.step);
    step.dependOn(&launch.step);
}

fn addDeviceArg(run: *std.Build.Step.Run, device: ?[]const u8) void {
    const name = device orelse {
        // devicectl requires --device; any connected device is the common case.
        run.addArgs(&.{ "--device", "any" });
        return;
    };
    run.addArgs(&.{ "--device", name });
}

/// AppKit's place is taken by UIKit; ImageIO is linked directly because UIKit does not
/// re-export it the way AppKit does on macOS.
const frameworks = [_][]const u8{
    "UIKit",     "Foundation", "Metal",        "QuartzCore",
    "CoreText",  "ImageIO",    "CoreGraphics", "CoreFoundation",
    "CoreVideo", "CoreMedia",  "AVFoundation",
};

/// The example's root module and its gooey, components, charts, and openui imports, for iOS.
fn addExampleModule(
    b: *std.Build,
    optimize: std.lang.Optimize,
    build_options: *std.Build.Module,
    sdk: []const u8,
    destination: Destination,
    example: Example,
) *std.Build.Module {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .ios,
        .abi = destination.abi(),
    });
    std.debug.assert(target.result.os.tag == .ios);
    const objc_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/macos/objc/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const gooey_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gooey_mod.addImport("objc", objc_mod);
    gooey_mod.addImport("gooey_build_options", build_options);
    const frameworks_path = b.pathJoin(&.{ sdk, "System/Library/Frameworks" });
    gooey_mod.addSystemFrameworkPath(.{ .cwd_relative = frameworks_path });
    gooey_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
    gooey_mod.linkSystemLibrary("objc", .{});
    for (frameworks) |framework| gooey_mod.linkFramework(framework, .{});

    const components_mod = b.createModule(.{
        .root_source_file = b.path("components/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    components_mod.addImport("gooey", gooey_mod);
    const charts_mod = b.createModule(.{
        .root_source_file = b.path("charts/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    charts_mod.addImport("gooey", gooey_mod);
    const openui_mod = b.createModule(.{
        .root_source_file = b.path("openui/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    openui_mod.addImport("gooey", gooey_mod);
    return b.createModule(.{
        .root_source_file = b.path(example.source),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "gooey", .module = gooey_mod },
            .{ .name = "gooey-components", .module = components_mod },
            .{ .name = "gooey-charts", .module = charts_mod },
            .{ .name = "gooey-openui", .module = openui_mod },
            .{ .name = "objc", .module = objc_mod },
        },
    });
}

/// The example's executable for `destination`, as a LazyPath to the binary.
///
/// The Simulator SDK's stubs list `arm64-ios-simulator`, so Zig links it. The iPhoneOS
/// SDK's stubs (26.4) list only `arm64e-ios`, which Zig's linker does not match for an
/// `arm64` binary, though Apple's linker does. So the device build compiles to an object,
/// whose root still exports C `main` (std.start does for any root declaring `main`), and
/// Apple's linker links it against the SDK.
fn addExecutable(
    b: *std.Build,
    optimize: std.lang.Optimize,
    build_options: *std.Build.Module,
    sdk: []const u8,
    destination: Destination,
    example: Example,
) std.Build.LazyPath {
    const module = addExampleModule(b, optimize, build_options, sdk, destination, example);
    switch (destination) {
        .simulator => {
            const exe = b.addExecutable(.{ .name = example.name, .root_module = module });
            return exe.getEmittedBin();
        },
        .device => {
            const object = b.addObject(.{ .name = example.name, .root_module = module });
            object.bundle_compiler_rt = true;
            const link = b.addSystemCommand(&.{
                "xcrun",                       "--sdk",  "iphoneos", "clang", "-arch", "arm64",
                "-miphoneos-version-min=18.0", "-lobjc",
            });
            for (frameworks) |framework| link.addArgs(&.{ "-framework", framework });
            link.addFileArg(object.getEmittedBin());
            link.addArg("-o");
            return link.addOutputFileArg(example.name);
        },
    }
}

/// Packages resources with the executable before the signer sees the bundle.
fn addBundleFiles(
    b: *std.Build,
    exe: std.Build.LazyPath,
    destination: Destination,
    name: []const u8,
    metadata: *const Bundle,
) *std.Build.Step.WriteFile {
    const bundle = b.addWriteFiles();
    _ = bundle.addCopyFile(exe, name);
    _ = bundle.addCopyDirectory(metadata.assets, "assets", .{});
    addIcons(b, bundle, metadata.icon);
    if (metadata.launch) |launch| {
        const compile = b.addSystemCommand(&.{ "xcrun", "ibtool", "--minimum-deployment-target", "18.0", "--compile" });
        const compiled = compile.addOutputDirectoryArg("LaunchScreen.storyboardc");
        compile.addFileArg(launch);
        _ = bundle.addCopyDirectory(compiled, "LaunchScreen.storyboardc", .{});
    }
    _ = bundle.add("Info.plist", b.fmt(info_plist, .{
        .bundle_id = metadata.id,
        .executable = name,
        .name = metadata.name,
        .platform = destination.plistPlatform(),
        .launch = if (metadata.launch != null)
            "<key>UILaunchStoryboardName</key><string>LaunchScreen</string>"
        else
            "<key>UILaunchScreen</key><dict/>",
    }));
    return bundle;
}

fn addIcons(b: *std.Build, bundle: *std.Build.Step.WriteFile, source: std.Build.LazyPath) void {
    const module = b.createModule(.{
        .root_source_file = b.path("build/ios_icon.zig"),
        .target = b.graph.host,
        .optimize = .fast,
        .link_libc = true,
    });
    module.linkFramework("CoreFoundation", .{});
    module.linkFramework("CoreGraphics", .{});
    module.linkFramework("ImageIO", .{});
    const tool = b.addExecutable(.{ .name = "gooey-ios-icon", .root_module = module });
    const run = b.addRunArtifact(tool);
    run.addFileArg(source);
    for ([_]struct { []const u8, []const u8 }{
        .{ "AppIcon60@2x.png", "120" },
        .{ "AppIcon60@3x.png", "180" },
        .{ "AppIcon76@2x.png", "152" },
        .{ "AppIcon83.5@2x.png", "167" },
    }) |entry| {
        run.addArg(entry[1]);
        _ = bundle.addCopyFile(run.addOutputFileArg(entry[0]), entry[0]);
    }
}

/// Copies `bundle` to `<name>.app` and signs it with `sign_args`, plus `entitlements`
/// when given. WriteFiles output is shared cache content, so codesign rewrites a copy
/// owned by this step, never the cache.
fn addSignedCopy(
    b: *std.Build,
    bundle: *std.Build.Step.WriteFile,
    name: []const u8,
    sign_args: []const []const u8,
    entitlements: ?std.Build.LazyPath,
) std.Build.LazyPath {
    std.debug.assert(sign_args.len > 0);
    const copy = b.addSystemCommand(&.{"ditto"});
    copy.addDirectoryArg(bundle.getDirectory());
    const app = copy.addOutputDirectoryArg(b.fmt("{s}.app", .{name}));
    const sign = b.addSystemCommand(&.{ "codesign", "--force" });
    sign.addArgs(sign_args);
    if (entitlements) |path| {
        sign.addArg("--entitlements");
        sign.addFileArg(path);
    }
    sign.addDirectoryArg(app);
    // Later steps take the signed bundle: depend on the signature, not only the copy.
    const signed = b.addWriteFiles();
    signed.step.dependOn(&sign.step);
    return signed.addCopyDirectory(app, b.fmt("{s}.app", .{name}), .{});
}

/// Gooey's runtime classes configure the scene, so the manifest only opts into the scene
/// lifecycle with one scene: iOS Gooey apps have one window.
const info_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
    \\ "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>CFBundleIdentifier</key><string>{[bundle_id]s}</string>
    \\    <key>CFBundleExecutable</key><string>{[executable]s}</string>
    \\    <key>CFBundleName</key><string>{[name]s}</string>
    \\    <key>CFBundleDisplayName</key><string>{[name]s}</string>
    \\    <key>CFBundleIcons</key><dict>
    \\        <key>CFBundlePrimaryIcon</key><dict>
    \\            <key>CFBundleIconFiles</key><array><string>AppIcon60</string></array>
    \\        </dict>
    \\    </dict>
    \\    <key>CFBundleIcons~ipad</key><dict>
    \\        <key>CFBundlePrimaryIcon</key><dict>
    \\            <key>CFBundleIconFiles</key><array>
    \\                <string>AppIcon60</string><string>AppIcon76</string><string>AppIcon83.5</string>
    \\            </array>
    \\        </dict>
    \\    </dict>
    \\    <key>CFBundlePackageType</key><string>APPL</string>
    \\    <key>CFBundleVersion</key><string>1</string>
    \\    <key>CFBundleShortVersionString</key><string>0.1</string>
    \\    <key>CFBundleSupportedPlatforms</key><array><string>{[platform]s}</string></array>
    \\    <key>LSRequiresIPhoneOS</key><true/>
    \\    <key>MinimumOSVersion</key><string>18.0</string>
    \\    <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
    \\    {[launch]s}
    \\    <key>CADisableMinimumFrameDurationOnPhone</key><true/>
    \\    <key>UISupportedInterfaceOrientations</key>
    \\    <array>
    \\        <string>UIInterfaceOrientationPortrait</string>
    \\        <string>UIInterfaceOrientationLandscapeLeft</string>
    \\        <string>UIInterfaceOrientationLandscapeRight</string>
    \\    </array>
    \\    <key>UIApplicationSceneManifest</key>
    \\    <dict>
    \\        <key>UIApplicationSupportsMultipleScenes</key><false/>
    \\    </dict>
    \\</dict>
    \\</plist>
    \\
;

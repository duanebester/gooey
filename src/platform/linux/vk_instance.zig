const std = @import("std");
const vk = @import("vulkan.zig");

pub const enable_validation_layers = @import("builtin").mode == .debug;

pub const InstanceResult = struct {
    instance: vk.Instance,
    debug_messenger: vk.DebugUtilsMessengerEXT,
};

pub const QueueFamilies = struct {
    graphics: u32,
    present: u32,
};

pub const PhysicalDeviceResult = struct {
    physical_device: vk.PhysicalDevice,
    families: QueueFamilies,
};

pub const DeviceResult = struct {
    device: vk.Device,
    graphics_queue: vk.Queue,
    present_queue: vk.Queue,
    /// VK_KHR_incremental_present is enabled: a present can name the area it changed.
    incremental_present: bool,
};

const incremental_present_name = "VK_KHR_incremental_present";
/// Mesa lists about 200 device extensions; a longer list fails fast at init.
const device_extension_count_max: u32 = 512;

fn hasDeviceExtension(physical_device: vk.PhysicalDevice, name: []const u8) bool {
    std.debug.assert(physical_device != null);
    std.debug.assert(name.len > 0);
    var properties: [device_extension_count_max]vk.ExtensionProperties = undefined;
    var count: u32 = device_extension_count_max;
    const result =
        vk.vkEnumerateDeviceExtensionProperties(physical_device, null, &count, &properties);
    // VK_INCOMPLETE would hide extensions; treat the list as authoritative only on success.
    if (result != vk.SUCCESS) return false;
    std.debug.assert(count <= device_extension_count_max);
    for (properties[0..count]) |*extension| {
        if (std.mem.eql(u8, std.mem.sliceTo(&extension.extensionName, 0), name)) return true;
    }
    return false;
}

const MAX_PHYSICAL_DEVICES: u32 = 16;
const MAX_QUEUE_FAMILIES: u32 = 32;

pub const InstanceError = error{
    VulkanInstanceCreationFailed,
};

pub const DeviceSelectionError = error{
    NoVulkanDevicesFound,
    NoSuitableVulkanDevice,
};

pub const DeviceCreationError = error{
    DeviceCreationFailed,
};

pub fn createInstance(surface_extension_name: [*:0]const u8) InstanceError!InstanceResult {
    std.debug.assert(std.mem.startsWith(u8, std.mem.span(surface_extension_name), "VK_KHR_"));
    std.debug.assert(std.mem.endsWith(u8, std.mem.span(surface_extension_name), "_surface"));
    const app_info = vk.ApplicationInfo{
        .sType = vk.VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pNext = null,
        .pApplicationName = "Gooey",
        .applicationVersion = 1,
        .pEngineName = "Gooey",
        .engineVersion = 1,
        .apiVersion = vk.API_VERSION_1_1,
    };

    const use_validation = enable_validation_layers and vk.isValidationLayerAvailable();
    if (enable_validation_layers and !use_validation) {
        std.log.warn("Validation layers requested but VK_LAYER_KHRONOS_validation not available", .{});
    }

    const extensions = [_][*:0]const u8{
        "VK_KHR_surface",
        surface_extension_name,
        "VK_EXT_debug_utils",
    };
    const extension_count: u32 = if (use_validation) extensions.len else extensions.len - 1;
    std.debug.assert(extension_count <= extensions.len);
    const validation_layers = [_][*:0]const u8{vk.VALIDATION_LAYER_NAME};

    var debug_create_info = debugMessengerCreateInfo();

    const create_info = vk.InstanceCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pNext = if (use_validation) @ptrCast(&debug_create_info) else null,
        .flags = 0,
        .pApplicationInfo = &app_info,
        .enabledLayerCount = if (use_validation) validation_layers.len else 0,
        .ppEnabledLayerNames = if (use_validation) &validation_layers else null,
        .enabledExtensionCount = extension_count,
        .ppEnabledExtensionNames = &extensions,
    };

    var instance: vk.Instance = null;
    const result = vk.vkCreateInstance(&create_info, null, &instance);
    if (!vk.succeeded(result)) {
        std.log.err("Failed to create Vulkan instance: {}", .{result});
        return InstanceError.VulkanInstanceCreationFailed;
    }

    std.debug.assert(instance != null);

    var debug_messenger: vk.DebugUtilsMessengerEXT = null;
    if (use_validation) {
        debug_messenger = createDebugMessenger(instance, &debug_create_info);
    }

    return .{
        .instance = instance,
        .debug_messenger = debug_messenger,
    };
}

pub fn destroyDebugMessenger(instance: vk.Instance, messenger: vk.DebugUtilsMessengerEXT) void {
    std.debug.assert(instance != null);
    if (messenger == null) return;

    const proc = vk.vkGetInstanceProcAddr(instance, "vkDestroyDebugUtilsMessengerEXT");
    if (proc) |address| {
        const destroy_fn: vk.PFN_vkDestroyDebugUtilsMessengerEXT = @ptrCast(address);
        destroy_fn(instance, messenger, null);
    }
}

pub fn pickPhysicalDevice(
    instance: vk.Instance,
    surface: vk.Surface,
) DeviceSelectionError!PhysicalDeviceResult {
    std.debug.assert(instance != null);
    std.debug.assert(surface != null);

    var device_count: u32 = 0;
    _ = vk.vkEnumeratePhysicalDevices(instance, &device_count, null);
    if (device_count == 0) {
        return DeviceSelectionError.NoVulkanDevicesFound;
    }

    std.debug.assert(device_count <= MAX_PHYSICAL_DEVICES);
    var devices: [MAX_PHYSICAL_DEVICES]vk.PhysicalDevice = @splat(null);
    var count: u32 = @min(device_count, MAX_PHYSICAL_DEVICES);
    _ = vk.vkEnumeratePhysicalDevices(instance, &count, &devices);

    for (devices[0..count]) |dev| {
        if (dev == null) continue;

        if (findQueueFamilies(dev, surface)) |families| {
            var props: vk.PhysicalDeviceProperties = undefined;
            vk.vkGetPhysicalDeviceProperties(dev, &props);
            std.log.info("Selected GPU: {s}", .{@as([*:0]const u8, @ptrCast(&props.deviceName))});

            return .{
                .physical_device = dev,
                .families = families,
            };
        }
    }

    return DeviceSelectionError.NoSuitableVulkanDevice;
}

pub fn createLogicalDevice(
    physical_device: vk.PhysicalDevice,
    families: QueueFamilies,
) DeviceCreationError!DeviceResult {
    std.debug.assert(physical_device != null);

    const queue_priority: f32 = 1.0;
    var queue_create_infos: [2]vk.DeviceQueueCreateInfo = undefined;
    var queue_create_count: u32 = 1;

    queue_create_infos[0] = .{
        .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .pNext = null,
        .flags = 0,
        .queueFamilyIndex = families.graphics,
        .queueCount = 1,
        .pQueuePriorities = (&queue_priority)[0..1],
    };

    if (families.graphics != families.present) {
        queue_create_infos[1] = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .pNext = null,
            .flags = 0,
            .queueFamilyIndex = families.present,
            .queueCount = 1,
            .pQueuePriorities = (&queue_priority)[0..1],
        };
        queue_create_count = 2;
    }

    // The swapchain is required; incremental present is an optional hint.
    const incremental_present = hasDeviceExtension(physical_device, incremental_present_name);
    const device_extensions = [_][*:0]const u8{ "VK_KHR_swapchain", incremental_present_name };
    const extension_count: u32 = if (incremental_present) 2 else 1;

    const create_info = vk.DeviceCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .pNext = null,
        .flags = 0,
        .queueCreateInfoCount = queue_create_count,
        .pQueueCreateInfos = &queue_create_infos,
        .enabledLayerCount = 0,
        .ppEnabledLayerNames = null,
        .enabledExtensionCount = extension_count,
        .ppEnabledExtensionNames = &device_extensions,
        .pEnabledFeatures = null,
    };

    var device: vk.Device = null;
    const result = vk.vkCreateDevice(physical_device, &create_info, null, &device);
    if (!vk.succeeded(result)) {
        return DeviceCreationError.DeviceCreationFailed;
    }
    std.debug.assert(device != null);

    var graphics_queue: vk.Queue = null;
    var present_queue: vk.Queue = null;
    vk.vkGetDeviceQueue(device, families.graphics, 0, &graphics_queue);
    vk.vkGetDeviceQueue(device, families.present, 0, &present_queue);

    std.debug.assert(graphics_queue != null);
    std.debug.assert(present_queue != null);

    return .{
        .device = device,
        .graphics_queue = graphics_queue,
        .present_queue = present_queue,
        .incremental_present = incremental_present,
    };
}

fn findQueueFamilies(device: vk.PhysicalDevice, surface: vk.Surface) ?QueueFamilies {
    std.debug.assert(device != null);
    std.debug.assert(surface != null);

    var queue_family_count: u32 = 0;
    vk.vkGetPhysicalDeviceQueueFamilyProperties(device, &queue_family_count, null);

    std.debug.assert(queue_family_count <= MAX_QUEUE_FAMILIES);
    var queue_families: [MAX_QUEUE_FAMILIES]vk.QueueFamilyProperties = undefined;
    var count: u32 = @min(queue_family_count, MAX_QUEUE_FAMILIES);
    vk.vkGetPhysicalDeviceQueueFamilyProperties(device, &count, &queue_families);

    var graphics_family: ?u32 = null;
    var present_family: ?u32 = null;

    for (queue_families[0..count], 0..) |family, i| {
        const idx: u32 = @intCast(i);

        if ((family.queueFlags & vk.VK_QUEUE_GRAPHICS_BIT) != 0) {
            graphics_family = idx;
        }

        var present_support: vk.Bool32 = vk.FALSE;
        _ = vk.vkGetPhysicalDeviceSurfaceSupportKHR(device, idx, surface, &present_support);
        if (present_support == vk.TRUE) {
            present_family = idx;
        }

        if (graphics_family != null and present_family != null) break;
    }

    if (graphics_family) |gf| {
        if (present_family) |pf| {
            return .{ .graphics = gf, .present = pf };
        }
    }

    return null;
}

fn debugCallback(
    severity: vk.DebugUtilsMessageSeverityFlagBitsEXT,
    msg_type: vk.DebugUtilsMessageTypeFlagsEXT,
    callback_data: ?*const vk.DebugUtilsMessengerCallbackDataEXT,
    _: ?*anyopaque,
) callconv(.c) vk.Bool32 {
    _ = msg_type;

    const data = callback_data orelse return vk.FALSE;
    const message: [*:0]const u8 = data.pMessage orelse "unknown";

    if ((severity & vk.VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT) != 0) {
        std.log.err("[Vulkan Validation] {s}", .{message});
    } else if ((severity & vk.VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT) != 0) {
        std.log.warn("[Vulkan Validation] {s}", .{message});
    } else {
        std.log.info("[Vulkan Validation] {s}", .{message});
    }

    return vk.FALSE;
}

fn debugMessengerCreateInfo() vk.DebugUtilsMessengerCreateInfoEXT {
    return .{
        .sType = vk.VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
        .pNext = null,
        .flags = 0,
        .messageSeverity = vk.VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT |
            vk.VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT,
        .messageType = vk.VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT |
            vk.VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT |
            vk.VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT,
        .pfnUserCallback = debugCallback,
        .pUserData = null,
    };
}

fn createDebugMessenger(
    instance: vk.Instance,
    create_info: *const vk.DebugUtilsMessengerCreateInfoEXT,
) vk.DebugUtilsMessengerEXT {
    std.debug.assert(instance != null);

    const proc = vk.vkGetInstanceProcAddr(instance, "vkCreateDebugUtilsMessengerEXT");
    if (proc) |address| {
        const create_fn: vk.PFN_vkCreateDebugUtilsMessengerEXT = @ptrCast(address);
        var messenger: vk.DebugUtilsMessengerEXT = null;
        const result = create_fn(instance, create_info, null, &messenger);
        if (vk.succeeded(result)) {
            std.log.info("Vulkan validation layers enabled", .{});
            return messenger;
        }
        std.log.warn("Failed to create debug messenger: {}", .{result});
    } else {
        std.log.warn("vkCreateDebugUtilsMessengerEXT not available", .{});
    }

    return null;
}

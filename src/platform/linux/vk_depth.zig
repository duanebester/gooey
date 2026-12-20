const std = @import("std");
const vk = @import("vulkan.zig");
const limits_mod = @import("../../core/limits.zig");

const assert = std.debug.assert;

/// Formats that can hold the paint-order depth, best first. The specification requires
/// every device to support one of the two as an optimal-tiling depth attachment, so the
/// search cannot fail on a conforming device.
const depth_formats = [_]vk.Format{ vk.VK_FORMAT_D32_SFLOAT, vk.VK_FORMAT_X8_D24_UNORM_PACK32 };

/// The opaque prepass's paint-order depth buffer: one image for every frame in flight,
/// allocated at init at the budget's largest framebuffer so a resize never reallocates.
/// Frames share it because the render pass's external dependency orders each frame's
/// depth tests after the previous frame's, and its contents never outlive one pass.
///
/// Resource sketch: `framebuffer_width_max * framebuffer_height_max * 4` bytes of device
/// memory (37 MB for the standard budget), cleared by the render pass and never stored.
pub const DepthTarget = struct {
    image: vk.Image = null,
    memory: vk.DeviceMemory = null,
    view: vk.ImageView = null,
    format: vk.Format = vk.VK_FORMAT_UNDEFINED,
    bytes: u64 = 0,

    pub const InitOptions = struct {
        device: vk.Device,
        physical_device: vk.PhysicalDevice,
        mem_properties: *const vk.PhysicalDeviceMemoryProperties,
        window: *const limits_mod.WindowLimits,
    };

    pub fn init(self: *DepthTarget, options: InitOptions) !void {
        assert(self.image == null);
        assert(options.window.framebuffer_width_max > 0);
        assert(options.window.framebuffer_height_max > 0);
        self.format = try pickFormat(options.physical_device);
        errdefer self.deinit(options.device);
        self.image = try createImage(options.device, self.format, options.window);
        var requirements: vk.MemoryRequirements = undefined;
        vk.vkGetImageMemoryRequirements(options.device, self.image, &requirements);
        const type_index = vk.findMemoryType(
            options.mem_properties,
            requirements.memoryTypeBits,
            vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
        ) orelse return error.NoSuitableMemoryType;
        const allocate_info = vk.MemoryAllocateInfo{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .pNext = null,
            .allocationSize = requirements.size,
            .memoryTypeIndex = type_index,
        };
        const allocated = vk.vkAllocateMemory(options.device, &allocate_info, null, &self.memory);
        if (!vk.succeeded(allocated)) return error.DepthMemoryAllocationFailed;
        const bound = vk.vkBindImageMemory(options.device, self.image, self.memory, 0);
        if (!vk.succeeded(bound)) return error.DepthMemoryBindFailed;
        self.view = try createView(options.device, self.image, self.format);
        self.bytes = requirements.size;
        assert(self.view != null);
        assert(self.bytes >= @as(u64, options.window.framebuffer_width_max) *
            options.window.framebuffer_height_max * 3);
    }

    pub fn deinit(self: *DepthTarget, device: vk.Device) void {
        assert(device != null);
        if (self.view) |view| vk.vkDestroyImageView(device, view, null);
        if (self.image) |image| vk.vkDestroyImage(device, image, null);
        if (self.memory) |memory| vk.vkFreeMemory(device, memory, null);
        self.* = .{};
    }
};

fn pickFormat(physical_device: vk.PhysicalDevice) !vk.Format {
    assert(physical_device != null);
    for (depth_formats) |format| {
        var properties: vk.FormatProperties = undefined;
        vk.vkGetPhysicalDeviceFormatProperties(physical_device, format, &properties);
        const features = properties.optimalTilingFeatures;
        if (features & vk.VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT != 0) return format;
    }
    return error.NoDepthAttachmentFormat;
}

fn createImage(
    device: vk.Device,
    format: vk.Format,
    window: *const limits_mod.WindowLimits,
) !vk.Image {
    assert(device != null);
    assert(format != vk.VK_FORMAT_UNDEFINED);
    const info = vk.ImageCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .pNext = null,
        .flags = 0,
        .imageType = vk.VK_IMAGE_TYPE_2D,
        .format = format,
        .extent = .{
            .width = window.framebuffer_width_max,
            .height = window.framebuffer_height_max,
            .depth = 1,
        },
        .mipLevels = 1,
        .arrayLayers = 1,
        .samples = vk.VK_SAMPLE_COUNT_1_BIT,
        .tiling = vk.VK_IMAGE_TILING_OPTIMAL,
        // Transient: the pass clears it and never stores it, so tile-based GPUs with
        // lazily allocated memory may keep it on chip.
        .usage = vk.VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT |
            vk.VK_IMAGE_USAGE_TRANSIENT_ATTACHMENT_BIT,
        .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
        .queueFamilyIndexCount = 0,
        .pQueueFamilyIndices = null,
        .initialLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
    };
    var image: vk.Image = null;
    if (!vk.succeeded(vk.vkCreateImage(device, &info, null, &image))) {
        return error.DepthImageCreationFailed;
    }
    assert(image != null);
    return image;
}

fn createView(device: vk.Device, image: vk.Image, format: vk.Format) !vk.ImageView {
    assert(device != null);
    assert(image != null);
    const info = vk.ImageViewCreateInfo{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        .pNext = null,
        .flags = 0,
        .image = image,
        .viewType = vk.VK_IMAGE_VIEW_TYPE_2D,
        .format = format,
        .components = .{
            .r = vk.VK_COMPONENT_SWIZZLE_IDENTITY,
            .g = vk.VK_COMPONENT_SWIZZLE_IDENTITY,
            .b = vk.VK_COMPONENT_SWIZZLE_IDENTITY,
            .a = vk.VK_COMPONENT_SWIZZLE_IDENTITY,
        },
        .subresourceRange = .{
            .aspectMask = vk.VK_IMAGE_ASPECT_DEPTH_BIT,
            .baseMipLevel = 0,
            .levelCount = 1,
            .baseArrayLayer = 0,
            .layerCount = 1,
        },
    };
    var view: vk.ImageView = null;
    if (!vk.succeeded(vk.vkCreateImageView(device, &info, null, &view))) {
        return error.DepthImageViewCreationFailed;
    }
    assert(view != null);
    return view;
}

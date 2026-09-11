//! Runtime Vulkan loader: dlopen libvulkan.so.1 and fill every vk* symbol
//! vulkan.zig uses through vkGetInstanceProcAddr, so the editor has no
//! link-time loader dependency and a static (musl) build can still reach
//! the driver the machine provides. Generated from the c.vk* usage in
//! vulkan.zig — regenerate the name lists when adding a function.
const std = @import("std");
pub const c = @import("vulkan_c.zig").c;

const global_functions = [_][:0]const u8{ "vkEnumerateInstanceLayerProperties", "vkEnumerateInstanceExtensionProperties", "vkCreateInstance" };
const instance_functions = [_][:0]const u8{ "vkAcquireNextImageKHR", "vkAllocateCommandBuffers", "vkAllocateMemory", "vkBeginCommandBuffer", "vkBindBufferMemory", "vkBindImageMemory", "vkCmdBeginQuery", "vkCmdBeginRendering", "vkCmdBindIndexBuffer", "vkCmdBindPipeline", "vkCmdBindVertexBuffers", "vkCmdCopyImageToBuffer", "vkCmdDispatch", "vkCmdDrawIndexed", "vkCmdEndQuery", "vkCmdEndRendering", "vkCmdPipelineBarrier", "vkCmdPushConstants", "vkCmdResetQueryPool", "vkCmdSetScissor", "vkCmdSetViewport", "vkCmdWriteTimestamp", "vkCreateBuffer", "vkCreateCommandPool", "vkCreateComputePipelines", "vkCreateDevice", "vkCreateFence", "vkCreateGraphicsPipelines", "vkCreateImage", "vkCreateImageView", "vkCreatePipelineLayout", "vkCreateQueryPool", "vkCreateSemaphore", "vkCreateShaderModule", "vkCreateSwapchainKHR", "vkDestroyBuffer", "vkDestroyCommandPool", "vkDestroyDevice", "vkDestroyFence", "vkDestroyImage", "vkDestroyImageView", "vkDestroyInstance", "vkDestroyPipeline", "vkDestroyPipelineLayout", "vkDestroyQueryPool", "vkDestroySemaphore", "vkDestroyShaderModule", "vkDestroySurfaceKHR", "vkDestroySwapchainKHR", "vkDeviceWaitIdle", "vkEndCommandBuffer", "vkEnumerateDeviceExtensionProperties", "vkEnumeratePhysicalDevices", "vkFreeCommandBuffers", "vkFreeMemory", "vkGetBufferDeviceAddress", "vkGetBufferMemoryRequirements", "vkGetDeviceProcAddr", "vkGetDeviceQueue", "vkGetImageMemoryRequirements", "vkGetInstanceProcAddr", "vkGetPhysicalDeviceFeatures", "vkGetPhysicalDeviceFeatures2", "vkGetPhysicalDeviceFormatProperties", "vkGetPhysicalDeviceMemoryProperties", "vkGetPhysicalDeviceProperties", "vkGetPhysicalDeviceQueueFamilyProperties", "vkGetPhysicalDeviceSurfaceCapabilitiesKHR", "vkGetPhysicalDeviceSurfaceFormatsKHR", "vkGetPhysicalDeviceSurfacePresentModesKHR", "vkGetPhysicalDeviceSurfaceSupportKHR", "vkGetQueryPoolResults", "vkGetSwapchainImagesKHR", "vkMapMemory", "vkQueuePresentKHR", "vkQueueSubmit", "vkResetCommandBuffer", "vkResetFences", "vkWaitForFences" };

/// c.PFN_* imports are optional function pointers; the table stores
/// unwrapped pointers so call sites read like the C API.
fn Strip(comptime T: type) type {
    return @typeInfo(T).optional.child;
}

pub var vkAcquireNextImageKHR: Strip(c.PFN_vkAcquireNextImageKHR) = undefined;
pub var vkAllocateCommandBuffers: Strip(c.PFN_vkAllocateCommandBuffers) = undefined;
pub var vkAllocateMemory: Strip(c.PFN_vkAllocateMemory) = undefined;
pub var vkBeginCommandBuffer: Strip(c.PFN_vkBeginCommandBuffer) = undefined;
pub var vkBindBufferMemory: Strip(c.PFN_vkBindBufferMemory) = undefined;
pub var vkBindImageMemory: Strip(c.PFN_vkBindImageMemory) = undefined;
pub var vkCmdBeginQuery: Strip(c.PFN_vkCmdBeginQuery) = undefined;
pub var vkCmdBeginRendering: Strip(c.PFN_vkCmdBeginRendering) = undefined;
pub var vkCmdBindIndexBuffer: Strip(c.PFN_vkCmdBindIndexBuffer) = undefined;
pub var vkCmdBindPipeline: Strip(c.PFN_vkCmdBindPipeline) = undefined;
pub var vkCmdBindVertexBuffers: Strip(c.PFN_vkCmdBindVertexBuffers) = undefined;
pub var vkCmdCopyImageToBuffer: Strip(c.PFN_vkCmdCopyImageToBuffer) = undefined;
pub var vkCmdDispatch: Strip(c.PFN_vkCmdDispatch) = undefined;
pub var vkCmdDrawIndexed: Strip(c.PFN_vkCmdDrawIndexed) = undefined;
pub var vkCmdEndQuery: Strip(c.PFN_vkCmdEndQuery) = undefined;
pub var vkCmdEndRendering: Strip(c.PFN_vkCmdEndRendering) = undefined;
pub var vkCmdPipelineBarrier: Strip(c.PFN_vkCmdPipelineBarrier) = undefined;
pub var vkCmdPushConstants: Strip(c.PFN_vkCmdPushConstants) = undefined;
pub var vkCmdResetQueryPool: Strip(c.PFN_vkCmdResetQueryPool) = undefined;
pub var vkCmdSetScissor: Strip(c.PFN_vkCmdSetScissor) = undefined;
pub var vkCmdSetViewport: Strip(c.PFN_vkCmdSetViewport) = undefined;
pub var vkCmdWriteTimestamp: Strip(c.PFN_vkCmdWriteTimestamp) = undefined;
pub var vkCreateBuffer: Strip(c.PFN_vkCreateBuffer) = undefined;
pub var vkCreateCommandPool: Strip(c.PFN_vkCreateCommandPool) = undefined;
pub var vkCreateComputePipelines: Strip(c.PFN_vkCreateComputePipelines) = undefined;
pub var vkCreateDevice: Strip(c.PFN_vkCreateDevice) = undefined;
pub var vkCreateFence: Strip(c.PFN_vkCreateFence) = undefined;
pub var vkCreateGraphicsPipelines: Strip(c.PFN_vkCreateGraphicsPipelines) = undefined;
pub var vkCreateImage: Strip(c.PFN_vkCreateImage) = undefined;
pub var vkCreateImageView: Strip(c.PFN_vkCreateImageView) = undefined;
pub var vkCreateInstance: Strip(c.PFN_vkCreateInstance) = undefined;
pub var vkCreatePipelineLayout: Strip(c.PFN_vkCreatePipelineLayout) = undefined;
pub var vkCreateQueryPool: Strip(c.PFN_vkCreateQueryPool) = undefined;
pub var vkCreateSemaphore: Strip(c.PFN_vkCreateSemaphore) = undefined;
pub var vkCreateShaderModule: Strip(c.PFN_vkCreateShaderModule) = undefined;
pub var vkCreateSwapchainKHR: Strip(c.PFN_vkCreateSwapchainKHR) = undefined;
pub var vkDestroyBuffer: Strip(c.PFN_vkDestroyBuffer) = undefined;
pub var vkDestroyCommandPool: Strip(c.PFN_vkDestroyCommandPool) = undefined;
pub var vkDestroyDevice: Strip(c.PFN_vkDestroyDevice) = undefined;
pub var vkDestroyFence: Strip(c.PFN_vkDestroyFence) = undefined;
pub var vkDestroyImage: Strip(c.PFN_vkDestroyImage) = undefined;
pub var vkDestroyImageView: Strip(c.PFN_vkDestroyImageView) = undefined;
pub var vkDestroyInstance: Strip(c.PFN_vkDestroyInstance) = undefined;
pub var vkDestroyPipeline: Strip(c.PFN_vkDestroyPipeline) = undefined;
pub var vkDestroyPipelineLayout: Strip(c.PFN_vkDestroyPipelineLayout) = undefined;
pub var vkDestroyQueryPool: Strip(c.PFN_vkDestroyQueryPool) = undefined;
pub var vkDestroySemaphore: Strip(c.PFN_vkDestroySemaphore) = undefined;
pub var vkDestroyShaderModule: Strip(c.PFN_vkDestroyShaderModule) = undefined;
pub var vkDestroySurfaceKHR: Strip(c.PFN_vkDestroySurfaceKHR) = undefined;
pub var vkDestroySwapchainKHR: Strip(c.PFN_vkDestroySwapchainKHR) = undefined;
pub var vkDeviceWaitIdle: Strip(c.PFN_vkDeviceWaitIdle) = undefined;
pub var vkEndCommandBuffer: Strip(c.PFN_vkEndCommandBuffer) = undefined;
pub var vkEnumerateDeviceExtensionProperties: Strip(c.PFN_vkEnumerateDeviceExtensionProperties) = undefined;
pub var vkEnumerateInstanceExtensionProperties: Strip(c.PFN_vkEnumerateInstanceExtensionProperties) = undefined;
pub var vkEnumerateInstanceLayerProperties: Strip(c.PFN_vkEnumerateInstanceLayerProperties) = undefined;
pub var vkEnumeratePhysicalDevices: Strip(c.PFN_vkEnumeratePhysicalDevices) = undefined;
pub var vkFreeCommandBuffers: Strip(c.PFN_vkFreeCommandBuffers) = undefined;
pub var vkFreeMemory: Strip(c.PFN_vkFreeMemory) = undefined;
pub var vkGetBufferDeviceAddress: Strip(c.PFN_vkGetBufferDeviceAddress) = undefined;
pub var vkGetBufferMemoryRequirements: Strip(c.PFN_vkGetBufferMemoryRequirements) = undefined;
pub var vkGetDeviceProcAddr: Strip(c.PFN_vkGetDeviceProcAddr) = undefined;
pub var vkGetDeviceQueue: Strip(c.PFN_vkGetDeviceQueue) = undefined;
pub var vkGetImageMemoryRequirements: Strip(c.PFN_vkGetImageMemoryRequirements) = undefined;
pub var vkGetInstanceProcAddr: Strip(c.PFN_vkGetInstanceProcAddr) = undefined;
pub var vkGetPhysicalDeviceFeatures: Strip(c.PFN_vkGetPhysicalDeviceFeatures) = undefined;
pub var vkGetPhysicalDeviceFeatures2: Strip(c.PFN_vkGetPhysicalDeviceFeatures2) = undefined;
pub var vkGetPhysicalDeviceFormatProperties: Strip(c.PFN_vkGetPhysicalDeviceFormatProperties) = undefined;
pub var vkGetPhysicalDeviceMemoryProperties: Strip(c.PFN_vkGetPhysicalDeviceMemoryProperties) = undefined;
pub var vkGetPhysicalDeviceProperties: Strip(c.PFN_vkGetPhysicalDeviceProperties) = undefined;
pub var vkGetPhysicalDeviceQueueFamilyProperties: Strip(c.PFN_vkGetPhysicalDeviceQueueFamilyProperties) = undefined;
pub var vkGetPhysicalDeviceSurfaceCapabilitiesKHR: Strip(c.PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR) = undefined;
pub var vkGetPhysicalDeviceSurfaceFormatsKHR: Strip(c.PFN_vkGetPhysicalDeviceSurfaceFormatsKHR) = undefined;
pub var vkGetPhysicalDeviceSurfacePresentModesKHR: Strip(c.PFN_vkGetPhysicalDeviceSurfacePresentModesKHR) = undefined;
pub var vkGetPhysicalDeviceSurfaceSupportKHR: Strip(c.PFN_vkGetPhysicalDeviceSurfaceSupportKHR) = undefined;
pub var vkGetQueryPoolResults: Strip(c.PFN_vkGetQueryPoolResults) = undefined;
pub var vkGetSwapchainImagesKHR: Strip(c.PFN_vkGetSwapchainImagesKHR) = undefined;
pub var vkMapMemory: Strip(c.PFN_vkMapMemory) = undefined;
pub var vkQueuePresentKHR: Strip(c.PFN_vkQueuePresentKHR) = undefined;
pub var vkQueueSubmit: Strip(c.PFN_vkQueueSubmit) = undefined;
pub var vkResetCommandBuffer: Strip(c.PFN_vkResetCommandBuffer) = undefined;
pub var vkResetFences: Strip(c.PFN_vkResetFences) = undefined;
pub var vkWaitForFences: Strip(c.PFN_vkWaitForFences) = undefined;

var library: ?std.DynLib = null;
var get_instance_proc_addr: Strip(c.PFN_vkGetInstanceProcAddr) = undefined;
var global_loaded = false;
var instance_loaded = false;

pub fn loaded() bool {
    return global_loaded;
}

/// dlopens the system loader and resolves the NULL-scope (global) functions.
/// Idempotent; call once before any vk.* use.
pub fn load() !void {
    if (global_loaded) return;
    var lib = std.DynLib.open("libvulkan.so.1") catch {
        std.debug.print("nitro/vulkan: cannot open libvulkan.so.1 — install the Vulkan loader (vulkan-icd-loader)\n", .{});
        return error.VulkanLoaderMissing;
    };
    library = lib;
    const sym = lib.lookup(Strip(c.PFN_vkGetInstanceProcAddr), "vkGetInstanceProcAddr") orelse {
        std.debug.print("nitro/vulkan: libvulkan.so.1 has no vkGetInstanceProcAddr\n", .{});
        return error.VulkanLoaderBroken;
    };
    get_instance_proc_addr = sym;
    inline for (global_functions) |name| try fill(name, null);
    global_loaded = true;
}

/// Resolves the instance- and device-scoped functions against `instance`.
/// The returned trampolines stay valid for the instance's lifetime, so this
/// runs once per successful vkCreateInstance.
pub fn loadInstance(instance: c.VkInstance) !void {
    if (instance_loaded) return;
    if (!global_loaded) return error.VulkanLoaderMissing;
    inline for (instance_functions) |name| try fill(name, instance);
    instance_loaded = true;
}

fn fill(comptime name: [:0]const u8, instance: c.VkInstance) !void {
    const p = get_instance_proc_addr(instance, name.ptr);
    if (p == null) {
        std.debug.print("nitro/vulkan: loader has no {s}\n", .{name});
        return error.VulkanFunctionMissing;
    }
    @field(@This(), name) = @ptrCast(p.?);
}

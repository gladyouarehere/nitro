//! Shared build-generated Vulkan bindings. vulkan.zig and vulkan_load.zig
//! must use the same module so their C types have the same identity.
pub const c = @import("c_vulkan");

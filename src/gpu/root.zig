//! gpu — raw Vulkan 1.3 backend: instance/device/swapchain/pipelines/
//! allocator; Renderer seam interface (decision #3).

const std = @import("std");

pub const vulkan = @import("vulkan.zig");

test {
    _ = vulkan;
    std.testing.refAllDecls(vulkan);
}

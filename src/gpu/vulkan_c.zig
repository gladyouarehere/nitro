//! The single Vulkan header import for the whole editor. vulkan.zig and
//! vulkan_load.zig must see the SAME imported types (two independent
//! @cImports produce distinct incompatible Zig types), so the cImport lives
//! here and both sides import it.
pub const c = @cImport({
    @cInclude("time.h"); // clock_gettime for FrameStats
    @cInclude("vulkan/vulkan.h");
});

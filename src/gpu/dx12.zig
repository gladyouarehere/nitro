//! Raw D3D12 renderer: solid quads and atlas-free analytic Bezier text.
//!
//! Windows twin of src/gpu/vulkan.zig: the same public surface, the same
//! frame-loop semantics, the same device-loss contract. Structural deviations
//! are D3D12 idioms and documented inline; behavioural mirrors are marked.
//!
//! Frame slots own persistent-mapped (UPLOAD-heap) vertices/indices/glyph
//! jobs, a DEFAULT-heap prepared-curve buffer written by the glyph compute
//! prepass, per-frame command allocators and one fence per queue. Waiting the
//! frame fence protects ALL slot reuse, including compute resources. The
//! compute queue signals a per-slot fence; the graphics queue inserts a
//! Wait(fence, value) before executing — the D3D12 translation of Vulkan's
//! binary-semaphore overlap. Compute N is independent of graphics N-1. A
//! dedicated COMPUTE queue is preferred; a second DIRECT queue is the honest
//! fallback that cannot promise overlap and is never reported as concurrency.
//!
//! Timestamp queries bracket compute and graphics-complete intervals; a
//! ResolveQueryData into a per-frame READBACK buffer lands the ticks where
//! the fence-waited CPU can read them. Fence-completed results measure actual
//! intersections with previous graphics; merely having independent queues is
//! never reported as observed concurrency. CPU input→submit remains exact;
//! photon estimation lives in run.zig.
//!
//! The flip-model swapchain negotiates a FRAME_LATENCY_WAITABLE_OBJECT with
//! MaximumFrameLatency 1: the CPU throttle point is the waitable-object wait
//! (plus the per-slot fence wait), measured as `acquire_wait_ns` — the same
//! honest measurement vkAcquireNextImageKHR fed. ALLOW_TEARING +
//! SyncInterval 0 when supported (Windows-idiomatic lowest latency), fallback
//! SyncInterval 1. Resize rebuilds swapchain objects; device loss
//! (DXGI_ERROR_DEVICE_REMOVED/RESET/HUNG) destroys all device-scoped state,
//! recreates it, and asks the caller to upload immutable outlines again.
//! NITRO_FAULT_DEVICE_LOST[_SITE/_REPEAT] exercises the same recovery path.
//! DXGI frame statistics are sampled after Present through
//! IDXGISwapChainMedia when available, with IDXGISwapChain's
//! GetFrameStatistics fallback. The runtime may return DISJOINT or no usable
//! timestamp, so run.zig keeps the photon number explicitly labeled as
//! measured only when a sample was accepted and otherwise reports vblank math.
//!
//! Resources are bound through ONE shader-visible CBV/SRV/UAV descriptor
//! heap: every buffer a shader reads gets an SRV (or, for the compute
//! prepass output, a UAV) view placed into the heap at allocation time, and
//! the pipelines bind per-slot views with 1-descriptor root descriptor
//! TABLES (SetGraphicsRootDescriptorTable / SetComputeRootDescriptorTable).
//! Root descriptors (SetRoot*View over a raw VA) are unusable on current
//! Windows 26200 + Blackwell drivers: CreateRootSignature rejects any
//! signature carrying SRV/UAV root descriptors (E_NOINTERFACE), so the
//! binding design is descriptor tables everywhere. The only scalars travel
//! as root constants (b0: 14 dwords for 2D pipelines, 20 for the mesh
//! pipeline). Register layout is UNCHANGED from the committed HLSL
//! (D3D12-NOTES.md §2): t0 outlines / t1 prepared / t2 jobs for 2D, t0 mesh
//! vertices for the depth pass, t0/t1/u0 for the glyph prepass.
//!
//! Root signatures are built in-process (D3D12_VERSIONED_ROOT_SIGNATURE_DESC
//! 1.2 → D3D12SerializeVersionedRootSignature → CreateRootSignature) and
//! passed explicitly to every PSO (pRootSignature). The RTS0 blobs embedded
//! in the committed .cso files cannot be used: CreateRootSignature rejects
//! raw RTS0 payloads (E_INVALIDARG — it demands a full DXBC container), and
//! the shipped containers fail round-trip validation on this toolchain.
//! The .cso signatures stay only as the unit tests' grammar reference; the
//! built signatures keep their exact parameter shape (same registers, same
//! counts), so the shaders' expectations are unchanged.
//!
//! The 3D pass is a genuine per-pass toggle (decision #4): with `depth` off
//! there is no depth image, no mesh pipeline and one rendering scope, exactly
//! as before. With it on, a frame carrying a scene renders pass 1 (colour
//! CLEAR + depth CLEAR to 0, reverse-Z, GREATER, back faces culled) and then
//! the 2D pass over it, so UI and labels compose on top of the depth-tested
//! geometry without ever sharing its state. Mesh vertices are pulled through
//! root SRV t0 by SV_VertexID; only the index buffer is bound. The mesh pass
//! owns its own root signature so neither block constrains the other.
//!
//! No texture atlas, subpixel cache, frame-time glyph baking, or per-frame GPU
//! allocation. Exact box-filter integration of line/quadratic/cubic outlines
//! is performed in text_ps. Vertex layout remains frozen at 20 bytes. Debug
//! builds enable the D3D12 debug layer (the validation analogue).
const std = @import("std");
const builtin = @import("builtin");
const batcher = @import("../ui/batcher.zig");
const capture_mod = @import("capture.zig");
const mesh_mod = @import("../ui/mesh.zig");
const math = @import("../core/math.zig");
const outline = @import("../text/outline.zig");

/// Hand-pinned D3D12/DXGI COM surface: the translate-c output of the
/// Windows SDK 10.0.26100.0 headers (d3d12.h + dxgi1_6.h), generated once
/// through the compiler in-process translation path and pinned here. The
/// hosts out-of-process translate-c.exe crashes translating d3d12.h, so
/// @cImport of these headers cannot compile through `zig build`. The set
/// is the transitive closure of everything this backend references; COM
/// vtables are positional, so each interface lists its full inherited
/// method chain.
const c = struct {
    const __root = @This();

    pub const wchar_t = c_ushort;

    pub const DWORD = c_ulong;

    pub const ULONG_PTR = c_ulonglong;

    pub const BYTE = u8;

    pub const LONGLONG = c_longlong;

    pub const ULONG = c_ulong;

    pub const WINBOOL = c_int;

    pub const BOOL = c_int;

    pub const FLOAT = f32;

    pub const LPVOID = ?*anyopaque;

    pub const INT = c_int;

    pub const UINT = c_uint;

    pub const UINT8 = u8;

    pub const UINT16 = c_ushort;

    pub const UINT64 = c_ulonglong;

    pub const SIZE_T = ULONG_PTR;

    pub const LONG = c_long;

    pub const WCHAR = wchar_t;

    pub const HANDLE = ?*anyopaque;

    pub const HRESULT = LONG;

    const struct_unnamed_3 = extern struct {
        LowPart: DWORD = 0,
        HighPart: LONG = 0,
    };

    const struct_unnamed_4 = extern struct {
        LowPart: DWORD = 0,
        HighPart: LONG = 0,
    };

    pub const union__LARGE_INTEGER = extern union {
        unnamed_0: struct_unnamed_3,
        u: struct_unnamed_4,
        QuadPart: LONGLONG,
    };

    pub const LARGE_INTEGER = union__LARGE_INTEGER;

    pub const struct__LUID = extern struct {
        LowPart: DWORD = 0,
        HighPart: LONG = 0,
    };

    pub const LUID = struct__LUID;

    pub const struct__GUID = extern struct {
        Data1: c_ulong = 0,
        Data2: c_ushort = 0,
        Data3: c_ushort = 0,
        Data4: [8]u8 = @import("std").mem.zeroes([8]u8),
    };

    pub const GUID = struct__GUID;

    pub const IID = GUID;

    pub const struct_HINSTANCE__ = extern struct {
        unused: c_int = 0,
    };

    pub const HINSTANCE = [*c]struct_HINSTANCE__;

    pub const HMODULE = HINSTANCE;

    pub const struct_HWND__ = extern struct {
        unused: c_int = 0,
    };

    pub const HWND = [*c]struct_HWND__;

    pub const struct_HMONITOR__ = extern struct {
        unused: c_int = 0,
    };

    pub const HMONITOR = [*c]struct_HMONITOR__;

    pub const struct_tagRECT = extern struct {
        left: LONG = 0,
        top: LONG = 0,
        right: LONG = 0,
        bottom: LONG = 0,
    };

    pub const RECT = struct_tagRECT;

    pub const struct_tagPOINT = extern struct {
        x: LONG = 0,
        y: LONG = 0,
    };

    pub const POINT = struct_tagPOINT;

    pub const struct__SECURITY_ATTRIBUTES = extern struct {
        nLength: DWORD = 0,
        lpSecurityDescriptor: LPVOID = null,
        bInheritHandle: WINBOOL = 0,
    };

    pub const SECURITY_ATTRIBUTES = struct__SECURITY_ATTRIBUTES;

    pub const struct_IUnknownVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IUnknown, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IUnknown) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IUnknown) callconv(.c) ULONG = null,
    };

    pub const IUnknownVtbl = struct_IUnknownVtbl;

    pub const struct_IUnknown = extern struct {
        lpVtbl: [*c]IUnknownVtbl = null,
    };

    pub const IUnknown = struct_IUnknown;

    pub const ID3D12DeviceChild = struct_ID3D12DeviceChild;

    pub const struct_ID3D12DeviceChildVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12DeviceChild, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12DeviceChild) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12DeviceChild) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12DeviceChild, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12DeviceChild, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12DeviceChild, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12DeviceChild, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12DeviceChild, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
    };

    pub const ID3D12DeviceChildVtbl = struct_ID3D12DeviceChildVtbl;

    pub const struct_ID3D12DeviceChild = extern struct {
        lpVtbl: [*c]ID3D12DeviceChildVtbl = null,
    };

    pub const ID3D12Pageable = struct_ID3D12Pageable;

    pub const struct_ID3D12PageableVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12Pageable, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12Pageable) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12Pageable) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12Pageable, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12Pageable, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12Pageable, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12Pageable, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12Pageable, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
    };

    pub const ID3D12PageableVtbl = struct_ID3D12PageableVtbl;

    pub const struct_ID3D12Pageable = extern struct {
        lpVtbl: [*c]ID3D12PageableVtbl = null,
    };

    pub const ID3D12Heap = struct_ID3D12Heap;

    pub const D3D12_HEAP_TYPE_DEFAULT: c_int = 1;

    pub const D3D12_HEAP_TYPE_UPLOAD: c_int = 2;

    pub const D3D12_HEAP_TYPE_READBACK: c_int = 3;

    pub const enum_D3D12_HEAP_TYPE = c_uint;

    pub const D3D12_HEAP_TYPE = enum_D3D12_HEAP_TYPE;

    pub const enum_D3D12_CPU_PAGE_PROPERTY = c_uint;

    pub const D3D12_CPU_PAGE_PROPERTY = enum_D3D12_CPU_PAGE_PROPERTY;

    pub const enum_D3D12_MEMORY_POOL = c_uint;

    pub const D3D12_MEMORY_POOL = enum_D3D12_MEMORY_POOL;

    pub const struct_D3D12_HEAP_PROPERTIES = extern struct {
        Type: D3D12_HEAP_TYPE = @import("std").mem.zeroes(D3D12_HEAP_TYPE),
        CPUPageProperty: D3D12_CPU_PAGE_PROPERTY = @import("std").mem.zeroes(D3D12_CPU_PAGE_PROPERTY),
        MemoryPoolPreference: D3D12_MEMORY_POOL = @import("std").mem.zeroes(D3D12_MEMORY_POOL),
        CreationNodeMask: UINT = 0,
        VisibleNodeMask: UINT = 0,
    };

    pub const D3D12_HEAP_PROPERTIES = struct_D3D12_HEAP_PROPERTIES;

    pub const D3D12_HEAP_FLAG_NONE: c_int = 0;

    pub const enum_D3D12_HEAP_FLAGS = c_uint;

    pub const D3D12_HEAP_FLAGS = enum_D3D12_HEAP_FLAGS;

    pub const struct_D3D12_HEAP_DESC = extern struct {
        SizeInBytes: UINT64 = 0,
        Properties: D3D12_HEAP_PROPERTIES = @import("std").mem.zeroes(D3D12_HEAP_PROPERTIES),
        Alignment: UINT64 = 0,
        Flags: D3D12_HEAP_FLAGS = @import("std").mem.zeroes(D3D12_HEAP_FLAGS),
    };

    pub const D3D12_HEAP_DESC = struct_D3D12_HEAP_DESC;

    pub const struct_ID3D12HeapVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12Heap, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12Heap) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12Heap) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12Heap, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12Heap, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12Heap, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12Heap, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12Heap, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]ID3D12Heap, __ret: [*c]D3D12_HEAP_DESC) callconv(.c) [*c]D3D12_HEAP_DESC = null,
    };

    pub const ID3D12HeapVtbl = struct_ID3D12HeapVtbl;

    pub const struct_ID3D12Heap = extern struct {
        lpVtbl: [*c]ID3D12HeapVtbl = null,
    };

    pub const ID3D12Resource = struct_ID3D12Resource;

    pub const struct_D3D12_RANGE = extern struct {
        Begin: SIZE_T = 0,
        End: SIZE_T = 0,
    };

    pub const D3D12_RANGE = struct_D3D12_RANGE;

    pub const D3D12_RESOURCE_DIMENSION_BUFFER: c_int = 1;

    pub const D3D12_RESOURCE_DIMENSION_TEXTURE2D: c_int = 3;

    pub const enum_D3D12_RESOURCE_DIMENSION = c_uint;

    pub const D3D12_RESOURCE_DIMENSION = enum_D3D12_RESOURCE_DIMENSION;

    pub const DXGI_FORMAT_UNKNOWN: c_uint = 0;

    pub const DXGI_FORMAT_R16G16B16A16_FLOAT: c_uint = 10;

    pub const DXGI_FORMAT_R32G32_FLOAT: c_uint = 16;

    pub const DXGI_FORMAT_R8G8B8A8_TYPELESS: c_uint = 27;

    pub const DXGI_FORMAT_R8G8B8A8_UNORM: c_uint = 28;

    pub const DXGI_FORMAT_D32_FLOAT: c_uint = 40;

    pub const DXGI_FORMAT_R32_UINT: c_uint = 42;

    pub const DXGI_FORMAT_D24_UNORM_S8_UINT: c_uint = 45;

    pub const DXGI_FORMAT_D16_UNORM: c_uint = 55;

    pub const DXGI_FORMAT_R16_UINT: c_uint = 57;

    pub const DXGI_FORMAT_B8G8R8A8_UNORM: c_uint = 87;

    pub const DXGI_FORMAT_B8G8R8A8_TYPELESS: c_uint = 90;

    pub const enum_DXGI_FORMAT = c_uint;

    pub const DXGI_FORMAT = enum_DXGI_FORMAT;

    pub const struct_DXGI_SAMPLE_DESC = extern struct {
        Count: UINT = 0,
        Quality: UINT = 0,
    };

    pub const DXGI_SAMPLE_DESC = struct_DXGI_SAMPLE_DESC;

    pub const D3D12_TEXTURE_LAYOUT_UNKNOWN: c_int = 0;

    pub const D3D12_TEXTURE_LAYOUT_ROW_MAJOR: c_int = 1;

    pub const enum_D3D12_TEXTURE_LAYOUT = c_uint;

    pub const D3D12_TEXTURE_LAYOUT = enum_D3D12_TEXTURE_LAYOUT;

    pub const D3D12_RESOURCE_FLAG_NONE: c_int = 0;

    pub const D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL: c_int = 2;

    pub const D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS: c_int = 4;

    pub const D3D12_RESOURCE_FLAG_DENY_SHADER_RESOURCE: c_int = 8;

    pub const enum_D3D12_RESOURCE_FLAGS = c_uint;

    pub const D3D12_RESOURCE_FLAGS = enum_D3D12_RESOURCE_FLAGS;

    pub const struct_D3D12_RESOURCE_DESC = extern struct {
        Dimension: D3D12_RESOURCE_DIMENSION = @import("std").mem.zeroes(D3D12_RESOURCE_DIMENSION),
        Alignment: UINT64 = 0,
        Width: UINT64 = 0,
        Height: UINT = 0,
        DepthOrArraySize: UINT16 = 0,
        MipLevels: UINT16 = 0,
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        SampleDesc: DXGI_SAMPLE_DESC = @import("std").mem.zeroes(DXGI_SAMPLE_DESC),
        Layout: D3D12_TEXTURE_LAYOUT = @import("std").mem.zeroes(D3D12_TEXTURE_LAYOUT),
        Flags: D3D12_RESOURCE_FLAGS = @import("std").mem.zeroes(D3D12_RESOURCE_FLAGS),
    };

    pub const D3D12_RESOURCE_DESC = struct_D3D12_RESOURCE_DESC;

    pub const D3D12_GPU_VIRTUAL_ADDRESS = UINT64;

    pub const struct_D3D12_BOX = extern struct {
        left: UINT = 0,
        top: UINT = 0,
        front: UINT = 0,
        right: UINT = 0,
        bottom: UINT = 0,
        back: UINT = 0,
    };

    pub const D3D12_BOX = struct_D3D12_BOX;

    pub const struct_ID3D12ResourceVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12Resource, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12Resource) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12Resource) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12Resource, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12Resource, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12Resource, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12Resource, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12Resource, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Map: ?*const fn (This: [*c]ID3D12Resource, sub_resource: UINT, read_range: [*c]const D3D12_RANGE, data: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Unmap: ?*const fn (This: [*c]ID3D12Resource, sub_resource: UINT, written_range: [*c]const D3D12_RANGE) callconv(.c) void = null,
        GetDesc: ?*const fn (This: [*c]ID3D12Resource, __ret: [*c]D3D12_RESOURCE_DESC) callconv(.c) [*c]D3D12_RESOURCE_DESC = null,
        GetGPUVirtualAddress: ?*const fn (This: [*c]ID3D12Resource) callconv(.c) D3D12_GPU_VIRTUAL_ADDRESS = null,
        WriteToSubresource: ?*const fn (This: [*c]ID3D12Resource, dst_sub_resource: UINT, dst_box: [*c]const D3D12_BOX, src_data: ?*const anyopaque, src_row_pitch: UINT, src_slice_pitch: UINT) callconv(.c) HRESULT = null,
        ReadFromSubresource: ?*const fn (This: [*c]ID3D12Resource, dst_data: ?*anyopaque, dst_row_pitch: UINT, dst_slice_pitch: UINT, src_sub_resource: UINT, src_box: [*c]const D3D12_BOX) callconv(.c) HRESULT = null,
        GetHeapProperties: ?*const fn (This: [*c]ID3D12Resource, heap_properties: [*c]D3D12_HEAP_PROPERTIES, flags: [*c]D3D12_HEAP_FLAGS) callconv(.c) HRESULT = null,
    };

    pub const ID3D12ResourceVtbl = struct_ID3D12ResourceVtbl;

    pub const struct_ID3D12Resource = extern struct {
        lpVtbl: [*c]ID3D12ResourceVtbl = null,
    };

    pub const ID3D12CommandList = struct_ID3D12CommandList;

    pub const D3D12_COMMAND_LIST_TYPE_DIRECT: c_int = 0;

    pub const D3D12_COMMAND_LIST_TYPE_COMPUTE: c_int = 2;

    pub const enum_D3D12_COMMAND_LIST_TYPE = c_uint;

    pub const D3D12_COMMAND_LIST_TYPE = enum_D3D12_COMMAND_LIST_TYPE;

    pub const struct_ID3D12CommandListVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12CommandList, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12CommandList) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12CommandList) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12CommandList, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12CommandList, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12CommandList, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12CommandList, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12CommandList, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetType: ?*const fn (This: [*c]ID3D12CommandList) callconv(.c) D3D12_COMMAND_LIST_TYPE = null,
    };

    pub const ID3D12CommandListVtbl = struct_ID3D12CommandListVtbl;

    pub const struct_ID3D12CommandList = extern struct {
        lpVtbl: [*c]ID3D12CommandListVtbl = null,
    };

    pub const ID3D12DescriptorHeap = struct_ID3D12DescriptorHeap;

    pub const D3D12_DESCRIPTOR_HEAP_TYPE_RTV: c_int = 2;

    pub const D3D12_DESCRIPTOR_HEAP_TYPE_DSV: c_int = 3;

    pub const enum_D3D12_DESCRIPTOR_HEAP_TYPE = c_uint;

    pub const D3D12_DESCRIPTOR_HEAP_TYPE = enum_D3D12_DESCRIPTOR_HEAP_TYPE;

    pub const D3D12_DESCRIPTOR_HEAP_FLAG_NONE: c_int = 0;

    pub const enum_D3D12_DESCRIPTOR_HEAP_FLAGS = c_uint;

    pub const D3D12_DESCRIPTOR_HEAP_FLAGS = enum_D3D12_DESCRIPTOR_HEAP_FLAGS;

    pub const struct_D3D12_DESCRIPTOR_HEAP_DESC = extern struct {
        Type: D3D12_DESCRIPTOR_HEAP_TYPE = @import("std").mem.zeroes(D3D12_DESCRIPTOR_HEAP_TYPE),
        NumDescriptors: UINT = 0,
        Flags: D3D12_DESCRIPTOR_HEAP_FLAGS = @import("std").mem.zeroes(D3D12_DESCRIPTOR_HEAP_FLAGS),
        NodeMask: UINT = 0,
    };

    pub const D3D12_DESCRIPTOR_HEAP_DESC = struct_D3D12_DESCRIPTOR_HEAP_DESC;

    pub const struct_D3D12_CPU_DESCRIPTOR_HANDLE = extern struct {
        ptr: SIZE_T = 0,
    };

    pub const D3D12_CPU_DESCRIPTOR_HANDLE = struct_D3D12_CPU_DESCRIPTOR_HANDLE;

    pub const struct_D3D12_GPU_DESCRIPTOR_HANDLE = extern struct {
        ptr: UINT64 = 0,
    };

    pub const D3D12_GPU_DESCRIPTOR_HANDLE = struct_D3D12_GPU_DESCRIPTOR_HANDLE;

    pub const struct_ID3D12DescriptorHeapVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12DescriptorHeap, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12DescriptorHeap) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12DescriptorHeap) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12DescriptorHeap, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12DescriptorHeap, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12DescriptorHeap, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12DescriptorHeap, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12DescriptorHeap, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]ID3D12DescriptorHeap, __ret: [*c]D3D12_DESCRIPTOR_HEAP_DESC) callconv(.c) [*c]D3D12_DESCRIPTOR_HEAP_DESC = null,
        GetCPUDescriptorHandleForHeapStart: ?*const fn (This: [*c]ID3D12DescriptorHeap, __ret: [*c]D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.c) [*c]D3D12_CPU_DESCRIPTOR_HANDLE = null,
        GetGPUDescriptorHandleForHeapStart: ?*const fn (This: [*c]ID3D12DescriptorHeap, __ret: [*c]D3D12_GPU_DESCRIPTOR_HANDLE) callconv(.c) [*c]D3D12_GPU_DESCRIPTOR_HANDLE = null,
    };

    pub const ID3D12DescriptorHeapVtbl = struct_ID3D12DescriptorHeapVtbl;

    pub const struct_ID3D12DescriptorHeap = extern struct {
        lpVtbl: [*c]ID3D12DescriptorHeapVtbl = null,
    };

    pub const ID3D12QueryHeap = struct_ID3D12QueryHeap;

    pub const struct_ID3D12QueryHeapVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12QueryHeap, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12QueryHeap) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12QueryHeap) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12QueryHeap, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12QueryHeap, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12QueryHeap, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12QueryHeap, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12QueryHeap, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
    };

    pub const ID3D12QueryHeapVtbl = struct_ID3D12QueryHeapVtbl;

    pub const struct_ID3D12QueryHeap = extern struct {
        lpVtbl: [*c]ID3D12QueryHeapVtbl = null,
    };

    pub const ID3D12CommandSignature = struct_ID3D12CommandSignature;

    pub const struct_ID3D12CommandSignatureVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12CommandSignature, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12CommandSignature) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12CommandSignature) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12CommandSignature, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12CommandSignature, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12CommandSignature, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12CommandSignature, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12CommandSignature, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
    };

    pub const ID3D12CommandSignatureVtbl = struct_ID3D12CommandSignatureVtbl;

    pub const struct_ID3D12CommandSignature = extern struct {
        lpVtbl: [*c]ID3D12CommandSignatureVtbl = null,
    };

    pub const ID3D12GraphicsCommandList = struct_ID3D12GraphicsCommandList;

    pub const struct_ID3D12CommandAllocatorVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12CommandAllocator, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12CommandAllocator) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12CommandAllocator) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12CommandAllocator, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12CommandAllocator, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12CommandAllocator, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12CommandAllocator, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12CommandAllocator, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Reset: ?*const fn (This: [*c]ID3D12CommandAllocator) callconv(.c) HRESULT = null,
    };

    pub const ID3D12CommandAllocatorVtbl = struct_ID3D12CommandAllocatorVtbl;

    pub const struct_ID3D12CommandAllocator = extern struct {
        lpVtbl: [*c]ID3D12CommandAllocatorVtbl = null,
    };

    pub const ID3D12CommandAllocator = struct_ID3D12CommandAllocator;

    pub const struct_ID3D10BlobVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D10Blob, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D10Blob) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D10Blob) callconv(.c) ULONG = null,
        GetBufferPointer: ?*const fn (This: [*c]ID3D10Blob) callconv(.c) ?*anyopaque = null,
        GetBufferSize: ?*const fn (This: [*c]ID3D10Blob) callconv(.c) SIZE_T = null,
    };

    pub const ID3D10BlobVtbl = struct_ID3D10BlobVtbl;

    pub const struct_ID3D10Blob = extern struct {
        lpVtbl: [*c]ID3D10BlobVtbl = null,
    };

    pub const ID3D10Blob = struct_ID3D10Blob;

    pub const ID3DBlob = ID3D10Blob;

    pub const struct_ID3D12PipelineStateVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12PipelineState, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12PipelineState) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12PipelineState) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12PipelineState, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12PipelineState, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12PipelineState, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12PipelineState, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12PipelineState, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetCachedBlob: ?*const fn (This: [*c]ID3D12PipelineState, blob: [*c][*c]ID3DBlob) callconv(.c) HRESULT = null,
    };

    pub const ID3D12PipelineStateVtbl = struct_ID3D12PipelineStateVtbl;

    pub const struct_ID3D12PipelineState = extern struct {
        lpVtbl: [*c]ID3D12PipelineStateVtbl = null,
    };

    pub const ID3D12PipelineState = struct_ID3D12PipelineState;

    pub const enum_D3D12_TEXTURE_COPY_TYPE = c_uint;

    pub const D3D12_TEXTURE_COPY_TYPE = enum_D3D12_TEXTURE_COPY_TYPE;

    pub const struct_D3D12_SUBRESOURCE_FOOTPRINT = extern struct {
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        Width: UINT = 0,
        Height: UINT = 0,
        Depth: UINT = 0,
        RowPitch: UINT = 0,
    };

    pub const D3D12_SUBRESOURCE_FOOTPRINT = struct_D3D12_SUBRESOURCE_FOOTPRINT;

    pub const struct_D3D12_PLACED_SUBRESOURCE_FOOTPRINT = extern struct {
        Offset: UINT64 = 0,
        Footprint: D3D12_SUBRESOURCE_FOOTPRINT = @import("std").mem.zeroes(D3D12_SUBRESOURCE_FOOTPRINT),
    };

    pub const D3D12_PLACED_SUBRESOURCE_FOOTPRINT = struct_D3D12_PLACED_SUBRESOURCE_FOOTPRINT;

    const union_unnamed_418 = extern union {
        PlacedFootprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT,
        SubresourceIndex: UINT,
    };

    pub const struct_D3D12_TEXTURE_COPY_LOCATION = extern struct {
        pResource: [*c]ID3D12Resource = null,
        Type: D3D12_TEXTURE_COPY_TYPE = @import("std").mem.zeroes(D3D12_TEXTURE_COPY_TYPE),
        unnamed_0: union_unnamed_418 = @import("std").mem.zeroes(union_unnamed_418),
    };

    pub const D3D12_TEXTURE_COPY_LOCATION = struct_D3D12_TEXTURE_COPY_LOCATION;

    pub const struct_D3D12_TILED_RESOURCE_COORDINATE = extern struct {
        X: UINT = 0,
        Y: UINT = 0,
        Z: UINT = 0,
        Subresource: UINT = 0,
    };

    pub const D3D12_TILED_RESOURCE_COORDINATE = struct_D3D12_TILED_RESOURCE_COORDINATE;

    pub const struct_D3D12_TILE_REGION_SIZE = extern struct {
        NumTiles: UINT = 0,
        UseBox: WINBOOL = 0,
        Width: UINT = 0,
        Height: UINT16 = 0,
        Depth: UINT16 = 0,
    };

    pub const D3D12_TILE_REGION_SIZE = struct_D3D12_TILE_REGION_SIZE;

    pub const enum_D3D12_TILE_COPY_FLAGS = c_uint;

    pub const D3D12_TILE_COPY_FLAGS = enum_D3D12_TILE_COPY_FLAGS;

    pub const enum_D3D_PRIMITIVE_TOPOLOGY = c_uint;

    pub const D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST: enum_D3D_PRIMITIVE_TOPOLOGY = 4;

    pub const D3D_PRIMITIVE_TOPOLOGY = enum_D3D_PRIMITIVE_TOPOLOGY;

    pub const D3D12_PRIMITIVE_TOPOLOGY = D3D_PRIMITIVE_TOPOLOGY;

    pub const struct_D3D12_VIEWPORT = extern struct {
        TopLeftX: FLOAT = 0,
        TopLeftY: FLOAT = 0,
        Width: FLOAT = 0,
        Height: FLOAT = 0,
        MinDepth: FLOAT = 0,
        MaxDepth: FLOAT = 0,
    };

    pub const D3D12_VIEWPORT = struct_D3D12_VIEWPORT;

    pub const D3D12_RECT = RECT;

    pub const enum_D3D12_RESOURCE_BARRIER_TYPE = c_uint;

    pub const D3D12_RESOURCE_BARRIER_TYPE = enum_D3D12_RESOURCE_BARRIER_TYPE;

    pub const enum_D3D12_RESOURCE_BARRIER_FLAGS = c_uint;

    pub const D3D12_RESOURCE_BARRIER_FLAGS = enum_D3D12_RESOURCE_BARRIER_FLAGS;

    pub const D3D12_RESOURCE_STATE_COMMON: c_int = 0;

    pub const D3D12_RESOURCE_STATE_DEPTH_WRITE: c_int = 16;

    pub const D3D12_RESOURCE_STATE_COPY_DEST: c_int = 1024;

    pub const D3D12_RESOURCE_STATE_GENERIC_READ: c_int = 2755;

    pub const enum_D3D12_RESOURCE_STATES = c_uint;

    pub const D3D12_RESOURCE_STATES = enum_D3D12_RESOURCE_STATES;

    pub const struct_D3D12_RESOURCE_TRANSITION_BARRIER = extern struct {
        pResource: [*c]ID3D12Resource = null,
        Subresource: UINT = 0,
        StateBefore: D3D12_RESOURCE_STATES = @import("std").mem.zeroes(D3D12_RESOURCE_STATES),
        StateAfter: D3D12_RESOURCE_STATES = @import("std").mem.zeroes(D3D12_RESOURCE_STATES),
    };

    pub const D3D12_RESOURCE_TRANSITION_BARRIER = struct_D3D12_RESOURCE_TRANSITION_BARRIER;

    pub const struct_D3D12_RESOURCE_ALIASING_BARRIER_ALIASING = extern struct {
        pResourceBefore: [*c]ID3D12Resource = null,
        pResourceAfter: [*c]ID3D12Resource = null,
    };

    pub const D3D12_RESOURCE_ALIASING_BARRIER = struct_D3D12_RESOURCE_ALIASING_BARRIER_ALIASING;

    pub const struct_D3D12_RESOURCE_UAV_BARRIER = extern struct {
        pResource: [*c]ID3D12Resource = null,
    };

    pub const D3D12_RESOURCE_UAV_BARRIER = struct_D3D12_RESOURCE_UAV_BARRIER;

    const union_unnamed_419 = extern union {
        Transition: D3D12_RESOURCE_TRANSITION_BARRIER,
        Aliasing: D3D12_RESOURCE_ALIASING_BARRIER,
        UAV: D3D12_RESOURCE_UAV_BARRIER,
    };

    pub const struct_D3D12_RESOURCE_BARRIER = extern struct {
        Type: D3D12_RESOURCE_BARRIER_TYPE = @import("std").mem.zeroes(D3D12_RESOURCE_BARRIER_TYPE),
        Flags: D3D12_RESOURCE_BARRIER_FLAGS = @import("std").mem.zeroes(D3D12_RESOURCE_BARRIER_FLAGS),
        unnamed_0: union_unnamed_419 = @import("std").mem.zeroes(union_unnamed_419),
    };

    pub const D3D12_RESOURCE_BARRIER = struct_D3D12_RESOURCE_BARRIER;

    pub const struct_ID3D12RootSignatureVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12RootSignature, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12RootSignature) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12RootSignature) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12RootSignature, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12RootSignature, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12RootSignature, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12RootSignature, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12RootSignature, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
    };

    pub const ID3D12RootSignatureVtbl = struct_ID3D12RootSignatureVtbl;

    pub const struct_ID3D12RootSignature = extern struct {
        lpVtbl: [*c]ID3D12RootSignatureVtbl = null,
    };

    pub const ID3D12RootSignature = struct_ID3D12RootSignature;

    pub const struct_D3D12_INDEX_BUFFER_VIEW = extern struct {
        BufferLocation: D3D12_GPU_VIRTUAL_ADDRESS = 0,
        SizeInBytes: UINT = 0,
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
    };

    pub const D3D12_INDEX_BUFFER_VIEW = struct_D3D12_INDEX_BUFFER_VIEW;

    pub const struct_D3D12_VERTEX_BUFFER_VIEW = extern struct {
        BufferLocation: D3D12_GPU_VIRTUAL_ADDRESS = 0,
        SizeInBytes: UINT = 0,
        StrideInBytes: UINT = 0,
    };

    pub const D3D12_VERTEX_BUFFER_VIEW = struct_D3D12_VERTEX_BUFFER_VIEW;

    pub const struct_D3D12_STREAM_OUTPUT_BUFFER_VIEW = extern struct {
        BufferLocation: D3D12_GPU_VIRTUAL_ADDRESS = 0,
        SizeInBytes: UINT64 = 0,
        BufferFilledSizeLocation: D3D12_GPU_VIRTUAL_ADDRESS = 0,
    };

    pub const D3D12_STREAM_OUTPUT_BUFFER_VIEW = struct_D3D12_STREAM_OUTPUT_BUFFER_VIEW;

    pub const D3D12_CLEAR_FLAG_DEPTH: c_int = 1;

    pub const enum_D3D12_CLEAR_FLAGS = c_uint;

    pub const D3D12_CLEAR_FLAGS = enum_D3D12_CLEAR_FLAGS;

    pub const struct_D3D12_DISCARD_REGION = extern struct {
        NumRects: UINT = 0,
        pRects: [*c]const D3D12_RECT = null,
        FirstSubresource: UINT = 0,
        NumSubresources: UINT = 0,
    };

    pub const D3D12_DISCARD_REGION = struct_D3D12_DISCARD_REGION;

    pub const D3D12_QUERY_TYPE_OCCLUSION: c_int = 0;

    pub const D3D12_QUERY_TYPE_TIMESTAMP: c_int = 2;

    pub const enum_D3D12_QUERY_TYPE = c_uint;

    pub const D3D12_QUERY_TYPE = enum_D3D12_QUERY_TYPE;

    pub const enum_D3D12_PREDICATION_OP = c_uint;

    pub const D3D12_PREDICATION_OP = enum_D3D12_PREDICATION_OP;

    pub const struct_ID3D12GraphicsCommandListVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12GraphicsCommandList, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12GraphicsCommandList) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12GraphicsCommandList) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12GraphicsCommandList, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12GraphicsCommandList, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12GraphicsCommandList, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12GraphicsCommandList, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12GraphicsCommandList, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetType: ?*const fn (This: [*c]ID3D12GraphicsCommandList) callconv(.c) D3D12_COMMAND_LIST_TYPE = null,
        Close: ?*const fn (This: [*c]ID3D12GraphicsCommandList) callconv(.c) HRESULT = null,
        Reset: ?*const fn (This: [*c]ID3D12GraphicsCommandList, allocator: [*c]ID3D12CommandAllocator, initial_state: [*c]ID3D12PipelineState) callconv(.c) HRESULT = null,
        ClearState: ?*const fn (This: [*c]ID3D12GraphicsCommandList, pipeline_state: [*c]ID3D12PipelineState) callconv(.c) void = null,
        DrawInstanced: ?*const fn (This: [*c]ID3D12GraphicsCommandList, vertex_count_per_instance: UINT, instance_count: UINT, start_vertex_location: UINT, start_instance_location: UINT) callconv(.c) void = null,
        DrawIndexedInstanced: ?*const fn (This: [*c]ID3D12GraphicsCommandList, index_count_per_instance: UINT, instance_count: UINT, start_vertex_location: UINT, base_vertex_location: INT, start_instance_location: UINT) callconv(.c) void = null,
        Dispatch: ?*const fn (This: [*c]ID3D12GraphicsCommandList, x: UINT, u: UINT, z: UINT) callconv(.c) void = null,
        CopyBufferRegion: ?*const fn (This: [*c]ID3D12GraphicsCommandList, dst_buffer: [*c]ID3D12Resource, dst_offset: UINT64, src_buffer: [*c]ID3D12Resource, src_offset: UINT64, byte_count: UINT64) callconv(.c) void = null,
        CopyTextureRegion: ?*const fn (This: [*c]ID3D12GraphicsCommandList, dst: [*c]const D3D12_TEXTURE_COPY_LOCATION, dst_x: UINT, dst_y: UINT, dst_z: UINT, src: [*c]const D3D12_TEXTURE_COPY_LOCATION, src_box: [*c]const D3D12_BOX) callconv(.c) void = null,
        CopyResource: ?*const fn (This: [*c]ID3D12GraphicsCommandList, dst_resource: [*c]ID3D12Resource, src_resource: [*c]ID3D12Resource) callconv(.c) void = null,
        CopyTiles: ?*const fn (This: [*c]ID3D12GraphicsCommandList, tiled_resource: [*c]ID3D12Resource, tile_region_start_coordinate: [*c]const D3D12_TILED_RESOURCE_COORDINATE, tile_region_size: [*c]const D3D12_TILE_REGION_SIZE, buffer: [*c]ID3D12Resource, buffer_offset: UINT64, flags: D3D12_TILE_COPY_FLAGS) callconv(.c) void = null,
        ResolveSubresource: ?*const fn (This: [*c]ID3D12GraphicsCommandList, dst_resource: [*c]ID3D12Resource, dst_sub_resource: UINT, src_resource: [*c]ID3D12Resource, src_sub_resource: UINT, format: DXGI_FORMAT) callconv(.c) void = null,
        IASetPrimitiveTopology: ?*const fn (This: [*c]ID3D12GraphicsCommandList, primitive_topology: D3D12_PRIMITIVE_TOPOLOGY) callconv(.c) void = null,
        RSSetViewports: ?*const fn (This: [*c]ID3D12GraphicsCommandList, viewport_count: UINT, viewports: [*c]const D3D12_VIEWPORT) callconv(.c) void = null,
        RSSetScissorRects: ?*const fn (This: [*c]ID3D12GraphicsCommandList, rect_count: UINT, rects: [*c]const D3D12_RECT) callconv(.c) void = null,
        OMSetBlendFactor: ?*const fn (This: [*c]ID3D12GraphicsCommandList, blend_factor: [*c]const FLOAT) callconv(.c) void = null,
        OMSetStencilRef: ?*const fn (This: [*c]ID3D12GraphicsCommandList, stencil_ref: UINT) callconv(.c) void = null,
        SetPipelineState: ?*const fn (This: [*c]ID3D12GraphicsCommandList, pipeline_state: [*c]ID3D12PipelineState) callconv(.c) void = null,
        ResourceBarrier: ?*const fn (This: [*c]ID3D12GraphicsCommandList, barrier_count: UINT, barriers: [*c]const D3D12_RESOURCE_BARRIER) callconv(.c) void = null,
        ExecuteBundle: ?*const fn (This: [*c]ID3D12GraphicsCommandList, command_list: [*c]ID3D12GraphicsCommandList) callconv(.c) void = null,
        SetDescriptorHeaps: ?*const fn (This: [*c]ID3D12GraphicsCommandList, heap_count: UINT, heaps: [*c]const [*c]ID3D12DescriptorHeap) callconv(.c) void = null,
        SetComputeRootSignature: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_signature: [*c]ID3D12RootSignature) callconv(.c) void = null,
        SetGraphicsRootSignature: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_signature: [*c]ID3D12RootSignature) callconv(.c) void = null,
        SetComputeRootDescriptorTable: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, base_descriptor: D3D12_GPU_DESCRIPTOR_HANDLE) callconv(.c) void = null,
        SetGraphicsRootDescriptorTable: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, base_descriptor: D3D12_GPU_DESCRIPTOR_HANDLE) callconv(.c) void = null,
        SetComputeRoot32BitConstant: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, data: UINT, dst_offset: UINT) callconv(.c) void = null,
        SetGraphicsRoot32BitConstant: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, data: UINT, dst_offset: UINT) callconv(.c) void = null,
        SetComputeRoot32BitConstants: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, constant_count: UINT, data: ?*const anyopaque, dst_offset: UINT) callconv(.c) void = null,
        SetGraphicsRoot32BitConstants: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, constant_count: UINT, data: ?*const anyopaque, dst_offset: UINT) callconv(.c) void = null,
        SetComputeRootConstantBufferView: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, address: D3D12_GPU_VIRTUAL_ADDRESS) callconv(.c) void = null,
        SetGraphicsRootConstantBufferView: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, address: D3D12_GPU_VIRTUAL_ADDRESS) callconv(.c) void = null,
        SetComputeRootShaderResourceView: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, address: D3D12_GPU_VIRTUAL_ADDRESS) callconv(.c) void = null,
        SetGraphicsRootShaderResourceView: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, address: D3D12_GPU_VIRTUAL_ADDRESS) callconv(.c) void = null,
        SetComputeRootUnorderedAccessView: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, address: D3D12_GPU_VIRTUAL_ADDRESS) callconv(.c) void = null,
        SetGraphicsRootUnorderedAccessView: ?*const fn (This: [*c]ID3D12GraphicsCommandList, root_parameter_index: UINT, address: D3D12_GPU_VIRTUAL_ADDRESS) callconv(.c) void = null,
        IASetIndexBuffer: ?*const fn (This: [*c]ID3D12GraphicsCommandList, view: [*c]const D3D12_INDEX_BUFFER_VIEW) callconv(.c) void = null,
        IASetVertexBuffers: ?*const fn (This: [*c]ID3D12GraphicsCommandList, start_slot: UINT, view_count: UINT, views: [*c]const D3D12_VERTEX_BUFFER_VIEW) callconv(.c) void = null,
        SOSetTargets: ?*const fn (This: [*c]ID3D12GraphicsCommandList, start_slot: UINT, view_count: UINT, views: [*c]const D3D12_STREAM_OUTPUT_BUFFER_VIEW) callconv(.c) void = null,
        OMSetRenderTargets: ?*const fn (This: [*c]ID3D12GraphicsCommandList, render_target_descriptor_count: UINT, render_target_descriptors: [*c]const D3D12_CPU_DESCRIPTOR_HANDLE, single_descriptor_handle: WINBOOL, depth_stencil_descriptor: [*c]const D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.c) void = null,
        ClearDepthStencilView: ?*const fn (This: [*c]ID3D12GraphicsCommandList, dsv: D3D12_CPU_DESCRIPTOR_HANDLE, flags: D3D12_CLEAR_FLAGS, depth: FLOAT, stencil: UINT8, rect_count: UINT, rects: [*c]const D3D12_RECT) callconv(.c) void = null,
        ClearRenderTargetView: ?*const fn (This: [*c]ID3D12GraphicsCommandList, rtv: D3D12_CPU_DESCRIPTOR_HANDLE, color: [*c]const FLOAT, rect_count: UINT, rects: [*c]const D3D12_RECT) callconv(.c) void = null,
        ClearUnorderedAccessViewUint: ?*const fn (This: [*c]ID3D12GraphicsCommandList, gpu_handle: D3D12_GPU_DESCRIPTOR_HANDLE, cpu_handle: D3D12_CPU_DESCRIPTOR_HANDLE, resource: [*c]ID3D12Resource, values: [*c]const UINT, rect_count: UINT, rects: [*c]const D3D12_RECT) callconv(.c) void = null,
        ClearUnorderedAccessViewFloat: ?*const fn (This: [*c]ID3D12GraphicsCommandList, gpu_handle: D3D12_GPU_DESCRIPTOR_HANDLE, cpu_handle: D3D12_CPU_DESCRIPTOR_HANDLE, resource: [*c]ID3D12Resource, values: [*c]const f32, rect_count: UINT, rects: [*c]const D3D12_RECT) callconv(.c) void = null,
        DiscardResource: ?*const fn (This: [*c]ID3D12GraphicsCommandList, resource: [*c]ID3D12Resource, region: [*c]const D3D12_DISCARD_REGION) callconv(.c) void = null,
        BeginQuery: ?*const fn (This: [*c]ID3D12GraphicsCommandList, heap: [*c]ID3D12QueryHeap, @"type": D3D12_QUERY_TYPE, index: UINT) callconv(.c) void = null,
        EndQuery: ?*const fn (This: [*c]ID3D12GraphicsCommandList, heap: [*c]ID3D12QueryHeap, @"type": D3D12_QUERY_TYPE, index: UINT) callconv(.c) void = null,
        ResolveQueryData: ?*const fn (This: [*c]ID3D12GraphicsCommandList, heap: [*c]ID3D12QueryHeap, @"type": D3D12_QUERY_TYPE, start_index: UINT, query_count: UINT, dst_buffer: [*c]ID3D12Resource, aligned_dst_buffer_offset: UINT64) callconv(.c) void = null,
        SetPredication: ?*const fn (This: [*c]ID3D12GraphicsCommandList, buffer: [*c]ID3D12Resource, aligned_buffer_offset: UINT64, operation: D3D12_PREDICATION_OP) callconv(.c) void = null,
        SetMarker: ?*const fn (This: [*c]ID3D12GraphicsCommandList, metadata: UINT, data: ?*const anyopaque, size: UINT) callconv(.c) void = null,
        BeginEvent: ?*const fn (This: [*c]ID3D12GraphicsCommandList, metadata: UINT, data: ?*const anyopaque, size: UINT) callconv(.c) void = null,
        EndEvent: ?*const fn (This: [*c]ID3D12GraphicsCommandList) callconv(.c) void = null,
        ExecuteIndirect: ?*const fn (This: [*c]ID3D12GraphicsCommandList, command_signature: [*c]ID3D12CommandSignature, max_command_count: UINT, arg_buffer: [*c]ID3D12Resource, arg_buffer_offset: UINT64, count_buffer: [*c]ID3D12Resource, count_buffer_offset: UINT64) callconv(.c) void = null,
    };

    pub const ID3D12GraphicsCommandListVtbl = struct_ID3D12GraphicsCommandListVtbl;

    pub const struct_ID3D12GraphicsCommandList = extern struct {
        lpVtbl: [*c]ID3D12GraphicsCommandListVtbl = null,
    };

    pub const ID3D12CommandQueue = struct_ID3D12CommandQueue;

    pub const enum_D3D12_TILE_RANGE_FLAGS = c_uint;

    pub const D3D12_TILE_RANGE_FLAGS = enum_D3D12_TILE_RANGE_FLAGS;

    pub const enum_D3D12_TILE_MAPPING_FLAGS = c_uint;

    pub const D3D12_TILE_MAPPING_FLAGS = enum_D3D12_TILE_MAPPING_FLAGS;

    pub const struct_ID3D12FenceVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12Fence, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12Fence) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12Fence) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12Fence, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12Fence, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12Fence, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12Fence, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12Fence, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetCompletedValue: ?*const fn (This: [*c]ID3D12Fence) callconv(.c) UINT64 = null,
        SetEventOnCompletion: ?*const fn (This: [*c]ID3D12Fence, value: UINT64, event: HANDLE) callconv(.c) HRESULT = null,
        Signal: ?*const fn (This: [*c]ID3D12Fence, value: UINT64) callconv(.c) HRESULT = null,
    };

    pub const ID3D12FenceVtbl = struct_ID3D12FenceVtbl;

    pub const struct_ID3D12Fence = extern struct {
        lpVtbl: [*c]ID3D12FenceVtbl = null,
    };

    pub const ID3D12Fence = struct_ID3D12Fence;

    pub const enum_D3D12_COMMAND_QUEUE_FLAGS = c_uint;

    pub const D3D12_COMMAND_QUEUE_FLAGS = enum_D3D12_COMMAND_QUEUE_FLAGS;

    pub const struct_D3D12_COMMAND_QUEUE_DESC = extern struct {
        Type: D3D12_COMMAND_LIST_TYPE = @import("std").mem.zeroes(D3D12_COMMAND_LIST_TYPE),
        Priority: INT = 0,
        Flags: D3D12_COMMAND_QUEUE_FLAGS = @import("std").mem.zeroes(D3D12_COMMAND_QUEUE_FLAGS),
        NodeMask: UINT = 0,
    };

    pub const D3D12_COMMAND_QUEUE_DESC = struct_D3D12_COMMAND_QUEUE_DESC;

    pub const struct_ID3D12CommandQueueVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12CommandQueue, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12CommandQueue) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12CommandQueue) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12CommandQueue, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12CommandQueue, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12CommandQueue, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12CommandQueue, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]ID3D12CommandQueue, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        UpdateTileMappings: ?*const fn (This: [*c]ID3D12CommandQueue, resource: [*c]ID3D12Resource, region_count: UINT, region_start_coordinates: [*c]const D3D12_TILED_RESOURCE_COORDINATE, region_sizes: [*c]const D3D12_TILE_REGION_SIZE, heap: [*c]ID3D12Heap, range_count: UINT, range_flags: [*c]const D3D12_TILE_RANGE_FLAGS, heap_range_offsets: [*c]const UINT, range_tile_counts: [*c]const UINT, flags: D3D12_TILE_MAPPING_FLAGS) callconv(.c) void = null,
        CopyTileMappings: ?*const fn (This: [*c]ID3D12CommandQueue, dst_resource: [*c]ID3D12Resource, dst_region_start_coordinate: [*c]const D3D12_TILED_RESOURCE_COORDINATE, src_resource: [*c]ID3D12Resource, src_region_start_coordinate: [*c]const D3D12_TILED_RESOURCE_COORDINATE, region_size: [*c]const D3D12_TILE_REGION_SIZE, flags: D3D12_TILE_MAPPING_FLAGS) callconv(.c) void = null,
        ExecuteCommandLists: ?*const fn (This: [*c]ID3D12CommandQueue, command_list_count: UINT, command_lists: [*c]const [*c]ID3D12CommandList) callconv(.c) void = null,
        SetMarker: ?*const fn (This: [*c]ID3D12CommandQueue, metadata: UINT, data: ?*const anyopaque, size: UINT) callconv(.c) void = null,
        BeginEvent: ?*const fn (This: [*c]ID3D12CommandQueue, metadata: UINT, data: ?*const anyopaque, size: UINT) callconv(.c) void = null,
        EndEvent: ?*const fn (This: [*c]ID3D12CommandQueue) callconv(.c) void = null,
        Signal: ?*const fn (This: [*c]ID3D12CommandQueue, fence: [*c]ID3D12Fence, value: UINT64) callconv(.c) HRESULT = null,
        Wait: ?*const fn (This: [*c]ID3D12CommandQueue, fence: [*c]ID3D12Fence, value: UINT64) callconv(.c) HRESULT = null,
        GetTimestampFrequency: ?*const fn (This: [*c]ID3D12CommandQueue, frequency: [*c]UINT64) callconv(.c) HRESULT = null,
        GetClockCalibration: ?*const fn (This: [*c]ID3D12CommandQueue, gpu_timestamp: [*c]UINT64, cpu_timestamp: [*c]UINT64) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]ID3D12CommandQueue, __ret: [*c]D3D12_COMMAND_QUEUE_DESC) callconv(.c) [*c]D3D12_COMMAND_QUEUE_DESC = null,
    };

    pub const ID3D12CommandQueueVtbl = struct_ID3D12CommandQueueVtbl;

    pub const struct_ID3D12CommandQueue = extern struct {
        lpVtbl: [*c]ID3D12CommandQueueVtbl = null,
    };

    pub const D3D12_FENCE_FLAG_NONE: c_int = 0;

    pub const enum_D3D12_FENCE_FLAGS = c_uint;

    pub const D3D12_FENCE_FLAGS = enum_D3D12_FENCE_FLAGS;

    pub const ID3D12Device = struct_ID3D12Device;

    pub const struct_D3D12_SHADER_BYTECODE = extern struct {
        pShaderBytecode: ?*const anyopaque = null,
        BytecodeLength: SIZE_T = 0,
    };

    pub const D3D12_SHADER_BYTECODE = struct_D3D12_SHADER_BYTECODE;

    pub const struct_D3D12_SO_DECLARATION_ENTRY = extern struct {
        Stream: UINT = 0,
        SemanticName: [*c]const u8 = null,
        SemanticIndex: UINT = 0,
        StartComponent: BYTE = 0,
        ComponentCount: BYTE = 0,
        OutputSlot: BYTE = 0,
    };

    pub const D3D12_SO_DECLARATION_ENTRY = struct_D3D12_SO_DECLARATION_ENTRY;

    pub const struct_D3D12_STREAM_OUTPUT_DESC = extern struct {
        pSODeclaration: [*c]const D3D12_SO_DECLARATION_ENTRY = null,
        NumEntries: UINT = 0,
        pBufferStrides: [*c]const UINT = null,
        NumStrides: UINT = 0,
        RasterizedStream: UINT = 0,
    };

    pub const D3D12_STREAM_OUTPUT_DESC = struct_D3D12_STREAM_OUTPUT_DESC;

    pub const D3D12_BLEND_ZERO: c_int = 1;

    pub const D3D12_BLEND_ONE: c_int = 2;

    pub const D3D12_BLEND_SRC_ALPHA: c_int = 5;

    pub const D3D12_BLEND_INV_SRC_ALPHA: c_int = 6;

    pub const enum_D3D12_BLEND = c_uint;

    pub const D3D12_BLEND = enum_D3D12_BLEND;

    pub const D3D12_BLEND_OP_ADD: c_int = 1;

    pub const enum_D3D12_BLEND_OP = c_uint;

    pub const D3D12_BLEND_OP = enum_D3D12_BLEND_OP;

    pub const D3D12_LOGIC_OP_NOOP: c_int = 4;

    pub const enum_D3D12_LOGIC_OP = c_uint;

    pub const D3D12_LOGIC_OP = enum_D3D12_LOGIC_OP;

    pub const struct_D3D12_RENDER_TARGET_BLEND_DESC = extern struct {
        BlendEnable: WINBOOL = 0,
        LogicOpEnable: WINBOOL = 0,
        SrcBlend: D3D12_BLEND = @import("std").mem.zeroes(D3D12_BLEND),
        DestBlend: D3D12_BLEND = @import("std").mem.zeroes(D3D12_BLEND),
        BlendOp: D3D12_BLEND_OP = @import("std").mem.zeroes(D3D12_BLEND_OP),
        SrcBlendAlpha: D3D12_BLEND = @import("std").mem.zeroes(D3D12_BLEND),
        DestBlendAlpha: D3D12_BLEND = @import("std").mem.zeroes(D3D12_BLEND),
        BlendOpAlpha: D3D12_BLEND_OP = @import("std").mem.zeroes(D3D12_BLEND_OP),
        LogicOp: D3D12_LOGIC_OP = @import("std").mem.zeroes(D3D12_LOGIC_OP),
        RenderTargetWriteMask: UINT8 = 0,
    };

    pub const D3D12_RENDER_TARGET_BLEND_DESC = struct_D3D12_RENDER_TARGET_BLEND_DESC;

    pub const struct_D3D12_BLEND_DESC = extern struct {
        AlphaToCoverageEnable: WINBOOL = 0,
        IndependentBlendEnable: WINBOOL = 0,
        RenderTarget: [8]D3D12_RENDER_TARGET_BLEND_DESC = @import("std").mem.zeroes([8]D3D12_RENDER_TARGET_BLEND_DESC),
    };

    pub const D3D12_BLEND_DESC = struct_D3D12_BLEND_DESC;

    pub const D3D12_FILL_MODE_SOLID: c_int = 3;

    pub const enum_D3D12_FILL_MODE = c_uint;

    pub const D3D12_FILL_MODE = enum_D3D12_FILL_MODE;

    pub const D3D12_CULL_MODE_NONE: c_int = 1;

    pub const D3D12_CULL_MODE_BACK: c_int = 3;

    pub const enum_D3D12_CULL_MODE = c_uint;

    pub const D3D12_CULL_MODE = enum_D3D12_CULL_MODE;

    pub const D3D12_CONSERVATIVE_RASTERIZATION_MODE_OFF: c_int = 0;

    pub const enum_D3D12_CONSERVATIVE_RASTERIZATION_MODE = c_uint;

    pub const D3D12_CONSERVATIVE_RASTERIZATION_MODE = enum_D3D12_CONSERVATIVE_RASTERIZATION_MODE;

    pub const struct_D3D12_RASTERIZER_DESC = extern struct {
        FillMode: D3D12_FILL_MODE = @import("std").mem.zeroes(D3D12_FILL_MODE),
        CullMode: D3D12_CULL_MODE = @import("std").mem.zeroes(D3D12_CULL_MODE),
        FrontCounterClockwise: WINBOOL = 0,
        DepthBias: INT = 0,
        DepthBiasClamp: FLOAT = 0,
        SlopeScaledDepthBias: FLOAT = 0,
        DepthClipEnable: WINBOOL = 0,
        MultisampleEnable: WINBOOL = 0,
        AntialiasedLineEnable: WINBOOL = 0,
        ForcedSampleCount: UINT = 0,
        ConservativeRaster: D3D12_CONSERVATIVE_RASTERIZATION_MODE = @import("std").mem.zeroes(D3D12_CONSERVATIVE_RASTERIZATION_MODE),
    };

    pub const D3D12_RASTERIZER_DESC = struct_D3D12_RASTERIZER_DESC;

    pub const D3D12_DEPTH_WRITE_MASK_ALL: c_int = 1;

    pub const enum_D3D12_DEPTH_WRITE_MASK = c_uint;

    pub const D3D12_DEPTH_WRITE_MASK = enum_D3D12_DEPTH_WRITE_MASK;

    pub const D3D12_COMPARISON_FUNC_GREATER: c_int = 5;

    pub const enum_D3D12_COMPARISON_FUNC = c_uint;

    pub const D3D12_COMPARISON_FUNC = enum_D3D12_COMPARISON_FUNC;

    pub const enum_D3D12_STENCIL_OP = c_uint;

    pub const D3D12_STENCIL_OP = enum_D3D12_STENCIL_OP;

    pub const struct_D3D12_DEPTH_STENCILOP_DESC = extern struct {
        StencilFailOp: D3D12_STENCIL_OP = @import("std").mem.zeroes(D3D12_STENCIL_OP),
        StencilDepthFailOp: D3D12_STENCIL_OP = @import("std").mem.zeroes(D3D12_STENCIL_OP),
        StencilPassOp: D3D12_STENCIL_OP = @import("std").mem.zeroes(D3D12_STENCIL_OP),
        StencilFunc: D3D12_COMPARISON_FUNC = @import("std").mem.zeroes(D3D12_COMPARISON_FUNC),
    };

    pub const D3D12_DEPTH_STENCILOP_DESC = struct_D3D12_DEPTH_STENCILOP_DESC;

    pub const struct_D3D12_DEPTH_STENCIL_DESC = extern struct {
        DepthEnable: WINBOOL = 0,
        DepthWriteMask: D3D12_DEPTH_WRITE_MASK = @import("std").mem.zeroes(D3D12_DEPTH_WRITE_MASK),
        DepthFunc: D3D12_COMPARISON_FUNC = @import("std").mem.zeroes(D3D12_COMPARISON_FUNC),
        StencilEnable: WINBOOL = 0,
        StencilReadMask: UINT8 = 0,
        StencilWriteMask: UINT8 = 0,
        FrontFace: D3D12_DEPTH_STENCILOP_DESC = @import("std").mem.zeroes(D3D12_DEPTH_STENCILOP_DESC),
        BackFace: D3D12_DEPTH_STENCILOP_DESC = @import("std").mem.zeroes(D3D12_DEPTH_STENCILOP_DESC),
    };

    pub const D3D12_DEPTH_STENCIL_DESC = struct_D3D12_DEPTH_STENCIL_DESC;

    pub const D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA: c_int = 0;

    pub const enum_D3D12_INPUT_CLASSIFICATION = c_uint;

    pub const D3D12_INPUT_CLASSIFICATION = enum_D3D12_INPUT_CLASSIFICATION;

    pub const struct_D3D12_INPUT_ELEMENT_DESC = extern struct {
        SemanticName: [*c]const u8 = null,
        SemanticIndex: UINT = 0,
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        InputSlot: UINT = 0,
        AlignedByteOffset: UINT = 0,
        InputSlotClass: D3D12_INPUT_CLASSIFICATION = @import("std").mem.zeroes(D3D12_INPUT_CLASSIFICATION),
        InstanceDataStepRate: UINT = 0,
    };

    pub const D3D12_INPUT_ELEMENT_DESC = struct_D3D12_INPUT_ELEMENT_DESC;

    pub const struct_D3D12_INPUT_LAYOUT_DESC = extern struct {
        pInputElementDescs: [*c]const D3D12_INPUT_ELEMENT_DESC = null,
        NumElements: UINT = 0,
    };

    pub const D3D12_INPUT_LAYOUT_DESC = struct_D3D12_INPUT_LAYOUT_DESC;

    pub const D3D12_INDEX_BUFFER_STRIP_CUT_VALUE_DISABLED: c_int = 0;

    pub const enum_D3D12_INDEX_BUFFER_STRIP_CUT_VALUE = c_uint;

    pub const D3D12_INDEX_BUFFER_STRIP_CUT_VALUE = enum_D3D12_INDEX_BUFFER_STRIP_CUT_VALUE;

    pub const D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE: c_int = 3;

    pub const enum_D3D12_PRIMITIVE_TOPOLOGY_TYPE = c_uint;

    pub const D3D12_PRIMITIVE_TOPOLOGY_TYPE = enum_D3D12_PRIMITIVE_TOPOLOGY_TYPE;

    pub const struct_D3D12_CACHED_PIPELINE_STATE = extern struct {
        pCachedBlob: ?*const anyopaque = null,
        CachedBlobSizeInBytes: SIZE_T = 0,
    };

    pub const D3D12_CACHED_PIPELINE_STATE = struct_D3D12_CACHED_PIPELINE_STATE;

    pub const enum_D3D12_PIPELINE_STATE_FLAGS = c_uint;

    pub const D3D12_PIPELINE_STATE_FLAGS = enum_D3D12_PIPELINE_STATE_FLAGS;

    pub const struct_D3D12_GRAPHICS_PIPELINE_STATE_DESC = extern struct {
        pRootSignature: [*c]ID3D12RootSignature = null,
        VS: D3D12_SHADER_BYTECODE = @import("std").mem.zeroes(D3D12_SHADER_BYTECODE),
        PS: D3D12_SHADER_BYTECODE = @import("std").mem.zeroes(D3D12_SHADER_BYTECODE),
        DS: D3D12_SHADER_BYTECODE = @import("std").mem.zeroes(D3D12_SHADER_BYTECODE),
        HS: D3D12_SHADER_BYTECODE = @import("std").mem.zeroes(D3D12_SHADER_BYTECODE),
        GS: D3D12_SHADER_BYTECODE = @import("std").mem.zeroes(D3D12_SHADER_BYTECODE),
        StreamOutput: D3D12_STREAM_OUTPUT_DESC = @import("std").mem.zeroes(D3D12_STREAM_OUTPUT_DESC),
        BlendState: D3D12_BLEND_DESC = @import("std").mem.zeroes(D3D12_BLEND_DESC),
        SampleMask: UINT = 0,
        RasterizerState: D3D12_RASTERIZER_DESC = @import("std").mem.zeroes(D3D12_RASTERIZER_DESC),
        DepthStencilState: D3D12_DEPTH_STENCIL_DESC = @import("std").mem.zeroes(D3D12_DEPTH_STENCIL_DESC),
        InputLayout: D3D12_INPUT_LAYOUT_DESC = @import("std").mem.zeroes(D3D12_INPUT_LAYOUT_DESC),
        IBStripCutValue: D3D12_INDEX_BUFFER_STRIP_CUT_VALUE = @import("std").mem.zeroes(D3D12_INDEX_BUFFER_STRIP_CUT_VALUE),
        PrimitiveTopologyType: D3D12_PRIMITIVE_TOPOLOGY_TYPE = @import("std").mem.zeroes(D3D12_PRIMITIVE_TOPOLOGY_TYPE),
        NumRenderTargets: UINT = 0,
        RTVFormats: [8]DXGI_FORMAT = @import("std").mem.zeroes([8]DXGI_FORMAT),
        DSVFormat: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        SampleDesc: DXGI_SAMPLE_DESC = @import("std").mem.zeroes(DXGI_SAMPLE_DESC),
        NodeMask: UINT = 0,
        CachedPSO: D3D12_CACHED_PIPELINE_STATE = @import("std").mem.zeroes(D3D12_CACHED_PIPELINE_STATE),
        Flags: D3D12_PIPELINE_STATE_FLAGS = @import("std").mem.zeroes(D3D12_PIPELINE_STATE_FLAGS),
    };

    pub const D3D12_GRAPHICS_PIPELINE_STATE_DESC = struct_D3D12_GRAPHICS_PIPELINE_STATE_DESC;

    pub const struct_D3D12_COMPUTE_PIPELINE_STATE_DESC = extern struct {
        pRootSignature: [*c]ID3D12RootSignature = null,
        CS: D3D12_SHADER_BYTECODE = @import("std").mem.zeroes(D3D12_SHADER_BYTECODE),
        NodeMask: UINT = 0,
        CachedPSO: D3D12_CACHED_PIPELINE_STATE = @import("std").mem.zeroes(D3D12_CACHED_PIPELINE_STATE),
        Flags: D3D12_PIPELINE_STATE_FLAGS = @import("std").mem.zeroes(D3D12_PIPELINE_STATE_FLAGS),
    };

    pub const D3D12_COMPUTE_PIPELINE_STATE_DESC = struct_D3D12_COMPUTE_PIPELINE_STATE_DESC;

    pub const D3D12_FEATURE_FORMAT_SUPPORT: c_int = 3;

    pub const D3D12_FEATURE_SHADER_MODEL: c_int = 7;

    pub const enum_D3D12_FEATURE = c_uint;

    pub const D3D12_FEATURE = enum_D3D12_FEATURE;

    pub const struct_D3D12_CONSTANT_BUFFER_VIEW_DESC = extern struct {
        BufferLocation: D3D12_GPU_VIRTUAL_ADDRESS = 0,
        SizeInBytes: UINT = 0,
    };

    pub const D3D12_CONSTANT_BUFFER_VIEW_DESC = struct_D3D12_CONSTANT_BUFFER_VIEW_DESC;

    pub const enum_D3D12_SRV_DIMENSION = c_uint;

    pub const D3D12_SRV_DIMENSION = enum_D3D12_SRV_DIMENSION;

    pub const enum_D3D12_BUFFER_SRV_FLAGS = c_uint;

    pub const D3D12_BUFFER_SRV_FLAGS = enum_D3D12_BUFFER_SRV_FLAGS;

    pub const struct_D3D12_BUFFER_SRV = extern struct {
        FirstElement: UINT64 = 0,
        NumElements: UINT = 0,
        StructureByteStride: UINT = 0,
        Flags: D3D12_BUFFER_SRV_FLAGS = @import("std").mem.zeroes(D3D12_BUFFER_SRV_FLAGS),
    };

    pub const D3D12_BUFFER_SRV = struct_D3D12_BUFFER_SRV;

    pub const struct_D3D12_TEX1D_SRV = extern struct {
        MostDetailedMip: UINT = 0,
        MipLevels: UINT = 0,
        ResourceMinLODClamp: FLOAT = 0,
    };

    pub const D3D12_TEX1D_SRV = struct_D3D12_TEX1D_SRV;

    pub const struct_D3D12_TEX1D_ARRAY_SRV = extern struct {
        MostDetailedMip: UINT = 0,
        MipLevels: UINT = 0,
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
        ResourceMinLODClamp: FLOAT = 0,
    };

    pub const D3D12_TEX1D_ARRAY_SRV = struct_D3D12_TEX1D_ARRAY_SRV;

    pub const struct_D3D12_TEX2D_SRV = extern struct {
        MostDetailedMip: UINT = 0,
        MipLevels: UINT = 0,
        PlaneSlice: UINT = 0,
        ResourceMinLODClamp: FLOAT = 0,
    };

    pub const D3D12_TEX2D_SRV = struct_D3D12_TEX2D_SRV;

    pub const struct_D3D12_TEX2D_ARRAY_SRV = extern struct {
        MostDetailedMip: UINT = 0,
        MipLevels: UINT = 0,
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
        PlaneSlice: UINT = 0,
        ResourceMinLODClamp: FLOAT = 0,
    };

    pub const D3D12_TEX2D_ARRAY_SRV = struct_D3D12_TEX2D_ARRAY_SRV;

    pub const struct_D3D12_TEX2DMS_SRV = extern struct {
        UnusedField_NothingToDefine: UINT = 0,
    };

    pub const D3D12_TEX2DMS_SRV = struct_D3D12_TEX2DMS_SRV;

    pub const struct_D3D12_TEX2DMS_ARRAY_SRV = extern struct {
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
    };

    pub const D3D12_TEX2DMS_ARRAY_SRV = struct_D3D12_TEX2DMS_ARRAY_SRV;

    pub const struct_D3D12_TEX3D_SRV = extern struct {
        MostDetailedMip: UINT = 0,
        MipLevels: UINT = 0,
        ResourceMinLODClamp: FLOAT = 0,
    };

    pub const D3D12_TEX3D_SRV = struct_D3D12_TEX3D_SRV;

    pub const struct_D3D12_TEXCUBE_SRV = extern struct {
        MostDetailedMip: UINT = 0,
        MipLevels: UINT = 0,
        ResourceMinLODClamp: FLOAT = 0,
    };

    pub const D3D12_TEXCUBE_SRV = struct_D3D12_TEXCUBE_SRV;

    pub const struct_D3D12_TEXCUBE_ARRAY_SRV = extern struct {
        MostDetailedMip: UINT = 0,
        MipLevels: UINT = 0,
        First2DArrayFace: UINT = 0,
        NumCubes: UINT = 0,
        ResourceMinLODClamp: FLOAT = 0,
    };

    pub const D3D12_TEXCUBE_ARRAY_SRV = struct_D3D12_TEXCUBE_ARRAY_SRV;

    pub const struct_D3D12_RAYTRACING_ACCELERATION_STRUCTURE_SRV = extern struct {
        Location: D3D12_GPU_VIRTUAL_ADDRESS = 0,
    };

    pub const D3D12_RAYTRACING_ACCELERATION_STRUCTURE_SRV = struct_D3D12_RAYTRACING_ACCELERATION_STRUCTURE_SRV;

    const union_unnamed_420 = extern union {
        Buffer: D3D12_BUFFER_SRV,
        Texture1D: D3D12_TEX1D_SRV,
        Texture1DArray: D3D12_TEX1D_ARRAY_SRV,
        Texture2D: D3D12_TEX2D_SRV,
        Texture2DArray: D3D12_TEX2D_ARRAY_SRV,
        Texture2DMS: D3D12_TEX2DMS_SRV,
        Texture2DMSArray: D3D12_TEX2DMS_ARRAY_SRV,
        Texture3D: D3D12_TEX3D_SRV,
        TextureCube: D3D12_TEXCUBE_SRV,
        TextureCubeArray: D3D12_TEXCUBE_ARRAY_SRV,
        RaytracingAccelerationStructure: D3D12_RAYTRACING_ACCELERATION_STRUCTURE_SRV,
    };

    pub const struct_D3D12_SHADER_RESOURCE_VIEW_DESC = extern struct {
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        ViewDimension: D3D12_SRV_DIMENSION = @import("std").mem.zeroes(D3D12_SRV_DIMENSION),
        Shader4ComponentMapping: UINT = 0,
        unnamed_0: union_unnamed_420 = @import("std").mem.zeroes(union_unnamed_420),
    };

    pub const D3D12_SHADER_RESOURCE_VIEW_DESC = struct_D3D12_SHADER_RESOURCE_VIEW_DESC;

    pub const enum_D3D12_UAV_DIMENSION = c_uint;

    pub const D3D12_UAV_DIMENSION = enum_D3D12_UAV_DIMENSION;

    pub const enum_D3D12_BUFFER_UAV_FLAGS = c_uint;

    pub const D3D12_BUFFER_UAV_FLAGS = enum_D3D12_BUFFER_UAV_FLAGS;

    pub const struct_D3D12_BUFFER_UAV = extern struct {
        FirstElement: UINT64 = 0,
        NumElements: UINT = 0,
        StructureByteStride: UINT = 0,
        CounterOffsetInBytes: UINT64 = 0,
        Flags: D3D12_BUFFER_UAV_FLAGS = @import("std").mem.zeroes(D3D12_BUFFER_UAV_FLAGS),
    };

    pub const D3D12_BUFFER_UAV = struct_D3D12_BUFFER_UAV;

    pub const struct_D3D12_TEX1D_UAV = extern struct {
        MipSlice: UINT = 0,
    };

    pub const D3D12_TEX1D_UAV = struct_D3D12_TEX1D_UAV;

    pub const struct_D3D12_TEX1D_ARRAY_UAV = extern struct {
        MipSlice: UINT = 0,
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
    };

    pub const D3D12_TEX1D_ARRAY_UAV = struct_D3D12_TEX1D_ARRAY_UAV;

    pub const struct_D3D12_TEX2D_UAV = extern struct {
        MipSlice: UINT = 0,
        PlaneSlice: UINT = 0,
    };

    pub const D3D12_TEX2D_UAV = struct_D3D12_TEX2D_UAV;

    pub const struct_D3D12_TEX2D_ARRAY_UAV = extern struct {
        MipSlice: UINT = 0,
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
        PlaneSlice: UINT = 0,
    };

    pub const D3D12_TEX2D_ARRAY_UAV = struct_D3D12_TEX2D_ARRAY_UAV;

    pub const struct_D3D12_TEX3D_UAV = extern struct {
        MipSlice: UINT = 0,
        FirstWSlice: UINT = 0,
        WSize: UINT = 0,
    };

    pub const D3D12_TEX3D_UAV = struct_D3D12_TEX3D_UAV;

    const union_unnamed_421 = extern union {
        Buffer: D3D12_BUFFER_UAV,
        Texture1D: D3D12_TEX1D_UAV,
        Texture1DArray: D3D12_TEX1D_ARRAY_UAV,
        Texture2D: D3D12_TEX2D_UAV,
        Texture2DArray: D3D12_TEX2D_ARRAY_UAV,
        Texture3D: D3D12_TEX3D_UAV,
    };

    pub const struct_D3D12_UNORDERED_ACCESS_VIEW_DESC = extern struct {
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        ViewDimension: D3D12_UAV_DIMENSION = @import("std").mem.zeroes(D3D12_UAV_DIMENSION),
        unnamed_0: union_unnamed_421 = @import("std").mem.zeroes(union_unnamed_421),
    };

    pub const D3D12_UNORDERED_ACCESS_VIEW_DESC = struct_D3D12_UNORDERED_ACCESS_VIEW_DESC;

    pub const enum_D3D12_RTV_DIMENSION = c_uint;

    pub const D3D12_RTV_DIMENSION = enum_D3D12_RTV_DIMENSION;

    pub const struct_D3D12_BUFFER_RTV = extern struct {
        FirstElement: UINT64 = 0,
        NumElements: UINT = 0,
    };

    pub const D3D12_BUFFER_RTV = struct_D3D12_BUFFER_RTV;

    pub const struct_D3D12_TEX1D_RTV = extern struct {
        MipSlice: UINT = 0,
    };

    pub const D3D12_TEX1D_RTV = struct_D3D12_TEX1D_RTV;

    pub const struct_D3D12_TEX1D_ARRAY_RTV = extern struct {
        MipSlice: UINT = 0,
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
    };

    pub const D3D12_TEX1D_ARRAY_RTV = struct_D3D12_TEX1D_ARRAY_RTV;

    pub const struct_D3D12_TEX2D_RTV = extern struct {
        MipSlice: UINT = 0,
        PlaneSlice: UINT = 0,
    };

    pub const D3D12_TEX2D_RTV = struct_D3D12_TEX2D_RTV;

    pub const struct_D3D12_TEX2D_ARRAY_RTV = extern struct {
        MipSlice: UINT = 0,
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
        PlaneSlice: UINT = 0,
    };

    pub const D3D12_TEX2D_ARRAY_RTV = struct_D3D12_TEX2D_ARRAY_RTV;

    pub const struct_D3D12_TEX2DMS_RTV = extern struct {
        UnusedField_NothingToDefine: UINT = 0,
    };

    pub const D3D12_TEX2DMS_RTV = struct_D3D12_TEX2DMS_RTV;

    pub const struct_D3D12_TEX2DMS_ARRAY_RTV = extern struct {
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
    };

    pub const D3D12_TEX2DMS_ARRAY_RTV = struct_D3D12_TEX2DMS_ARRAY_RTV;

    pub const struct_D3D12_TEX3D_RTV = extern struct {
        MipSlice: UINT = 0,
        FirstWSlice: UINT = 0,
        WSize: UINT = 0,
    };

    pub const D3D12_TEX3D_RTV = struct_D3D12_TEX3D_RTV;

    const union_unnamed_422 = extern union {
        Buffer: D3D12_BUFFER_RTV,
        Texture1D: D3D12_TEX1D_RTV,
        Texture1DArray: D3D12_TEX1D_ARRAY_RTV,
        Texture2D: D3D12_TEX2D_RTV,
        Texture2DArray: D3D12_TEX2D_ARRAY_RTV,
        Texture2DMS: D3D12_TEX2DMS_RTV,
        Texture2DMSArray: D3D12_TEX2DMS_ARRAY_RTV,
        Texture3D: D3D12_TEX3D_RTV,
    };

    pub const struct_D3D12_RENDER_TARGET_VIEW_DESC = extern struct {
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        ViewDimension: D3D12_RTV_DIMENSION = @import("std").mem.zeroes(D3D12_RTV_DIMENSION),
        unnamed_0: union_unnamed_422 = @import("std").mem.zeroes(union_unnamed_422),
    };

    pub const D3D12_RENDER_TARGET_VIEW_DESC = struct_D3D12_RENDER_TARGET_VIEW_DESC;

    pub const D3D12_DSV_DIMENSION_TEXTURE2D: c_int = 3;

    pub const enum_D3D12_DSV_DIMENSION = c_uint;

    pub const D3D12_DSV_DIMENSION = enum_D3D12_DSV_DIMENSION;

    pub const enum_D3D12_DSV_FLAGS = c_uint;

    pub const D3D12_DSV_FLAGS = enum_D3D12_DSV_FLAGS;

    pub const struct_D3D12_TEX1D_DSV = extern struct {
        MipSlice: UINT = 0,
    };

    pub const D3D12_TEX1D_DSV = struct_D3D12_TEX1D_DSV;

    pub const struct_D3D12_TEX1D_ARRAY_DSV = extern struct {
        MipSlice: UINT = 0,
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
    };

    pub const D3D12_TEX1D_ARRAY_DSV = struct_D3D12_TEX1D_ARRAY_DSV;

    pub const struct_D3D12_TEX2D_DSV = extern struct {
        MipSlice: UINT = 0,
    };

    pub const D3D12_TEX2D_DSV = struct_D3D12_TEX2D_DSV;

    pub const struct_D3D12_TEX2D_ARRAY_DSV = extern struct {
        MipSlice: UINT = 0,
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
    };

    pub const D3D12_TEX2D_ARRAY_DSV = struct_D3D12_TEX2D_ARRAY_DSV;

    pub const struct_D3D12_TEX2DMS_DSV = extern struct {
        UnusedField_NothingToDefine: UINT = 0,
    };

    pub const D3D12_TEX2DMS_DSV = struct_D3D12_TEX2DMS_DSV;

    pub const struct_D3D12_TEX2DMS_ARRAY_DSV = extern struct {
        FirstArraySlice: UINT = 0,
        ArraySize: UINT = 0,
    };

    pub const D3D12_TEX2DMS_ARRAY_DSV = struct_D3D12_TEX2DMS_ARRAY_DSV;

    const union_unnamed_423 = extern union {
        Texture1D: D3D12_TEX1D_DSV,
        Texture1DArray: D3D12_TEX1D_ARRAY_DSV,
        Texture2D: D3D12_TEX2D_DSV,
        Texture2DArray: D3D12_TEX2D_ARRAY_DSV,
        Texture2DMS: D3D12_TEX2DMS_DSV,
        Texture2DMSArray: D3D12_TEX2DMS_ARRAY_DSV,
    };

    pub const struct_D3D12_DEPTH_STENCIL_VIEW_DESC = extern struct {
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        ViewDimension: D3D12_DSV_DIMENSION = @import("std").mem.zeroes(D3D12_DSV_DIMENSION),
        Flags: D3D12_DSV_FLAGS = @import("std").mem.zeroes(D3D12_DSV_FLAGS),
        unnamed_0: union_unnamed_423 = @import("std").mem.zeroes(union_unnamed_423),
    };

    pub const D3D12_DEPTH_STENCIL_VIEW_DESC = struct_D3D12_DEPTH_STENCIL_VIEW_DESC;

    pub const enum_D3D12_FILTER = c_uint;

    pub const D3D12_FILTER = enum_D3D12_FILTER;

    pub const enum_D3D12_TEXTURE_ADDRESS_MODE = c_uint;

    pub const D3D12_TEXTURE_ADDRESS_MODE = enum_D3D12_TEXTURE_ADDRESS_MODE;

    pub const struct_D3D12_SAMPLER_DESC = extern struct {
        Filter: D3D12_FILTER = @import("std").mem.zeroes(D3D12_FILTER),
        AddressU: D3D12_TEXTURE_ADDRESS_MODE = @import("std").mem.zeroes(D3D12_TEXTURE_ADDRESS_MODE),
        AddressV: D3D12_TEXTURE_ADDRESS_MODE = @import("std").mem.zeroes(D3D12_TEXTURE_ADDRESS_MODE),
        AddressW: D3D12_TEXTURE_ADDRESS_MODE = @import("std").mem.zeroes(D3D12_TEXTURE_ADDRESS_MODE),
        MipLODBias: FLOAT = 0,
        MaxAnisotropy: UINT = 0,
        ComparisonFunc: D3D12_COMPARISON_FUNC = @import("std").mem.zeroes(D3D12_COMPARISON_FUNC),
        BorderColor: [4]FLOAT = @import("std").mem.zeroes([4]FLOAT),
        MinLOD: FLOAT = 0,
        MaxLOD: FLOAT = 0,
    };

    pub const D3D12_SAMPLER_DESC = struct_D3D12_SAMPLER_DESC;

    pub const struct_D3D12_RESOURCE_ALLOCATION_INFO = extern struct {
        SizeInBytes: UINT64 = 0,
        Alignment: UINT64 = 0,
    };

    pub const D3D12_RESOURCE_ALLOCATION_INFO = struct_D3D12_RESOURCE_ALLOCATION_INFO;

    pub const struct_D3D12_DEPTH_STENCIL_VALUE = extern struct {
        Depth: FLOAT = 0,
        Stencil: UINT8 = 0,
    };

    pub const D3D12_DEPTH_STENCIL_VALUE = struct_D3D12_DEPTH_STENCIL_VALUE;

    const union_unnamed_424 = extern union {
        Color: [4]FLOAT,
        DepthStencil: D3D12_DEPTH_STENCIL_VALUE,
    };

    pub const struct_D3D12_CLEAR_VALUE = extern struct {
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        unnamed_0: union_unnamed_424 = @import("std").mem.zeroes(union_unnamed_424),
    };

    pub const D3D12_CLEAR_VALUE = struct_D3D12_CLEAR_VALUE;

    pub const D3D12_QUERY_HEAP_TYPE_OCCLUSION: c_int = 0;

    pub const D3D12_QUERY_HEAP_TYPE_TIMESTAMP: c_int = 1;

    pub const enum_D3D12_QUERY_HEAP_TYPE = c_uint;

    pub const D3D12_QUERY_HEAP_TYPE = enum_D3D12_QUERY_HEAP_TYPE;

    pub const struct_D3D12_QUERY_HEAP_DESC = extern struct {
        Type: D3D12_QUERY_HEAP_TYPE = @import("std").mem.zeroes(D3D12_QUERY_HEAP_TYPE),
        Count: UINT = 0,
        NodeMask: UINT = 0,
    };

    pub const D3D12_QUERY_HEAP_DESC = struct_D3D12_QUERY_HEAP_DESC;

    pub const enum_D3D12_INDIRECT_ARGUMENT_TYPE = c_uint;

    pub const D3D12_INDIRECT_ARGUMENT_TYPE = enum_D3D12_INDIRECT_ARGUMENT_TYPE;

    const struct_unnamed_426 = extern struct {
        Slot: UINT = 0,
    };

    const struct_unnamed_427 = extern struct {
        RootParameterIndex: UINT = 0,
        DestOffsetIn32BitValues: UINT = 0,
        Num32BitValuesToSet: UINT = 0,
    };

    const struct_unnamed_428 = extern struct {
        RootParameterIndex: UINT = 0,
    };

    const struct_unnamed_429 = extern struct {
        RootParameterIndex: UINT = 0,
    };

    const struct_unnamed_430 = extern struct {
        RootParameterIndex: UINT = 0,
    };

    const union_unnamed_425 = extern union {
        VertexBuffer: struct_unnamed_426,
        Constant: struct_unnamed_427,
        ConstantBufferView: struct_unnamed_428,
        ShaderResourceView: struct_unnamed_429,
        UnorderedAccessView: struct_unnamed_430,
    };

    pub const struct_D3D12_INDIRECT_ARGUMENT_DESC = extern struct {
        Type: D3D12_INDIRECT_ARGUMENT_TYPE = @import("std").mem.zeroes(D3D12_INDIRECT_ARGUMENT_TYPE),
        unnamed_0: union_unnamed_425 = @import("std").mem.zeroes(union_unnamed_425),
    };

    pub const D3D12_INDIRECT_ARGUMENT_DESC = struct_D3D12_INDIRECT_ARGUMENT_DESC;

    pub const struct_D3D12_COMMAND_SIGNATURE_DESC = extern struct {
        ByteStride: UINT = 0,
        NumArgumentDescs: UINT = 0,
        pArgumentDescs: [*c]const D3D12_INDIRECT_ARGUMENT_DESC = null,
        NodeMask: UINT = 0,
    };

    pub const D3D12_COMMAND_SIGNATURE_DESC = struct_D3D12_COMMAND_SIGNATURE_DESC;

    pub const struct_D3D12_PACKED_MIP_INFO = extern struct {
        NumStandardMips: UINT8 = 0,
        NumPackedMips: UINT8 = 0,
        NumTilesForPackedMips: UINT = 0,
        StartTileIndexInOverallResource: UINT = 0,
    };

    pub const D3D12_PACKED_MIP_INFO = struct_D3D12_PACKED_MIP_INFO;

    pub const struct_D3D12_TILE_SHAPE = extern struct {
        WidthInTexels: UINT = 0,
        HeightInTexels: UINT = 0,
        DepthInTexels: UINT = 0,
    };

    pub const D3D12_TILE_SHAPE = struct_D3D12_TILE_SHAPE;

    pub const struct_D3D12_SUBRESOURCE_TILING = extern struct {
        WidthInTiles: UINT = 0,
        HeightInTiles: UINT16 = 0,
        DepthInTiles: UINT16 = 0,
        StartTileIndexInOverallResource: UINT = 0,
    };

    pub const D3D12_SUBRESOURCE_TILING = struct_D3D12_SUBRESOURCE_TILING;

    pub const struct_ID3D12DeviceVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12Device, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12Device) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12Device) callconv(.c) ULONG = null,
        GetPrivateData: ?*const fn (This: [*c]ID3D12Device, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        SetPrivateData: ?*const fn (This: [*c]ID3D12Device, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]ID3D12Device, guid: [*c]const GUID, data: [*c]const IUnknown) callconv(.c) HRESULT = null,
        SetName: ?*const fn (This: [*c]ID3D12Device, name: [*c]const WCHAR) callconv(.c) HRESULT = null,
        GetNodeCount: ?*const fn (This: [*c]ID3D12Device) callconv(.c) UINT = null,
        CreateCommandQueue: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_COMMAND_QUEUE_DESC, riid: [*c]const IID, command_queue: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CreateCommandAllocator: ?*const fn (This: [*c]ID3D12Device, @"type": D3D12_COMMAND_LIST_TYPE, riid: [*c]const IID, command_allocator: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CreateGraphicsPipelineState: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_GRAPHICS_PIPELINE_STATE_DESC, riid: [*c]const IID, pipeline_state: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CreateComputePipelineState: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_COMPUTE_PIPELINE_STATE_DESC, riid: [*c]const IID, pipeline_state: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CreateCommandList: ?*const fn (This: [*c]ID3D12Device, node_mask: UINT, @"type": D3D12_COMMAND_LIST_TYPE, command_allocator: [*c]ID3D12CommandAllocator, initial_pipeline_state: [*c]ID3D12PipelineState, riid: [*c]const IID, command_list: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CheckFeatureSupport: ?*const fn (This: [*c]ID3D12Device, feature: D3D12_FEATURE, feature_data: ?*anyopaque, feature_data_size: UINT) callconv(.c) HRESULT = null,
        CreateDescriptorHeap: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_DESCRIPTOR_HEAP_DESC, riid: [*c]const IID, descriptor_heap: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDescriptorHandleIncrementSize: ?*const fn (This: [*c]ID3D12Device, descriptor_heap_type: D3D12_DESCRIPTOR_HEAP_TYPE) callconv(.c) UINT = null,
        CreateRootSignature: ?*const fn (This: [*c]ID3D12Device, node_mask: UINT, bytecode: ?*const anyopaque, bytecode_length: SIZE_T, riid: [*c]const IID, root_signature: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CreateConstantBufferView: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_CONSTANT_BUFFER_VIEW_DESC, descriptor: D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.c) void = null,
        CreateShaderResourceView: ?*const fn (This: [*c]ID3D12Device, resource: [*c]ID3D12Resource, desc: [*c]const D3D12_SHADER_RESOURCE_VIEW_DESC, descriptor: D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.c) void = null,
        CreateUnorderedAccessView: ?*const fn (This: [*c]ID3D12Device, resource: [*c]ID3D12Resource, counter_resource: [*c]ID3D12Resource, desc: [*c]const D3D12_UNORDERED_ACCESS_VIEW_DESC, descriptor: D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.c) void = null,
        CreateRenderTargetView: ?*const fn (This: [*c]ID3D12Device, resource: [*c]ID3D12Resource, desc: [*c]const D3D12_RENDER_TARGET_VIEW_DESC, descriptor: D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.c) void = null,
        CreateDepthStencilView: ?*const fn (This: [*c]ID3D12Device, resource: [*c]ID3D12Resource, desc: [*c]const D3D12_DEPTH_STENCIL_VIEW_DESC, descriptor: D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.c) void = null,
        CreateSampler: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_SAMPLER_DESC, descriptor: D3D12_CPU_DESCRIPTOR_HANDLE) callconv(.c) void = null,
        CopyDescriptors: ?*const fn (This: [*c]ID3D12Device, dst_descriptor_range_count: UINT, dst_descriptor_range_offsets: [*c]const D3D12_CPU_DESCRIPTOR_HANDLE, dst_descriptor_range_sizes: [*c]const UINT, src_descriptor_range_count: UINT, src_descriptor_range_offsets: [*c]const D3D12_CPU_DESCRIPTOR_HANDLE, src_descriptor_range_sizes: [*c]const UINT, descriptor_heap_type: D3D12_DESCRIPTOR_HEAP_TYPE) callconv(.c) void = null,
        CopyDescriptorsSimple: ?*const fn (This: [*c]ID3D12Device, descriptor_count: UINT, dst_descriptor_range_offset: D3D12_CPU_DESCRIPTOR_HANDLE, src_descriptor_range_offset: D3D12_CPU_DESCRIPTOR_HANDLE, descriptor_heap_type: D3D12_DESCRIPTOR_HEAP_TYPE) callconv(.c) void = null,
        GetResourceAllocationInfo: ?*const fn (This: [*c]ID3D12Device, __ret: [*c]D3D12_RESOURCE_ALLOCATION_INFO, visible_mask: UINT, reource_desc_count: UINT, resource_descs: [*c]const D3D12_RESOURCE_DESC) callconv(.c) [*c]D3D12_RESOURCE_ALLOCATION_INFO = null,
        GetCustomHeapProperties: ?*const fn (This: [*c]ID3D12Device, __ret: [*c]D3D12_HEAP_PROPERTIES, node_mask: UINT, heap_type: D3D12_HEAP_TYPE) callconv(.c) [*c]D3D12_HEAP_PROPERTIES = null,
        CreateCommittedResource: ?*const fn (This: [*c]ID3D12Device, heap_properties: [*c]const D3D12_HEAP_PROPERTIES, heap_flags: D3D12_HEAP_FLAGS, desc: [*c]const D3D12_RESOURCE_DESC, initial_state: D3D12_RESOURCE_STATES, optimized_clear_value: [*c]const D3D12_CLEAR_VALUE, riid: [*c]const IID, resource: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CreateHeap: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_HEAP_DESC, riid: [*c]const IID, heap: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CreatePlacedResource: ?*const fn (This: [*c]ID3D12Device, heap: [*c]ID3D12Heap, heap_offset: UINT64, desc: [*c]const D3D12_RESOURCE_DESC, initial_state: D3D12_RESOURCE_STATES, optimized_clear_value: [*c]const D3D12_CLEAR_VALUE, riid: [*c]const IID, resource: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CreateReservedResource: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_RESOURCE_DESC, initial_state: D3D12_RESOURCE_STATES, optimized_clear_value: [*c]const D3D12_CLEAR_VALUE, riid: [*c]const IID, resource: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CreateSharedHandle: ?*const fn (This: [*c]ID3D12Device, object: [*c]ID3D12DeviceChild, attributes: [*c]const SECURITY_ATTRIBUTES, access: DWORD, name: [*c]const WCHAR, handle: [*c]HANDLE) callconv(.c) HRESULT = null,
        OpenSharedHandle: ?*const fn (This: [*c]ID3D12Device, handle: HANDLE, riid: [*c]const IID, object: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        OpenSharedHandleByName: ?*const fn (This: [*c]ID3D12Device, name: [*c]const WCHAR, access: DWORD, handle: [*c]HANDLE) callconv(.c) HRESULT = null,
        MakeResident: ?*const fn (This: [*c]ID3D12Device, object_count: UINT, objects: [*c]const [*c]ID3D12Pageable) callconv(.c) HRESULT = null,
        Evict: ?*const fn (This: [*c]ID3D12Device, object_count: UINT, objects: [*c]const [*c]ID3D12Pageable) callconv(.c) HRESULT = null,
        CreateFence: ?*const fn (This: [*c]ID3D12Device, initial_value: UINT64, flags: D3D12_FENCE_FLAGS, riid: [*c]const IID, fence: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDeviceRemovedReason: ?*const fn (This: [*c]ID3D12Device) callconv(.c) HRESULT = null,
        GetCopyableFootprints: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_RESOURCE_DESC, first_sub_resource: UINT, sub_resource_count: UINT, base_offset: UINT64, layouts: [*c]D3D12_PLACED_SUBRESOURCE_FOOTPRINT, row_count: [*c]UINT, row_size: [*c]UINT64, total_bytes: [*c]UINT64) callconv(.c) void = null,
        CreateQueryHeap: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_QUERY_HEAP_DESC, riid: [*c]const IID, heap: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        SetStablePowerState: ?*const fn (This: [*c]ID3D12Device, enable: WINBOOL) callconv(.c) HRESULT = null,
        CreateCommandSignature: ?*const fn (This: [*c]ID3D12Device, desc: [*c]const D3D12_COMMAND_SIGNATURE_DESC, root_signature: [*c]ID3D12RootSignature, riid: [*c]const IID, command_signature: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetResourceTiling: ?*const fn (This: [*c]ID3D12Device, resource: [*c]ID3D12Resource, total_tile_count: [*c]UINT, packed_mip_info: [*c]D3D12_PACKED_MIP_INFO, standard_tile_shape: [*c]D3D12_TILE_SHAPE, sub_resource_tiling_count: [*c]UINT, first_sub_resource_tiling: UINT, sub_resource_tilings: [*c]D3D12_SUBRESOURCE_TILING) callconv(.c) void = null,
        GetAdapterLuid: ?*const fn (This: [*c]ID3D12Device, __ret: [*c]LUID) callconv(.c) [*c]LUID = null,
    };

    pub const ID3D12DeviceVtbl = struct_ID3D12DeviceVtbl;

    pub const struct_ID3D12Device = extern struct {
        lpVtbl: [*c]ID3D12DeviceVtbl = null,
    };

    pub const IDXGIResource = struct_IDXGIResource;

    pub const DXGI_USAGE = UINT;

    pub const struct_IDXGIResourceVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGIResource, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGIResource) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGIResource) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGIResource, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGIResource, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGIResource, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGIResource, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]IDXGIResource, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetSharedHandle: ?*const fn (This: [*c]IDXGIResource, pSharedHandle: [*c]HANDLE) callconv(.c) HRESULT = null,
        GetUsage: ?*const fn (This: [*c]IDXGIResource, pUsage: [*c]DXGI_USAGE) callconv(.c) HRESULT = null,
        SetEvictionPriority: ?*const fn (This: [*c]IDXGIResource, EvictionPriority: UINT) callconv(.c) HRESULT = null,
        GetEvictionPriority: ?*const fn (This: [*c]IDXGIResource, pEvictionPriority: [*c]UINT) callconv(.c) HRESULT = null,
    };

    pub const IDXGIResourceVtbl = struct_IDXGIResourceVtbl;

    pub const struct_IDXGIResource = extern struct {
        lpVtbl: [*c]IDXGIResourceVtbl = null,
    };

    pub const IDXGISurface = struct_IDXGISurface;

    pub const struct_DXGI_SURFACE_DESC = extern struct {
        Width: UINT = 0,
        Height: UINT = 0,
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        SampleDesc: DXGI_SAMPLE_DESC = @import("std").mem.zeroes(DXGI_SAMPLE_DESC),
    };

    pub const DXGI_SURFACE_DESC = struct_DXGI_SURFACE_DESC;

    pub const struct_DXGI_MAPPED_RECT = extern struct {
        Pitch: INT = 0,
        pBits: [*c]BYTE = null,
    };

    pub const DXGI_MAPPED_RECT = struct_DXGI_MAPPED_RECT;

    pub const struct_IDXGISurfaceVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGISurface, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGISurface) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGISurface) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGISurface, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGISurface, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGISurface, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGISurface, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]IDXGISurface, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGISurface, desc: [*c]DXGI_SURFACE_DESC) callconv(.c) HRESULT = null,
        Map: ?*const fn (This: [*c]IDXGISurface, mapped_rect: [*c]DXGI_MAPPED_RECT, flags: UINT) callconv(.c) HRESULT = null,
        Unmap: ?*const fn (This: [*c]IDXGISurface) callconv(.c) HRESULT = null,
    };

    pub const IDXGISurfaceVtbl = struct_IDXGISurfaceVtbl;

    pub const struct_IDXGISurface = extern struct {
        lpVtbl: [*c]IDXGISurfaceVtbl = null,
    };

    pub const IDXGIOutput = struct_IDXGIOutput;

    pub const enum_DXGI_MODE_ROTATION = c_uint;

    pub const DXGI_MODE_ROTATION = enum_DXGI_MODE_ROTATION;

    pub const struct_DXGI_OUTPUT_DESC = extern struct {
        DeviceName: [32]WCHAR = @import("std").mem.zeroes([32]WCHAR),
        DesktopCoordinates: RECT = @import("std").mem.zeroes(RECT),
        AttachedToDesktop: WINBOOL = 0,
        Rotation: DXGI_MODE_ROTATION = @import("std").mem.zeroes(DXGI_MODE_ROTATION),
        Monitor: HMONITOR = null,
    };

    pub const DXGI_OUTPUT_DESC = struct_DXGI_OUTPUT_DESC;

    pub const struct_DXGI_RATIONAL = extern struct {
        Numerator: UINT = 0,
        Denominator: UINT = 0,
    };

    pub const DXGI_RATIONAL = struct_DXGI_RATIONAL;

    pub const enum_DXGI_MODE_SCANLINE_ORDER = c_uint;

    pub const DXGI_MODE_SCANLINE_ORDER = enum_DXGI_MODE_SCANLINE_ORDER;

    pub const enum_DXGI_MODE_SCALING = c_uint;

    pub const DXGI_MODE_SCALING = enum_DXGI_MODE_SCALING;

    pub const struct_DXGI_MODE_DESC = extern struct {
        Width: UINT = 0,
        Height: UINT = 0,
        RefreshRate: DXGI_RATIONAL = @import("std").mem.zeroes(DXGI_RATIONAL),
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        ScanlineOrdering: DXGI_MODE_SCANLINE_ORDER = @import("std").mem.zeroes(DXGI_MODE_SCANLINE_ORDER),
        Scaling: DXGI_MODE_SCALING = @import("std").mem.zeroes(DXGI_MODE_SCALING),
    };

    pub const DXGI_MODE_DESC = struct_DXGI_MODE_DESC;

    pub const struct_DXGI_GAMMA_CONTROL_CAPABILITIES = extern struct {
        ScaleAndOffsetSupported: WINBOOL = 0,
        MaxConvertedValue: f32 = 0,
        MinConvertedValue: f32 = 0,
        NumGammaControlPoints: UINT = 0,
        ControlPointPositions: [1025]f32 = @import("std").mem.zeroes([1025]f32),
    };

    pub const DXGI_GAMMA_CONTROL_CAPABILITIES = struct_DXGI_GAMMA_CONTROL_CAPABILITIES;

    pub const struct_DXGI_RGB = extern struct {
        Red: f32 = 0,
        Green: f32 = 0,
        Blue: f32 = 0,
    };

    pub const DXGI_RGB = struct_DXGI_RGB;

    pub const struct_DXGI_GAMMA_CONTROL = extern struct {
        Scale: DXGI_RGB = @import("std").mem.zeroes(DXGI_RGB),
        Offset: DXGI_RGB = @import("std").mem.zeroes(DXGI_RGB),
        GammaCurve: [1025]DXGI_RGB = @import("std").mem.zeroes([1025]DXGI_RGB),
    };

    pub const DXGI_GAMMA_CONTROL = struct_DXGI_GAMMA_CONTROL;

    pub const struct_DXGI_FRAME_STATISTICS = extern struct {
        PresentCount: UINT = 0,
        PresentRefreshCount: UINT = 0,
        SyncRefreshCount: UINT = 0,
        SyncQPCTime: LARGE_INTEGER = @import("std").mem.zeroes(LARGE_INTEGER),
        SyncGPUTime: LARGE_INTEGER = @import("std").mem.zeroes(LARGE_INTEGER),
    };
    /// DXGI 1.3 per-frame composition statistics (IDXGISwapChainMedia::
    /// GetFrameStatisticsMedia — a separate interface QI'd off the swapchain,
    /// NOT a member of IDXGISwapChain3 despite the media-sounding name). Same
    /// sync clock as the base struct plus how the frame was composed.
    pub const struct_DXGI_FRAME_STATISTICS_MEDIA = extern struct {
        PresentCount: UINT = 0,
        PresentRefreshCount: UINT = 0,
        SyncRefreshCount: UINT = 0,
        SyncQPCTime: LARGE_INTEGER = @import("std").mem.zeroes(LARGE_INTEGER),
        SyncGPUTime: LARGE_INTEGER = @import("std").mem.zeroes(LARGE_INTEGER),
        /// DXGI_FRAME_PRESENTATION_MODE (composed=0 / overlay=1 / none=2 /
        /// composition failure=3).
        CompositionMode: UINT = 0,
        ApprovedPresentDuration: UINT = 0,
    };

    pub const DXGI_FRAME_STATISTICS_MEDIA = struct_DXGI_FRAME_STATISTICS_MEDIA;

    pub const DXGI_FRAME_STATISTICS = struct_DXGI_FRAME_STATISTICS;

    pub const struct_IDXGIOutputVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGIOutput, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGIOutput) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGIOutput) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGIOutput, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGIOutput, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGIOutput, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGIOutput, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGIOutput, desc: [*c]DXGI_OUTPUT_DESC) callconv(.c) HRESULT = null,
        GetDisplayModeList: ?*const fn (This: [*c]IDXGIOutput, format: DXGI_FORMAT, flags: UINT, mode_count: [*c]UINT, desc: [*c]DXGI_MODE_DESC) callconv(.c) HRESULT = null,
        FindClosestMatchingMode: ?*const fn (This: [*c]IDXGIOutput, mode: [*c]const DXGI_MODE_DESC, closest_match: [*c]DXGI_MODE_DESC, device: [*c]IUnknown) callconv(.c) HRESULT = null,
        WaitForVBlank: ?*const fn (This: [*c]IDXGIOutput) callconv(.c) HRESULT = null,
        TakeOwnership: ?*const fn (This: [*c]IDXGIOutput, device: [*c]IUnknown, exclusive: WINBOOL) callconv(.c) HRESULT = null,
        ReleaseOwnership: ?*const fn (This: [*c]IDXGIOutput) callconv(.c) void = null,
        GetGammaControlCapabilities: ?*const fn (This: [*c]IDXGIOutput, gamma_caps: [*c]DXGI_GAMMA_CONTROL_CAPABILITIES) callconv(.c) HRESULT = null,
        SetGammaControl: ?*const fn (This: [*c]IDXGIOutput, gamma_control: [*c]const DXGI_GAMMA_CONTROL) callconv(.c) HRESULT = null,
        GetGammaControl: ?*const fn (This: [*c]IDXGIOutput, gamma_control: [*c]DXGI_GAMMA_CONTROL) callconv(.c) HRESULT = null,
        SetDisplaySurface: ?*const fn (This: [*c]IDXGIOutput, surface: [*c]IDXGISurface) callconv(.c) HRESULT = null,
        GetDisplaySurfaceData: ?*const fn (This: [*c]IDXGIOutput, surface: [*c]IDXGISurface) callconv(.c) HRESULT = null,
        GetFrameStatistics: ?*const fn (This: [*c]IDXGIOutput, stats: [*c]DXGI_FRAME_STATISTICS) callconv(.c) HRESULT = null,
    };

    pub const IDXGIOutputVtbl = struct_IDXGIOutputVtbl;

    pub const struct_IDXGIOutput = extern struct {
        lpVtbl: [*c]IDXGIOutputVtbl = null,
    };

    pub const IDXGIAdapter = struct_IDXGIAdapter;

    pub const struct_DXGI_ADAPTER_DESC = extern struct {
        Description: [128]WCHAR = @import("std").mem.zeroes([128]WCHAR),
        VendorId: UINT = 0,
        DeviceId: UINT = 0,
        SubSysId: UINT = 0,
        Revision: UINT = 0,
        DedicatedVideoMemory: SIZE_T = 0,
        DedicatedSystemMemory: SIZE_T = 0,
        SharedSystemMemory: SIZE_T = 0,
        AdapterLuid: LUID = @import("std").mem.zeroes(LUID),
    };

    pub const DXGI_ADAPTER_DESC = struct_DXGI_ADAPTER_DESC;

    pub const struct_IDXGIAdapterVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGIAdapter, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGIAdapter) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGIAdapter) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGIAdapter, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGIAdapter, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGIAdapter, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGIAdapter, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        EnumOutputs: ?*const fn (This: [*c]IDXGIAdapter, output_idx: UINT, output: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGIAdapter, desc: [*c]DXGI_ADAPTER_DESC) callconv(.c) HRESULT = null,
        CheckInterfaceSupport: ?*const fn (This: [*c]IDXGIAdapter, guid: [*c]const GUID, umd_version: [*c]LARGE_INTEGER) callconv(.c) HRESULT = null,
    };

    pub const IDXGIAdapterVtbl = struct_IDXGIAdapterVtbl;

    pub const struct_IDXGIAdapter = extern struct {
        lpVtbl: [*c]IDXGIAdapterVtbl = null,
    };

    pub const IDXGISwapChain = struct_IDXGISwapChain;

    pub const DXGI_SWAP_EFFECT_FLIP_DISCARD: c_int = 4;

    pub const enum_DXGI_SWAP_EFFECT = c_uint;

    pub const DXGI_SWAP_EFFECT = enum_DXGI_SWAP_EFFECT;

    pub const struct_DXGI_SWAP_CHAIN_DESC = extern struct {
        BufferDesc: DXGI_MODE_DESC = @import("std").mem.zeroes(DXGI_MODE_DESC),
        SampleDesc: DXGI_SAMPLE_DESC = @import("std").mem.zeroes(DXGI_SAMPLE_DESC),
        BufferUsage: DXGI_USAGE = 0,
        BufferCount: UINT = 0,
        OutputWindow: HWND = null,
        Windowed: WINBOOL = 0,
        SwapEffect: DXGI_SWAP_EFFECT = @import("std").mem.zeroes(DXGI_SWAP_EFFECT),
        Flags: UINT = 0,
    };

    pub const DXGI_SWAP_CHAIN_DESC = struct_DXGI_SWAP_CHAIN_DESC;

    pub const struct_IDXGISwapChainVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGISwapChain, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGISwapChain) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGISwapChain) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGISwapChain, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGISwapChain, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGISwapChain, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGISwapChain, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]IDXGISwapChain, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Present: ?*const fn (This: [*c]IDXGISwapChain, sync_interval: UINT, flags: UINT) callconv(.c) HRESULT = null,
        GetBuffer: ?*const fn (This: [*c]IDXGISwapChain, buffer_idx: UINT, riid: [*c]const IID, surface: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        SetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain, fullscreen: WINBOOL, target: [*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain, fullscreen: [*c]WINBOOL, target: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGISwapChain, desc: [*c]DXGI_SWAP_CHAIN_DESC) callconv(.c) HRESULT = null,
        ResizeBuffers: ?*const fn (This: [*c]IDXGISwapChain, buffer_count: UINT, width: UINT, height: UINT, format: DXGI_FORMAT, flags: UINT) callconv(.c) HRESULT = null,
        ResizeTarget: ?*const fn (This: [*c]IDXGISwapChain, target_mode_desc: [*c]const DXGI_MODE_DESC) callconv(.c) HRESULT = null,
        GetContainingOutput: ?*const fn (This: [*c]IDXGISwapChain, output: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFrameStatistics: ?*const fn (This: [*c]IDXGISwapChain, stats: [*c]DXGI_FRAME_STATISTICS) callconv(.c) HRESULT = null,
        GetLastPresentCount: ?*const fn (This: [*c]IDXGISwapChain, last_present_count: [*c]UINT) callconv(.c) HRESULT = null,
    };

    pub const IDXGISwapChainVtbl = struct_IDXGISwapChainVtbl;

    pub const struct_IDXGISwapChain = extern struct {
        lpVtbl: [*c]IDXGISwapChainVtbl = null,
    };

    pub const IDXGIAdapter1 = struct_IDXGIAdapter1;

    pub const struct_DXGI_ADAPTER_DESC1 = extern struct {
        Description: [128]WCHAR = @import("std").mem.zeroes([128]WCHAR),
        VendorId: UINT = 0,
        DeviceId: UINT = 0,
        SubSysId: UINT = 0,
        Revision: UINT = 0,
        DedicatedVideoMemory: SIZE_T = 0,
        DedicatedSystemMemory: SIZE_T = 0,
        SharedSystemMemory: SIZE_T = 0,
        AdapterLuid: LUID = @import("std").mem.zeroes(LUID),
        Flags: UINT = 0,
    };

    pub const DXGI_ADAPTER_DESC1 = struct_DXGI_ADAPTER_DESC1;

    pub const struct_IDXGIAdapter1Vtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGIAdapter1, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGIAdapter1) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGIAdapter1) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGIAdapter1, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGIAdapter1, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGIAdapter1, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGIAdapter1, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        EnumOutputs: ?*const fn (This: [*c]IDXGIAdapter1, output_idx: UINT, output: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGIAdapter1, desc: [*c]DXGI_ADAPTER_DESC) callconv(.c) HRESULT = null,
        CheckInterfaceSupport: ?*const fn (This: [*c]IDXGIAdapter1, guid: [*c]const GUID, umd_version: [*c]LARGE_INTEGER) callconv(.c) HRESULT = null,
        GetDesc1: ?*const fn (This: [*c]IDXGIAdapter1, pDesc: [*c]DXGI_ADAPTER_DESC1) callconv(.c) HRESULT = null,
    };

    pub const IDXGIAdapter1Vtbl = struct_IDXGIAdapter1Vtbl;

    pub const struct_IDXGIAdapter1 = extern struct {
        lpVtbl: [*c]IDXGIAdapter1Vtbl = null,
    };

    pub const DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709: c_uint = 0;

    pub const DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709: c_uint = 1;

    pub const DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020: c_uint = 12;

    pub const enum_DXGI_COLOR_SPACE_TYPE = c_uint;

    pub const DXGI_COLOR_SPACE_TYPE = enum_DXGI_COLOR_SPACE_TYPE;

    pub const struct__D3DCOLORVALUE = extern struct {
        r: f32 = 0,
        g: f32 = 0,
        b: f32 = 0,
        a: f32 = 0,
    };

    pub const D3DCOLORVALUE = struct__D3DCOLORVALUE;

    pub const DXGI_RGBA = D3DCOLORVALUE;

    pub const DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT: c_int = 64;

    pub const DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING: c_int = 2048;

    pub const DXGI_PRESENT_ALLOW_TEARING: c_int = 0x200;

    pub const DXGI_ADAPTER_FLAG_SOFTWARE: c_uint = 2;

    pub const D3D_FEATURE_LEVEL_11_0: c_int = 45056;

    pub const D3D12_FORMAT_SUPPORT1_DEPTH_STENCIL: c_int = 65536;

    pub const enum_D3D12_FORMAT_SUPPORT1 = c_uint;

    pub const D3D12_FORMAT_SUPPORT1 = enum_D3D12_FORMAT_SUPPORT1;

    pub const enum_D3D12_FORMAT_SUPPORT2 = c_uint;

    pub const D3D12_FORMAT_SUPPORT2 = enum_D3D12_FORMAT_SUPPORT2;

    pub const struct_D3D12_FEATURE_DATA_FORMAT_SUPPORT = extern struct {
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        Support1: D3D12_FORMAT_SUPPORT1 = @import("std").mem.zeroes(D3D12_FORMAT_SUPPORT1),
        Support2: D3D12_FORMAT_SUPPORT2 = @import("std").mem.zeroes(D3D12_FORMAT_SUPPORT2),
    };

    pub const D3D12_FEATURE_DATA_FORMAT_SUPPORT = struct_D3D12_FEATURE_DATA_FORMAT_SUPPORT;

    pub const D3D_SHADER_MODEL_6_3: c_int = 99;

    pub const enum_D3D_SHADER_MODEL = c_uint;

    pub const D3D_SHADER_MODEL = enum_D3D_SHADER_MODEL;

    pub const struct_D3D12_FEATURE_DATA_SHADER_MODEL = extern struct {
        HighestShaderModel: D3D_SHADER_MODEL = @import("std").mem.zeroes(D3D_SHADER_MODEL),
    };

    pub const D3D12_FEATURE_DATA_SHADER_MODEL = struct_D3D12_FEATURE_DATA_SHADER_MODEL;

    pub const ID3D12Debug = struct_ID3D12Debug;

    pub const struct_ID3D12DebugVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]ID3D12Debug, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]ID3D12Debug) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]ID3D12Debug) callconv(.c) ULONG = null,
        EnableDebugLayer: ?*const fn (This: [*c]ID3D12Debug) callconv(.c) void = null,
    };

    pub const ID3D12DebugVtbl = struct_ID3D12DebugVtbl;

    pub const struct_ID3D12Debug = extern struct {
        lpVtbl: [*c]ID3D12DebugVtbl = null,
    };

    pub const IDXGIOutput6 = struct_IDXGIOutput6;

    pub const struct_DXGI_MODE_DESC1 = extern struct {
        Width: UINT = 0,
        Height: UINT = 0,
        RefreshRate: DXGI_RATIONAL = @import("std").mem.zeroes(DXGI_RATIONAL),
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        ScanlineOrdering: DXGI_MODE_SCANLINE_ORDER = @import("std").mem.zeroes(DXGI_MODE_SCANLINE_ORDER),
        Scaling: DXGI_MODE_SCALING = @import("std").mem.zeroes(DXGI_MODE_SCALING),
        Stereo: WINBOOL = 0,
    };

    pub const DXGI_MODE_DESC1 = struct_DXGI_MODE_DESC1;

    pub const struct_DXGI_OUTDUPL_DESC = extern struct {
        ModeDesc: DXGI_MODE_DESC = @import("std").mem.zeroes(DXGI_MODE_DESC),
        Rotation: DXGI_MODE_ROTATION = @import("std").mem.zeroes(DXGI_MODE_ROTATION),
        DesktopImageInSystemMemory: WINBOOL = 0,
    };

    pub const DXGI_OUTDUPL_DESC = struct_DXGI_OUTDUPL_DESC;

    pub const struct_DXGI_OUTDUPL_POINTER_POSITION = extern struct {
        Position: POINT = @import("std").mem.zeroes(POINT),
        Visible: WINBOOL = 0,
    };

    pub const DXGI_OUTDUPL_POINTER_POSITION = struct_DXGI_OUTDUPL_POINTER_POSITION;

    pub const struct_DXGI_OUTDUPL_FRAME_INFO = extern struct {
        LastPresentTime: LARGE_INTEGER = @import("std").mem.zeroes(LARGE_INTEGER),
        LastMouseUpdateTime: LARGE_INTEGER = @import("std").mem.zeroes(LARGE_INTEGER),
        AccumulatedFrames: UINT = 0,
        RectsCoalesced: WINBOOL = 0,
        ProtectedContentMaskedOut: WINBOOL = 0,
        PointerPosition: DXGI_OUTDUPL_POINTER_POSITION = @import("std").mem.zeroes(DXGI_OUTDUPL_POINTER_POSITION),
        TotalMetadataBufferSize: UINT = 0,
        PointerShapeBufferSize: UINT = 0,
    };

    pub const DXGI_OUTDUPL_FRAME_INFO = struct_DXGI_OUTDUPL_FRAME_INFO;

    pub const struct_DXGI_OUTDUPL_MOVE_RECT = extern struct {
        SourcePoint: POINT = @import("std").mem.zeroes(POINT),
        DestinationRect: RECT = @import("std").mem.zeroes(RECT),
    };

    pub const DXGI_OUTDUPL_MOVE_RECT = struct_DXGI_OUTDUPL_MOVE_RECT;

    pub const struct_DXGI_OUTDUPL_POINTER_SHAPE_INFO = extern struct {
        Type: UINT = 0,
        Width: UINT = 0,
        Height: UINT = 0,
        Pitch: UINT = 0,
        HotSpot: POINT = @import("std").mem.zeroes(POINT),
    };

    pub const DXGI_OUTDUPL_POINTER_SHAPE_INFO = struct_DXGI_OUTDUPL_POINTER_SHAPE_INFO;

    pub const struct_IDXGIOutputDuplicationVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGIOutputDuplication, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGIOutputDuplication) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGIOutputDuplication) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGIOutputDuplication, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGIOutputDuplication, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGIOutputDuplication, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGIOutputDuplication, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGIOutputDuplication, desc: [*c]DXGI_OUTDUPL_DESC) callconv(.c) void = null,
        AcquireNextFrame: ?*const fn (This: [*c]IDXGIOutputDuplication, timeout_in_milliseconds: UINT, frame_info: [*c]DXGI_OUTDUPL_FRAME_INFO, desktop_resource: [*c][*c]IDXGIResource) callconv(.c) HRESULT = null,
        GetFrameDirtyRects: ?*const fn (This: [*c]IDXGIOutputDuplication, dirty_rects_buffer_size: UINT, dirty_rects_buffer: [*c]RECT, dirty_rects_buffer_size_required: [*c]UINT) callconv(.c) HRESULT = null,
        GetFrameMoveRects: ?*const fn (This: [*c]IDXGIOutputDuplication, move_rects_buffer_size: UINT, move_rect_buffer: [*c]DXGI_OUTDUPL_MOVE_RECT, move_rects_buffer_size_required: [*c]UINT) callconv(.c) HRESULT = null,
        GetFramePointerShape: ?*const fn (This: [*c]IDXGIOutputDuplication, pointer_shape_buffer_size: UINT, pointer_shape_buffer: ?*anyopaque, pointer_shape_buffer_size_required: [*c]UINT, pointer_shape_info: [*c]DXGI_OUTDUPL_POINTER_SHAPE_INFO) callconv(.c) HRESULT = null,
        MapDesktopSurface: ?*const fn (This: [*c]IDXGIOutputDuplication, locked_rect: [*c]DXGI_MAPPED_RECT) callconv(.c) HRESULT = null,
        UnMapDesktopSurface: ?*const fn (This: [*c]IDXGIOutputDuplication) callconv(.c) HRESULT = null,
        ReleaseFrame: ?*const fn (This: [*c]IDXGIOutputDuplication) callconv(.c) HRESULT = null,
    };

    pub const IDXGIOutputDuplicationVtbl = struct_IDXGIOutputDuplicationVtbl;

    pub const struct_IDXGIOutputDuplication = extern struct {
        lpVtbl: [*c]IDXGIOutputDuplicationVtbl = null,
    };

    pub const IDXGIOutputDuplication = struct_IDXGIOutputDuplication;

    pub const struct_DXGI_OUTPUT_DESC1 = extern struct {
        DeviceName: [32]WCHAR = @import("std").mem.zeroes([32]WCHAR),
        DesktopCoordinates: RECT = @import("std").mem.zeroes(RECT),
        AttachedToDesktop: WINBOOL = 0,
        Rotation: DXGI_MODE_ROTATION = @import("std").mem.zeroes(DXGI_MODE_ROTATION),
        Monitor: HMONITOR = null,
        BitsPerColor: UINT = 0,
        ColorSpace: DXGI_COLOR_SPACE_TYPE = @import("std").mem.zeroes(DXGI_COLOR_SPACE_TYPE),
        RedPrimary: [2]FLOAT = @import("std").mem.zeroes([2]FLOAT),
        GreenPrimary: [2]FLOAT = @import("std").mem.zeroes([2]FLOAT),
        BluePrimary: [2]FLOAT = @import("std").mem.zeroes([2]FLOAT),
        WhitePoint: [2]FLOAT = @import("std").mem.zeroes([2]FLOAT),
        MinLuminance: FLOAT = 0,
        MaxLuminance: FLOAT = 0,
        MaxFullFrameLuminance: FLOAT = 0,
    };

    pub const DXGI_OUTPUT_DESC1 = struct_DXGI_OUTPUT_DESC1;

    pub const struct_IDXGIOutput6Vtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGIOutput6, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGIOutput6) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGIOutput6) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGIOutput6, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGIOutput6, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGIOutput6, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGIOutput6, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGIOutput6, desc: [*c]DXGI_OUTPUT_DESC) callconv(.c) HRESULT = null,
        GetDisplayModeList: ?*const fn (This: [*c]IDXGIOutput6, format: DXGI_FORMAT, flags: UINT, mode_count: [*c]UINT, desc: [*c]DXGI_MODE_DESC) callconv(.c) HRESULT = null,
        FindClosestMatchingMode: ?*const fn (This: [*c]IDXGIOutput6, mode: [*c]const DXGI_MODE_DESC, closest_match: [*c]DXGI_MODE_DESC, device: [*c]IUnknown) callconv(.c) HRESULT = null,
        WaitForVBlank: ?*const fn (This: [*c]IDXGIOutput6) callconv(.c) HRESULT = null,
        TakeOwnership: ?*const fn (This: [*c]IDXGIOutput6, device: [*c]IUnknown, exclusive: WINBOOL) callconv(.c) HRESULT = null,
        ReleaseOwnership: ?*const fn (This: [*c]IDXGIOutput6) callconv(.c) void = null,
        GetGammaControlCapabilities: ?*const fn (This: [*c]IDXGIOutput6, gamma_caps: [*c]DXGI_GAMMA_CONTROL_CAPABILITIES) callconv(.c) HRESULT = null,
        SetGammaControl: ?*const fn (This: [*c]IDXGIOutput6, gamma_control: [*c]const DXGI_GAMMA_CONTROL) callconv(.c) HRESULT = null,
        GetGammaControl: ?*const fn (This: [*c]IDXGIOutput6, gamma_control: [*c]DXGI_GAMMA_CONTROL) callconv(.c) HRESULT = null,
        SetDisplaySurface: ?*const fn (This: [*c]IDXGIOutput6, surface: [*c]IDXGISurface) callconv(.c) HRESULT = null,
        GetDisplaySurfaceData: ?*const fn (This: [*c]IDXGIOutput6, surface: [*c]IDXGISurface) callconv(.c) HRESULT = null,
        GetFrameStatistics: ?*const fn (This: [*c]IDXGIOutput6, stats: [*c]DXGI_FRAME_STATISTICS) callconv(.c) HRESULT = null,
        GetDisplayModeList1: ?*const fn (This: [*c]IDXGIOutput6, enum_format: DXGI_FORMAT, flags: UINT, num_modes: [*c]UINT, desc: [*c]DXGI_MODE_DESC1) callconv(.c) HRESULT = null,
        FindClosestMatchingMode1: ?*const fn (This: [*c]IDXGIOutput6, mode_to_match: [*c]const DXGI_MODE_DESC1, closest_match: [*c]DXGI_MODE_DESC1, concerned_device: [*c]IUnknown) callconv(.c) HRESULT = null,
        GetDisplaySurfaceData1: ?*const fn (This: [*c]IDXGIOutput6, destination: [*c]IDXGIResource) callconv(.c) HRESULT = null,
        DuplicateOutput: ?*const fn (This: [*c]IDXGIOutput6, device: [*c]IUnknown, output_duplication: [*c][*c]IDXGIOutputDuplication) callconv(.c) HRESULT = null,
        SupportsOverlays: ?*const fn (This: [*c]IDXGIOutput6) callconv(.c) WINBOOL = null,
        CheckOverlaySupport: ?*const fn (This: [*c]IDXGIOutput6, enum_format: DXGI_FORMAT, concerned_device: [*c]IUnknown, flags: [*c]UINT) callconv(.c) HRESULT = null,
        CheckOverlayColorSpaceSupport: ?*const fn (This: [*c]IDXGIOutput6, format: DXGI_FORMAT, colour_space: DXGI_COLOR_SPACE_TYPE, device: [*c]IUnknown, flags: [*c]UINT) callconv(.c) HRESULT = null,
        DuplicateOutput1: ?*const fn (This: [*c]IDXGIOutput6, device: [*c]IUnknown, flags: UINT, format_count: UINT, formats: [*c]const DXGI_FORMAT, duplication: [*c][*c]IDXGIOutputDuplication) callconv(.c) HRESULT = null,
        GetDesc1: ?*const fn (This: [*c]IDXGIOutput6, desc: [*c]DXGI_OUTPUT_DESC1) callconv(.c) HRESULT = null,
        CheckHardwareCompositionSupport: ?*const fn (This: [*c]IDXGIOutput6, flags: [*c]UINT) callconv(.c) HRESULT = null,
    };

    pub const IDXGIOutput6Vtbl = struct_IDXGIOutput6Vtbl;

    pub const struct_IDXGIOutput6 = extern struct {
        lpVtbl: [*c]IDXGIOutput6Vtbl = null,
    };

    pub const DXGI_SCALING_STRETCH: c_int = 0;

    pub const enum_DXGI_SCALING = c_uint;

    pub const DXGI_SCALING = enum_DXGI_SCALING;

    pub const DXGI_ALPHA_MODE_IGNORE: c_uint = 3;

    pub const enum_DXGI_ALPHA_MODE = c_uint;

    pub const DXGI_ALPHA_MODE = enum_DXGI_ALPHA_MODE;

    pub const struct_DXGI_SWAP_CHAIN_DESC1 = extern struct {
        Width: UINT = 0,
        Height: UINT = 0,
        Format: DXGI_FORMAT = @import("std").mem.zeroes(DXGI_FORMAT),
        Stereo: WINBOOL = 0,
        SampleDesc: DXGI_SAMPLE_DESC = @import("std").mem.zeroes(DXGI_SAMPLE_DESC),
        BufferUsage: DXGI_USAGE = 0,
        BufferCount: UINT = 0,
        Scaling: DXGI_SCALING = @import("std").mem.zeroes(DXGI_SCALING),
        SwapEffect: DXGI_SWAP_EFFECT = @import("std").mem.zeroes(DXGI_SWAP_EFFECT),
        AlphaMode: DXGI_ALPHA_MODE = @import("std").mem.zeroes(DXGI_ALPHA_MODE),
        Flags: UINT = 0,
    };

    pub const DXGI_SWAP_CHAIN_DESC1 = struct_DXGI_SWAP_CHAIN_DESC1;

    pub const struct_DXGI_SWAP_CHAIN_FULLSCREEN_DESC = extern struct {
        RefreshRate: DXGI_RATIONAL = @import("std").mem.zeroes(DXGI_RATIONAL),
        ScanlineOrdering: DXGI_MODE_SCANLINE_ORDER = @import("std").mem.zeroes(DXGI_MODE_SCANLINE_ORDER),
        Scaling: DXGI_MODE_SCALING = @import("std").mem.zeroes(DXGI_MODE_SCALING),
        Windowed: WINBOOL = 0,
    };

    pub const DXGI_SWAP_CHAIN_FULLSCREEN_DESC = struct_DXGI_SWAP_CHAIN_FULLSCREEN_DESC;

    pub const struct_DXGI_PRESENT_PARAMETERS = extern struct {
        DirtyRectsCount: UINT = 0,
        pDirtyRects: [*c]RECT = null,
        pScrollRect: [*c]RECT = null,
        pScrollOffset: [*c]POINT = null,
    };

    pub const DXGI_PRESENT_PARAMETERS = struct_DXGI_PRESENT_PARAMETERS;

    pub const struct_IDXGISwapChain1Vtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGISwapChain1, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGISwapChain1) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGISwapChain1) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGISwapChain1, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGISwapChain1, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGISwapChain1, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGISwapChain1, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]IDXGISwapChain1, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Present: ?*const fn (This: [*c]IDXGISwapChain1, sync_interval: UINT, flags: UINT) callconv(.c) HRESULT = null,
        GetBuffer: ?*const fn (This: [*c]IDXGISwapChain1, buffer_idx: UINT, riid: [*c]const IID, surface: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        SetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain1, fullscreen: WINBOOL, target: [*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain1, fullscreen: [*c]WINBOOL, target: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGISwapChain1, desc: [*c]DXGI_SWAP_CHAIN_DESC) callconv(.c) HRESULT = null,
        ResizeBuffers: ?*const fn (This: [*c]IDXGISwapChain1, buffer_count: UINT, width: UINT, height: UINT, format: DXGI_FORMAT, flags: UINT) callconv(.c) HRESULT = null,
        ResizeTarget: ?*const fn (This: [*c]IDXGISwapChain1, target_mode_desc: [*c]const DXGI_MODE_DESC) callconv(.c) HRESULT = null,
        GetContainingOutput: ?*const fn (This: [*c]IDXGISwapChain1, output: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFrameStatistics: ?*const fn (This: [*c]IDXGISwapChain1, stats: [*c]DXGI_FRAME_STATISTICS) callconv(.c) HRESULT = null,
        GetLastPresentCount: ?*const fn (This: [*c]IDXGISwapChain1, last_present_count: [*c]UINT) callconv(.c) HRESULT = null,
        GetDesc1: ?*const fn (This: [*c]IDXGISwapChain1, pDesc: [*c]DXGI_SWAP_CHAIN_DESC1) callconv(.c) HRESULT = null,
        GetFullscreenDesc: ?*const fn (This: [*c]IDXGISwapChain1, pDesc: [*c]DXGI_SWAP_CHAIN_FULLSCREEN_DESC) callconv(.c) HRESULT = null,
        GetHwnd: ?*const fn (This: [*c]IDXGISwapChain1, pHwnd: [*c]HWND) callconv(.c) HRESULT = null,
        GetCoreWindow: ?*const fn (This: [*c]IDXGISwapChain1, refiid: [*c]const IID, ppUnk: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Present1: ?*const fn (This: [*c]IDXGISwapChain1, SyncInterval: UINT, PresentFlags: UINT, pPresentParameters: [*c]const DXGI_PRESENT_PARAMETERS) callconv(.c) HRESULT = null,
        IsTemporaryMonoSupported: ?*const fn (This: [*c]IDXGISwapChain1) callconv(.c) WINBOOL = null,
        GetRestrictToOutput: ?*const fn (This: [*c]IDXGISwapChain1, ppRestrictToOutput: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        SetBackgroundColor: ?*const fn (This: [*c]IDXGISwapChain1, pColor: [*c]const DXGI_RGBA) callconv(.c) HRESULT = null,
        GetBackgroundColor: ?*const fn (This: [*c]IDXGISwapChain1, pColor: [*c]DXGI_RGBA) callconv(.c) HRESULT = null,
        SetRotation: ?*const fn (This: [*c]IDXGISwapChain1, Rotation: DXGI_MODE_ROTATION) callconv(.c) HRESULT = null,
        GetRotation: ?*const fn (This: [*c]IDXGISwapChain1, pRotation: [*c]DXGI_MODE_ROTATION) callconv(.c) HRESULT = null,
    };

    pub const IDXGISwapChain1Vtbl = struct_IDXGISwapChain1Vtbl;

    pub const struct_IDXGISwapChain1 = extern struct {
        lpVtbl: [*c]IDXGISwapChain1Vtbl = null,
    };

    pub const IDXGISwapChain1 = struct_IDXGISwapChain1;

    pub const DXGI_FEATURE_PRESENT_ALLOW_TEARING: c_int = 0;

    pub const enum_DXGI_FEATURE = c_uint;

    pub const DXGI_FEATURE = enum_DXGI_FEATURE;

    pub const IDXGISwapChain4 = struct_IDXGISwapChain4;

    pub const struct_DXGI_MATRIX_3X2_F = extern struct {
        _11: f32 = 0,
        _12: f32 = 0,
        _21: f32 = 0,
        _22: f32 = 0,
        _31: f32 = 0,
        _32: f32 = 0,
    };

    pub const DXGI_MATRIX_3X2_F = struct_DXGI_MATRIX_3X2_F;

    pub const DXGI_HDR_METADATA_TYPE_HDR10: c_int = 1;

    pub const enum_DXGI_HDR_METADATA_TYPE = c_uint;

    pub const DXGI_HDR_METADATA_TYPE = enum_DXGI_HDR_METADATA_TYPE;

    pub const struct_IDXGISwapChain4Vtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGISwapChain4, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGISwapChain4) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGISwapChain4) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGISwapChain4, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGISwapChain4, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGISwapChain4, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGISwapChain4, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]IDXGISwapChain4, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Present: ?*const fn (This: [*c]IDXGISwapChain4, sync_interval: UINT, flags: UINT) callconv(.c) HRESULT = null,
        GetBuffer: ?*const fn (This: [*c]IDXGISwapChain4, buffer_idx: UINT, riid: [*c]const IID, surface: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        SetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain4, fullscreen: WINBOOL, target: [*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain4, fullscreen: [*c]WINBOOL, target: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGISwapChain4, desc: [*c]DXGI_SWAP_CHAIN_DESC) callconv(.c) HRESULT = null,
        ResizeBuffers: ?*const fn (This: [*c]IDXGISwapChain4, buffer_count: UINT, width: UINT, height: UINT, format: DXGI_FORMAT, flags: UINT) callconv(.c) HRESULT = null,
        ResizeTarget: ?*const fn (This: [*c]IDXGISwapChain4, target_mode_desc: [*c]const DXGI_MODE_DESC) callconv(.c) HRESULT = null,
        GetContainingOutput: ?*const fn (This: [*c]IDXGISwapChain4, output: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFrameStatistics: ?*const fn (This: [*c]IDXGISwapChain4, stats: [*c]DXGI_FRAME_STATISTICS) callconv(.c) HRESULT = null,
        GetLastPresentCount: ?*const fn (This: [*c]IDXGISwapChain4, last_present_count: [*c]UINT) callconv(.c) HRESULT = null,
        GetDesc1: ?*const fn (This: [*c]IDXGISwapChain4, pDesc: [*c]DXGI_SWAP_CHAIN_DESC1) callconv(.c) HRESULT = null,
        GetFullscreenDesc: ?*const fn (This: [*c]IDXGISwapChain4, pDesc: [*c]DXGI_SWAP_CHAIN_FULLSCREEN_DESC) callconv(.c) HRESULT = null,
        GetHwnd: ?*const fn (This: [*c]IDXGISwapChain4, pHwnd: [*c]HWND) callconv(.c) HRESULT = null,
        GetCoreWindow: ?*const fn (This: [*c]IDXGISwapChain4, refiid: [*c]const IID, ppUnk: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Present1: ?*const fn (This: [*c]IDXGISwapChain4, SyncInterval: UINT, PresentFlags: UINT, pPresentParameters: [*c]const DXGI_PRESENT_PARAMETERS) callconv(.c) HRESULT = null,
        IsTemporaryMonoSupported: ?*const fn (This: [*c]IDXGISwapChain4) callconv(.c) WINBOOL = null,
        GetRestrictToOutput: ?*const fn (This: [*c]IDXGISwapChain4, ppRestrictToOutput: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        SetBackgroundColor: ?*const fn (This: [*c]IDXGISwapChain4, pColor: [*c]const DXGI_RGBA) callconv(.c) HRESULT = null,
        GetBackgroundColor: ?*const fn (This: [*c]IDXGISwapChain4, pColor: [*c]DXGI_RGBA) callconv(.c) HRESULT = null,
        SetRotation: ?*const fn (This: [*c]IDXGISwapChain4, Rotation: DXGI_MODE_ROTATION) callconv(.c) HRESULT = null,
        GetRotation: ?*const fn (This: [*c]IDXGISwapChain4, pRotation: [*c]DXGI_MODE_ROTATION) callconv(.c) HRESULT = null,
        SetSourceSize: ?*const fn (This: [*c]IDXGISwapChain4, width: UINT, height: UINT) callconv(.c) HRESULT = null,
        GetSourceSize: ?*const fn (This: [*c]IDXGISwapChain4, width: [*c]UINT, height: [*c]UINT) callconv(.c) HRESULT = null,
        SetMaximumFrameLatency: ?*const fn (This: [*c]IDXGISwapChain4, max_latency: UINT) callconv(.c) HRESULT = null,
        GetMaximumFrameLatency: ?*const fn (This: [*c]IDXGISwapChain4, max_latency: [*c]UINT) callconv(.c) HRESULT = null,
        GetFrameLatencyWaitableObject: ?*const fn (This: [*c]IDXGISwapChain4) callconv(.c) HANDLE = null,
        SetMatrixTransform: ?*const fn (This: [*c]IDXGISwapChain4, matrix: [*c]const DXGI_MATRIX_3X2_F) callconv(.c) HRESULT = null,
        GetMatrixTransform: ?*const fn (This: [*c]IDXGISwapChain4, matrix: [*c]DXGI_MATRIX_3X2_F) callconv(.c) HRESULT = null,
        GetCurrentBackBufferIndex: ?*const fn (This: [*c]IDXGISwapChain4) callconv(.c) UINT = null,
        CheckColorSpaceSupport: ?*const fn (This: [*c]IDXGISwapChain4, colour_space: DXGI_COLOR_SPACE_TYPE, colour_space_support: [*c]UINT) callconv(.c) HRESULT = null,
        SetColorSpace1: ?*const fn (This: [*c]IDXGISwapChain4, colour_space: DXGI_COLOR_SPACE_TYPE) callconv(.c) HRESULT = null,
        ResizeBuffers1: ?*const fn (This: [*c]IDXGISwapChain4, buffer_count: UINT, width: UINT, height: UINT, format: DXGI_FORMAT, flags: UINT, node_mask: [*c]const UINT, present_queue: [*c]const [*c]IUnknown) callconv(.c) HRESULT = null,
        SetHDRMetaData: ?*const fn (This: [*c]IDXGISwapChain4, @"type": DXGI_HDR_METADATA_TYPE, size: UINT, metadata: ?*anyopaque) callconv(.c) HRESULT = null,
    };

    pub const IDXGISwapChain4Vtbl = struct_IDXGISwapChain4Vtbl;

    pub const struct_IDXGISwapChain4 = extern struct {
        lpVtbl: [*c]IDXGISwapChain4Vtbl = null,
    };
    /// dxgi1_3 media-composition interface (query from any swapchain; see the
    /// IID comment above). GetFrameStatisticsMedia is its only member we call —
    /// it is NOT a member of IDXGISwapChain3, whose vtable ends with
    /// SetColorSpace1/ResizeBuffers1 (a slot confusion here would call
    /// ResizeBuffers1 with media-argument shapes).
    pub const struct_IDXGISwapChainMediaVtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGISwapChainMedia, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGISwapChainMedia) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGISwapChainMedia) callconv(.c) ULONG = null,
        GetFrameStatisticsMedia: ?*const fn (This: [*c]IDXGISwapChainMedia, stats: [*c]DXGI_FRAME_STATISTICS_MEDIA) callconv(.c) HRESULT = null,
        SetPresentDuration: ?*const fn (This: [*c]IDXGISwapChainMedia, duration: UINT) callconv(.c) HRESULT = null,
        CheckPresentDurationSupport: ?*const fn (This: [*c]IDXGISwapChainMedia, desired: UINT, closest_smaller: [*c]UINT, closest_larger: [*c]UINT) callconv(.c) HRESULT = null,
    };

    pub const IDXGISwapChainMediaVtbl = struct_IDXGISwapChainMediaVtbl;

    pub const struct_IDXGISwapChainMedia = extern struct {
        lpVtbl: [*c]IDXGISwapChainMediaVtbl = null,
    };

    pub const IDXGISwapChainMedia = struct_IDXGISwapChainMedia;

    pub const IDXGIFactory5 = struct_IDXGIFactory5;

    pub const struct_IDXGIFactory5Vtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGIFactory5, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGIFactory5) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGIFactory5) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGIFactory5, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGIFactory5, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGIFactory5, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGIFactory5, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        EnumAdapters: ?*const fn (This: [*c]IDXGIFactory5, adapter_idx: UINT, adapter: [*c][*c]IDXGIAdapter) callconv(.c) HRESULT = null,
        MakeWindowAssociation: ?*const fn (This: [*c]IDXGIFactory5, window: HWND, flags: UINT) callconv(.c) HRESULT = null,
        GetWindowAssociation: ?*const fn (This: [*c]IDXGIFactory5, window: [*c]HWND) callconv(.c) HRESULT = null,
        CreateSwapChain: ?*const fn (This: [*c]IDXGIFactory5, device: [*c]IUnknown, desc: [*c]DXGI_SWAP_CHAIN_DESC, swapchain: [*c][*c]IDXGISwapChain) callconv(.c) HRESULT = null,
        CreateSoftwareAdapter: ?*const fn (This: [*c]IDXGIFactory5, swrast: HMODULE, adapter: [*c][*c]IDXGIAdapter) callconv(.c) HRESULT = null,
        EnumAdapters1: ?*const fn (This: [*c]IDXGIFactory5, Adapter: UINT, ppAdapter: [*c][*c]IDXGIAdapter1) callconv(.c) HRESULT = null,
        IsCurrent: ?*const fn (This: [*c]IDXGIFactory5) callconv(.c) WINBOOL = null,
        IsWindowedStereoEnabled: ?*const fn (This: [*c]IDXGIFactory5) callconv(.c) WINBOOL = null,
        CreateSwapChainForHwnd: ?*const fn (This: [*c]IDXGIFactory5, pDevice: [*c]IUnknown, hWnd: ?*const anyopaque, pDesc: [*c]const DXGI_SWAP_CHAIN_DESC1, pFullscreenDesc: [*c]const DXGI_SWAP_CHAIN_FULLSCREEN_DESC, pRestrictToOutput: [*c]IDXGIOutput, ppSwapChain: [*c][*c]IDXGISwapChain1) callconv(.c) HRESULT = null,
        CreateSwapChainForCoreWindow: ?*const fn (This: [*c]IDXGIFactory5, pDevice: [*c]IUnknown, pWindow: [*c]IUnknown, pDesc: [*c]const DXGI_SWAP_CHAIN_DESC1, pRestrictToOutput: [*c]IDXGIOutput, ppSwapChain: [*c][*c]IDXGISwapChain1) callconv(.c) HRESULT = null,
        GetSharedResourceAdapterLuid: ?*const fn (This: [*c]IDXGIFactory5, hResource: HANDLE, pLuid: [*c]LUID) callconv(.c) HRESULT = null,
        RegisterStereoStatusWindow: ?*const fn (This: [*c]IDXGIFactory5, WindowHandle: HWND, wMsg: UINT, pdwCookie: [*c]DWORD) callconv(.c) HRESULT = null,
        RegisterStereoStatusEvent: ?*const fn (This: [*c]IDXGIFactory5, hEvent: HANDLE, pdwCookie: [*c]DWORD) callconv(.c) HRESULT = null,
        UnregisterStereoStatus: ?*const fn (This: [*c]IDXGIFactory5, dwCookie: DWORD) callconv(.c) void = null,
        RegisterOcclusionStatusWindow: ?*const fn (This: [*c]IDXGIFactory5, WindowHandle: HWND, wMsg: UINT, pdwCookie: [*c]DWORD) callconv(.c) HRESULT = null,
        RegisterOcclusionStatusEvent: ?*const fn (This: [*c]IDXGIFactory5, hEvent: HANDLE, pdwCookie: [*c]DWORD) callconv(.c) HRESULT = null,
        UnregisterOcclusionStatus: ?*const fn (This: [*c]IDXGIFactory5, dwCookie: DWORD) callconv(.c) void = null,
        CreateSwapChainForComposition: ?*const fn (This: [*c]IDXGIFactory5, pDevice: [*c]IUnknown, pDesc: [*c]const DXGI_SWAP_CHAIN_DESC1, pRestrictToOutput: [*c]IDXGIOutput, ppSwapChain: [*c][*c]IDXGISwapChain1) callconv(.c) HRESULT = null,
        GetCreationFlags: ?*const fn (This: [*c]IDXGIFactory5) callconv(.c) UINT = null,
        EnumAdapterByLuid: ?*const fn (This: [*c]IDXGIFactory5, luid: LUID, iid: [*c]const IID, adapter: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        EnumWarpAdapter: ?*const fn (This: [*c]IDXGIFactory5, iid: [*c]const IID, adapter: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        CheckFeatureSupport: ?*const fn (This: [*c]IDXGIFactory5, feature: DXGI_FEATURE, support_data: ?*anyopaque, support_data_size: UINT) callconv(.c) HRESULT = null,
    };

    pub const IDXGIFactory5Vtbl = struct_IDXGIFactory5Vtbl;

    pub const struct_IDXGIFactory5 = extern struct {
        lpVtbl: [*c]IDXGIFactory5Vtbl = null,
    };

    pub const IDXGISwapChain3 = struct_IDXGISwapChain3;

    pub const struct_IDXGISwapChain3Vtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGISwapChain3, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGISwapChain3) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGISwapChain3) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGISwapChain3, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGISwapChain3, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGISwapChain3, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGISwapChain3, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]IDXGISwapChain3, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Present: ?*const fn (This: [*c]IDXGISwapChain3, sync_interval: UINT, flags: UINT) callconv(.c) HRESULT = null,
        GetBuffer: ?*const fn (This: [*c]IDXGISwapChain3, buffer_idx: UINT, riid: [*c]const IID, surface: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        SetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain3, fullscreen: WINBOOL, target: [*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain3, fullscreen: [*c]WINBOOL, target: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGISwapChain3, desc: [*c]DXGI_SWAP_CHAIN_DESC) callconv(.c) HRESULT = null,
        ResizeBuffers: ?*const fn (This: [*c]IDXGISwapChain3, buffer_count: UINT, width: UINT, height: UINT, format: DXGI_FORMAT, flags: UINT) callconv(.c) HRESULT = null,
        ResizeTarget: ?*const fn (This: [*c]IDXGISwapChain3, target_mode_desc: [*c]const DXGI_MODE_DESC) callconv(.c) HRESULT = null,
        GetContainingOutput: ?*const fn (This: [*c]IDXGISwapChain3, output: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFrameStatistics: ?*const fn (This: [*c]IDXGISwapChain3, stats: [*c]DXGI_FRAME_STATISTICS) callconv(.c) HRESULT = null,
        GetLastPresentCount: ?*const fn (This: [*c]IDXGISwapChain3, last_present_count: [*c]UINT) callconv(.c) HRESULT = null,
        GetDesc1: ?*const fn (This: [*c]IDXGISwapChain3, pDesc: [*c]DXGI_SWAP_CHAIN_DESC1) callconv(.c) HRESULT = null,
        GetFullscreenDesc: ?*const fn (This: [*c]IDXGISwapChain3, pDesc: [*c]DXGI_SWAP_CHAIN_FULLSCREEN_DESC) callconv(.c) HRESULT = null,
        GetHwnd: ?*const fn (This: [*c]IDXGISwapChain3, pHwnd: [*c]HWND) callconv(.c) HRESULT = null,
        GetCoreWindow: ?*const fn (This: [*c]IDXGISwapChain3, refiid: [*c]const IID, ppUnk: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Present1: ?*const fn (This: [*c]IDXGISwapChain3, SyncInterval: UINT, PresentFlags: UINT, pPresentParameters: [*c]const DXGI_PRESENT_PARAMETERS) callconv(.c) HRESULT = null,
        IsTemporaryMonoSupported: ?*const fn (This: [*c]IDXGISwapChain3) callconv(.c) WINBOOL = null,
        GetRestrictToOutput: ?*const fn (This: [*c]IDXGISwapChain3, ppRestrictToOutput: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        SetBackgroundColor: ?*const fn (This: [*c]IDXGISwapChain3, pColor: [*c]const DXGI_RGBA) callconv(.c) HRESULT = null,
        GetBackgroundColor: ?*const fn (This: [*c]IDXGISwapChain3, pColor: [*c]DXGI_RGBA) callconv(.c) HRESULT = null,
        SetRotation: ?*const fn (This: [*c]IDXGISwapChain3, Rotation: DXGI_MODE_ROTATION) callconv(.c) HRESULT = null,
        GetRotation: ?*const fn (This: [*c]IDXGISwapChain3, pRotation: [*c]DXGI_MODE_ROTATION) callconv(.c) HRESULT = null,
        SetSourceSize: ?*const fn (This: [*c]IDXGISwapChain3, width: UINT, height: UINT) callconv(.c) HRESULT = null,
        GetSourceSize: ?*const fn (This: [*c]IDXGISwapChain3, width: [*c]UINT, height: [*c]UINT) callconv(.c) HRESULT = null,
        SetMaximumFrameLatency: ?*const fn (This: [*c]IDXGISwapChain3, max_latency: UINT) callconv(.c) HRESULT = null,
        GetMaximumFrameLatency: ?*const fn (This: [*c]IDXGISwapChain3, max_latency: [*c]UINT) callconv(.c) HRESULT = null,
        GetFrameLatencyWaitableObject: ?*const fn (This: [*c]IDXGISwapChain3) callconv(.c) HANDLE = null,
        SetMatrixTransform: ?*const fn (This: [*c]IDXGISwapChain3, matrix: [*c]const DXGI_MATRIX_3X2_F) callconv(.c) HRESULT = null,
        GetMatrixTransform: ?*const fn (This: [*c]IDXGISwapChain3, matrix: [*c]DXGI_MATRIX_3X2_F) callconv(.c) HRESULT = null,
        GetCurrentBackBufferIndex: ?*const fn (This: [*c]IDXGISwapChain3) callconv(.c) UINT = null,
        CheckColorSpaceSupport: ?*const fn (This: [*c]IDXGISwapChain3, colour_space: DXGI_COLOR_SPACE_TYPE, colour_space_support: [*c]UINT) callconv(.c) HRESULT = null,
        SetColorSpace1: ?*const fn (This: [*c]IDXGISwapChain3, colour_space: DXGI_COLOR_SPACE_TYPE) callconv(.c) HRESULT = null,
        ResizeBuffers1: ?*const fn (This: [*c]IDXGISwapChain3, buffer_count: UINT, width: UINT, height: UINT, format: DXGI_FORMAT, flags: UINT, node_mask: [*c]const UINT, present_queue: [*c]const [*c]IUnknown) callconv(.c) HRESULT = null,
    };

    pub const IDXGISwapChain3Vtbl = struct_IDXGISwapChain3Vtbl;

    pub const struct_IDXGISwapChain3 = extern struct {
        lpVtbl: [*c]IDXGISwapChain3Vtbl = null,
    };

    pub const IDXGISwapChain2 = struct_IDXGISwapChain2;

    pub const struct_IDXGISwapChain2Vtbl = extern struct {
        QueryInterface: ?*const fn (This: [*c]IDXGISwapChain2, riid: [*c]const IID, ppvObject: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        AddRef: ?*const fn (This: [*c]IDXGISwapChain2) callconv(.c) ULONG = null,
        Release: ?*const fn (This: [*c]IDXGISwapChain2) callconv(.c) ULONG = null,
        SetPrivateData: ?*const fn (This: [*c]IDXGISwapChain2, guid: [*c]const GUID, data_size: UINT, data: ?*const anyopaque) callconv(.c) HRESULT = null,
        SetPrivateDataInterface: ?*const fn (This: [*c]IDXGISwapChain2, guid: [*c]const GUID, object: [*c]const IUnknown) callconv(.c) HRESULT = null,
        GetPrivateData: ?*const fn (This: [*c]IDXGISwapChain2, guid: [*c]const GUID, data_size: [*c]UINT, data: ?*anyopaque) callconv(.c) HRESULT = null,
        GetParent: ?*const fn (This: [*c]IDXGISwapChain2, riid: [*c]const IID, parent: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        GetDevice: ?*const fn (This: [*c]IDXGISwapChain2, riid: [*c]const IID, device: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Present: ?*const fn (This: [*c]IDXGISwapChain2, sync_interval: UINT, flags: UINT) callconv(.c) HRESULT = null,
        GetBuffer: ?*const fn (This: [*c]IDXGISwapChain2, buffer_idx: UINT, riid: [*c]const IID, surface: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        SetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain2, fullscreen: WINBOOL, target: [*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFullscreenState: ?*const fn (This: [*c]IDXGISwapChain2, fullscreen: [*c]WINBOOL, target: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetDesc: ?*const fn (This: [*c]IDXGISwapChain2, desc: [*c]DXGI_SWAP_CHAIN_DESC) callconv(.c) HRESULT = null,
        ResizeBuffers: ?*const fn (This: [*c]IDXGISwapChain2, buffer_count: UINT, width: UINT, height: UINT, format: DXGI_FORMAT, flags: UINT) callconv(.c) HRESULT = null,
        ResizeTarget: ?*const fn (This: [*c]IDXGISwapChain2, target_mode_desc: [*c]const DXGI_MODE_DESC) callconv(.c) HRESULT = null,
        GetContainingOutput: ?*const fn (This: [*c]IDXGISwapChain2, output: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        GetFrameStatistics: ?*const fn (This: [*c]IDXGISwapChain2, stats: [*c]DXGI_FRAME_STATISTICS) callconv(.c) HRESULT = null,
        GetLastPresentCount: ?*const fn (This: [*c]IDXGISwapChain2, last_present_count: [*c]UINT) callconv(.c) HRESULT = null,
        GetDesc1: ?*const fn (This: [*c]IDXGISwapChain2, pDesc: [*c]DXGI_SWAP_CHAIN_DESC1) callconv(.c) HRESULT = null,
        GetFullscreenDesc: ?*const fn (This: [*c]IDXGISwapChain2, pDesc: [*c]DXGI_SWAP_CHAIN_FULLSCREEN_DESC) callconv(.c) HRESULT = null,
        GetHwnd: ?*const fn (This: [*c]IDXGISwapChain2, pHwnd: [*c]HWND) callconv(.c) HRESULT = null,
        GetCoreWindow: ?*const fn (This: [*c]IDXGISwapChain2, refiid: [*c]const IID, ppUnk: [*c]?*anyopaque) callconv(.c) HRESULT = null,
        Present1: ?*const fn (This: [*c]IDXGISwapChain2, SyncInterval: UINT, PresentFlags: UINT, pPresentParameters: [*c]const DXGI_PRESENT_PARAMETERS) callconv(.c) HRESULT = null,
        IsTemporaryMonoSupported: ?*const fn (This: [*c]IDXGISwapChain2) callconv(.c) WINBOOL = null,
        GetRestrictToOutput: ?*const fn (This: [*c]IDXGISwapChain2, ppRestrictToOutput: [*c][*c]IDXGIOutput) callconv(.c) HRESULT = null,
        SetBackgroundColor: ?*const fn (This: [*c]IDXGISwapChain2, pColor: [*c]const DXGI_RGBA) callconv(.c) HRESULT = null,
        GetBackgroundColor: ?*const fn (This: [*c]IDXGISwapChain2, pColor: [*c]DXGI_RGBA) callconv(.c) HRESULT = null,
        SetRotation: ?*const fn (This: [*c]IDXGISwapChain2, Rotation: DXGI_MODE_ROTATION) callconv(.c) HRESULT = null,
        GetRotation: ?*const fn (This: [*c]IDXGISwapChain2, pRotation: [*c]DXGI_MODE_ROTATION) callconv(.c) HRESULT = null,
        SetSourceSize: ?*const fn (This: [*c]IDXGISwapChain2, width: UINT, height: UINT) callconv(.c) HRESULT = null,
        GetSourceSize: ?*const fn (This: [*c]IDXGISwapChain2, width: [*c]UINT, height: [*c]UINT) callconv(.c) HRESULT = null,
        SetMaximumFrameLatency: ?*const fn (This: [*c]IDXGISwapChain2, max_latency: UINT) callconv(.c) HRESULT = null,
        GetMaximumFrameLatency: ?*const fn (This: [*c]IDXGISwapChain2, max_latency: [*c]UINT) callconv(.c) HRESULT = null,
        GetFrameLatencyWaitableObject: ?*const fn (This: [*c]IDXGISwapChain2) callconv(.c) HANDLE = null,
        SetMatrixTransform: ?*const fn (This: [*c]IDXGISwapChain2, matrix: [*c]const DXGI_MATRIX_3X2_F) callconv(.c) HRESULT = null,
        GetMatrixTransform: ?*const fn (This: [*c]IDXGISwapChain2, matrix: [*c]DXGI_MATRIX_3X2_F) callconv(.c) HRESULT = null,
    };

    pub const IDXGISwapChain2Vtbl = struct_IDXGISwapChain2Vtbl;

    pub const struct_IDXGISwapChain2 = extern struct {
        lpVtbl: [*c]IDXGISwapChain2Vtbl = null,
    };

    pub const DXGI_SWAP_CHAIN_COLOR_SPACE_SUPPORT_FLAG_PRESENT: c_int = 1;

    pub const struct_DXGI_HDR_METADATA_HDR10 = extern struct {
        RedPrimary: [2]UINT16 = @import("std").mem.zeroes([2]UINT16),
        GreenPrimary: [2]UINT16 = @import("std").mem.zeroes([2]UINT16),
        BluePrimary: [2]UINT16 = @import("std").mem.zeroes([2]UINT16),
        WhitePoint: [2]UINT16 = @import("std").mem.zeroes([2]UINT16),
        MaxMasteringLuminance: UINT = 0,
        MinMasteringLuminance: UINT = 0,
        MaxContentLightLevel: UINT16 = 0,
        MaxFrameAverageLightLevel: UINT16 = 0,
    };

    pub const DXGI_HDR_METADATA_HDR10 = struct_DXGI_HDR_METADATA_HDR10;
};

// ---------------------------------------------------------------------------
// Versioned root signatures (1.2) + descriptor views. These live outside the
// pinned translate-c block because the pinned surface predates the tables
// conversion; the layouts mirror d3d12.h exactly (extern structs follow the
// C ABI, so MSVC padding rules apply automatically).
// ---------------------------------------------------------------------------

const rs = struct {
    /// D3D_ROOT_SIGNATURE_VERSION_1_2.
    pub const VERSION_1_2: u32 = 3;
    /// D3D12_ROOT_PARAMETER_TYPE (verified against d3d12.h).
    pub const PARAM_DESCRIPTOR_TABLE: u32 = 0;
    pub const PARAM_32BIT_CONSTANTS: u32 = 1;
    pub const RANGE_SRV: u32 = 0;
    pub const RANGE_UAV: u32 = 1;
    pub const RANGE_DESCRIPTORS_VOLATILE: u32 = 0x1;
    pub const RANGE_OFFSET_APPEND: u32 = 0xFFFFFFFF;
    /// D3D12_SHADER_VISIBILITY_ALL.
    pub const VISIBILITY_ALL: u32 = 0;
    /// D3D12_ROOT_SIGNATURE_FLAG values (verified against d3d12.h).
    pub const FLAG_ALLOW_INPUT_ASSEMBLER: u32 = 0x1;
    pub const FLAG_DENY_HULL: u32 = 0x4;
    pub const FLAG_DENY_DOMAIN: u32 = 0x8;
    pub const FLAG_DENY_GEOMETRY: u32 = 0x10;
    pub const FLAG_DENY_AMPLIFICATION: u32 = 0x100;
    pub const FLAG_DENY_MESH: u32 = 0x200;

    pub const D3D12_DESCRIPTOR_RANGE1 = extern struct {
        RangeType: u32,
        NumDescriptors: u32,
        BaseShaderRegister: u32,
        RegisterSpace: u32,
        Flags: u32,
        OffsetInDescriptorsFromTableStart: u32,
    };

    pub const D3D12_ROOT_DESCRIPTOR_TABLE1 = extern struct {
        NumDescriptorRanges: u32,
        pDescriptorRanges: [*c]const D3D12_DESCRIPTOR_RANGE1,
    };

    pub const D3D12_ROOT_CONSTANTS = extern struct {
        ShaderRegister: u32,
        RegisterSpace: u32,
        Num32BitValues: u32,
    };

    pub const D3D12_ROOT_PARAMETER1 = extern struct {
        ParameterType: u32,
        unnamed_0: extern union {
            DescriptorTable: D3D12_ROOT_DESCRIPTOR_TABLE1,
            Constants: D3D12_ROOT_CONSTANTS,
        },
        ShaderVisibility: u32,
    };

    pub const D3D12_ROOT_SIGNATURE_DESC1 = extern struct {
        NumParameters: u32,
        pParameters: [*c]const D3D12_ROOT_PARAMETER1,
        NumStaticSamplers: u32,
        pStaticSamplers: ?*const anyopaque,
        Flags: u32,
    };

    pub const D3D12_VERSIONED_ROOT_SIGNATURE_DESC = extern struct {
        Version: u32,
        unnamed_0: extern union {
            Desc_1_2: D3D12_ROOT_SIGNATURE_DESC1,
        },
    };

    /// Minimal ID3DBlob (d3d12's serializer hands one back).
    pub const ID3DBlobVtbl = extern struct {
        QueryInterface: ?*const fn (This: *ID3DBlob, riid: *const c.GUID, out: ?*anyopaque) callconv(.c) c.HRESULT = null,
        AddRef: ?*const fn (This: *ID3DBlob) callconv(.c) c.ULONG = null,
        Release: ?*const fn (This: *ID3DBlob) callconv(.c) c.ULONG = null,
        GetBufferPointer: ?*const fn (This: *ID3DBlob) callconv(.c) ?*const anyopaque = null,
        GetBufferSize: ?*const fn (This: *ID3DBlob) callconv(.c) usize = null,
    };
    pub const ID3DBlob = extern struct {
        lpVtbl: [*c]ID3DBlobVtbl,
    };
};

extern "d3d12" fn D3D12SerializeVersionedRootSignature(
    desc: *const rs.D3D12_VERSIONED_ROOT_SIGNATURE_DESC,
    blob: *?*rs.ID3DBlob,
    error_blob: *?*rs.ID3DBlob,
) c.HRESULT;

/// Constants missing from the pinned translate-c surface (values verbatim
/// from d3d12.h / dxgi.h).
const D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV: c.D3D12_DESCRIPTOR_HEAP_TYPE = 0;
const D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE: c.D3D12_DESCRIPTOR_HEAP_FLAGS = 0x1;
const D3D12_SRV_DIMENSION_BUFFER: c.D3D12_SRV_DIMENSION = 1;
const D3D12_UAV_DIMENSION_BUFFER: c.D3D12_UAV_DIMENSION = 1;
const D3D12_BUFFER_SRV_FLAG_RAW: c.D3D12_BUFFER_SRV_FLAGS = 0x1;
const D3D12_BUFFER_UAV_FLAG_RAW: c.D3D12_BUFFER_UAV_FLAGS = 0x1;
const DXGI_FORMAT_R32_TYPELESS: c.DXGI_FORMAT = 39;
/// D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING — identity (0,1,2,3) with the
/// always-set bit; a plain 0 is an INVALID mapping (a zero-mem guard bit is
/// mandatory) and silently poisons the device on WARP.
const D3D12_SHADER_4_COMPONENT_MAPPING_DEFAULT: c.UINT = 0x1688;
const D3D12_RESOURCE_BARRIER_TYPE_TRANSITION: c.D3D12_RESOURCE_BARRIER_TYPE = 0;
const D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES: c.UINT = 0xFFFFFFFF;
const D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE: c.D3D12_RESOURCE_STATES = 0x80;
const D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE: c.D3D12_RESOURCE_STATES = 0x40;
const D3D12_RESOURCE_STATE_RENDER_TARGET: c.D3D12_RESOURCE_STATES = 0x4;
const D3D12_RESOURCE_STATE_COPY_SOURCE: c.D3D12_RESOURCE_STATES = 0x800;

const sdl = @cImport({
    // See src/platform/sdl.zig: translate-c + SIZE_MAX ui64 suffix issue.
    @cDefine("SIZE_MAX", "((size_t)-1)");
    @cInclude("SDL3/SDL.h");
});

/// Free functions exported from d3d12.dll / dxgi.dll (both import libraries
/// are linked by build.zig).
extern "d3d12" fn D3D12GetDebugInterface(riid: *const c.GUID, ppv_debug: ?*anyopaque) c.HRESULT;
extern "d3d12" fn D3D12CreateDevice(
    adapter: ?*anyopaque,
    feature_level: u32,
    riid: *const c.GUID,
    device: ?*anyopaque,
) c.HRESULT;
extern "dxgi" fn CreateDXGIFactory1(riid: *const c.GUID, factory: ?*anyopaque) c.HRESULT;

/// dxgi.h macro (not translated by aro): render-target-output usage bit.
const DXGI_USAGE_RENDER_TARGET_OUTPUT: c.UINT = 0x20;
const debug_build = builtin.mode == .Debug;

// ---------------------------------------------------------------------------
// COM plumbing.
// ---------------------------------------------------------------------------

/// COM GUIDs. The modern Windows SDK import libraries no longer export
/// IID_* symbols and translate-c cannot synthesize `__uuidof`, so the values
/// come verbatim from the SDK headers (d3d12.h, d3d12sdklayers.h,
/// shared/dxgi*.h) — the same source MSVC resolves them from.
fn guid(
    l: u32,
    w1: u16,
    w2: u16,
    b0: u8,
    b1: u8,
    b2: u8,
    b3: u8,
    b4: u8,
    b5: u8,
    b6: u8,
    b7: u8,
) c.GUID {
    return .{ .Data1 = l, .Data2 = w1, .Data3 = w2, .Data4 = .{ b0, b1, b2, b3, b4, b5, b6, b7 } };
}

const IID_ID3D12Device = guid(0x189819f1, 0x1db6, 0x4b57, 0xbe, 0x54, 0x18, 0x21, 0x33, 0x9b, 0x85, 0xf7);
const IID_ID3D12Debug = guid(0x344488b7, 0x6846, 0x474b, 0xb9, 0x89, 0xf0, 0x27, 0x44, 0x82, 0x45, 0xe0);
const IID_ID3D12GraphicsCommandList = guid(0x5b160d0f, 0xac1b, 0x4185, 0x8b, 0xa8, 0xb3, 0xae, 0x42, 0xa5, 0xa4, 0x55);
const IID_ID3D12Resource = guid(0x696442be, 0xa72e, 0x4059, 0xbc, 0x79, 0x5b, 0x5c, 0x98, 0x04, 0x0f, 0xad);
const IID_ID3D12Fence = guid(0x0a753dcf, 0xc4d8, 0x4b91, 0xad, 0xf6, 0xbe, 0x5a, 0x60, 0xd9, 0x5a, 0x76);
const IID_ID3D12CommandAllocator = guid(0x6102dee4, 0xaf59, 0x4b09, 0xb9, 0x99, 0xb4, 0x4d, 0x73, 0xf0, 0x9b, 0x24);
const IID_ID3D12PipelineState = guid(0x765a30f3, 0xf624, 0x4c6f, 0xa8, 0x28, 0xac, 0xe9, 0x48, 0x62, 0x24, 0x45);
const IID_ID3D12DescriptorHeap = guid(0x8efb471d, 0x616c, 0x4f49, 0x90, 0xf7, 0x12, 0x7b, 0xb7, 0x63, 0xfa, 0x51);
const IID_ID3D12QueryHeap = guid(0x0d9658ae, 0xed45, 0x469e, 0xa6, 0x1d, 0x97, 0x0e, 0xc5, 0x83, 0xca, 0xb4);
const IID_ID3D12RootSignature = guid(0xc54a6b66, 0x72df, 0x4ee8, 0x8b, 0xe5, 0xa9, 0x46, 0xa1, 0x42, 0x92, 0x14);
const IID_ID3D12CommandQueue = guid(0x0ec870a6, 0x5d7e, 0x4c22, 0x8c, 0xfc, 0x5b, 0xaa, 0xe0, 0x76, 0x16, 0xed);
const IID_IDXGIAdapter1 = guid(0x29038f61, 0x3839, 0x4626, 0x91, 0xfd, 0x08, 0x68, 0x79, 0x01, 0x1a, 0x05);
const IID_IDXGIFactory5 = guid(0x7632e1f5, 0xee65, 0x4dca, 0x87, 0xfd, 0x84, 0xcd, 0x75, 0xf8, 0x83, 0x8d);
const IID_IDXGISwapChain = guid(0x310d36a0, 0xd2e7, 0x4c0a, 0xaa, 0x04, 0x6a, 0x9d, 0x23, 0xb8, 0x88, 0x6a);
const IID_IDXGISwapChain2 = guid(0xa8be2ac4, 0x199f, 0x4946, 0xb3, 0x31, 0x79, 0x59, 0x9f, 0xb9, 0x8d, 0xe7);
const IID_IDXGISwapChain3 = guid(0x94d99bdb, 0xf1f8, 0x4ab0, 0xb2, 0x36, 0x7d, 0xa0, 0x17, 0x0e, 0xda, 0xb1);
const IID_IDXGISwapChain4 = guid(0x3d585d5a, 0xbd4a, 0x489e, 0xb1, 0xf4, 0x3d, 0xbc, 0xb6, 0x45, 0x2f, 0xfb);
/// From dxgi1_3.h: MIDL_INTERFACE("dd95b90b-f05f-4f6a-bd65-25bfb264bd84").
const IID_IDXGISwapChainMedia = guid(0xdd95b90b, 0xf05f, 0x4f6a, 0xbd, 0x65, 0x25, 0xbf, 0xb2, 0x64, 0xbd, 0x84);
const IID_IDXGIOutput = guid(0xae02eedb, 0xc735, 0x4690, 0x8d, 0x52, 0x5a, 0x8d, 0xc2, 0x02, 0x13, 0xaa);
const IID_IDXGIOutput6 = guid(0x068346e8, 0xaaec, 0x4b84, 0xad, 0xd7, 0x13, 0x7f, 0x51, 0x3f, 0x77, 0xa1);

/// QI helper: `out` receives the interface pointer for the requested IID.
fn queryInterface(riid: *const c.GUID, unknown: *c.IUnknown, out: *?*anyopaque) !void {
    try checkHr(unknown.*.lpVtbl.*.QueryInterface.?(unknown, riid, out));
}

/// Release via the IUnknown vtable; optional- and pointer-safe.
inline fn release(obj: anytype) void {
    const info = @typeInfo(@TypeOf(obj));
    switch (info) {
        .optional => if (obj) |o| {
            const unk: *c.IUnknown = @ptrCast(o);
            _ = unk.*.lpVtbl.*.Release.?(unk);
        },
        .pointer => {
            const unk: *c.IUnknown = @ptrCast(obj);
            _ = unk.*.lpVtbl.*.Release.?(unk);
        },
        else => @compileError("release: pointer or optional pointer expected"),
    }
}

/// MonitorFromWindow default (user32 is linked by build.zig).
extern "user32" fn MonitorFromWindow(hwnd: ?*anyopaque, flags: u32) ?*anyopaque;
const monitor_default_to_nearest: u32 = 2;

extern "kernel32" fn CreateEventW(
    attrs: ?*anyopaque,
    manual_reset: u32,
    initial_state: u32,
    name: ?[*:0]const u16,
) ?*anyopaque;
extern "kernel32" fn CloseHandle(handle: ?*anyopaque) i32;
extern "kernel32" fn WaitForSingleObject(handle: ?*anyopaque, ms: u32) u32;
const wait_infinite: u32 = 0xFFFFFFFF;
const wait_object_0: u32 = 0;

// ---------------------------------------------------------------------------
// HRESULT mapping. Anything >= 0 is success (informational statuses included).
// DXGI_ERROR_DEVICE_REMOVED/RESET/HUNG are the D3D12 faces of
// VK_ERROR_DEVICE_LOST: all three flow into error.DeviceLost and the shared
// recovery path.
// ---------------------------------------------------------------------------

const DXGI_ERROR_NOT_FOUND: c.HRESULT = @bitCast(@as(u32, 0x887A0002));
const DXGI_ERROR_DEVICE_REMOVED: c.HRESULT = @bitCast(@as(u32, 0x887A0005));
const DXGI_ERROR_DEVICE_HUNG: c.HRESULT = @bitCast(@as(u32, 0x887A0006));
const DXGI_ERROR_INVALID_CALL_VALUE: c.HRESULT = @bitCast(@as(u32, 0x887A0001));
const DXGI_ERROR_DEVICE_RESET: c.HRESULT = @bitCast(@as(u32, 0x887A0007));

fn isDeviceLostHr(hr: c.HRESULT) bool {
    return hr == DXGI_ERROR_DEVICE_REMOVED or
        hr == DXGI_ERROR_DEVICE_RESET or
        hr == DXGI_ERROR_DEVICE_HUNG;
}

fn checkHr(hr: c.HRESULT) !void {
    if (hr >= 0) return;
    if (isDeviceLostHr(hr)) return error.DeviceLost;
    return switch (@as(u32, @bitCast(hr))) {
        0x887A0001 => error.DxgiInvalidCall, // DXGI_ERROR_INVALID_CALL
        0x8007000E => error.OutOfMemory, // E_OUTOFMEMORY
        0x80070057 => error.InvalidArgument, // E_INVALIDARG
        else => error.D3D12Error,
    };
}

fn mapHrError(hr: c.HRESULT) anyerror {
    checkHr(hr) catch |e| return e;
    return error.D3D12Error;
}

/// The exact value a resetting driver reports, so the injected failure is
/// mapped by `checkHr` like any other HRESULT (mirror of vulkan.zig's
/// `device_lost_result`).
const device_lost_hresult: c.HRESULT = DXGI_ERROR_DEVICE_REMOVED;

// ---------------------------------------------------------------------------
// Shared seam types live in types.zig so this backend and vulkan.zig present
// them identically through src/gpu/root.zig.
// ---------------------------------------------------------------------------

pub const types = @import("types.zig");

pub const OutputEncoding = types.OutputEncoding;
pub const HdrRequest = types.HdrRequest;

/// A negotiated swapchain output configuration.
pub const Output = struct {
    format: c.DXGI_FORMAT,
    color_space: c.DXGI_COLOR_SPACE_TYPE,
    encoding: OutputEncoding,
    /// True only for an output this renderer knows how to drive with correct
    /// blending — currently the scRGB float16 swapchain (G10 linear) alone.
    hdr: bool,
};

fn isHdrFormat(format: c.DXGI_FORMAT) bool {
    return format == c.DXGI_FORMAT_R16G16B16A16_FLOAT;
}

// ---------------------------------------------------------------------------
// Pure helpers (no D3D12 state — unit-tested below and reusable by the
// headless test suite). Byte-identical semantics to vulkan.zig.
// ---------------------------------------------------------------------------

/// sRGB EOTF (IEC 61966-2-1). Kept in lockstep with the GLSL in quad.vert
/// and vulkan.zig.
pub fn srgbToLinear(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    const s = std.math.clamp(value, 0.0, 1.0);
    return if (s <= 0.04045) s / 12.92 else std.math.pow(f32, (s + 0.055) / 1.055, 2.4);
}

/// The linear scale that places SDR white at `sdr_white_nits` on an scRGB
/// swapchain. SDR output never rescales — its attachment IS the SDR range.
pub fn outputLuminanceScale(hdr: bool, sdr_white_nits: f32) f32 {
    if (!hdr) return 1.0;
    if (!std.math.isFinite(sdr_white_nits) or sdr_white_nits <= 0) return 1.0;
    return sdr_white_nits / types.scrgb_reference_nits;
}

/// The clear value the attachment needs, given a UI color authored in
/// sRGB-encoded terms. A passthrough attachment wants linear light (the
/// display applies the transfer function); a manual-encode attachment is
/// written raw, so it wants the encoded value unchanged.
pub fn clearColorFor(srgb: [4]f32, encoding: OutputEncoding, scale: f32) [4]f32 {
    if (encoding == .srgb_encode) return srgb;
    return .{
        srgbToLinear(srgb[0]) * scale,
        srgbToLinear(srgb[1]) * scale,
        srgbToLinear(srgb[2]) * scale,
        srgb[3],
    };
}

/// Keeps a bad value out of the shader: the dial is a blend factor, and
/// anything outside [0,1] (or a NaN) would make coverage meaningless.
pub fn clampSharpen(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    return std.math.clamp(value, 0.0, 1.0);
}

/// Pixel→NDC root constants for quad_vs. D3D12 clip space is y-up: NDC -1
/// is the viewport BOTTOM (ScreenY = (1-Y)*H/2 + Top), unlike Vulkan's
/// positive-height viewports where -1 is the top. Pixel y-down coordinates
/// therefore need a negated y term: u_screen = (2/w, -2/h, -1, +1).
pub fn screenPushConstant(width: u32, height: u32) [4]f32 {
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    return .{ 2.0 / w, -2.0 / h, -1.0, 1.0 };
}

/// The 14 root constants the 2D pipelines read at b0: `u_screen` @0 (4 f32)
/// and `u_output` @16 (4 f32); bytes 32..55 (the Vulkan pointer slots) are
/// never read by the D3D12 shaders and stay zero. Packing matches the Vulkan
/// push block's scalar half exactly (see D3D12-NOTES.md §2.1).
pub fn pushConstantsFor(
    width: u32,
    height: u32,
    luminance_scale: f32,
    text_sharpen: f32,
) [14]f32 {
    var out: [14]f32 = .{0} ** 14;
    out[0..4].* = screenPushConstant(width, height);
    out[4] = luminance_scale;
    out[5] = clampSharpen(text_sharpen);
    return out;
}

/// The mesh pass's root constant block (20 dwords = 80 bytes): the camera
/// matrix and params; the vertices table is root SRV t0, not a constant
/// (see D3D12-NOTES.md §2.2 — the Vulkan 8-byte pointer slot is dead).
pub const MeshPushConstants = extern struct {
    view_projection: math.Mat4,
    /// x = linear luminance scale; yzw = light direction.
    params: [4]f32,
};

pub fn meshPushConstantsFor(scene: Scene, luminance_scale: f32) MeshPushConstants {
    // The shared camera matrix is authored for Vulkan's y-down clip space
    // (perspectiveReverseZ negates y). D3D12 clip space is y-up — the
    // viewport maps NDC y with ScreenY = (1-Y)*H/2 + Top, so -1 is the
    // viewport BOTTOM, the mirror of Vulkan. Negating the clip-space y row
    // cancels the projection's flip, so the D3D12 image matches Vulkan's,
    // and it restores the clockwise on-screen winding the CW-front mesh PSO
    // culls against. World-space lighting in mesh_vs and the label
    // projection (projectToScreen already assumes NDC -1 = top) are
    // unaffected. (Supersedes D3D12-NOTES.md §3 mesh_vs's old "no matrix
    // fixup" claim.)
    var vp = scene.view_projection;
    for (0..4) |col| vp.c[col][1] = -vp.c[col][1];
    return .{
        .view_projection = vp,
        .params = .{ luminance_scale, scene.light[0], scene.light[1], scene.light[2] },
    };
}

/// Batch scissor rect (pixel space, y-down) → D3D12_RECT, clamped to the
/// swapchain extent. Pixel and framebuffer y both increase downward and the
/// D3D12 scissor is a top-left/bottom-right pair, so no y flip anywhere.
pub fn scissorRect(r: batcher.Rect, width: u32, height: u32) c.D3D12_RECT {
    const max_x: f32 = @floatFromInt(width);
    const max_y: f32 = @floatFromInt(height);
    const x0 = @max(0.0, r.x);
    const y0 = @max(0.0, r.y);
    const x1 = @min(max_x, r.x + r.w);
    const y1 = @min(max_y, r.y + r.h);
    return .{
        .left = @intFromFloat(x0),
        .top = @intFromFloat(y0),
        .right = @intFromFloat(@max(x0, x1)),
        .bottom = @intFromFloat(@max(y0, y1)),
    };
}

/// The pipelines are specialized on the attachment format AND on who applies
/// the transfer function, so either changing invalidates them. (Kept in
/// lockstep with vulkan.zig.)
fn pipelineReplacementRequired(
    has_pipelines: bool,
    current_format: c.DXGI_FORMAT,
    current_encoding: OutputEncoding,
    selected_format: c.DXGI_FORMAT,
    selected_encoding: OutputEncoding,
) bool {
    return has_pipelines and
        (current_format != selected_format or current_encoding != selected_encoding);
}
// ---------------------------------------------------------------------------
// Device-loss fault injection (risk #5 verification) — mirror of vulkan.zig.
// ---------------------------------------------------------------------------

/// The call site that fabricates the synthetic failure.
pub const FaultSite = enum {
    /// The per-slot fence wait — the per-frame CPU throttle.
    fence,
    /// The frame-latency waitable-object wait (swapchain acquire).
    acquire,
    /// ExecuteCommandLists on the graphics queue.
    submit,
    /// IDXGISwapChain::Present.
    present,
};

/// Env-gated synthetic device loss. Parsed once at init (`Renderer.init`);
/// `fire` is the only thing the frame path touches.
pub const FaultInjector = struct {
    /// Presented-frame serial (0-based) whose draw fabricates the failure.
    /// `disarmed` cannot be reached by a real serial, so the frame-path test
    /// needs no optional unwrap, no flag and no second field.
    armed_frame: u64 = disarmed,
    site: FaultSite = default_site,
    /// Injections left at `armed_frame`. A dropped frame does not advance the
    /// presented-frame serial, so `repeat` > 1 fires on that many consecutive
    /// draw attempts — back-to-back recovery.
    remaining: u32 = 0,

    /// 2^64-1 frames at 1000 fps is ~585 million years.
    pub const disarmed: u64 = std.math.maxInt(u64);
    /// Documented default site: the queue submit, where a driver reset is
    /// most commonly first reported.
    pub const default_site: FaultSite = .submit;

    pub const frame_env = "NITRO_FAULT_DEVICE_LOST";
    pub const site_env = "NITRO_FAULT_DEVICE_LOST_SITE";
    pub const repeat_env = "NITRO_FAULT_DEVICE_LOST_REPEAT";

    pub fn armed(self: FaultInjector) bool {
        return self.armed_frame != disarmed;
    }

    /// Pure spec → config. An absent frame spec disarms (the feature is off),
    /// and so does ANY present-but-unparsable spec: a typo must never inject
    /// at a site or frame the operator did not ask for.
    pub fn parse(
        frame_spec: ?[]const u8,
        site_spec: ?[]const u8,
        repeat_spec: ?[]const u8,
    ) FaultInjector {
        const spec = frame_spec orelse return .{};
        const frame = std.fmt.parseInt(u64, spec, 10) catch return .{};
        if (frame == disarmed) return .{};
        const site = if (site_spec) |s|
            std.meta.stringToEnum(FaultSite, s) orelse return .{}
        else
            default_site;
        const repeat: u32 = if (repeat_spec) |r|
            std.fmt.parseInt(u32, r, 10) catch return .{}
        else
            1;
        if (repeat == 0) return .{};
        return .{ .armed_frame = frame, .site = site, .remaining = repeat };
    }

    /// Frame-path test, and the whole state machine. Disarmed cost is one
    /// compare of two already-loaded integers. Consumes one injection when it
    /// fires and disarms for good once `remaining` is exhausted.
    pub inline fn fire(self: *FaultInjector, comptime site: FaultSite, serial: u64) bool {
        if (self.armed_frame != serial) return false;
        if (self.site != site) return false;
        self.remaining -= 1;
        if (self.remaining == 0) self.armed_frame = disarmed;
        return true;
    }

    /// The renderer's only environment read, performed once at init.
    fn fromEnv() FaultInjector {
        const frame_spec = envValue(frame_env);
        const site_spec = envValue(site_env);
        const repeat_spec = envValue(repeat_env);
        return parse(frame_spec, site_spec, repeat_spec);
    }

    /// Absent and empty are the same thing: unset. (libc is linked; the
    /// msvcrt environment is the same one the run loop's envFlag reads.)
    fn envValue(comptime name: [:0]const u8) ?[]const u8 {
        const raw = std.c.getenv(name.ptr) orelse return null;
        const value = std.mem.span(raw);
        return if (value.len == 0) null else value;
    }
};

/// Boolean env presence (NITRO_D3D12_WARP).
fn envFlag(name: [:0]const u8) bool {
    const raw = std.c.getenv(name.ptr) orelse return false;
    return std.mem.span(raw).len != 0;
}

// ---------------------------------------------------------------------------
// Embedded root-signature extraction (one source of truth: the .cso blobs).
// ---------------------------------------------------------------------------

/// Extracts the serialized root signature (the RTS0 chunk payload) from a
/// committed .cso DXBC container. The payload is exactly what
/// CreateRootSignature consumes — no re-serialization, no drift.
fn extractRootSignature(cso: []const u8) ![]const u8 {
    if (cso.len < 32) return error.RootSignatureMissing;
    if (!std.mem.eql(u8, cso[0..4], "DXBC")) return error.RootSignatureMissing;
    const total_size = std.mem.readInt(u32, cso[24..28], .little);
    if (total_size > cso.len) return error.RootSignatureMissing;
    const chunk_count = std.mem.readInt(u32, cso[28..32], .little);
    // Chunk table: chunk_count ascending absolute offsets, one u32 each,
    // starting at byte 32. A chunk's offset points at its fourcc, followed
    // by its u32 size and the payload.
    var i: u32 = 0;
    while (i < chunk_count) : (i += 1) {
        const entry = 32 + i * 4;
        if (entry + 4 > cso.len) return error.RootSignatureMissing;
        const offset = std.mem.readInt(u32, cso[entry..][0..4], .little);
        if (offset + 8 > cso.len) return error.RootSignatureMissing;
        if (std.mem.eql(u8, cso[offset..][0..4], "RTS0")) {
            const size = std.mem.readInt(u32, cso[offset + 4 ..][0..4], .little);
            if (offset + 8 + size > cso.len) return error.RootSignatureMissing;
            return cso[offset + 8 ..][0..size];
        }
    }
    return error.RootSignatureMissing;
}

/// The serialized root signature's parameter count, read from its header
/// (layout: Version, NumParameters, NumStaticSamplers, StaticSamplersOffset).
/// Test-only evidence that the extracted blob is the real thing.
fn rootSignatureParamCount(serialized: []const u8) u32 {
    if (serialized.len < 8) return 0;
    return std.mem.readInt(u32, serialized[4..8], .little);
}

fn readU64(bytes: [*]const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}
// ---------------------------------------------------------------------------
// Renderer resources
// ---------------------------------------------------------------------------

const frames_in_flight = 2;

/// Per-frame-in-flight capacity of the persistent-mapped batch buffers
/// (~209k vertices / ~1M u16 indices). Batches exceeding this are rejected
/// with error.BatchTooLarge — the batcher's u16 index cap keeps real frames
/// far below. (Mirror of vulkan.zig.)
const frame_vertex_bytes: u64 = 4 << 20;
const frame_index_bytes: u64 = 2 << 20;
const frame_job_capacity: u32 = 16384;

/// Buffer heap placement. Mirrors vulkan.zig's memory-type split: shader-
/// readable CPU-authored tables live in UPLOAD-heap buffers (persistent
/// mapped, one @memcpy per upload — vulkan's own upload path is exactly
/// this, so no staging ring is needed), the compute-written prepared table
/// is GPU-resident (DEFAULT heap), and one-shot results land in READBACK.
const HeapKind = enum {
    /// Persistent-mapped, CPU-writable, shader-readable.
    upload,
    /// GPU-resident, written by the glyph compute prepass.
    device,
    /// CPU-readable one-shot results (query resolve, capture).
    readback,
};

const GpuBuffer = struct {
    res: *c.ID3D12Resource,
    /// Stable GPU virtual address — what the vertex/index buffer views and
    /// the query-resolve destination hand the GPU.
    va: u64,
    size: u64,
    /// Persistent mapping when the heap kind allows one.
    mapped: ?[*]u8 = null,

    fn create(
        device: *c.ID3D12Device,
        size: u64,
        kind: HeapKind,
        extra_flags: c.D3D12_RESOURCE_FLAGS,
    ) !GpuBuffer {
        const heap_type: c.D3D12_HEAP_TYPE = switch (kind) {
            .upload => c.D3D12_HEAP_TYPE_UPLOAD,
            .device => c.D3D12_HEAP_TYPE_DEFAULT,
            .readback => c.D3D12_HEAP_TYPE_READBACK,
        };
        const initial_state: c.D3D12_RESOURCE_STATES = switch (kind) {
            // GENERIC_READ covers every read here: SRV, vertex/index fetch,
            // copy source.
            .upload => c.D3D12_RESOURCE_STATE_GENERIC_READ,
            // The prepared table is written as a UAV by the compute prepass
            // and read as an SRV by the fragment stage. Buffers promote
            // implicitly from COMMON on first use and decay back to COMMON at
            // every ExecuteCommandLists boundary, so no explicit barriers are
            // needed around the compute→graphics handoff; the queue-ordering
            // fence does the synchronisation (and the decay boundary makes
            // the writes visible to the graphics execute).
            .device => c.D3D12_RESOURCE_STATE_COMMON,
            .readback => c.D3D12_RESOURCE_STATE_COPY_DEST,
        };
        var heap_props = std.mem.zeroes(c.D3D12_HEAP_PROPERTIES);
        heap_props.Type = heap_type;
        heap_props.CreationNodeMask = 1;
        heap_props.VisibleNodeMask = 1;
        var desc = std.mem.zeroes(c.D3D12_RESOURCE_DESC);
        desc.Dimension = c.D3D12_RESOURCE_DIMENSION_BUFFER;
        desc.Alignment = 0;
        desc.Width = size;
        desc.Height = 1;
        desc.DepthOrArraySize = 1;
        desc.MipLevels = 1;
        desc.Format = c.DXGI_FORMAT_UNKNOWN;
        desc.SampleDesc = .{ .Count = 1, .Quality = 0 };
        desc.Layout = c.D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
        desc.Flags = extra_flags;
        var res: ?*c.ID3D12Resource = null;
        const ccr_hr = device.*.lpVtbl.*.CreateCommittedResource.?(
            device,
            &heap_props,
            c.D3D12_HEAP_FLAG_NONE,
            &desc,
            initial_state,
            null,
            &IID_ID3D12Resource,
            @ptrCast(&res),
        );
        try checkHr(ccr_hr);
        errdefer release(res.?);
        var buffer: GpuBuffer = .{
            .res = res.?,
            .va = res.?.*.lpVtbl.*.GetGPUVirtualAddress.?(res.?),
            .size = size,
        };
        if (kind == .upload or kind == .readback) {
            var ptr: ?*anyopaque = null;
            try checkHr(res.?.*.lpVtbl.*.Map.?(res.?, 0, null, &ptr));
            buffer.mapped = @ptrCast(ptr.?);
        }
        return buffer;
    }

    fn destroy(self: GpuBuffer) void {
        release(self.res);
    }
};

/// Everything device-scoped: destroyed and rebuilt wholesale on device loss.
const Dev = struct {
    device: ?*c.ID3D12Device = null,
    graphics_queue: ?*c.ID3D12CommandQueue = null,
    compute_queue: ?*c.ID3D12CommandQueue = null,
    /// False when the COMPUTE queue type was unavailable and the prepass runs
    /// on a second direct queue: correct, but never reported as concurrency.
    compute_independent: bool = false,
    /// Command-list/allocator queue type for the prepass (matches the queue).
    compute_list_type: c.D3D12_COMMAND_LIST_TYPE = c.D3D12_COMMAND_LIST_TYPE_COMPUTE,
    /// GPU timestamp period (ns per tick); 0 disables timestamp evidence.
    timestamp_period_ns: f64 = 0,

    /// Optional dxgi1_3 media-composition interface for present statistics;
    /// absent when the runtime QI refuses it.
    media_swapchain: ?*c.IDXGISwapChainMedia = null,
    /// One reusable auto-reset event for all fence waits.
    event: ?*anyopaque = null,
    /// GPU-idle fence for the one-shot wait/capture paths.
    idle_fence: ?*c.ID3D12Fence = null,
    idle_value: u64 = 0,

    // -- shader-visible descriptor heap + root signatures (built in-process)
    // The one CBV/SRV/UAV heap every pipeline binds with SetDescriptorHeaps;
    // views live at fixed slots (see the desc_slot_* constants below) and
    // root descriptor tables point at them.
    srv_heap: ?*c.ID3D12DescriptorHeap = null,
    srv_heap_start: c.D3D12_CPU_DESCRIPTOR_HANDLE = .{ .ptr = 0 },
    srv_gpu_start: c.D3D12_GPU_DESCRIPTOR_HANDLE = .{ .ptr = 0 },
    srv_handle_size: usize = 0,
    // -- root signatures (built in-process, versioned 1.2) -----------------
    rs_2d: ?*c.ID3D12RootSignature = null,
    rs_mesh: ?*c.ID3D12RootSignature = null,
    rs_compute: ?*c.ID3D12RootSignature = null,
    pso_solid: ?*c.ID3D12PipelineState = null,
    pso_text: ?*c.ID3D12PipelineState = null,
    pso_image: ?*c.ID3D12PipelineState = null,
    /// Null unless `Options.depth` built the 3D pass.
    pso_mesh: ?*c.ID3D12PipelineState = null,
    pso_compute: ?*c.ID3D12PipelineState = null,

    // -- immutable resources (uploaded once per device lifetime) ----------
    outlines: ?GpuBuffer = null,
    mesh_vertices: ?GpuBuffer = null,
    mesh_indices: ?GpuBuffer = null,
    mesh_index_count: u32 = 0,

    /// Depth format in preference order D32_FLOAT → D24_UNORM_S8_UINT →
    /// D16_UNORM (mirror of vulkan.zig: reverse-Z wants the float exponent).
    depth_format: c.DXGI_FORMAT = 0,

    // -- swapchain-scoped state -------------------------------------------
    swapchain: ?*c.IDXGISwapChain = null,
    swapchain2: ?*c.IDXGISwapChain2 = null,
    swapchain3: ?*c.IDXGISwapChain3 = null,
    swapchain4: ?*c.IDXGISwapChain4 = null,
    /// Frame-latency waitable object; the CPU throttle point.
    waitable: ?*anyopaque = null,
    rtv_heap: ?*c.ID3D12DescriptorHeap = null,
    rtv_handle_size: usize = 0,
    rtv_heap_start: c.D3D12_CPU_DESCRIPTOR_HANDLE = .{ .ptr = 0 },
    backbuffers: []*c.ID3D12Resource = &.{},
    /// One depth attachment per frame slot: two frames are in flight at once
    /// and a shared depth image would be a write-write race between them.
    /// Extent-scoped, so they live and die with the swapchain.
    dsv_heap: ?*c.ID3D12DescriptorHeap = null,
    dsv_handle_size: usize = 0,
    dsv_heap_start: c.D3D12_CPU_DESCRIPTOR_HANDLE = .{ .ptr = 0 },
    depth: [frames_in_flight]?*c.ID3D12Resource = .{ null, null },

    /// The negotiated output configuration behind `format` (color space,
    /// who applies the transfer function, and whether it is an HDR space).
    format: c.DXGI_FORMAT = 0,
    output: Output = .{
        .format = 0,
        .color_space = 0,
        .encoding = .passthrough,
        .hdr = false,
    },
    /// Linear scale placing SDR white at the requested display level.
    luminance_scale: f32 = 1.0,
    /// True once SetHDRMetaData accepted this swapchain's mastering volume.
    hdr_metadata_set: bool = false,
    /// SetColorSpace1/CheckColorSpaceSupport were reachable (swapchain3/4 QI).
    colorspace_ext: bool = false,
    /// Tearing negotiated onto this swapchain.
    allow_tearing: bool = false,
    extent_width: u32 = 0,
    extent_height: u32 = 0,

    /// One-shot command allocator/list for capture (allocated per device).
    capture_alloc: ?*c.ID3D12CommandAllocator = null,
    capture_list: ?*c.ID3D12GraphicsCommandList = null,

    frames: [frames_in_flight]Frame = .{ .{}, .{} },

    fn rtvHandle(dev: *const Dev, index: u32) c.D3D12_CPU_DESCRIPTOR_HANDLE {
        return .{ .ptr = dev.rtv_heap_start.ptr + index * dev.rtv_handle_size };
    }

    fn dsvHandle(dev: *const Dev, slot: u32) c.D3D12_CPU_DESCRIPTOR_HANDLE {
        return .{ .ptr = dev.dsv_heap_start.ptr + slot * dev.dsv_handle_size };
    }

    fn srvCpuHandle(dev: *const Dev, slot: u32) c.D3D12_CPU_DESCRIPTOR_HANDLE {
        return .{ .ptr = dev.srv_heap_start.ptr + @as(usize, slot) * dev.srv_handle_size };
    }

    fn srvGpuHandle(dev: *const Dev, slot: u32) c.D3D12_GPU_DESCRIPTOR_HANDLE {
        return .{ .ptr = dev.srv_gpu_start.ptr + @as(u64, slot) * dev.srv_handle_size };
    }
};
/// Fixed slots in the shader-visible CBV/SRV/UAV heap. Immutable tables
/// (outlines, mesh vertices) occupy the first slots; per-frame-in-flight
/// views follow, indexed by frame slot.
const desc_slot_outlines: u32 = 0;
const desc_slot_mesh_vertices: u32 = 1;
const desc_slot_jobs_base: u32 = 2; // + frame slot
const desc_slot_curves_srv_base: u32 = 4; // + frame slot
const desc_slot_pixels_base: u32 = 8;
const desc_slot_curves_uav_base: u32 = 6; // + frame slot
/// Generous shader-visible heap: 8 live views today, room to grow without
/// resizing anything.
const desc_heap_capacity: u32 = 4096;

const Frame = struct {
    graphics_alloc: ?*c.ID3D12CommandAllocator = null,
    compute_alloc: ?*c.ID3D12CommandAllocator = null,
    graphics_list: ?*c.ID3D12GraphicsCommandList = null,
    compute_list: ?*c.ID3D12GraphicsCommandList = null,
    /// Persistent-mapped host-visible batch buffers (this frame slot only).
    /// Optional so a partially-initialized frame deinitializes safely.
    /// `jobs_staging` is the CPU write target; `jobs` (DEFAULT heap) is the
    /// table the compute prepass copies in and reads as a raw SRV.
    vertices: ?GpuBuffer = null,
    indices: ?GpuBuffer = null,
    jobs_staging: ?GpuBuffer = null,
    jobs: ?GpuBuffer = null,
    pixels: ?GpuBuffer = null,
    pixels_staging: ?GpuBuffer = null,
    image_id: ?u64 = null,
    image_copy_bytes: usize = 0,
    /// GPU-resident prepared coefficient table (compute writes, PS reads).
    curves: ?GpuBuffer = null,
    /// Per-slot fences: `fence` throttles CPU reuse of the whole slot (its
    /// value rises with every graphics submission); `compute_fence` carries
    /// the compute→graphics ordering.
    fence: ?*c.ID3D12Fence = null,
    fence_value: u64 = 0,
    compute_fence: ?*c.ID3D12Fence = null,
    compute_fence_value: u64 = 0,
    /// 64-byte READBACK buffer: t0/t1 (compute), t2/t3 (graphics) and the
    /// occlusion count, resolved at the end of each submission.
    readback: ?GpuBuffer = null,
    ts_heap: ?*c.ID3D12QueryHeap = null,
    /// One occlusion query bracketing the depth pass; null unless 3D is on.
    occl_heap: ?*c.ID3D12QueryHeap = null,
    submitted: bool = false,
}; // ---------------------------------------------------------------------------
// Renderer

pub const FrameStats = types.FrameStats;

pub const Options = types.Options;

pub const Scene = types.Scene;

pub const OutputStats = types.OutputStats;
pub const SceneStats = types.SceneStats;
pub const BindlessStats = types.BindlessStats;
pub const AnalyticStats = types.AnalyticStats;

pub const scrgb_reference_nits = types.scrgb_reference_nits;
pub const default_sdr_white_nits = types.default_sdr_white_nits;
pub const default_text_sharpen = types.default_text_sharpen;
pub const monotonicNowNs = types.monotonicNowNs;
/// QPC ticks → nanoseconds on the same domain `types.monotonicNowNs` uses on
/// Windows (RtlQueryPerformanceCounter-derived): identical integer split, so
/// a SyncQPCTime and a recorded submit_end_ns are directly subtractable.
fn qpcTicksToNs(counter: i64, frequency: u64) u64 {
    if (frequency == 0 or counter <= 0) return 0;
    const ticks: u64 = @intCast(counter);
    return (ticks / frequency) * std.time.ns_per_s +
        (ticks % frequency) * std.time.ns_per_s / frequency;
}

/// One presented frame awaiting its display-sync statistics: DXGI's own
/// PresentCount (authoritative even across discarded/failed frames) plus the
/// submit timestamp the measured photon interval starts from.
const PresentStamp = struct {
    count: u64 = 0,
    submit_end_ns: u64 = 0,
};

/// Sanity bound for a measured submit→sync interval. DXGI composing out of a
/// mode change can report QPC values that are not this frame's; anything this
/// large is corrupt statistics, not latency, and counts as a miss instead.
const photon_sync_max_ns: u64 = 200 * std.time.ns_per_ms;

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    /// SDL_Window* as received from the platform shell (kept for extent
    /// queries on swapchain rebuild).
    sdl_window: *anyopaque,

    /// Output configuration, fixed at init and reapplied on every swapchain
    /// rebuild and device-loss recovery.
    options: Options = .{},

    /// The Win32 HWND the swapchain presents into.
    hwnd: ?*anyopaque = null,

    // Instance-scoped state (survives device loss): the factory, the chosen
    // adapter and the capability flags they carry.
    factory: ?*c.IDXGIFactory5 = null,
    adapter: ?*c.IDXGIAdapter1 = null,
    /// Factory reported DXGI_FEATURE_PRESENT_ALLOW_TEARING.
    tearing_supported: bool = false,
    /// The display the window sits on reports ST.2084 (PQ). Mirrors the
    /// Vulkan backend's colorspace-extension gate.
    hdr_display_capable: bool = false,

    /// Synthetic device loss; configured once, from init.
    fault: FaultInjector = .{},

    dev: Dev = .{},

    /// Next frame slot to use (round-robin over frames_in_flight).
    frame_index: u32 = 0,
    /// Flip-discard makes back buffer contents undefined after Present, so a
    /// capture must copy the frame before the present: `requestCaptureFrame`
    /// arms it for presented-frame index `capture_at_frame`, drawScene
    /// performs the copy into `capture_pixels`, captureFrame maps it.
    capture_at_frame: ?u64 = null,
    capture_pixels: ?GpuBuffer = null,
    /// Graphics fence of the frame whose capture copy is in flight; set when
    /// the capture copy is recorded, consumed (nulled) by captureFrame. The
    /// shared idle fence cannot be used here: the compute queue signals it
    /// too, so a wait on it can return before the graphics list — and the
    /// copy inside it — has run.
    capture_fence: ?*c.ID3D12Fence = null,
    capture_fence_value: u64 = 0,
    /// Row pitch of the staged back buffer footprint (capture unpacking).
    capture_row_pitch: u32 = 0,
    /// Swapchain back buffer the last successful draw rendered into; what
    /// `captureFrame` reads back.
    last_backbuffer_index: u32 = 0,
    /// Set once a draw has completed, so a capture cannot read a buffer that
    /// was never rendered.
    has_presented_image: bool = false,
    /// Set when the window no longer matches the swapchain; rebuilt next draw.
    swapchain_dirty: bool = false,

    last_acquire_wait_ns: u64 = 0,
    last_submit_ns: u64 = 0,
    last_submit_end_ns: u64 = 0,
    /// Measured submit→display-sync interval for the newest completed
    /// present (GetFrameStatistics SyncQPCTime), sticky until the next
    /// measurement replaces it; 0 = never measured. Read through stats().
    present_sync_ns: u64 = 0,
    /// Cumulative accepted measurements — run.zig detects freshness by count.
    present_sync_samples: u64 = 0,
    /// Stamps that were skipped past (stats jumped) or failed the sanity
    /// bound; no measurement exists for them.
    present_sync_misses: u64 = 0,
    /// FIFO of presented frames awaiting their sync statistics. DXGI may
    /// report statistics several frames late, so retain the complete rolling
    /// measurement window rather than assuming the one-frame waitable depth.
    present_stamps: [120]PresentStamp = @splat(.{}),
    present_stamp_head: u8 = 0,
    present_stamp_len: u8 = 0,
    /// QPC frequency captured once (initDevice) for SyncQPCTime conversion.
    qpc_frequency: u64 = 0,

    /// Successfully presented frames since process start; survives a device
    /// loss, and is the "frame N" the fault injector arms against.
    frames_presented: u64 = 0,
    /// Completed device-loss recoveries (destroy + re-init) this session.
    /// Surfaced by the run loop as `device_lost_recoveries`.
    device_lost_recoveries: u64 = 0,

    /// Timestamp evidence, collected only after the owning frame fence.
    gpu_compute_ns: u64 = 0,
    gpu_graphics_ns: u64 = 0,
    gpu_overlap_ns: u64 = 0,
    gpu_overlap_frames: u64 = 0,
    gpu_samples: u64 = 0,
    previous_graphics: [2]u64 = .{ 0, 0 },

    /// Depth-pass occlusion evidence, collected at the same fence.
    depth_samples_passed: u64 = 0,
    depth_query_frames: u64 = 0,
    occlusion_precise: bool = false,

    /// True while a device-loss recovery is in progress: GPU-idle waits are
    /// skipped, because a removed device may never signal.
    recovering: bool = false,

    // Embedded DXIL (committed by the shader build; see D3D12-NOTES.md).
    const quad_vs_cso = @embedFile("shaders/quad_vs.cso");
    const image_ps_cso = @embedFile("shaders/image_ps.cso");
    const image_ps_srgb_cso = @embedFile("shaders/image_ps_srgb.cso");
    const quad_solid_ps_cso = @embedFile("shaders/quad_solid_ps.cso");
    const quad_solid_ps_srgb_cso = @embedFile("shaders/quad_solid_ps_srgb.cso");
    const text_vs_cso = @embedFile("shaders/text_vs.cso");
    const text_ps_cso = @embedFile("shaders/text_ps.cso");
    const text_ps_srgb_cso = @embedFile("shaders/text_ps_srgb.cso");
    const glyph_cs_cso = @embedFile("shaders/glyph_cs.cso");
    const mesh_vs_cso = @embedFile("shaders/mesh_vs.cso");
    const mesh_ps_cso = @embedFile("shaders/mesh_ps.cso");
    const mesh_ps_srgb_cso = @embedFile("shaders/mesh_ps_srgb.cso");

    // ------------------------------------------------------------------ //

    pub fn init(
        allocator: std.mem.Allocator,
        sdl_window: *anyopaque,
        options: Options,
    ) !Renderer {
        // The renderer's ONLY environment lookup: the frame path compares
        // integers that already live in this struct (perf contract rule 2/3).
        const fault = FaultInjector.fromEnv();
        if (fault.armed()) std.debug.print(
            "nitro/d3d12: device-loss fault injection armed — site={s} frame={d} repeat={d}\n",
            .{ @tagName(fault.site), fault.armed_frame, fault.remaining },
        );
        var r: Renderer = .{
            .gpa = allocator,
            .sdl_window = sdl_window,
            .options = options,
            .fault = fault,
        };
        errdefer r.deinit();

        // -- HWND from SDL3's window properties ------------------------
        const props = sdl.SDL_GetWindowProperties(@ptrCast(sdl_window));
        const hwnd = sdl.SDL_GetPointerProperty(
            props,
            sdl.SDL_PROP_WINDOW_WIN32_HWND_POINTER,
            null,
        );
        if (hwnd == null) return error.SdlSurfaceCreationFailed;
        r.hwnd = hwnd;

        // -- debug layer, before any device exists ----------------------
        if (debug_build) {
            var dbg: ?*c.ID3D12Debug = null;
            const dhr = D3D12GetDebugInterface(&IID_ID3D12Debug, @ptrCast(&dbg));
            if (dhr >= 0) {
                _ = dbg.?.*.lpVtbl.*.EnableDebugLayer.?(dbg.?);
                release(dbg);
            } else {
                std.debug.print(
                    "nitro/d3d12: debug layer unavailable (0x{x}) — continuing without validation\n",
                    .{@as(u32, @bitCast(dhr))},
                );
            }
        }

        // -- factory (instance-scoped: survives device loss) ------------
        var factory: ?*c.IDXGIFactory5 = null;
        try checkHr(CreateDXGIFactory1(&IID_IDXGIFactory5, @ptrCast(&factory)));
        r.factory = factory;
        // Tearing support decides the present mode (factory-scoped query).
        // NITRO_D3D12_VSYNC=1 opts out of tearing: SyncInterval 1 presents
        // and no ALLOW_TEARING flag. It is useful for display-statistics
        // experiments, but this host may still return DISJOINT or zeroed
        // statistics; the default tearing path therefore keeps the estimate
        // until a DXGI sample is actually accepted.
        var tearing: c.BOOL = 0;
        const tearing_hr = factory.?.*.lpVtbl.*.CheckFeatureSupport.?(
            factory.?,
            c.DXGI_FEATURE_PRESENT_ALLOW_TEARING,
            &tearing,
            @sizeOf(c.BOOL),
        );
        r.tearing_supported = tearing_hr >= 0 and tearing != 0 and !envFlag("NITRO_D3D12_VSYNC");

        // -- adapter pick -----------------------------------------------
        if (envFlag("NITRO_D3D12_WARP")) {
            // Software adapter for headless verification (smoke contract).
            // EnumWarpAdapter is a Factory4 method; Factory5's vtable carries
            // it (contiguous derivation).
            var soft: ?*anyopaque = null;
            _ = factory.?.*.lpVtbl.*.EnumWarpAdapter.?(
                factory.?,
                &IID_IDXGIAdapter1,
                @ptrCast(&soft),
            );
            if (soft == null) return error.NoD3D12Device;
            r.adapter = @ptrCast(@alignCast(soft.?));
        } else {
            r.adapter = try r.pickAdapter();
        }

        // HDR display capability: the output owning the window's monitor
        // reports ST.2084 (PQ) as its color space when HDR is active.
        r.hdr_display_capable = r.displayHdrCapable();
        if (options.hdr == .on and !r.hdr_display_capable)
            return error.HdrColorSpaceUnsupported;

        // -- device and everything device-scoped ------------------------
        try r.initDevice();
        return r;
    }

    pub fn deinit(self: *Renderer) void {
        self.deinitDevice();
        release(self.factory);
        self.factory = null;
        release(self.adapter);
        self.adapter = null;
    }

    pub fn stats(self: *const Renderer) FrameStats {
        return .{
            .acquire_wait_ns = self.last_acquire_wait_ns,
            .submit_ns = self.last_submit_ns,
            .submit_end_ns = self.last_submit_end_ns,
            .present_sync_ns = self.present_sync_ns,
            .present_sync_samples = self.present_sync_samples,
            .present_sync_misses = self.present_sync_misses,
        };
    }

    /// What the swapchain actually negotiated — never what was requested.
    pub fn outputStats(self: *const Renderer) OutputStats {
        const dev = &self.dev;
        return .{
            .format = @intCast(dev.output.format),
            .color_space = @intCast(dev.output.color_space),
            .hdr = dev.output.hdr,
            .encoding = dev.output.encoding,
            .luminance_scale = dev.luminance_scale,
            .sdr_white_nits = if (dev.output.hdr)
                self.options.sdr_white_nits
            else
                scrgb_reference_nits,
            .metadata_set = dev.hdr_metadata_set,
            .colorspace_ext = dev.colorspace_ext,
            .metadata_ext = dev.swapchain4 != null,
        };
    }

    /// The binding state as the shaders received it, read from the first
    /// frame slot (both slots share the immutable outline view and differ
    /// only in which per-slot views they point at).
    pub fn bindlessStats(self: *const Renderer) BindlessStats {
        const dev = &self.dev;
        const frame = &dev.frames[0];
        var resolved: u32 = 0;
        if (dev.outlines != null) resolved += 1;
        if (frame.jobs != null) resolved += 1;
        if (frame.pixels != null) resolved += 1;
        if (frame.curves != null) resolved += 1;
        return .{
            // One shader-visible CBV/SRV/UAV heap; every pipeline binds it
            // whole and the root parameters are 1-descriptor tables.
            .descriptor_sets = 1,
            .push_constant_bytes = 56,
            .resources_resolved = resolved,
            .resources_total = 4,
        };
    }

    pub fn analyticStats(self: *const Renderer) AnalyticStats {
        const dev = &self.dev;
        return .{
            .compute_ns = self.gpu_compute_ns,
            .graphics_ns = self.gpu_graphics_ns,
            .overlap_ns = self.gpu_overlap_ns,
            .overlap_frames = self.gpu_overlap_frames,
            .samples = self.gpu_samples,
            .independent_queue = dev.compute_independent,
        };
    }

    /// Explicit swapchain rebuild (resize notifications that bypass draw's
    /// internal handling). Safe to call any time the device is alive. A
    /// device loss here recovers exactly like one inside `draw` and is
    /// reported as error.DeviceLost, so the caller re-uploads its outlines.
    pub fn recreate(self: *Renderer) !void {
        self.swapchain_dirty = false;
        try self.waitDeviceIdle();
        try self.createSwapchain(true);
    }

    /// Immutable exact font curves, uploaded once per device lifetime.
    /// No glyph lookup, zoom, or animation performs a raster/texture upload.
    pub fn uploadOutlines(self: *Renderer, curves: []const outline.Curve) !void {
        const dev = &self.dev;
        if (dev.outlines != null) return error.OutlinesAlreadyUploaded;
        const bytes = std.mem.sliceAsBytes(curves);
        if (bytes.len == 0) return error.EmptyOutlines;
        // The outline table is read as a RAW SRV, and D3D12 requires every
        // raw/structured view's resource to carry ALLOW_UNORDERED_ACCESS —
        // a flag the UPLOAD heap rejects. It therefore lives in the DEFAULT
        // heap and arrives through a one-shot staging copy, exactly like the
        // compute-written prepared table (vulkan.zig keeps a host-visible
        // table because its memory model allows it; D3D12's does not).
        dev.outlines = try GpuBuffer.create(dev.device.?, bytes.len, .device, c.D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
        try self.stageToDefault(dev.outlines.?, bytes);
        // The descriptor table t0 points at: raw ByteAddressBuffer view of
        // the whole outline table (48-byte Curve stride lives in the shader).
        createBufferSrv(dev.device.?, dev.outlines.?, Dev.srvCpuHandle(dev, desc_slot_outlines), 0);
    }

    /// One staging UPLOAD buffer + CopyBufferRegion through the one-shot
    /// capture list, then a GPU-idle wait. Used by the immutable tables;
    /// the per-frame job copy takes the same path on the compute list.
    fn stageToDefault(self: *Renderer, dst: GpuBuffer, bytes: []const u8) !void {
        const dev = &self.dev;
        const staging = try GpuBuffer.create(dev.device.?, bytes.len, .upload, c.D3D12_RESOURCE_FLAG_NONE);
        defer staging.destroy();
        @memcpy(staging.mapped.?[0..bytes.len], bytes);
        const list = dev.capture_list.?;
        try checkHr(dev.capture_alloc.?.*.lpVtbl.*.Reset.?(dev.capture_alloc.?));
        try checkHr(list.*.lpVtbl.*.Reset.?(list, dev.capture_alloc.?, null));
        // COMMON → COPY_DEST promotion is implicit for buffers; the
        // ExecuteCommandLists boundary below decays it back, so the next
        // promotion (SRV read) is implicit too.
        list.*.lpVtbl.*.CopyBufferRegion.?(list, dst.res, 0, staging.res, 0, bytes.len);
        try checkHr(list.*.lpVtbl.*.Close.?(list));
        var cmds: [1][*c]c.ID3D12CommandList = undefined;
        cmds[0] = @ptrCast(list);
        dev.graphics_queue.?.*.lpVtbl.*.ExecuteCommandLists.?(
            dev.graphics_queue.?,
            1,
            @ptrCast(&cmds),
        );
        dev.idle_value += 1;
        try checkHr(dev.graphics_queue.?.*.lpVtbl.*.Signal.?(dev.graphics_queue.?, dev.idle_fence.?, dev.idle_value));
        try self.waitFenceValue(dev.idle_fence.?, dev.idle_value);
    }

    /// SRV t0 by SV_VertexID; only the indices are bound as a buffer.
    pub fn uploadMesh(
        self: *Renderer,
        vertices: []const mesh_mod.Vertex,
        indices: []const u32,
    ) !void {
        const dev = &self.dev;
        if (!self.options.depth) return error.DepthPassDisabled;
        if (dev.mesh_vertices != null) return error.MeshAlreadyUploaded;
        const vertex_bytes = std.mem.sliceAsBytes(vertices);
        const index_bytes = std.mem.sliceAsBytes(indices);
        if (vertex_bytes.len == 0 or index_bytes.len == 0) return error.EmptyMesh;
        for (indices) |index| {
            if (index >= vertices.len) return error.MeshIndexOutOfRange;
        }
        // Published to `dev` as each allocation succeeds, so a failure part
        // way through is still released by deinitDevice.
        // Structured views require ALLOW_UNORDERED_ACCESS like raw views, so
        // the vertex table lives in the DEFAULT heap behind a staging copy
        // (same reason as the outline table).
        dev.mesh_vertices = try GpuBuffer.create(dev.device.?, vertex_bytes.len, .device, c.D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
        try self.stageToDefault(dev.mesh_vertices.?, vertex_bytes);
        dev.mesh_indices = try GpuBuffer.create(dev.device.?, index_bytes.len, .upload, c.D3D12_RESOURCE_FLAG_NONE);
        @memcpy(dev.mesh_indices.?.mapped.?[0..index_bytes.len], index_bytes);
        // StructuredBuffer<MeshVertex> SRV (stride 20) at the mesh
        // signature's t0 table slot.
        createBufferSrv(dev.device.?, dev.mesh_vertices.?, Dev.srvCpuHandle(dev, desc_slot_mesh_vertices), @sizeOf(mesh_mod.Vertex));
        dev.mesh_index_count = @intCast(indices.len);
    }

    /// The pixels the GPU actually produced for the last presented frame,
    /// as packed RGBA8, top row first. Answers visual questions that frame
    /// times and validation logs cannot, without needing the window to be
    /// visible to anybody.
    ///
    /// A one-shot debug path: it waits for the GPU to go idle and allocates a
    /// staging resource it releases before returning, so it belongs in a
    /// capture run, not in a frame loop. HDR output is refused rather than
    /// guessed at — a float scRGB frame needs a tone map to become an 8-bit
    /// image, and inventing one here would make the capture a lie.
    pub fn captureFrame(self: *Renderer, allocator: std.mem.Allocator) ![]u8 {
        const dev = &self.dev;
        if (!self.has_presented_image) return error.NothingPresented;
        const swizzle = switch (dev.output.format) {
            c.DXGI_FORMAT_B8G8R8A8_UNORM, c.DXGI_FORMAT_B8G8R8A8_TYPELESS => true,
            c.DXGI_FORMAT_R8G8B8A8_UNORM, c.DXGI_FORMAT_R8G8B8A8_TYPELESS => false,
            else => return error.CaptureFormatUnsupported,
        };
        // The pixels were copied before the Present that makes flip-discard
        // back buffer contents undefined (see the drawScene hook); all that
        // remains is mapping the READBACK staging buffer.
        const staging = self.capture_pixels orelse return error.CaptureNotRequested;
        defer {
            staging.destroy();
            self.capture_pixels = null;
        }
        const width = dev.extent_width;
        const height = dev.extent_height;
        const bytes: u64 = @as(u64, width) * height * 4;
        // Block on the captured frame's graphics fence before mapping: the
        // copy is the tail of that frame's graphics list. (See the field
        // comment on capture_fence for why the idle fence would race.)
        if (self.capture_fence) |f| {
            if (dev.device != null and !self.recovering)
                try self.waitFenceValue(f, self.capture_fence_value);
            self.capture_fence = null;
        }

        const pixels = try allocator.alloc(u8, @intCast(bytes));
        errdefer allocator.free(pixels);
        const mapped = staging.mapped orelse return error.FrameBufferNotMapped;
        // The staged texture has the driver's row pitch; pack it tightly.
        const pitch = self.capture_row_pitch;
        if (pitch == width * 4) {
            @memcpy(pixels, mapped[0..pixels.len]);
        } else {
            const row_bytes: usize = @as(usize, width) * 4;
            for (0..height) |y| {
                const src: usize = @as(usize, y) * pitch;
                const dst: usize = @as(usize, y) * row_bytes;
                @memcpy(pixels[dst..][0..row_bytes], mapped[src..][0..row_bytes]);
            }
        }
        // Swapchain alpha is undefined under an OPAQUE composite; a viewer
        // would otherwise render the capture as see-through.
        if (swizzle) capture_mod.bgraToRgba(pixels) else forceOpaque(pixels);
        return pixels;
    }

    /// Arms a one-shot readback of the next frame, matching the Vulkan seam.
    /// The copy is recorded before flip-discard Present invalidates the back
    /// buffer contents; `captureFrame` waits for that graphics submission.
    pub fn armCapture(self: *Renderer) !void {
        _ = switch (self.dev.output.format) {
            c.DXGI_FORMAT_B8G8R8A8_UNORM,
            c.DXGI_FORMAT_B8G8R8A8_TYPELESS,
            c.DXGI_FORMAT_R8G8B8A8_UNORM,
            c.DXGI_FORMAT_R8G8B8A8_TYPELESS,
            => {},
            else => return error.CaptureFormatUnsupported,
        };
        if (self.capture_at_frame != null) return;
        if (self.capture_pixels != null) return error.CaptureAlreadyPending;
        self.capture_at_frame = self.frames_presented;
    }

    pub fn captureExtent(self: *const Renderer) [2]u32 {
        return .{ self.dev.extent_width, self.dev.extent_height };
    }

    /// Occlusion evidence for the depth pass; `frames == 0` when 3D is off.
    pub fn sceneStats(self: *const Renderer) SceneStats {
        return .{
            .samples_passed = self.depth_samples_passed,
            .frames = self.depth_query_frames,
            .precise = self.occlusion_precise,
        };
    }

    /// The negotiated depth format, or 0 when the 3D pass is off.
    pub fn depthFormat(self: *const Renderer) u32 {
        return @intCast(self.dev.depth_format);
    }

    /// Acquire (waitable object), copy into fence-protected persistent
    /// buffers, submit useful compute independently, then graphics waiting on
    /// the compute fence. Device loss recreates and drops this frame.
    pub fn draw(self: *Renderer, batch: batcher.Batch, clear: [4]f32) !void {
        return self.drawScene(null, batch, clear);
    }

    /// `draw` with a depth-tested 3D pass underneath the UI. Passing null is
    /// identical to `draw`; passing a scene without `Options.depth` (or before
    /// `uploadMesh`) simply renders the 2D frame — the pass is a capability,
    /// not a mode switch that can strand a frame.
    pub fn drawScene(
        self: *Renderer,
        scene: ?Scene,
        batch: batcher.Batch,
        clear: [4]f32,
    ) !void {
        if (self.swapchain_dirty) {
            self.swapchain_dirty = false;
            self.recreateSwapchain() catch |e| return self.mapDeviceLost(e);
        }
        // The window resized without a recreate() call: rebuild before the
        // frame touches a stale extent. (Vulkan learns this from Present
        // returning OUT_OF_DATE; flip-model Present rarely reports it.)
        if (self.windowPixelExtentChanged()) {
            self.recreateSwapchain() catch |e| return self.mapDeviceLost(e);
        }
        const dev = &self.dev;
        const frame = &dev.frames[self.frame_index];

        // ---- acquire section: the honest CPU throttle point ------------
        const acquire_start = monotonicNowNs();
        self.waitFrame(frame) catch |e| return self.mapDeviceLost(e);
        if (self.faultFires(.acquire)) return self.mapDeviceLost(error.DeviceLost);
        // The waitable object is the flip-model acquire: it gates how many
        // frames may be queued and is where Present's pacing lands on the CPU.
        const waitable = dev.waitable orelse return error.SwapchainWaitFailed;
        if (WaitForSingleObject(waitable, wait_infinite) != wait_object_0)
            return error.SwapchainWaitFailed;
        const image_index: u32 = dev.swapchain3.?.*.lpVtbl.*.GetCurrentBackBufferIndex.?(dev.swapchain3.?);
        self.last_acquire_wait_ns = monotonicNowNs() - acquire_start;

        // The selected slot's fence protects both graphics and compute use.
        try self.copyBatch(frame, batch);
        self.last_submit_end_ns = 0;
        const submit_start = monotonicNowNs();
        self.recordAndSubmit(frame, scene, batch, clear, image_index) catch |e|
            return self.mapDeviceLost(e);
        self.last_submit_ns = self.last_submit_end_ns - submit_start;

        // ---- present ----------------------------------------------------
        var present_flags: c.UINT = 0;
        const sync_interval: c.UINT = if (dev.allow_tearing) blk: {
            // Tearing + interval 0 ≈ Vulkan MAILBOX latency; the waitable
            // object with MaximumFrameLatency 1 still paces the CPU.
            present_flags |= c.DXGI_PRESENT_ALLOW_TEARING;
            break :blk 0;
        } else 1;
        const pres = if (self.faultFires(.present))
            device_lost_hresult
        else
            dev.swapchain.?.*.lpVtbl.*.Present.?(dev.swapchain.?, sync_interval, present_flags);
        if (pres == DXGI_ERROR_INVALID_CALL_VALUE) {
            // Flip-model resize races surface as INVALID_CALL; rebuild next
            // frame (the draw-start extent check catches it regardless).
            self.swapchain_dirty = true;
        } else if (pres < 0) {
            return mapHrError(pres);
        } else {
            // A queued present gets a DXGI-owned count + the submit
            // timestamp; GetFrameStatistics later names that count with the
            // QPC instant the frame reached the display (pollPresentStats).
            self.stampPresent();
        }

        self.last_backbuffer_index = image_index;
        self.has_presented_image = true;
        self.frames_presented += 1;
        self.pollPresentStats();
        self.frame_index = (self.frame_index + 1) % frames_in_flight;
    }
    /// Records (GetLastPresentCount, submit_end_ns) for the present that just
    /// queued. GetLastPresentCount is DXGI's own counter, so it stays correct
    /// across discards and mode changes that would desync a private counter.
    fn stampPresent(self: *Renderer) void {
        const swap = self.dev.swapchain orelse return;
        var count: c.UINT = 0;
        if (swap.*.lpVtbl.*.GetLastPresentCount.?(swap, &count) < 0 or count == 0) return;
        if (self.present_stamp_len == @as(u8, self.present_stamps.len)) {
            _ = self.popPresentStamp();
            self.present_sync_misses += 1;
        }
        self.present_stamps[(@as(usize, self.present_stamp_head) + @as(usize, self.present_stamp_len)) % self.present_stamps.len] =
            .{ .count = count, .submit_end_ns = self.last_submit_end_ns };
        self.present_stamp_len += 1;
    }
    fn popPresentStamp(self: *Renderer) ?PresentStamp {
        if (self.present_stamp_len == 0) return null;
        const stamp = self.present_stamps[self.present_stamp_head];
        self.present_stamp_head = @intCast((@as(usize, self.present_stamp_head) + 1) % self.present_stamps.len);
        self.present_stamp_len -= 1;
        return stamp;
    }

    fn pollPresentStats(self: *Renderer) void {
        if (self.qpc_frequency == 0) return;

        // Media-composition statistics live on the optional dxgi1_3
        // IDXGISwapChainMedia interface. Plain GetFrameStatistics is the
        // fallback for runtimes that do not expose the media interface.
        var present_count: c.UINT = 0;
        var sync_qpc: i64 = 0;
        if (self.dev.media_swapchain) |media| {
            var media_stats: c.DXGI_FRAME_STATISTICS_MEDIA = .{};
            const media_hr = media.*.lpVtbl.*.GetFrameStatisticsMedia.?(
                media,
                &media_stats,
            );
            if (media_hr >= 0 and media_stats.PresentCount != 0 and
                media_stats.SyncQPCTime.QuadPart > 0)
            {
                present_count = media_stats.PresentCount;
                sync_qpc = media_stats.SyncQPCTime.QuadPart;
            }
        }
        if (present_count == 0 or sync_qpc <= 0) {
            const swap = self.dev.swapchain orelse return;
            var frame_stats: c.DXGI_FRAME_STATISTICS = .{};
            const frame_hr = swap.*.lpVtbl.*.GetFrameStatistics.?(swap, &frame_stats);
            if (frame_hr < 0 or frame_stats.PresentCount == 0 or
                frame_stats.SyncQPCTime.QuadPart <= 0)
                return;
            present_count = frame_stats.PresentCount;
            sync_qpc = frame_stats.SyncQPCTime.QuadPart;
        }

        const sync_ns = qpcTicksToNs(sync_qpc, self.qpc_frequency);
        var matched_ns: u64 = 0;
        var matched = false;
        while (self.present_stamp_len > 0) {
            const stamp = self.present_stamps[self.present_stamp_head];
            if (stamp.count > present_count) break;
            if (stamp.count == present_count and !matched) {
                matched_ns = sync_ns -| stamp.submit_end_ns;
                matched = true;
            } else if (stamp.count != present_count) {
                self.present_sync_misses += 1;
            }
            _ = self.popPresentStamp();
        }
        if (matched and matched_ns <= photon_sync_max_ns) {
            self.present_sync_ns = matched_ns;
            self.present_sync_samples += 1;
        } else if (matched) {
            self.present_sync_misses += 1;
        }
    }

    // ------------------------------------------------------------------ //
    // Internals
    // ------------------------------------------------------------------ //

    /// One injected failure is indistinguishable from the driver's: the
    /// fabricated HRESULT replaces the call's return value, and every
    /// mapping, propagation and recovery step below is the shared one.
    inline fn faultFires(self: *Renderer, comptime site: FaultSite) bool {
        if (!self.fault.fire(site, self.frames_presented)) return false;
        std.debug.print(
            "nitro/d3d12: fault injection — synthetic DXGI_ERROR_DEVICE_REMOVED at {s} on frame {d}\n",
            .{ @tagName(site), self.frames_presented },
        );
        return true;
    }

    /// Full device-loss recovery (risk #5): destroy everything device-scoped,
    /// re-init from the surviving factory + adapter. Returns error.DeviceLost
    /// so the caller knows the frame was dropped.
    fn recoverFromDeviceLoss(self: *Renderer) !void {
        self.recovering = true;
        defer self.recovering = false;
        self.deinitDevice();
        try self.initDevice();
    }

    fn mapDeviceLost(self: *Renderer, err: anyerror) anyerror {
        if (err == error.DeviceLost) {
            if (self.dev.device) |device| {
                const reason = device.*.lpVtbl.*.GetDeviceRemovedReason.?(device);
                std.debug.print(
                    "nitro/d3d12: device removed — GetDeviceRemovedReason 0x{x}\n",
                    .{@as(u32, @bitCast(reason))},
                );
            }
            self.recoverFromDeviceLoss() catch |re| return re;
            self.device_lost_recoveries += 1;
            std.debug.print(
                "nitro/d3d12: device lost — device-scoped state recreated (recovery #{d})\n",
                .{self.device_lost_recoveries},
            );
            return error.DeviceLost;
        }
        return err;
    }

    fn waitFrame(self: *Renderer, frame: *Frame) !void {
        const dev = &self.dev;
        if (self.faultFires(.fence)) return error.DeviceLost;
        try self.waitFenceValue(frame.fence.?, frame.fence_value);
        // Fence-completed timestamp/occlusion evidence — mirror of
        // vulkan.zig's vkGetQueryPoolResults after the fence wait.
        if (frame.submitted and dev.timestamp_period_ns > 0 and frame.ts_heap != null) {
            const mapped = frame.readback.?.mapped.?;
            const t0 = readU64(mapped, 0);
            const t1 = readU64(mapped, 8);
            const t2 = readU64(mapped, 16);
            const t3 = readU64(mapped, 24);
            const period = dev.timestamp_period_ns;
            self.gpu_compute_ns += @intFromFloat(@as(f64, @floatFromInt(t1 -| t0)) * period);
            self.gpu_graphics_ns += @intFromFloat(@as(f64, @floatFromInt(t3 -| t2)) * period);
            const overlap = @min(t1, self.previous_graphics[1]) -| @max(t0, self.previous_graphics[0]);
            self.gpu_overlap_ns += @intFromFloat(@as(f64, @floatFromInt(overlap)) * period);
            if (overlap != 0) self.gpu_overlap_frames += 1;
            self.previous_graphics = .{ t2, t3 };
            self.gpu_samples += 1;
        }
        if (frame.submitted and frame.occl_heap != null) {
            const mapped = frame.readback.?.mapped.?;
            const passed = readU64(mapped, 32);
            self.depth_samples_passed += passed;
            self.depth_query_frames += 1;
        }
        frame.submitted = false;
    }

    fn copyBatch(self: *Renderer, frame: *Frame, batch: batcher.Batch) !void {
        _ = self;
        const vbytes = std.mem.sliceAsBytes(batch.vertices);
        const ibytes = std.mem.sliceAsBytes(batch.indices);
        if (vbytes.len > frame_vertex_bytes or ibytes.len > frame_index_bytes)
            return error.BatchTooLarge;
        // Persistent mapping: one @memcpy per buffer, zero allocation.
        const v = frame.vertices orelse return error.FrameBuffersMissing;
        @memcpy(v.mapped.?[0..vbytes.len], vbytes);
        const ix = frame.indices orelse return error.FrameBuffersMissing;
        @memcpy(ix.mapped.?[0..ibytes.len], ibytes);
        frame.image_copy_bytes = 0;
        if (batch.image) |image| {
            if (frame.image_id == null or frame.image_id.? != image.id) {
                const target = frame.pixels_staging.?.mapped.?;
                const bytes = std.mem.sliceAsBytes(image.pixels);
                if (bytes.len + 8 > batcher.image_capacity_bytes) return error.BatchTooLarge;
                const dimensions = [2]u32{ image.width, image.height };
                @memcpy(target[0..8], std.mem.asBytes(&dimensions));
                @memcpy(target[8..][0..bytes.len], bytes);
                frame.image_copy_bytes = bytes.len + 8;
                frame.image_id = image.id;
            }
        }
        const jobs = std.mem.sliceAsBytes(batch.glyphs);
        const dst = frame.jobs_staging orelse return error.FrameBuffersMissing;
        if (jobs.len > frame_job_capacity * @sizeOf(batcher.GlyphJob)) return error.BatchTooLarge;
        @memcpy(dst.mapped.?[0..jobs.len], jobs);
    }
    // ------------------------------------------------------------------ //
    // Device lifetime (built by initDevice, destroyed by deinitDevice —
    // the device-loss path reuses both)
    // ------------------------------------------------------------------ //

    /// First hardware adapter (EnumAdapters1 order is the OS display order;
    /// the primary GPU comes first). Software adapters are skipped — NITRO_
    /// D3D12_WARP selects the software adapter explicitly instead.
    fn pickAdapter(self: *Renderer) !*c.IDXGIAdapter1 {
        const factory = self.factory orelse return error.NoD3D12Device;
        var i: u32 = 0;
        while (true) : (i += 1) {
            var adapter: ?*c.IDXGIAdapter1 = null;
            const hr = factory.*.lpVtbl.*.EnumAdapters1.?(factory, i, @ptrCast(&adapter));
            if (hr == DXGI_ERROR_NOT_FOUND) break;
            try checkHr(hr);
            var desc: c.DXGI_ADAPTER_DESC1 = undefined;
            try checkHr(adapter.?.*.lpVtbl.*.GetDesc1.?(adapter.?, &desc));
            const software = (desc.Flags & @as(c.UINT, @intCast(c.DXGI_ADAPTER_FLAG_SOFTWARE))) != 0;
            if (!software) return adapter.?;
            release(adapter);
        }
        return error.NoD3D12Device;
    }

    /// The output owning the window's monitor reports ST.2084 (PQ) when HDR
    /// is active on Windows. This is the D3D12 analogue of the Vulkan
    /// backend's colorspace-extension gate: an HDR request on an SDR display
    /// must fail loudly, and `auto` must degrade honestly.
    fn displayHdrCapable(self: *const Renderer) bool {
        const adapter = self.adapter orelse return false;
        const hwnd = self.hwnd orelse return false;
        const monitor = MonitorFromWindow(hwnd, monitor_default_to_nearest) orelse return false;
        var i: u32 = 0;
        while (true) : (i += 1) {
            var out: ?*c.IDXGIOutput = null;
            const hr = adapter.*.lpVtbl.*.EnumOutputs.?(adapter, i, @ptrCast(&out));
            if (hr == DXGI_ERROR_NOT_FOUND or hr < 0) break;
            defer release(out);
            var out6: ?*c.IDXGIOutput6 = null;
            queryInterface(&IID_IDXGIOutput6, @ptrCast(out.?), @ptrCast(&out6)) catch continue;
            defer release(out6);
            var desc: c.DXGI_OUTPUT_DESC1 = undefined;
            if (out6.?.*.lpVtbl.*.GetDesc1.?(out6.?, &desc) < 0) continue;
            if (@intFromPtr(desc.Monitor) == @intFromPtr(monitor) and
                desc.ColorSpace == c.DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020)
                return true;
        }
        return false;
    }

    fn createCommandAllocator(device: *c.ID3D12Device, list_type: c.D3D12_COMMAND_LIST_TYPE) !*c.ID3D12CommandAllocator {
        var alloc: ?*c.ID3D12CommandAllocator = null;
        try checkHr(device.*.lpVtbl.*.CreateCommandAllocator.?(device, list_type, &IID_ID3D12CommandAllocator, @ptrCast(&alloc)));
        return alloc.?;
    }

    fn createCommandList(
        device: *c.ID3D12Device,
        list_type: c.D3D12_COMMAND_LIST_TYPE,
        alloc: *c.ID3D12CommandAllocator,
    ) !*c.ID3D12GraphicsCommandList {
        var list: ?*c.ID3D12GraphicsCommandList = null;
        try checkHr(device.*.lpVtbl.*.CreateCommandList.?(
            device,
            0,
            list_type,
            alloc,
            null,
            &IID_ID3D12GraphicsCommandList,
            @ptrCast(&list),
        ));
        // A freshly created list is in recording state; closing it makes the
        // first Reset legal.
        _ = list.?.*.lpVtbl.*.Close.?(list.?);
        return list.?;
    }

    fn createQueryHeap(device: *c.ID3D12Device, heap_type: c.D3D12_QUERY_HEAP_TYPE, count: u32) !*c.ID3D12QueryHeap {
        var desc = std.mem.zeroes(c.D3D12_QUERY_HEAP_DESC);
        desc.Type = heap_type;
        desc.Count = count;
        desc.NodeMask = 0;
        var heap: ?*c.ID3D12QueryHeap = null;
        try checkHr(device.*.lpVtbl.*.CreateQueryHeap.?(device, &desc, &IID_ID3D12QueryHeap, @ptrCast(&heap)));
        return heap.?;
    }

    fn createDescriptorHeap(device: *c.ID3D12Device, heap_type: c.D3D12_DESCRIPTOR_HEAP_TYPE, count: u32) !*c.ID3D12DescriptorHeap {
        var desc = std.mem.zeroes(c.D3D12_DESCRIPTOR_HEAP_DESC);
        desc.Type = heap_type;
        desc.NumDescriptors = count;
        desc.Flags = c.D3D12_DESCRIPTOR_HEAP_FLAG_NONE;
        desc.NodeMask = 0;
        var heap: ?*c.ID3D12DescriptorHeap = null;
        try checkHr(device.*.lpVtbl.*.CreateDescriptorHeap.?(device, &desc, &IID_ID3D12DescriptorHeap, @ptrCast(&heap)));
        return heap.?;
    }

    fn cpuHeapStart(heap: *c.ID3D12DescriptorHeap) c.D3D12_CPU_DESCRIPTOR_HANDLE {
        var handle: c.D3D12_CPU_DESCRIPTOR_HANDLE = undefined;
        _ = heap.*.lpVtbl.*.GetCPUDescriptorHandleForHeapStart.?(heap, &handle);
        return handle;
    }

    fn createDepthTexture(device: *c.ID3D12Device, width: u32, height: u32, format: c.DXGI_FORMAT) !*c.ID3D12Resource {
        var desc = std.mem.zeroes(c.D3D12_RESOURCE_DESC);
        desc.Dimension = c.D3D12_RESOURCE_DIMENSION_TEXTURE2D;
        desc.Alignment = 0;
        desc.Width = width;
        desc.Height = height;
        desc.DepthOrArraySize = 1;
        desc.MipLevels = 1;
        desc.Format = format;
        desc.SampleDesc = .{ .Count = 1, .Quality = 0 };
        desc.Layout = c.D3D12_TEXTURE_LAYOUT_UNKNOWN;
        desc.Flags = c.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL | c.D3D12_RESOURCE_FLAG_DENY_SHADER_RESOURCE;
        var heap_props = std.mem.zeroes(c.D3D12_HEAP_PROPERTIES);
        heap_props.Type = c.D3D12_HEAP_TYPE_DEFAULT;
        heap_props.CreationNodeMask = 1;
        heap_props.VisibleNodeMask = 1;
        var res: ?*c.ID3D12Resource = null;
        try checkHr(device.*.lpVtbl.*.CreateCommittedResource.?(
            device,
            &heap_props,
            c.D3D12_HEAP_FLAG_NONE,
            &desc,
            c.D3D12_RESOURCE_STATE_DEPTH_WRITE,
            null,
            &IID_ID3D12Resource,
            @ptrCast(&res),
        ));
        return res.?;
    }

    fn createSrvHeap(device: *c.ID3D12Device, count: u32) !*c.ID3D12DescriptorHeap {
        var desc = std.mem.zeroes(c.D3D12_DESCRIPTOR_HEAP_DESC);
        desc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
        desc.NumDescriptors = count;
        desc.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE;
        desc.NodeMask = 0;
        var heap: ?*c.ID3D12DescriptorHeap = null;
        try checkHr(device.*.lpVtbl.*.CreateDescriptorHeap.?(device, &desc, &IID_ID3D12DescriptorHeap, @ptrCast(&heap)));
        return heap.?;
    }

    fn gpuHeapStart(heap: *c.ID3D12DescriptorHeap) c.D3D12_GPU_DESCRIPTOR_HANDLE {
        var handle: c.D3D12_GPU_DESCRIPTOR_HANDLE = undefined;
        _ = heap.*.lpVtbl.*.GetGPUDescriptorHandleForHeapStart.?(heap, &handle);
        return handle;
    }

    /// Raw (ByteAddressBuffer) SRV when `stride` is 0, structured SRV
    /// otherwise (the mesh vertex table's `StructuredBuffer<MeshVertex>`
    /// needs its 20-byte stride; everything else is byte-addressed).
    fn createBufferSrv(
        device: *c.ID3D12Device,
        buffer: GpuBuffer,
        dst: c.D3D12_CPU_DESCRIPTOR_HANDLE,
        stride: u32,
    ) void {
        var desc = std.mem.zeroes(c.D3D12_SHADER_RESOURCE_VIEW_DESC);
        var view = std.mem.zeroes(c.D3D12_BUFFER_SRV);
        if (stride == 0) {
            desc.Format = DXGI_FORMAT_R32_TYPELESS;
            view.NumElements = @intCast(buffer.size / 4);
            view.Flags = D3D12_BUFFER_SRV_FLAG_RAW;
        } else {
            desc.Format = c.DXGI_FORMAT_UNKNOWN;
            view.StructureByteStride = stride;
            view.NumElements = @intCast(buffer.size / stride);
        }
        desc.ViewDimension = D3D12_SRV_DIMENSION_BUFFER;
        desc.Shader4ComponentMapping = D3D12_SHADER_4_COMPONENT_MAPPING_DEFAULT;
        desc.unnamed_0 = .{ .Buffer = view };
        device.*.lpVtbl.*.CreateShaderResourceView.?(device, buffer.res, &desc, dst);
    }
    /// Raw (RWByteAddressBuffer) UAV for the compute prepass output.
    fn createBufferUav(
        device: *c.ID3D12Device,
        buffer: GpuBuffer,
        dst: c.D3D12_CPU_DESCRIPTOR_HANDLE,
    ) void {
        var desc = std.mem.zeroes(c.D3D12_UNORDERED_ACCESS_VIEW_DESC);
        desc.Format = DXGI_FORMAT_R32_TYPELESS;
        desc.ViewDimension = D3D12_UAV_DIMENSION_BUFFER;
        desc.unnamed_0 = .{ .Buffer = .{
            .NumElements = @intCast(buffer.size / 4),
            .Flags = D3D12_BUFFER_UAV_FLAG_RAW,
        } };
        device.*.lpVtbl.*.CreateUnorderedAccessView.?(device, buffer.res, null, &desc, dst);
    }

    /// Root signature from an in-process versioned 1.2 descriptor:
    /// optional b0 root constants, then one 1-descriptor table per SRV/UAV
    /// register — the exact shape the committed HLSL declares
    /// (D3D12-NOTES.md §2), serialized here because the .cso-embedded RTS0
    /// payloads cannot pass CreateRootSignature (needs a full DXBC
    /// container) and root descriptors are rejected outright.
    const SignatureShape = struct {
        /// Root constants at b0; 0 = none.
        num32BitValues: u32 = 0,
        /// SRV table bases, in parameter order (t0 first).
        srv_registers: []const u32 = &.{},
        /// UAV table bases, in parameter order (u0 first).
        uav_registers: []const u32 = &.{},
        /// Graphics signatures only: input-layout pipelines need the
        /// IA flag; everything the shaders do not declare is denied.
        graphics: bool = false,
    };

    fn createRootSignature(device: *c.ID3D12Device, shape: SignatureShape) !*c.ID3D12RootSignature {
        var params: [8]rs.D3D12_ROOT_PARAMETER1 = undefined;
        var ranges: [8]rs.D3D12_DESCRIPTOR_RANGE1 = undefined;
        var n: usize = 0;
        if (shape.num32BitValues != 0) {
            params[n] = .{
                .ParameterType = rs.PARAM_32BIT_CONSTANTS,
                .unnamed_0 = .{ .Constants = .{
                    .ShaderRegister = 0,
                    .RegisterSpace = 0,
                    .Num32BitValues = shape.num32BitValues,
                } },
                .ShaderVisibility = rs.VISIBILITY_ALL,
            };
            n += 1;
        }
        for (shape.srv_registers) |register| {
            ranges[n] = .{
                .RangeType = rs.RANGE_SRV,
                .NumDescriptors = 1,
                .BaseShaderRegister = register,
                .RegisterSpace = 0,
                .Flags = rs.RANGE_DESCRIPTORS_VOLATILE,
                .OffsetInDescriptorsFromTableStart = rs.RANGE_OFFSET_APPEND,
            };
            params[n] = .{
                .ParameterType = rs.PARAM_DESCRIPTOR_TABLE,
                .unnamed_0 = .{ .DescriptorTable = .{
                    .NumDescriptorRanges = 1,
                    .pDescriptorRanges = &ranges[n],
                } },
                .ShaderVisibility = rs.VISIBILITY_ALL,
            };
            n += 1;
        }
        for (shape.uav_registers) |register| {
            ranges[n] = .{
                .RangeType = rs.RANGE_UAV,
                .NumDescriptors = 1,
                .BaseShaderRegister = register,
                .RegisterSpace = 0,
                .Flags = rs.RANGE_DESCRIPTORS_VOLATILE,
                .OffsetInDescriptorsFromTableStart = rs.RANGE_OFFSET_APPEND,
            };
            params[n] = .{
                .ParameterType = rs.PARAM_DESCRIPTOR_TABLE,
                .unnamed_0 = .{ .DescriptorTable = .{
                    .NumDescriptorRanges = 1,
                    .pDescriptorRanges = &ranges[n],
                } },
                .ShaderVisibility = rs.VISIBILITY_ALL,
            };
            n += 1;
        }
        const flags: u32 = if (shape.graphics)
            rs.FLAG_ALLOW_INPUT_ASSEMBLER |
                rs.FLAG_DENY_HULL | rs.FLAG_DENY_DOMAIN | rs.FLAG_DENY_GEOMETRY |
                rs.FLAG_DENY_AMPLIFICATION | rs.FLAG_DENY_MESH
        else
            0;
        var desc = rs.D3D12_VERSIONED_ROOT_SIGNATURE_DESC{
            .Version = rs.VERSION_1_2,
            .unnamed_0 = .{ .Desc_1_2 = .{
                .NumParameters = @intCast(n),
                .pParameters = &params,
                .NumStaticSamplers = 0,
                .pStaticSamplers = null,
                .Flags = flags,
            } },
        };
        var blob: ?*rs.ID3DBlob = null;
        var error_blob: ?*rs.ID3DBlob = null;
        try checkHr(D3D12SerializeVersionedRootSignature(&desc, &blob, &error_blob));
        defer {
            if (blob) |b| _ = b.*.lpVtbl.*.Release.?(b);
        }
        if (error_blob) |e| _ = e.*.lpVtbl.*.Release.?(e);
        const bytes: [*]const u8 = @ptrCast(blob.?.*.lpVtbl.*.GetBufferPointer.?(blob.?).?);
        const size = blob.?.*.lpVtbl.*.GetBufferSize.?(blob.?);
        var signature: ?*c.ID3D12RootSignature = null;
        try checkHr(device.*.lpVtbl.*.CreateRootSignature.?(
            device,
            0,
            bytes,
            size,
            &IID_ID3D12RootSignature,
            @ptrCast(&signature),
        ));
        return signature.?;
    }

    /// Depth formats in preference order. D32_FLOAT first: reverse-Z buys its
    /// precision from a float exponent. (Mirror of vulkan.zig.)
    fn pickDepthFormat(self: *const Renderer) !c.DXGI_FORMAT {
        const device = self.dev.device.?;
        const candidates = [_]c.DXGI_FORMAT{
            c.DXGI_FORMAT_D32_FLOAT,
            c.DXGI_FORMAT_D24_UNORM_S8_UINT,
            c.DXGI_FORMAT_D16_UNORM,
        };
        for (candidates) |format| {
            var support = std.mem.zeroes(c.D3D12_FEATURE_DATA_FORMAT_SUPPORT);
            support.Format = format;
            const hr = device.*.lpVtbl.*.CheckFeatureSupport.?(
                device,
                c.D3D12_FEATURE_FORMAT_SUPPORT,
                &support,
                @sizeOf(c.D3D12_FEATURE_DATA_FORMAT_SUPPORT),
            );
            if (hr >= 0 and (support.Support1 & c.D3D12_FORMAT_SUPPORT1_DEPTH_STENCIL) != 0)
                return format;
        }
        return error.NoDepthFormat;
    }

    fn initDevice(self: *Renderer) !void {
        self.last_submit_end_ns = 0;
        // Timestamp domains are device-scoped. Never compare the first
        // post-recovery compute interval with graphics ticks from the device
        // that was just lost. (Mirror of vulkan.zig.)
        self.previous_graphics = .{ 0, 0 };
        // A rebuilt swapchain restarts PresentCount at 1: stamps from the
        // dead swapchain can never be matched again.
        self.present_stamp_head = 0;
        self.present_stamp_len = 0;
        self.dev = .{};
        errdefer self.deinitDevice();
        const dev = &self.dev;

        const adapter = self.adapter orelse return error.NoD3D12Device;
        var device: ?*c.ID3D12Device = null;
        const dev_hr = D3D12CreateDevice(
            @ptrCast(adapter),
            c.D3D_FEATURE_LEVEL_11_0,
            &IID_ID3D12Device,
            @ptrCast(&device),
        );
        try checkHr(dev_hr);

        dev.device = device;
        const d = device.?;
        // SM 6.3 (the committed DXIL's profile) is a hard requirement.
        var sm: c.D3D12_FEATURE_DATA_SHADER_MODEL = .{ .HighestShaderModel = c.D3D_SHADER_MODEL_6_3 };
        try checkHr(d.*.lpVtbl.*.CheckFeatureSupport.?(
            d,
            c.D3D12_FEATURE_SHADER_MODEL,
            &sm,
            @sizeOf(c.D3D12_FEATURE_DATA_SHADER_MODEL),
        ));
        if (sm.HighestShaderModel < c.D3D_SHADER_MODEL_6_3) {
            std.debug.print("nitro/d3d12: device rejected — shader model below 6.3\n", .{});
            return error.ShaderModelUnsupported;
        }

        // -- queues: direct graphics + independent compute prepass ---------
        var qdesc = std.mem.zeroes(c.D3D12_COMMAND_QUEUE_DESC);
        qdesc.Type = c.D3D12_COMMAND_LIST_TYPE_DIRECT;
        var gq: ?*c.ID3D12CommandQueue = null;
        try checkHr(d.*.lpVtbl.*.CreateCommandQueue.?(d, &qdesc, &IID_ID3D12CommandQueue, @ptrCast(&gq)));
        dev.graphics_queue = gq;
        qdesc.Type = c.D3D12_COMMAND_LIST_TYPE_COMPUTE;
        var cq: ?*c.ID3D12CommandQueue = null;
        const cq_hr = d.*.lpVtbl.*.CreateCommandQueue.?(d, &qdesc, &IID_ID3D12CommandQueue, @ptrCast(&cq));
        if (cq_hr >= 0) {
            dev.compute_queue = cq;
            dev.compute_independent = true;
            dev.compute_list_type = c.D3D12_COMMAND_LIST_TYPE_COMPUTE;
        } else {
            // Single-queue hardware remains correct but cannot promise
            // overlap — and is never reported as concurrency.
            qdesc.Type = c.D3D12_COMMAND_LIST_TYPE_DIRECT;
            var fallback: ?*c.ID3D12CommandQueue = null;
            try checkHr(d.*.lpVtbl.*.CreateCommandQueue.?(d, &qdesc, &IID_ID3D12CommandQueue, @ptrCast(&fallback)));
            dev.compute_queue = fallback;
            dev.compute_independent = false;
            dev.compute_list_type = c.D3D12_COMMAND_LIST_TYPE_DIRECT;
            std.debug.print("nitro/d3d12: COMPUTE queue unavailable — prepass shares the direct queue (no overlap)\n", .{});
        }

        // -- timestamp frequency -------------------------------------------
        var freq: u64 = 0;
        const freq_hr = gq.?.*.lpVtbl.*.GetTimestampFrequency.?(gq.?, &freq);
        dev.timestamp_period_ns = if (freq_hr >= 0 and freq > 0)
            std.time.ns_per_s / @as(f64, @floatFromInt(freq))
        else
            0;
        // QPC frequency for GetFrameStatistics SyncQPCTime conversion —
        // one read per device lifetime, shared by every later frame. The Rtl
        // call returns an NTSTATUS where 0 is success and writes the output
        // regardless (the same convention types.monotonicNowNs relies on),
        // so only the value is checked.
        var qf: std.os.windows.LARGE_INTEGER = undefined;
        _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&qf);
        if (qf > 0) self.qpc_frequency = @intCast(qf);

        dev.event = CreateEventW(null, 0, 0, null);
        if (dev.event == null) return error.EventCreationFailed;
        try checkHr(d.*.lpVtbl.*.CreateFence.?(
            d,
            0,
            c.D3D12_FENCE_FLAG_NONE,
            &IID_ID3D12Fence,
            @ptrCast(&dev.idle_fence),
        ));

        // -- shader-visible descriptor heap ---------------------------------
        // Every buffer view the shaders reach lives here; SRVs/UAVs are
        // created at fixed slots the moment their buffer exists. The heap is
        // device-scoped and rebuilt (with its contents) on device loss.
        dev.srv_heap = try createSrvHeap(d, desc_heap_capacity);
        dev.srv_handle_size = d.*.lpVtbl.*.GetDescriptorHandleIncrementSize.?(
            d,
            D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV,
        );
        dev.srv_heap_start = cpuHeapStart(dev.srv_heap.?);
        dev.srv_gpu_start = gpuHeapStart(dev.srv_heap.?);

        // -- per-frame-in-flight resources ---------------------------------
        for (&dev.frames, 0..) |*frame, slot| {
            frame.graphics_alloc = try createCommandAllocator(d, c.D3D12_COMMAND_LIST_TYPE_DIRECT);
            frame.compute_alloc = try createCommandAllocator(d, dev.compute_list_type);
            frame.graphics_list = try createCommandList(d, c.D3D12_COMMAND_LIST_TYPE_DIRECT, frame.graphics_alloc.?);
            frame.compute_list = try createCommandList(d, dev.compute_list_type, frame.compute_alloc.?);
            frame.vertices = try GpuBuffer.create(d, frame_vertex_bytes, .upload, c.D3D12_RESOURCE_FLAG_NONE);
            frame.indices = try GpuBuffer.create(d, frame_index_bytes, .upload, c.D3D12_RESOURCE_FLAG_NONE);
            // The job table is a raw SRV, so it needs ALLOW_UNORDERED_ACCESS
            // (DEFAULT heap); the CPU copies each batch into the persistent
            // staging buffer and the compute list CopyBufferRegion's it in.
            frame.pixels_staging = try GpuBuffer.create(d, batcher.image_capacity_bytes, .upload, c.D3D12_RESOURCE_FLAG_NONE);
            frame.pixels = try GpuBuffer.create(d, batcher.image_capacity_bytes, .device, c.D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
            createBufferSrv(d, frame.pixels.?, Dev.srvCpuHandle(dev, desc_slot_pixels_base + @as(u32, @intCast(slot))), 0);
            frame.jobs_staging = try GpuBuffer.create(d, frame_job_capacity * @sizeOf(batcher.GlyphJob), .upload, c.D3D12_RESOURCE_FLAG_NONE);
            frame.jobs = try GpuBuffer.create(d, frame_job_capacity * @sizeOf(batcher.GlyphJob), .device, c.D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
            createBufferSrv(d, frame.jobs.?, Dev.srvCpuHandle(dev, desc_slot_jobs_base + @as(u32, @intCast(slot))), 0);
            // GPU-resident, written once per frame by the compute prepass.
            frame.curves = try GpuBuffer.create(d, batcher.max_frame_curves * 64, .device, c.D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
            createBufferSrv(d, frame.curves.?, Dev.srvCpuHandle(dev, desc_slot_curves_srv_base + @as(u32, @intCast(slot))), 0);
            createBufferUav(d, frame.curves.?, Dev.srvCpuHandle(dev, desc_slot_curves_uav_base + @as(u32, @intCast(slot))));
            try checkHr(d.*.lpVtbl.*.CreateFence.?(
                d,
                0,
                c.D3D12_FENCE_FLAG_NONE,
                &IID_ID3D12Fence,
                @ptrCast(&frame.fence),
            ));
            try checkHr(d.*.lpVtbl.*.CreateFence.?(
                d,
                0,
                c.D3D12_FENCE_FLAG_NONE,
                &IID_ID3D12Fence,
                @ptrCast(&frame.compute_fence),
            ));
            frame.readback = try GpuBuffer.create(d, 64, .readback, c.D3D12_RESOURCE_FLAG_NONE);
            frame.ts_heap = try createQueryHeap(d, c.D3D12_QUERY_HEAP_TYPE_TIMESTAMP, 4);
            if (self.options.depth)
                frame.occl_heap = try createQueryHeap(d, c.D3D12_QUERY_HEAP_TYPE_OCCLUSION, 1);
        }

        // One-shot capture path.
        dev.capture_alloc = try createCommandAllocator(d, c.D3D12_COMMAND_LIST_TYPE_DIRECT);
        dev.capture_list = try createCommandList(d, c.D3D12_COMMAND_LIST_TYPE_DIRECT, dev.capture_alloc.?);

        // D3D12_QUERY_TYPE_OCCLUSION counts passing samples — precise.
        self.occlusion_precise = self.options.depth;
        if (self.options.depth) dev.depth_format = try self.pickDepthFormat();

        // Root signatures are built in-process: same parameter shape the
        // committed HLSL declares (D3D12-NOTES.md §2 — registers unchanged),
        // but as 1-descriptor tables over the shared heap instead of root
        // descriptors, which CreateRootSignature rejects on this driver.
        dev.rs_2d = try createRootSignature(d, .{
            .num32BitValues = 14,
            .srv_registers = &.{ 0, 1, 2, 3 }, // outlines / prepared / jobs
            .graphics = true,
        });
        dev.rs_compute = try createRootSignature(d, .{
            .srv_registers = &.{ 0, 1 }, // outlines / jobs
            .uav_registers = &.{0}, // prepared
        });
        if (self.options.depth)
            dev.rs_mesh = try createRootSignature(d, .{
                .num32BitValues = 20,
                .srv_registers = &.{0}, // mesh vertex table
                .graphics = true,
            });

        // The real swapchain format must be committed before any pipeline is
        // created (mirror of vulkan.zig's ordering).
        try self.createSwapchain(true);
        try self.replacePipelines(dev.output.format, dev.output.encoding);
        dev.pso_compute = try self.createComputePipeline(d);
        std.debug.print(
            "nitro/d3d12: independent compute queue={any} timestamp_period={d:.1}ns depth_format=0x{x}\n",
            .{ dev.compute_independent, dev.timestamp_period_ns, @as(u32, @intCast(dev.depth_format)) },
        );
    }

    fn deinitDevice(self: *Renderer) void {
        const dev = &self.dev;
        if (dev.device == null) return;
        // Best-effort idle: skipped during recovery, because a removed device
        // may never signal.
        if (!self.recovering) self.waitDeviceIdle() catch {};

        self.destroySwapchainObjects();

        release(dev.pso_solid);
        release(dev.pso_text);
        release(dev.pso_image);
        release(dev.pso_mesh);
        release(dev.pso_compute);
        release(dev.rs_2d);
        release(dev.rs_mesh);
        release(dev.rs_compute);
        dev.pso_solid = null;
        dev.pso_text = null;
        dev.pso_image = null;
        dev.pso_mesh = null;
        dev.pso_compute = null;
        dev.rs_2d = null;
        dev.rs_mesh = null;
        dev.rs_compute = null;

        release(dev.srv_heap);
        dev.srv_heap = null;
        dev.srv_heap_start = .{ .ptr = 0 };
        dev.srv_gpu_start = .{ .ptr = 0 };
        dev.srv_handle_size = 0;

        if (dev.outlines) |b| b.destroy();
        if (dev.mesh_vertices) |b| b.destroy();
        if (dev.mesh_indices) |b| b.destroy();
        dev.outlines = null;
        dev.mesh_vertices = null;
        dev.mesh_indices = null;
        dev.mesh_index_count = 0;

        for (&dev.frames) |*frame| {
            release(frame.graphics_alloc);
            release(frame.compute_alloc);
            release(frame.graphics_list);
            release(frame.compute_list);
            if (frame.vertices) |b| b.destroy();
            if (frame.indices) |b| b.destroy();
            if (frame.jobs_staging) |b| b.destroy();
            if (frame.jobs) |b| b.destroy();
            if (frame.pixels) |b| b.destroy();
            if (frame.pixels_staging) |b| b.destroy();
            if (frame.curves) |b| b.destroy();
            release(frame.fence);
            release(frame.compute_fence);
            release(frame.ts_heap);
            release(frame.occl_heap);
            frame.* = .{};
        }

        release(dev.capture_alloc);
        release(dev.capture_list);
        dev.capture_alloc = null;
        dev.capture_list = null;
        release(dev.idle_fence);
        dev.idle_fence = null;
        if (dev.event) |event| _ = CloseHandle(event);
        dev.event = null;
        release(dev.graphics_queue);
        release(dev.compute_queue);
        dev.graphics_queue = null;
        dev.compute_queue = null;
        dev.compute_independent = false;
        dev.compute_list_type = c.D3D12_COMMAND_LIST_TYPE_COMPUTE;
        dev.timestamp_period_ns = 0;

        release(dev.device);
        dev.device = null;
        dev.depth_format = 0;
        dev.hdr_metadata_set = false;
        dev.colorspace_ext = false;
        dev.allow_tearing = false;
    }

    // ------------------------------------------------------------------ //
    // Sync helpers
    // ------------------------------------------------------------------ //

    /// Waits (once, via the shared event) until the fence reaches `value`.
    fn waitFenceValue(self: *Renderer, fence: *c.ID3D12Fence, value: u64) !void {
        const dev = &self.dev;
        if (fence.*.lpVtbl.*.GetCompletedValue.?(fence) >= value) return;
        try checkHr(fence.*.lpVtbl.*.SetEventOnCompletion.?(fence, value, dev.event));
        _ = WaitForSingleObject(dev.event, wait_infinite);
    }

    /// Blocks until both queues drain. Guarded during recovery: a removed
    /// device may never signal, and the recovery path must not hang.
    fn waitDeviceIdle(self: *Renderer) !void {
        const dev = &self.dev;
        if (dev.device == null or self.recovering) return;
        dev.idle_value += 1;
        try checkHr(dev.graphics_queue.?.*.lpVtbl.*.Signal.?(dev.graphics_queue.?, dev.idle_fence.?, dev.idle_value));
        dev.idle_value += 1;
        try checkHr(dev.compute_queue.?.*.lpVtbl.*.Signal.?(dev.compute_queue.?, dev.idle_fence.?, dev.idle_value));
        try self.waitFenceValue(dev.idle_fence.?, dev.idle_value);
    }

    // ------------------------------------------------------------------ //
    // Pipelines
    // ------------------------------------------------------------------ //

    const PipelineSet = struct {
        solid: *c.ID3D12PipelineState,
        text: *c.ID3D12PipelineState,
        image: *c.ID3D12PipelineState,
        /// Null unless `Options.depth` built the 3D pass.
        mesh: ?*c.ID3D12PipelineState = null,
    };

    fn replacePipelines(self: *Renderer, format: c.DXGI_FORMAT, encoding: OutputEncoding) !void {
        const replacement = try self.createPipelines(format, encoding);
        self.installPipelines(replacement);
    }

    fn createPipelines(
        self: *Renderer,
        format: c.DXGI_FORMAT,
        encoding: OutputEncoding,
    ) !PipelineSet {
        const dev = &self.dev;
        const device = dev.device.?;
        if (format == c.DXGI_FORMAT_UNKNOWN) return error.PipelineFormatUndefined;
        // The fragment stages are specialized at compile time: the *_srgb
        // variants apply the sRGB OETF in-shader for the legacy UNORM
        // swapchain; passthrough relies on the display/attachment format.
        const solid = try self.createQuadPipeline(
            device,
            dev.rs_2d.?,
            quad_vs_cso,
            if (encoding == .srgb_encode) quad_solid_ps_srgb_cso else quad_solid_ps_cso,
            format,
        );
        errdefer release(solid);
        const text = try self.createQuadPipeline(
            device,
            dev.rs_2d.?,
            text_vs_cso,
            if (encoding == .srgb_encode) text_ps_srgb_cso else text_ps_cso,
            format,
        );
        errdefer release(text);
        const image = try self.createQuadPipeline(device, dev.rs_2d.?, quad_vs_cso, if (encoding == .srgb_encode) image_ps_srgb_cso else image_ps_cso, format);
        errdefer release(image);
        if (!self.options.depth) return .{ .solid = solid, .text = text, .image = image };
        const mesh = try self.createMeshPipeline(
            device,
            dev.rs_mesh.?,
            mesh_vs_cso,
            if (encoding == .srgb_encode) mesh_ps_srgb_cso else mesh_ps_cso,
            format,
            dev.depth_format,
        );
        return .{ .solid = solid, .text = text, .image = image, .mesh = mesh };
    }

    fn destroyPipelines(self: *Renderer, set: PipelineSet) void {
        _ = self;
        release(set.solid);
        release(set.text);
        release(set.image);
        release(set.mesh);
    }

    fn installPipelines(self: *Renderer, replacement: PipelineSet) void {
        const dev = &self.dev;
        const old_solid = dev.pso_solid;
        const old_text = dev.pso_text;
        const old_image = dev.pso_image;
        const old_mesh = dev.pso_mesh;
        dev.pso_solid = replacement.solid;
        dev.pso_text = replacement.text;
        dev.pso_image = replacement.image;
        dev.pso_mesh = replacement.mesh;
        release(old_solid);
        release(old_text);
        release(old_image);
        release(old_mesh);
    }

    fn createComputePipeline(self: *Renderer, device: *c.ID3D12Device) !*c.ID3D12PipelineState {
        var desc = std.mem.zeroes(c.D3D12_COMPUTE_PIPELINE_STATE_DESC);
        // Explicit table-based root signature; the .cso's embedded RTS0 is
        // no longer authoritative (see createRootSignature).
        desc.pRootSignature = self.dev.rs_compute.?;
        desc.CS = .{
            .pShaderBytecode = @ptrCast(glyph_cs_cso.ptr),
            .BytecodeLength = glyph_cs_cso.len,
        };
        var pso: ?*c.ID3D12PipelineState = null;
        try checkHr(device.*.lpVtbl.*.CreateComputePipelineState.?(device, &desc, &IID_ID3D12PipelineState, @ptrCast(&pso)));
        return pso.?;
    }

    /// The 2D quad pipelines (solid + text share one shape). Premultiplied-
    /// by-coverage alpha: SRC_ALPHA / ONE_MINUS_SRC_ALPHA on color and alpha;
    /// no depth attachment (decision #4); no culling. Frozen 20-byte Vertex
    /// input layout per D3D12-NOTES.md §1.
    fn createQuadPipeline(
        self: *Renderer,
        device: *c.ID3D12Device,
        root_signature: *c.ID3D12RootSignature,
        vs_cso: []const u8,
        ps_cso: []const u8,
        format: c.DXGI_FORMAT,
    ) !*c.ID3D12PipelineState {
        _ = self;
        var desc = std.mem.zeroes(c.D3D12_GRAPHICS_PIPELINE_STATE_DESC);
        desc.VS = .{ .pShaderBytecode = @ptrCast(vs_cso.ptr), .BytecodeLength = vs_cso.len };
        // The table-based signature built in createRootSignature replaces
        // the embedded-signature path (pRootSignature must be explicit).
        desc.pRootSignature = root_signature;
        desc.PS = .{ .pShaderBytecode = @ptrCast(ps_cso.ptr), .BytecodeLength = ps_cso.len };
        desc.BlendState.AlphaToCoverageEnable = 0;
        desc.BlendState.IndependentBlendEnable = 0;
        desc.BlendState.RenderTarget[0] = .{
            .BlendEnable = 1,
            .LogicOpEnable = 0,
            .SrcBlend = c.D3D12_BLEND_SRC_ALPHA,
            .DestBlend = c.D3D12_BLEND_INV_SRC_ALPHA,
            .BlendOp = c.D3D12_BLEND_OP_ADD,
            .SrcBlendAlpha = c.D3D12_BLEND_SRC_ALPHA,
            .DestBlendAlpha = c.D3D12_BLEND_INV_SRC_ALPHA,
            .BlendOpAlpha = c.D3D12_BLEND_OP_ADD,
            .LogicOp = c.D3D12_LOGIC_OP_NOOP,
            .RenderTargetWriteMask = 0xF,
        };
        desc.SampleMask = 0xFFFFFFFF;
        // y-down pixel coords + NDC flip in the root constants: winding is CW
        // on screen, cull nothing. (Mirror of vulkan.zig.)
        desc.RasterizerState = .{
            .FillMode = c.D3D12_FILL_MODE_SOLID,
            .CullMode = c.D3D12_CULL_MODE_NONE,
            .FrontCounterClockwise = 0,
            .DepthBias = 0,
            .DepthBiasClamp = 0,
            .SlopeScaledDepthBias = 0,
            .DepthClipEnable = 1,
            .MultisampleEnable = 0,
            .AntialiasedLineEnable = 0,
            .ForcedSampleCount = 0,
            .ConservativeRaster = c.D3D12_CONSERVATIVE_RASTERIZATION_MODE_OFF,
        };
        // No depth attachment in v1 (decision #4).
        desc.DepthStencilState = .{ .DepthEnable = 0, .StencilEnable = 0 };
        const input_layout = [_]c.D3D12_INPUT_ELEMENT_DESC{
            .{
                .SemanticName = "POSITION",
                .SemanticIndex = 0,
                .Format = c.DXGI_FORMAT_R32G32_FLOAT,
                .InputSlot = 0,
                .AlignedByteOffset = 0,
                .InputSlotClass = c.D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
                .InstanceDataStepRate = 0,
            },
            .{
                .SemanticName = "TEXCOORD",
                .SemanticIndex = 0,
                .Format = c.DXGI_FORMAT_R32G32_FLOAT,
                .InputSlot = 0,
                .AlignedByteOffset = 8,
                .InputSlotClass = c.D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
                .InstanceDataStepRate = 0,
            },
            .{
                .SemanticName = "COLOR",
                .SemanticIndex = 0,
                .Format = c.DXGI_FORMAT_R8G8B8A8_UNORM,
                .InputSlot = 0,
                .AlignedByteOffset = 16,
                .InputSlotClass = c.D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
                .InstanceDataStepRate = 0,
            },
        };
        desc.InputLayout = .{
            .pInputElementDescs = &input_layout,
            .NumElements = input_layout.len,
        };
        desc.IBStripCutValue = c.D3D12_INDEX_BUFFER_STRIP_CUT_VALUE_DISABLED;
        desc.PrimitiveTopologyType = c.D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
        desc.NumRenderTargets = 1;
        desc.RTVFormats[0] = format;
        desc.DSVFormat = c.DXGI_FORMAT_UNKNOWN;
        desc.SampleDesc = .{ .Count = 1, .Quality = 0 };
        var pso: ?*c.ID3D12PipelineState = null;
        try checkHr(device.*.lpVtbl.*.CreateGraphicsPipelineState.?(device, &desc, &IID_ID3D12PipelineState, @ptrCast(&pso)));
        return pso.?;
    }

    /// The depth-tested pass: no vertex input state at all (mesh_vs pulls
    /// vertices through root SRV t0 by SV_VertexID), reverse-Z depth test
    /// (GREATER against a 0-clear), back faces culled with the clockwise
    /// front-face convention that ui/mesh.zig's projection test pins down
    /// (D3D12's default CW front face). Opaque, so blending is off.
    fn createMeshPipeline(
        self: *Renderer,
        device: *c.ID3D12Device,
        root_signature: *c.ID3D12RootSignature,
        vs_cso: []const u8,
        ps_cso: []const u8,
        format: c.DXGI_FORMAT,
        depth_format: c.DXGI_FORMAT,
    ) !*c.ID3D12PipelineState {
        _ = self;
        var desc = std.mem.zeroes(c.D3D12_GRAPHICS_PIPELINE_STATE_DESC);
        desc.VS = .{ .pShaderBytecode = @ptrCast(vs_cso.ptr), .BytecodeLength = vs_cso.len };
        desc.pRootSignature = root_signature;
        desc.PS = .{ .pShaderBytecode = @ptrCast(ps_cso.ptr), .BytecodeLength = ps_cso.len };
        desc.BlendState.AlphaToCoverageEnable = 0;
        desc.BlendState.IndependentBlendEnable = 0;
        desc.BlendState.RenderTarget[0] = .{
            .BlendEnable = 0,
            .LogicOpEnable = 0,
            .SrcBlend = c.D3D12_BLEND_ONE,
            .DestBlend = c.D3D12_BLEND_ZERO,
            .BlendOp = c.D3D12_BLEND_OP_ADD,
            .SrcBlendAlpha = c.D3D12_BLEND_ONE,
            .DestBlendAlpha = c.D3D12_BLEND_ZERO,
            .BlendOpAlpha = c.D3D12_BLEND_OP_ADD,
            .LogicOp = c.D3D12_LOGIC_OP_NOOP,
            .RenderTargetWriteMask = 0xF,
        };
        desc.SampleMask = 0xFFFFFFFF;
        desc.RasterizerState = .{
            .FillMode = c.D3D12_FILL_MODE_SOLID,
            .CullMode = c.D3D12_CULL_MODE_BACK,
            .FrontCounterClockwise = 0,
            .DepthBias = 0,
            .DepthBiasClamp = 0,
            .SlopeScaledDepthBias = 0,
            .DepthClipEnable = 1,
            .MultisampleEnable = 0,
            .AntialiasedLineEnable = 0,
            .ForcedSampleCount = 0,
            .ConservativeRaster = c.D3D12_CONSERVATIVE_RASTERIZATION_MODE_OFF,
        };
        // Reverse-Z: nearer means GREATER, and the attachment is cleared to 0.
        desc.DepthStencilState = .{
            .DepthEnable = 1,
            .DepthWriteMask = c.D3D12_DEPTH_WRITE_MASK_ALL,
            .DepthFunc = c.D3D12_COMPARISON_FUNC_GREATER,
            .StencilEnable = 0,
        };
        // No vertex input state at all.
        desc.InputLayout = .{ .pInputElementDescs = null, .NumElements = 0 };
        desc.IBStripCutValue = c.D3D12_INDEX_BUFFER_STRIP_CUT_VALUE_DISABLED;
        desc.PrimitiveTopologyType = c.D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
        desc.NumRenderTargets = 1;
        desc.RTVFormats[0] = format;
        desc.DSVFormat = depth_format;
        desc.SampleDesc = .{ .Count = 1, .Quality = 0 };
        var pso: ?*c.ID3D12PipelineState = null;
        try checkHr(device.*.lpVtbl.*.CreateGraphicsPipelineState.?(device, &desc, &IID_ID3D12PipelineState, @ptrCast(&pso)));
        return pso.?;
    } // ------------------------------------------------------------------ //
    // Swapchain
    // ------------------------------------------------------------------ //

    fn windowPixelExtent(self: *const Renderer) [2]u32 {
        var w: c_int = 0;
        var h: c_int = 0;
        if (!sdl.SDL_GetWindowSizeInPixels(@ptrCast(@constCast(self.sdl_window)), &w, &h) or w <= 0 or h <= 0) {
            // Minimized window: keep a minimal swapchain alive.
            return .{ 1, 1 };
        }
        return .{ @intCast(w), @intCast(h) };
    }

    fn windowPixelExtentChanged(self: *const Renderer) bool {
        const extent = self.windowPixelExtent();
        return extent[0] != self.dev.extent_width or extent[1] != self.dev.extent_height;
    }

    fn recreateSwapchain(self: *Renderer) !void {
        try self.waitDeviceIdle();
        try self.createSwapchain(true);
    }

    /// Full swapchain (re)build: destroy the old objects, create the flip-
    /// model swapchain with a waitable object, negotiate the color space,
    /// build RTVs and depth attachments, and replace pipelines when the
    /// output changed. Mirrors vulkan.zig's createSwapchain/recreateSwapchain
    /// split. `allow_hdr` is false only inside the auto-fallback retry.
    fn createSwapchain(self: *Renderer, allow_hdr: bool) !void {
        const dev = &self.dev;
        const device = dev.device.?;

        const hwnd = self.hwnd.?;

        try self.waitDeviceIdle();
        const extent = self.windowPixelExtent();

        // Output negotiation (mirror of vulkan.zig's pickOutputFormat order):
        // HDR first when requested, SDR UNORM otherwise. `--hdr on` on a
        // surface that cannot present the HDR space is a hard error.
        var output: Output = undefined;
        if (allow_hdr and self.options.hdr != .off) {
            output = .{
                // scRGB float16: linear light stored directly, values above
                // 1.0 legal — the D3D12 twin of EXTENDED_SRGB_LINEAR.
                .format = c.DXGI_FORMAT_R16G16B16A16_FLOAT,
                .color_space = c.DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709,
                .encoding = .passthrough,
                .hdr = true,
            };
        } else {
            // SDR: B8G8R8A8_UNORM + G22_NONE_P709; the *_srgb fragment
            // variants apply the OETF in-shader — exactly the Vulkan _UNORM
            // fallback path's behaviour (see D3D12-NOTES.md §4).
            output = .{
                .format = c.DXGI_FORMAT_B8G8R8A8_UNORM,
                .color_space = c.DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709,
                .encoding = .srgb_encode,
                .hdr = false,
            };
        }

        // A changed output needs a complete candidate pair before the active
        // pipelines are touched (mirror of vulkan.zig).
        const has_pipelines = dev.pso_solid != null;
        var replacement: ?PipelineSet = null;
        if (pipelineReplacementRequired(
            has_pipelines,
            dev.format,
            dev.output.encoding,
            output.format,
            output.encoding,
        )) replacement = try self.createPipelines(output.format, output.encoding);
        // On the HDR auto-fallback the candidates are destroyed explicitly
        // below; on success they are installed at the commit point.

        self.destroySwapchainObjects();

        var sc_desc = std.mem.zeroes(c.DXGI_SWAP_CHAIN_DESC1);
        sc_desc.Width = extent[0];
        sc_desc.Height = extent[1];
        sc_desc.Format = output.format;
        sc_desc.SampleDesc = .{ .Count = 1, .Quality = 0 };
        sc_desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        sc_desc.BufferCount = 3;
        // Flip-model swapchains reject DXGI_SCALING_STRETCH (0) with
        // DXGI_ERROR_INVALID_CALL; DXGI_SCALING_NONE (1) is the required
        // composition scaling (the stretch happens at present time).
        sc_desc.Scaling = 1; // DXGI_SCALING_NONE
        sc_desc.SwapEffect = c.DXGI_SWAP_EFFECT_FLIP_DISCARD;
        sc_desc.AlphaMode = c.DXGI_ALPHA_MODE_IGNORE;
        sc_desc.Flags = blk: {
            var flags: c.UINT = c.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;
            if (self.tearing_supported) flags |= c.DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING;
            break :blk flags;
        };

        // DXGI requires the ID3D12CommandQueue here — not the device. Passing
        // the device is rejected with DXGI_ERROR_INVALID_CALL on every
        // adapter and flip mode (verified by C probe on WARP and RTX).
        var sc_base: ?*c.IDXGISwapChain1 = null;
        try checkHr(self.factory.?.*.lpVtbl.*.CreateSwapChainForHwnd.?(
            self.factory.?,
            @ptrCast(dev.graphics_queue.?),
            // HWND is an opaque handle value, not a typed pointer: real USER
            // handle values are not guaranteed pointer-aligned, so the vtable
            // entry takes an untyped pointer and no alignment is checked.
            hwnd,
            &sc_desc,
            null,
            null,
            @ptrCast(&sc_base),
        ));
        errdefer {
            release(sc_base);
            dev.swapchain = null;
        }
        dev.swapchain = @ptrCast(sc_base.?);
        // Best-effort media-composition interface: present statistics live
        // here (dxgi1_3 IDXGISwapChainMedia), not on IDXGISwapChain3. A
        // runtime that refuses the QI leaves the measured-photon path
        // dormant and the overlay on its labeled estimate.
        var scm: ?*c.IDXGISwapChainMedia = null;
        if (dev.swapchain.?.*.lpVtbl.*.QueryInterface.?(
            dev.swapchain.?,
            &IID_IDXGISwapChainMedia,
            @ptrCast(&scm),
        ) >= 0 and scm != null)
            dev.media_swapchain = scm;

        // -- waitable object pacing ---------------------------------------
        var sc4: ?*c.IDXGISwapChain4 = null;
        try checkHr(dev.swapchain.?.*.lpVtbl.*.QueryInterface.?(
            dev.swapchain.?,
            &IID_IDXGISwapChain4,
            @ptrCast(&sc4),
        ));
        dev.swapchain4 = sc4;
        var sc3: ?*c.IDXGISwapChain3 = null;
        try checkHr(dev.swapchain.?.*.lpVtbl.*.QueryInterface.?(
            dev.swapchain.?,
            &IID_IDXGISwapChain3,
            @ptrCast(&sc3),
        ));
        dev.swapchain3 = sc3;
        try checkHr(sc4.?.*.lpVtbl.*.SetMaximumFrameLatency.?(sc4, 1));
        dev.waitable = sc4.?.*.lpVtbl.*.GetFrameLatencyWaitableObject.?(sc4.?);
        if (dev.waitable == null) return error.SwapchainWaitFailed;

        // -- color space ----------------------------------------------------
        dev.colorspace_ext = true;
        var colorspace_supported = false;
        {
            var support: c.UINT = 0;
            const hr = sc4.?.*.lpVtbl.*.CheckColorSpaceSupport.?(sc4.?, output.color_space, &support);
            if (hr >= 0)
                colorspace_supported = (support & c.DXGI_SWAP_CHAIN_COLOR_SPACE_SUPPORT_FLAG_PRESENT) != 0;
        }
        if (output.hdr) {
            if (!colorspace_supported) {
                if (self.options.hdr == .on) return error.HdrColorSpaceUnsupported;
                // `auto`: the swapchain refused the HDR space — degrade to
                // SDR exactly like vulkan.zig, once, without leaking the
                // candidate pipelines built for the HDR format.
                if (replacement) |ps| self.destroyPipelines(ps);
                replacement = null;
                self.destroySwapchainObjects();
                return self.createSwapchain(false);
            }
            try checkHr(sc4.?.*.lpVtbl.*.SetColorSpace1.?(sc4.?, output.color_space));
        } else if (colorspace_supported) {
            // Pin the default sRGB space explicitly when supported; a no-op
            // on every driver where it already is the default.
            _ = sc4.?.*.lpVtbl.*.SetColorSpace1.?(sc4.?, c.DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709);
        }

        // -- back buffers + RTVs --------------------------------------------
        const buffers = try self.gpa.alloc(*c.ID3D12Resource, sc_desc.BufferCount);
        errdefer self.gpa.free(buffers);
        var buffers_created: usize = 0;
        errdefer for (buffers[0..buffers_created]) |b| release(b);
        for (buffers) |*b| {
            var res: ?*c.ID3D12Resource = null;
            try checkHr(dev.swapchain.?.*.lpVtbl.*.GetBuffer.?(
                dev.swapchain.?,
                @intCast(buffers_created),
                &IID_ID3D12Resource,
                @ptrCast(&res),
            ));
            b.* = res.?;
            buffers_created += 1;
        }
        dev.rtv_heap = try createDescriptorHeap(device, c.D3D12_DESCRIPTOR_HEAP_TYPE_RTV, sc_desc.BufferCount);
        dev.rtv_handle_size = device.*.lpVtbl.*.GetDescriptorHandleIncrementSize.?(
            device,
            c.D3D12_DESCRIPTOR_HEAP_TYPE_RTV,
        );
        dev.rtv_heap_start = cpuHeapStart(dev.rtv_heap.?);
        for (buffers, 0..) |b, i|
            device.*.lpVtbl.*.CreateRenderTargetView.?(
                device,
                b,
                null,
                Dev.rtvHandle(dev, @intCast(i)),
            );
        // Depth attachments are extent-scoped like the swapchain images, and
        // per frame slot: two frames in flight must not write one depth image.
        if (self.options.depth) {
            dev.dsv_heap = try createDescriptorHeap(device, c.D3D12_DESCRIPTOR_HEAP_TYPE_DSV, frames_in_flight);
            dev.dsv_handle_size = device.*.lpVtbl.*.GetDescriptorHandleIncrementSize.?(
                device,
                c.D3D12_DESCRIPTOR_HEAP_TYPE_DSV,
            );
            dev.dsv_heap_start = cpuHeapStart(dev.dsv_heap.?);
            var depth_created: usize = 0;
            errdefer for (dev.depth[0..depth_created]) |slot| release(slot);
            for (&dev.depth, 0..) |*slot, i| {
                slot.* = try createDepthTexture(device, extent[0], extent[1], dev.depth_format);
                var dsv_desc = std.mem.zeroes(c.D3D12_DEPTH_STENCIL_VIEW_DESC);
                dsv_desc.Format = dev.depth_format;
                dsv_desc.ViewDimension = c.D3D12_DSV_DIMENSION_TEXTURE2D;
                dsv_desc.unnamed_0.Texture2D.MipSlice = 0;
                device.*.lpVtbl.*.CreateDepthStencilView.?(
                    device,
                    slot.*.?,
                    &dsv_desc,
                    Dev.dsvHandle(dev, @intCast(i)),
                );
                depth_created += 1;
            }
        }

        // Commit is non-fallible from here on: the device owns every new
        // handle and the pipelines, when replaced, target the new format.
        dev.backbuffers = buffers;
        dev.format = output.format;
        dev.output = output;
        dev.luminance_scale = outputLuminanceScale(output.hdr, self.options.sdr_white_nits);
        dev.extent_width = extent[0];
        dev.extent_height = extent[1];
        dev.allow_tearing = self.tearing_supported;
        if (replacement) |ps| self.installPipelines(ps);
        // Metadata is per-swapchain: every rebuild (resize, device loss)
        // re-declares the mastering volume.
        self.applyHdrMetadata();
    }

    /// Declare the mastering-display volume for an HDR swapchain. The UI is
    /// authored with sRGB/BT.709 primaries at D65, and the brightest signal it
    /// can emit is SDR white at the configured level — reporting a peak we
    /// cannot actually produce would invite the display to tone-map against a
    /// volume that does not exist. (Mirror of vulkan.zig's applyHdrMetadata.)
    fn applyHdrMetadata(self: *Renderer) void {
        const dev = &self.dev;
        dev.hdr_metadata_set = false;
        if (!dev.output.hdr) return;
        const sc4 = dev.swapchain4 orelse return;
        const peak = self.options.sdr_white_nits;
        var meta = std.mem.zeroes(c.DXGI_HDR_METADATA_HDR10);
        // Chromaticities are scaled by 50000, exactly the VK_HDR_METADATA_EXT
        // convention the Vulkan backend uses.
        // DXGI HDR10 chromaticities are UINT16 in 1/50000 units (dxgi1_5.h);
        // the Vulkan backend's 50000-scaled convention matches directly.
        meta.RedPrimary[0] = 32000; // red x 0.640
        meta.RedPrimary[1] = 16500; // red y 0.330
        meta.GreenPrimary[0] = 15000; // green x 0.300
        meta.GreenPrimary[1] = 30000; // green y 0.600
        meta.BluePrimary[0] = 7500; // blue x 0.150
        meta.BluePrimary[1] = 3000; // blue y 0.060
        meta.WhitePoint[0] = 15635; // D65 x 0.3127
        meta.WhitePoint[1] = 16450; // D65 y 0.3290
        meta.MinMasteringLuminance = 1; // 0.0001 nits * 10000, as DXGI units
        meta.MaxContentLightLevel = @intCast(meta.MaxMasteringLuminance);
        // Flat UI, mostly dark ground: half of SDR white is a deliberately
        // conservative, non-fabricated stand-in for a measured histogram.
        meta.MaxFrameAverageLightLevel = @intFromFloat(@round(@max(1.0, peak * 0.5)));
        const hr = sc4.*.lpVtbl.*.SetHDRMetaData.?(
            sc4,
            c.DXGI_HDR_METADATA_TYPE_HDR10,
            @sizeOf(c.DXGI_HDR_METADATA_HDR10),
            @ptrCast(&meta),
        );
        if (hr >= 0) dev.hdr_metadata_set = true;
    }

    fn destroySwapchainObjects(self: *Renderer) void {
        const dev = &self.dev;
        release(dev.swapchain4);
        dev.swapchain4 = null;
        release(dev.media_swapchain);
        dev.media_swapchain = null;
        if (dev.waitable) |waitable| _ = CloseHandle(waitable);
        release(dev.swapchain3);
        dev.swapchain3 = null;
        dev.waitable = null;
        for (&dev.depth) |*slot| {
            release(slot.*);
            slot.* = null;
        }
        release(dev.dsv_heap);
        dev.dsv_heap = null;
        release(dev.rtv_heap);
        dev.rtv_heap = null;
        for (dev.backbuffers) |b| release(b);
        if (dev.backbuffers.len > 0) self.gpa.free(dev.backbuffers);
        dev.backbuffers = &.{};
        release(dev.swapchain);
        dev.swapchain = null;
    }

    // ------------------------------------------------------------------ //
    // Frame recording + submission
    // ------------------------------------------------------------------ //

    fn recordAndSubmit(
        self: *Renderer,
        frame: *Frame,
        scene: ?Scene,
        batch: batcher.Batch,
        clear: [4]f32,
        image_index: u32,
    ) !void {
        const dev = &self.dev;
        if (dev.outlines == null) return error.OutlinesMissing;
        // One root constant value for both command lists: the pixel→NDC
        // transform, the output luminance scale and the sharpening dial.
        const pc = pushConstantsFor(
            dev.extent_width,
            dev.extent_height,
            dev.luminance_scale,
            self.options.text_sharpen,
        );

        const compute_alloc = frame.compute_alloc.?;
        const compute_list = frame.compute_list.?;
        try checkHr(compute_alloc.*.lpVtbl.*.Reset.?(compute_alloc));
        try checkHr(compute_list.*.lpVtbl.*.Reset.?(compute_list, compute_alloc, null));
        // Timestamp bracket start.
        if (dev.timestamp_period_ns > 0 and frame.ts_heap != null)
            compute_list.*.lpVtbl.*.EndQuery.?(
                compute_list,
                frame.ts_heap.?,
                c.D3D12_QUERY_TYPE_TIMESTAMP,
                0,
            );
        // Descriptor tables: outlines t0 + jobs t1 (SRV), prepared u0 (UAV)
        // — one 1-descriptor table per root parameter, over the single
        // shader-visible heap (D3D12-NOTES.md §2.3, registers unchanged).
        var heaps: [1]?*c.ID3D12DescriptorHeap = .{dev.srv_heap.?};
        compute_list.*.lpVtbl.*.SetDescriptorHeaps.?(compute_list, 1, @ptrCast(&heaps));
        compute_list.*.lpVtbl.*.SetComputeRootSignature.?(compute_list, dev.rs_compute.?);
        compute_list.*.lpVtbl.*.SetComputeRootDescriptorTable.?(compute_list, 0, Dev.srvGpuHandle(dev, desc_slot_outlines));
        compute_list.*.lpVtbl.*.SetComputeRootDescriptorTable.?(compute_list, 1, Dev.srvGpuHandle(dev, desc_slot_jobs_base + self.frame_index));
        compute_list.*.lpVtbl.*.SetComputeRootDescriptorTable.?(compute_list, 2, Dev.srvGpuHandle(dev, desc_slot_curves_uav_base + self.frame_index));
        compute_list.*.lpVtbl.*.SetPipelineState.?(compute_list, dev.pso_compute.?);
        // Copy this batch into the DEFAULT-heap job table (write target is
        // the persistent staging buffer, see copyBatch), then order the
        // copy ahead of the dispatch's SRV reads with an explicit
        // transition: implicit promotion covers COMMON → COPY_DEST, but a
        // read after a write inside one list needs the barrier. Compute
        // lists must not transition INTO pixel-shader read states (rejected
        // with E_INVALIDARG); NON_PIXEL_SHADER_RESOURCE is the only read
        // state a compute list may name. The buffer decays to COMMON after
        // the execute, and the graphics pass re-promotes it for its reads.
        const jobs_bytes = std.mem.sliceAsBytes(batch.glyphs).len;
        if (jobs_bytes != 0) {
            compute_list.*.lpVtbl.*.CopyBufferRegion.?(
                compute_list,
                frame.jobs.?.res,
                0,
                frame.jobs_staging.?.res,
                0,
                jobs_bytes,
            );
            var barrier = std.mem.zeroes(c.D3D12_RESOURCE_BARRIER);
            barrier.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
            barrier.unnamed_0.Transition.pResource = frame.jobs.?.res;
            barrier.unnamed_0.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
            barrier.unnamed_0.Transition.StateBefore = c.D3D12_RESOURCE_STATE_COPY_DEST;
            barrier.unnamed_0.Transition.StateAfter = D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE;
            compute_list.*.lpVtbl.*.ResourceBarrier.?(compute_list, 1, @ptrCast(&barrier));
        }
        // One workgroup per job, 64 threads per group (mirror of glyph.comp).
        if (batch.glyphs.len != 0)
            compute_list.*.lpVtbl.*.Dispatch.?(compute_list, @intCast(batch.glyphs.len), 1, 1);
        // Timestamp bracket end + resolve into the frame readback buffer.
        if (dev.timestamp_period_ns > 0 and frame.ts_heap != null) {
            compute_list.*.lpVtbl.*.EndQuery.?(
                compute_list,
                frame.ts_heap.?,
                c.D3D12_QUERY_TYPE_TIMESTAMP,
                1,
            );
            compute_list.*.lpVtbl.*.ResolveQueryData.?(
                compute_list,
                frame.ts_heap.?,
                c.D3D12_QUERY_TYPE_TIMESTAMP,
                0,
                2,
                frame.readback.?.res,
                0,
            );
        }
        try checkHr(compute_list.*.lpVtbl.*.Close.?(compute_list));
        // Submit compute independently; graphics will wait on the fence value
        // at FRAGMENT-SHADER-equivalent ordering (mirror of the binary
        // semaphore handoff).
        var compute_cmds: [1][*c]c.ID3D12CommandList = undefined;
        compute_cmds[0] = @ptrCast(compute_list);
        dev.compute_queue.?.*.lpVtbl.*.ExecuteCommandLists.?(
            dev.compute_queue.?,
            1,
            @ptrCast(&compute_cmds),
        );
        frame.compute_fence_value += 1;
        try checkHr(dev.compute_queue.?.*.lpVtbl.*.Signal.?(
            dev.compute_queue.?,
            frame.compute_fence.?,
            frame.compute_fence_value,
        ));

        // ---- graphics -----------------------------------------------------
        const graphics_alloc = frame.graphics_alloc.?;
        const cmd = frame.graphics_list.?;
        try checkHr(graphics_alloc.*.lpVtbl.*.Reset.?(graphics_alloc));
        try checkHr(cmd.*.lpVtbl.*.Reset.?(cmd, graphics_alloc, null));
        if (dev.timestamp_period_ns > 0 and frame.ts_heap != null)
            cmd.*.lpVtbl.*.EndQuery.?(
                cmd,
                frame.ts_heap.?,
                c.D3D12_QUERY_TYPE_TIMESTAMP,
                2,
            );

        const rtv = Dev.rtvHandle(dev, image_index);
        const rtvs = [1]c.D3D12_CPU_DESCRIPTOR_HANDLE{rtv};
        const viewport = [1]c.D3D12_VIEWPORT{.{
            .TopLeftX = 0,
            .TopLeftY = 0,
            .Width = @floatFromInt(dev.extent_width),
            .Height = @floatFromInt(dev.extent_height),
            .MinDepth = 0,
            .MaxDepth = 1,
        }};
        const full_scissor = [1]c.D3D12_RECT{.{
            .left = 0,
            .top = 0,
            .right = @intCast(dev.extent_width),
            .bottom = @intCast(dev.extent_height),
        }};
        const clear_for_attachment = clearColorFor(clear, dev.output.encoding, dev.luminance_scale);
        // Skipped entirely on a 2D frame, which then renders exactly the one
        // clearing pass it always did. (Mirror of vulkan.zig.)
        const depth_pass = scene != null and dev.pso_mesh != null and dev.mesh_index_count != 0;

        cmd.*.lpVtbl.*.RSSetViewports.?(cmd, 1, &viewport);
        // One SetDescriptorHeaps per recording: every table bind below points
        // into this heap.
        var heaps_gfx: [1]?*c.ID3D12DescriptorHeap = .{dev.srv_heap.?};
        cmd.*.lpVtbl.*.SetDescriptorHeaps.?(cmd, 1, @ptrCast(&heaps_gfx));
        if (depth_pass) {
            if (dev.mesh_vertices == null) return error.MeshMissing;
            const indices = dev.mesh_indices orelse return error.MeshMissing;
            const dsv = Dev.dsvHandle(dev, self.frame_index);
            // Pass 1: colour CLEAR + depth CLEAR to the reverse-Z far plane.
            cmd.*.lpVtbl.*.ClearDepthStencilView.?(cmd, dsv, c.D3D12_CLEAR_FLAG_DEPTH, 0.0, 0, 0, null);
            cmd.*.lpVtbl.*.OMSetRenderTargets.?(cmd, 1, &rtvs, 0, &dsv);
            cmd.*.lpVtbl.*.SetGraphicsRootSignature.?(cmd, dev.rs_mesh.?);
            const mesh_pc = meshPushConstantsFor(scene.?, dev.luminance_scale);
            cmd.*.lpVtbl.*.SetGraphicsRoot32BitConstants.?(cmd, 0, 20, @ptrCast(&mesh_pc), 0);
            cmd.*.lpVtbl.*.SetGraphicsRootDescriptorTable.?(cmd, 1, Dev.srvGpuHandle(dev, desc_slot_mesh_vertices));
            cmd.*.lpVtbl.*.SetPipelineState.?(cmd, dev.pso_mesh.?);
            cmd.*.lpVtbl.*.IASetPrimitiveTopology.?(cmd, c.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            const mesh_ibv = c.D3D12_INDEX_BUFFER_VIEW{
                .BufferLocation = indices.va,
                .SizeInBytes = @intCast(indices.size),
                .Format = c.DXGI_FORMAT_R32_UINT,
            };
            cmd.*.lpVtbl.*.IASetIndexBuffer.?(cmd, &mesh_ibv);
            cmd.*.lpVtbl.*.RSSetScissorRects.?(cmd, 1, &full_scissor);
            // Occlusion evidence bracketing the depth pass (sceneStats).
            if (frame.occl_heap != null)
                cmd.*.lpVtbl.*.BeginQuery.?(cmd, frame.occl_heap.?, c.D3D12_QUERY_TYPE_OCCLUSION, 0);
            cmd.*.lpVtbl.*.DrawIndexedInstanced.?(cmd, dev.mesh_index_count, 1, 0, 0, 0);
            if (frame.occl_heap != null) {
                cmd.*.lpVtbl.*.EndQuery.?(cmd, frame.occl_heap.?, c.D3D12_QUERY_TYPE_OCCLUSION, 0);
                cmd.*.lpVtbl.*.ResolveQueryData.?(
                    cmd,
                    frame.occl_heap.?,
                    c.D3D12_QUERY_TYPE_OCCLUSION,
                    0,
                    1,
                    frame.readback.?.res,
                    32,
                );
            }
        }

        if (frame.image_copy_bytes != 0) {
            cmd.*.lpVtbl.*.CopyBufferRegion.?(cmd, frame.pixels.?.res, 0, frame.pixels_staging.?.res, 0, frame.image_copy_bytes);
            var barrier = std.mem.zeroes(c.D3D12_RESOURCE_BARRIER);
            barrier.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
            barrier.unnamed_0.Transition.pResource = frame.pixels.?.res;
            barrier.unnamed_0.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
            barrier.unnamed_0.Transition.StateBefore = c.D3D12_RESOURCE_STATE_COPY_DEST;
            barrier.unnamed_0.Transition.StateAfter = D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE;
            cmd.*.lpVtbl.*.ResourceBarrier.?(cmd, 1, @ptrCast(&barrier));
        }
        // The 3D pass, when it ran, already cleared and drew into this image;
        // the UI composes on top of it (LOAD). Otherwise the one clearing
        // pass it always was.
        if (!depth_pass)
            cmd.*.lpVtbl.*.ClearRenderTargetView.?(cmd, rtv, &clear_for_attachment, 0, null);
        cmd.*.lpVtbl.*.OMSetRenderTargets.?(cmd, 1, &rtvs, 0, null);
        cmd.*.lpVtbl.*.SetGraphicsRootSignature.?(cmd, dev.rs_2d.?);
        cmd.*.lpVtbl.*.SetGraphicsRoot32BitConstants.?(cmd, 0, 14, @ptrCast(&pc), 0);
        cmd.*.lpVtbl.*.SetGraphicsRootDescriptorTable.?(cmd, 1, Dev.srvGpuHandle(dev, desc_slot_outlines));
        cmd.*.lpVtbl.*.SetGraphicsRootDescriptorTable.?(cmd, 2, Dev.srvGpuHandle(dev, desc_slot_curves_srv_base + self.frame_index));
        cmd.*.lpVtbl.*.SetGraphicsRootDescriptorTable.?(cmd, 3, Dev.srvGpuHandle(dev, desc_slot_jobs_base + self.frame_index));
        cmd.*.lpVtbl.*.SetGraphicsRootDescriptorTable.?(cmd, 4, Dev.srvGpuHandle(dev, desc_slot_pixels_base + self.frame_index));
        const vtx = frame.vertices orelse return error.FrameBuffersMissing;
        const idx = frame.indices orelse return error.FrameBuffersMissing;
        const vbv = c.D3D12_VERTEX_BUFFER_VIEW{
            .BufferLocation = vtx.va,
            .SizeInBytes = @intCast(vtx.size),
            .StrideInBytes = @sizeOf(batcher.Vertex),
        };
        const ibv = c.D3D12_INDEX_BUFFER_VIEW{
            .BufferLocation = idx.va,
            .SizeInBytes = @intCast(idx.size),
            .Format = c.DXGI_FORMAT_R16_UINT,
        };
        cmd.*.lpVtbl.*.IASetVertexBuffers.?(cmd, 0, 1, @ptrCast(&vbv));
        cmd.*.lpVtbl.*.IASetIndexBuffer.?(cmd, &ibv);
        cmd.*.lpVtbl.*.IASetPrimitiveTopology.?(cmd, c.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        for (batch.ops) |op| {
            cmd.*.lpVtbl.*.SetPipelineState.?(cmd, switch (op.pipeline) {
                .solid => dev.pso_solid.?,
                .text => dev.pso_text.?,
                .image => dev.pso_image.?,
            });
            const scissor = [1]c.D3D12_RECT{scissorRect(op.scissor, dev.extent_width, dev.extent_height)};
            cmd.*.lpVtbl.*.RSSetScissorRects.?(cmd, 1, &scissor);
            cmd.*.lpVtbl.*.DrawIndexedInstanced.?(cmd, op.index_count, 1, op.first_index, 0, 0);
        }
        // -- capture ----------------------------------------------------------
        // Flip-discard makes back buffer contents undefined after Present, so
        // an armed capture copies the frame into a READBACK buffer inside THIS
        // list: after the last draw, before Present, from the CURRENT back
        // buffer. The buffer sits in RENDER_TARGET (implicit promotion at
        // OMSetRenderTargets) and a texture does not decay to COMMON at the
        // ExecuteCommandLists boundary, so the copy source is barriered
        // explicitly and returned to COMMON for Present. captureFrame blocks
        // on the graphics fence recorded here before mapping — the shared
        // idle fence is signalled by the compute queue too, so waiting on it
        // can race the graphics list and map an unwritten readback.
        if (self.capture_at_frame != null and self.capture_at_frame.? == self.frames_presented) {
            self.capture_at_frame = null;
            if (self.capture_pixels) |old| {
                old.destroy();
                self.capture_pixels = null;
            }
            // Flip-model back buffers are 2D textures: copy with a placed
            // footprint (CopyResource rejects the buffer/texture mismatch).
            var bb_desc: c.D3D12_RESOURCE_DESC = undefined;
            const bb = dev.backbuffers[image_index];
            _ = bb.*.lpVtbl.*.GetDesc.?(bb, &bb_desc);
            var fp: c.D3D12_PLACED_SUBRESOURCE_FOOTPRINT = undefined;
            var fp_rows: c.UINT = 0;
            var fp_row_size: u64 = 0;
            var fp_total: u64 = 0;
            dev.device.?.*.lpVtbl.*.GetCopyableFootprints.?(
                dev.device.?,
                &bb_desc,
                0,
                1,
                0,
                &fp,
                &fp_rows,
                &fp_row_size,
                &fp_total,
            );
            const cap_staging = try GpuBuffer.create(dev.device.?, fp_total, .readback, c.D3D12_RESOURCE_FLAG_NONE);
            var to_src = std.mem.zeroes(c.D3D12_RESOURCE_BARRIER);
            to_src.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
            to_src.unnamed_0.Transition.pResource = bb;
            to_src.unnamed_0.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
            to_src.unnamed_0.Transition.StateBefore = D3D12_RESOURCE_STATE_RENDER_TARGET;
            to_src.unnamed_0.Transition.StateAfter = D3D12_RESOURCE_STATE_COPY_SOURCE;
            cmd.*.lpVtbl.*.ResourceBarrier.?(cmd, 1, @ptrCast(&to_src));
            var dst_loc = std.mem.zeroes(c.D3D12_TEXTURE_COPY_LOCATION);
            dst_loc.pResource = cap_staging.res;
            dst_loc.Type = 1; // D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT
            dst_loc.unnamed_0.PlacedFootprint = fp;
            var src_loc = std.mem.zeroes(c.D3D12_TEXTURE_COPY_LOCATION);
            src_loc.pResource = bb;
            src_loc.Type = 0; // D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX
            src_loc.unnamed_0.SubresourceIndex = 0;
            cmd.*.lpVtbl.*.CopyTextureRegion.?(cmd, &dst_loc, 0, 0, 0, &src_loc, null);
            var to_common = std.mem.zeroes(c.D3D12_RESOURCE_BARRIER);
            to_common.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
            to_common.unnamed_0.Transition.pResource = bb;
            to_common.unnamed_0.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
            to_common.unnamed_0.Transition.StateBefore = D3D12_RESOURCE_STATE_COPY_SOURCE;
            to_common.unnamed_0.Transition.StateAfter = c.D3D12_RESOURCE_STATE_COMMON;
            cmd.*.lpVtbl.*.ResourceBarrier.?(cmd, 1, @ptrCast(&to_common));
            self.capture_pixels = cap_staging;
            self.capture_row_pitch = fp.Footprint.RowPitch;
            // recordAndSubmit signals frame.fence with fence_value + 1 right
            // after this list executes; captureFrame must not map before that.
            self.capture_fence = frame.fence;
            self.capture_fence_value = frame.fence_value + 1;
        }
        if (dev.timestamp_period_ns > 0 and frame.ts_heap != null) {
            cmd.*.lpVtbl.*.EndQuery.?(
                cmd,
                frame.ts_heap.?,
                c.D3D12_QUERY_TYPE_TIMESTAMP,
                3,
            );
            cmd.*.lpVtbl.*.ResolveQueryData.?(
                cmd,
                frame.ts_heap.?,
                c.D3D12_QUERY_TYPE_TIMESTAMP,
                2,
                2,
                frame.readback.?.res,
                16,
            );
        }
        try checkHr(cmd.*.lpVtbl.*.Close.?(cmd));

        // Graphics waits the compute prepass's fence (queue-ordering wait —
        // the D3D12 translation of the Vulkan semaphore), then executes.
        try checkHr(dev.graphics_queue.?.*.lpVtbl.*.Wait.?(
            dev.graphics_queue.?,
            frame.compute_fence.?,
            frame.compute_fence_value,
        ));
        if (self.faultFires(.submit)) return error.DeviceLost;
        var graphics_cmds: [1][*c]c.ID3D12CommandList = undefined;
        graphics_cmds[0] = @ptrCast(cmd);
        dev.graphics_queue.?.*.lpVtbl.*.ExecuteCommandLists.?(
            dev.graphics_queue.?,
            1,
            @ptrCast(&graphics_cmds),
        );
        frame.fence_value += 1;
        try checkHr(dev.graphics_queue.?.*.lpVtbl.*.Signal.?(
            dev.graphics_queue.?,
            frame.fence.?,
            frame.fence_value,
        ));
        frame.submitted = true;
        self.last_submit_end_ns = monotonicNowNs();
    }
};

// ---------------------------------------------------------------------------
// Small free helpers used by Renderer internals
// ---------------------------------------------------------------------------

fn forceOpaque(pixels: []u8) void {
    var i: usize = 3;
    while (i < pixels.len) : (i += 4) pixels[i] = 0xff;
} // ---------------------------------------------------------------------------
// Tests — no window, no D3D12 device: pure mapping/layout checks only.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "frozen Vertex layout: 20 bytes, pos/uv/color at 0/8/16" {
    try testing.expectEqual(@as(usize, 20), @sizeOf(batcher.Vertex));
    try testing.expectEqual(@as(usize, 0), @offsetOf(batcher.Vertex, "pos"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(batcher.Vertex, "uv"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(batcher.Vertex, "color"));
}

test "sRGB EOTF matches the GLSL in quad.vert at the segment boundary" {
    try testing.expectEqual(@as(f32, 0.0), srgbToLinear(0.0));
    try testing.expectEqual(@as(f32, 1.0), srgbToLinear(1.0));
    try testing.expectApproxEqAbs(@as(f32, 0.04045 / 12.92), srgbToLinear(0.04045), 1e-7);
    try testing.expectApproxEqAbs(srgbToLinear(0.04045), srgbToLinear(0.0404501), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.21404), srgbToLinear(0.5), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.005981), srgbToLinear(0.07), 1e-5);
    try testing.expectEqual(@as(f32, 0.0), srgbToLinear(-1.0));
    try testing.expectEqual(@as(f32, 1.0), srgbToLinear(2.0));
    try testing.expectEqual(@as(f32, 0.0), srgbToLinear(std.math.nan(f32)));
}

test "clear colour follows the attachment, not the authored encoding" {
    const authored = [4]f32{ 0.07, 0.07, 0.09, 1.0 };
    try testing.expectEqual(authored, clearColorFor(authored, .srgb_encode, 1.0));
    const sdr = clearColorFor(authored, .passthrough, 1.0);
    try testing.expectApproxEqAbs(srgbToLinear(0.07), sdr[0], 1e-7);
    try testing.expectApproxEqAbs(srgbToLinear(0.09), sdr[2], 1e-7);
    try testing.expectEqual(@as(f32, 1.0), sdr[3]);
    try testing.expect(sdr[0] < authored[0]);
    const hdr = clearColorFor(authored, .passthrough, 2.5375);
    try testing.expectApproxEqAbs(sdr[0] * 2.5375, hdr[0], 1e-7);
    try testing.expectEqual(@as(f32, 1.0), hdr[3]);
}

test "luminance scale places SDR white at the requested display level" {
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(false, 203));
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(false, 1000));
    try testing.expectEqual(@as(f32, 2.5375), outputLuminanceScale(true, 203));
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(true, 80));
    try testing.expect(outputLuminanceScale(true, 400) > 1.0);
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(true, 0));
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(true, -5));
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(true, std.math.nan(f32)));
}

test "root constants keep the screen transform and carry the luminance scale" {
    const pc = pushConstantsFor(800, 600, 2.5375, 0.5);
    // u_screen at b0 bytes 0..15, u_output at bytes 16..31, pointer slots zero.
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 800.0), pc[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, -2.0 / 600.0), pc[1], 1e-7);
    try testing.expectEqual(@as(f32, -1.0), pc[2]);
    try testing.expectEqual(@as(f32, 1.0), pc[3]);
    try testing.expectEqual(@as(f32, 2.5375), pc[4]);
    try testing.expectEqual(@as(f32, 0.5), pc[5]);
    for (pc[6..]) |v| try testing.expectEqual(@as(f32, 0), v);
    try testing.expectEqual(@as(f32, 1.0), pushConstantsFor(800, 600, 1.0, 0)[4]);
    // The dial is clamped at the boundary, so a bad option cannot reach the
    // shader as a negative blend or a NaN.
    try testing.expectEqual(@as(f32, 0), pushConstantsFor(800, 600, 1, -3)[5]);
    try testing.expectEqual(@as(f32, 1), pushConstantsFor(800, 600, 1, 9)[5]);
    try testing.expectEqual(@as(f32, 0), clampSharpen(std.math.nan(f32)));
    try testing.expect(default_text_sharpen > 0 and default_text_sharpen <= 0.5);
}

test "screenPushConstant preserves the y-down pixel mapping" {
    const w: u32 = 1280;
    const h: u32 = 800;
    const pc = screenPushConstant(w, h);
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 1280.0), pc[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, -2.0 / 800.0), pc[1], 1e-7);
    try testing.expectEqual(@as(f32, -1.0), pc[2]);
    try testing.expectEqual(@as(f32, 1.0), pc[3]);
    // D3D12 clip space is y-up (viewport transform: ScreenY=(1-Y)*H/2+Top),
    // so pixel y=0 — the framebuffer top — must map to NDC +1, and the
    // bottom pixel row to NDC -1. (WARP capture evidence: the Vulkan-style
    // (2/w, 2/h, -1, -1) constants rendered the whole UI y-flipped.)
    try testing.expectApproxEqAbs(@as(f32, 1.0), 0.0 * pc[0] + pc[3], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, -1.0), @as(f32, @floatFromInt(h)) * pc[1] + pc[3], 1e-7);
}
test "mesh push constants flip the camera matrix to D3D12's y-up clip space" {
    const scene: Scene = .{ .view_projection = math.Mat4.identity, .light = .{ 1, 2, 3 } };
    const pc = meshPushConstantsFor(scene, 2.5375);
    try testing.expectEqual(@as(f32, 2.5375), pc.params[0]);
    try testing.expectEqual([3]f32{ 1, 2, 3 }, pc.params[1..4].*);
    try testing.expectEqual(@as(usize, 80), @sizeOf(MeshPushConstants));
    try testing.expectEqual(@as(usize, 64), @offsetOf(MeshPushConstants, "params"));
    // The 20 root constants cover bytes 0..79; the Vulkan pointer slot at 80
    // is dead — the vertex table travels as root SRV t0.
    // The Vulkan-authored matrix (perspectiveReverseZ negates y) must arrive
    // with its clip-space y row negated so D3D12's y-up viewport (NDC -1 =
    // viewport bottom) renders the same image. Only row 1 is touched.
    const vp = pc.view_projection;
    try testing.expectEqual(@as(f32, 1), vp.at(0, 0));
    try testing.expectEqual(@as(f32, -1), vp.at(1, 1));
    try testing.expectEqual(@as(f32, 0), vp.at(1, 0));
    try testing.expectEqual(@as(f32, 0), vp.at(1, 2));
    try testing.expectEqual(@as(f32, 0), vp.at(1, 3));
    // The flip is its own inverse: a second pass restores the original row.
    const twice = meshPushConstantsFor(
        .{ .view_projection = vp, .light = .{ 0, 0, 0 } },
        1,
    ).view_projection;
    try testing.expectEqual(@as(f32, 1), twice.at(1, 1));
}

test "scissorRect: passthrough inside bounds, clamped outside, y-down unaffected" {
    const inside = scissorRect(.{ .x = 10, .y = 20, .w = 30, .h = 40 }, 1280, 800);
    try testing.expectEqual(@as(i32, 10), inside.left);
    try testing.expectEqual(@as(i32, 20), inside.top);
    try testing.expectEqual(@as(i32, 40), inside.right);
    try testing.expectEqual(@as(i32, 60), inside.bottom);

    // Negative origin + overflow: clamped to the framebuffer.
    const clamped = scissorRect(.{ .x = -5, .y = -5, .w = 4000, .h = 4000 }, 1280, 800);
    try testing.expectEqual(@as(i32, 0), clamped.left);
    try testing.expectEqual(@as(i32, 0), clamped.top);
    try testing.expectEqual(@as(i32, 1280), clamped.right);
    try testing.expectEqual(@as(i32, 800), clamped.bottom);

    // Fully outside → empty scissor (valid; draws nothing).
    const empty = scissorRect(.{ .x = 2000, .y = 2000, .w = 10, .h = 10 }, 1280, 800);
    try testing.expect(empty.right <= empty.left or empty.bottom <= empty.top);
}

test "pipeline replacement follows the attachment format and the encoding" {
    const bgra: c.DXGI_FORMAT = c.DXGI_FORMAT_B8G8R8A8_UNORM;
    const rgba16f: c.DXGI_FORMAT = c.DXGI_FORMAT_R16G16B16A16_FLOAT;
    try testing.expect(!pipelineReplacementRequired(false, bgra, .passthrough, rgba16f, .passthrough));
    try testing.expect(!pipelineReplacementRequired(true, bgra, .passthrough, bgra, .passthrough));
    try testing.expect(pipelineReplacementRequired(true, bgra, .passthrough, rgba16f, .passthrough));
    try testing.expect(pipelineReplacementRequired(true, bgra, .passthrough, bgra, .srgb_encode));
    try testing.expect(pipelineReplacementRequired(true, bgra, .srgb_encode, bgra, .passthrough));
}

test "embedded RTS0 blobs deserialize with the documented parameter counts" {
    // D3D12-NOTES.md §2: shared 2D signature = b0 + t0/t1/t2 (4 params);
    // mesh = b0(20) + t0 (2 params); compute = t0/t1/u0 (3 params). The
    // serialized version word must be present (1.x wire format).
    const rs_2d = try extractRootSignature(Renderer.quad_vs_cso);
    try testing.expectEqual(@as(u32, 4), rootSignatureParamCount(rs_2d));
    const rs_mesh = try extractRootSignature(Renderer.mesh_vs_cso);
    try testing.expectEqual(@as(u32, 2), rootSignatureParamCount(rs_mesh));
    const rs_compute = try extractRootSignature(Renderer.glyph_cs_cso);
    try testing.expectEqual(@as(u32, 3), rootSignatureParamCount(rs_compute));
    // Every 2D stage embeds the byte-identical signature (D3D12-NOTES.md §2.1).
    try testing.expectEqualSlices(u8, rs_2d, try extractRootSignature(Renderer.text_vs_cso));
    try testing.expectEqualSlices(u8, rs_2d, try extractRootSignature(Renderer.quad_solid_ps_cso));
    try testing.expectEqualSlices(u8, rs_2d, try extractRootSignature(Renderer.quad_solid_ps_srgb_cso));
    try testing.expectEqualSlices(u8, rs_2d, try extractRootSignature(Renderer.text_ps_cso));
    try testing.expectEqualSlices(u8, rs_2d, try extractRootSignature(Renderer.text_ps_srgb_cso));
    // The sRGB variants of the mesh fragment carry the same signature too.
    try testing.expectEqualSlices(
        u8,
        try extractRootSignature(Renderer.mesh_ps_cso),
        try extractRootSignature(Renderer.mesh_ps_srgb_cso),
    );
}

test "RTS0 extraction rejects malformed containers" {
    try testing.expectError(error.RootSignatureMissing, extractRootSignature(&.{}));
    var zeros: [64]u8 = .{0} ** 64;
    try testing.expectError(error.RootSignatureMissing, extractRootSignature(&zeros));
    var not_dxbc: [64]u8 = .{0} ** 64;
    @memcpy(not_dxbc[0..4], "XXXX");
    try testing.expectError(error.RootSignatureMissing, extractRootSignature(&not_dxbc));
}

test "device-loss fault injector arms only on a complete, valid spec" {
    const off = FaultInjector.parse(null, null, null);
    try testing.expect(!off.armed());
    try testing.expectEqual(FaultInjector.disarmed, off.armed_frame);
    try testing.expectEqual(@as(u32, 0), off.remaining);

    const default_cfg = FaultInjector.parse("120", null, null);
    try testing.expect(default_cfg.armed());
    try testing.expectEqual(@as(u64, 120), default_cfg.armed_frame);
    try testing.expectEqual(FaultSite.submit, default_cfg.site);
    try testing.expectEqual(@as(u32, 1), default_cfg.remaining);

    const specs = [_][]const u8{ "fence", "acquire", "submit", "present" };
    const sites = [_]FaultSite{ .fence, .acquire, .submit, .present };
    for (specs, sites) |spec, want| {
        const cfg = FaultInjector.parse("7", spec, null);
        try testing.expectEqual(want, cfg.site);
        try testing.expectEqual(@as(u64, 7), cfg.armed_frame);
    }

    try testing.expectEqual(@as(u64, 0), FaultInjector.parse("0", "fence", null).armed_frame);
    try testing.expectEqual(@as(u32, 3), FaultInjector.parse("5", "present", "3").remaining);
}

test "a garbage fault spec disarms instead of guessing" {
    try testing.expect(!FaultInjector.parse("banana", "fence", null).armed());
    try testing.expect(!FaultInjector.parse("-1", "fence", null).armed());
    try testing.expect(!FaultInjector.parse("12.5", "fence", null).armed());
    try testing.expect(!FaultInjector.parse("18446744073709551615", "fence", null).armed());
    try testing.expect(!FaultInjector.parse("120", "sumbit", null).armed());
    try testing.expect(!FaultInjector.parse("120", "", null).armed());
    try testing.expect(!FaultInjector.parse("120", "submit", "0").armed());
    try testing.expect(!FaultInjector.parse("120", "submit", "many").armed());
}

test "fault injector fires per repeat, only at the armed site and serial" {
    var fault = FaultInjector.parse("2", "acquire", "2");
    try testing.expect(!fault.fire(.acquire, 1));
    try testing.expect(!fault.fire(.acquire, 3));
    try testing.expect(!fault.fire(.fence, 2));
    try testing.expect(!fault.fire(.submit, 2));
    try testing.expect(!fault.fire(.present, 2));
    try testing.expectEqual(@as(u32, 2), fault.remaining);

    // A dropped frame does not advance the serial, so a repeat count fires on
    // consecutive draw attempts; exhaustion disarms permanently.
    try testing.expect(fault.fire(.acquire, 2));
    try testing.expect(fault.fire(.acquire, 2));
    try testing.expect(!fault.fire(.acquire, 2));
    try testing.expect(!fault.armed());
    try testing.expect(!fault.fire(.acquire, 3));
}

test "pinned D3D12 resource descriptor ABI layout" {
    // These offsets are the x64 Windows SDK layout. The renderer's hand-pinned
    // COM declarations must not silently drift when Zig or the SDK changes.
    try testing.expectEqual(@as(usize, 0), @offsetOf(c.D3D12_RESOURCE_DESC, "Dimension"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(c.D3D12_RESOURCE_DESC, "Alignment"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(c.D3D12_RESOURCE_DESC, "Width"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(c.D3D12_RESOURCE_DESC, "Height"));
    try testing.expectEqual(@as(usize, 32), @offsetOf(c.D3D12_RESOURCE_DESC, "DepthOrArraySize"));
    try testing.expectEqual(@as(usize, 34), @offsetOf(c.D3D12_RESOURCE_DESC, "MipLevels"));
    try testing.expectEqual(@as(usize, 36), @offsetOf(c.D3D12_RESOURCE_DESC, "Format"));
    try testing.expectEqual(@as(usize, 40), @offsetOf(c.D3D12_RESOURCE_DESC, "SampleDesc"));
    try testing.expectEqual(@as(usize, 48), @offsetOf(c.D3D12_RESOURCE_DESC, "Layout"));
    try testing.expectEqual(@as(usize, 56), @offsetOf(c.D3D12_RESOURCE_DESC, "Flags"));
    try testing.expectEqual(@as(usize, 64), @sizeOf(c.D3D12_RESOURCE_DESC));
}

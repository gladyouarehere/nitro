# D3D12-NOTES.md — HLSL ports and pinned DXIL artifacts

Compiled with the Windows SDK's `dxc.exe` (10.0.26100.0), profiles `vs_6_3` /
`ps_6_3` / `cs_6_3`. The `.cso` files are pinned next to the sources, exactly
like the `.spv` files.

dxc version banner:
`dxcompiler.dll: 1.8 - 1.8.2502.11 (239921522); dxil.dll: 1.8(1.8.2502.11)`

DXIL signing ran automatically: `dxil.dll` sits next to `dxc.exe` and was
picked up from the same directory; every blob is a signed DXBC container.

## 1. Vertex attribute layouts (frozen structs)

### 2D quad pipelines — `Vertex` in src/ui/batcher.zig, 20 bytes

```zig
pub const Vertex = extern struct {
    pos:   [2]f32,   // @0   screen pixels, y-down
    uv:    [2]f32,   // @8   text: (job index, 0) / (job index, 1); solid: zeros
    color: [4]u8,    // @16  sRGB-encoded RGBA
};
```

Input layout (D3D12_INPUT_LAYOUT_DESC, stride 20):

| semantic       | location | DXGI_FORMAT     | offset |
|----------------|----------|-----------------|--------|
| `POSITION`     | 0        | `R32G32_FLOAT`  | 0      |
| `TEXCOORD`     | 0        | `R32G32_FLOAT`  | 8      |
| `COLOR`        | 0        | `R8G8B8A8_UNORM`| 16     |

`R8G8B8A8_UNORM` is converted to normalized float by the hardware, exactly
like the Vulkan `R8G8B8A8_UNORM` vertex attribute; the shader receives
`float4 a_color` either way. Indices stay `u16` (`DXGI_FORMAT_R16_UINT`).

### 3D mesh pipeline — `Vertex` in src/ui/mesh.zig, 20 bytes

`pos: [3]f32 @0, normal: u32 @12, color: u32 @16`. There is NO input layout:
`mesh_vs` declares `StructuredBuffer<MeshVertex>` on SRV t0 (root descriptor)
and pulls vertices by `SV_VertexID` (== fetched index, same as
`gl_VertexIndex` with an index buffer). The HLSL `MeshVertex` struct is
exactly 20 bytes (verified in the DXIL: `$Element Size: 20`, offsets
0/4/8/12/16). `normal` is snorm8-unpacked manually (byte i clamped /127.0,
matching GLSL `unpackSnorm4x8`), `color` is unorm8-unpacked (`/255.0`,
matching `unpackUnorm4x8`).

## 2. Root-binding mapping (per pipeline)

The Vulkan 56-byte push block is
`u_screen @0 (4 f32) | u_output @16 (4 f32) | outlines@32 | jobs@40 | prepared@48 (3 x u64)`.
In D3D12 the scalars travel as **root constants** (`cbuffer b0`), and the
three 64-bit device-address slots are **DEAD** — the tables arrive as
**root descriptors** (`SetGraphicsRootShaderResourceView` etc.). Every
deviation from the Vulkan layout is listed per shader below.

NDC convention (D3D12 backend; SUPERSEDES the old "scalars identical to
Vulkan" claim repeated under §2.1/§3): D3D12 clip space is **y-up** — the
viewport maps `ScreenY = (1-Y)*H/2 + Top`, so NDC -1 is the viewport bottom,
the mirror of Vulkan's positive-height viewport (-1 = top). The backend
therefore pushes `u_screen = (2/w, -2/h, -1, +1)` for the 2D pipelines where
Vulkan pushes `(2/w, 2/h, -1, -1)` (dx12.zig `screenPushConstant`), and
negates the clip-space y row of the mesh camera matrix before upload
(dx12.zig `meshPushConstantsFor`) so the y-up viewport reproduces the
Vulkan-authored image and its CW on-screen winding.

### 2.1 Shared 2D root signature (quad solid + text pipelines, VS and PS)

```text
RootConstants(num32BitConstants=14, b0, space=0)
SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)   // outlines, ByteAddressBuffer
SRV(t1, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)   // prepared, ByteAddressBuffer
SRV(t2, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)   // jobs,     ByteAddressBuffer
```

All six 2D-stage `.cso` files (quad_vs, quad_solid_ps both variants, text_vs,
text_ps both variants) embed this identical serialized signature (RTS0
chunks verified byte-identical — a D3D12 PSO requires stage signatures to
match). Root parameters not used by a given stage are declared anyway so the
PSO has one signature; the backend can bind all three tables once per draw.

Note on the RS grammar: this SDK's dxc parses the root-constant size as
`num32BitConstants=` (not the `num32BitValues=` spelling of the D3D12 docs /
API headers). The wire format is the same; `D3D12_ROOT_PARAMETER1` still uses
`D3D12_ROOT_CONSTANTS::Num32BitValues` — but a `RootConstants(num32BitValues=…)`
string is REJECTED by this dxc.exe with `Unexpected token 'num32BitValues'`.

### 2.2 Mesh pipeline root signature (mesh_vs + mesh_ps)

```text
RootConstants(num32BitConstants=20, b0, space=0)
SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)   // vertex table
```

Deviations from the Vulkan mesh push block (`MeshPushConstants`, 88 bytes:
view_projection @0, params @64, vertices device address @80): the 20 scalars
(bytes 0..79) map 1:1 to the root constants; the 8-byte pointer slot @80 is
dead — the vertex table is SRV t0.

### 2.3 Glyph compute root signature (glyph_cs only)

```text
SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)   // outlines
SRV(t1, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)   // jobs
UAV(u0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)   // prepared
```

The compute shader reads no scalars, so it declares no `b0` root constants
(the Vulkan push block's bytes 0..31 were never read by glyph.comp either).
Dispatch: one workgroup per job, 64 threads per group, `k` strided by 64 —
identical to `local_size_x=64`.

## 3. Per-shader interface

### quad_vs.hlsl → `quad_vs.cso` (vs_6_3, VSMain)

| binding            | register | bytes        | contents                                   |
|--------------------|----------|--------------|--------------------------------------------|
| RootConstants(14)  | b0       | cbuffer @0   | `u_screen` @0, `u_output` @16 (cbuffer size 32 ≤ 56) |
| SRV t0 outlines    | t0       | —            | declared, unused                           |
| SRV t1 prepared    | t1       | —            | declared, unused                           |
| SRV t2 jobs        | t2       | —            | declared, unused                           |

Inputs: `POSITION0 float2`, `TEXCOORD0 float2`, `COLOR0 float4` (UNORM-converted).
Outputs: `TEXCOORD0 float2 v_uv`, `COLOR0 float4 v_color` (linear light),
`SV_Position` = `a_pos * u_screen.xy + u_screen.zw` with z=0, w=1.

Deviation from Vulkan — SUPERSEDED claim: an earlier revision said the
scalars were "identical to Vulkan" (bytes 0..31). The byte layout still is,
but the `u_screen` VALUES differ per backend (see the NDC convention note in
§2): D3D12 pushes `(2/w, -2/h, -1, +1)`, Vulkan `(2/w, 2/h, -1, -1)`. The
push-block pointer slots are gone either way.

### quad_solid_ps.hlsl → `quad_solid_ps.cso`, `quad_solid_ps_srgb.cso` (ps_6_3, PSMain)

Uses no root parameters (no cbuffer member is read; the RS still carries b0 +
t0/t1/t2 for PSO uniformity). Inputs: `TEXCOORD0` (ignored), `COLOR0`.
Output `SV_Target0 = float4(rgb, a)`.

Deviation: the GLSL had no push-constant block in this stage; the HLSL is
the same. See §4 for the SRGB_ENCODE variants.

### text_vs.hlsl → `text_vs.cso` (vs_6_3, VSMain)

| binding            | register | contents |
|--------------------|----------|----------|
| RootConstants(14)  | b0       | `u_screen` @0, `u_output` @16 |
| SRV t2 jobs        | t2       | Job table, byte layout below |

Reads `jobs.Load4(job*32+0)` (rect) and `jobs.Load4(job*32+16)` (range).
`v_range = (range.z, range.y)` = (prepared output base, curve count).

Deviation from Vulkan: the job table was reached via the device address at
push offset 40; here it is root-descriptor SRV t2. No descriptor set / heap
is bound.

### text_ps.hlsl → `text_ps.cso`, `text_ps_srgb.cso` (ps_6_3, PSMain)

| binding            | register | contents |
|--------------------|----------|----------|
| RootConstants(14)  | b0       | cbuffer `float4 u_screen_unused` @0 (occupies the u_screen slot), `float4 u_output` @16 — only `u_output.y` (sharpen k) is read |
| SRV t1 prepared    | t1       | Prepared table, 64-byte stride |

Deviation from Vulkan: the prepared table was reached via the device address
at push offset 48; here it is root-descriptor SRV t1. The shader declares the
u_screen slot as an unused padding member purely to hold u_output's byte
offset at 16 (DXIL confirms `u_output Offset: 16`).

Coverage math (`value`/`roots`/`interval`/`integrate`/`area`/`sharpen`) is a
line-for-line port of quad_text.frag; `mix`→`lerp`, `step` semantics are
identical, so the analytic coverage is numerically identical.

### glyph_cs.hlsl → `glyph_cs.cso` (cs_6_3, CSMain, [numthreads(64,1,1)])

| binding          | register | layout |
|------------------|----------|--------|
| SRV t0 outlines  | t0       | Curve, 48-byte stride: p0@0, p1@8, p2@16, p3@24 (float2), meta@32 (uint4; meta.x = degree) |
| SRV t1 jobs      | t1       | Job, 32-byte stride: rect@0 (float4), range@16 (uint4: first, count, output, pad) |
| UAV u0 prepared  | u0       | Prepared, 64-byte stride: x@0, y@16, bounds@32 (float4), meta@48 (uint4) |

These strides are byte-identical to the std430
`buffer_reference_align=16` GLSL structs, so the CPU-side upload and the
Vulkan compute path share the exact same tables.

Deviation from Vulkan: device addresses at push offsets 32/40/48 become the
three root descriptors above; the push block's scalar half is not bound.

### mesh_vs.hlsl → `mesh_vs.cso` (vs_6_3, VSMain)

| binding             | register | contents |
|---------------------|----------|----------|
| RootConstants(20)   | b0       | `float4x4 u_view_projection` @0 (column-major — core/math `Mat4.c`), `float4 u_params` @64 |
| SRV t0 vertices     | t0       | `StructuredBuffer<MeshVertex>`, stride 20 |

`mul(u_view_projection, pos)` — HLSL's default column-major cbuffer packing
makes this the same math as the GLSL column-major `u_view_projection * vec4`.
The matrix is reverse-Z and authored for Vulkan's y-down clip space
(`perspectiveReverseZ` negates y). SUPERSEDED claim: an earlier revision
said the matrix "is produced by the CPU and passes through unchanged, so the
D3D12 backend needs no matrix fixup". D3D12's y-up clip space needs one
fixup: the backend negates the clip-space y row before upload (dx12.zig
`meshPushConstantsFor`), which reproduces the Vulkan image and keeps the
on-screen winding clockwise for the CW-front cull state. World-space
lighting is unaffected.
No vertex input layout (see §1).

Uses no root parameters. Output `SV_Target0 = float4(rgb, a)`.

## 4. The SRGB_ENCODE variants (specialization constant 0)

GLSL's `layout(constant_id=0) const int ENCODE` becomes a compile-time
`#define`. Every fragment shader is compiled twice; the default build is
passthrough (linear light out), `-D SRGB_ENCODE=1` applies the sRGB OETF in
the shader for a legacy UNORM swapchain:

| source            | passthrough .cso      | srgb-encode .cso            |
|-------------------|-----------------------|-----------------------------|
| quad_solid_ps.hlsl| quad_solid_ps.cso     | quad_solid_ps_srgb.cso      |
| text_ps.hlsl      | text_ps.cso           | text_ps_srgb.cso            |
| mesh_ps.hlsl      | mesh_ps.cso           | mesh_ps_srgb.cso            |

Blending contract is unchanged: vertex stages emit linear light; the
passthrough variants rely on the attachment format (hardware `_SRGB` OETF or
scRGB float). A D3D12 SDR UNORM swapchain must select the `_srgb` variants.

HDR note (decision deferred to the backend agent): D3D12 has no `_SRGB`
counterpart for `R16G16B16A16`; the HDR path picks between a `B8G8R8A8_UNORM`
SDR swapchain (with the `_srgb` shader variants) and an scRGB
`R16G16B16A16_FLOAT` swapchain (passthrough variants, linear light stored
directly, values above 1.0 legal). The shaders themselves are identical in
both cases apart from the prebuilt `SRGB_ENCODE` define.

## 5. Exact dxc command lines

Run from `src/gpu/shaders/` with
`C:/Program Files (x86)/Windows Kits/10/bin/10.0.26100.0/x64` on `PATH` so
`dxil.dll` is found for signing:

```text
dxc -T vs_6_3 -E VSMain -Fo quad_vs.cso            quad_vs.hlsl
dxc -T vs_6_3 -E VSMain -Fo text_vs.cso            text_vs.hlsl
dxc -T vs_6_3 -E VSMain -Fo mesh_vs.cso            mesh_vs.hlsl
dxc -T cs_6_3 -E CSMain -Fo glyph_cs.cso           glyph_cs.hlsl
dxc -T ps_6_3 -E PSMain -Fo quad_solid_ps.cso      quad_solid_ps.hlsl
dxc -T ps_6_3 -E PSMain -D SRGB_ENCODE=1 -Fo quad_solid_ps_srgb.cso quad_solid_ps.hlsl
dxc -T ps_6_3 -E PSMain -Fo text_ps.cso            text_ps.hlsl
dxc -T ps_6_3 -E PSMain -D SRGB_ENCODE=1 -Fo text_ps_srgb.cso       text_ps.hlsl
dxc -T ps_6_3 -E PSMain -Fo mesh_ps.cso            mesh_ps.hlsl
dxc -T ps_6_3 -E PSMain -D SRGB_ENCODE=1 -Fo mesh_ps_srgb.cso       mesh_ps.hlsl
```

All ten compiles exited 0 with no diagnostics. The serialized root signature
(RTS0) is embedded in every blob and is byte-identical across the stages of
each pipeline, so the backend can call `ID3D12Device::CreateRootSignature`
directly on the RTS0 blob (or rebuild it from §2's grammar — the parameters
match).

## 6. Notes for the D3D12 backend agent

- One `b0` root-constant block per pipeline: set with
  `SetGraphicsRoot32BitConstants` (count 14 for 2D, 20 for mesh). The 2D
  block's bytes 32..55 (the three Vulkan pointer slots) are never read by
  the D3D12 shaders and need not be written, but pushing all 14 values keeps
  the CPU packer identical to the Vulkan path.
- SUPERSEDED by the shipped backend (2026-09-12): root signatures containing
  SRV/UAV ROOT DESCRIPTORS are rejected by this machine's D3D12 runtime at
  `CreateRootSignature` (E_NOINTERFACE; standalone C probes on RTX 5070 and
  WARP, all shape/flag variants). The shipped backend binds the three buffers
  as DESCRIPTOR TABLES out of one shader-visible CBV/SRV/UAV heap —
  `SetGraphicsRootDescriptorTable` / `SetComputeRootDescriptorTable` with
  heap-start + slot offsets, at the same t0/t1/t2/u0 registers. Raw and
  structured SRV views additionally require the buffer to live in a DEFAULT
  heap with ALLOW_UNORDERED_ACCESS (an UPLOAD-heap raw view poisons the
  device), so outlines/mesh-vertices/jobs are DEFAULT-placed and staged with
  `CopyBufferRegion`. Known issues: §7.
- The text pipeline's VS reads jobs (t2) and PS reads prepared (t1); outlines
  (t0) is bound for signature uniformity only.
- `glyph_cs` dispatch: `Dispatch(jobs.count, 1, 1)`, threadgroup 64.
- The 2D pipelines need no vertex binding for the mesh pass and vice versa —
  the two root signatures are separate PSO-level signatures (14+3 vs 20+1
  root params), mirroring the split Vulkan push blocks.

## 7. Known issues and open work (2026-09-12; reviewed 2026-11-16)

Ordered by how much they matter, not by when they were found. Every "verified
on this host" claim means Windows 11 build 26200, RTX 5070 (driver 32.0.16.1664)
and/or WARP — nothing else has ever run this backend.

1. **Input→submit latency has no steady-state regression on this host.**
   A ReleaseFast 1800-frame typing smoke filled the 120-sample window:
   frame p99 1.18ms, input-process→submit p99 1.43ms, `n=120`
   (Windows 11 26200, RTX 5070). The earlier 5.84–6.01ms result used only
   `n=19`, so its p99 was the cold-start maximum; a component probe put the
   first-frame wall cost at 5.56ms while renderer record/submit work stayed
   sub-millisecond. No submit-path fix was justified by the evidence. Repeat
   the full-window measurement on another driver before generalizing.
2. **Present timing is wired but not consistently supplied by this runtime.**
   After `Present`, the backend records DXGI's `GetLastPresentCount` with the
   successful submit timestamp, then polls `IDXGISwapChainMedia::
   GetFrameStatisticsMedia` when QI succeeds and falls back to
   `IDXGISwapChain::GetFrameStatistics`. Accepted samples are exposed as
   `photon_measured p99=...`; all other frames retain the explicitly labeled
   vblank estimate. On this FLIP_DISCARD swapchain the media QI was refused;
   base statistics returned DISJOINT or zeroed counters in normal and
   `NITRO_D3D12_VSYNC=1` probes, although one file smoke accepted one sample
   (`10.68ms`, `n=1`). A stable display-side measurement still needs a
   compositor/PresentMon ETW proof on a host that supplies the statistics.
3. **Debug layer not installed on this host.** `D3D12GetDebugInterface`
   returns 0x887a002d ("Graphics Tools" optional feature absent). All runtime
   debugging was done without validation message text — the same class of
   proof as running Vulkan without validation layers. Install Graphics Tools
   with administrator rights and re-run the smokes before trusting any future
   "validation clean" claim.
4. **Root descriptors rejected by this machine's runtime** (the reason the
   Vulkan bindless-by-device-address design maps to descriptor tables here).
   E_NOINTERFACE at `CreateRootSignature`, machine-specific and unexplained.
   Unverified on any other machine. If a different Windows host accepts them,
   the tables design still works — no action required, only a lost
   micro-optimization. If a FUTURE driver version rejects descriptor tables
   instead, there is no third binding form in the code.
5. **Frame pacing / idle skipping is code-shared but not interactively
   benchmarked on D3D12.** The scripted `--frames` path intentionally
   disables pacing and idle skipping. `NITRO_D3D12_VSYNC=1` exercised the
   waitable-object SyncInterval-1 mode for 300 frames: frame p50 4.16ms,
   p99 4.51ms at the reported 240Hz. The default path is SyncInterval 0 +
   ALLOW_TEARING with MaxFrameLatency 1; tearing-off degrades to plain vsync,
   never to a MAILBOX replacement. A long interactive Windows session and
   behavior on displays without tearing support remain open.
6. **Resize path is verified once; DPI behavior remains open.** The smoke
   `run --frames 400 --script "wait:30|resize:900x600|wait:120"
   --capture resize_capture.png` rebuilt the swapchain and produced a
   900x600 capture. It measured frame p99 1.85ms and max 9.49ms; the one
   resize rebuild stutter is within the allowed exception. Per-monitor-DPI
   (`HIGH_PIXEL_DENSITY`) behavior on Windows still needs a real display.
7. **HDR display-side proof missing** (same debt as the Vulkan port): the
   negotiation, colour space and `SetHDRMetaData` run, but both displays here
   stayed in SDR mode. Additionally, `--hdr auto` on an SDR desktop negotiates
   scRGB and lets DWM tone-map — visually unverified (over-bright expected,
   same caveat as the Vulkan auto path). HDR10/PQ remains deliberately not a
   direct path (hardware blending would run in PQ space).
8. **IME (risk #9) unverified on Windows.** SDL text-event plumbing is
   compiled, but Windows IME (TSF) composition, candidate-window positioning
   and dead keys have never been exercised. This is where hand-rolled editors
   quietly rot — same standing mitigation as the fcitx5 item.
9. **Credential privacy is weaker on Windows.** The auth store's
   `privatePermissions()` returns `.default_file` on Windows (the mode-0600
   guarantee is a POSIX mode bit). A Windows port should restrict the ACL
   (owner-only DACL) or document the difference loudly. Unrestricted-until-
   someone-notices is not a security posture.
10. **Dynamic grammar packs and LSP unverified on Windows.** Runtime-dlopen'd
    tree-sitter grammars resolve to `%LOCALAPPDATA%\nitro\tree-sitter\*.dll`
    and degrade to plain text when missing (C, C++, Python, Scheme, and Clojure
    highlighting are compiled in and work without DLLs); `tools/lsp/install.sh`
    is bash; no Windows language server has been driven through `lsp-check`.
11. **AI streaming + persistence is only partially exercised on D3D12.**
    `--edit "replace dx12 line" --edit-all --edit-decisions ar` ran 1600
    frames and committed its reviewed hunk (`accepted=1`, arena growth 0).
    A file-backed `--save-frame` smoke completed with `explicit_saves=1` and
    read the saved bytes back. The offline `--stream` GPU smoke rendered its
    18-byte reveal but intentionally ended before commit; the headless
    `morph`, `ghost`, and `stream` invariants pass. External-write follow,
    WAL recovery, and a live sidecar/provider request still need a dedicated
    Windows run.
12. **Maintenance debt: hand-pinned COM declarations.** On this host,
    out-of-process translate-c crashed translating d3d12.h (access violation,
    observed with Zig 0.16.0; SDL3 headers translated fine), so dx12.zig
    carries a hand-pinned namespace of ~600 declarations with hand-verified
    GUIDs and vtables. Adding a new D3D12/DXGI API means extending that
    namespace manually and checking every struct layout against the SDK
    headers on disk. Re-test on the current 0.17.0 toolchain (and any later
    Zig) before regenerating the namespace from @cImport; until then it stays
    hand-pinned.
13. **Test coverage gap on Windows.** 33 tests skip on Windows (POSIX mode
    bits, `/bin/cat` spawn, symlink refusal). None of them have Windows-
    equivalent replacements: file-permission semantics, symlink handling and
    the cross-platform spawn path are untested there. A Linux-hosted GNU-ABI
    cross-build now type-checks and links both executables, but a Windows CI
    host is still required to execute `zig build test` for the D3D12 tree.
14. **Windows ConPTY runtime verification is still pending.** The Windows
    adapter (`src/editor/terminal_runtime_windows.zig`) owns a nonblocking
    ConPTY session behind the same adapter contract, and the Windows build
    cross-compiles it. Actual terminal I/O, resize and teardown have not run
    on Windows hardware; see GOAL.md → Verification debt.

## Document image pipeline (2026-09-17)

`image_ps.hlsl` reads packed RGBA8 pixels from a raw SRV at `t3`: two u32
width/height values followed by pixels. The backend's shared 2D root signature
now includes a fourth SRV table at root parameter 4. Existing text/solid stages
use the original registers unchanged; the image stage uses the extra table.
Each frame slot has fixed 16 MiB staging/default buffers and caches the image
identity, so unchanged pages need no CPU or GPU upload. Copies transition from
COPY_DEST to PIXEL_SHADER_RESOURCE and decay at the submission boundary.
Bilinear interpolation and blending use linear light; SDR/HDR output follows
the existing encoding contract. The frozen 20-byte vertex uses normalized UVs.

Pinned DXIL generated with Microsoft's Linux DXC `v1.8.2505.1`:

```sh
dxc -T ps_6_3 -E PSMain -Fo image_ps.cso image_ps.hlsl
dxc -T ps_6_3 -E PSMain -D SRGB_ENCODE=1 -Fo image_ps_srgb.cso image_ps.hlsl
```

The Windows cross-build verifies types/linkage; PDF/image runtime validation
still needs a Windows host with Poppler available on PATH.

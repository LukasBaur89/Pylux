#pragma once

// Motion-compensated frame generation for the libplacebo Vulkan backend.
//
// This is a clean-room port of the optical flow used by the Android Vulkan
// renderer and the Windows D3D11/D3D12 and macOS Metal renderers: a dense
// inverse search pyramid (in the spirit of Kroeger et al., ECCV 2016) deep
// enough for its coarsest level to be a few dozen texels wide, a median and
// agreement pass over the finest field, and a symmetric warp with an
// occlusion-weighted fallback to a plain cross-dissolve.
//
// Everything runs through libplacebo's own `pl_dispatch` rather than raw
// Vulkan, so texture allocation, descriptor management, pipeline caching and
// image barrier tracking are handled by libplacebo. The pipelines land in the
// same `pl_cache` the renderer already persists to disk, so the shaders are
// only compiled once per machine rather than once per session.
//
// The module owns nothing but its own textures. It never touches the
// swapchain, the renderer, or any global renderer state, so a session that
// never calls `fg_create` is bit-for-bit unaffected by its presence.

#include <libplacebo/gpu.h>
#include <libplacebo/dispatch.h>
#include <libplacebo/renderer.h>

struct FgContext;

// Allocates the generator. Returns nullptr if `gpu` cannot support it, in
// which case the caller must fall back to presenting real frames only.
FgContext *fg_create(pl_gpu gpu);

// Releases every texture and the dispatch object. Safe with a null pointer or
// a null target. Must run before the pl_vulkan that owns `gpu` is destroyed.
void fg_destroy(FgContext **fg);

// Sizes the generator for a given output resolution. Cheap and idempotent when
// the size is unchanged; on an actual change every texture is rebuilt and the
// frame history is dropped. Returns false if allocation failed, after which
// the context is permanently inert and the caller must present real frames.
bool fg_ensure(FgContext *fg, int w, int h);

// The texture the next real frame must be rendered into. Null when the context
// is not ready. The caller renders into it and then calls `fg_commit`.
pl_tex fg_write_target(FgContext *fg);

// Publishes the texture returned by the previous `fg_write_target` as the
// newest real frame and rotates the ring.
void fg_commit(FgContext *fg);

// The newest committed real frame, or null when none has been committed.
pl_tex fg_latest(const FgContext *fg);

// The renderer the finished frame must be copied onto the swapchain with.
//
// Deliberately not the session's renderer. That copy needs none of the tone
// mapping the real frame was already given, and a pl_render_image without
// `peak_detect_params` resets the HDR peak state its renderer is holding. On a
// shared renderer that would wipe, once per presented frame, exactly what the
// real frame just measured, and the tone curve would never settle.
pl_renderer fg_present_renderer(const FgContext *fg);

// Whether two consecutive real frames are available, i.e. whether
// `fg_interpolate` can produce anything.
bool fg_can_interpolate(const FgContext *fg);

// Runs the flow and warp passes for `phase` in (0,1), where 0 is the older
// frame and 1 the newer one. Returns the texture holding the synthetic frame,
// or null on failure, in which case the caller must present a real frame.
pl_tex fg_interpolate(FgContext *fg, float phase);

// Forgets the stored frames without freeing anything. Used when the stream is
// discontinuous (resize, seek, resume) and blending across the gap would show
// a visible smear.
void fg_reset_history(FgContext *fg);

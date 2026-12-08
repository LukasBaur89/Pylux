#include "placebo_framegen.h"

#include <libplacebo/shaders/custom.h>

#include <cstdint>
#include <initializer_list>
#include <string>
#include <utility>

// Provided by placebo_jni.cpp.
void LogCallbackFunction(void*, enum pl_log_level level, const char* msg);

namespace {

// Level 0 runs at output/kBaseDiv, coarser levels halve again. Lowering this to
// 2 sharpens fine or slow motion at roughly four times the flow-stage cost.
constexpr int kBaseDiv   = 4;
constexpr int kLocalSize = 8;

// The pyramid halves until its coarsest level is no wider than this, which is
// what decides how far the search can follow: a few texels there are a tenth
// of the picture, the size of a brisk camera turn between two frames of a
// 30 fps stream. Three levels stopped at a sixteenth of the output, about 30 px
// at 1080p, and everything faster than that was left to a cross-dissolve.
constexpr int kCoarsestWidth = 32;
constexpr int kMaxLevels     = 7;

// Gauss-Newton iterations. The finest level only refines what the coarser
// ones already found and costs four times the next one, so it gets fewer.
constexpr int kItersCoarse = 6;
constexpr int kItersFinest = 4;

// Warp tuning. Identical to the Android Vulkan, Windows D3D11/D3D12 and Metal
// renderers so that a stream looks the same on all of them.
constexpr float kOccLo   = 0.07f;
constexpr float kOccHi   = 0.30f;
constexpr float kMaxFlow = 0.12f;

// Where the neighbourhood of a flow vector disagreeing with its median starts
// to hand the pixel back to a cross-dissolve, and where it has, in level-0
// texels, 3 and 12 output pixels. Looser lets wrong vectors in fences and
// rails tear the picture; tighter ghosts the edges of every moving object.
// See kBodyRefine.
constexpr float kConsLo = 0.75f;
constexpr float kConsHi = 3.0f;

constexpr int kMaxInputs = 4;
constexpr int kMaxVars   = 4;

// 6175: what to show where the flow cannot be trusted. The cross-dissolve of
// two real frames is a double exposure, and during a fast camera pan that is
// what a viewer reads as "pixel errors": edges doubled, fences and rails
// smeared. Snapping to the nearer of the two frames instead keeps those
// regions at stream rate (60 Hz) and leaves no ghost. 1 = snap (default),
// 0 = the original dissolve.
int g_fgSnapFallback = 1;

inline int div_up(int n, int d)  { return (n + d - 1) / d; }
inline int half_up(int n)        { return n > 1 ? (n + 1) / 2 : 1; }

void fg_log(enum pl_log_level level, const std::string &msg)
{
    LogCallbackFunction(nullptr, level, ("[FrameGen] " + msg).c_str());
}

// ---------------------------------------------------------------- shaders --
//
// Every body is appended into main() of a generated compute shader.
// pl_shader_custom emits `#define <name> <internal ident>` for each descriptor
// and variable, so the names below refer to the bindings set up in fg_dispatch.
//
// Bounds are tested with an if rather than an early return: the body is not
// necessarily the last statement libplacebo emits into main().

// RGB colour -> scalar luma, with bilinear minification down to level 0.
const char *kBodyLuma = R"(
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    if (p.x < int(fgSize.x) && p.y < int(fgSize.y)) {
        vec2 uv = (vec2(p) + 0.5) / fgSize;
        vec3 c = textureLod(fgSrc0, uv, 0.0).rgb;
        imageStore(fgOut, p, vec4(dot(c, vec3(0.299, 0.587, 0.114)), 0.0, 0.0, 0.0));
    }
)";

// Halve a luma level. The linear sampler performs the box average.
const char *kBodyDown = R"(
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    if (p.x < int(fgSize.x) && p.y < int(fgSize.y)) {
        vec2 uv = (vec2(p) + 0.5) / fgSize;
        imageStore(fgOut, p, vec4(textureLod(fgSrc0, uv, 0.0).r, 0.0, 0.0, 0.0));
    }
)";

// Per-texel spatial gradient of the reference luma, in texel units so that the
// inverse-search solve stays well conditioned.
const char *kBodyGrad = R"(
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    if (p.x < int(fgSize.x) && p.y < int(fgSize.y)) {
        vec2 ts = 1.0 / fgSize;
        vec2 uv = (vec2(p) + 0.5) * ts;
        float lx1 = textureLod(fgSrc0, uv + vec2(ts.x, 0.0), 0.0).r;
        float lx0 = textureLod(fgSrc0, uv - vec2(ts.x, 0.0), 0.0).r;
        float ly1 = textureLod(fgSrc0, uv + vec2(0.0, ts.y), 0.0).r;
        float ly0 = textureLod(fgSrc0, uv - vec2(0.0, ts.y), 0.0).r;
        imageStore(fgOut, p, vec4(0.5 * (lx1 - lx0), 0.5 * (ly1 - ly0), 0.0, 0.0));
    }
)";

// Dense inverse search at one pyramid level, curr -> prev. A windowed
// Gauss-Newton solve against the reference structure tensor, with Levenberg
// damping and per-iteration and total displacement clamps. Displacement is
// texel units internally and stored as normalised UV so it carries across
// levels unchanged. .z is left at one for kBodyRefine to fill in.
//
// A flat patch has nothing to match, so it keeps the coarser level's answer,
// which looked at enough of the surroundings to have one. Setting it to zero
// instead holds the inside of every untextured surface still while its edges
// move, and the warp tears it apart where the two meet.
//
// fgStatic asks, at the finest level, whether standing still explains the
// patch better than the motion found. That is an overlay the scene moves
// behind, a HUD or a subtitle, which the motion of everything around it would
// otherwise drag along.
const char *kBodyLk = R"(
    const int   kRadius    = 2;      // 5x5 support
    const float kMaxStep   = 1.5;    // texels per Gauss-Newton iteration
    const float kMaxUv     = 0.20;   // total displacement cap, fraction of size
    const float kFlatScale = 60.0;   // gradient energy -> flatness
    const float kFlatFloor = 0.04;   // below this the texel counts as flat
    const float kStillEps  = 0.004;  // margin standing still has to win by

    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    if (p.x < int(fgSize.x) && p.y < int(fgSize.y)) {
        vec2 dim = fgSize;
        vec2 ts  = 1.0 / dim;
        vec2 uv  = (vec2(p) + 0.5) * ts;

        vec2 d = vec2(0.0); // texel units
        if (fgHasInit > 0.5)
            d = textureLod(fgSrc3, uv, 0.0).xy * dim;
        vec2 guess = d;

        // Structure tensor of the reference, constant across iterations.
        float A11 = 0.0, A12 = 0.0, A22 = 0.0;
        for (int dy = -kRadius; dy <= kRadius; ++dy) {
            for (int dx = -kRadius; dx <= kRadius; ++dx) {
                vec2 g = textureLod(fgSrc2, uv + vec2(dx, dy) * ts, 0.0).xy;
                A11 += g.x * g.x;
                A12 += g.x * g.y;
                A22 += g.y * g.y;
            }
        }
        float invN = 1.0 / float((2 * kRadius + 1) * (2 * kRadius + 1));
        A11 *= invN; A12 *= invN; A22 *= invN;

        float tr   = A11 + A22;
        bool  isFlat = tr * kFlatScale < kFlatFloor;

        // Levenberg damping keeps the solve stable under the aperture problem.
        float reg = 2.0e-4 + 0.10 * tr;
        float a11 = A11 + reg, a22 = A22 + reg;
        float det = a11 * a22 - A12 * A12;

        // Mean absolute residual of the patch at the motion found, and with no
        // motion at all, both taken on the last iteration.
        float resMoved = 0.0;
        float resStill = 0.0;
        if (det > 1.0e-8) {
            vec2 cap = kMaxUv * dim;
            int iters = int(fgIters);
            for (int it = 0; it < iters; ++it) {
                bool last = it == iters - 1;
                float b1 = 0.0, b2 = 0.0;
                for (int dy = -kRadius; dy <= kRadius; ++dy) {
                    for (int dx = -kRadius; dx <= kRadius; ++dx) {
                        vec2 ouv = uv + vec2(dx, dy) * ts;
                        vec2 g = textureLod(fgSrc2, ouv, 0.0).xy;
                        float r = textureLod(fgSrc0, ouv, 0.0).r;
                        float m = textureLod(fgSrc1, ouv + d * ts, 0.0).r;
                        float e = m - r;
                        b1 += g.x * e;
                        b2 += g.y * e;
                        if (last) {
                            resMoved += abs(e);
                            if (fgStatic > 0.5)
                                resStill += abs(textureLod(fgSrc1, ouv, 0.0).r - r);
                        }
                    }
                }
                b1 *= invN; b2 *= invN;
                // delta = -A_damped^-1 b
                vec2 delta = -vec2(a22 * b1 - A12 * b2,
                                   a11 * b2 - A12 * b1) / det;
                delta = clamp(delta, vec2(-kMaxStep), vec2(kMaxStep));
                d += delta;
                d = clamp(d, -cap, cap);
            }
        }

        if (isFlat)
            d = guess;
        else if (fgStatic > 0.5 && resStill * invN + kStillEps < resMoved * invN)
            d = vec2(0.0);

        imageStore(fgOut, p, vec4(d / dim, 1.0, 0.0));
    }
)";

// One pass over the finest flow before the warp reads it: the per-component
// median of each 3x3 neighbourhood, which removes the lone vectors a search
// locked onto the wrong repeat of a pattern, and in .z how far that
// neighbourhood strays from its median, which is how the warp knows where the
// field cannot be trusted. Wrong vectors in fences, rails and foliage show it,
// and so do the borders between two motions; a smooth field does not. The
// median of nine is the usual nineteen-exchange network, run on both
// components at once by min and max.
const char *kBodyRefine = R"(
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    if (p.x < int(fgSize.x) && p.y < int(fgSize.y)) {
        vec2 ts = 1.0 / fgSize;
        vec2 uv = (vec2(p) + 0.5) * ts;

        vec2 v0 = textureLod(fgSrc0, uv + vec2(-1.0, -1.0) * ts, 0.0).xy;
        vec2 v1 = textureLod(fgSrc0, uv + vec2( 0.0, -1.0) * ts, 0.0).xy;
        vec2 v2 = textureLod(fgSrc0, uv + vec2( 1.0, -1.0) * ts, 0.0).xy;
        vec2 v3 = textureLod(fgSrc0, uv + vec2(-1.0,  0.0) * ts, 0.0).xy;
        vec2 v4 = textureLod(fgSrc0, uv,                         0.0).xy;
        vec2 v5 = textureLod(fgSrc0, uv + vec2( 1.0,  0.0) * ts, 0.0).xy;
        vec2 v6 = textureLod(fgSrc0, uv + vec2(-1.0,  1.0) * ts, 0.0).xy;
        vec2 v7 = textureLod(fgSrc0, uv + vec2( 0.0,  1.0) * ts, 0.0).xy;
        vec2 v8 = textureLod(fgSrc0, uv + vec2( 1.0,  1.0) * ts, 0.0).xy;

        vec2 s0 = v0, s1 = v1, s2 = v2, s3 = v3, s4 = v4, s5 = v5, s6 = v6, s7 = v7, s8 = v8, t;
        t = min(s1, s2); s2 = max(s1, s2); s1 = t;
        t = min(s4, s5); s5 = max(s4, s5); s4 = t;
        t = min(s7, s8); s8 = max(s7, s8); s7 = t;
        t = min(s0, s1); s1 = max(s0, s1); s0 = t;
        t = min(s3, s4); s4 = max(s3, s4); s3 = t;
        t = min(s6, s7); s7 = max(s6, s7); s6 = t;
        t = min(s1, s2); s2 = max(s1, s2); s1 = t;
        t = min(s4, s5); s5 = max(s4, s5); s4 = t;
        t = min(s7, s8); s8 = max(s7, s8); s7 = t;
        t = min(s0, s3); s3 = max(s0, s3); s0 = t;
        t = min(s5, s8); s8 = max(s5, s8); s5 = t;
        t = min(s4, s7); s7 = max(s4, s7); s4 = t;
        t = min(s3, s6); s6 = max(s3, s6); s3 = t;
        t = min(s1, s4); s4 = max(s1, s4); s1 = t;
        t = min(s2, s5); s5 = max(s2, s5); s2 = t;
        t = min(s4, s7); s7 = max(s4, s7); s4 = t;
        t = min(s4, s2); s2 = max(s4, s2); s4 = t;
        t = min(s6, s4); s4 = max(s6, s4); s6 = t;
        t = min(s4, s2); s2 = max(s4, s2); s4 = t;
        vec2 med = s4;

        float dev = 0.0;
        dev = max(dev, length((v0 - med) * fgSize));
        dev = max(dev, length((v1 - med) * fgSize));
        dev = max(dev, length((v2 - med) * fgSize));
        dev = max(dev, length((v3 - med) * fgSize));
        dev = max(dev, length((v4 - med) * fgSize));
        dev = max(dev, length((v5 - med) * fgSize));
        dev = max(dev, length((v6 - med) * fgSize));
        dev = max(dev, length((v7 - med) * fgSize));
        dev = max(dev, length((v8 - med) * fgSize));

        imageStore(fgOut, p, vec4(med, 1.0 - smoothstep(fgCons.x, fgCons.y, dev), 0.0));
    }
)";

// Symmetric motion-compensated warp with an occlusion-weighted blend, at full
// output resolution. fgSrc2 is the refined flow: .xy the curr -> prev
// displacement in UV and .z how far its neighbourhood can be trusted.
//
// For an output pixel at uv and phase t, the matching curr sample sits at
// uv-(1-t)*d and the prev sample at uv+t*d, blended by time. Where the two
// candidates disagree, or the field around them does, the result decays to a
// plain temporal cross-dissolve so unreliable regions fade instead of tearing.
//
// The field is laid out on the newer frame, so it is read a second time where
// this pixel's content sits in that frame. Read only at the output pixel it
// puts the border between two motions where the pixel is rather than where the
// border is, and a moving object is drawn with its background's motion along
// its edge.
const char *kBodyWarp = R"(
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    if (p.x < int(fgSize.x) && p.y < int(fgSize.y)) {
        vec2 uv = (vec2(p) + 0.5) / fgSize;
        float t = fgPhase;
        vec2 d  = clamp(textureLod(fgSrc2, uv, 0.0).xy, vec2(-fgWarp.z), vec2(fgWarp.z));
        vec4 fl = textureLod(fgSrc2, uv - (1.0 - t) * d, 0.0);
        d = clamp(fl.xy, vec2(-fgWarp.z), vec2(fgWarp.z));
        float conf = clamp(fl.z, 0.0, 1.0);

        // Motion-compensated candidates.
        vec3 candCurr = textureLod(fgSrc1, uv - (1.0 - t) * d, 0.0).rgb;
        vec3 candPrev = textureLod(fgSrc0, uv + t * d, 0.0).rgb;
        vec3 motion = mix(candPrev, candCurr, t);

        // Candidates disagreeing means unreliable, so back off to the dissolve.
        float lp = dot(candPrev, vec3(0.299, 0.587, 0.114));
        float lc = dot(candCurr, vec3(0.299, 0.587, 0.114));
        float occ = smoothstep(fgWarp.x, fgWarp.y, abs(lp - lc));

        // The safe fallback, a plain temporal cross-dissolve, weighs in only
        // where the candidates disagree or the field around this pixel does.
        // Everywhere else its weight is zero, so it is not read there, which is
        // most of the picture and half of the colour reads of this pass.
        vec3 result = motion;
        if (occ > 0.0 || conf < 1.0) {
            vec3 basePrev = textureLod(fgSrc0, uv, 0.0).rgb;
            vec3 baseCurr = textureLod(fgSrc1, uv, 0.0).rgb;
            // fgWarp.w selects the unreliable-area fallback: 1 = nearest frame
            // (no ghost, region updates at stream rate), 0 = cross-dissolve.
            vec3 xfade = (fgWarp.w > 0.5) ? ((t < 0.5) ? basePrev : baseCurr)
                                          : mix(basePrev, baseCurr, t);
            vec3 reliable = mix(motion, xfade, occ);
            result = mix(xfade, reliable, conf);
        }
        imageStore(fgOut, p, vec4(result, 1.0));
    }
)";

} // namespace

// ------------------------------------------------------------------ state --

struct FgContext {
    pl_gpu      gpu = nullptr;
    pl_dispatch dp  = nullptr;

    // Used only for the copy onto the swapchain. See fg_present_renderer.
    pl_renderer rr = nullptr;

    pl_fmt fmt = nullptr; // one format for every intermediate, see fg_create

    int w = 0, h = 0;

    // Ring of real frames. `write` is the slot the next real frame goes into,
    // so the newest committed frame is the other one.
    pl_tex color[2] = {nullptr, nullptr};
    int    write    = 0;
    int    have     = 0;

    pl_tex interp = nullptr;

    // How many of the arrays below are in use, settled by fg_ensure from the size.
    int    levels = 0;
    int    lw[kMaxLevels] = {0};
    int    lh[kMaxLevels] = {0};
    pl_tex lumaPrev[kMaxLevels]     = {nullptr};
    pl_tex lumaCurr[kMaxLevels]     = {nullptr};
    pl_tex grad[kMaxLevels]         = {nullptr};
    pl_tex flow[kMaxLevels]         = {nullptr};
    // Only two of these are allocated. flowInit[0] is where kBodyRefine leaves
    // the field the warp reads, and the coarsest level's is the guess its search
    // binds and never reads, see fg_ensure. The finer searches start from the
    // coarser level's flow[] directly.
    pl_tex flowInit[kMaxLevels]     = {nullptr};

    // Whether flow[] still describes the pair now in color[]. The flow depends
    // only on that pair and not on the phase, so a second synthetic frame from
    // the same pair reuses it and runs the warp alone. A display between one
    // and a half and twice the stream rate asks for exactly that, taking three
    // frames from every two it is sent. Cleared wherever the pair can change.
    bool flowValid = false;

    // Which real frame each slot of color[] holds, numbered from one as they
    // are committed, and which frame the pyramid now in lumaCurr[] was built
    // from. The older frame of a pair is the newer one of the pair before it,
    // so its pyramid is normally there already and the next flow takes it over
    // instead of building it again; a frame that went by without a flow, or a
    // dropped history, leaves the numbers apart. Zero is no frame.
    uint64_t frames = 0;
    uint64_t slotFrame[2] = {0, 0};
    uint64_t pyramidFrame = 0;

    // Set after any allocation or dispatch failure. The context then stays
    // inert for the rest of the session and the caller shows real frames.
    bool unavailable = false;
};

namespace {

struct FgInput {
    pl_tex tex;
};

// Runs one compute pass. Inputs are bound as fgSrc0..fgSrc3 and the output as
// fgOut; libplacebo allocates the descriptors, tracks the image barriers and
// caches the compiled pipeline.
bool fg_dispatch(FgContext *fg,
                 const char *description,
                 const char *body,
                 const FgInput *inputs, int num_inputs,
                 pl_tex out,
                 const struct pl_shader_var *vars, int num_vars)
{
    if (!out || num_inputs > kMaxInputs || num_vars > kMaxVars)
        return false;

    static const char *kInputNames[kMaxInputs] = {
        "fgSrc0", "fgSrc1", "fgSrc2", "fgSrc3",
    };

    pl_shader sh = pl_dispatch_begin(fg->dp);

    struct pl_shader_desc descs[kMaxInputs + 1] = {};
    int nd = 0;
    for (int i = 0; i < num_inputs; i++) {
        if (!inputs[i].tex) {
            pl_dispatch_abort(fg->dp, &sh);
            return false;
        }
        descs[nd].desc.name         = kInputNames[i];
        descs[nd].desc.type         = PL_DESC_SAMPLED_TEX;
        descs[nd].binding.object    = inputs[i].tex;
        descs[nd].binding.sample_mode  = PL_TEX_SAMPLE_LINEAR;
        descs[nd].binding.address_mode = PL_TEX_ADDRESS_CLAMP;
        nd++;
    }

    descs[nd].desc.name      = "fgOut";
    descs[nd].desc.type      = PL_DESC_STORAGE_IMG;
    descs[nd].desc.access    = PL_DESC_ACCESS_WRITEONLY;
    descs[nd].binding.object = out;
    nd++;

    // Every body needs the output dimensions. Passing them explicitly rather
    // than calling imageSize() avoids depending on the format qualifier that
    // libplacebo derives for the storage image.
    const float size[2] = { (float) out->params.w, (float) out->params.h };

    struct pl_shader_var allVars[kMaxVars + 1] = {};
    allVars[0].var  = pl_var_vec2("fgSize");
    allVars[0].data = size;
    allVars[0].dynamic = true;
    for (int i = 0; i < num_vars; i++)
        allVars[i + 1] = vars[i];

    struct pl_custom_shader custom = {};
    custom.description    = description;
    custom.body           = body;
    custom.input          = PL_SHADER_SIG_NONE;
    custom.output         = PL_SHADER_SIG_NONE;
    custom.descriptors    = descs;
    custom.num_descriptors = nd;
    custom.variables      = allVars;
    custom.num_variables  = num_vars + 1;
    custom.compute        = true;
    custom.compute_group_size[0] = kLocalSize;
    custom.compute_group_size[1] = kLocalSize;

    if (!pl_shader_custom(sh, &custom)) {
        pl_dispatch_abort(fg->dp, &sh);
        return false;
    }

    struct pl_dispatch_compute_params params = {};
    params.shader = &sh;
    params.dispatch_size[0] = div_up(out->params.w, kLocalSize);
    params.dispatch_size[1] = div_up(out->params.h, kLocalSize);
    params.dispatch_size[2] = 1;

    return pl_dispatch_compute(fg->dp, &params);
}

pl_tex fg_make_tex(pl_gpu gpu, pl_fmt fmt, int w, int h, bool renderable, bool storable,
                   bool blit_dst = false)
{
    if (!fmt || w <= 0 || h <= 0)
        return nullptr;

    pl_tex_params params = {};
    params.w          = w;
    params.h          = h;
    params.format     = fmt;
    params.sampleable = true;
    params.renderable = renderable;
    params.storable   = storable;
    params.blit_dst   = blit_dst;

    return pl_tex_create(gpu, &params);
}

void fg_free_textures(FgContext *fg)
{
    for (int i = 0; i < 2; i++)
        pl_tex_destroy(fg->gpu, &fg->color[i]);
    pl_tex_destroy(fg->gpu, &fg->interp);
    for (int l = 0; l < kMaxLevels; l++) {
        pl_tex_destroy(fg->gpu, &fg->lumaPrev[l]);
        pl_tex_destroy(fg->gpu, &fg->lumaCurr[l]);
        pl_tex_destroy(fg->gpu, &fg->grad[l]);
        pl_tex_destroy(fg->gpu, &fg->flow[l]);
        pl_tex_destroy(fg->gpu, &fg->flowInit[l]);
    }

    fg->levels = 0;
    fg->w = fg->h = 0;
    fg->write = 0;
    fg->have  = 0;
    fg->flowValid = false;
    fg->slotFrame[0] = fg->slotFrame[1] = 0;
    fg->pyramidFrame = 0;
}

} // namespace

// -------------------------------------------------------------- lifecycle --

FgContext *fg_create(pl_gpu gpu)
{
    if (!gpu)
        return nullptr;

    if (!gpu->glsl.compute) {
        fg_log(PL_LOG_WARN, "GPU reports no compute shader support");
        return nullptr;
    }

    // rgba16f covers both the PQ range of an HDR swapchain and the sRGB range
    // of an SDR one, so a single intermediate format serves every session.
    //
    // It is also the only float format Vulkan guarantees for all three of
    // linear filtering, storage images and colour attachments at once. Asking
    // for a narrower one per role, r16f for the luma levels in particular,
    // would save a little memory in exchange for devices where the generator
    // refuses to start because that combination happens to be unsupported.
    // The levels run at a quarter of the output resolution or less, so what
    // the single format costs is a few megabytes.
    //
    // Blittable is in the list because the history targets have to be clearable,
    // see the allocation of fg->color below.
    pl_fmt fmt = pl_find_fmt(gpu, PL_FMT_FLOAT, 4, 16, 0,
        (enum pl_fmt_caps) (PL_FMT_CAP_RENDERABLE | PL_FMT_CAP_STORABLE |
                            PL_FMT_CAP_LINEAR | PL_FMT_CAP_BLITTABLE));

    if (!fmt) {
        fg_log(PL_LOG_WARN, "No float texture format with what frame generation needs");
        return nullptr;
    }

    pl_dispatch dp = pl_dispatch_create(gpu->log, gpu);
    if (!dp) {
        fg_log(PL_LOG_WARN, "Could not create dispatch object");
        return nullptr;
    }

    pl_renderer rr = pl_renderer_create(gpu->log, gpu);
    if (!rr) {
        fg_log(PL_LOG_WARN, "Could not create the present renderer");
        pl_dispatch_destroy(&dp);
        return nullptr;
    }

    FgContext *fg = new FgContext();
    fg->gpu = gpu;
    fg->dp  = dp;
    fg->rr  = rr;
    fg->fmt = fmt;

    return fg;
}

void fg_destroy(FgContext **pfg)
{
    if (!pfg || !*pfg)
        return;

    FgContext *fg = *pfg;
    fg_free_textures(fg);
    pl_renderer_destroy(&fg->rr);
    pl_dispatch_destroy(&fg->dp);
    delete fg;
    *pfg = nullptr;
}

pl_renderer fg_present_renderer(const FgContext *fg)
{
    return fg ? fg->rr : nullptr;
}

bool fg_ensure(FgContext *fg, int w, int h)
{
    if (!fg || fg->unavailable)
        return false;   // already reported when it went inert, so stay quiet here
    if (w <= 0 || h <= 0) {
        fg_log(PL_LOG_ERR, "Asked to size for " + std::to_string(w) + "x" + std::to_string(h));
        return false;
    }
    if (fg->w == w && fg->h == h)
        return true;

    // A size change invalidates every texture, including the stored history.
    fg_free_textures(fg);

    fg->lw[0] = div_up(w, kBaseDiv) > 1 ? div_up(w, kBaseDiv) : 1;
    fg->lh[0] = div_up(h, kBaseDiv) > 1 ? div_up(h, kBaseDiv) : 1;
    fg->levels = 1;
    while (fg->lw[fg->levels - 1] > kCoarsestWidth && fg->levels < kMaxLevels) {
        fg->lw[fg->levels] = half_up(fg->lw[fg->levels - 1]);
        fg->lh[fg->levels] = half_up(fg->lh[fg->levels - 1]);
        fg->levels++;
    }

    bool ok = true;
    // The two history slots are rendered into by pl_render_image, so they need
    // to be colour attachments. Storable as well, which the format is already
    // required to support, so that libplacebo may reach them with a compute
    // pass rather than a full-screen quad. Everything else is compute-written.
    //
    // They must also be blit targets. Whenever the video does not cover the
    // whole target, which is any window whose aspect ratio differs from the
    // stream's, pl_render_image clears the borders through pl_tex_clear_ex,
    // and that call requires blit_dst. Without it the clear is refused and the
    // bars keep whatever the slot held two frames ago.
    for (int i = 0; i < 2 && ok; i++) {
        fg->color[i] = fg_make_tex(fg->gpu, fg->fmt, w, h, true, true, true);
        ok = ok && fg->color[i];
    }
    fg->interp = fg_make_tex(fg->gpu, fg->fmt, w, h, false, true);
    ok = ok && fg->interp;

    for (int l = 0; l < fg->levels && ok; l++) {
        fg->lumaPrev[l] = fg_make_tex(fg->gpu, fg->fmt, fg->lw[l], fg->lh[l], false, true);
        fg->lumaCurr[l] = fg_make_tex(fg->gpu, fg->fmt, fg->lw[l], fg->lh[l], false, true);
        fg->grad[l]     = fg_make_tex(fg->gpu, fg->fmt, fg->lw[l], fg->lh[l], false, true);
        fg->flow[l]     = fg_make_tex(fg->gpu, fg->fmt, fg->lw[l], fg->lh[l], false, true);
        ok = ok && fg->lumaPrev[l] && fg->lumaCurr[l] && fg->grad[l] && fg->flow[l];
    }
    // The finest level's for the refined field. The coarsest level seeds from
    // zero and never reads its guess, but it is allocated one anyway: the
    // search pass binds a guess unconditionally, and a descriptor set may not
    // name the same texture twice, so there has to be something here that
    // nothing else in that pass is already using. At the size of the coarsest
    // level it costs a few kilobytes. The levels between start from the coarser
    // level's flow[] and need none.
    for (int l : {0, fg->levels - 1}) {
        if (ok && !fg->flowInit[l]) {
            fg->flowInit[l] = fg_make_tex(fg->gpu, fg->fmt, fg->lw[l], fg->lh[l], false, true);
            ok = ok && fg->flowInit[l];
        }
    }

    if (!ok) {
        fg_log(PL_LOG_ERR, "Texture allocation failed, frame generation disabled");
        fg_free_textures(fg);
        fg->unavailable = true;
        return false;
    }

    fg->w = w;
    fg->h = h;
    fg->write = 0;
    fg->have  = 0;
    fg->flowValid = false;

    std::string sizes;
    for (int l = 0; l < fg->levels; l++)
        sizes += (l ? "/" : "") + std::to_string(fg->lw[l]) + "x" + std::to_string(fg->lh[l]);
    fg_log(PL_LOG_INFO, "ready: " + std::to_string(w) + "x" + std::to_string(h) + " levels=" + sizes);
    return true;
}

// ----------------------------------------------------------------- frames --

pl_tex fg_write_target(FgContext *fg)
{
    if (!fg || fg->unavailable || !fg->w)
        return nullptr;
    // Handing this out is the moment the older half of the pair stops being
    // what the flow was measured from, whether or not the caller commits it,
    // and the slot stops holding the frame it was numbered for.
    fg->flowValid = false;
    fg->slotFrame[fg->write] = 0;
    return fg->color[fg->write];
}

void fg_commit(FgContext *fg)
{
    if (!fg || fg->unavailable || !fg->w)
        return;
    // Already cleared by the fg_write_target that had to come first to get the
    // texture. Repeated here so that what the flow describes is settled by this
    // file alone rather than by a pairing of calls made in another one.
    fg->flowValid = false;
    fg->slotFrame[fg->write] = ++fg->frames;
    fg->write = 1 - fg->write;
    if (fg->have < 2)
        fg->have++;
}

pl_tex fg_latest(const FgContext *fg)
{
    if (!fg || fg->unavailable || !fg->w || fg->have < 1)
        return nullptr;
    return fg->color[1 - fg->write];
}

bool fg_can_interpolate(const FgContext *fg)
{
    return fg && !fg->unavailable && fg->w && fg->have >= 2;
}

void fg_reset_history(FgContext *fg)
{
    if (!fg)
        return;
    fg->have  = 0;
    fg->write = 0;
    fg->flowValid = false;
    fg->slotFrame[0] = fg->slotFrame[1] = 0;
    fg->pyramidFrame = 0;
}

// Passes 1 to 4b: the flow between the pair now in the ring, which is all of
// the work the phase plays no part in, left in flowInit[0] for the warp. Kept
// apart from the warp so that a second synthetic frame from the same pair can
// go straight to it, see FgContext::flowValid. `prevFrame` and `currFrame` are
// the numbers of the frames in those two slots, see FgContext::pyramidFrame.
static bool fg_build_flow(FgContext *fg, pl_tex prev, pl_tex curr,
                          uint64_t prevFrame, uint64_t currFrame)
{
    const int levels = fg->levels;

    // Passes 1 and 2: the luma pyramid of each frame, colour -> level 0 and
    // halving from there. The older frame's was built by the last flow, when it
    // was the newer one, and is taken over from lumaCurr[] rather than built
    // again; the same passes on the same texture would only produce it twice.
    const bool reusePrev = prevFrame != 0 && prevFrame == fg->pyramidFrame;
    fg->pyramidFrame = 0;   // what lumaCurr[] holds is settled again below
    if (reusePrev) {
        for (int l = 0; l < levels; l++)
            std::swap(fg->lumaPrev[l], fg->lumaCurr[l]);
    } else {
        FgInput in[1] = {{prev}};
        if (!fg_dispatch(fg, "fg luma prev", kBodyLuma, in, 1, fg->lumaPrev[0], nullptr, 0))
            return false;
        for (int l = 0; l < levels - 1; l++) {
            FgInput inPrev[1] = {{fg->lumaPrev[l]}};
            if (!fg_dispatch(fg, "fg down prev", kBodyDown, inPrev, 1, fg->lumaPrev[l + 1], nullptr, 0))
                return false;
        }
    }
    {
        FgInput in[1] = {{curr}};
        if (!fg_dispatch(fg, "fg luma curr", kBodyLuma, in, 1, fg->lumaCurr[0], nullptr, 0))
            return false;
    }
    for (int l = 0; l < levels - 1; l++) {
        FgInput inCurr[1] = {{fg->lumaCurr[l]}};
        if (!fg_dispatch(fg, "fg down curr", kBodyDown, inCurr, 1, fg->lumaCurr[l + 1], nullptr, 0))
            return false;
    }

    // Pass 3: reference gradients per level.
    for (int l = 0; l < levels; l++) {
        FgInput in[1] = {{fg->lumaCurr[l]}};
        if (!fg_dispatch(fg, "fg grad", kBodyGrad, in, 1, fg->grad[l], nullptr, 0))
            return false;
    }

    // Pass 4: coarse-to-fine inverse search. The coarsest level seeds from
    // zero; each finer level starts from the result of the level above it.
    for (int l = levels - 1; l >= 0; l--) {
        const bool hasInit = l < levels - 1;

        const float hasInitF = hasInit ? 1.0f : 0.0f;
        const float iters    = (float) (l == 0 ? kItersFinest : kItersCoarse);
        const float still    = l == 0 ? 1.0f : 0.0f;

        // Iterations and the standing-still test are constants of the shader,
        // which makes the finest level a pipeline of its own and the test a
        // branch the compiler removes everywhere else.
        struct pl_shader_var vars[3] = {};
        vars[0].var  = pl_var_float("fgHasInit");
        vars[0].data = &hasInitF;
        vars[0].dynamic = true;
        vars[1].var  = pl_var_float("fgIters");
        vars[1].data = &iters;
        vars[2].var  = pl_var_float("fgStatic");
        vars[2].data = &still;

        // The guess is the coarser level's field itself, which the linear
        // sampler resamples onto this level's grid as it is read. The coarsest
        // level still binds one, a texture it leaves untouched and reads
        // nothing from because fgHasInit is zero there. The binding cannot be
        // shared with another input or with this pass's output: libplacebo
        // rejects a descriptor set that names one texture twice, and the gate
        // in the shader comes too late to prevent either the binding or its
        // barrier.
        FgInput in[4] = {
            {fg->lumaCurr[l]},   // reference
            {fg->lumaPrev[l]},   // moving
            {fg->grad[l]},       // gradients
            {hasInit ? fg->flow[l + 1] : fg->flowInit[l]},   // initial guess, only read when hasInit
        };
        if (!fg_dispatch(fg, "fg inverse search", kBodyLk, in, 4, fg->flow[l], vars, 3))
            return false;
    }

    // Pass 4b: median and agreement of the finest field, into flowInit[0].
    {
        const float cons[2] = { kConsLo, kConsHi };
        struct pl_shader_var vars[1] = {};
        vars[0].var  = pl_var_vec2("fgCons");
        vars[0].data = cons;

        FgInput in[1] = {{fg->flow[0]}};
        if (!fg_dispatch(fg, "fg refine", kBodyRefine, in, 1, fg->flowInit[0], vars, 1))
            return false;
    }

    fg->pyramidFrame = currFrame;
    return true;
}

pl_tex fg_interpolate(FgContext *fg, float phase)
{
    if (!fg_can_interpolate(fg))
        return nullptr;

    pl_tex curr = fg->color[1 - fg->write]; // newest
    pl_tex prev = fg->color[fg->write];     // the one about to be overwritten

    if (!fg->flowValid) {
        if (!fg_build_flow(fg, prev, curr, fg->slotFrame[fg->write], fg->slotFrame[1 - fg->write]))
            goto failed;
        fg->flowValid = true;
    }

    // Pass 5: warp and occlusion-weighted blend at full output resolution.
    {
        const float warp[4] = { kOccLo, kOccHi, kMaxFlow,
                                g_fgSnapFallback ? 1.0f : 0.0f };
        struct pl_shader_var vars[2] = {};
        vars[0].var  = pl_var_float("fgPhase");
        vars[0].data = &phase;
        vars[0].dynamic = true;
        vars[1].var  = pl_var_vec4("fgWarp");
        vars[1].data = warp;

        FgInput in[3] = {{prev}, {curr}, {fg->flowInit[0]}};
        if (!fg_dispatch(fg, "fg warp", kBodyWarp, in, 3, fg->interp, vars, 2))
            goto failed;
    }

    return fg->interp;

failed:
    // One failed dispatch usually means the device is gone or out of memory.
    // Stay inert rather than retrying every pass every vsync.
    fg_log(PL_LOG_ERR, "Dispatch failed, frame generation disabled for this session");
    fg->unavailable = true;
    return nullptr;
}

// ---------------------------------------------------------------------------
// iOS bridge (PlayNation). The original PXPlay build declares
// LogCallbackFunction in placebo_jni.cpp; the iOS target has no JNI shim, so
// it is provided here. The API is re-exported with C linkage for VideoDecoder.m.
void LogCallbackFunction(void*, enum pl_log_level level, const char* msg)
{
    (void) level;
    (void) msg;
}

extern "C" {

void *PXFG_Create(void *gpu) { return fg_create((pl_gpu) gpu); }

void PXFG_Destroy(void *ctx)
{
    FgContext *fg = (FgContext *) ctx;
    fg_destroy(&fg);
}

bool PXFG_Ensure(void *ctx, int w, int h) { return fg_ensure((FgContext *) ctx, w, h); }
void *PXFG_WriteTarget(void *ctx) { return const_cast<void *>(static_cast<const void *>(fg_write_target((FgContext *) ctx))); }
void PXFG_Commit(void *ctx) { fg_commit((FgContext *) ctx); }
void *PXFG_Latest(void *ctx) { return const_cast<void *>(static_cast<const void *>(fg_latest((const FgContext *) ctx))); }
void *PXFG_PresentRenderer(void *ctx) { return const_cast<void *>(static_cast<const void *>(fg_present_renderer((const FgContext *) ctx))); }
bool PXFG_CanInterpolate(void *ctx) { return fg_can_interpolate((const FgContext *) ctx); }
void *PXFG_Interpolate(void *ctx, float phase) { return const_cast<void *>(static_cast<const void *>(fg_interpolate((FgContext *) ctx, phase))); }
void PXFG_Reset(void *ctx) { fg_reset_history((FgContext *) ctx); }

// 6175: 1 = snap to the nearest real frame where the flow is unreliable
// (no double exposure while panning), 0 = the original cross-dissolve.
void PXFG_SetSnapFallback(int on) { g_fgSnapFallback = on ? 1 : 0; }

}


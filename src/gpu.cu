// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// The ray tracing backends' host side and the plain CUDA reduce / series / views kernels. OptiX (built with
// DAYLIGHT_OPTIX, and it starts): context, pipeline from the embedded OptiX-IR, SBT, compacted GAS; else the CUDA BVH
// (bvh.cpp builds it on the host, trace_cuda.cu traces it). Shared: the TDR-safe sub-launches of the visibility, the
// reflected-light and the views pass. Everything runs on the legacy default stream with synchronous copies.
// ponytail: one stream + synchronous D2H; double-buffer the series copy if it ever exceeds ~1 s per 1e6 sensors.
#include "internal.h"
#include "params.h"
#include <cuda_runtime.h>
#if DAYLIGHT_OPTIX
#include <optix.h>
#include <optix_function_table_definition.h>
#include <optix_stubs.h>
#include <optix_stack_size.h>
#include "trace_optixir.h"
#endif
#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <cstring>

namespace daylight {

struct Gpu {
#if DAYLIGHT_OPTIX
  OptixDeviceContext ctx = nullptr;
  OptixModule module = nullptr;
  OptixProgramGroup pg[6] = {};                     // raygen bits, bytes, bounce, view, miss, hitgroup
  OptixPipeline pipeline = nullptr;
  OptixShaderBindingTable sbt[4] = {};              // per raygen (kBits, kBytes, kBounce, kView); the same miss and hit records
  char hdr[6][OPTIX_SBT_RECORD_HEADER_SIZE] = {};   // packed headers of pg (the hitgroup's for every slot's record)
  unsigned maxSbt = 0;                              // OPTIX_DEVICE_PROPERTY_LIMIT_MAX_SBT_RECORDS_PER_GAS
#endif
  unsigned long long gas = 0;                       // OptiX: the traversable; CUDA: dGas's address (bvh.h); 0 = no scene
  void *dGas = nullptr, *dSbt = nullptr; size_t sbtCap = 0;
  Slot* dSlots = nullptr; size_t slotsCap = 0;      // CUDA: the Slot per slot word (gpu_set_slots)
  Params* dParams = nullptr;
  float3 *dP = nullptr, *dN = nullptr, *dD = nullptr;
  unsigned* dId = nullptr;                  // the sensors' own indices where gpu_set_scene got them (sorted, for gpu_bounce), else null
  size_t nSensors = 0, nDir = 0, nWords = 0;
  size_t i0 = 0;                            // first sensor of the last gpu_trace chunk
  bool bytes = false;                       // the last gpu_trace wrote transmittance bytes (any-hit on), not bits
  void* dVis = nullptr; size_t visCap = 0;  // its bits or bytes
  void* dDc = nullptr; size_t dcCap = 0;    // the last gpu_bounce's rows [nBins x dcN], sensors dcI0..
  size_t nBins = 0, dcN = 0, dcI0 = 0;
  void* dScratch = nullptr; size_t scratchCap = 0;   // reduce / series inputs
  void* dOut = nullptr; size_t outCap = 0;           // reduce / series outputs
  void* dView = nullptr; size_t viewCap = 0;         // the last gpu_view's classes | distances (view_dist) | row sines
  size_t viewN = 0, viewK = 0, viewI0 = 0;           // ... its sensors, directions, first sensor
  ViewLaunch view;                                   // ... its grid (rowSin: the host's, gone)
  void* dLabel = nullptr;                            // views: class per triangle (gpu_set_labels), null: none
  cudaEvent_t ev[2] = {};
  GpuStats stats;
  bool optix = false;                                // the backend: OptiX, else the CUDA BVH
  std::string why;                                   // ... why not OptiX (gpu_backend)
};

constexpr unsigned kViewClasses = 3 + 16;  // sky, ground, obstruction, 16 target groups
static size_t view_dist(size_t n) { return (n + 255) & ~size_t(255); }   // offset of the distances after n class bytes

#define CU(call) do { cudaError_t e_ = (call); if (e_ != cudaSuccess) { err = std::string(#call) + ": " + cudaGetErrorString(e_); return false; } } while (0)
#if DAYLIGHT_OPTIX
#define OX(call) do { OptixResult r_ = (call); if (r_ != OPTIX_SUCCESS) { err = std::string(#call) + ": " + optixGetErrorString(r_); return false; } } while (0)
#define OXL(call) do { OptixResult r_ = (call); if (r_ != OPTIX_SUCCESS) { err = std::string(#call) + ": " + optixGetErrorString(r_) + "\n" + log; return false; } } while (0)
#endif

// One launch of raygen prog over nx x ny launch indices with p (kBits: ny direction words, which the CUDA backend
// groups: cuda_rt_launch), timed by the GPU events into ms (the params copy before the first event, so not in the
// trace time).
static bool trace_launch(Gpu& g, int prog, Params& p, size_t nx, size_t ny, float& ms, std::string& err) {
#if DAYLIGHT_OPTIX
  if (g.optix) {
    CU(cudaMemcpy(g.dParams, &p, sizeof p, cudaMemcpyHostToDevice));
    CU(cudaEventRecord(g.ev[0]));
    OX(optixLaunch(g.pipeline, 0, reinterpret_cast<CUdeviceptr>(g.dParams), sizeof(Params), &g.sbt[prog], unsigned(nx), unsigned(ny), 1));
  } else
#endif
  {
    p.slots = g.dSlots;
    if (!cuda_rt_params(p, err)) return false;
    CU(cudaEventRecord(g.ev[0]));
    if (!cuda_rt_launch(prog, nx, ny, err)) return false;
  }
  CU(cudaEventRecord(g.ev[1])); CU(cudaEventSynchronize(g.ev[1]));
  CU(cudaEventElapsedTime(&ms, g.ev[0], g.ev[1]));
  g.stats.maxLaunchMs = std::max<double>(g.stats.maxLaunchMs, ms);
  return true;
}

static bool grow(void** p, size_t* cap, size_t bytes, std::string& err) {   // device buffer, grown as needed
  if (bytes <= *cap) return true;
  cudaFree(*p); *p = nullptr; *cap = 0;
  CU(cudaMalloc(p, bytes)); *cap = bytes;
  return true;
}
static bool upload(void** d, const void* h, size_t bytes, std::string& err) {   // fresh device copy of a host array
  cudaFree(*d); *d = nullptr;
  if (!bytes) return true;
  CU(cudaMalloc(d, bytes)); CU(cudaMemcpy(*d, h, bytes, cudaMemcpyHostToDevice));
  return true;
}

// ------------------------------------------------------------------ kernels
// Rounded per operation (no fma contraction) so the host's float dot product reproduces c bit for bit.
__device__ __forceinline__ float dotf(float3 a, float3 b) {
  return __fadd_rn(__fadd_rn(__fmul_rn(a.x, b.x), __fmul_rn(a.y, b.y)), __fmul_rn(a.z, b.z));
}

// k_reduce / k_series read visibility through an accessor V: mask(w, i) = the visible directions 32w..32w+31 of sensor
// i as bits, bit(d, i) = one of them, at(d, i) = the fraction of visible direction d that arrives. at() scales the first
// factor of each product, where the exact 1.0f of Bits leaves the rounding and fma contraction of the bit walk unchanged.
struct Bits {   // gpu_trace's word-major bits[w*nc + i]
  const unsigned* b; unsigned nc;
  __device__ __forceinline__ unsigned mask(unsigned w, unsigned i) const { return b[w * nc + i]; }
  __device__ __forceinline__ unsigned bit(unsigned d, unsigned i) const { return (b[(d >> 5) * nc + i] >> (d & 31)) & 1u; }
  __device__ __forceinline__ float at(unsigned, unsigned) const { return 1.f; }
};
struct Bytes {   // byte mode: transmittance bytes[d*nc + i], x255 (255 = 1.0f, 0 = culled or blocked)
  const unsigned char* b; unsigned nc, nDir;
  __device__ __forceinline__ unsigned mask(unsigned w, unsigned i) const {
    unsigned m = 0;
    for (unsigned k = 0; k < 32 && w * 32 + k < nDir; ++k) m |= unsigned(b[(w * 32 + k) * nc + i] != 0) << k;
    return m;
  }
  __device__ __forceinline__ unsigned bit(unsigned d, unsigned i) const { return b[d * nc + i] != 0; }
  __device__ __forceinline__ float at(unsigned d, unsigned i) const { return b[d * nc + i] / 255.f; }
};
struct Dc {   // gpu_bounce's rows c[b*nc + i]: every bin walked (no cosine), at() = the coefficient
  const float* c; unsigned nc, nBins;
  __device__ __forceinline__ unsigned mask(unsigned w, unsigned) const { return w * 32 + 32 <= nBins ? ~0u : (1u << (nBins - w * 32)) - 1; }
  __device__ __forceinline__ float at(unsigned b, unsigned i) const { return c[b * nc + i]; }
};

template <class V>
__global__ void k_reduce(unsigned nc, unsigned nWords, V vis, const float3* N, const float3* D,
                         const float* W, int useCos, double* out) {
  const unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i >= nc) return;
  const float3 n = N[i];
  double acc = 0;
  for (unsigned w = 0; w < nWords; ++w) {
    unsigned m = vis.mask(w, i);
    while (m) {
      const unsigned d = w * 32 + (__ffs(m) - 1); m &= m - 1;
      acc += (double)((useCos ? fmaxf(dotf(n, D[d]), 0.f) : 1.f) * vis.at(d, i)) * W[d];
    }
  }
  out[i] = acc;
}

// E[i*T + t] = sum_{sky bits} max(0,cos)*wsky*S[row,t] + G*g[t] + sum_{sun bits} max(0,cos)*sunW at sunStep.
// t in tiles of 32 held in registers; the bit walk is repeated per tile. ponytail: S read through L1 (broadcast),
// shared-memory tiling if the series pass ever dominates.
template <class V>
__global__ void k_series(unsigned nc, V vis, const float3* N, const float3* D, unsigned nSky,
                         const int* row, const float* wsky, const float* S, int T, const float* g, const float* G,
                         unsigned sun0, unsigned nSun, const int* sunStep, const float3* sunVec, const float* sunW,
                         float* E) {
  const unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i >= nc) return;
  const float3 n = N[i];
  float* Ei = E + (size_t)i * T;
  for (int t0 = 0; t0 < T; t0 += 32) {
    float e[32];
#pragma unroll
    for (int tt = 0; tt < 32; ++tt) e[tt] = 0.f;
    for (unsigned w = 0; w * 32 < nSky; ++w) {
      unsigned m = vis.mask(w, i);
      while (m) {
        const unsigned d = w * 32 + (__ffs(m) - 1); m &= m - 1;
        if (d >= nSky) break;
        const float c = fmaxf(dotf(n, D[d]), 0.f) * vis.at(d, i) * wsky[d];
        const float* s = S + (size_t)row[d] * T + t0;
#pragma unroll
        for (int tt = 0; tt < 32; ++tt) if (t0 + tt < T) e[tt] += c * s[tt];
      }
    }
    for (int tt = 0; tt < 32 && t0 + tt < T; ++tt) Ei[t0 + tt] = e[tt] + G[i] * g[t0 + tt];
  }
  for (unsigned j = 0; j < nSun; ++j) {
    const unsigned d = sun0 + j;
    if (vis.bit(d, i)) Ei[sunStep[j]] += fmaxf(dotf(n, sunVec[j]), 0.f) * vis.at(d, i) * sunW[j];
  }
}

// E[i*T + t] += sum_b dc(b, i) * S[b*T + t]: reflected light per step, t in tiles of 32 as k_series.
__global__ void k_series_dc(unsigned nc, Dc dc, const float* S, int T, float* E) {
  const unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i >= nc) return;
  float* Ei = E + (size_t)i * T;
  for (int t0 = 0; t0 < T; t0 += 32) {
    float e[32];
#pragma unroll
    for (int tt = 0; tt < 32; ++tt) e[tt] = 0.f;
    for (unsigned b = 0; b < dc.nBins; ++b) {
      const float c = dc.at(b, i);
      if (c == 0.f) continue;
      const float* s = S + (size_t)b * T + t0;
#pragma unroll
      for (int tt = 0; tt < 32; ++tt) if (t0 + tt < T) e[tt] += c * s[tt];
    }
    for (int tt = 0; tt < 32 && t0 + tt < T; ++tt) Ei[t0 + tt] += e[tt];
  }
}

// Views: one warp per sensor i, lane l sums the directions l, l + 32, ... in order (weight w = wRow[row], double) per class
// c: w, w x ln d, min d with d = the distance clamped to [0.1, farDist] (open: farDist); the own-surface weight; per reach
// threshold the weight of distances >= it. Then a fixed shuffle tree adds the lanes, so a sensor's sums do not depend on
// the chunk it is in. out[i*NA + a]: per class (w, w ln d, min d), then own, then the reach sums, then (glazing) the
// weight of the rays that passed glass (cls | kViewGlazed; their class is what lies behind). The rays are
// direction-major (cls[d*nc + i], as __raygen__view stores them): a lane's loads are strided, the block's 8 sensors
// share their sectors.
// ponytail: ln d in float (~1e-7 relative in a log mean; the clamps take exact logs, and views.cpp's store() gives a mean
// all at the far clamp as farDist exactly); a double log costs 4x the reduce (+18 % of a --bench run on the 2060's
// 1/32-rate FP64), use it if 1e-7 matters
struct Reach { float d[8]; };
__device__ __forceinline__ double warp_sum(double v) {
  for (unsigned s = 16; s; s >>= 1) v += __shfl_down_sync(~0u, v, s);
  return v;
}

// Isovist (dim 2: the area of the polygon, dim 3: the volume of the mesh through the rays' end points): ray d ends at
// min(t, far) x its direction in the field's own frame (view_local, the raygen's jitter; area and volume do not depend on
// the frame), own surface at the eye. Lane l takes the columns l, l + 32, ...: the segment to the next column (360: the
// last wraps to the first), in 3D down the rows the quads between the two columns, the upper corners carried from the
// row before: tetrahedra eye-A-B-C and eye-B-D-C, det[a, b, c] = a . ((b - a) x (c - a)) so the float directions'
// rounding stays relative to the cell, not to 1. Each piece in float (~1e-6 relative), summed in double in a fixed order.
struct Iso {
  unsigned dim = 0, world = 0, jitter = 0, i0 = 0, nS = 1, back = 0, nAz = 1, nEl = 1;
  float az0 = 0, dAz = 1;
  const float2* rowSin = nullptr;   // device
  float farF = 0;   // not "far": a windef.h macro
};
__device__ __forceinline__ float3 sub3(float3 a, float3 b) { return make_float3(a.x - b.x, a.y - b.y, a.z - b.z); }
__device__ __forceinline__ float det3(float3 a, float3 b, float3 c) {
  const float3 u = sub3(b, a), v = sub3(c, a);
  return a.x * (u.y * v.z - u.z * v.y) + a.y * (u.z * v.x - u.x * v.z) + a.z * (u.x * v.y - u.y * v.x);
}
__device__ double iso_lane(const Iso& s, const unsigned char* cls, const float* dist, unsigned nc, unsigned i, unsigned lane) {
  const unsigned gi = s.i0 + i, element = gi / s.nS, side = s.nS == 2 ? gi % 2 : s.back;
  const auto len = [&](unsigned k) { const size_t at = size_t(k) * nc + i; return cls[at] == 254 ? 0.f : fminf(dist[at], s.farF); };
  const auto dir = [&](unsigned d, unsigned col, float2 rs) { return view_cell(d, col, rs, s.az0, s.dAz, s.jitter, element, side); };
  double sum = 0;
  for (unsigned base = 0; base < s.nAz; base += 32) {   // every lane runs every round: the shuffles need them all
    const unsigned col = min(base + lane, s.nAz - 1), c1 = col + 1 == s.nAz ? 0 : col + 1;
    const bool on = base + lane < s.nAz && (s.world || col + 1 < s.nAz);   // a fan's last column: no segment on
    const bool alone = lane == 31 || c1 == 0;   // the next column is not lane + 1's: load it (else its load, shuffled)
    const auto pair = [&](unsigned row) {   // this column's and the next one's end in row
      const float l = len(row * s.nAz + col), n = __shfl_down_sync(~0u, l, 1);
      return make_float2(l, alone ? len(row * s.nAz + c1) : n);
    };
    float3 a = dir(col, col, s.rowSin[0]), b = dir(c1, c1, s.rowSin[0]);
    float2 l0 = pair(0);
    if (s.dim == 2) { if (on) sum += double(0.5f * l0.x * l0.y * (a.y * b.x - a.x * b.y)); continue; }   // sin of the turn, clockwise
    for (unsigned r = 1; r < s.nEl; ++r) {   // the row below
      const unsigned d = r * s.nAz + col;
      const float2 rs = s.rowSin[r], l1 = pair(r);
      const float3 c = dir(d, col, rs), e = dir(d - col + c1, c1, rs);
      if (on) sum += double(l0.x * l0.y * l1.x * det3(a, b, c) + l0.y * l1.y * l1.x * det3(b, e, c));
      a = c; b = e; l0 = l1;
    }
  }
  return s.dim == 2 ? sum : sum / 6;
}
// One warp per sensor as k_view (whose register-heavy loop it stays out of): out[i * NA + at].
__global__ void k_iso(unsigned nc, const unsigned char* cls, const float* dist, Iso iso, unsigned NA, unsigned at, double* out) {
  const unsigned i = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32, lane = threadIdx.x & 31;
  if (i >= nc) return;   // whole warps
  const double a = warp_sum(iso_lane(iso, cls, dist, nc, i, lane));
  if (!lane) out[size_t(i) * NA + at] = a;
}

__global__ void k_view(unsigned nc, unsigned K, unsigned nAz, const unsigned char* cls, const float* dist, const double* wRow,
                       unsigned nClass, float farDist, double lnFar, unsigned nReach, Reach reach, unsigned glazing, unsigned isoSlot, double* out) {
  const unsigned i = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32, lane = threadIdx.x & 31;
  if (i >= nc) return;   // whole warps
  double w[kViewClasses] = {}, wl[kViewClasses] = {}, rc[8] = {}, own = 0, gz = 0;
  float mn[kViewClasses];
  for (unsigned c = 0; c < kViewClasses; ++c) mn[c] = __int_as_float(0x7f800000);
  for (unsigned d = lane; d < K; d += 32) {
    unsigned c = cls[size_t(d) * nc + i];
    const float t = dist[size_t(d) * nc + i];
    const double wd = wRow[d / nAz];
    if (c == 254) { own += wd; continue; }
    if (c & kViewGlazed) { gz += wd; c &= ~unsigned(kViewGlazed); }   // passed glass: its class is what lies behind
    const float dd = fminf(fmaxf(t, 0.1f), farDist);
    w[c] += wd;
    wl[c] += wd * (dd == farDist ? lnFar : dd == 0.1f ? -2.302585092994045684 : (double)logf(dd));   // ln 0.1
    mn[c] = fminf(mn[c], dd);
    for (unsigned r = 0; r < nReach; ++r) if (t >= reach.d[r]) rc[r] += wd;
  }
  double* o = out + size_t(i) * (3 * nClass + 1 + nReach + glazing + isoSlot);   // k_iso fills the isovist's slot
  for (unsigned c = 0; c < nClass; ++c) {
    float m = mn[c];
    for (unsigned s = 16; s; s >>= 1) m = fminf(m, __shfl_down_sync(~0u, m, s));
    const double a = warp_sum(w[c]), b = warp_sum(wl[c]);
    if (!lane) { o[3 * c] = a; o[3 * c + 1] = b; o[3 * c + 2] = m; }
  }
  const double ow = warp_sum(own);
  if (!lane) o[3 * nClass] = ow;
  for (unsigned r = 0; r < nReach; ++r) {
    const double a = warp_sum(rc[r]);
    if (!lane) o[3 * nClass + 1 + r] = a;
  }
  if (glazing) {
    const double a = warp_sum(gz);
    if (!lane) o[3 * nClass + 1 + nReach] = a;
  }
}

// ------------------------------------------------------------------ init / destroy
#if DAYLIGHT_OPTIX
static bool init_optix(Gpu& g, std::string& err) {
  const OptixResult r = optixInit();
  if (r != OPTIX_SUCCESS) { err = std::string("optixInit failed (driver too old, or nvoptix.dll / libnvoptix.so.1 missing): ") + optixGetErrorString(r); return false; }
  OptixDeviceContextOptions co = {};
  OX(optixDeviceContextCreate(nullptr, &co, &g.ctx));
  OX(optixDeviceContextGetProperty(g.ctx, OPTIX_DEVICE_PROPERTY_LIMIT_MAX_SBT_RECORDS_PER_GAS, &g.maxSbt, sizeof g.maxSbt));

  char log[4096] = {}; size_t logSize = sizeof log;
  OptixModuleCompileOptions mo = {};
  mo.optLevel = OPTIX_COMPILE_OPTIMIZATION_LEVEL_3; mo.debugLevel = OPTIX_COMPILE_DEBUG_LEVEL_NONE;
  OptixPipelineCompileOptions po = {};
  po.traversableGraphFlags = OPTIX_TRAVERSABLE_GRAPH_FLAG_ALLOW_SINGLE_GAS;
  po.usesPrimitiveTypeFlags = static_cast<unsigned>(OPTIX_PRIMITIVE_TYPE_FLAGS_TRIANGLE);
  po.numPayloadValues = 1; po.numAttributeValues = 2;   // payload 0: transmittance along the ray (any-hit)
  po.exceptionFlags = OPTIX_EXCEPTION_FLAG_NONE;
  po.pipelineLaunchParamsVariableName = "params";
  OXL(optixModuleCreate(g.ctx, &mo, &po, reinterpret_cast<const char*>(trace_optixir), trace_optixir_len, log, &logSize, &g.module));

  OptixProgramGroupDesc pd[6] = {};
  const char* raygen[4] = {"__raygen__bits", "__raygen__bytes", "__raygen__bounce", "__raygen__view"};
  for (int k = 0; k < 4; ++k) { pd[k].kind = OPTIX_PROGRAM_GROUP_KIND_RAYGEN; pd[k].raygen.module = g.module; pd[k].raygen.entryFunctionName = raygen[k]; }
  pd[4].kind = OPTIX_PROGRAM_GROUP_KIND_MISS;     pd[4].miss.module = g.module;       pd[4].miss.entryFunctionName = "__miss__ms";
  pd[5].kind = OPTIX_PROGRAM_GROUP_KIND_HITGROUP; pd[5].hitgroup.moduleCH = g.module; pd[5].hitgroup.entryFunctionNameCH = "__closesthit__ch";
  pd[5].hitgroup.moduleAH = g.module; pd[5].hitgroup.entryFunctionNameAH = "__anyhit__tr";
  OptixProgramGroupOptions pgo = {};
  logSize = sizeof log;
  OXL(optixProgramGroupCreate(g.ctx, pd, 6, &pgo, log, &logSize, g.pg));

  OptixPipelineLinkOptions lo = {};
  lo.maxTraceDepth = 1;
  logSize = sizeof log;
  OXL(optixPipelineCreate(g.ctx, &po, &lo, g.pg, 6, log, &logSize, &g.pipeline));
  OptixStackSizes ss = {};
  for (OptixProgramGroup p : g.pg) OX(optixUtilAccumulateStackSizes(p, &ss, g.pipeline));
  unsigned trav = 0, state = 0, cont = 0;
  OX(optixUtilComputeStackSizes(&ss, 1, 0, 0, &trav, &state, &cont));
  OX(optixPipelineSetStackSize(g.pipeline, trav, state, cont, 1));
  for (int k = 0; k < 6; ++k) OX(optixSbtRecordPackHeader(g.pg[k], g.hdr[k]));
  return true;
}
static void destroy_optix(Gpu& g) {
  if (g.pipeline) optixPipelineDestroy(g.pipeline);
  for (OptixProgramGroup& p : g.pg) if (p) { optixProgramGroupDestroy(p); p = nullptr; }
  if (g.module) optixModuleDestroy(g.module);
  if (g.ctx) optixDeviceContextDestroy(g.ctx);
  g.pipeline = nullptr; g.module = nullptr; g.ctx = nullptr;
}
#endif

// The backend: want = auto (OptiX when it starts, else the CUDA BVH, the reason kept), optix or cuda.
static bool init(Gpu& g, const char* backend, std::string& err) {
  int n = 0;
  if (cudaGetDeviceCount(&n) != cudaSuccess || n == 0) { err = "no CUDA device"; return false; }   // first: tests skip on it
  const char* env = backend ? backend : std::getenv("DAYLIGHT_BACKEND");
  const std::string want = env && *env ? env : "auto";
  if (want != "auto" && want != "optix" && want != "cuda") { err = "DAYLIGHT_BACKEND=" + want + ": expected auto, optix or cuda"; return false; }
  CU(cudaFree(0));   // creates the primary context (device 0 or CUDA_VISIBLE_DEVICES) before optixInit
  CU(cudaMalloc(reinterpret_cast<void**>(&g.dParams), sizeof(Params)));
  CU(cudaEventCreate(&g.ev[0])); CU(cudaEventCreate(&g.ev[1]));
#if DAYLIGHT_OPTIX
  if (want == "cuda") g.why = "DAYLIGHT_BACKEND=cuda";
  else if (init_optix(g, g.why)) g.optix = true;
  else { destroy_optix(g); if (want == "optix") { err = g.why; return false; } }
#else
  if (want == "optix") { err = "DAYLIGHT_BACKEND=optix: this build has no OptiX (DAYLIGHT_OPTIX=OFF)"; return false; }
  g.why = "this build has no OptiX";
#endif
  return gpu_set_slots(g, {Slot{}}, err);   // one opaque slot until a scene brings its own
}

Gpu* gpu_init(std::string& err, const char* backend) {
  Gpu* g = new Gpu;
  if (init(*g, backend, err)) return g;
  gpu_destroy(g);
  return nullptr;
}

std::string gpu_backend(const Gpu& g) { return g.optix ? "optix" : "cuda (OptiX: " + g.why + ")"; }

void gpu_destroy(Gpu* g) {
  if (!g) return;
#if DAYLIGHT_OPTIX
  destroy_optix(*g);
#endif
  for (void* p : {g->dGas, g->dSbt, (void*)g->dSlots, (void*)g->dParams, (void*)g->dP, (void*)g->dN, (void*)g->dD, (void*)g->dId, g->dVis, g->dDc, g->dScratch, g->dOut, g->dView, g->dLabel}) cudaFree(p);
  for (cudaEvent_t e : g->ev) if (e) cudaEventDestroy(e);
  delete g;
}

// ------------------------------------------------------------------ scene
// Device bytes a build of nTris triangles over nVerts vertices peaks at, from the counts alone: no buffer is touched.
// OptiX: the inputs, its temp and uncompacted output at once, then the output and its compacted copy (OptiX's own
// estimate). CUDA: the scene (built on the host), at most bvh_bytes.
size_t gpu_build_bytes(Gpu& g, size_t nVerts, size_t nTris, bool slotted, bool split, std::string& err) {
  if (!nTris) return 0;
  if (!g.optix) return bvh_bytes(nTris, split);
#if DAYLIGHT_OPTIX
  unsigned flag = OPTIX_GEOMETRY_FLAG_DISABLE_ANYHIT;   // flags do not change the sizes
  OptixBuildInput bi = {};
  bi.type = OPTIX_BUILD_INPUT_TYPE_TRIANGLES;
  bi.triangleArray.vertexFormat = OPTIX_VERTEX_FORMAT_FLOAT3;
  bi.triangleArray.vertexStrideInBytes = sizeof(float3);
  bi.triangleArray.numVertices = static_cast<unsigned>(nVerts);
  bi.triangleArray.indexFormat = OPTIX_INDICES_FORMAT_UNSIGNED_INT3;
  bi.triangleArray.indexStrideInBytes = sizeof(uint3);
  bi.triangleArray.numIndexTriplets = static_cast<unsigned>(nTris);
  bi.triangleArray.flags = &flag;
  bi.triangleArray.numSbtRecords = 1;
  OptixAccelBuildOptions bo = {};
  bo.buildFlags = OPTIX_BUILD_FLAG_PREFER_FAST_TRACE | OPTIX_BUILD_FLAG_ALLOW_COMPACTION;
  bo.operation = OPTIX_BUILD_OPERATION_BUILD;
  OptixAccelBufferSizes sz = {};
  const OptixResult r = optixAccelComputeMemoryUsage(g.ctx, &bo, &bi, 1, &sz);
  if (r != OPTIX_SUCCESS) { err = std::string("optixAccelComputeMemoryUsage: ") + optixGetErrorString(r); return SIZE_MAX; }
  const size_t inputs = nVerts * sizeof(float3) + nTris * (sizeof(uint3) + (slotted ? sizeof(uint32_t) : 0));
  return std::max(inputs + sz.tempSizeInBytes + sz.outputSizeInBytes, 2 * sz.outputSizeInBytes);
#else
  (void)nVerts; (void)slotted; (void)err;
  return 0;
#endif
}

// Frees the per-run device buffers: the chunk buffers (visibility, reflected-light rows, reduce scratch and outputs, views'
// classes and distances) and, with sensors, the sensor points, normals and ids and views' labels. They grow back on the next run.
void gpu_trim(Gpu& g, bool sensors) {
  cudaFree(g.dVis); g.dVis = nullptr; g.visCap = 0;
  cudaFree(g.dDc); g.dDc = nullptr; g.dcCap = 0;
  cudaFree(g.dScratch); g.dScratch = nullptr; g.scratchCap = 0;
  cudaFree(g.dOut); g.dOut = nullptr; g.outCap = 0;
  cudaFree(g.dView); g.dView = nullptr; g.viewCap = 0; g.viewN = 0;
  if (sensors) {
    cudaFree(g.dP); cudaFree(g.dN); cudaFree(g.dId); cudaFree(g.dLabel);
    g.dP = g.dN = nullptr; g.dId = nullptr; g.dLabel = nullptr;
    g.nSensors = 0;
  }
}

// CUDA: the scene built on the host (bvh.cpp), one upload; buildMs = the wall time of both.
static bool build_cuda(Gpu& g, const Tris& t, const std::vector<Slot>& slots, bool slotted, std::string& err) {
  const auto t0 = std::chrono::steady_clock::now();
  std::vector<float4> blob;
  if (!bvh_build(t, slots, slotted, blob, err)) return false;
  const size_t bytes = blob.size() * sizeof(float4);
  if (!upload(&g.dGas, blob.data(), bytes, err)) return false;
  g.gas = reinterpret_cast<unsigned long long>(g.dGas);
  g.stats.gasBytes = bytes; g.stats.buildTempBytes = 0; g.stats.buildOutputBytes = bytes;
  g.stats.buildMs += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
  return true;
}

#if DAYLIGHT_OPTIX
// tmp[0..4] = verts, indices, build temp, uncompacted output, slot per triangle; the caller frees whatever is left.
static bool build_optix(Gpu& g, const Tris& t, const std::vector<Slot>& slots, bool slotted, void** tmp, std::string& err) {
  if (slotted && slots.size() > g.maxSbt) { err = std::to_string(slots.size()) + " optics slots exceed the GPU's " + std::to_string(g.maxSbt) + " per scene"; return false; }
  if (!upload(&tmp[0], t.v.data(), t.v.size() * sizeof(float3), err) || !upload(&tmp[1], t.i.data(), t.i.size() * sizeof(uint3), err) ||
      (slotted && !upload(&tmp[4], t.slot.data(), t.slot.size() * sizeof(uint32_t), err))) return false;
  std::vector<unsigned> flags(slotted ? slots.size() : 1, OPTIX_GEOMETRY_FLAG_DISABLE_ANYHIT);   // any-hit only where light passes,
  for (size_t s = 0; slotted && s < slots.size(); ++s)                                          // once per crossing
    if (slots[s].tau > 0) flags[s] = OPTIX_GEOMETRY_FLAG_REQUIRE_SINGLE_ANYHIT_CALL;
  const CUdeviceptr vb = reinterpret_cast<CUdeviceptr>(tmp[0]);
  OptixBuildInput bi = {};
  bi.type = OPTIX_BUILD_INPUT_TYPE_TRIANGLES;
  bi.triangleArray.vertexFormat = OPTIX_VERTEX_FORMAT_FLOAT3;
  bi.triangleArray.vertexStrideInBytes = sizeof(float3);
  bi.triangleArray.numVertices = static_cast<unsigned>(t.v.size());
  bi.triangleArray.vertexBuffers = &vb;
  bi.triangleArray.indexFormat = OPTIX_INDICES_FORMAT_UNSIGNED_INT3;
  bi.triangleArray.indexStrideInBytes = sizeof(uint3);
  bi.triangleArray.numIndexTriplets = static_cast<unsigned>(t.i.size());
  bi.triangleArray.indexBuffer = reinterpret_cast<CUdeviceptr>(tmp[1]);
  bi.triangleArray.flags = flags.data();
  bi.triangleArray.numSbtRecords = static_cast<unsigned>(flags.size());
  if (slotted) {
    bi.triangleArray.sbtIndexOffsetBuffer = reinterpret_cast<CUdeviceptr>(tmp[4]);
    bi.triangleArray.sbtIndexOffsetSizeInBytes = sizeof(uint32_t);
    bi.triangleArray.sbtIndexOffsetStrideInBytes = sizeof(uint32_t);
  }
  OptixAccelBuildOptions bo = {};
  bo.buildFlags = OPTIX_BUILD_FLAG_PREFER_FAST_TRACE | OPTIX_BUILD_FLAG_ALLOW_COMPACTION;
  bo.operation = OPTIX_BUILD_OPERATION_BUILD;
  OptixAccelBufferSizes sz = {};
  OX(optixAccelComputeMemoryUsage(g.ctx, &bo, &bi, 1, &sz));
  g.stats.buildTempBytes = sz.tempSizeInBytes;
  g.stats.buildOutputBytes = sz.outputSizeInBytes;
  const size_t outBytes = (sz.outputSizeInBytes + 7) & ~size_t(7);
  CU(cudaMalloc(&tmp[2], sz.tempSizeInBytes));
  CU(cudaMalloc(&tmp[3], outBytes + sizeof(size_t)));
  OptixAccelEmitDesc emit = {};
  emit.type = OPTIX_PROPERTY_TYPE_COMPACTED_SIZE;
  emit.result = reinterpret_cast<CUdeviceptr>(tmp[3]) + outBytes;
  CU(cudaEventRecord(g.ev[0]));
  OX(optixAccelBuild(g.ctx, 0, &bo, &bi, 1, reinterpret_cast<CUdeviceptr>(tmp[2]), sz.tempSizeInBytes,
                     reinterpret_cast<CUdeviceptr>(tmp[3]), sz.outputSizeInBytes, &g.gas, &emit, 1));
  size_t compacted = 0;
  CU(cudaMemcpy(&compacted, reinterpret_cast<void*>(emit.result), sizeof compacted, cudaMemcpyDeviceToHost));
  for (int k : {0, 1, 2, 4}) { cudaFree(tmp[k]); tmp[k] = nullptr; }   // inputs + temp freed before compaction
  if (compacted < sz.outputSizeInBytes) {
    CU(cudaMalloc(&g.dGas, compacted));
    OX(optixAccelCompact(g.ctx, 0, g.gas, reinterpret_cast<CUdeviceptr>(g.dGas), compacted, &g.gas));
    g.stats.gasBytes = compacted;
  } else {
    g.dGas = tmp[3]; tmp[3] = nullptr;
    g.stats.gasBytes = sz.outputSizeInBytes;
  }
  CU(cudaEventRecord(g.ev[1])); CU(cudaEventSynchronize(g.ev[1]));
  float ms = 0; CU(cudaEventElapsedTime(&ms, g.ev[0], g.ev[1]));
  g.stats.buildMs += ms;
  return true;
}
#endif

// Per-triangle slots (OptiX: SBT offsets) only when a slot transmits or perSlot: they grow the GAS ~18 % and cost ~6 %
// GRays/s (--bench), and with every slot opaque (and, for the bounce pass, of one rho) one record behaves the same.
static bool build(Gpu& g, const Tris& t, const std::vector<Slot>& slots, bool perSlot, void** tmp, std::string& err) {
  if (!t.slot.empty() && (t.slot.size() != t.i.size() || std::any_of(t.slot.begin(), t.slot.end(), [&](uint32_t s) { return s >= slots.size(); }))) {
    err = "gpu_build: a triangle's slot has no Slot"; return false;
  }
  const bool slotted = perSlot || std::any_of(slots.begin(), slots.end(), [](const Slot& s) { return s.tau > 0; });
  if (slotted && t.slot.size() != t.i.size()) { err = "gpu_build: per-slot records need a slot per triangle"; return false; }
#if DAYLIGHT_OPTIX
  if (g.optix) return build_optix(g, t, slots, slotted, tmp, err);
#endif
  (void)tmp;
  return build_cuda(g, t, slots, slotted, err);
}

bool gpu_build(Gpu& g, const Tris& t, const std::vector<Slot>& slots, std::string& err, bool perSlot) {
  cudaFree(g.dGas); g.dGas = nullptr; g.gas = 0; g.stats.gasBytes = 0;
  if (t.i.empty()) return true;   // empty scene: traversable 0 = every ray misses
  void* tmp[5] = {};
  const bool ok = build(g, t, slots, perSlot, tmp, err);
  for (void* p : tmp) cudaFree(p);
  if (!ok) { cudaFree(g.dGas); g.dGas = nullptr; g.gas = 0; }
  return ok;
}

bool gpu_set_slots(Gpu& g, const std::vector<Slot>& slots, std::string& err) {
  if (!g.optix) {   // CUDA: the plain array the slot words index
    const std::vector<Slot> s = slots.empty() ? std::vector<Slot>{Slot{}} : slots;
    if (!grow(reinterpret_cast<void**>(&g.dSlots), &g.slotsCap, s.size() * sizeof(Slot), err)) return false;
    CU(cudaMemcpy(g.dSlots, s.data(), s.size() * sizeof(Slot), cudaMemcpyHostToDevice));
    return true;
  }
#if DAYLIGHT_OPTIX
  struct alignas(OPTIX_SBT_RECORD_ALIGNMENT) Rec { char header[OPTIX_SBT_RECORD_HEADER_SIZE]; Slot s; };
  std::vector<Rec> rec(5 + std::max<size_t>(1, slots.size()));   // the four raygens, miss, one hit record per slot
  for (size_t k = 0; k < rec.size(); ++k) {
    std::memcpy(rec[k].header, g.hdr[std::min<size_t>(k, 5)], sizeof rec[k].header);
    rec[k].s = k >= 5 && k - 5 < slots.size() ? slots[k - 5] : Slot{};
  }
  if (!grow(&g.dSbt, &g.sbtCap, rec.size() * sizeof(Rec), err)) return false;
  CU(cudaMemcpy(g.dSbt, rec.data(), rec.size() * sizeof(Rec), cudaMemcpyHostToDevice));
  const CUdeviceptr base = reinterpret_cast<CUdeviceptr>(g.dSbt);
  for (int k = 0; k < 4; ++k) {
    OptixShaderBindingTable& s = g.sbt[k];
    s.raygenRecord = base + k * sizeof(Rec);
    s.missRecordBase = base + 4 * sizeof(Rec);     s.missRecordStrideInBytes = sizeof(Rec);     s.missRecordCount = 1;
    s.hitgroupRecordBase = base + 5 * sizeof(Rec); s.hitgroupRecordStrideInBytes = sizeof(Rec); s.hitgroupRecordCount = unsigned(rec.size() - 5);
  }
#endif
  return true;
}

#if DAYLIGHT_OPTIX
static_assert(sizeof(OptixTraversableHandle) == sizeof(unsigned long long), "GasSlot::gas holds an OptixTraversableHandle");
#endif
GasSlot gpu_detach(Gpu& g) {
  GasSlot s{g.dGas, g.gas, g.stats.gasBytes};
  g.dGas = nullptr; g.gas = 0; g.stats.gasBytes = 0;
  return s;
}
void gpu_attach(Gpu& g, GasSlot s) {
  cudaFree(g.dGas);
  g.dGas = s.dGas; g.gas = s.gas; g.stats.gasBytes = s.bytes;
}
void gpu_free(GasSlot& s) { cudaFree(s.dGas); s = GasSlot{}; }
size_t gpu_free_bytes() { size_t f = 0, t = 0; return cudaMemGetInfo(&f, &t) == cudaSuccess ? f : 0; }

bool gpu_set_scene(Gpu& g, const Sensors& s, const std::vector<float3>& dirs, std::string& err, const std::vector<uint32_t>& ids) {
  g.nSensors = s.p.size(); g.nDir = dirs.size(); g.nWords = (g.nDir + 31) / 32;
  cudaFree(g.dId); g.dId = nullptr;   // none given: gpu_bounce seeds sensor i as sensor i
  return (ids.empty() || upload((void**)&g.dId, ids.data(), ids.size() * sizeof(uint32_t), err)) &&
         upload((void**)&g.dP, s.p.data(), s.p.size() * sizeof(float3), err) &&
         upload((void**)&g.dN, s.n.data(), s.n.size() * sizeof(float3), err) &&
         upload((void**)&g.dD, dirs.data(), dirs.size() * sizeof(float3), err);
}

// ------------------------------------------------------------------ trace / reduce / series
bool gpu_trace(Gpu& g, size_t i0, size_t nc, unsigned rayFlags, std::string& err, const std::atomic<bool>* cancel) {
  if (i0 + nc > g.nSensors) { err = "gpu_trace: sensor range exceeds the scene"; return false; }
  g.bytes = !(rayFlags & kRayNoAnyhit);   // any-hit runs: fractional transmittance needs bytes
  if (!grow(&g.dVis, &g.visCap, g.bytes ? g.nDir * nc : g.nWords * nc * sizeof(unsigned), err)) return false;
  g.i0 = i0;
  if (nc == 0 || g.nWords == 0) return true;
  // Each sub-launch is sized from the previous one's time, well under the 2 s Windows TDR: ~150 ms, first 4096 sensors,
  // at least 1024. With any-hit a ray can cost thousands of opaque ones (a call per crossing, no early exit near tau 1):
  // byte mode starts at 2^13 threads (2^18 rays, about a full GPU: a thread traces its 32 directions in turn, so a
  // smaller launch is hardly shorter), never goes below that, aims at 30 ms and at most doubles.
  // The CUDA backend starts at 2^11 threads: its crossings cost ~4x OptiX's, and a launch that leaves most of the
  // GPU idle ends sooner (the --bench boxes all at tau 1 on a 2060 throttled to 300 MHz: 2.8 s per 2^13 threads, where
  // OptiX took 0.63 s).
  // ponytail: sensors > ~60x costlier than the previous launch's can pass the TDR; split a thread's directions over
  // launches if that shows up. And a launch that cannot shrink lasts as long as its costliest threads: the CUDA
  // backend's suns by time of day (run.cpp) give a word 32 suns of one height, so with every box at tau 1 the lowest
  // suns' threads run on while the others have ended (longest launch 203 -> 422 ms, the case 105 -> 220 s); launch
  // word ranges of like suns for more sensors (D, nDir and bytes offset: no kernel change) if such scenes matter
  const bool any = g.bytes;
  const double targetMs = any ? 30 : 150;
  const size_t nMin = any ? std::max<size_t>(1, (size_t(1) << (g.optix ? 13 : 11)) / g.nWords) : 1024;
  size_t done = 0, n = std::min(any ? nMin : 4096, nc);
  while (done < nc) {
    if (cancel && cancel->load()) { err = "cancelled"; return false; }   // a chunk can take minutes on a slow GPU
    // params.nc is the row stride of the whole chunk; the sub-launch writes its slice bits[w*nc + done + i] / bytes[d*nc + done + i].
    unsigned* bits = g.bytes ? nullptr : static_cast<unsigned*>(g.dVis) + done;
    unsigned char* bytes = g.bytes ? static_cast<unsigned char*>(g.dVis) + done : nullptr;
    Params p = {g.gas, g.dP + i0 + done, g.dN + i0 + done, g.dD, (unsigned)g.nDir, (unsigned)nc, rayFlags, 0, bits, bytes};
    float ms = 0;
    if (!trace_launch(g, g.bytes ? kBytes : kBits, p, n, g.nWords, ms, err)) return false;
    g.stats.traceMs += ms; g.stats.rays += n * g.nDir; g.stats.launches++;
    done += n;
    const double want = double(n) * targetMs / std::max<double>(ms, 1e-3);
    n = std::min({std::max<size_t>(want > 1e12 ? size_t(1) << 40 : size_t(want), nMin), any ? 2 * n : nc, nc - done});
  }
  return true;
}

bool gpu_bounce(Gpu& g, size_t i0, size_t nc, unsigned rayFlags, const Bounce& b, std::string& err) {
  if (i0 + nc > g.nSensors) { err = "gpu_bounce: sensor range exceeds the scene"; return false; }
  const Patches pa = make_patches(b.mf);
  g.nBins = size_t(pa.P) + 1; g.dcN = nc; g.dcI0 = i0;
  if (!grow(&g.dDc, &g.dcCap, g.nBins * nc * sizeof(float), err)) return false;
  if (nc == 0) return true;
  CU(cudaMemset(g.dDc, 0, g.nBins * nc * sizeof(float)));
  // Every round runs the whole chunk over the steps [done, done + n) of the samples, in launches of m sensors: a path costs a few
  // closest hits, varying with the scene and N, so n starts at 2^13 / nc samples, 1 to 64 (a thread's run in turn, at
  // most 64 per sensor), and m at 2^14 sensors; a launch aims at 100 ms. While n is 1, m grows to the whole chunk
  // (the usual case after the first round: one launch per round from then on) or shrinks, to 2^13 at least; then n
  // grows, at most doubling. One sample of ~450k sensors (a whole chunk then; 2^18 now) took 0.09 s on OptiX in
  // --bench's box pile, the slowest scene measured, but seconds on the CUDA backend with the GPU throttled to 300 MHz.
  // Rows do not depend on how sensors or samples are launched (see the raygen).
  // ponytail: one thread per sensor keeps the row sums ordered without atomics, so small chunks (sky density 4: 29k
  // sensors) idle the GPU in launch tails where path costs vary widely (--bench's boxes, not a city); give each thread a
  // slice of a sensor's samples, with per-slice rows summed in order, if that matters
  const double rad = b.north * 3.14159265358979323846 / 180;
  Params p = {};
  p.gas = g.gas; p.P = g.dP + i0; p.N = g.dN + i0; p.nc = unsigned(nc); p.rayFlags = rayFlags;
  p.dc = static_cast<float*>(g.dDc); p.i0 = unsigned(i0); p.M = b.M; p.bounces = b.N; p.mf = unsigned(b.mf); p.nBins = unsigned(g.nBins);
  p.alpha = pa.alpha; p.cosN = float(std::cos(rad)); p.sinN = float(std::sin(rad));
  const size_t mMin = std::min<size_t>(nc, size_t(1) << 13);
  for (size_t done = 0, m = std::min<size_t>(nc, size_t(1) << 14), n = std::clamp<size_t>((size_t(1) << 13) / nc, 1, 64); done < b.M;) {
    n = std::min<size_t>(n, b.M - done);
    p.s0 = unsigned(done); p.s1 = unsigned(done + n);
    double ms = 0;   // the longest launch of this round
    for (size_t a = 0; a < nc; a += m) {
      if (b.cancel && b.cancel->load()) { err = "cancelled"; return false; }
      p.P = g.dP + i0 + a; p.N = g.dN + i0 + a; p.i0 = unsigned(i0 + a); p.dc = static_cast<float*>(g.dDc) + a;
      p.id = g.dId ? g.dId + i0 + a : nullptr;
      float t = 0;
      if (!trace_launch(g, kBounce, p, std::min(m, nc - a), 1, t, err)) return false;
      g.stats.bounceMs += t; g.stats.bounceLaunches++;
      ms = std::max<double>(ms, t);
    }
    g.stats.paths += n * nc;
    done += n;
    double more = 100 / std::max(ms, 1e-3);   // how much more work a launch may hold
    if (n == 1 && (m < nc || more < 0.5)) {   // first in sensors, up to the whole chunk; the rest in samples
      size_t m1 = size_t(std::clamp(double(m) * more, double(mMin), double(nc)));
      if (m1 < nc) m1 = std::max(mMin, m1 & ~size_t(31));   // launches start whole warps into the chunk (rt_sample's warps; run.cpp starts chunks of 32 or more at such)
      more *= double(m) / double(m1);
      m = m1;
    }
    n = std::max<size_t>(1, std::min<size_t>(2 * n, more > 1e9 ? size_t(1e9) : size_t(double(n) * more)));
  }
  return true;
}

bool gpu_set_labels(Gpu& g, const std::vector<uint8_t>& label, std::string& err) { return upload(&g.dLabel, label.data(), label.size(), err); }

bool gpu_view(Gpu& g, size_t i0, size_t nc, unsigned rayFlags, const ViewLaunch& v, size_t& launch, std::string& err) {
  if (i0 + nc > g.nSensors) { err = "gpu_view: sensor range exceeds the scene"; return false; }
  const size_t K = size_t(v.nAz) * v.nEl, nWords = (K + 31) / 32, sines = view_dist(nc * K) + view_dist(nc * K * sizeof(float));
  if (!grow(&g.dView, &g.viewCap, sines + v.nEl * sizeof(float2), err)) return false;
  g.viewN = nc; g.viewK = K; g.viewI0 = i0; g.view = v; g.view.rowSin = nullptr;
  char* b = static_cast<char*>(g.dView);
  CU(cudaMemcpy(b + sines, v.rowSin, v.nEl * sizeof(float2), cudaMemcpyHostToDevice));
  if (nc == 0 || K == 0) return true;
  const double rad = v.north * 3.14159265358979323846 / 180;
  Params p = {};
  p.gas = g.gas; p.rayFlags = rayFlags; p.cosN = float(std::cos(rad)); p.sinN = float(std::sin(rad));
  p.label = static_cast<const unsigned char*>(g.dLabel); p.rowSin = reinterpret_cast<const float2*>(b + sines);
  p.nAz = v.nAz; p.nEl = v.nEl; p.az0 = v.az0; p.dAz = v.dAz;
  p.world = v.world; p.level = v.level; p.cull = v.cull; p.jitter = v.jitter; p.nS = v.nS; p.back = v.back; p.vground = v.vground; p.groundZ = v.groundZ;
  // Closest hits cost as varied as gpu_trace's byte mode (a street's rays end at the next facade, a roof's cross the
  // city), so its policy: 2^13 threads first and at least, then ~40 ms, at most doubling.
  // ponytail: the size carries across chunks, so sensors > ~50x costlier than the previous launch's (open views, then a
  // box pile like daylight's --bench: 60-90x) can pass the 2 s TDR; cap a launch's rays if that shows up
  const size_t nMin = std::max<size_t>(1, (size_t(1) << 13) / nWords);
  size_t n = std::max(launch, nMin);
  p.nc = unsigned(nc);   // the row stride: a sub-launch writes its slice cls[d*nc + done + i]
  for (size_t done = 0; done < nc;) {
    if (v.cancel && v.cancel->load()) { err = "cancelled"; return false; }
    const size_t m = std::min(n, nc - done);
    p.P = g.dP + i0 + done; p.N = g.dN + i0 + done; p.i0 = unsigned(i0 + done);
    p.cls = reinterpret_cast<unsigned char*>(b) + done; p.dist = reinterpret_cast<float*>(b + view_dist(nc * K)) + done;
    float ms = 0;
    if (!trace_launch(g, kView, p, m, nWords, ms, err)) return false;
    g.stats.traceMs += ms; g.stats.rays += m * K; g.stats.launches++;
    done += m;
    const double want = double(m) * 40 / std::max<double>(ms, 1e-3);
    n = std::max(nMin, std::min(2 * n, want > 1e12 ? size_t(1) << 40 : size_t(want)));
  }
  launch = n;
  return true;
}

bool gpu_reduce(Gpu& g, size_t nc, const float* W, bool useCos, double* out, std::string& err) {
  if (nc == 0) return true;
  if (!grow(&g.dScratch, &g.scratchCap, g.nDir * sizeof(float), err) || !grow(&g.dOut, &g.outCap, nc * sizeof(double), err)) return false;
  CU(cudaMemcpy(g.dScratch, W, g.nDir * sizeof(float), cudaMemcpyHostToDevice));
  const auto launch = [&](auto vis) {
    k_reduce<<<unsigned((nc + 255) / 256), 256>>>((unsigned)nc, (unsigned)g.nWords, vis, g.dN + g.i0, g.dD,
                                                   static_cast<const float*>(g.dScratch), useCos, static_cast<double*>(g.dOut));
  };
  if (g.bytes) launch(Bytes{static_cast<const unsigned char*>(g.dVis), (unsigned)nc, (unsigned)g.nDir});
  else launch(Bits{static_cast<const unsigned*>(g.dVis), (unsigned)nc});
  CU(cudaGetLastError());
  CU(cudaMemcpy(out, g.dOut, nc * sizeof(double), cudaMemcpyDeviceToHost));
  return true;
}

bool gpu_reduce_dc(Gpu& g, size_t nc, const float* W, double* out, std::string& err) {
  if (nc == 0) return true;
  if (nc != g.dcN) { err = "gpu_reduce_dc: no gpu_bounce rows for this chunk"; return false; }
  if (!grow(&g.dScratch, &g.scratchCap, g.nBins * sizeof(float), err) || !grow(&g.dOut, &g.outCap, nc * sizeof(double), err)) return false;
  CU(cudaMemcpy(g.dScratch, W, g.nBins * sizeof(float), cudaMemcpyHostToDevice));
  k_reduce<<<unsigned((nc + 255) / 256), 256>>>((unsigned)nc, unsigned((g.nBins + 31) / 32), Dc{static_cast<const float*>(g.dDc), (unsigned)nc, (unsigned)g.nBins},
                                                 g.dN + g.dcI0, g.dD, static_cast<const float*>(g.dScratch), 0, static_cast<double*>(g.dOut));
  CU(cudaGetLastError());
  CU(cudaMemcpy(out, g.dOut, nc * sizeof(double), cudaMemcpyDeviceToHost));
  return true;
}

bool gpu_series(Gpu& g, size_t nc, const SeriesIn& in, float* E, std::string& err) {
  if (nc == 0 || in.T <= 0) return true;
  if (in.Sdc && nc != g.dcN) { err = "gpu_series: no gpu_bounce rows for this chunk"; return false; }
  const size_t T = size_t(in.T);
  // one packed upload: row | wsky | S | g | G | sunStep | sunVec | sunW | Sdc (each 256-byte aligned)
  const void* src[9] = {in.row, in.wsky, in.S, in.g, in.G, in.sunStep, in.sunVec, in.sunW, in.Sdc};
  const size_t len[9] = {in.nSky * 4, in.nSky * 4, size_t(in.P) * T * 4, T * 4, nc * 4, in.nSun * 4, in.nSun * sizeof(float3), in.nSun * 4,
                         in.Sdc ? g.nBins * T * 4 : 0};
  size_t off[9], total = 0;
  for (int k = 0; k < 9; ++k) { off[k] = total; total += (len[k] + 255) & ~size_t(255); }
  std::vector<char> h(total);
  for (int k = 0; k < 9; ++k) if (len[k]) std::memcpy(h.data() + off[k], src[k], len[k]);
  if (!grow(&g.dScratch, &g.scratchCap, total, err) || !grow(&g.dOut, &g.outCap, nc * T * sizeof(float), err)) return false;
  CU(cudaMemcpy(g.dScratch, h.data(), total, cudaMemcpyHostToDevice));
  const char* b = static_cast<const char*>(g.dScratch);
  const auto launch = [&](auto vis) {
    k_series<<<unsigned((nc + 255) / 256), 256>>>((unsigned)nc, vis, g.dN + g.i0, g.dD, in.nSky,
        reinterpret_cast<const int*>(b + off[0]), reinterpret_cast<const float*>(b + off[1]), reinterpret_cast<const float*>(b + off[2]),
        in.T, reinterpret_cast<const float*>(b + off[3]), reinterpret_cast<const float*>(b + off[4]), in.sun0, in.nSun,
        reinterpret_cast<const int*>(b + off[5]), reinterpret_cast<const float3*>(b + off[6]), reinterpret_cast<const float*>(b + off[7]),
        static_cast<float*>(g.dOut));
  };
  if (g.bytes) launch(Bytes{static_cast<const unsigned char*>(g.dVis), (unsigned)nc, (unsigned)g.nDir});
  else launch(Bits{static_cast<const unsigned*>(g.dVis), (unsigned)nc});
  if (in.Sdc)
    k_series_dc<<<unsigned((nc + 255) / 256), 256>>>((unsigned)nc, Dc{static_cast<const float*>(g.dDc), (unsigned)nc, (unsigned)g.nBins},
                                                     reinterpret_cast<const float*>(b + off[8]), in.T, static_cast<float*>(g.dOut));
  CU(cudaGetLastError());
  CU(cudaMemcpy(E, g.dOut, nc * T * sizeof(float), cudaMemcpyDeviceToHost));
  return true;
}

bool gpu_reduce_view(Gpu& g, size_t nc, const std::vector<double>& wRow, unsigned nClass, double farDist, const std::vector<float>& reach,
                     bool glazing, unsigned isoDim, double* out, std::string& err) {
  if (nc == 0) return true;
  if (nc != g.viewN) { err = "gpu_reduce_view: no gpu_view for this chunk"; return false; }
  if (nClass > kViewClasses || reach.size() > 8) { err = "gpu_reduce_view: at most 16 groups and 8 reach distances"; return false; }
  const size_t NA = 3 * nClass + 1 + reach.size() + (glazing ? 1 : 0) + (isoDim ? 1 : 0);
  if (!grow(&g.dScratch, &g.scratchCap, wRow.size() * sizeof(double), err) || !grow(&g.dOut, &g.outCap, nc * NA * sizeof(double), err)) return false;
  CU(cudaMemcpy(g.dScratch, wRow.data(), wRow.size() * sizeof(double), cudaMemcpyHostToDevice));
  Reach r = {};
  std::copy(reach.begin(), reach.end(), r.d);
  const char* b = static_cast<const char*>(g.dView);
  const ViewLaunch& v = g.view;
  Iso iso;
  iso.dim = isoDim; iso.world = v.world; iso.jitter = v.jitter; iso.i0 = unsigned(g.viewI0); iso.nS = v.nS; iso.back = v.back;
  iso.nAz = v.nAz; iso.nEl = v.nEl; iso.az0 = v.az0; iso.dAz = v.dAz; iso.farF = float(farDist);
  iso.rowSin = reinterpret_cast<const float2*>(b + view_dist(nc * g.viewK) + view_dist(nc * g.viewK * sizeof(float)));   // as gpu_view put them
  k_view<<<unsigned((nc + 7) / 8), 256>>>((unsigned)nc, (unsigned)g.viewK, v.nAz, reinterpret_cast<const unsigned char*>(b),
                                         reinterpret_cast<const float*>(b + view_dist(nc * g.viewK)), static_cast<const double*>(g.dScratch),
                                         nClass, float(farDist), std::log(farDist), (unsigned)reach.size(), r, glazing ? 1u : 0u, isoDim ? 1u : 0u,
                                         static_cast<double*>(g.dOut));
  if (isoDim)
    k_iso<<<unsigned((nc + 7) / 8), 256>>>((unsigned)nc, reinterpret_cast<const unsigned char*>(b), reinterpret_cast<const float*>(b + view_dist(nc * g.viewK)),
                                          iso, unsigned(NA), unsigned(NA - 1), static_cast<double*>(g.dOut));
  CU(cudaGetLastError());
  CU(cudaMemcpy(out, g.dOut, nc * NA * sizeof(double), cudaMemcpyDeviceToHost));
  return true;
}

bool gpu_download_bits(Gpu& g, size_t nc, std::vector<uint32_t>& out, std::string& err) {
  if (g.bytes) { err = "gpu_download_bits: the last trace wrote bytes"; return false; }
  out.resize(g.nWords * nc);
  if (!out.empty()) CU(cudaMemcpy(out.data(), g.dVis, out.size() * sizeof(uint32_t), cudaMemcpyDeviceToHost));
  return true;
}

bool gpu_download_bytes(Gpu& g, size_t nc, std::vector<uint8_t>& out, std::string& err) {
  if (!g.bytes) { err = "gpu_download_bytes: the last trace wrote bits"; return false; }
  out.resize(g.nDir * nc);
  if (!out.empty()) CU(cudaMemcpy(out.data(), g.dVis, out.size(), cudaMemcpyDeviceToHost));
  return true;
}

bool gpu_download_dc(Gpu& g, size_t nc, std::vector<float>& out, std::string& err) {
  if (nc != g.dcN) { err = "gpu_download_dc: no gpu_bounce rows for this chunk"; return false; }
  out.resize(g.nBins * nc);
  if (!out.empty()) CU(cudaMemcpy(out.data(), g.dDc, out.size() * sizeof(float), cudaMemcpyDeviceToHost));
  return true;
}

bool gpu_download_view(Gpu& g, size_t nc, std::vector<uint8_t>& cls, std::vector<float>& dist, std::string& err) {
  if (nc != g.viewN) { err = "gpu_download_view: no gpu_view for this chunk"; return false; }
  const size_t K = g.viewK;
  std::vector<uint8_t> c(nc * K);   // the device's [K x nc]
  std::vector<float> t(nc * K);
  const char* b = static_cast<const char*>(g.dView);
  if (!c.empty()) {
    CU(cudaMemcpy(c.data(), b, c.size(), cudaMemcpyDeviceToHost));
    CU(cudaMemcpy(t.data(), b + view_dist(c.size()), t.size() * sizeof(float), cudaMemcpyDeviceToHost));
  }
  cls.resize(nc * K);
  dist.resize(nc * K);
  for (size_t d = 0; d < K; ++d)
    for (size_t i = 0; i < nc; ++i) { cls[i * K + d] = c[d * nc + i]; dist[i * K + d] = t[d * nc + i]; }
  return true;
}

GpuStats gpu_stats(const Gpu& g) { return g.stats; }

unsigned gpu_ray_flags(bool cullBackfaces, bool translucent) {
  return kRayFirstHit | (translucent ? 0u : kRayNoAnyhit) | (cullBackfaces ? kRayCullBack : 0u);
}

unsigned gpu_bounce_flags(bool cullBackfaces) { return kRayNoAnyhit | (cullBackfaces ? kRayCullBack : 0u); }

}  // namespace daylight

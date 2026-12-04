// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// The device programs of both ray tracing backends, one source. Compiled to OptiX-IR and embedded (the OptiX backend), and
// as plain CUDA kernels by trace_cuda.cu with DAYLIGHT_RT_CUDA (the CUDA backend: rt_cuda.cuh's BVH). The backends differ
// in rt_trace and the hit it returns, and in the order a thread takes its work in (RT_WORDS, RT_SAMPLE: identities
// on OptiX, the CUDA backend's in rt_cuda.cuh; every ray stays the same ray); every rule below is shared.
// raygen bits: one launch index per (sensor i, 32-direction word w; the CUDA backend: kRtWords words), bit k of
// bits[w*nc + i] = direction w*32+k is in the sensor's hemisphere and unoccluded; raygen bytes (a slot transmits): one
// launch index per (sensor, word), bytes[d*nc + i] = the transmittance along direction d instead (x255, 0 = culled or
// blocked); raygen bounce: one launch index per sensor, the paths of reflected light (--bounces) binned into
// dc[b*nc + i]; raygen view (views): one launch index per (sensor, word), the class and distance of each direction's
// closest hit into cls / dist[d*nc + i].
#include <cfloat>
#include "glass.h"
#include "params.h"

extern "C" { __constant__ Params params; }

// Waechter & Binder 2019 (Ray Tracing Gems ch. 6): nudge the origin along the normal by a few ulps, scale-aware.
static __forceinline__ __device__ float3 offset_ray(float3 p, float3 n) {
  const float origin = 1.f / 32.f, floatScale = 1.f / 65536.f, intScale = 256.f;
  const int ox = int(intScale * n.x), oy = int(intScale * n.y), oz = int(intScale * n.z);
  const float px = __int_as_float(__float_as_int(p.x) + (p.x < 0.f ? -ox : ox));
  const float py = __int_as_float(__float_as_int(p.y) + (p.y < 0.f ? -oy : oy));
  const float pz = __int_as_float(__float_as_int(p.z) + (p.z < 0.f ? -oz : oz));
  return make_float3(fabsf(p.x) < origin ? p.x + floatScale * n.x : px,
                     fabsf(p.y) < origin ? p.y + floatScale * n.y : py,
                     fabsf(p.z) < origin ? p.z + floatScale * n.z : pz);
}

static __forceinline__ __device__ float3 operator+(float3 a, float3 b) { return make_float3(a.x + b.x, a.y + b.y, a.z + b.z); }
static __forceinline__ __device__ float3 operator-(float3 a, float3 b) { return make_float3(a.x - b.x, a.y - b.y, a.z - b.z); }
static __forceinline__ __device__ float3 operator*(float s, float3 a) { return make_float3(s * a.x, s * a.y, s * a.z); }
static __forceinline__ __device__ float dot(float3 a, float3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }

// A translucent slot's triangle, once per crossing: T *= what passes, tau (porous, or glass with --fresnel off), Radiance
// glass T(cos) of the triangle, or 1 on a thin solid's exit face. h: the crossing (front(), verts(v), dir(): fetched only
// where needed). False when T would round to byte 0 (or is NaN): blocked.
template <class H> static __forceinline__ __device__ bool transmit(const Slot& s, const H& h, float& T) {
  float t = s.tau;
  if ((s.flags & kSlotThin) && h.front() == ((s.flags & kSlotInward) != 0)) t = 1.f;   // entry = front face unless inward
  else if (s.flags & kSlotGlass) {
    float3 v[3];
    h.verts(v);
    const float ax = v[1].x - v[0].x, ay = v[1].y - v[0].y, az = v[1].z - v[0].z;
    const float bx = v[2].x - v[0].x, by = v[2].y - v[0].y, bz = v[2].z - v[0].z;
    const float nx = ay * bz - az * by, ny = az * bx - ax * bz, nz = ax * by - ay * bx;
    const float3 d = h.dir();   // unit (direction table)
    float R;
    glass_TR(fabsf(nx * d.x + ny * d.y + nz * d.z) * rsqrtf(nx * nx + ny * ny + nz * nz), s.tn, t, R);
  }
  T = t * T;
  return T >= 1.f / 510.f;
}

// The backend: rt_trace(o, d, tmin, tmax, flags[, T]) traverses params.gas and returns the hit (closest, or with kRayFirstHit
// the first found; with any-hit on, T = the transmittance product of the translucent crossings, see transmit). The hit:
// hit(), tmax() (its t), verts(v), bary(), front() (the side the ray came from is the front), slot(), prim() (the triangle
// in build order), dir(). RAYGEN(name) { body } defines a raygen entry with its launch index li.
// Every call fixes first hit or closest in its flags (| kRayFirstHit, & ~kRayFirstHit: what params.rayFlags holds for
// that pass anyway), so the CUDA backend compiles the one traversal a call needs, not both behind a branch.
// A thread's first-hit rays from one point may pass its Blocker as the last argument: what blocked the ray before,
// which the CUDA backend tests first (rt_cuda.cuh); OptiX has no use for it.
#ifdef DAYLIGHT_RT_CUDA
#include "rt_cuda.cuh"
#else
#include <optix.h>
static_assert(kRayNoAnyhit == OPTIX_RAY_FLAG_DISABLE_ANYHIT && kRayFirstHit == OPTIX_RAY_FLAG_TERMINATE_ON_FIRST_HIT &&
              kRayCullBack == OPTIX_RAY_FLAG_CULL_BACK_FACING_TRIANGLES, "params.h ray flags are OptiX's");
// OptiX keeps the hit in the thread's hit object: every getter reads it there, on demand (no value more live across the
// traversals than the code asks for), so the hit is valid until the next rt_trace.
struct HitObj {
  __forceinline__ __device__ bool hit() const { return optixHitObjectIsHit(); }
  __forceinline__ __device__ float tmax() const { return optixHitObjectGetRayTmax(); }
  __forceinline__ __device__ void verts(float3 v[3]) const { optixHitObjectGetTriangleVertexData(v); }
  __forceinline__ __device__ float2 bary() const { return optixHitObjectGetTriangleBarycentrics(); }
  __forceinline__ __device__ bool front() const { return optixIsFrontFaceHit(optixHitObjectGetHitKind()); }
  __forceinline__ __device__ Slot slot() const { return *reinterpret_cast<const Slot*>(optixHitObjectGetSbtDataPointer()); }
  __forceinline__ __device__ unsigned prim() const { return optixHitObjectGetPrimitiveIndex(); }
  __forceinline__ __device__ float3 dir() const { return optixHitObjectGetWorldRayDirection(); }
};
static __forceinline__ __device__ HitObj rt_trace(float3 o, float3 d, float tmin, float tmax, unsigned flags) {
  optixTraverse(params.gas, o, d, tmin, tmax, 0.f, OptixVisibilityMask(1), flags, 0, 1, 0);
  return {};
}
static __forceinline__ __device__ HitObj rt_trace(float3 o, float3 d, float tmin, float tmax, unsigned flags, unsigned& T) {
  optixTraverse(params.gas, o, d, tmin, tmax, 0.f, OptixVisibilityMask(1), flags, 0, 1, 0, T);
  return {};
}
struct Blocker {};
static __forceinline__ __device__ HitObj rt_trace(float3 o, float3 d, float tmin, float tmax, unsigned flags, Blocker&) {
  return rt_trace(o, d, tmin, tmax, flags);
}
static __forceinline__ __device__ HitObj rt_trace(float3 o, float3 d, float tmin, float tmax, unsigned flags, unsigned& T, Blocker&) {
  return rt_trace(o, d, tmin, tmax, flags, T);
}
#define RAYGEN(name)                                                                       \
  static __forceinline__ __device__ void rg_##name(uint3 li);                              \
  extern "C" __global__ void __raygen__##name() { rg_##name(optixGetLaunchIndex()); }      \
  static __forceinline__ __device__ void rg_##name(uint3 li)
#define RT_WORDS(w, y) if (const unsigned w = (y); true)   // raygen bits: launch index y is the direction word
#define RT_SAMPLE(j, r0, r1, place) (j)                    // raygen bounce: the sample of step j

// The candidate of the any-hit program, as transmit reads it.
struct AnyHit {
  __forceinline__ __device__ bool front() const { return optixIsFrontFaceHit(); }
  __forceinline__ __device__ void verts(float3 v[3]) const { optixGetTriangleVertexData(v); }   // the current hit: no ALLOW_RANDOM_VERTEX_ACCESS (OptiX 9)
  __forceinline__ __device__ float3 dir() const { return optixGetWorldRayDirection(); }          // one GAS: object = world
};
// A translucent slot's triangle (REQUIRE_SINGLE_ANYHIT_CALL, so once per crossing): payload 0 = the transmittance so far.
extern "C" __global__ void __anyhit__tr() {
  float T = __uint_as_float(optixGetPayload_0());
  const bool passes = transmit(*reinterpret_cast<const Slot*>(optixGetSbtDataPointer()), AnyHit{}, T);
  optixSetPayload_0(__float_as_uint(T));
  if (!passes) optixTerminateRay();   // would round to byte 0 (or NaN): blocked
  optixIgnoreIntersection();
}
extern "C" __global__ void __miss__ms() {}         // never invoked (optixTraverse without shader invocation)
extern "C" __global__ void __closesthit__ch() {}   // ditto; the SBT needs the records
#endif

// The triangle of a hit (one GAS: object = world): hit point p, unit normal n on the side the ray came from,
// ext = its largest edge coordinate from vertex 0, and lift = 2^-20 x ext along n (2 mm at 2 km), what new origins
// leave it by. The hardware intersects relative to the ray origin, ~2^-24 x that extent off (measured: 1.1e-4 m on a
// 2 km quad): without the lift a tenth of the rays leaving a 2 km quad near the origin met it, or its coplanar
// neighbour, again. False when degenerate.
struct Hit { float3 p, n, lift; float ext; bool front; };
static __forceinline__ __device__ bool hit_triangle(const HitObj& o, Hit& h) {
  float3 tv[3];
  o.verts(tv);
  const float2 bc = o.bary();
  const float3 e1 = tv[1] - tv[0], e2 = tv[2] - tv[0];
  const float3 ng = make_float3(e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x);
  const float l2 = dot(ng, ng);
  if (!(l2 > 0.f)) return false;
  h.front = o.front();
  h.n = (h.front ? rsqrtf(l2) : -rsqrtf(l2)) * ng;
  h.p = tv[0] + bc.x * e1 + bc.y * e2;
  h.ext = fmaxf(fmaxf(fmaxf(fabsf(e1.x), fabsf(e1.y)), fmaxf(fabsf(e1.z), fabsf(e2.x))), fmaxf(fabsf(e2.y), fabsf(e2.z)));
  h.lift = (h.ext * 9.5367432e-7f) * h.n;
  return true;
}
// The hit's plane lies within 2^-22 x its triangle's extent of the ray origin (4x the hardware's error), and the ray
// goes on into the side of it the sensor (normal n) faces (h.n, the side the ray came from, is the other): from a sensor,
// its own plane (a large occluder's, near the origin), which such rays meet only through that error; they pass, as tmin
// means them to. A ray into the plane (a tilted sensor's, e.g. a vertex normal where a facade meets the ground) crosses
// it for real and is blocked. ponytail: near the recentred origin offset_ray's 2^-16 m x cos(tilt) is under a km-sized
// triangle's error, so such a ray can still miss the plane (t under tmin: +0.7 % for a 45 deg vertex sensor on a 2 km
// ground); lift sensor origins with the scene's extent if that matters (default numbers move)
static __forceinline__ __device__ bool own_plane(const HitObj& o, const Hit& h, float3 d, float3 n) {
  return o.tmax() * fabsf(dot(d, h.n)) < h.ext * 2.3841858e-7f && dot(n, h.n) <= 0.f;
}
static __forceinline__ __device__ float3 through(const Hit& h) { return offset_ray(h.p, -1.f * h.n) - h.lift; }   // the origin past it

// A visibility ray's reported hit is an own plane of the sensor (normal n): first one comparison, read from the hit
// (no value more live across the visibility traversals), the hit lies under 1/32 m above the sensor's plane, as an own
// plane's does for triangles up to 2^17 m; only then its triangle is fetched. Any other hit blocks the ray.
static __forceinline__ __device__ bool own_hit(const HitObj& o, float3 n) {
  const float3 d = o.dir();
  Hit h;
  return o.tmax() * dot(n, d) < 1.f / 32.f && hit_triangle(o, h) && own_plane(o, h, d, n);
}
// Then the ray is walked again by closest hits (the first hit reported need not be the nearest), on its own line, past
// the sensor's own plane(s): the tmin the rest of the ray goes on from when nothing comes next or, with translucent, a
// translucent slot; 0 = blocked.
static __forceinline__ __device__ float past_own_plane(float3 o, float3 d, float3 n, bool translucent) {
  const unsigned flags = (params.rayFlags & ~kRayFirstHit) | kRayNoAnyhit;
  float tmin = 1e-5f;
  for (unsigned seg = 0; seg < 4; ++seg) {
    const HitObj ho = rt_trace(o, d, tmin, FLT_MAX, flags);
    if (!ho.hit()) return tmin;
    Hit h;
    if (!hit_triangle(ho, h)) return 0.f;
    if (!own_plane(ho, h, d, n)) return translucent && ho.slot().tau > 0.f ? tmin : 0.f;
    tmin = __uint_as_float(__float_as_uint(ho.tmax()) + 1);   // the next float past it
  }
  return 0.f;
}

// Every slot opaque: no payload, no any-hit (the hot path of default runs; byte mode has its own raygen).
RAYGEN(bits) {
  const unsigned i = li.x;
  const float3 n = params.N[i];
  const float3 o = offset_ray(params.P[i], n);
  Blocker last;
  RT_WORDS(w, li.y) {   // the launch index's word; the CUDA backend: its words, one Blocker through all (rt_cuda.cuh)
    unsigned word = 0;
    for (unsigned k = 0; k < 32; ++k) {
      const unsigned d = w * 32 + k;
      if (d >= params.nDir) break;
      const float3 dir = params.D[d];
      if (n.x * dir.x + n.y * dir.y + n.z * dir.z <= 0.f) continue;   // hemisphere cull
      // tmin 1e-5 m: ignore hits at the origin (sensor exactly in an occluder plane), as Radiance does; scenes are in metres
      const HitObj ho = rt_trace(o, dir, 1e-5f, FLT_MAX, params.rayFlags | kRayFirstHit, last);
      if (!ho.hit()) word |= 1u << k;
      else if (own_hit(ho, n) && past_own_plane(o, params.D[d], n, false) > 0.f) word |= 1u << k;   // D reloaded: see own_hit
    }
    params.bits[w * params.nc + i] = word;
  }
}

// Byte mode (a slot transmits): T = the transmittance along the ray, multiplied at every translucent crossing (transmit);
// stays 0 when culled or blocked. Past the sensor's own plane the ray is traced on again.
// ponytail: a translucent own plane still passes its tau where float error meets it (any-hit: no hit reported, or one
// that is not an own plane); test own_plane in transmit (a vertex fetch per porous crossing) if sensors lie on large
// translucent sheets
RAYGEN(bytes) {
  const unsigned i = li.x, w = li.y;
  const float3 n = params.N[i];
  const float3 o = offset_ray(params.P[i], n);
  Blocker last;
  for (unsigned k = 0; k < 32; ++k) {
    const unsigned d = w * 32 + k;
    if (d >= params.nDir) break;
    const float3 dir = params.D[d];
    unsigned t = 0;
    if (n.x * dir.x + n.y * dir.y + n.z * dir.z > 0.f) {   // hemisphere cull
      t = __float_as_uint(1.f);
      const HitObj ho = rt_trace(o, dir, 1e-5f, FLT_MAX, params.rayFlags | kRayFirstHit, t, last);
      if (ho.hit()) {
        t = 0;
        if (own_hit(ho, n)) {
          const float3 dd = params.D[d];   // reloaded: see own_hit
          const float t0 = past_own_plane(o, dd, n, true);
          if (t0 > 0.f) {
            t = __float_as_uint(1.f);
            if (rt_trace(o, dd, t0, FLT_MAX, params.rayFlags | kRayFirstHit, t).hit()) t = 0;
          }
        }
      }
    }
    params.bytes[d * params.nc + i] = (unsigned char)__float2uint_rn(__uint_as_float(t) * 255.f);
  }
}

// Views, a launch index per (sensor, direction word): a warp traces one direction for 32 neighbouring sensors. Direction d = row * nAz +
// column, one point per cell (jitter: uniform in the cell's solid angle, seeded by the global element, d and the side, so
// chunks and launches change nothing; else the cell's middle in azimuth and in sine of elevation), in the sensor's frame
// (forward = n, right = horizontal, up; a level gaze: forward = n turned level, up = +z) or, 360 mode, the world's
// (forward = true north, up = +z). The closest hit
// passes the sensor's own plane as past_own_plane does (at most 4 segments, then an obstruction at the last); its class
// is the hit triangle's label (one build input: primitive index = triangle order); a triangle labelled kLabelPass (glass,
// --transmission on) is passed, at most kMaxPanes of them, and marks the ray kViewGlazed. A ray meeting nothing is sky on or
// above the horizon (dir.z >= 0, as daylight's sky_bin), else ground. A downward ray ends at the virtual ground:
// traced 1 cm past its plane, so geometry lying on it (a terrain at the lowest point, a lake) wins, a ray meeting
// nothing is ground at the plane's distance. A degenerate element (zero normal) traces nothing: all own surface.
RAYGEN(view) {
  const unsigned i = li.x, w = li.y, gi = params.i0 + i;   // gi: the global sensor (seeds)
  const unsigned element = gi / params.nS, side = params.nS == 2 ? gi % 2 : params.back;
  const float3 n = params.N[i];
  const float3 o = offset_ray(params.P[i], n);
  const float inf = __int_as_float(0x7f800000);
  const bool none = !(dot(n, n) > 0.f);
  float3 f, r, u;
  if (params.world) { f = make_float3(-params.sinN, params.cosN, 0.f); r = make_float3(params.cosN, params.sinN, 0.f); u = make_float3(0.f, 0.f, 1.f); }
  else {   // right = n x z normalised (a level gaze: forward = n's horizontal part, so up = +z); within 1e-3 of straight
           // up or down (float noise on a flat roof), no level direction: forward = n, right = east turned by --north,
           // made square to n
    const float l = sqrtf(n.x * n.x + n.y * n.y);
    f = n;
    if (l > 1e-3f) {
      r = make_float3(n.y / l, -n.x / l, 0.f);
      if (params.level) f = make_float3(n.x / l, n.y / l, 0.f);
    } else {
      r = make_float3(params.cosN, params.sinN, 0.f);
      if (l > 0.f) { r = r - dot(r, n) * n; r = rsqrtf(dot(r, r)) * r; }
    }
    u = make_float3(r.y * f.z - r.z * f.y, r.z * f.x - r.x * f.z, r.x * f.y - r.y * f.x);
  }
  const unsigned K = params.nAz * params.nEl;
  for (unsigned k = 0; k < 32; ++k) {
    const unsigned d = w * 32 + k;
    if (d >= K) break;
    const float3 l = view_local(d, params.nAz, params.rowSin, params.az0, params.dAz, params.jitter, element, side);
    const float3 dir = l.x * r + l.y * f + l.z * u;
    unsigned char cl = 2;
    float t = inf;
    if (none || (params.cull && dot(n, dir) <= 0.f)) cl = 254;   // degenerate, or behind the sensor (360, offset 0, blocking mesh)
    else if (params.vground && dir.z < 0.f && !(o.z > params.groundZ)) { cl = 1; t = 0.1f; }   // eye on or below the plane
    else {
      const bool plane = params.vground && dir.z < 0.f;
      const float tg = plane ? (o.z - params.groundZ) / -dir.z : inf;
      const float tmax = plane ? (o.z - params.groundZ + 0.01f) / -dir.z : FLT_MAX;
      float tmin = 1e-5f;
      unsigned own = 0, panes = 0;
      for (;;) {
        const HitObj ho = rt_trace(o, dir, tmin, tmax, params.rayFlags & ~kRayFirstHit);
        if (!ho.hit()) { cl = dir.z >= 0.f ? 0 : 1; t = tg; break; }   // tg: inf unless the plane ends it
        t = ho.tmax();
        if (own_hit(ho, n)) { if (++own == 4) break; }   // the sensor's own plane: 4 segments, then an obstruction at the last
        else {
          const unsigned char lb = params.label ? params.label[ho.prim()] : 2;
          if (lb != kLabelPass) { cl = lb; break; }
          if (++panes > kMaxPanes) break;   // glass (--transmission on): passed; past kMaxPanes an obstruction at the last
        }
        tmin = __uint_as_float(__float_as_uint(t) + 1);   // the next float past it
      }
      if (panes) cl |= kViewGlazed;   // cl < 128 here (254 is the culled branch above)
    }
    const size_t at = size_t(d) * params.nc + i;   // direction-major: a warp's 32 sensors store side by side
    params.cls[at] = cl;
    params.dist[at] = t;
  }
}

// Cosine-weighted direction about unit n: sin^2 theta = u, azimuth 2 pi v (basis: Duff et al. 2017, JCGT 6(1)).
static __forceinline__ __device__ float3 cosine_dir(float3 n, float u, float v) {
  const float sg = copysignf(1.f, n.z), a = -1.f / (sg + n.z), b = n.x * n.y * a;
  const float3 t = make_float3(1.f + sg * n.x * n.x * a, sg * b, -sg * n.x), w = make_float3(b, sg + n.y * n.y * a, -n.y);
  float s, c;
  sincospif(2.f * v, &s, &c);
  const float r = sqrtf(u);
  return (r * c) * t + (r * s) * w + sqrtf(fmaxf(0.f, 1.f - u)) * n;
}

__constant__ unsigned kTnaz[7] = {30, 30, 24, 24, 18, 12, 6};   // Tregenza patches per row (x mf rows of x mf patches)

// Bin of an escaping direction (model frame): 0 below the horizon (the ground), else 1 + the Reinhart patch (gendaymtx
// order) of the direction turned back to true north, as reinhart.cal's rbin.
static __forceinline__ __device__ unsigned sky_bin(float3 d) {
  if (!(d.z >= 0.f)) return 0;
  const unsigned mf = params.mf, r = min(unsigned(asinf(fminf(d.z, 1.f)) / params.alpha), 7 * mf);
  if (r == 7 * mf) return params.nBins - 1;   // zenith cap
  const unsigned n = kTnaz[r / mf] * mf;
  unsigned b = 1 + (r % mf) * n;
  for (unsigned q = 0; q < r / mf; ++q) b += kTnaz[q] * mf * mf;
  float az = atan2f(d.x * params.cosN + d.y * params.sinN, d.y * params.cosN - d.x * params.sinN);   // clockwise from north
  if (az < 0.f) az += 6.28318531f;
  return b + unsigned(az * (float(n) / 6.28318531f) + .5f) % n;
}

// Reflected light, one launch index per sensor i of the chunk, the steps [s0, s1) of its M samples (step j traces
// sample j; the CUDA backend: RT_SAMPLE's, every sample once over the M steps). Sample s leaves the sensor
// cosine-weighted (Hammersley point s, Cranley-Patterson rotated by a hash of the global sensor index) and goes from
// closest hit to closest hit: the sensor's own plane and a thin solid's exit face pass it unchanged; elsewhere it is
// transmitted with probability T / (T + R) (translucent slots: porous tau, Radiance glass T(cos)), weight x (T + R), else
// reflected, by the mirror on glass (also opaque glass: T 0), else diffusely (rho; these count toward params.bounces,
// Russian roulette from the second on: survival = the weight). A path that reflected and escapes adds weight x pi / M
// to its bin; transmit-only paths are the direct pass's.
// Random numbers: pcg3d(global sensor, sample, event), so rows do not depend on how sensors or samples are launched.
// Thread i alone adds to row i, in step order: no atomics, deterministic.
// ponytail: rows sum in float; a bin fed by all of M = 65536 paths rounds by ~5e-4 (a few hundred paths per bin, the
// usual case, by ~1e-6); double rows (2x the chunk memory) if single-bin sensors need better
RAYGEN(bounce) {
  const unsigned i = li.x, gi = params.id ? params.id[i] : params.i0 + i;   // the sensor's own index (run.cpp sorts them)
  const float3 n = params.N[i], o0 = offset_ray(params.P[i], n);
  const uint3 rot = pcg3d(gi, ~0u, ~0u);
  const float r0 = u01(rot.x), r1 = u01(rot.y), weight = 3.14159265f / float(params.M);
  float* row = params.dc + i;
  for (unsigned j = params.s0; j < params.s1; ++j) {
    const unsigned s = RT_SAMPLE(j, r0, r1, params.i0 + i);   // the sample of step j: j, or the CUDA backend's order (rt_cuda.cuh)
    const float u = float(s) / float(params.M) + r0, v = u01(__brev(s)) + r1;
    float3 o = o0, d = cosine_dir(n, u - floorf(u), v - floorf(v));
    float w = 1.f;
    unsigned diffuse = 0, k = 0;   // diffuse reflections, random draws (events)
    bool reflected = false;
    for (unsigned seg = 0; seg < params.bounces + 16; ++seg) {
      const HitObj ho = rt_trace(o, d, 1e-5f, FLT_MAX, params.rayFlags & ~kRayFirstHit);
      if (!ho.hit()) { if (reflected) row[sky_bin(d) * params.nc] += w * weight; break; }
      const Slot sl = ho.slot();
      Hit h;
      if (!hit_triangle(ho, h)) break;
      if (seg == 0 && own_plane(ho, h, d, n)) { o = through(h); continue; }   // the first segment passes the sensor's own plane
      if ((sl.flags & (kSlotThin | kSlotTwin)) == kSlotThin && h.front == ((sl.flags & kSlotInward) != 0)) { o = through(h); continue; }   // exit face
      const bool mirror = (sl.flags & kSlotGlass) != 0;
      float T = sl.tau, R = sl.rho;   // opaque: tau 0 (every slot with --transmission off)
      if (mirror) { glass_TR(fabsf(dot(d, h.n)), sl.tn, T, R); if (!(sl.tau > 0.f)) T = 0.f; }   // off: mirrors R, absorbs T
      else if (diffuse == params.bounces) R = 0.f;   // no diffuse reflection left: transmitted or absorbed
      if (!(T + R > 0.f)) break;
      const uint3 r = pcg3d(gi, s, k++);
      w *= T + R;
      if (u01(r.x) * (T + R) < T) { o = through(h); continue; }   // transmitted
      reflected = true;
      if (mirror) d = d - (2.f * dot(d, h.n)) * h.n;
      else {
        d = cosine_dir(h.n, u01(r.y), u01(r.z));
        if (++diffuse >= 2) {   // Russian roulette, survival = w (<= 1)
          if (u01(pcg3d(gi, s, k++).x) >= w) break;
          w = 1.f;
        }
      }
      o = offset_ray(h.p, h.n) + h.lift;
    }
  }
}

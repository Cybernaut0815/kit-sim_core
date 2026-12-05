// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// The CUDA backend of trace_dev.cu (included there under DAYLIGHT_RT_CUDA): rt_trace over the scene bvh.cpp built
// (bvh.h), on the CUDA cores. What OptiX's RT cores do, in software:
// - triangles: the watertight test of Woop, Benthin & Wald 2013 (JCGT 2(1)), relative to the ray origin as the hardware
//   is: rays through a shared edge or vertex hit at least one of its triangles (no leaks between them); the edge
//   functions rounded per operation (no fma contraction under --use_fast_math), so a shared edge's two functions are
//   exact negatives; zero ones recomputed in double. Front face = the vertices wind counterclockwise seen from the ray
//   origin (det > 0, or < 0 for a ray whose frame is mirrored: Ray::flip), as OptiX's.
// - any-hit (a ray with any-hit on meeting a kTriTranslucent triangle): transmit() once per crossing, the crossing
//   ignored; a ray exactly through an edge two translucent triangles share crosses once: the edge counts for the
//   triangle that runs it from its lexicographically smaller vertex (consistently wound neighbours run it oppositely).
//   ponytail: a ray exactly through a shared vertex takes every triangle there that owns both its edges at it (one for
//   a quad's two triangles, not proven for any fan); count vertex crossings per fan if such rays matter
// - traversal: BVH2 with both child boxes in the parent (bvh.h), a stack in local memory; the nearer child first, also
//   for a first hit (a sensor among overlapping geometry finds its occluder close by: 40 % less time on the bench's
//   box soup), t shrinking for the closest; boxes tested in [tmin, t] widened by 4 ulps for float error. The stack
//   holds 64 entries: bvh.cpp refuses deeper trees.
//   One loop, a step a turn (a node, or a leaf's next triangle): a warp's 32 rays are each on their own way, and none
//   waits for another's way down or another's leaf. The two nested loops of Aila & Laine 2009 (nodes until every lane
//   is at a leaf, then the leaves) made a lane at a leaf of two triangles wait for the largest in the warp (a bridge's
//   stay cables: 208 in one) and cost time on every case measured but one: a bridge with its sensors on it 32 %, a
//   tessellated sphere 30 %, a room 18 %, a box soup 9-15 %, reflected light 14 %, byte mode 5 %. A city, whose warps
//   walk together, takes the same time at a full clock and 9 % more with the clock held at 960 MHz (where the others
//   gain more: the sphere 43 %, the room 41 %); 3 or 8 node steps a turn before the triangle made it 12-14 % slower.
//   Measured on an RTX 2060 and not kept: an 8-wide BVH, compressed (Ylitie et al. 2017), twice. Without the Blocker:
//   39 % slower on a city of separate boxes, 1.9 x and 3.2 x slower than this loop at 3 M and 12 M triangles. As a
//   probe inside this loop, Blocker kept, a triangle or a wide node a turn: a ray's turns 42-63 % fewer, a wide
//   node's turn as long as two to three of these; faster only where the nodes a ray fall to a third (that bridge 7-14 %,
//   bhs.usd's day 12 %, a room 10 %), views and reflected light the same, a sphere 21 % slower, a city 35 %, the box
//   soups 49-87 % (performance.md). Or with float boxes (closest hits 2 x slower); a 64-register cap, a higher
//   SAH triangle cost and an fma box test (each within 3 %); a thread's 32 rays in one loop, a lane starting its next
//   ray while the warp's others are on theirs (box soup 4.5 % faster, a city 4.5 % slower; with the Blocker no faster
//   on the soup). In a second round, by the counter build's counts first: tinybvh's spatial splits (nodes per ray:
//   the soup +25 %, a city +24 % with 3.5 x the triangles, closest hits in 12 M triangles +20 % with 2 x the
//   triangles; a tessellated sphere, views and the reflected light in 0.3 M triangles 3-14 % fewer; builds take up
//   to 2.4 x as long); leaves of another size (tinybvh's c_int 0.5: 0.6-6 % fewer nodes, 45-100 % more triangles; 2:
//   no change but on the sphere, 4 % more nodes for 26 % fewer triangles); a closest-hit ray skipping stacked nodes
//   behind its hit (0.3-3.6 % of its fetches); a second Blocker (the one before would have blocked 0-8 % of the walks
//   after a miss); the box reciprocals and the barycentrics computed only where used (at most 2.6 %); the launch grid
//   transposed, all of a sensor block's words before the next block (with 8 words to a thread: the soup 10 % faster,
//   the sphere 4.6 % slower). In a third round, on that bridge (47 nodes and 92 triangles a walk): a direction word's
//   32 suns through the tree as one fan, a box tested once against the bounds of all of them and only leaves per ray
//   (the suns of one hour on 32 days span 12 degrees: 356 leaf boxes a ray instead of 6, 7 x slower); a word's rays
//   sharing each node fetch behind a mask per ray (4.8 x fewer fetches, 20-35 % slower); a sensor's rays started from
//   a list of what hangs off the boxes that hold its origin, less what lies behind its plane or off the word's
//   directions (node visits a walk 47 -> 20 and no faster: a warp's 32 sensors go down those boxes together, one
//   cached fetch a step and no lane waiting; with a box copy per entry and thread 31 % slower); a leaf's triangles
//   loaded two / four at a time (91 / 121 registers; +6 % with split triangles, else 5 % / 20 % slower). A node of
//   twice the bytes cost 6-18 %: the tree's size in memory is not what the time hangs on.
//   A thread starting its next ray the moment one ends (persistent threads: a block's threads take a sensor's word
//   pairs off a shared counter): the same bits 3.7 x slower, and 1.6 x slower with the idle lanes refilled every 8 or
//   24 steps (box soups 1-6 % slower); the lanes of a warp are then on different directions and no longer go down
//   the tree together. A leaf's first triangle in the turn that reaches the leaf: no change.
//   In a fourth round, on the triangle turn: a closest-hit walk carrying the nearest triangle's index, the hit's
//   address and distance set once at its end (a register less in the views kernel), and the scene's header in one
//   load: each within 2 % on every case. The shear held in registers (Ray) before the frame was mirrored: 3 to 7
//   registers more a kernel and no gain (a bridge 2 % slower); after it, one register in one kernel. The SM's cache
//   all L1: no change. That bridge's tree with more split references (tinybvh's presplit budget 0.6 to 4: triangles a
//   ray 19.0 -> 16.4 at best, at twice the references, nodes the same) or by full-sweep SAH (5 % fewer nodes, 4 % fewer
//   triangles): under the 15 % asked of a tree change. The thread scheduling of before Volta (the module built for
//   compute_60, the same instructions): views 5-11 % faster, nothing else moves; a build target, not taken.
// - first-hit rays test the triangle that blocked the thread's ray before, first (Blocker, rt::trace).
#include "bvh.h"

// The hit of rt_trace (closest, or first found): t, its triangle (vertices, prim, slot word), barycentrics of v1 / v2,
// the side it was met from. Valid while params.gas is.
struct HitObj {
  float t = 0.f, b1 = 0.f, b2 = 0.f;
  const float4* q = nullptr;   // the triangle (3 x float4), null: no hit
  float3 d;                    // the ray direction
  bool fr = false;
  __forceinline__ __device__ bool hit() const { return q != nullptr; }
  __forceinline__ __device__ float tmax() const { return t; }
  __forceinline__ __device__ void verts(float3 v[3]) const {
    for (int k = 0; k < 3; ++k) { const float4 a = __ldg(q + k); v[k] = make_float3(a.x, a.y, a.z); }
  }
  __forceinline__ __device__ float2 bary() const { return make_float2(b1, b2); }
  __forceinline__ __device__ bool front() const { return fr; }
  __forceinline__ __device__ Slot slot() const { return params.slots[__float_as_uint(__ldg(&q[1].w)) & ~kTriTranslucent]; }
  __forceinline__ __device__ unsigned prim() const { return __float_as_uint(__ldg(&q[0].w)); }
  __forceinline__ __device__ float3 dir() const { return d; }
};

// The counter build (CMake DAYLIGHT_RT_STATS: slow, for tuning, never shipped): what the rays cost, in counts no clock
// or GPU temperature moves. Per raygen and ray mode: trace calls and those that hit; inner nodes fetched and those with
// no child entered; leaves entered, triangles tested there; the stack's deepest level. The Blocker: tested, blocked;
// walks that ended blocked after a failed test (missB) or with none to test (coldB; freshB: the thread's first ray) and
// their nodes, which a better guess could save; rays the blocker before the failed one (oldHit) or the one forgotten
// after an open ray (goneHit) would have blocked. Closest hits: popped nodes / leaves / their triangles entered behind
// the hit found since (behind*). A ray counts in registers (rt::Tally), a thread in its column of rt_tl, a kernel's
// end adds the columns to rt_stat; -v prints them (cuda_rt_stats_print). RT_STATS(code): code in this build only.
#ifdef DAYLIGHT_RT_STATS
enum { kStRays, kStHits, kStNodes, kStDead, kStLeaves, kStTris, kStAsk, kStAskHit, kStMissB, kStMissNodes, kStOldHit, kStColdB,
       kStColdNodes, kStFreshB, kStFreshNodes, kStGoneHit, kStBehindN, kStBehindL, kStBehindT, kStSp, kStN };
static const char* const kStName[] = {"rays", "hits", "nodes", "dead", "leaves", "tris", "ask", "askHit", "missB", "missNodes", "oldHit", "coldB",
                                      "coldNodes", "freshB", "freshNodes", "goneHit", "behindN", "behindL", "behindT", "spMax"};
static_assert(sizeof kStName / sizeof *kStName == kStN, "a name per counter");
enum { kSt_bits, kSt_bytes, kSt_view, kSt_bounce, kStProgs };
__shared__ unsigned rt_tl[3 * kStN][128];                   // [mode x counter][thread of the block: RAYGEN's launch bound]
__device__ unsigned long long rt_stat[kStProgs][3][kStN];   // [raygen][mode][counter], over the process
#define RT_STATS(...) __VA_ARGS__
#else
#define RT_STATS(...)
#endif

// What blocked a thread's first-hit ray before (see rt::trace): the triangle in the scene's order; ~0u: none, or the
// ray before was not blocked by an opaque one.
struct Blocker {
  unsigned tri = ~0u;
  RT_STATS(unsigned old = ~0u; unsigned gone = ~0u; bool fresh = true;)   // the one before tri; the last one forgotten; no ray yet
};

namespace rt {

static __forceinline__ __device__ float comp(float3 v, int k) { return k == 0 ? v.x : k == 1 ? v.y : v.z; }
static __forceinline__ __device__ float comp1(float3 v, int k) { return k == 0 ? v.y : k == 1 ? v.z : v.x; }   // the axis after k, cyclic
static __forceinline__ __device__ float comp2(float3 v, int k) { return k == 0 ? v.z : k == 1 ? v.x : v.y; }   // and the one before k
static __forceinline__ __device__ float safe_rcp(float x) { return __frcp_rn(fabsf(x) > 1e-20f ? x : copysignf(1e-20f, x)); }
static __forceinline__ __device__ bool lex_less(float3 a, float3 b) { return a.x != b.x ? a.x < b.x : a.y != b.y ? a.y < b.y : a.z < b.z; }

// Per ray: the box slabs' reciprocals and the shear of the watertight test: kz the dominant axis, x and y the two after
// it in cyclic order. Where d[kz] < 0 that frame is mirrored (flip): Woop et al. swap x and y there, which negates the
// three edge functions exactly and nothing else, so tri() turns the face instead and saves the swap's selects.
struct Ray {
  float3 o, d, inv;
  int kz;
  bool flip;
  float Sx, Sy, Sz;
  __forceinline__ __device__ Ray(float3 o_, float3 d_) : o(o_), d(d_) {
    inv = make_float3(safe_rcp(d.x), safe_rcp(d.y), safe_rcp(d.z));
    const float ax = fabsf(d.x), ay = fabsf(d.y), az = fabsf(d.z);
    kz = ax > ay ? (ax > az ? 0 : 2) : (ay > az ? 1 : 2);
    const float dz = comp(d, kz);
    flip = dz < 0.f;
    Sx = __fdiv_rn(comp1(d, kz), dz); Sy = __fdiv_rn(comp2(d, kz), dz); Sz = __frcp_rn(dz);
    // Kept in registers: left to itself the compiler computes the shear again in every triangle turn of rt::trace (its
    // rematerialisation trades the three registers for two divisions a turn, a quarter of a missed triangle's work).
    asm volatile("mov.f32 %0, %0;" : "+f"(Sx));
    asm volatile("mov.f32 %0, %0;" : "+f"(Sy));
    asm volatile("mov.f32 %0, %0;" : "+f"(Sz));
  }
  // Entry t of the box [lo, hi] when the ray meets it within [t0, t1], else +inf. (lo - o) x inv: exact 0 where the
  // origin lies on a face, so axis-parallel rays (the zenith) keep the faces they start on.
  __forceinline__ __device__ float box(float3 lo, float3 hi, float t0, float t1) const {
    const float ax = __fmul_rn(lo.x - o.x, inv.x), bx = __fmul_rn(hi.x - o.x, inv.x);
    const float ay = __fmul_rn(lo.y - o.y, inv.y), by = __fmul_rn(hi.y - o.y, inv.y);
    const float az = __fmul_rn(lo.z - o.z, inv.z), bz = __fmul_rn(hi.z - o.z, inv.z);
    const float tn = fmaxf(fmaxf(fminf(ax, bx), fminf(ay, by)), fmaxf(fminf(az, bz), t0));
    const float tf = fminf(fminf(fmaxf(ax, bx), fmaxf(ay, by)), fminf(fmaxf(az, bz), t1));
    return tn <= tf * 1.00000048f ? tn : __int_as_float(0x7f800000);   // 4 ulps: the slabs' float error
  }
};

// Watertight test of the triangle v[3] (relative to the origin). U, V, W: the edge functions of v1v2, v2v0, v0v1;
// det = their sum (> 0: front face; < 0 where the ray is flipped). False: no hit (or degenerate, or culled); else t
// (unchecked against the ray's range) and the barycentrics of v1, v2. own: the zero edges (exactly through an edge)
// belong to this triangle.
static __forceinline__ __device__ bool tri(const Ray& r, const float3 v[3], bool cull, float& t, float& b1, float& b2, bool& front, bool& own) {
  const float3 A = make_float3(v[0].x - r.o.x, v[0].y - r.o.y, v[0].z - r.o.z);
  const float3 B = make_float3(v[1].x - r.o.x, v[1].y - r.o.y, v[1].z - r.o.z);
  const float3 C = make_float3(v[2].x - r.o.x, v[2].y - r.o.y, v[2].z - r.o.z);
  const float Akz = comp(A, r.kz), Bkz = comp(B, r.kz), Ckz = comp(C, r.kz);
  const float Ax = comp1(A, r.kz) - r.Sx * Akz, Ay = comp2(A, r.kz) - r.Sy * Akz;
  const float Bx = comp1(B, r.kz) - r.Sx * Bkz, By = comp2(B, r.kz) - r.Sy * Bkz;
  const float Cx = comp1(C, r.kz) - r.Sx * Ckz, Cy = comp2(C, r.kz) - r.Sy * Ckz;
  float U = __fsub_rn(__fmul_rn(Cx, By), __fmul_rn(Cy, Bx));
  float V = __fsub_rn(__fmul_rn(Ax, Cy), __fmul_rn(Ay, Cx));
  float W = __fsub_rn(__fmul_rn(Bx, Ay), __fmul_rn(By, Ax));
  if (U == 0.f || V == 0.f || W == 0.f) {   // on an edge in float: decide in double (the products exact)
    // A flipped ray's are the swapped frame's, negated, and computed that way: a difference of exactly 0 is +0 either
    // way round and has to come out -0 here, or a zero barycentric changes its sign against the swap. (The frame is
    // chosen in float, not by negating the doubles: that form cost the walk's kernels 7 to 13 registers each.)
    const bool f = r.flip;
    const float ax = f ? Ay : Ax, ay = f ? Ax : Ay, bx = f ? By : Bx, by = f ? Bx : By, cx = f ? Cy : Cx, cy = f ? Cx : Cy;
    U = float(double(cx) * double(by) - double(cy) * double(bx));
    V = float(double(ax) * double(cy) - double(ay) * double(cx));
    W = float(double(bx) * double(ay) - double(by) * double(ax));
    if (f) { U = -U; V = -V; W = -W; }
  }
  if ((U < 0.f || V < 0.f || W < 0.f) && (U > 0.f || V > 0.f || W > 0.f)) return false;
  const float det = U + V + W;
  if (det == 0.f || (cull && (det < 0.f) != r.flip)) return false;
  const float T = U * (r.Sz * Akz) + V * (r.Sz * Bkz) + W * (r.Sz * Ckz);
  t = __fdiv_rn(T, det);
  b1 = __fdiv_rn(V, det); b2 = __fdiv_rn(W, det);
  front = (det > 0.f) != r.flip;
  own = (U != 0.f || lex_less(v[1], v[2])) && (V != 0.f || lex_less(v[2], v[0])) && (W != 0.f || lex_less(v[0], v[1]));
  return true;
}

// The crossing transmit() reads (any-hit), from the triangle's vertices.
struct Crossing {
  const float3* v; float3 d; bool fr;
  __forceinline__ __device__ bool front() const { return fr; }
  __forceinline__ __device__ void verts(float3 w[3]) const { w[0] = v[0]; w[1] = v[1]; w[2] = v[2]; }
  __forceinline__ __device__ float3 dir() const { return d; }
};

enum Mode { kOcclude, kTransmit, kClosest };

#ifdef DAYLIGHT_RT_STATS
// One trace call's counts (see kSt* above); its end sorts the walk by how it began and adds all to the thread's column.
struct Tally {
  unsigned c[kStN] = {};
  float near[kBvhDepth];   // entry t per stack level (closest hits: what a pop could skip)
  int m;
  Blocker* bl = nullptr;   // set while a walk runs with a Blocker
  unsigned failed = ~0u;   // the blocker whose test failed before the walk
  bool fresh = false, blocked = false, hit = false;
  __forceinline__ __device__ explicit Tally(int mode) : m(mode) { c[kStRays] = 1; }
  static __forceinline__ __device__ bool blocks(const Ray& r, const float4* tris, unsigned k, bool cull, float tmin, float tmax) {
    const float4* q = tris + 3 * size_t(k);
    const float4 a = __ldg(q), b = __ldg(q + 1), e = __ldg(q + 2);
    const float3 v[3] = {make_float3(a.x, a.y, a.z), make_float3(b.x, b.y, b.z), make_float3(e.x, e.y, e.z)};
    float t, b1, b2;
    bool front, own;
    return tri(r, v, cull, t, b1, b2, front, own) && t >= tmin && t <= tmax;
  }
  // The walk starts with Blocker b: its test failed, or it had none.
  __forceinline__ __device__ void walk(Blocker* b, const Ray& r, const float4* tris, bool cull, float tmin, float tmax) {
    bl = b; failed = b->tri; fresh = b->fresh; b->fresh = false;
    const unsigned other = failed != ~0u ? b->old : b->gone;
    if (other != ~0u && other != failed && blocks(r, tris, other, cull, tmin, tmax)) ++c[failed != ~0u ? kStOldHit : kStGoneHit];
  }
  __forceinline__ __device__ void at(uint2 cur) { if (cur.y) ++c[kStLeaves]; }   // the walk's next stop
  __forceinline__ __device__ void push(int sp, float entry) { near[sp - 1] = entry; if (unsigned(sp) > c[kStSp]) c[kStSp] = unsigned(sp); }
  __forceinline__ __device__ void pop(int sp, uint2 cur, float tcur) {
    if (m != kClosest || !(near[sp] > tcur * 1.00000048f)) return;
    if (cur.y) { ++c[kStBehindL]; c[kStBehindT] += cur.y; } else ++c[kStBehindN];
  }
  __forceinline__ __device__ ~Tally() {
    c[kStHits] = hit;
    if (bl && blocked) {
      if (failed != ~0u) { ++c[kStMissB]; c[kStMissNodes] = c[kStNodes]; bl->old = failed; }
      else { ++c[kStColdB]; c[kStColdNodes] = c[kStNodes]; if (fresh) { ++c[kStFreshB]; c[kStFreshNodes] = c[kStNodes]; } }
    } else if (bl && failed != ~0u) bl->gone = failed;
    for (int k = 0; k < kStN; ++k) {
      unsigned& s = rt_tl[m * kStN + k][threadIdx.x];
      s = k == kStSp ? (s > c[k] ? s : c[k]) : s + c[k];
    }
  }
};
#endif

// M: kOcclude (first hit, every triangle opaque), kTransmit (first opaque hit; translucent crossings multiply T, a
// product under 1/510 ends the ray as a hit), kClosest (every triangle opaque).
// bl (first hit only): the thread's Blocker. The opaque triangle that blocked its ray before is tested first: a
// thread's rays are neighbouring directions from one point, which a near or large occluder blocks in runs, and such a
// ray costs one triangle instead of a walk down the tree (the bench's box soup: half the time). Any opaque hit blocks,
// so the answer is the walk's, up to rays that graze the triangle's edge outside the boxes the walk would enter.
// Where occluders are small or far the test mostly fails, a triangle for nothing: 2-4 % more time, measured. Ending
// the asking after two failures in a row gave that back and cost the soup most of its gain.
template <int M>
static __forceinline__ __device__ HitObj trace(float3 o, float3 d, float tmin, float tmax, bool cull, float* T, Blocker* bl = nullptr) {
  HitObj h;
  h.d = d;
  if (!params.gas) return h;
  const char* base = reinterpret_cast<const char*>(params.gas);
  const BvhHead hd = *reinterpret_cast<const BvhHead*>(base);
  const float4* nodes = reinterpret_cast<const float4*>(base + hd.nodeOff);
  const float4* tris = reinterpret_cast<const float4*>(base + hd.triOff);
  const Ray r(o, d);
  float tcur = tmax;
  const bool ask = M != kClosest && bl;
  RT_STATS(Tally st(M);)
  if (ask) {
    if (bl->tri != ~0u) {
      const float4* q = tris + 3 * size_t(bl->tri);
      const float4 a = __ldg(q), b = __ldg(q + 1), c = __ldg(q + 2);
      const float3 v[3] = {make_float3(a.x, a.y, a.z), make_float3(b.x, b.y, b.z), make_float3(c.x, c.y, c.z)};
      float t, b1, b2;
      bool front, own;
      RT_STATS(++st.c[kStAsk];)
      if (tri(r, v, cull, t, b1, b2, front, own) && t >= tmin && t <= tcur) {
        h.t = t; h.b1 = b1; h.b2 = b2; h.q = q; h.fr = front;
        RT_STATS(++st.c[kStAskHit]; st.hit = true;)
        return h;
      }
    }
    RT_STATS(st.walk(bl, r, tris, cull, tmin, tcur);)
    bl->tri = ~0u;   // until this ray's walk ends on an opaque triangle
  }
  uint2 stack[64];   // (ref, count): count 0 = a node, else a leaf of count triangles from ref
  int sp = 0;
  uint2 cur = make_uint2(0, hd.nNodes ? 0u : hd.nTris);   // the root, or the one leaf of a small scene
  RT_STATS(st.at(cur);)
  for (;;) {
    // A step a turn, a node or a triangle: no lane of the warp waits for another's way down or another's leaf (see above).
    if (cur.y == 0) {   // a node: enter its children the ray meets, the nearer first
      const float4* nd = nodes + 4 * size_t(cur.x);
      const float4 a = __ldg(nd), b = __ldg(nd + 1), c = __ldg(nd + 2), e = __ldg(nd + 3);
      const float tl = r.box(make_float3(a.x, a.y, a.z), make_float3(b.x, b.y, b.z), tmin, tcur);
      const float tr = r.box(make_float3(c.x, c.y, c.z), make_float3(e.x, e.y, e.z), tmin, tcur);
      const uint2 L = make_uint2(__float_as_uint(a.w), __float_as_uint(c.w)), R = make_uint2(__float_as_uint(b.w), __float_as_uint(e.w));
      const bool hl = tl < __int_as_float(0x7f800000), hr = tr < __int_as_float(0x7f800000);
      RT_STATS(++st.c[kStNodes];)
      if (hl && hr) {
        const bool rFirst = tr < tl;
        stack[sp++] = rFirst ? L : R;
        RT_STATS(st.push(sp, rFirst ? tl : tr);)
        cur = rFirst ? R : L;
      } else if (hl || hr) cur = hl ? L : R;
      else {
        RT_STATS(++st.c[kStDead];)
        if (sp == 0) return h;
        cur = stack[--sp];
        RT_STATS(st.pop(sp, cur, tcur);)
      }
      RT_STATS(st.at(cur);)
    } else {   // the leaf's next triangle
      const unsigned k = cur.x++;
      --cur.y;
      const float4* q = tris + 3 * size_t(k);
      const float4 a = __ldg(q), b = __ldg(q + 1), c = __ldg(q + 2);
      const float3 v[3] = {make_float3(a.x, a.y, a.z), make_float3(b.x, b.y, b.z), make_float3(c.x, c.y, c.z)};
      float t, b1, b2;
      bool front, own;
      RT_STATS(++st.c[kStTris];)
      bool got = tri(r, v, cull, t, b1, b2, front, own) && t >= tmin && t <= tcur;
      if (got && M == kTransmit && (__float_as_uint(b.w) & kTriTranslucent))   // not own: the other triangle on this edge crosses it
        got = own && !transmit(params.slots[__float_as_uint(b.w) & ~kTriTranslucent], Crossing{v, d, front}, *T);
      if (got) {
        h.t = t; h.b1 = b1; h.b2 = b2; h.q = q; h.fr = front;
        RT_STATS(st.hit = true;)
        if (M != kClosest) {
          if (ask && (M == kOcclude || !(__float_as_uint(b.w) & kTriTranslucent))) { bl->tri = k; RT_STATS(st.blocked = true;) }
          return h;
        }
        tcur = t;
      }
      if (cur.y == 0) {   // the leaf's last
        if (sp == 0) return h;
        cur = stack[--sp];
        RT_STATS(st.pop(sp, cur, tcur); st.at(cur);)
      }
    }
  }
}

}  // namespace rt

static __forceinline__ __device__ HitObj rt_trace(float3 o, float3 d, float tmin, float tmax, unsigned flags) {
  const bool cull = (flags & kRayCullBack) != 0;
  return (flags & kRayFirstHit) ? rt::trace<rt::kOcclude>(o, d, tmin, tmax, cull, nullptr) : rt::trace<rt::kClosest>(o, d, tmin, tmax, cull, nullptr);
}
// Any-hit on (byte mode): T (float bits) = the transmittance so far, multiplied at each translucent crossing.
static __forceinline__ __device__ HitObj rt_trace(float3 o, float3 d, float tmin, float tmax, unsigned flags, unsigned& T) {
  float t = __uint_as_float(T);
  const HitObj h = rt::trace<rt::kTransmit>(o, d, tmin, tmax, (flags & kRayCullBack) != 0, &t);
  T = __float_as_uint(t);
  return h;
}
// First-hit rays of one thread, with its Blocker.
static __forceinline__ __device__ HitObj rt_trace(float3 o, float3 d, float tmin, float tmax, unsigned flags, Blocker& bl) {
  return rt::trace<rt::kOcclude>(o, d, tmin, tmax, (flags & kRayCullBack) != 0, nullptr, &bl);
}
static __forceinline__ __device__ HitObj rt_trace(float3 o, float3 d, float tmin, float tmax, unsigned flags, unsigned& T, Blocker& bl) {
  float t = __uint_as_float(T);
  const HitObj h = rt::trace<rt::kTransmit>(o, d, tmin, tmax, (flags & kRayCullBack) != 0, &t, &bl);
  T = __float_as_uint(t);
  return h;
}

// Raygen bits traces kRtWords direction words per thread, launch index y = the words [y * kRtWords, + kRtWords): its
// Blocker lives through all of them, so only every kRtWords-th word starts without a guess (after the suns' order,
// run.cpp, such starts were half the nodes walked on the bench's box soup). A constant: what a Blocker answers depends
// on the rays before it in the thread, and results must not depend on how a run is launched. Two: the box soup 10 %
// faster at 0.3 M triangles, 22 % at 12 M. With 4 / 8 words the soup gains 16 / 18 %, but the GPU then has that many
// times the directions in flight at once and the triangles they hit fall out of its cache: a tessellated sphere
// 3.2 / 4.5 % slower, 200,000 faces of bhs.usd 7.8 % slower with 8. Byte mode keeps one word per thread: a thread's
// time bounds its launch (gpu_trace), and a ray through translucent boxes can cost thousands.
constexpr unsigned kRtWords = 2;
#define RT_WORDS(w, y) \
  for (unsigned w = (y) * kRtWords, w##End = min(w + kRtWords, (params.nDir + 31) / 32); w < w##End; ++w)

// Raygen bounce's sample at step j, for a sensor whose Hammersley points are turned by (r0, r1): the sample that the
// turn's whole cells bring into the cell of point j (the M points sit one per cell of a 2^h x 2^l grid, h + l =
// log2 M; the rest of the turn moves it one cell on at most). A warp's sensors, turned each by its own amounts, then
// send their paths off nearly the same way at every step, and on one surface (one normal, one frame) their first
// segments walk the tree together (the bench's reflected light 8-10 % faster). Every sensor still traces each of its
// M samples once, in another order: its rows add up in that order (last float bits). M not a power of two: as given.
// The 32 sensors at the device places 32 g .. 32 g + 31 (a warp: gpu_bounce's launches start at multiples of 32 into
// the chunk, and so do run.cpp's chunks of 32 sensors or more) take the cells a number of steps on that hangs on g
// alone, so the warps of a launch look every way at once: with one cell for all of them a launch's time followed the
// step's direction, and the launch that gpu_bounce sized by step 0 (along the normals, the cheapest) ran 4.4 x as
// long as it was sized for (425 ms, `--bench 100000 12000000 --bounces 1 --bounce-samples 64`). A sensor's place is
// the same whatever the chunks and launches are (run.cpp), and so is its row.
static __forceinline__ __device__ unsigned rt_sample(unsigned j, unsigned M, float r0, float r1, unsigned place) {
  if (M & (M - 1)) return j;
  const unsigned m = 31 - __clz(int(M)), h = m / 2, l = m - h;   // bits of u's cell (the sample's high bits), of v's
  j = (j + ((place >> 5) * 0x9E3779B1u >> (32 - m))) & (M - 1);   // the golden ratio apart from the warp before
  const unsigned cu = (j >> l) - unsigned(r0 * float(1u << h)), cv = (__brev(j) >> (32 - l)) - unsigned(r1 * float(1u << l));
  return (cu & ((1u << h) - 1)) << l | __brev(cv << (32 - l));
}
#define RT_SAMPLE(j, r0, r1, place) rt_sample(j, params.M, r0, r1, place)

#ifdef DAYLIGHT_RT_STATS
static __forceinline__ __device__ void rt_stats_begin() {
  for (int k = 0; k < 3 * kStN; ++k) rt_tl[k][threadIdx.x] = 0;
}
static __forceinline__ __device__ void rt_stats_end(int prog) {
  for (int k = 0; k < 3 * kStN; ++k) {
    const unsigned long long v = rt_tl[k][threadIdx.x];
    if (!v) continue;
    if (k % kStN == kStSp) atomicMax(&rt_stat[prog][k / kStN][kStSp], v);
    else atomicAdd(&rt_stat[prog][k / kStN][k % kStN], v);
  }
}
#endif

#define RAYGEN(name)                                                                                          \
  static __forceinline__ __device__ void rg_##name(uint3 li);                                                 \
  extern "C" __global__ void __launch_bounds__(128) k_rt_##name(unsigned nx, unsigned ny, unsigned y0) {     \
    const uint3 li = make_uint3(blockIdx.x * blockDim.x + threadIdx.x, y0 + blockIdx.y, 0);                 \
    RT_STATS(rt_stats_begin();)                                                                               \
    if (li.x < nx && li.y < ny) rg_##name(li);                                                                \
    RT_STATS(rt_stats_end(kSt_##name);)                                                                       \
  }                                                                                                           \
  static __forceinline__ __device__ void rg_##name(uint3 li)

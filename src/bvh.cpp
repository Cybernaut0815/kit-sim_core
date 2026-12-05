// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// The CUDA backend's scene (bvh.h) on the host: tinybvh's SAH builder (Bonsai over its AVX2 binned builder, threaded)
// over the triangles, then the tree laid out depth-first as BVH2 nodes with both child boxes inline, the triangles in
// leaf order. Triangles far smaller than their box are split before the build, where no slot transmits (bvh_build).
// No spatial splits while building (tinybvh's default; with them the rays visited a quarter more nodes in a box soup,
// a city and 12 M triangles: rt_cuda.cuh).
// ponytail: the build runs on the CPU (12 M triangles: tinybvh 1.2-1.8 s, the layout 0.6-0.9 s, the triangles 0.4 s on
// all cores; ~100 B of host RAM per triangle); the nodes written straight into the blob, or a GPU builder (H-PLOC), if
// build times dominate
#if defined(_MSC_VER)
#pragma warning(disable : 4702)   // unreachable code: reported in tinybvh's templates at instantiation, past the pop
#pragma warning(push, 0)
#elif defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wall"
#pragma GCC diagnostic ignored "-Wextra"
#endif
#define TINYBVH_IMPLEMENTATION
#include "tiny_bvh.h"
#if defined(_MSC_VER)
#pragma warning(pop)
#elif defined(__GNUC__)
#pragma GCC diagnostic pop
#endif
#include "bvh.h"
#include "internal.h"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <new>
#include <stdexcept>
#include <vector_functions.h>   // make_float4
#ifdef DAYLIGHT_RT_STATS   // the counter build (rt_cuda.cuh): the tree in numbers, to stderr
#include <chrono>
#include <cstdio>
#endif

namespace daylight {

// The presplit's budget: references over the triangles (tinybvh's default). A bridge's stay cables and deck strips
// (0.2 % of its triangles held half of all box area) took 15 % more references.
constexpr float kBvhSplit = 0.3f;
// The split runs where a point of the model lies in this many empty boxes or more (empty_boxes). A bridge: 25, turned
// 45 degrees 14 (triangle tests a ray 69 -> 19, 33 -> 12). A building of 17 M triangles: 3.1; split, it traced no
// faster, took 1.5 s longer to build and 14 % more memory. A sphere 0.7, a room 0.3, box soups and a city 0.
constexpr double kBvhBoxes = 8;

bool bvh_splits(const std::vector<Slot>& slots) {
  return std::none_of(slots.begin(), slots.end(), [](const Slot& s) { return s.tau > 0.f; });
}

size_t bvh_bytes(size_t nTris, bool split) {   // a node and a triangle per reference
  const size_t refs = nTris + (split ? size_t(double(nTris) * kBvhSplit) + 1 : 0);
  return nTris ? kBvhHeadBytes + refs * size_t(kBvhNodeBytes + kBvhTriBytes) : 0;
}

// tinybvh ends the process on a fatal error unless its handler throws: out of memory becomes std::bad_alloc (run() and
// views::run() report "out of memory: host memory ran out ..."), anything else an exception with its text.
// ponytail: a fatal error on one of tinybvh's pool threads still ends the process (an exception cannot leave a thread);
// its allocations happen on the calling thread in practice
[[noreturn]] static void fatal(const char* msg) {
  if (std::strstr(msg, "out of memory")) throw std::bad_alloc();
  throw std::runtime_error(std::string("BVH build: ") + msg);
}

static float bits(uint32_t u) { float f; std::memcpy(&f, &u, 4); return f; }

// How many empty boxes a point of the model lies in, on average: the triangle tests a ray that leaves a sensor there
// cannot avoid in the tree as built, and a split can save. A triangle's box counts by the share of its surface that is
// none of the triangle's (half the surface less twice the triangle): nothing for a triangle along the axes, whose box
// is as flat as itself, nearly all for a stay cable's, in whose boxes a bridge's deck lies. Sampled: the middles of
// 256 triangles' boxes against up to 2^18 triangles' boxes, both evenly through the scene's order (40 ms at 17 M).
// ponytail: the points are the model's own, as sensors on its faces are; a scene whose sensors sit in a small part of
// it is judged by the whole (measure at the sensors if such runs matter)
static double empty_boxes(const Tris& t) {
  const size_t N = t.i.size(), nP = std::min<size_t>(N, 256), step = (N + (size_t(1) << 18) - 1) >> 18, nB = (N + step - 1) / step;
  const auto box = [&](size_t k, float3& lo, float3& hi) {   // -> its empty share
    const float3 a = t.v[t.i[k].x], b = t.v[t.i[k].y], c = t.v[t.i[k].z];
    lo = make_float3(std::min(a.x, std::min(b.x, c.x)), std::min(a.y, std::min(b.y, c.y)), std::min(a.z, std::min(b.z, c.z)));
    hi = make_float3(std::max(a.x, std::max(b.x, c.x)), std::max(a.y, std::max(b.y, c.y)), std::max(a.z, std::max(b.z, c.z)));
    const float ex = hi.x - lo.x, ey = hi.y - lo.y, ez = hi.z - lo.z, half = ex * ey + ey * ez + ez * ex;
    const float ux = b.x - a.x, uy = b.y - a.y, uz = b.z - a.z, wx = c.x - a.x, wy = c.y - a.y, wz = c.z - a.z;
    const float nx = uy * wz - uz * wy, ny = uz * wx - ux * wz, nz = ux * wy - uy * wx;
    return half > 0.f ? std::max(0.f, 1.f - std::sqrt(nx * nx + ny * ny + nz * nz) / half) : 0.f;
  };
  float3 pt[256];
  for (size_t k = 0; k < nP; ++k) {
    float3 lo, hi;
    box((2 * k + 1) * N / (2 * nP), lo, hi);
    pt[k] = make_float3(0.5f * (lo.x + hi.x), 0.5f * (lo.y + hi.y), 0.5f * (lo.z + hi.z));
  }
  const size_t B = size_t(1) << 12, tasks = (nB + B - 1) / B;
  std::vector<double> in(tasks);
  par_for(tasks, [&](size_t task) {
    double sum = 0;
    for (size_t j = task * B, end = std::min(nB, j + B); j < end; ++j) {
      float3 lo, hi;
      const float empty = box(j * step, lo, hi);
      if (!(empty > 0.f)) continue;
      size_t n = 0;
      for (size_t k = 0; k < nP; ++k)
        n += pt[k].x >= lo.x && pt[k].x <= hi.x && pt[k].y >= lo.y && pt[k].y <= hi.y && pt[k].z >= lo.z && pt[k].z <= hi.z;
      sum += double(n) * empty;
    }
    in[task] = sum;
  });
  double sum = 0;
  for (double v : in) sum += v;
  return sum * double(step) / double(nP);
}

bool bvh_build(const Tris& t, const std::vector<Slot>& slots, bool slotted, std::vector<float4>& blob, std::string& err) {
  const size_t N = t.i.size();
  blob.clear();
  if (!N) return true;
  if (N > 0x7fffffffu || t.v.size() > 0xffffffffu) { err = "gpu_build: more than 2^31 triangles"; return false; }
  tinybvh::tinybvh_set_fatal_error_handler(fatal);
#ifdef DAYLIGHT_RT_STATS
  double lapMs[4] = {};   // vertices, tinybvh, layout, triangles
  int laps = 0;
  uint32_t depthMax = 0;
  auto lapT = std::chrono::steady_clock::now();
  const auto lap = [&] {
    const auto now = std::chrono::steady_clock::now();
    lapMs[laps++] = std::chrono::duration<double, std::milli>(now - lapT).count();
    lapT = now;
  };
#define BVH_STATS(...) __VA_ARGS__
#else
#define BVH_STATS(...)
#endif
  const double empty = bvh_splits(slots) ? empty_boxes(t) : 0;
  bool split = empty >= kBvhBoxes;
  // tinybvh reads 16-byte vertices (a 12-byte stride would read past the last one)
  std::vector<tinybvh::bvhvec4> v(t.v.size());
  for (size_t k = 0; k < v.size(); ++k) v[k] = tinybvh::bvhvec4(t.v[k].x, t.v[k].y, t.v[k].z, 0.f);
  BVH_STATS(lap();)
  // A long thin triangle across the axes (a stay cable's, a deck strip's) has a box thousands of times its size: every
  // ray through that box walks down to it. tinybvh's presplit (Karras & Aila 2013, section 5) cuts such triangles'
  // boxes into pieces first, the budget going by box area less triangle area: the triangle is then referenced from
  // several leaves, whole (rays test the triangle itself, as given). A bridge with its sensors on it: 69 -> 19 triangle
  // tests a ray, the trace 1.4 x as fast. A ray can meet a split triangle in two leaves, at the same t: nothing to a
  // first or a closest hit, but a translucent crossing would count twice, so a scene with a slot that transmits is
  // built unsplit. So is one whose split tree is too deep for the stack, and one whose points lie in few empty boxes
  // (kBvhBoxes): there the split gains nothing, and tinybvh's pass over the triangles is serial (0.65 s at 12 M).
  using Node = tinybvh::BVH::BVHNode;
  tinybvh::BVH bvh;
  bvh.settings.presplitFactor = kBvhSplit;
  const Node* bn = nullptr;
  std::vector<float4> nodes;
  size_t R = N;   // references: the triangles, and the pieces of the split ones
  float wide = 0.f;
  for (;; split = false) {
    bvh.settings.usePresplitting = split;
    bvh.Build(tinybvh::bvhvec4slice(v.data(), uint32_t(v.size())), reinterpret_cast<const uint32_t*>(t.i.data()), uint32_t(N));
    R = bvh.idxCount;
    BVH_STATS(laps = 1; lap(); depthMax = 0;)
    bn = bvh.bvhNode;
    // The pieces' boxes come from clipped corners, rounded: with any split every box grows by 2^-20 of the scene's
    // largest coordinate (the rounding is 2^-23 of it), so a ray that meets a triangle still enters a leaf it is in.
    const float reach = std::max({std::fabs(bn[0].aabbMin.x), std::fabs(bn[0].aabbMin.y), std::fabs(bn[0].aabbMin.z),
                                std::fabs(bn[0].aabbMax.x), std::fabs(bn[0].aabbMax.y), std::fabs(bn[0].aabbMax.z)});
    wide = R > N ? reach * 9.5367432e-7f : 0.f;
    nodes.clear();
    bool deep = false;
    if (!bn[0].isLeaf()) {
      // Depth-first: node 0 = the root, a child node gets the next index when its parent is laid out.
      struct Item { uint32_t src, dst, depth; };
      std::vector<Item> todo{{0, 0, 1}};
      nodes.resize(4);
      while (!todo.empty()) {
        const Item it = todo.back();
        todo.pop_back();
        if (it.depth > kBvhDepth) { deep = true; break; }
        BVH_STATS(depthMax = std::max(depthMax, it.depth);)
        uint32_t ref[2], cnt[2];
        for (int c = 0; c < 2; ++c) {
          const uint32_t ci = bn[it.src].leftFirst + uint32_t(c);
          const Node& ch = bn[ci];
          if (ch.isLeaf()) { ref[c] = ch.leftFirst; cnt[c] = ch.triCount; }
          else {
            ref[c] = uint32_t(nodes.size() / 4); cnt[c] = 0;
            nodes.resize(nodes.size() + 4);
            todo.push_back({ci, ref[c], it.depth + 1});
          }
        }
        const Node& l = bn[bn[it.src].leftFirst];
        const Node& r = bn[bn[it.src].leftFirst + 1];
        float4* o = &nodes[4 * size_t(it.dst)];
        o[0] = make_float4(l.aabbMin.x - wide, l.aabbMin.y - wide, l.aabbMin.z - wide, bits(ref[0]));
        o[1] = make_float4(l.aabbMax.x + wide, l.aabbMax.y + wide, l.aabbMax.z + wide, bits(ref[1]));
        o[2] = make_float4(r.aabbMin.x - wide, r.aabbMin.y - wide, r.aabbMin.z - wide, bits(cnt[0]));
        o[3] = make_float4(r.aabbMax.x + wide, r.aabbMax.y + wide, r.aabbMax.z + wide, bits(cnt[1]));
      }
    }
    if (!deep) break;
    if (!split) { err = "gpu_build: the BVH is deeper than " + std::to_string(kBvhDepth) + " levels"; return false; }
  }

  BVH_STATS(lap();)
  const size_t nNodes = nodes.size() / 4;
  if (kBvhHeadBytes + nNodes * kBvhNodeBytes > UINT32_MAX) { err = "gpu_build: the BVH's nodes take more than 4 GiB"; return false; }   // BvhHead's offsets
  const size_t head = kBvhHeadBytes / sizeof(float4);
  blob.resize(head + nodes.size() + 3 * R);
  BvhHead h{uint32_t(nNodes), uint32_t(nNodes ? R : bn[0].triCount), kBvhHeadBytes, uint32_t(kBvhHeadBytes + nNodes * kBvhNodeBytes)};
  std::memcpy(&blob[0], &h, sizeof h);
  std::copy(nodes.begin(), nodes.end(), blob.begin() + head);
  float4* tri = blob.data() + head + nodes.size();
  const size_t B = size_t(1) << 16;   // triangles per task: the fill reads vertices all over the scene, a core each
  par_for((R + B - 1) / B, [&](size_t task) {
    for (size_t k = task * B, end = std::min(R, k + B); k < end; ++k) {   // leaf order = tinybvh's primIdx order
      const uint32_t prim = bvh.primIdx[k];
      const uint3 ix = t.i[prim];
      uint32_t word = 0;
      if (slotted) { word = t.slot[prim]; if (slots[word].tau > 0.f) word |= kTriTranslucent; }
      const float3 a = t.v[ix.x], b = t.v[ix.y], c = t.v[ix.z];
      tri[3 * k] = make_float4(a.x, a.y, a.z, bits(prim));
      tri[3 * k + 1] = make_float4(b.x, b.y, b.z, bits(word));
      tri[3 * k + 2] = make_float4(c.x, c.y, c.z, 0.f);
    }
  });
#ifdef DAYLIGHT_RT_STATS
  {   // leaves by size (1, 2, 3, 4, more), and outside = child boxes not inside their parent's box, bit for bit
    lap();
    size_t leaves = nNodes ? 0 : 1, hist[5] = {}, outside = 0;
    uint32_t leafMax = nNodes ? 0 : uint32_t(R);
    const auto u = [](float f) { uint32_t x; std::memcpy(&x, &f, 4); return x; };
    for (size_t i = 0; i < nNodes; ++i) {
      const float4* o = &nodes[4 * i];
      const uint32_t ref[2] = {u(o[0].w), u(o[1].w)}, cnt[2] = {u(o[2].w), u(o[3].w)};
      for (int c = 0; c < 2; ++c) {
        if (cnt[c]) { ++leaves; ++hist[std::min<uint32_t>(cnt[c], 5) - 1]; leafMax = std::max(leafMax, cnt[c]); continue; }
        const float4 &lo = o[2 * c], &hi = o[2 * c + 1], *k = &nodes[4 * size_t(ref[c])];
        for (int b = 0; b < 4; b += 2)
          outside += k[b].x < lo.x || k[b].y < lo.y || k[b].z < lo.z || k[b + 1].x > hi.x || k[b + 1].y > hi.y || k[b + 1].z > hi.z;
      }
    }
    std::fprintf(stderr, "info: bvh-stats tris=%zu refs=%u nodes=%zu leaves=%zu leaf1=%zu leaf2=%zu leaf3=%zu leaf4=%zu leaf5up=%zu leafMax=%u depth=%u "
                 "sah=%.4f emptyBoxes=%.2f outside=%zu msVerts=%.0f msBuild=%.0f msLayout=%.0f msTris=%.0f\n", N, bvh.idxCount, nNodes, leaves, hist[0], hist[1], hist[2],
                 hist[3], hist[4], leafMax, depthMax, double(bvh.SAHCost()), empty, outside, lapMs[0], lapMs[1], lapMs[2], lapMs[3]);
  }
#endif
  return true;
}

}  // namespace daylight

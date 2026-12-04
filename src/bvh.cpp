// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// The CUDA backend's scene (bvh.h) on the host: tinybvh's SAH builder (Bonsai over its AVX2 binned builder, threaded)
// over the triangles, then the tree laid out depth-first as BVH2 nodes with both child boxes inline, the triangles in
// leaf order. No spatial splits (tinybvh's default): every triangle sits in one leaf, so a ray meets it once (with
// splits the rays visited a quarter more nodes in a box soup, a city and 12 M triangles: rt_cuda.cuh).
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
#include <cstring>
#include <new>
#include <stdexcept>
#include <vector_functions.h>   // make_float4
#ifdef DAYLIGHT_RT_STATS   // the counter build (rt_cuda.cuh): the tree in numbers, to stderr
#include <chrono>
#include <cstdio>
#endif

namespace daylight {

size_t bvh_bytes(size_t nTris) { return nTris ? kBvhHeadBytes + nTris * size_t(kBvhNodeBytes + kBvhTriBytes) : 0; }

// tinybvh ends the process on a fatal error unless its handler throws: out of memory becomes std::bad_alloc (run() and
// views::run() report "out of memory: host memory ran out ..."), anything else an exception with its text.
// ponytail: a fatal error on one of tinybvh's pool threads still ends the process (an exception cannot leave a thread);
// its allocations happen on the calling thread in practice
[[noreturn]] static void fatal(const char* msg) {
  if (std::strstr(msg, "out of memory")) throw std::bad_alloc();
  throw std::runtime_error(std::string("BVH build: ") + msg);
}

static float bits(uint32_t u) { float f; std::memcpy(&f, &u, 4); return f; }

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
  // tinybvh reads 16-byte vertices (a 12-byte stride would read past the last one)
  std::vector<tinybvh::bvhvec4> v(t.v.size());
  for (size_t k = 0; k < v.size(); ++k) v[k] = tinybvh::bvhvec4(t.v[k].x, t.v[k].y, t.v[k].z, 0.f);
  BVH_STATS(lap();)
  tinybvh::BVH bvh;
  bvh.Build(tinybvh::bvhvec4slice(v.data(), uint32_t(v.size())), reinterpret_cast<const uint32_t*>(t.i.data()), uint32_t(N));
  if (bvh.idxCount != N) { err = "gpu_build: the BVH split triangles"; return false; }
  BVH_STATS(lap();)

  // Depth-first: node 0 = the root, a child node gets the next index when its parent is laid out.
  using Node = tinybvh::BVH::BVHNode;
  const Node* bn = bvh.bvhNode;
  std::vector<float4> nodes;
  if (!bn[0].isLeaf()) {
    struct Item { uint32_t src, dst, depth; };
    std::vector<Item> todo{{0, 0, 1}};
    nodes.resize(4);
    while (!todo.empty()) {
      const Item it = todo.back();
      todo.pop_back();
      if (it.depth > kBvhDepth) { err = "gpu_build: the BVH is deeper than " + std::to_string(kBvhDepth) + " levels"; return false; }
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
      o[0] = make_float4(l.aabbMin.x, l.aabbMin.y, l.aabbMin.z, bits(ref[0]));
      o[1] = make_float4(l.aabbMax.x, l.aabbMax.y, l.aabbMax.z, bits(ref[1]));
      o[2] = make_float4(r.aabbMin.x, r.aabbMin.y, r.aabbMin.z, bits(cnt[0]));
      o[3] = make_float4(r.aabbMax.x, r.aabbMax.y, r.aabbMax.z, bits(cnt[1]));
    }
  }

  BVH_STATS(lap();)
  const size_t nNodes = nodes.size() / 4;
  if (kBvhHeadBytes + nNodes * kBvhNodeBytes > UINT32_MAX) { err = "gpu_build: the BVH's nodes take more than 4 GiB"; return false; }   // BvhHead's offsets
  const size_t head = kBvhHeadBytes / sizeof(float4);
  blob.resize(head + nodes.size() + 3 * N);
  BvhHead h{uint32_t(nNodes), uint32_t(N), kBvhHeadBytes, uint32_t(kBvhHeadBytes + nNodes * kBvhNodeBytes)};
  std::memcpy(&blob[0], &h, sizeof h);
  std::copy(nodes.begin(), nodes.end(), blob.begin() + head);
  float4* tri = blob.data() + head + nodes.size();
  const size_t B = size_t(1) << 16;   // triangles per task: the fill reads vertices all over the scene, a core each
  par_for((N + B - 1) / B, [&](size_t task) {
    for (size_t k = task * B, end = std::min(N, k + B); k < end; ++k) {   // leaf order = tinybvh's primIdx order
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
    uint32_t leafMax = nNodes ? 0 : uint32_t(N);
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
                 "sah=%.4f outside=%zu msVerts=%.0f msBuild=%.0f msLayout=%.0f msTris=%.0f\n", N, bvh.idxCount, nNodes, leaves, hist[0], hist[1], hist[2],
                 hist[3], hist[4], leafMax, depthMax, double(bvh.SAHCost()), outside, lapMs[0], lapMs[1], lapMs[2], lapMs[3]);
  }
#endif
  return true;
}

}  // namespace daylight

// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// The CUDA backend's scene (bvh.h) on the host: tinybvh's SAH builder (Bonsai over its AVX2 binned builder, threaded)
// over the triangles, then the tree laid out depth-first as BVH2 nodes with both child boxes inline, the triangles in
// leaf order. No spatial splits (tinybvh's default): every triangle sits in one leaf, so a ray meets it once.
// ponytail: the build runs on the CPU (~1-3 s and ~100 B of host RAM per triangle at 17M); a GPU builder (H-PLOC) if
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
#include <cstring>
#include <new>
#include <stdexcept>
#include <vector_functions.h>   // make_float4

namespace daylight {

size_t bvh_bytes(size_t nTris) { return nTris ? sizeof(BvhHead) + nTris * size_t(kBvhNodeBytes + kBvhTriBytes) : 0; }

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
  // tinybvh reads 16-byte vertices (a 12-byte stride would read past the last one)
  std::vector<tinybvh::bvhvec4> v(t.v.size());
  for (size_t k = 0; k < v.size(); ++k) v[k] = tinybvh::bvhvec4(t.v[k].x, t.v[k].y, t.v[k].z, 0.f);
  tinybvh::BVH bvh;
  bvh.Build(tinybvh::bvhvec4slice(v.data(), uint32_t(v.size())), reinterpret_cast<const uint32_t*>(t.i.data()), uint32_t(N));
  if (bvh.idxCount != N) { err = "gpu_build: the BVH split triangles"; return false; }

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

  const size_t nNodes = nodes.size() / 4;
  blob.resize(1 + nodes.size() + 3 * N);
  BvhHead h{uint32_t(nNodes), uint32_t(N), 16u, uint32_t(16 + nNodes * kBvhNodeBytes)};
  std::memcpy(&blob[0], &h, sizeof h);
  std::copy(nodes.begin(), nodes.end(), blob.begin() + 1);
  float4* tri = blob.data() + 1 + nodes.size();
  for (size_t k = 0; k < N; ++k) {   // leaf order = tinybvh's primIdx order
    const uint32_t prim = bvh.primIdx[k];
    const uint3 ix = t.i[prim];
    uint32_t word = 0;
    if (slotted) { word = t.slot[prim]; if (slots[word].tau > 0.f) word |= kTriTranslucent; }
    const float3 a = t.v[ix.x], b = t.v[ix.y], c = t.v[ix.z];
    tri[3 * k] = make_float4(a.x, a.y, a.z, bits(prim));
    tri[3 * k + 1] = make_float4(b.x, b.y, b.z, bits(word));
    tri[3 * k + 2] = make_float4(c.x, c.y, c.z, 0.f);
  }
  return true;
}

}  // namespace daylight

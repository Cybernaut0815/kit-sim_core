// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// The CUDA backend's scene: ONE device allocation (Params::gas = its address, GasSlot::dGas), built on the host by
// bvh.cpp, traversed by rt_cuda.cuh. BvhHead (padded to kBvhHeadBytes), then nNodes BVH2 nodes, then nTris triangles in
// leaf order: a triangle bvh.cpp split is there once per piece, whole, and where two pieces met in one leaf the second
// is an entry no leaf names. The nodes start on a 64-byte boundary: a node's four loads then touch two 32-byte cache
// sectors of one line (three, in two lines for every other node, when they started at byte 16).
#pragma once
#include <stdint.h>

struct BvhHead { uint32_t nNodes, nTris, nodeOff, triOff; };   // offsets in bytes from the head
constexpr uint32_t kBvhHeadBytes = 64;

// A node: 4 x float4 = (lmin, lref) (lmax, rref) (rmin, lcount) (rmax, rcount), the bounds of both children inline
// (Aila & Laine 2009). A child with count 0 is the node ref; else a leaf: the triangles [ref, ref + count). Node 0 is the
// root; a scene of one leaf has no node (nNodes 0): its triangles [0, nTris) are tested directly. At most kBvhDepth
// levels (rt_cuda.cuh's stack).
// A triangle: 3 x float4 = (v0, prim) (v1, slot word) (v2, 0): the vertices as given (bit for bit: shared edges stay
// shared), prim = its index in build order (views' labels, SceneMesh::tri0), slot word = its global slot (0 when the
// scene is not slotted) | kTriTranslucent when that slot transmits (fixed at build, as OptiX's geometry flags).
constexpr uint32_t kTriTranslucent = 0x80000000u;
constexpr uint32_t kBvhNodeBytes = 64, kBvhTriBytes = 48, kBvhDepth = 64;

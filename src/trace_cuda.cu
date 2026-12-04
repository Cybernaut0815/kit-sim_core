// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// The CUDA backend's kernels: trace_dev.cu's raygens over rt_cuda.cuh (the BVH built by bvh.cpp), and their launch.
// Built with --use_fast_math like the OptiX-IR, so both backends do the same arithmetic outside the intersector.
#define DAYLIGHT_RT_CUDA 1
#include "trace_dev.cu"
#include "internal.h"
#include <algorithm>
#include <cstdio>
#include <cuda_runtime.h>

namespace daylight {

bool cuda_rt_params(const Params& p, std::string& err) {
  const cudaError_t e = cudaMemcpyToSymbol(params, &p, sizeof p);   // __constant__: one per translation unit
  if (e != cudaSuccess) { err = std::string("cudaMemcpyToSymbol(params): ") + cudaGetErrorString(e); return false; }
  return true;
}

// nx x ny launch indices (x the sensor: a warp = 32 neighbouring sensors on one direction word; raygen bits: ny words
// come in, an index is kRtWords of them, rt_cuda.cuh), y in slices of at most 65535 (the grid's y limit).
bool cuda_rt_launch(int prog, size_t nx, size_t ny, std::string& err) {
  if (prog == kBits) ny = (ny + kRtWords - 1) / kRtWords;
  const unsigned block = 128, gx = unsigned((nx + block - 1) / block);
  for (size_t y0 = 0; y0 < ny; y0 += 65535) {
    const unsigned rows = unsigned(std::min<size_t>(65535, ny - y0));
    const dim3 grid(gx, rows);
    const unsigned X = unsigned(nx), Y = unsigned(ny), Y0 = unsigned(y0);
    switch (prog) {
      case kBits: k_rt_bits<<<grid, block>>>(X, Y, Y0); break;
      case kBytes: k_rt_bytes<<<grid, block>>>(X, Y, Y0); break;
      case kBounce: k_rt_bounce<<<grid, block>>>(X, Y, Y0); break;
      default: k_rt_view<<<grid, block>>>(X, Y, Y0); break;
    }
  }
  const cudaError_t e = cudaGetLastError();
  if (e != cudaSuccess) { err = std::string("ray tracing kernel: ") + cudaGetErrorString(e); return false; }
  return true;
}

#ifdef DAYLIGHT_RT_STATS
// The counters of rt_cuda.cuh so far, a line per raygen and ray mode that traced: "info: rt-stats bits occlude rays=.. ..".
void cuda_rt_stats_print() {
  static const char* const prog[kStProgs] = {"bits", "bytes", "view", "bounce"};
  static const char* const mode[3] = {"occlude", "transmit", "closest"};
  static unsigned long long s[kStProgs][3][kStN];
  if (cudaMemcpyFromSymbol(s, rt_stat, sizeof s) != cudaSuccess) return;
  for (int p = 0; p < kStProgs; ++p)
    for (int m = 0; m < 3; ++m) {
      if (!s[p][m][kStRays]) continue;
      std::fprintf(stderr, "info: rt-stats %s %s", prog[p], mode[m]);
      for (int k = 0; k < kStN; ++k) std::fprintf(stderr, " %s=%llu", kStName[k], s[p][m][k]);
      std::fprintf(stderr, "\n");
    }
}
#endif

}  // namespace daylight

tinybvh (MIT, Jacco Bikker / Breda University of Applied Sciences): the headers the CUDA ray tracing backend's BVH
builder (src/bvh.cpp) includes, unchanged, from https://github.com/jbikker/tinybvh at commit
58439efd892f6738f7ffc4e7fcf3cd50ecb9a3b2 (2026-11-20, version 1.9.2). Vendored rather than fetched: the repository is
~800 MB of history and test data, and builds (containers included) need no network for it. Update: copy these files
from a newer commit, note it here, rebuild and run ctest.

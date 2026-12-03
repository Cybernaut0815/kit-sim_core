# Performance

RTX 2060 6 GB, driver 592.27, `--bench`, annual Boston EPW, radiation + sun hours.

| sensors | triangles (grid + boxes) | directions / sensor | rays | GAS build | trace | GRays/s | wall total |
|---|---|---|---|---|---|---|---|
| 100 k | 0.3 M | 290 + 4430 suns | 0.47 G | 7 ms | 0.24 s | 2.0 | 0.6 s |
| 1 M | 3 M | 290 + 4430 suns | 4.7 G | 44 ms | 1.7 s | 2.8 | 2.6 s |
| 1 M | 12 M | 290 + 4430 suns | 4.7 G | 260 ms | 2.5 s | 1.9 | 4.2 s |
| 1 M | 12 M | 1154 (MF2) + 4430 suns | 5.6 G | 258 ms | 3.0 s | 1.9 | 4.8 s |

Wall total includes the Perez sky model for 8760 steps, GAS build, tracing, reductions and output. Launches are
chunked to ~150 ms (Windows TDR). Expect 5-10x on Ada/Blackwell GPUs.

Transmission (`--transmission on`): the GAS gets per-triangle SBT offsets (one hit record per optics slot) only when a
slot transmits; default runs keep the single-record layout (when it was chosen, offsets on every build cost 18 % GAS
memory and ~6 % GRays/s). 1 M sensors / 12 M triangles with one of the boxes' 16 slots porous (`--optics
bench_boxes/1=0.2,0.5,porous`): GAS 616 MB instead of 506, trace 2.9 s instead of 2.2 (1.65 GRays/s; transmittance
bytes, 18 chunks of 256 MiB), wall 5.2 s instead of 3.9. Rays go on through every translucent crossing: with every box
porous (100 k sensors, 0.3 M triangles) the trace runs at 0.5 GRays/s instead of 3.5. Byte-mode launches start at
2^13 threads (2^11 on the CUDA backend) and aim at 30 ms, leaving room below the TDR when the crossings vary from
sensor to sensor.

Reflected light (`--bounces N`, `--bounce-samples 1024`): a second pass per chunk, one thread per sensor tracing its
paths from closest hit to closest hit. 1 M sensors, annual clear sky (Boston, `--clear-sky --lat 42.35 --lon -71.07`),
the GPU shared with another session (15-30 % load, 79 C: the visibility pass ran ~10 % below the table above):

| scene | sky density | bounces | reflected-light pass | paths/s | wall total |
|---|---|---|---|---|---|
| grid + 10 k boxes (`--bench 1000000 120000`) | 1 | 1 | 2.1 s | 494 M | 5.6 s |
| | 1 | 2 | 2.2 s | 455 M | 5.5 s |
| | 4 | 1 | 2.1 s | 485 M | 7.9 s |
| | 4 | 2 | 2.3 s | 453 M | 7.7 s |
| the same, `--transmission on --optics bench_boxes/1=0.2,0.5,porous` | 1 | 1 | 2.9 s | 357 M | 7.2 s |
| `--bench` (12 M triangles) | 1 | 1 | 69 s | 15 M | 76 s |
| | 1 | 2 | 103 s | 10 M | 111 s |
| | 4 | 1 | 175 s | 6 M | 194 s |
| | 4 | 2 | 203 s | 5 M | 220 s |

Closest hits have no first-hit exit, so the pass depends on the geometry far more than the visibility does: `--bench`
puts 833 k random boxes on 1 km^2, overlapping ~250 deep, the worst case for closest hits (30x slower per path than
the city-like 10 k boxes; the visibility pass does not notice). A second bounce adds 5-10 % in the city-like scene and
16-49 % on `--bench` (one thread runs a sensor's paths, so the ~4 % that survive the Russian roulette at the second
reflection keep most warps busy for another segment among the dense boxes); interiors, where paths stay long, pay more.
Time is linear in M. With bounces, slots that differ in rho or glass give the GAS a hit record per slot (as a
transmitting slot does: ~20 % more GAS memory, a few % slower visibility) under a resident-scene key of its own, so a
server that switches bounces on and off for such a model rebuilds it each time or parks both. At sky density 4 the
rows (2306 bins, 9 kB per sensor) cut chunks to 29 k sensors (35 chunks instead of 3), which costs the city-like scene
nothing but slowed both passes of `--bench` (launch tails, there and in the visibility's smaller launches). Without
`--bounces` the pass does not run and the visibility keeps its kernel (byte mode has its own raygen): `--bench` best of
3 against the build before reflected light, interleaved, 1.37 vs 1.36 GRays/s (both throttled at 88 C).

Own planes (a sensor in the plane of a large triangle, [input.md](input.md)): a visibility hit under 1/32 m above the
sensor's plane has its triangle fetched (any other hit costs one comparison), and only a hit on an own plane has the
ray walked again by closest hits, two or three traversals more; a warp waits for every lane that walks. Measured with
the GPU thermally capped at 960 MHz (84-90 C, times about twice the table's), Boston annual, radiation + sun hours,
best of 4, trace ms, this build against the build before the rule: 100 k sensors (a 1 m grid, self-occluding) lying in
a 2 km ground quad at the recentred origin 381 vs 169, with 1000 boxes on the quad 439 vs 213, in byte mode with the
boxes porous 1887 vs 770; with the quad 5 cm lower both builds take 131-138 / 215-235 / 822-827 and this build gives the
sensors in the plane exactly those values (the build before was cheaper there only because false hits cost the
sensors 1-23 % of their radiation, 0.3-36 % in byte mode); a 0.1 m grid between 3 cm curbs, every curb hit under
1/32 m and none an own plane, 338 vs 275, with 30 cm curbs 272 vs 299, the values identical. The first version of the
rule walked after every such hit without the fetch: 336 / 394 / 1665 in the plane, 508 between the 3 cm curbs.
`--bench` never takes the path: its boxes start 0.1 m above the grid, and recentring puts the grid 30 m below the
bounding box's centre, where offset_ray's 256 ulps (5e-4 m) are far above its 1 m cells' error. So its A/B, the same
GPU state, interleaved A-B-B-A, best of 6, this build vs the build before the rule, measures code generation only:
`--bench` 4248 vs 4240, 10 k boxes 2659 vs 2644, one box 1340 vs 1478, byte mode (10 k boxes, one porous slot) 3202 vs
3229; `--bounces 1` (10 k boxes) against the first version of the rule, 8 runs each, medians: visibility 2681 vs 2676,
reflected light 3414 vs 3390 (+0.7 %, inside both builds' 3.32-3.49 s spread).

Noise (canyon fixture, 400 facade sensors with a ground mesh, one bounce, against M = 65536): at M 1024 the annual
radiation is within 0.5 % (median sensor) and 2.3 % (95th percentile) of the reference, the reflected part itself
(~11 % of the total) within 4.5 % / 13 %; a single instant (06-21 12:00) within 2.3 % / 14 %, its reflected part
17 % / 48 %. Sums over the sensors are unbiased (< 0.07 %); everything scales as 1 / sqrt(M).

Mesh transport (`validate/ingest.py`, 1000 x 1000 quad grid = 1 002 001 points / 2M triangles, one time step, same
machine, seconds, best of 2; the USD rows need the `vs2022-usd` build):

| path | seconds |
|---|---|
| core `.dmesh` read (44 MB) | 0.025 |
| core `.obj` read (64 MB, `std::from_chars` + Clinger fast path; was 0.95 with `strtod`) | 0.23 |
| core `.usdc` read (12 MB, LightUSD) / `.usda` (49 MB) | 0.10 / 0.45 |
| core values out, 1M rows: `--out v.npy` / `--out v.txt` | 0.04 / 1.0 (text: formatting is 0.06, the rest is this machine's on-close file scan) |
| core wall `.dmesh` in, `.npy` out (CUDA start, GAS, trace, exit included) | 1.04 |
| Python `.usdc` -> `.dmesh`: `Stage.Open` + `meshes()` + `to_dmesh` (was ~10.8 with per-face lists and OBJ text) | 0.03 + 0.06 + 0.14 |
| Python `.usda` `Stage.Open` (pxr text parser) | 2.1 - 2.7 |
| Python values back: `np.load` / `np.loadtxt` | 0.004 / 0.13 |
| TypeScript `.glb` (36 MB, 2M triangles): `fromGLB` / `toDmesh` / write | 0.04 / 0.03 / 0.18 |
| TypeScript values back, 1M rows: `.npy` (`parseNpy`) / text (`parseValues`) | 0.22 / 1.2 |

## Views

`views --bench` (default `1000000 10000000`, [views.md](views.md)) builds a street-grid city (`city()` in
`src/main.cpp`): 29 x 29 blocks of 40 x 40 m between 20 m streets. Every 8th block is a park (a lawn 5 cm above the
ground, target `park`, 16 trees on a 10 m grid); each of the others holds one box building 10 to 60 m high (mt19937,
seed 42), whose four facades, split into quads of about 2 m, are the receivers: 1,016,560 facade sensors in view mode
at the defaults (`120,-70,50`, 2 deg cells: 3,600 rays each). Everything else is context: the roofs, the parks, street
trees every 15 m along the middle of every street (4 x 4 m boxes from 2 to 8 m up), a 50 m water strip along the south
edge (5 cm up, target `water`) and a ground plane at z 0 split into quads until the scene has about NTRIS triangles,
9,995,852 in all. Measured at 1e82c40 on the RTX 2060, two runs, each started at 81 C (the coolest the GPU idled at,
another application on it) and ended at 86 C:

| sensors | triangles | rays / sensor | closest-hit rays | GAS | trace | G rays/s | reduce | run total |
|---|---|---|---|---|---|---|---|---|
| 1,016,560 facade quads | 9,995,852 | 3,600 | 3.66 G | 190 MB | 1.84 s | 1.98-1.99 | 0.66 s | 3.58-3.66 s |

Run total is `views::run` (triangulation, GAS build, sensors, trace, reduce, columns); the city is built before it and
no file is written. Closest hits have no first-hit exit, so the trace depends on the scene far more than daylight's
visibility does (a street's rays end at the next facade, a roof's cross the city); the launches follow daylight's byte
mode (2^13 threads first, then ~40 ms each, at most doubling), well under the Windows TDR. The reduce reads 5 bytes a
ray (a class byte, a float distance) and sums every sensor's rays in double in a fixed order, so no chunking changes a
bit; it takes ln d in float, as a double logarithm costs 4x the reduce (+18 % of a `views --bench` run on the 2060's
1/32-rate FP64).

The ray buffer is direction-major (a warp's 32 neighbouring sensors store each ray side by side, as daylight's byte
mode does). At 732ca41 it held each sensor's rays in a row, so every store touched 32 sectors: the same rays and bits,
but a 4.9-5.1 s trace (0.72-0.75 G rays/s) and a 6.45-6.7 s run; the reduce, reading those rows contiguously, took
0.39-0.43 s (it now reads strided rows). On smaller city-like scenes the trace runs 3-7x faster and the reduce
~8-11 ms slower: 31,920 facade quads in a 244k-triangle street grid 159 -> 41 ms trace, 13 -> 21 ms reduce; 40k facade
quads, 80k triangles 119 -> 32 ms, 15 -> 26 ms; an empty scene 114 -> 17 ms (interleaved best of 3-5, `-v`).

**Isovist.** All around (`views --bench --fov 360`: the same city, 10,800 rays per sensor, 11 G rays) the isovist, the
default column there, takes a kernel of its own after the shares' reduce: a lane walks its columns top-down, carrying
the row before, and takes its right neighbour's distance from the next lane (a shuffle), so it reads each ray about
once. Feature branch on the RTX 2060 at 84 C, one run each: trace 4.3-4.7 s; reduce 2.35 s with the volume against
1.49 s with `--distance mean`; run 8.3 s against 7.3 s. Folded into the shares' loop the same mesh took a 5.5 s
reduce, run as a second loop of that kernel 6.8 s; it reads memory as the shares' loop does, so it is bound by the
loads, not by the directions it recomputes (jitter off changed nothing). View mode (no isovist) is unchanged: reduce
0.61 s, run 3.71 s.

## The CUDA backend

`DAYLIGHT_BACKEND=cuda` runs the same ray programs on the CUDA cores instead of the RT cores: a two-wide BVH built on
the host ([tinybvh](../third_party/tinybvh), binned SAH; 64-byte nodes holding both child boxes), walked in
`src/rt_cuda.cuh`. Both backends from one exe on the RTX 2060 (feature/cuda-backend), interleaved A-B-B-A, the best
of two runs each, every run started at 84 C or cooler (the GPU idled at 80-87 C with other applications on it, so
OptiX itself ran 25-30 % under the tables above: read the ratios, not the absolute numbers):

| case | rays or paths | OptiX | CUDA | CUDA rate | CUDA time / OptiX time |
|---|---|---|---|---|---|
| `--bench 100000 300000` (EPW) | 0.47 G | 0.20 s | 0.55 s | 0.86 GRays/s | 2.8 |
| `--bench 1000000 3000000` (EPW) | 4.7 G | 2.24 s | 5.48 s | 0.86 GRays/s | 2.4 |
| `--bench` (1 M sensors, 12 M triangles, EPW) | 4.7 G | 3.21 s | 8.92 s | 0.53 GRays/s | 2.8 |
| byte mode, one porous slot, `--bench 100000 120000` | 0.47 G | 0.23 s | 0.47 s | 1.0 GRays/s | 2.0 |
| the same, `--bench` (12 M triangles) | 4.7 G | 4.61 s | 9.73 s | 0.49 GRays/s | 2.1 |
| a city: 32 x 32 box buildings, 156,672 facade quads of 2 m as sensors, 313,344 triangles | 0.74 G | 0.18 s | 0.51 s | 1.4 GRays/s | 2.9 |
| 100,000 sensors inside a closed shell, sky density 2: an icosphere of 327,680 triangles / a box of 65,488 quads (`validate/leak.py`) | 0.56 G | 0.32 / 0.23 s | 1.40 / 1.15 s | 0.40 / 0.49 GRays/s | 4.4 / 5.0 |
| `--bench 200000 120000 --bounces 1` (clear sky), the reflected-light pass | 0.20 G paths | 0.54 s | 3.35 s | 61 M paths/s | 6.2 |
| `--bench 1000000 120000 --bounces 1`, the reflected-light pass | 1.0 G paths | 2.92 s | 14.9 s | 69 M paths/s | 5.1 |
| `views --bench 100000 1000000` | | 0.20 s | 0.83 s | | 4.2 |
| `views --bench` (1 M facade sensors, 10 M triangles) | 3.66 G | 2.61 s | 11.6 s | 0.32 GRays/s | 4.4 |

Visibility takes 2 to 3 times OptiX's time, closest hits (views, reflected light) 4 to 6 times: they have no first-hit
exit and no blocker to remember. The scene costs more memory and a host-side build: at 12 M triangles 981 MB (48 bytes
a triangle, 64 a node) against OptiX's 596 MB, built in 4.4 s against 0.44 s (both with the GPU throttled); bhs.usd
(17.2 M triangles, `validate/big.py`) 1266 MB against 357 MB, 3.9-4.9 s against 0.27 s, and its June day (`S1`, 5.35 G
rays) traced in 15.4 s where OptiX took 3.4-4.5 s on other days.

What the traversal owes its speed to, each measured on the cases above against the build before it:

- **The nearer child first, also for first hits.** A sensor among overlapping geometry finds its occluder close by:
  the box soup 40 % faster, byte mode 35 %, the city unchanged.
- **Inner nodes until every ray of the warp is at a leaf, then the triangles** (the while-while loop of Aila & Laine
  2009): 8-17 % on visibility and views, nothing on reflected light.
- **The ray mode fixed per call** (first hit or closest, known where the ray is cast): each kernel compiles the one
  loop it needs.
- **The blocker.** A thread's 32 rays are neighbouring directions from one point, which a near or large occluder
  blocks in runs: a first-hit ray tests the opaque triangle that blocked the thread's ray before, and only walks the
  tree when that one lets it pass. The box soup: 0.3 M triangles 1.03 -> 0.54 s, 3 M 15.8 -> 5.5 s, 12 M 28.2 -> 8.9 s,
  byte mode at 12 M 34.8 -> 9.7 s; bhs.usd `S1` 19.3-20.5 -> 15.4 s. Where occluders are small or far the test mostly
  fails, a triangle for nothing: the city +3.5 %, the closed shells +2-3 % (inside the runs' spread). Any opaque hit
  blocks, so the result is the walk's, except for rays that graze the remembered triangle's edge outside the boxes
  the walk would enter (bhs.usd `S1`: 179 of 17.2 M sensors differ from the OptiX run, 187 without the blocker).

Measured and not kept: an 8-wide BVH, compressed (Ylitie, Karras & Laine 2017: a third faster on the small box soup
before the steps above, but 39 % slower on the city, 50 % on views, and against the final loop 1.9x slower at 3 M
triangles, 3.2x at 12 M) or with float boxes (the city 26 % slower, reflected light 2x); a 64-register cap, a higher
SAH triangle cost, an fma box test (each within 3 %); a thread's 32 rays in one loop, a lane starting its next ray
while the warp's others are still on theirs (the soup 4.5 % faster, the city 4.5 % slower; with the blocker no gain
on the soup); the blocker as a whole leaf (the city 6 % slower) or given up after two failures in a row (the soup
kept 18 % of its 48 %). Not tried: sensors in Morton order (a warp is 32 neighbours in the mesh's own order), the
stack in shared memory.

**Launches.** Both backends share the sub-launch policy that keeps a launch well under the 2 s Windows TDR; `-v`
prints the longest one (`info: longest launch N ms`). Two limits came with the CUDA backend, whose rays cost more: a
byte-mode launch starts at 2^11 threads there (2^13 on OptiX), and the reflected-light pass, on both backends, first
launches one sample of 2^14 sensors and then sizes its launches in sensors (down to 2^13, up to the whole chunk, the
usual case) before it adds samples. The worst cases, with the GPU throttled (91 C, 300-960 MHz, times 2-4x those of a
cool card), longest launch on OptiX / CUDA: every `--bench` box porous at tau 1 (10,000 sensors, 0.3 M triangles)
59 / 206 ms (2.8 s on CUDA before the limit, OptiX 0.63 s at 300 MHz); `--bench 100000 12000000 --bounces 1
--bounce-samples 64` 450 / 452 ms (1.85 s before); the same with 1 M sensors 825 / 1153 ms; `views --bench`
367 / 485 ms. bhs.usd ran all four `big.py` cases on CUDA (June day 15 s, annual 582 s, vertices 45 s, one bounce at
256 samples 1367 s where OptiX took 36-113 s: interiors, every path a closest hit in 17 M triangles, the GPU at 94 C).

In-process the scene stays resident as on OptiX; a CLI run pays the host build each time.

## In-process vs CLI

Wall time per run from Python on the RTX 2060 (2026-11-18, `feature/bindings`), the same meshes and flags: the process
runner (`daylight.run_meshes`: writes the `.dmesh` files, starts the exe, reads its `.npy`) against the C ABI
(`daylight.native.run` on `daylight_c.dll`, [c-abi.md](c-abi.md)), each mode in a fresh Python process, interleaved,
2 x 4 runs per row, medians. The values were identical in both modes.

| scene | flags | CLI per run | in-process, first run | in-process, next runs |
|---|---|---|---|---|
| 4 ground quads + a box | daylight sun hours, June 21 hourly | 0.70 s | 0.40 s | 0.9 ms |
| the same | views `--fov 360 --offset 1.6` | 0.61 s | 0.36 s | 1.0 ms |
| 10 x 10 blocks, 206,480 facade quads (1 m), roofs, ground | daylight sun hours, June 21 hourly | 0.92 s | 0.62 s | 103 ms |
| the same | views `--fov 120` (3,600 rays per quad, 743 M rays) | 1.31 s | 0.94 s | 504 ms |

A CLI run pays about 0.5 s before tracing: the process, the CUDA context and OptiX pipeline, writing and reading the
files, triangulating and building the scene. In-process the first run pays the GPU start once (about 0.35 s); later
runs over the same `SimulationMesh` objects reuse the resident scene (no triangulation, upload or GAS build), so what is left is
the run itself: about 1 ms for a small model, the sky and reduce work for the daylight city, mostly the 0.29 s trace
for the views city. Creating the meshes in-process took 5-11 ms. One large run gains little; repeated runs over the
same model (parameter studies, Grasshopper sliders, notebooks, a server) gain the most.

## Other GPUs

The numbers above are an RTX 2060 (Turing, compute capability 7.5). The same exe runs on any NVIDIA GPU of 7.5 or newer
without a rebuild: the OptiX programs are OptiX-IR (`compute_75`) that the driver compiles for the installed card at
startup (cached in `%LOCALAPPDATA%\NVIDIA\OptixCache`), and `src/gpu.cu` carries native `sm_75` code plus `compute_75`
PTX (`DAYLIGHT_CUDA_ARCHITECTURES`, default `75-real;75-virtual`), which newer cards (RTX 30 / 40 / 50, A100, H100)
compile once per card and driver (cached in `%APPDATA%\NVIDIA\ComputeCache`). A PTX-only build gives byte-identical
`validate/golden.py` results, so newer cards compute the same numbers. Expect faster runs there (more RT cores, more
memory bandwidth); launch sizes are measured per GPU, so the Windows 2 s TDR guard needs no tuning. GPUs older than
Turing (Pascal, Maxwell, Volta) are not supported: the OptiX-IR targets 7.5. `-DDAYLIGHT_CUDA_ARCHITECTURES=native`
builds for the build machine's card only (no PTX: that exe fails on any other card).

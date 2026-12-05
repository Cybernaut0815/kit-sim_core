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
reflection keep most warps busy for another segment among the dense boxes); interiors, where paths stay long, pay
more. Time is linear in M. With bounces, slots that differ in rho or glass give the GAS a hit record per slot (as a
transmitting slot does: ~20 % more GAS memory, a few % slower visibility) under a resident-scene key of its own, so a
server that switches bounces on and off for such a model rebuilds it each time or parks both. At sky density 4 the
rows (2306 bins, 9 kB per sensor) cut chunks to 29 k sensors (35 chunks instead of 3; 4 since chunks hold whole sensor
blocks), which costs the city-like scene nothing but slowed both passes of `--bench` (launch tails, there and in the
visibility's smaller launches). Without `--bounces` the pass does not run and the visibility keeps its kernel (byte
mode has its own raygen): `--bench` best of 3 against the build before reflected light, interleaved, 1.37 vs 1.36
GRays/s (both throttled at 88 C).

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
`src/rt_cuda.cuh`. Both backends from one exe on the RTX 2060 (feature/cuda-perf, 2026-12-04), interleaved A-B-B-A,
the best of four runs each. The GPU idled at 85-90 C with other applications on it and the driver held its clock down
(software thermal slowdown), so OptiX itself ran under the tables above: read the ratios, not the absolute numbers. Runs
with the clock under 700 MHz were thrown away and repeated. The last column is the ratio before the second round of
work on the tracer (below), as measured on 2026-12-03 (the best of two runs):

| case | rays or paths | OptiX | CUDA | CUDA rate | CUDA time / OptiX time | before |
|---|---|---|---|---|---|---|
| `--bench 100000 300000` (EPW) | 0.47 G | 0.22 s | 0.17 s | 2.8 GRays/s | 0.77 | 2.8 |
| `--bench 1000000 3000000` (EPW) | 4.7 G | 2.52 s | 1.87 s | 2.5 GRays/s | 0.74 | 2.4 |
| `--bench` (1 M sensors, 12 M triangles, EPW) | 4.7 G | 3.16 s | 2.91 s | 1.6 GRays/s | 0.92 | 2.8 |
| byte mode, one porous slot, `--bench 100000 120000` | 0.47 G | 0.26 s | 0.19 s | 2.6 GRays/s | 0.73 | 2.0 |
| the same, `--bench` (12 M triangles) | 4.7 G | 3.79 s | 3.69 s | 1.3 GRays/s | 0.97 | 2.1 |
| a city: 32 x 32 box buildings, 156,672 facade quads of 2 m as sensors, 313,344 triangles | 0.74 G | 0.19 s | 0.38 s | 1.9 GRays/s | 2.0 | 2.9 |
| 100,000 sensors inside a closed shell, sky density 2: an icosphere of 327,680 triangles / a box of 65,488 quads (`validate/leak.py`) | 0.56 G | 0.23 / 0.21 s | 0.73 / 0.59 s | 0.76 / 0.94 GRays/s | 3.2 / 2.8 | 4.4 / 5.0 |
| `--bench 200000 120000 --bounces 1` (clear sky), the reflected-light pass | 0.20 G paths | 0.61 s | 2.70 s | 74 M paths/s | 4.4 | 6.2 |
| `--bench 1000000 120000 --bounces 1`, the reflected-light pass | 1.0 G paths | 2.61 s | 10.6 s | 94 M paths/s | 4.1 | 5.1 |
| `views --bench 100000 1000000` | | 0.23 s | 0.98 s | | 4.2 | 4.2 |
| `views --bench` (1 M facade sensors, 10 M triangles) | 3.66 G | 2.63 s | 11.6 s | 0.32 GRays/s | 4.4 | 4.4 |

On the bench's box soup the CUDA backend now takes less time than OptiX (0.7 to 1 times): with the suns by time of day
nearly every sun ray is answered by the blocker, one triangle test and 0.6 nodes fetched per ray (0.3 M triangles; 1.9
at 12 M), where OptiX walks its tree for each. Where occluders are few and far (the city's facades: 2 times OptiX's
time) or every ray ends on another small triangle (the closed shells: 3 times) the blocker saves less. Closest hits
(views, reflected light) take 4 to 4.4 times: they have no first-hit exit and no blocker to remember. A building
model's own faces do worse than the bench where the sky's rays outnumber the suns' (a day: 4.5 to 5 times; a year:
1.9; a building model, below). Against the first round's tracer in the same session, CUDA time: the soups 66-73 %
less, byte mode 63-67 %, the closed shells 55-60 %, the city 35 %, reflected light 20 %, views unchanged; OptiX gained
by the sensor order alone (below).

The table is the second round's. The third round's step loop (below) takes more off the CUDA column, measured CUDA
against CUDA; the ratios were not taken again at the table's clock. On 2026-12-05, with the clock held at 960 MHz
(which OptiX's runs of a fifth of a second barely feel, and CUDA's do), they read 0.66 and 0.92 (the soups of 0.3 M and
3 M), 2.1 (the city), 3.3 / 2.8 (the closed shells), 4.9 (reflected light) and 4.6 (views): as in the table, the
tracer's gain and the clock's loss cancelling.

The fourth round (the triangle test, the suns nothing weighs, the sensor order by faces; all below), measured at its
end against the tracer before it, both backends of each exe back to back, every run started with the GPU at 86 C or
less (none had to be repeated for a clock under 700 MHz). The host's two steps act on both backends, so the ratio
shows the tracer's part and the last column all of it:

| case | CUDA time / OptiX time, before -> after | CUDA time |
|---|---|---|
| the box soups, 0.3 M / 3 M triangles | 0.78 -> 0.75 / 0.91 -> 0.88 | -14 % / -8 % |
| byte mode | 0.88 -> 0.81 | -12 % |
| the city (radiation alone) | 1.86 -> 1.77 | -30 % |
| the closed shells, sphere / room | 3.10 -> 3.06 / 2.73 -> 2.57 | -18 % / -15 % |
| reflected light | 6.0 -> 5.6 | -3 % |
| views, 1 M / 10 M triangles | 5.0 -> 4.6 / 5.7 -> 5.0 | -7 % / -12 % |
| the bridge / turned 45 degrees (OptiX's runs of 0.1 s spread widely) | 5.6 -> 5.8 / 5.7 -> 5.0 | -4 % / -7 % |
| bhs.usd, a June day (`S1`) | 4.7 -> 3.9 | -18 % (14.8 -> 12.1 s) |

The scene costs more memory and a host-side build: at 12 M triangles 981 MB (48 bytes a triangle, 64 a node) against
OptiX's 596 MB, built in 3.8-4.3 s against 0.44-0.48 s; bhs.usd (17.2 M triangles, `validate/big.py`) 1266 MB against
357 MB, 3.0-6.0 s against 0.22-0.27 s.

What the traversal owes its speed to, each measured on the cases above against the build before it:

- **The nearer child first, also for first hits.** A sensor among overlapping geometry finds its occluder close by:
  the box soup 40 % faster, byte mode 35 %, the city unchanged.
- **One loop, a step a turn.** A ray's walk takes one step per turn of a single loop, an inner node or the next
  triangle of its leaf, so no ray of a warp waits for another's way down or for another's leaf. The first two rounds
  ran the while-while loop of Aila & Laine 2009 (inner nodes until every ray of the warp is at a leaf, then the
  leaves), which had gained 8-17 % on visibility and views against leaves walked whole as they came. It makes a ray at
  a leaf of two triangles wait for the largest leaf in its warp, and the third round's model has leaves of 208 (the
  bridge, below). CUDA time against while-while in the same session: the bridge 32 % less, the tessellated sphere
  30 %, the closed room 18 %, the box soup 15 % (0.3 M triangles) and 9 % (3 M), reflected light 14 %, byte mode 5 %,
  the city the same (-2 to +0.2 %). With the GPU's clock held at 960 MHz by its temperature the gains grow (the sphere
  43 %, the room 41 %, the soup 17 %, reflected light 14 %) and the city is 9 % slower, four rounds alike: its warps
  walk together, which the nested loops did in fewer instructions, and a slow clock shows instructions where a fast
  one shows memory. More node steps a turn (3 or 8, then a triangle) left the sphere's gain and made the city 12-14 %
  slower.
- **Thin triangles split before the build.** A long thin triangle across the axes has a box thousands of times its
  size, and every ray through that box walks down to it. tinybvh's presplit (Karras & Aila 2013, section 5) cuts such
  triangles' boxes into pieces before the build, at most 30 % more references, handed out by box area less triangle
  area; a split triangle is referenced from several leaves and tested whole, as given. The bridge: 15 % more
  references, 69 -> 19 triangle tests a ray, 31 % less time on top of the step loop; turned 45 degrees about the
  vertical, 33 -> 12. The split is not free: tinybvh's pass over the triangles is serial (0.65 s at 12.6 M, split or
  not), and the building model below took 14 % more references and memory, built 1.5 s longer and traced no faster
  (its rays end on the next wall). So bvh.cpp first measures, on all cores (under 50 ms at 17 M), how many empty boxes
  a point of the model lies in: the middles of 256 triangles' boxes against the boxes of up to 2^18 triangles, a box
  counted by the share of its surface that is none of its triangle's. That is the number of triangle tests a ray
  leaving a sensor there cannot avoid in the tree as built, and a split can save: 25 on the bridge, 14 turned, 3.1 in
  the building, 0.7 in the sphere, 0.3 in the room, 0 in the box soups and the city (a triangle along the axes has a
  box as flat as itself). The split runs from 8 up; every other scene here keeps its tree, bit for bit. The points
  are the model's own, as sensors on its faces are: a scene whose sensors sit in a small part of it is judged by the
  whole. A ray can meet a split triangle in two leaves, at the same t: nothing to a first or a closest hit, but a
  translucent crossing would count twice, so a scene with a slot that transmits is built unsplit. With any split the
  boxes grow by 2^-20 of the scene's largest coordinate, since the pieces' corners are rounded (2^-23 of it) and a ray
  that meets a triangle must enter a leaf that holds it (on the bridge 6 of 64 M rays end otherwise than in the
  unsplit tree, all grazing an edge).
- **The ray mode fixed per call** (first hit or closest, known where the ray is cast): each kernel compiles the one
  loop it needs.
- **The triangle test's frame mirrored, not swapped** (fourth round). The watertight test shears a triangle into a
  frame along the ray's largest direction component; Woop, Benthin & Wald swap the frame's other two axes where that
  component is negative, so that the winding keeps its sign. The swap negates the test's three edge functions exactly
  and changes nothing else, so the two axes are taken in cyclic order always and the face is turned instead
  (`Ray::flip`): some ten instructions fewer a triangle, and the kernels need fewer registers (reflected light
  91 -> 80, byte mode 82 -> 79). Byte mode 14 % less time, the city 6 %, the box soup 3 %, the bridge 2.5 %, reflected
  light 1.6 %, views the same; the 47 goldens' bytes as before, on an edge too (a ray exactly through one takes the
  swapped frame's numbers, negated).
- **The ray's shear computed once** (fourth round). The compiler had moved the shear's two exact divisions out of the
  ray's set-up into every triangle turn of the walk, to free their three registers over it (rematerialisation): a
  quarter of a missed triangle test's instructions. A move through inline PTX, which the compiler does not look into,
  keeps the values where they were computed: the bridge 3-5 % less time, the city 5 %, the tessellated sphere 4 %,
  the others 0-3 %, for one register in the byte-mode kernel. The order mattered: before the frame was mirrored the
  same move took 3 to 7 registers a kernel (views 72 -> 79, reflected light 91 -> 94) and gained nothing.
- **The blocker.** A thread's 32 rays are neighbouring directions from one point, which a near or large occluder
  blocks in runs: a first-hit ray tests the opaque triangle that blocked the thread's ray before, and only walks the
  tree when that one lets it pass. The box soup: 0.3 M triangles 1.03 -> 0.54 s, 3 M 15.8 -> 5.5 s, 12 M 28.2 -> 8.9 s,
  byte mode at 12 M 34.8 -> 9.7 s; bhs.usd `S1` 19.3-20.5 -> 15.4 s. Where occluders are small or far the test mostly
  fails, a triangle for nothing: the city +3.5 %, the closed shells +2-3 % (inside the runs' spread). Any opaque hit
  blocks, so the result is the walk's, except for rays that graze the remembered triangle's edge outside the boxes
  the walk would enter (bhs.usd `S1`: 179 of 17.2 M sensors differ from the OptiX run, 187 without the blocker).

- **The suns by time of day.** The blocker holds while a thread's consecutive rays lie close together. In step order
  consecutive suns are an hour apart, about 15 degrees; taken by minute of day, the days running back and forth, they
  are a day apart, 0.4 degrees at most. Nodes fetched per ray: the box soup 3.5 -> 1.2, the city 16.5 -> 8.6, a closed
  room 20.6 -> 13.4; time: the soups 58-67 % less, byte mode 65 %, 12 M triangles 55 %, the city 41 %, the room 28 %,
  the sphere 6.5 %. Host only (`run.cpp` permutes the sun part of the direction table, bit and byte dumps go back to
  step order); sums move in their last bits. OptiX keeps the step order. One case pays for it: byte mode where no ray
  ends (launches, below).
- **Two direction words to a thread,** one blocker through both, so only every second word starts without a guess:
  the box soup 10 % faster at 0.3 M triangles, 22 % at 12 M. Not more: with 4 / 8 words the soup gains 16 / 18 %, but
  that many times the directions are in flight at once and the triangles they hit fall out of the GPU's cache (the
  tessellated sphere 3.2 / 4.5 % slower, 200,000 faces of bhs.usd 7.8 % slower with 8).
- **Nodes on a 64-byte boundary** (the header padded to 64 bytes): a node's four loads touch one cache line, not two
  for every other node. 12 M triangles 15 % less, 0.3 M 6 %, views and reflected light 3 %.
- **The reflected light's samples in an order a warp shares.** Every sensor turns the same Hammersley points by its
  own two amounts; at step j a thread takes the sample its turn brings into the cell of point j, so a warp's 32
  sensors send their paths off nearly the same way and, on one surface, walk the tree together: 8-10 % less. Each warp
  starts its round through the cells somewhere else (by its place in the device's sensor arrays), so that a launch's
  warps look every way at every step: with one cell for all of them a launch's time followed the step's direction
  (launches, below); the offsets cost 1 % of the time, a tenth of the gain. Every sensor still traces each of its
  samples once (rows add up in another order: last float bits); a sample count that is no power of two keeps the given
  order.

**Sensor order, on both backends.** A warp traces 32 neighbours of the sensor array, and pays where they lie far
apart or face different ways: they cull different directions and walk different nodes. `run.cpp` sorts a block of
consecutive sensors (2^18, or a default chunk's where that is fewer) by the cube face its normals point to, then by
the Morton code of the positions, where that halves the median box diagonal of the block's warps at least, or where
it takes a quarter of the cube faces a warp's sensors look to away and leaves that diagonal within twice the given
one, and writes every result back to its sensor's row (the goldens stay byte for byte). The blocks are those of the whole sensor
array, whatever the chunks are: the order on the device, from which the CUDA backend's reflected light takes its
warps, does not depend on the chunking, and no number does. (A block is as large as a default chunk of the run, which
a series makes smaller: the same model with `--timeseries` may be sorted in other blocks, and the CUDA backend's
reflected light then differs in its last float bits.) Chunks hold whole blocks, so their rows of a series or a dump
are written through, to a pipe as well; chunks cut smaller (`Options::chunkBytes`, a GPU short of memory) end inside
sorted blocks and write each row at its place in the file, which then has to be one on disk (a 3.6 GB series of
600,000 sensors: 35 -> 49 s).
CUDA / OptiX time, the same exe with and without the sort: sensors in no order, the closed shells of `leak.py`,
48 / 37 % less (the sphere) and 43 / 19 % (the box), 200,000 shuffled faces of bhs.usd 35 / 32 %; the bench's grid,
given row by row, 11 / 4-8 %, its byte mode 13 / 5 %, its reflected light 10 / 13 % (OptiX with 1 M sensors among
12 M triangles: 13 %, byte mode 19 %). The faces came into the test in the fourth round: a warp whose sensors look
to several cube faces has most of its lanes idle for any one direction, however close they lie. CUDA / OptiX time
against the test by diagonals alone: the city's facades in mesh order (2 faces a warp) 11 / 5 % less; both sides of
every element, front and back side by side (`--sides both`: the city 22 / 21 %, the bench's grid 28 / 29 %, the
bridge 17 % on CUDA); sensors in Morton order inside the closed shells (6 faces a warp: the sphere 7 / 8 %, the
room the same to 3 % more on CUDA). A
model's own face order stays where it is much the tighter one: the same faces of bhs.usd in mesh order have warps 4.7
times tighter than sorted ones, and sorted all the same they ran 11-16 % slower on CUDA; the test leaves them (-0.1 %
on CUDA). Between twice the diagonal (sorted wins) and 4.7 times (it loses) nothing was measured. By
Morton code alone the city was 21 % slower: neighbours in space, across a street, face each other.

**Suns nothing weighs, on both backends.** A sun enters a quantity by a weight: its step's direct radiation or
illuminance, or the step's length for the sun hours. Where every requested quantity gives it 0 it added exactly 0 to
each sum, and it is no longer traced: an hour under cloud (830 of the 4430 suns a Boston year has up), every sun of a
run for diffuse light, every sun in ladybug mode without sun hours. A run that asks for radiation alone (the CLI's
default; the city above: 0.74 -> 0.61 G rays) takes 18 % less time on CUDA and 15 % on OptiX; runs with the sun hours,
as the bench and the app ask for, trace every sun as before. A series or a dump keeps all suns (their columns and
bits are the whole table's). The results of both backends keep their bytes (the goldens); `Result::nSun` and the
manifest still count the suns up.

**Counting instead of timing.** `cmake --preset vs2022-stats && cmake --build --preset release-stats` builds the CUDA
tracer with counters into `build-stats/` (`DAYLIGHT_RT_STATS`; slow, never shipped): `-v` then prints, per ray program
and ray mode, the rays, nodes fetched, leaves, triangle tests and what the blocker saved or could have, and every
build of a tree prints it in numbers (nodes, leaves by size, depth, SAH cost, build phases). Counts do not move with
the GPU's temperature; the second round's steps were chosen by them and then timed.

Measured and not kept: an 8-wide BVH, compressed (Ylitie, Karras & Laine 2017), twice. In the first round, without
the blocker: a third faster on the small box soup before the steps above, but 39 % slower on the city, 50 % on views,
and against the final loop 1.9x slower at 3 M triangles, 3.2x at 12 M. In the fourth round as a probe inside the
final tracer, blocker and step loop kept (tinybvh's 80-byte nodes over the same tree, leaves of three triangles; a
turn tests one triangle or unpacks one node and tests its 8 boxes without a branch): a ray takes 42-63 % fewer turns
on every hard case, and by the times below a wide node's turn costs as much as two to three of the two-wide ones.
So it gains where a ray's node count falls to a third and loses elsewhere:

| case | turns a ray (nodes + triangle tests) | CUDA time |
|---|---|---|
| the bridge / turned 45 degrees | 52.4 -> 30.2 / 43.2 -> 22.9 | -7 % / -14 % |
| bhs.usd, a June day (`S1`) | 24.2 -> 10.5 | -12.5 % |
| the closed room | 15.0 -> 5.5 | -10 % |
| views, 1 M / 10 M triangles | 26.3 -> 13.3 / 28.2 -> 13.9 | the same / -5 % |
| reflected light | 44.5 -> 24.9 | the same |
| the tessellated sphere | 23.0 -> 10.1 | +21 % |
| the city | 8.9 -> 4.7 | +35 % |
| byte mode | 1.32 -> 0.73 | +41 % |
| the box soups, 0.3 M / 3 M triangles | 0.94 -> 0.60 / 1.37 -> 1.22 | +49 % / +87 % |

The soups lose most: the blocker answers nearly all their rays whatever the tree is, and the walks left are short.
bhs.usd's scene takes 928 MB instead of 1266 and its host build 2.9 s longer (tinybvh's conversion runs on one core;
the host's peak 5.1 GB for 4.3), so a CLI run of that day takes 2 s more as a whole. The results are the two-wide
tree's (the bit and byte dumps of ten cases; 2 of the 47 goldens differ, both with sensors on a box's vertices). A
second tree format with its own kernels was to bring 15 % on two hard cases, and a rule known at build time for the
scenes that get it: not met, not built. Also not kept: an 8-wide BVH with float boxes (the city 26 % slower,
reflected light 2x); a 64-register cap, a higher
SAH triangle cost, an fma box test (each within 3 %); a thread's 32 rays in one loop, a lane starting its next ray
while the warp's others are still on theirs (the soup 4.5 % faster, the city 4.5 % slower; with the blocker no gain on
the soup); the blocker as a whole leaf (the city 6 % slower) or given up after two failures in a row (the soup kept 18
% of its 48 %). In the second round, by the counts first: tinybvh's spatial splits (nodes per ray: the soup +25 %, the
city +24 % with 3.5 times the triangle tests, closest hits in 12 M triangles +20 % with twice the triangle tests; the
sphere, views and the reflected light in 0.3 M triangles 3-14 % fewer; builds up to 2.4 times as long); leaves of
another size (SAH triangle cost 0.5: 0.6-6 % fewer nodes, 45-100 % more triangle tests; 2: no change but on the
sphere, 4 % more nodes for 26 % fewer triangle tests); a closest-hit ray skipping stacked nodes behind its hit
(0.3-3.6 % of its fetches); a second remembered blocker (the one before would have blocked 0-8 % of the walks after a
miss); box reciprocals and barycentrics computed only where used (2.6 % at most); the launch grid transposed, all
direction words of a sensor block before the next block (with 8 words to a thread: the soup 10 % faster, the sphere
4.6 % slower); launches aimed at 600 ms instead of 150 (no change). In the third round, on the bridge (47 nodes and
92 triangle tests a walk before it): a direction word's 32 suns through the tree as one fan, each box tested once
against the bounds of all of them and only leaves per ray (the suns of one hour on 32 days span 12 degrees: 356 leaf
boxes a ray instead of 6, 7 times slower); a word's rays sharing each node fetch behind a mask per ray (4.8 times fewer
fetches, 20-35 % slower); a sensor's rays started from a list of what hangs off the boxes that hold its origin, less
what lies behind its plane or off the word's directions (node visits a walk 47 -> 20 and no faster: a warp's 32
neighbouring sensors go down those boxes together, one cached fetch a step and no lane waiting; with a box copy per
entry and thread 31 % slower); a leaf's triangles loaded two or four at a time (91 / 121 registers; 6 % faster with
split triangles, else 5 % / 20 % slower). A node of twice the bytes cost 6-18 %: the time does not hang on the tree's
size in memory, nor on the count of instructions (the list above saved a third of them), but on how long a warp's
slowest lane keeps the others waiting. Yet a thread that starts its next ray the moment one ends (persistent threads:
a block's threads take a sensor's word pairs off a shared counter) gave the same bits 3.7 times slower, and 1.6 times
slower when the idle lanes only take new rays every 8 or 24 steps (the box soups 1-6 % slower): the lanes of a warp
are then on different directions, and what they shared going down the tree together is gone. A leaf's first triangle
tested in the turn that reaches the leaf: no change. Spatial splits while building, the binned builder and both
together: the bridge's rays visit 36-38 nodes and test 22-26 triangles each in every one of these trees, and take the
same time. In the fourth round, on the triangle turn: a closest-hit walk that carries the nearest triangle's index and
sets the hit's address and distance once at its end (a register less in the views kernel; views, reflected light and
the soups within 2 %); the scene's header in one load (every case within 2 %); all of the SM's cache as L1
(`cudaSharedmemCarveoutMaxL1`: no change in six rounds); on the bridge, by the counts, a larger share of split
references (tinybvh's presplit budget 0.6 / 1 / 2 / 4 instead of 0.3: 1.3 / 1.5 / 2.0 / 2.9 times the triangles'
count in references, triangle tests a ray 19.0 -> 18.1 / 17.6 / 16.4 / 16.8, nodes a ray 33.3 throughout; turned 45
degrees 13.3 -> 12.8 / 12.4 / 12.1 / 11.7), tinybvh's full-sweep SAH (5 % fewer nodes, 4 % fewer triangle tests; with
budget 1 5 % and 12 %, the build 3 to 4 times as long) and its other top-tree builders (no fewer of either): none reached
the 15 % fewer triangle tests set beforehand for a change of the tree. One thing did gain and is not shipped: the
thread scheduling of the GPUs before Volta, which a module built with `--generate-code=arch=compute_60,code=sm_75`
asks for. The views kernel's instructions are the same to the last one and so are all results; views take 5 % less
time and 11 % at 10 M triangles, every other case stays within about 1 % (the bridge, the city, byte mode, reflected
light). It hangs on a compile target from before Turing, and no other GPU was measured with it. Not tried: a launch
per direction word with the
blocker kept per sensor between launches (every word would start with a guess, with one word's directions in flight),
a GPU builder for the build time, the stack in shared memory.

**Counted, not built.** Two counts of the fourth round, from counter builds that are not in the tree. *A leaf's
bound.* A ray on the bridge enters 4.6 leaves and tests 19.0 triangles (turned 45 degrees: 3.5 and 13.3). 6 % of
those leaves hold more than 8 triangles and 41 % of the tests (a stay cable's long triangles all span it and stay one
leaf), and a ray hits a triangle in about 3 % of the leaves it enters. A box turned with the leaf (along its longest
edge, in the plane of its largest triangle) would turn the ray away before 89 % of the tests in leaves of 3 to 16
triangles and 67 % of those in larger ones (turned: 82-84 % and 77 %). A 14-, 18- or 26-plane bound of the leaf would
do so before 32 / 48 / 53 % of all tests (turned: 28 / 30 / 36 %), and the triangles' own boxes before 16 %, so
smaller leaves are no way out. One such box in front of every leaf of 3 triangles or more: 2.2 box tests a ray for
11.7 triangle tests fewer (turned: 1.4 for 7.7; bhs.usd's June day: 0.8 for 2.7 of its 4.8). Counted in turns of a
ray that is a fifth of the bridge's walk and a tenth of the building's (a warp takes as long as its slowest lane, so
the time may follow by more or by less); the closed shells and the city have no such leaves.
*A guess from the neighbour.* On bhs.usd's June day 48 % of the rays walk the tree. The triangle that blocked the
same direction's ray from the first sensor of the warp blocks 21 % of those (26 % with the first blocked lane's,
which no pass could know beforehand). In 14 % of a warp's steps no lane walks today; with the guess, and the first
sensor left to a pass of its own, in 24 %, and the turns of a step's longest lane fall by 10 % against the same 31
lanes without it, before that pass is paid for. On the bridge, the shells and the city the guess blocks 0.4-5 % of
the walks. A design was to follow from 30 % of the steps: not met.

**Launches.** Both backends share the sub-launch policy that keeps a launch well under the 2 s Windows TDR; `-v`
prints the longest one (`info: longest launch N ms`). Two limits came with the CUDA backend, whose rays cost more: a
byte-mode launch starts at 2^11 threads there (2^13 on OptiX), and the reflected-light pass, on both backends, first
launches one sample of 2^14 sensors and then sizes its launches in sensors (down to 2^13, up to the whole chunk, the
usual case) before it adds samples. The worst cases on a GPU started at 82 C (87-90 C and a clock of 960-1850 MHz
while they ran), longest launch on OptiX / CUDA: every `--bench` box porous at tau 1 (10,000 sensors, 0.3 M triangles)
44 / 422 ms; `--bench 100000 12000000 --bounces 1 --bounce-samples 64` 228 / 296 ms; the same with 1 M sensors 209 /
623 ms; `views --bench` 43 / 50 ms. A launch lasts as the GPU's clock lets it: where the driver pins a hot laptop's at
300 MHz in mid-run, the launches in flight take 10-20 times what they were sized for on CUDA, 3-6 times on OptiX (the
two 12 M cases above then: 1.7 and 2.9 s on CUDA, 0.45 and 0.62 s on OptiX; the first round's tracer in that state 1.3
s), which no launch size chosen beforehand prevents.

The second round's orders changed two launch lengths. With the reflected light's sample order and one cell for all
sensors, a launch took as long as its step's direction made it: sized by step 0 (along the normals, the cheapest), the
launches after it ran 4.4 times as long as they were sized for (425 ms); each warp's own offset puts every direction
into every launch, and the longest is 105 ms again. And the suns by time of day give a byte-mode thread 32 suns of one
height. Where every ray costs so much that launches stay at their smallest (the porous boxes above), a launch then
lasts as long as its lowest suns' threads while most of the GPU waits: 422 ms where the first round's tracer took 203,
and the whole case 220 s for 105 s (OptiX 3.8 s). Byte mode with rays that end (one porous slot of the 16) takes 65 %
less time by the same order (0.3 M triangles; with the whole round 63-67 %, the table above). Not done: launching the
words of like suns together, for more sensors at a time.

**A model with its sensors on it.** A cable-stayed bridge (194,938 triangles, its 128,908 faces the sensors, 408 m
long; two months of hourly suns and the sky, 138 M rays of which 64 M leave the sensors' hemispheres) is the opposite
of the bench: no large occluder, so the blocker answers a quarter of the rays, and the others walk a tree whose boxes
overlap all along the deck. Its stay cables (60 mm thick, up to 86 m long, 32 triangles each) and deck strips are
0.2 % of the triangles and half of all box area. Trace time on the RTX 2060 at 78-84 C, back to back:

| | trace | CUDA time / OptiX time |
|---|---|---|
| OptiX | 0.12-0.13 s | |
| CUDA, the second round's tracer | 1.07-1.15 s | 8.4 |
| the step loop | 0.75-0.76 s | 5.9 |
| the step loop and split triangles | 0.52 s | 4.1 |

Per walk the second round's tracer fetched 47 nodes and tested 92 triangles; 27 of the nodes hold the ray's own origin
(a sensor on the model lies 29 levels deep), the same ones for a warp's 32 neighbours. What is left after the split,
20 nodes off that way and 25 triangles a walk, each ray on its own, is what OptiX's hardware does 4 times as fast:
59 % of the rays that leave a sensor's hemisphere end in the sky, and such a ray has to pass every box on its way.
The fourth round's triangle test takes another 4 % off (7 % turned); what a box turned with each leaf could take off
is counted above.

**A building model.** bhs.usd (interiors, 17.2 M triangles, its faces the sensors in the mesh's order; `big.py`) is
the hardest scene here for the CUDA backend, and the second round moved only its suns. Trace time OptiX / CUDA, with
each run's mean clock, since runs of that length seldom meet the same one; the first round's tracer ran back to back
with the final one where its clock is like it:

| case | OptiX | CUDA | CUDA time / OptiX time | CUDA, first round |
|---|---|---|---|---|
| a June day (`S1`: 5.4 G rays, 20 suns and the sky) | 2.2 s at 1120 MHz, 3.5 s at 840 MHz | 11.2 s at 1110 MHz, 15.8 s at 870 MHz | 4.5-5 | 10.9 s at 1040 MHz |
| the same on the vertices (`V1`) | 3.4 s at 850 MHz | 9.7 s at 1090 MHz, 12.1 s at 920 MHz | 3.6 | 9.4 s at 1080 MHz |
| a year (`A6`, 81 G rays) | 145 s at 420 MHz (November's build) | 278 s at 475 MHz | 1.9 | 582 s at 460 MHz |
| a June day and one bounce at 256 paths (`B1`): the day + the reflected light | 3.1 + 16.9 s at 1070 MHz | 40.5 + 369 s at 440 MHz | no like clocks | 163 + 1367 s at 320 MHz |

A day's rays are nearly all sky rays from interior faces, each ending on a small triangle close by: the closed shells'
case with a deeper tree, and the suns' order does nothing for them (no change within the runs' spread). Nor does the
third round: the step loop traced the June day in 14.4 s at 1020 MHz and 15.3 s at 890 MHz, the second round's tracer
back to back in 14.7 s at 920 MHz and 15.0 s at 900 MHz, OptiX in 3.5 s at 890 MHz. The fourth round's triangle test
did: 14.8 -> 12.1 s back to back (OptiX 3.0-3.1 s beside it, 3.9 times). A year is
94 % sun rays and took half the first round's time. The reflected light ran with the GPU at 92 C and the clock held
down for all of its six minutes (OptiX's 20 s ended before the driver stepped in), so its ratio is not one of the
tracers, and neither is its gain on the first round's run, which was held down further.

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

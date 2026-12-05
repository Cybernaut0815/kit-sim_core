// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// Composition: direction table, per-quantity weights (physical and ladybug modes), chunked GPU loop, series, dumps.
#include "internal.h"

#include <algorithm>
#include <cfloat>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <exception>
#include <memory>
#include <mutex>
#include <new>
#include <numeric>
#include <sys/stat.h>

namespace daylight {
namespace {

using File = std::unique_ptr<std::FILE, decltype(&std::fclose)>;
using Clk = std::chrono::steady_clock;
double ms(Clk::time_point t0) { return std::chrono::duration<double, std::milli>(Clk::now() - t0).count(); }

constexpr double kPi = 3.14159265358979323846;
constexpr double kDeg = kPi / 180.0;
constexpr double kRf = 0.265074126, kGf = 0.670114631, kBf = 0.064811243;   // Radiance color.h CIE_rf/gf/bf
constexpr double kWhtEfficacy = 179.0;                                        // lm/W, Radiance WHTEFFICACY
constexpr double kNight = 1e-4;                                               // gendaymtx: dir+dif <= 1e-4

inline double bright(const float* rgb) { return kRf * rgb[0] + kGf * rgb[1] + kBf * rgb[2]; }
inline float3 neg(float3 v) { return float3{-v.x, -v.y, -v.z}; }

// Process-lifetime GPU state. Created on first use and never destroyed: CUDA / OptiX teardown from a static
// destructor runs after the runtime has unloaded and can crash at exit, and the OS reclaims the device anyway.
// gpu_build / upload / grow free or reuse their previous buffers, so one Gpu serves every run of the process.
// A Scene's `key` is the Options::sceneKey (+ the transmitting slots, or that the bounce pass needs a hit record per
// slot, + the --no-occlude meshes) whose occluder triangles / GAS are resident (empty = none).
// Not thread-safe: run() is one-at-a-time, as the CLI and the server (one GPU, a mutex) use it.
// `cur` is the scene installed in the Gpu; `parked` holds up to Options::residentScenes - 1 other scenes' GAS in VRAM,
// most recent first, so users who alternate between scenes do not rebuild each other's.
struct Resident {
  Gpu* gpu = nullptr;
  Scene cur;
  std::vector<Scene> parked;
};
Resident& resident() { static Resident r; return r; }
std::mutex backendMu;   // gpu_backend_name: read from any thread
std::string backendName;

// ponytail: a guess at what the driver and OptiX allocate beside our own buffers during a build or a run; measure it if
// builds that "fit" still fail
constexpr size_t kVramMargin = size_t(128) << 20;
std::string gib(size_t bytes) { char s[32]; std::snprintf(s, sizeof s, "%.2f GB", bytes / 1073741824.0); return s; }

}  // namespace

// NumPy .npy v1.0 header (little-endian, C order). descr "<f4", "<f8" or "<u4". Data rows follow.
bool npy_write_header(std::FILE* f, size_t rows, size_t cols, const char* descr) {
  char dict[256];
  int n = std::snprintf(dict, sizeof dict, "{'descr': '%s', 'fortran_order': False, 'shape': (%zu, %zu), }", descr, rows, cols);
  if (n <= 0) return false;
  size_t total = 10 + static_cast<size_t>(n) + 1;                  // magic(6) + version(2) + len(2) + dict + '\n'
  size_t pad = (64 - total % 64) % 64;
  uint16_t hlen = static_cast<uint16_t>(static_cast<size_t>(n) + pad + 1);
  if (std::fwrite("\x93NUMPY\x01\x00", 1, 8, f) != 8) return false;
  if (std::fwrite(&hlen, 2, 1, f) != 1) return false;
  if (std::fwrite(dict, 1, static_cast<size_t>(n), f) != static_cast<size_t>(n)) return false;
  for (size_t i = 0; i < pad; ++i) std::fputc(' ', f);
  std::fputc('\n', f);
  return true;
}

std::string gpu_backend_name() {
  std::lock_guard<std::mutex> lock(backendMu);
  return backendName;
}

bool scene_acquire(const std::vector<SimulationMeshView>& meshes, const std::function<bool(size_t)>& blocks, const std::vector<Slot>& slots,
                   bool slotted, const std::string& key, int residentScenes, const std::atomic<bool>* cancel, Gpu** gpu, Scene& s,
                   Result& out, const char*& stage, std::string& err) {
  Resident& R = resident();
  const bool installed = !key.empty() && R.gpu && key == R.cur.key;   // same meshes + selfOcclude as the scene in the Gpu
  const auto parkedAt = [&] { return std::find_if(R.parked.begin(), R.parked.end(), [&](const Scene& p) { return p.key == key; }); };
  const bool reuse = installed || (!key.empty() && R.gpu && parkedAt() != R.parked.end());
  out.sceneReused = reuse;
  s = Scene{};
  if (reuse) { s = installed ? R.cur : *parkedAt(); s.gas = GasSlot{}; }
  if (!gpu) return true;   // a run without rays: no GPU, nothing to install
  if (cancel && cancel->load()) { err = "cancelled"; return false; }
  if (!R.gpu) {
    R.gpu = gpu_init(err);
    std::lock_guard<std::mutex> lock(backendMu);
    backendName = R.gpu ? gpu_backend(*R.gpu) : "error: " + err;
    if (!R.gpu) return false;
  }
  Gpu* g = *gpu = R.gpu;
  if (installed) return true;
  // park the installed keyed scene when more than one may stay resident (the insert first: if it throws, the installed
  // scene stays whole); else its GAS goes now, before a build measures its room (attach / build would replace it anyway)
  if (!R.cur.key.empty() && residentScenes > 1) { R.parked.insert(R.parked.begin(), R.cur); R.parked.front().gas = gpu_detach(*g); }
  else { GasSlot old = gpu_detach(*g); gpu_free(old); }
  R.cur = Scene{};   // a failed build leaves nothing installed
  if (auto it = parkedAt(); reuse && it != R.parked.end()) {
    Scene p = *it;
    R.parked.erase(it);
    gpu_attach(*g, p.gas);
    p.gas = GasSlot{};
    R.cur = p;
    return true;
  }
  stage = "triangulating the scene";
  const auto tPrep = Clk::now();
  bbox_centre(meshes, s.c);
  // Each blocking mesh gets its own ranges (exact sizes up front: growing would hold the old and the new array at
  // once): its points at vBase[k], at most tri_cap triangles at tBase[k], its slots from sBase[k].
  std::vector<size_t> vBase(meshes.size() + 1, 0), tBase(meshes.size() + 1, 0), sBase(meshes.size() + 1, 0);
  for (size_t k = 0; k < meshes.size(); ++k) {
    vBase[k + 1] = vBase[k] + (blocks(k) ? meshes[k].mesh->numPoints() : 0);
    tBase[k + 1] = tBase[k] + (blocks(k) ? tri_cap(*meshes[k].mesh) : 0);
    sBase[k + 1] = sBase[k] + slot_count(*meshes[k].mesh);
  }
  const size_t nPts = vBase.back(), nTri = tBase.back();
  // the build's peak must fit: the per-run buffers go, then parked scenes (oldest first) until OptiX's estimate does;
  // a scene too big for the free GPU memory fails here, at once and with its numbers, not in a cudaMalloc later
  stage = "making room on the GPU";
  gpu_trim(*g, true);
  const size_t need = gpu_build_bytes(*g, nPts, nTri, slotted, bvh_splits(slots), err) + kVramMargin;
  if (need < kVramMargin) return false;   // SIZE_MAX + margin wrapped: OptiX could not estimate (err says why)
  while (!R.parked.empty() && gpu_free_bytes() < need) { gpu_free(R.parked.back().gas); R.parked.pop_back(); }
  if (const size_t free = gpu_free_bytes(); free < need) {
    err = "out of memory: building the scene (" + std::to_string(nTri) + " triangles) needs " + gib(need) + " of GPU memory, " + gib(free) +
          " free (close other programs that use the GPU, or run fewer meshes)";
    return false;
  }
  stage = "triangulating the scene";
  Tris tris;
  tris.v.resize(nPts);
  tris.i.resize(nTri);
  if (slotted) tris.slot.resize(nTri);   // only per-slot records read a triangle's slot
  std::vector<size_t> made(meshes.size(), 0);
  std::vector<int> skip(meshes.size(), 0);
  // ponytail: one mesh per task, so a single giant mesh runs on one core; split its faces into blocks if
  // one-mesh models matter
  par_for(meshes.size(), [&](size_t k) {
    if (!blocks(k)) return;
    const SimulationMesh& m = *meshes[k].mesh;
    made[k] = triangulate_into(m, s.c, tris.v.data() + vBase[k], tris.i.data() + tBase[k], slotted ? tris.slot.data() + tBase[k] : nullptr,
                               static_cast<unsigned>(vBase[k]), static_cast<uint32_t>(sBase[k]), skip[k]);
  });
  size_t at = 0;   // close the gaps faces left that drew fewer than n - 2 triangles (none in all-triangle meshes)
  for (size_t k = 0; k < meshes.size(); ++k) {
    if (at != tBase[k] && made[k]) {
      std::memmove(tris.i.data() + at, tris.i.data() + tBase[k], made[k] * sizeof(uint3));
      if (slotted) std::memmove(tris.slot.data() + at, tris.slot.data() + tBase[k], made[k] * sizeof(uint32_t));
    }
    if (blocks(k)) s.order.push_back({meshes[k].name, at, made[k], meshes[k].mesh});
    at += made[k];
    s.skipped += skip[k];
  }
  tris.i.resize(at);
  if (slotted) tris.slot.resize(at);
  out.stats.prepMs += ms(tPrep);
  stage = "building the scene";
  const auto tBuild = Clk::now();
  if (!gpu_build(*g, tris, slots, err, slotted)) return false;
  out.stats.buildMs += ms(tBuild);
  s.nTris = tris.i.size();
  s.key = key;
  R.cur = s;
  return true;   // the triangles go here, before the sensors are made
}

bool run_admission(Gpu& g, size_t nSens, size_t perSensor, size_t chunkSensor, size_t fixedBytes, int residentScenes, size_t& chunkBytes,
                   std::string& err) {
  Resident& R = resident();
  gpu_trim(g, true);
  const auto runNeed = [&] {
    const size_t nc = std::min(nSens, std::max<size_t>(1, chunkBytes / perSensor));
    return nSens * 2 * sizeof(float3) + nc * chunkSensor + fixedBytes + kVramMargin;
  };
  while (!R.parked.empty() && (R.parked.size() + 1 > size_t(std::max(1, residentScenes)) || gpu_free_bytes() < runNeed())) {
    gpu_free(R.parked.back().gas);
    R.parked.pop_back();
  }
  while (gpu_free_bytes() < runNeed() && chunkBytes > (size_t(32) << 20)) chunkBytes /= 2;
  if (const size_t free = gpu_free_bytes(); free < runNeed()) {
    err = "out of memory: the run's " + std::to_string(nSens) + " sensors need " + gib(runNeed()) + " of GPU memory beside the scene, " +
          gib(free) + " free (close other programs that use the GPU, or use fewer receivers)";
    return false;
  }
  return true;
}

std::string open_key(const std::vector<char>& open, bool selfOcclude) {
  std::string s;
  for (size_t k = 0; selfOcclude && k < open.size(); ++k) if (open[k]) s += (s.empty() ? "\nopen " : ",") + std::to_string(k);
  return s;
}

void scene_forget(const std::string& key) {
  Resident& R = resident();
  if (R.cur.key == key) R.cur.key.clear();
  for (auto it = R.parked.begin(); it != R.parked.end();)
    if (it->key == key) { gpu_free(it->gas); it = R.parked.erase(it); } else ++it;
}

bool sensors_of(const std::vector<SimulationMeshView>& meshes, const RunOptions& opt, bool ladybug, const double c[3], size_t nSens, Sensors& s,
                Result& out, std::string& warn, std::string& err) {
  const size_t nS = opt.sides == Sides::Both ? 2 : 1;
  s.p.resize(nSens);
  s.n.resize(nSens);
  std::vector<size_t> sAt(meshes.size() + 1, 0), elems(meshes.size(), 0);   // each sensor mesh's entries start at sAt[k]
  for (size_t k = 0; k < meshes.size(); ++k)
    sAt[k + 1] = sAt[k] + (meshes[k].sensor ? (opt.onVertices ? meshes[k].mesh->numPoints() : meshes[k].mesh->numFaces()) * nS : 0);
  std::vector<std::string> warns(meshes.size());
  par_for(meshes.size(), [&](size_t k) {
    if (meshes[k].sensor) elems[k] = make_sensors_into(*meshes[k].mesh, opt, ladybug, c, s.p.data() + sAt[k], s.n.data() + sAt[k], warns[k]);
  });
  out.ranges.clear();
  for (size_t k = 0; k < meshes.size(); ++k) {
    if (!meshes[k].sensor) continue;
    if (warns[k].rfind("error:", 0) == 0) { err = warns[k]; return false; }
    if (!warns[k].empty()) warn += (warn.empty() ? "" : "; ") + warns[k];
    out.ranges.emplace_back(meshes[k].name, elems[k]);
  }
  if (sAt.back() != nSens) { err = "internal: " + std::to_string(sAt.back()) + " sensors made for " + std::to_string(nSens); return false; }
  return true;
}

// The run itself; `stage` names what it is doing, for the out-of-memory message of run() below.
static bool run_daylight(const std::vector<SimulationMeshView>& meshes, const Weather* w, const Options& opt, Result& out, std::string& err, const char*& stage) {
  const auto cancelled = [&] { if (opt.cancel && opt.cancel->load()) { err = "cancelled"; return true; } return false; };
  out.stats = RunStats{};
  // ---- validation --------------------------------------------------------------------------------------------
  if (!optics_ok(opt, err)) return false;
  const bool ladybug = opt.mode == Mode::Ladybug;
  bool needWeather = false, wantVis = false, wantRad = false;
  for (Quantity q : opt.quantities)
    if (q != Quantity::SunHours) { needWeather = true; if (q == Quantity::Illuminance) wantVis = true; else wantRad = true; }
  if (needWeather && !w) { err = "weather (--epw) required for radiation/irradiance/illuminance"; return false; }
  if (ladybug && wantVis) { err = "illuminance is not available in ladybug mode (RadiationStudy is radiometric)"; return false; }
  if (ladybug && opt.mf != 1 && opt.mf != 2) { err = "ladybug mode supports --sky-density 1 or 2 only"; return false; }
  if (!opt.dumpSky.empty() && !(ladybug && needWeather)) { err = "--dump-sky is ladybug-mode only (with weather)"; return false; }
  if (opt.mf != 1 && opt.mf != 2 && opt.mf != 4) { err = "--sky-density must be 1, 2 or 4"; return false; }
  const int K = ladybug ? 1 : std::max(1, opt.patchSamples);
  {
    int m = static_cast<int>(std::lround(std::sqrt(static_cast<double>(K))));
    if (m * m != K) { err = "--patch-samples must be a square number (1, 4, 9, 16, ...)"; return false; }
  }
  // Reflected light (--bounces) goes into radiation, diffuse, irradiance, illuminance and the series, not direct / sun hours.
  const bool series = !opt.seriesPath.empty();
  bool wantDc = series && needWeather;
  for (Quantity q : opt.quantities) wantDc = wantDc || (q != Quantity::Direct && q != Quantity::SunHours);
  const bool reflect = opt.bounces > 0 && wantDc;
  // One clock per run: the weather's. --tz is the clock of the user's timestamps; with weather they are moved into the
  // weather's clock (shift), so its rows stay paired with the sun of their own hour whatever --tz says.
  double lat = w ? w->lat : opt.lat, lon = w ? w->lon : opt.lon, tz = w ? w->tz : opt.tz;
  if (!std::isnan(opt.lat)) lat = opt.lat;
  if (!std::isnan(opt.lon)) lon = opt.lon;
  // A file read at another longitude (an upload, a distant station) keeps its rows on its own solar day: its clock moves
  // with the longitude, so each row meets the site's sun at the same solar time. At the file's own place: its zone.
  if (w) tz = w->tz + (lon - w->lon) / 15;
  const double shift = w && !std::isnan(opt.tz) ? opt.tz - tz : 0;
  if (std::isnan(lat) || std::isnan(lon) || std::isnan(tz)) { err = "location unknown: give --epw or --lat --lon --tz"; return false; }
  const bool leap = w ? w->leap : false;
  if (opt.verbose && w && w->shiftH != 0) std::fprintf(stderr, "info: PVGIS weather: irradiance moved %.2f h later to meet its sun\n", w->shiftH);

  // ---- steps ---------------------------------------------------------------------------------------------------
  std::vector<Step> steps;
  if (!make_steps(opt, w, steps, err, shift)) return false;
  if (steps.empty()) { err = "no timesteps selected"; return false; }
  const size_t T = steps.size();
  double durationHours = 0;
  for (const Step& s : steps) durationHours += s.dt;
  out.durationHours = durationHours;

  // ---- geometry ------------------------------------------------------------------------------------------------
  // Optics per global slot. --transmission off: every slot opaque (bits, no any-hit); --fresnel off: glass passes tau
  // and never mirrors, with or without transmission (the glass flag is dropped).
  // Only a slot with faces in the GAS transmits (not a sensor mesh's under --no-self-occlude or --no-occlude, nor an id
  // no face uses), and only those slots' rho and glass matter to the bounce pass (glass mirrors with --transmission off too).
  std::vector<Slot> slots;
  std::vector<char> open;   // per mesh: --no-occlude names it
  if (!resolve_optics(meshes, opt.optics, slots, err) || !resolve_no_occlude(meshes, opt.noOcclude, open, err)) return false;
  const auto blocks = [&](size_t k) { return !meshes[k].sensor || (opt.selfOcclude && !open[k]); };   // mesh k goes into the GAS
  std::vector<char> inGas(opt.transmission || reflect ? slots.size() : 0, 0);
  for (size_t k = 0, b = 0; !inGas.empty() && k < meshes.size(); b += slot_count(*meshes[k++].mesh)) {
    const SimulationMesh& m = *meshes[k].mesh;
    if (!blocks(k)) continue;
    if (m.slot.empty()) inGas[b] = !m.counts.empty();
    else for (uint16_t s : m.slot) inGas[b + s] = 1;
  }
  std::string lit;   // the transmitting slots: built into the GAS (geometry flags, thin solids), so part of its identity
  size_t first = SIZE_MAX;   // reflect: the first slot in the GAS
  bool differs = false;      // ... and another's rho or glass differs: the bounce pass needs a hit record per slot
  for (size_t s = 0; s < slots.size(); ++s) {
    if (!opt.transmission || !inGas[s]) slots[s].tau = 0;
    if (!opt.fresnel) slots[s].flags &= ~kSlotGlass;
    if (slots[s].tau > 0) lit += (lit.empty() ? "" : ",") + std::to_string(s);
    if (!reflect || !inGas[s]) continue;
    if (first == SIZE_MAX) first = s;
    const Slot &a = slots[s], &b = slots[first];
    differs = differs || a.rho != b.rho || a.flags != b.flags || ((a.flags & kSlotGlass) && a.tn != b.tn);
  }
  // ponytail: slots of differing optics give a bounce run the per-triangle layout (~20 % more GAS memory, a few % slower
  // visibility) under a key of its own, so toggling --bounces on a resident scene rebuilds it or parks a second copy;
  // read a hit's slot through its primitive index (Tris::slot on the device) instead if that matters
  const bool translucent = !lit.empty(), slotted = translucent || differs;   // per-triangle SBT offsets (gpu_build)
  // The --no-occlude meshes are left out of the GAS, so part of its identity (an opaque scene's key is views' too)
  const std::string key = opt.sceneKey.empty() ? "" : opt.sceneKey + (translucent ? "\ntransmitting " + lit : slotted ? "\nslot records" : "") +
                                                   open_key(open, opt.selfOcclude);
  // The sensor elements follow from the counts (one per face, or per point), so the result's size is known before any
  // geometry is built; the occluder triangles and the sensors are made later, one after the other (see the GPU block).
  const int nS = opt.sides == Sides::Both ? 2 : 1;
  size_t nElem = 0;
  for (const SimulationMeshView& v : meshes) if (v.sensor) nElem += opt.onVertices ? v.mesh->numPoints() : v.mesh->numFaces();
  const size_t nSens = nElem * static_cast<size_t>(nS);
  if (nSens == 0) { err = "no sensor elements (no sensor meshes, or all faces degenerate)"; return false; }
  if (ladybug)   // RadiationStudy's rule (make_sensors says the same), checked before the scene is built
    for (const SimulationMeshView& v : meshes)
      for (size_t f = 0; v.sensor && f < v.mesh->counts.size(); ++f)
        if (v.mesh->counts[f] > 4) { err = "error: ladybug mode supports tri/quad faces only (mesh " + v.name + ", face " + std::to_string(f) + ")"; return false; }

  // ---- sun positions per step (NOAA, ladybug semantics) ----------------------------------------------------------
  const auto tSky = Clk::now();
  std::vector<Sun> suns(T);
  for (size_t t = 0; t < T; ++t) {
    suns[t] = sun_noaa(lat, lon, tz, steps[t].month, steps[t].day, steps[t].hour, leap);
    suns[t].vec = rotate_z(suns[t].vec, opt.north);
  }

  // ---- direction table: [sky P*K | ground P*K (= -sky) | sun] ------------------------------------------------------
  if (cancelled()) return false;
  Patches pa = make_patches(opt.mf);
  const int P = pa.P;
  std::vector<float3> D;
  std::vector<int> rowOf;                        // patch index per sky direction
  size_t nSky = 0;
  if (needWeather) {
    for (int p = 0; p < P; ++p)
      for (int k = 0; k < K; ++k) {
        float3 v = ladybug ? pa.lb[static_cast<size_t>(p)] : patch_sample(pa, p, k, K);
        D.push_back(rotate_z(v, opt.north));
        rowOf.push_back(p);
      }
    nSky = D.size();
    for (size_t d = 0; d < nSky; ++d) D.push_back(neg(D[d]));
  }
  const size_t sun0 = D.size();
  std::vector<int> sunStep;                      // step index per sun direction
  for (size_t t = 0; t < T; ++t)
    if (suns[t].up) { D.push_back(suns[t].vec); sunStep.push_back(static_cast<int>(t)); }
  size_t nSun = sunStep.size();   // the suns up; fewer once those without weight are dropped (below)
  size_t nDir = D.size();
  out.nSky = nSky; out.nSun = nSun;

  // ---- sky model per step ----------------------------------------------------------------------------------------
  // Series columns: non-night steps. S is radiometric (W/m2/sr) unless the first quantity is illuminance (then lux/sr).
  const bool seriesVis = series && opt.quantities[0] == Quantity::Illuminance;
  std::vector<int> colOf(T, -1);
  int Tup = 0;
  for (size_t t = 0; t < T; ++t)
    if (steps[t].dni + steps[t].dhi > kNight) colOf[t] = Tup++;
  const size_t Pz = static_cast<size_t>(P);
  std::vector<float> S;                          // [P x Tup]
  std::vector<float> gSeries;                    // [Tup]
  std::vector<float> Sdc;                        // reflect: [(P+1) x Tup] bin radiance, bin 0 ground, 1 + p sky + the sun binned
  if (series) { S.assign(Pz * static_cast<size_t>(Tup), 0.f); gSeries.assign(static_cast<size_t>(Tup), 0.f); }
  if (series && reflect) Sdc.assign((Pz + 1) * static_cast<size_t>(Tup), 0.f);
  // per-direction cumulative weights (double): sky radiometric/visible, ground scalar, sun per direction
  std::vector<double> skyRad(Pz, 0.0), skyVis(Pz, 0.0), skyDirLB(Pz, 0.0), skyDifLB(Pz, 0.0);
  double gndRad = 0, gndVis = 0, gndLB = 0;
  const double grefl = opt.virtualGround ? opt.ground : 0;   // --virtual-ground off: no ground light, the bytes of --ground 0
  std::vector<double> sunRad(nSun, 0.0), sunVis(nSun, 0.0);
  std::vector<double> sunBinRad(reflect ? Pz : 0, 0.0), sunBinVis(reflect ? Pz : 0, 0.0);   // the sun binned as gendaymtx -d
  std::vector<float> buf(3 * (Pz + 1)), buf2(3 * (Pz + 1)), buf3(reflect ? 3 * (Pz + 1) : 0);
  // ladybug emulation state (gendaymtx -A float accumulation over all rows, wea-rounded location/irradiance)
  std::vector<float> accDir(Pz, 0.f), accDif(3 * Pz, 0.f);
  std::vector<float> lbDif3g;                    // for --dump-sky: averaged RGB (ground row first), dif then dir
  // ladybug writes the .wea with the file's own (integer-meridian) zone, as before the longitude-moved clock above
  const double latW = round_fmt(lat, "%.2f"), lonWestW = round_fmt(-lon, "%.2f"), meridW = static_cast<double>(static_cast<int>(-(w ? w->tz : tz) * 15.0));
  std::vector<float> lbGroundDif(3, 0.f), lbGroundDir(3, 0.f);   // float accumulators of the ground row (gendaymtx row 0)
  double droppedDni = 0;
  std::vector<size_t> sunIdxOfStep(T, SIZE_MAX);
  for (size_t j = 0; j < nSun; ++j) sunIdxOfStep[static_cast<size_t>(sunStep[j])] = j;

  if (needWeather) {
    for (size_t t = 0; t < T; ++t) {
      const Step& s = steps[t];
      const double dt = s.dt;
      const int col = series ? colOf[t] : -1;   // series columns only when a series file is written
      if (ladybug) {
        // gendaymtx reads the ladybug-written .wea: lat/lon %.2f (lon west-positive), time_zone (int)(-tz*15), DNI/DHI %d.
        double altS, aziS;
        sun_radiance(latW, lonWestW, meridW, s.jd, s.hour, altS, aziS);
        const double dniW = static_cast<double>(static_cast<int>(s.dni)), dhiW = static_cast<double>(static_cast<int>(s.dhi));
        gendaymtx_step(pa, s.jd, altS, aziS, dniW, dhiW, grefl, true, false, false, buf.data());    // -d
        gendaymtx_step(pa, s.jd, altS, aziS, dniW, dhiW, grefl, false, true, false, buf2.data());   // -s
        for (int ch = 0; ch < 3; ++ch) { lbGroundDir[static_cast<size_t>(ch)] += buf[static_cast<size_t>(ch)]; lbGroundDif[static_cast<size_t>(ch)] += buf2[static_cast<size_t>(ch)]; }
        double meanPatch = 0;
        for (size_t p = 0; p < Pz; ++p) {
          const float* dr = &buf[3 * (p + 1)];
          const float* df = &buf2[3 * (p + 1)];
          accDir[p] += dr[0];
          for (int ch = 0; ch < 3; ++ch) accDif[3 * p + static_cast<size_t>(ch)] += df[ch];
          if (col >= 0) {
            const double Lp = bright(df) + dr[0];
            S[p * static_cast<size_t>(Tup) + static_cast<size_t>(col)] = static_cast<float>(Lp);
            meanPatch += Lp * pa.omega[p];
          }
        }
        if (col >= 0) gSeries[static_cast<size_t>(col)] = static_cast<float>(grefl * meanPatch / static_cast<double>(P));
        continue;
      }
      // physical: Perez sky at the NOAA sun; sun kept exact (not binned)
      const double alt = suns[t].alt * kDeg, azi = suns[t].azi * kDeg;
      if (wantRad || (series && !seriesVis)) {
        gendaymtx_step(pa, s.jd, alt, azi, s.dni, s.dhi, grefl, false, true, false, buf.data());
        const double g = bright(buf.data());                        // ground radiance W/m2/sr (incl. direct on ground)
        gndRad += g * dt / 1000.0;
        for (size_t p = 0; p < Pz; ++p) {
          const double Lp = bright(&buf[3 * (p + 1)]);
          skyRad[p] += Lp * dt / 1000.0;
          if (col >= 0 && !seriesVis) S[p * static_cast<size_t>(Tup) + static_cast<size_t>(col)] = static_cast<float>(Lp);
        }
        if (col >= 0 && !seriesVis) gSeries[static_cast<size_t>(col)] = static_cast<float>(g);
        if (reflect) {   // reflected light sees the sun as gendaymtx bins it (AddDirect), like rcontrib daylight coefficients
          gendaymtx_step(pa, s.jd, alt, azi, s.dni, s.dhi, grefl, true, false, false, buf3.data());
          for (size_t p = 0; p < Pz; ++p) {
            const double Ls = bright(&buf3[3 * (p + 1)]);
            sunBinRad[p] += Ls * dt / 1000.0;
            if (col >= 0 && !seriesVis) Sdc[(p + 1) * static_cast<size_t>(Tup) + static_cast<size_t>(col)] = S[p * static_cast<size_t>(Tup) + static_cast<size_t>(col)] + static_cast<float>(Ls);
          }
          if (col >= 0 && !seriesVis) Sdc[static_cast<size_t>(col)] = static_cast<float>(g);
        }
      }
      if (wantVis || seriesVis) {
        gendaymtx_step(pa, s.jd, alt, azi, s.dni, s.dhi, grefl, false, true, true, buf.data());
        const double g = kWhtEfficacy * bright(buf.data());        // ground luminance-equivalent lux/sr
        gndVis += g * dt;
        for (size_t p = 0; p < Pz; ++p) {
          const double Lp = kWhtEfficacy * bright(&buf[3 * (p + 1)]);
          skyVis[p] += Lp * dt;
          if (col >= 0 && seriesVis) S[p * static_cast<size_t>(Tup) + static_cast<size_t>(col)] = static_cast<float>(Lp);
        }
        if (col >= 0 && seriesVis) gSeries[static_cast<size_t>(col)] = static_cast<float>(g);
        // direct illuminance: AddDirect conserves energy, sum_p out*omega = dir_illum/179
        gendaymtx_step(pa, s.jd, alt, azi, s.dni, s.dhi, grefl, true, false, true, buf2.data());
        double dirIll = 0;
        for (size_t p = 0; p < Pz; ++p) dirIll += buf2[3 * (p + 1) + 1] * pa.omega[p];
        if (sunIdxOfStep[t] != SIZE_MAX) sunVis[sunIdxOfStep[t]] = kWhtEfficacy * dirIll * dt;
        for (size_t p = 0; reflect && p < Pz; ++p) {
          const double Ls = kWhtEfficacy * bright(&buf2[3 * (p + 1)]);
          sunBinVis[p] += Ls * dt;
          if (col >= 0 && seriesVis) Sdc[(p + 1) * static_cast<size_t>(Tup) + static_cast<size_t>(col)] = S[p * static_cast<size_t>(Tup) + static_cast<size_t>(col)] + static_cast<float>(Ls);
        }
        if (reflect && col >= 0 && seriesVis) Sdc[static_cast<size_t>(col)] = static_cast<float>(g);
      }
      if (sunIdxOfStep[t] != SIZE_MAX) sunRad[sunIdxOfStep[t]] = s.dni * dt / 1000.0;
      else if (s.dni > 0) droppedDni += s.dni * dt;
    }
    if (ladybug) {
      // gendaymtx -A: float average over ALL rows, ASCII %.3g, ladybug: broadband * omega * hours / 1000 (kWh/m2)
      const float inv = static_cast<float>(1.0 / static_cast<double>(T));
      lbDif3g.assign(3 * (Pz + 1) * 2, 0.f);
      for (int ch = 0; ch < 3; ++ch) {
        lbDif3g[static_cast<size_t>(ch)] = static_cast<float>(round_fmt(T > 1 ? lbGroundDif[static_cast<size_t>(ch)] * inv : lbGroundDif[static_cast<size_t>(ch)], "%.3g"));
        lbDif3g[3 * (Pz + 1) + static_cast<size_t>(ch)] = static_cast<float>(round_fmt(T > 1 ? lbGroundDir[static_cast<size_t>(ch)] * inv : lbGroundDir[static_cast<size_t>(ch)], "%.3g"));
      }
      for (size_t p = 0; p < Pz; ++p) {
        float avgDir = T > 1 ? accDir[p] * inv : accDir[p];
        float r = T > 1 ? accDif[3 * p] * inv : accDif[3 * p];
        float gch = T > 1 ? accDif[3 * p + 1] * inv : accDif[3 * p + 1];
        float b = T > 1 ? accDif[3 * p + 2] * inv : accDif[3 * p + 2];
        const double rd = round_fmt(avgDir, "%.3g"), rr = round_fmt(r, "%.3g"), rg = round_fmt(gch, "%.3g"), rb = round_fmt(b, "%.3g");
        lbDif3g[3 * (p + 1)] = static_cast<float>(rr); lbDif3g[3 * (p + 1) + 1] = static_cast<float>(rg); lbDif3g[3 * (p + 1) + 2] = static_cast<float>(rb);
        lbDif3g[3 * (Pz + 1) + 3 * (p + 1)] = lbDif3g[3 * (Pz + 1) + 3 * (p + 1) + 1] = lbDif3g[3 * (Pz + 1) + 3 * (p + 1) + 2] = static_cast<float>(rd);
        skyDirLB[p] = rd * pa.omega[p] * durationHours / 1000.0;
        skyDifLB[p] = (kRf * rr + kGf * rg + kBf * rb) * pa.omega[p] * durationHours / 1000.0;
        skyRad[p] = skyDirLB[p] + skyDifLB[p];
      }
      double mean = 0;
      for (size_t p = 0; p < Pz; ++p) mean += skyRad[p];
      gndLB = grefl * mean / static_cast<double>(P);
    }
    if (opt.verbose && droppedDni > 0)
      std::fprintf(stderr, "warn: %.1f Wh/m2 of DNI at steps with the sun below the horizon dropped (gendaymtx would bin it)\n", droppedDni);
  }

  // ---- weight vector per quantity --------------------------------------------------------------------------------
  const size_t nQ = opt.quantities.size();
  std::vector<std::vector<float>> Wq(nQ, std::vector<float>(nDir, 0.f));
  std::vector<float> Wg(nDir, 0.f);              // ground visibility weights for the series term
  for (size_t d = nSky; d < 2 * nSky; ++d)
    Wg[d] = ladybug ? 1.f : static_cast<float>(pa.omega[static_cast<size_t>(rowOf[d - nSky])] / K);
  for (size_t qi = 0; qi < nQ; ++qi) {
    const Quantity q = opt.quantities[qi];
    std::vector<float>& W = Wq[qi];
    if (q == Quantity::SunHours) {
      for (size_t j = 0; j < nSun; ++j) W[sun0 + j] = static_cast<float>(steps[static_cast<size_t>(sunStep[j])].dt);
      continue;
    }
    const bool vis = q == Quantity::Illuminance;
    const bool wantSky = q != Quantity::Direct || ladybug;
    const bool wantSun = q != Quantity::Diffuse;
    for (size_t d = 0; d < nSky; ++d) {
      const size_t p = static_cast<size_t>(rowOf[d]);
      double v;
      if (ladybug) v = q == Quantity::Direct ? skyDirLB[p] : q == Quantity::Diffuse ? skyDifLB[p] : skyRad[p];
      else v = wantSky ? (vis ? skyVis[p] : skyRad[p]) * pa.omega[p] / K : 0.0;
      W[d] = static_cast<float>(v);
    }
    if (q != Quantity::Direct)
      for (size_t d = nSky; d < 2 * nSky; ++d) {
        const size_t p = static_cast<size_t>(rowOf[d - nSky]);
        W[d] = static_cast<float>(ladybug ? gndLB : (vis ? gndVis : gndRad) * pa.omega[p] / K);
      }
    if (!ladybug && wantSun)
      for (size_t j = 0; j < nSun; ++j) W[sun0 + j] = static_cast<float>(vis ? sunVis[j] : sunRad[j]);
  }
  // A sun no quantity weighs is not traced: one behind clouds for the whole step (830 of the 4430 a Boston year has up),
  // every sun where only diffuse light is asked for, or in ladybug mode without sun hours (its sun is in the patches).
  // Each of its terms added exactly 0 to a sensor's sum, so the sums keep their bits where the other suns keep their
  // order (OptiX; the CUDA backend's order by time of day, below, is that of the suns left). Result::nSun stays the
  // count of suns up. Not with a series or a dump: their columns and bits are the whole table's.
  if (!series && opt.dumpBitsPath.empty()) {
    size_t n = 0;
    for (size_t j = 0; j < nSun; ++j) {
      if (std::none_of(Wq.begin(), Wq.end(), [&](const std::vector<float>& W) { return W[sun0 + j] != 0.f; })) continue;
      D[sun0 + n] = D[sun0 + j]; sunStep[n] = sunStep[j]; sunRad[n] = sunRad[j]; sunVis[n] = sunVis[j];
      for (std::vector<float>& W : Wq) W[sun0 + n] = W[sun0 + j];
      ++n;
    }
    nSun = n; nDir = sun0 + n;
    D.resize(nDir); sunStep.resize(n); sunRad.resize(n); sunVis.resize(n); Wg.resize(nDir);
    for (std::vector<float>& W : Wq) W.resize(nDir);
  }
  // reflected light: radiance per gpu_bounce bin (0 ground, 1 + p sky + the sun binned), no cosine (the rows hold it);
  // radiation / diffuse / irradiance radiometric, illuminance visible, direct and sun hours none
  std::vector<std::vector<float>> Wdc(nQ);
  for (size_t qi = 0; reflect && qi < nQ; ++qi) {
    const Quantity q = opt.quantities[qi];
    if (q == Quantity::Direct || q == Quantity::SunHours) continue;
    const bool vis = q == Quantity::Illuminance;
    Wdc[qi].assign(Pz + 1, static_cast<float>(vis ? gndVis : gndRad));
    for (size_t p = 0; p < Pz; ++p) Wdc[qi][p + 1] = static_cast<float>(vis ? skyVis[p] + sunBinVis[p] : skyRad[p] + sunBinRad[p]);
  }

  out.stats.skyMs = ms(tSky);

  // ---- GPU: the scene (resident or built), then the sensors, then the result ---------------------------------------
  // Each big host array lives only as long as it is needed: the occluder triangles until the GAS is built, the sensors
  // until they are on the device, and the result is written chunk by chunk. They never coexist.
  std::vector<uint32_t> bitsBuf, bitRows;
  std::vector<uint8_t> byteBuf, byteRows;
  const size_t nWords = (nDir + 31) / 32;
  // Per-sensor bytes of the largest per-chunk device buffer: visibility (bits, or transmittance bytes), the series tile,
  // the reflected-light rows. Options::chunkBytes (256 MiB) caps each; it is halved when the GPU is short.
  // ponytail: the rows follow --sky-density (P + 1 bins): at MF 4 they cut chunks to ~29k sensors, which slowed both
  // passes on --bench (not on a city-like scene); bin reflected light coarser if that matters
  const size_t perSensor = std::max<size_t>(1, std::max({translucent ? nDir : 4 * nWords, series ? 4 * size_t(Tup) : size_t(0), reflect ? 4 * (Pz + 1) : size_t(0)}));
  size_t chunkBytes = opt.chunkBytes;
  // series .npy [nSens x Tup] f4; bits .npy [nSens x nWords] u4, or with a transmitting slot transmittance [nSens x nDir] u1
  File sf(nullptr, std::fclose), bf(nullptr, std::fclose);
  long sf0 = 0, bf0 = 0;   // where their rows start
  std::vector<double> seriesHoys;
  if (series) {
    sf.reset(std::fopen(opt.seriesPath.c_str(), "wb"));
    if (!sf || !npy_write_header(sf.get(), nSens, static_cast<size_t>(Tup), "<f4")) { err = "cannot write " + opt.seriesPath; return false; }
    sf0 = std::ftell(sf.get());
    for (size_t t = 0; t < T; ++t) if (colOf[t] >= 0) seriesHoys.push_back(steps[t].hoy);
  }
  if (!opt.dumpBitsPath.empty()) {
    bf.reset(std::fopen(opt.dumpBitsPath.c_str(), "wb"));
    if (!bf || !npy_write_header(bf.get(), nSens, translucent ? nDir : nWords, translucent ? "<u1" : "<u4")) { err = "cannot write " + opt.dumpBitsPath; return false; }
    bf0 = std::ftell(bf.get());
  }
  Gpu* g = nullptr;   // none without directions: no rays, the values stay 0
  Scene sc;           // the run's scene: its centre (the sensors' too), triangles and thin solids
  if (!scene_acquire(meshes, blocks, slots, slotted, key, opt.residentScenes, opt.cancel, nDir > 0 ? &g : nullptr, sc, out, stage, err)) return false;
  std::vector<unsigned>& thin = sc.thin;
  GpuStats st0;       // the GPU's counters before this run (they add up over the process)
  if (g) {
    st0 = gpu_stats(*g);
    if (translucent && !out.sceneReused) {   // a fresh build's thin solids, from the same meshes and centre, kept with it
      stage = "triangulating the scene";
      const auto tThin = Clk::now();
      Scene& cur = resident().cur;
      cur.key.clear();   // no run reuses the scene before they are known
      thin.assign(slots.size(), 0);
      std::vector<size_t> sBase(meshes.size() + 1, 0);
      for (size_t k = 0; k < meshes.size(); ++k) sBase[k + 1] = sBase[k] + slot_count(*meshes[k].mesh);
      par_for(meshes.size(), [&](size_t k) {
        if (!blocks(k)) return;
        const SimulationMesh& m = *meshes[k].mesh;
        // ponytail: one pass over the mesh per transmitting slot; bucket the faces by slot if meshes with hundreds appear
        for (size_t s = 0; s < slot_count(m); ++s)
          if (slots[sBase[k] + s].tau > 0) thin[sBase[k] + s] = thin_solid(m, static_cast<unsigned>(s), sc.c);
      });
      cur.thin = thin;
      cur.key = key;
      out.stats.prepMs += ms(tThin);
    }
    // Beside the scene, this run needs its sensors and one chunk's buffers (visibility, and the reflected-light rows and
    // the series tile when asked for). The last run's go first; then parked scenes beyond --gpu-scenes or in the way;
    // then chunks shrink down to 32 MiB (the numbers do not depend on the chunking); else the run fails with its numbers.
    const size_t buffers = 1 + (reflect ? 1 : 0) + (series ? 1 : 0);
    const size_t ids = reflect ? nSens * sizeof(uint32_t) : 0;   // the sorted sensors' own indices (below)
    if (!run_admission(*g, nSens, perSensor, buffers * perSensor + sizeof(double), ids, opt.residentScenes, chunkBytes, err)) return false;
  }
  // A thin solid's exit face passes everything. With --cull-backfaces a closed solid is crossed through one front face
  // anyway (the other is culled): tau once without the rule, whichever way it is wound.
  for (size_t s = 0; !opt.cullBackfaces && s < slots.size() && s < thin.size(); ++s) slots[s].flags |= thin[s];

  // The CUDA backend traces the suns by time of day, each time's days in turn (every other time backwards, so the path
  // goes on from the day it stopped at): step by step through a year a thread's consecutive rays lie an hour, ~15
  // degrees, apart; at one time of day on consecutive days under half a degree, and what blocked one ray most likely
  // blocks the next (rt_cuda.cuh's Blocker). sunAt[j] = where the step order's sun j sits in the table now. Every sun
  // keeps its step, weight and series column; a sum adds its suns in table order (its last bits may move), and a ray
  // that grazes an edge may be answered differently, the Blocker remembering another triangle: against a step-order
  // run the same within golden.py's parity, not byte for byte. The dumps go back to step order. OptiX keeps the step
  // order (its sums bit for bit).
  std::vector<uint32_t> sunAt;
  if (g && nSun > 1 && gpu_backend(*g) != "optix") {
    std::vector<uint32_t> ord(nSun);   // table position -> the step order's sun
    for (size_t j = 0; j < nSun; ++j) ord[j] = static_cast<uint32_t>(j);
    const auto minute = [&](uint32_t j) { return std::lround(steps[static_cast<size_t>(sunStep[j])].hour * 60.0); };
    std::stable_sort(ord.begin(), ord.end(), [&](uint32_t a, uint32_t b) { return minute(a) < minute(b); });
    bool back = false;
    for (size_t a = 0, b; a < nSun; a = b, back = !back) {
      for (b = a + 1; b < nSun && minute(ord[b]) == minute(ord[a]);) ++b;
      if (back) std::reverse(ord.begin() + static_cast<ptrdiff_t>(a), ord.begin() + static_cast<ptrdiff_t>(b));
    }
    const auto reorder = [&](auto first) {   // first[j] = what the sun now at table position j had
      const std::vector old(first, first + static_cast<ptrdiff_t>(nSun));
      for (size_t j = 0; j < nSun; ++j) first[static_cast<ptrdiff_t>(j)] = old[ord[j]];
    };
    reorder(D.begin() + static_cast<ptrdiff_t>(sun0));
    reorder(sunStep.begin()); reorder(sunRad.begin()); reorder(sunVis.begin());
    for (std::vector<float>& W : Wq) reorder(W.begin() + static_cast<ptrdiff_t>(sun0));
    sunAt.resize(nSun);
    for (size_t j = 0; j < nSun; ++j) sunAt[ord[j]] = static_cast<uint32_t>(j);
  }

  stage = "making the sensors";
  const auto tSens = Clk::now();
  Sensors sens;
  std::string warn;
  if (!sensors_of(meshes, opt, ladybug, sc.c, nSens, sens, out, warn, err)) return false;
  out.stats.prepMs += ms(tSens);
  if (opt.verbose) {
    std::fprintf(stderr, "info: %zu sensors, %zu triangles%s, %zu steps (%.1f h)\n", nSens, sc.nTris, out.sceneReused ? " (scene reused)" : "", T, durationHours);
    if (sc.skipped) std::fprintf(stderr, "warn: %d degenerate faces skipped in occluders\n", sc.skipped);
    if (!warn.empty()) std::fprintf(stderr, "warn: %s\n", warn.c_str());
    if (translucent) {
      size_t nLit = 0, nThin = 0;
      for (const Slot& s : slots) { nLit += s.tau > 0; nThin += (s.flags & kSlotThin) != 0; }
      std::fprintf(stderr, "info: %zu of %zu optics slots transmit (%zu thin solids)\n", nLit, slots.size(), nThin);
    }
  }
  // The GPU traces 32 neighbours of the device arrays together (a warp), which pays where they lie together: they cull
  // the same directions and walk the same nodes. So a block of consecutive sensors (2^18, or as many as a chunk of the
  // default Options::chunkBytes holds, where that is fewer) is sorted by the
  // cube face its normals point to, then by the Morton code of the positions, where that makes its warps tighter: their
  // median box diagonal half as long, at least. Sensors in no order take that (closed shells: 1.7-1.9 x faster on the CUDA
  // backend, 1.2-1.6 x on OptiX; 200,000 shuffled faces of bhs.usd 35 % less), and grids given row by row (10 %).
  // Or where it makes them face fewer ways: a warp whose sensors look to several cube faces has most of its lanes idle
  // for any one direction. A block is also sorted where that takes a quarter of its warps' faces away and leaves their
  // median diagonal within twice the given one: facades in mesh order (a city of boxes: 2 faces a warp, 8 % less time
  // on CUDA, 3 % on OptiX), both sides of every element (front and back side by side: 18-29 % and 5-31 %), sensors in
  // Morton order (6 faces a warp: up to 9 %).
  // A model's own face order stays where it is much the tighter one: its warps are a few faces of one element (the
  // same faces of bhs.usd in mesh order, 6 cube faces a warp: 4.7 x tighter than sorted, and 12 % slower when sorted
  // all the same).
  // place[k] = the sensor at place k of the device arrays. Every result goes back to its sensor's row and the reflected
  // light is seeded by the sensor (gpu_set_scene's ids). The CUDA backend's reflected light adds a sensor's samples up
  // in an order that hangs on its place (rt_sample: last float bits), so the blocks are those of the whole array,
  // whatever the chunks are: no number depends on the chunking. (A block's size is the run's: with a series, whose
  // rows make the chunks smaller, other blocks are sorted than without, and those last bits may differ.) Chunks hold
  // whole blocks where they can (their rows are then written through, writeRows below) and, of 32 sensors or more,
  // start at whole warps, which rt_sample's order is made for; smaller ones, of a smaller Options::chunkBytes or a GPU
  // short of memory, end inside the blocks.
  // ponytail: each block alone (millions of sensors in no order end up less tight than a sort of them all would
  // leave them), 10 Morton bits per axis of its extent, and two thresholds from nine models: between a diagonal of 1.7
  // times (sorted wins) and 4.7 times (it loses) nothing was measured
  const size_t kBlock = std::clamp((Options().chunkBytes / perSensor) & ~size_t(31), size_t(32), size_t(1) << 18);
  size_t ncMax = std::max<size_t>(1, chunkBytes / perSensor);
  if (ncMax >= kBlock) ncMax -= ncMax % kBlock;
  else if (ncMax > 32) ncMax &= ~size_t(31);
  std::vector<uint32_t> place;
  if (g && nSens >= 64 && nSens <= UINT32_MAX) {
    stage = "sorting the sensors";
    const auto tSort = Clk::now();
    place.resize(nSens);
    std::vector<char> sorted((nSens + kBlock - 1) / kBlock);
    par_for(sorted.size(), [&](size_t bi) {
      const size_t a = bi * kBlock, n = std::min(kBlock, nSens - a), nW = n / 32;
      float3 lo = sens.p[a], hi = lo;
      for (size_t i = a; i < a + n; ++i) {
        const float3 p = sens.p[i];
        lo.x = std::min(lo.x, p.x); lo.y = std::min(lo.y, p.y); lo.z = std::min(lo.z, p.z);
        hi.x = std::max(hi.x, p.x); hi.y = std::max(hi.y, p.y); hi.z = std::max(hi.z, p.z);
      }
      const float q = 1023.f / std::max({hi.x - lo.x, hi.y - lo.y, hi.z - lo.z, 1e-30f});
      const auto spread = [](float f) {   // 10 bits, two zeros between each
        uint32_t v = static_cast<uint32_t>(f) & 1023u;
        v = (v | v << 16) & 0x030000FFu; v = (v | v << 8) & 0x0300F00Fu; v = (v | v << 4) & 0x030C30C3u;
        return (v | v << 2) & 0x09249249u;
      };
      std::vector<uint64_t> code(n);   // (face 3 bits, Morton code 30, place in the block 31): ties in the given order
      std::vector<uint8_t> faceOf(n);
      for (size_t i = 0; i < n; ++i) {
        const float3 p = sens.p[a + i], nr = sens.n[a + i];
        const float ax = std::fabs(nr.x), ay = std::fabs(nr.y), az = std::fabs(nr.z);
        const uint64_t face = ax >= ay && ax >= az ? (nr.x < 0.f ? 1u : 0u) : ay >= az ? (nr.y < 0.f ? 3u : 2u) : (nr.z < 0.f ? 5u : 4u);
        faceOf[i] = static_cast<uint8_t>(face);
        code[i] = (face << 30 | spread((p.x - lo.x) * q) | spread((p.y - lo.y) * q) << 1 | spread((p.z - lo.z) * q) << 2) << 31 | i;
      }
      std::sort(code.begin(), code.end());
      const auto faces = [&](bool bySort) {   // the cube faces a warp's sensors look to, summed over the warps
        size_t sum = 0;
        for (size_t w = 0; w < nW; ++w) {
          unsigned seen = 0;
          for (size_t k = w * 32; k < w * 32 + 32; ++k) seen |= 1u << faceOf[bySort ? static_cast<size_t>(code[k] & 0x7fffffffu) : k];
          for (; seen; seen &= seen - 1) ++sum;
        }
        return sum;
      };
      std::vector<float> d(nW);
      const auto median = [&](bool bySort) {   // of the warps' squared box diagonals
        for (size_t w = 0; w < nW; ++w) {
          float3 l{FLT_MAX, FLT_MAX, FLT_MAX}, h{-FLT_MAX, -FLT_MAX, -FLT_MAX};
          for (size_t k = w * 32; k < w * 32 + 32; ++k) {
            const float3 p = sens.p[a + (bySort ? static_cast<size_t>(code[k] & 0x7fffffffu) : k)];
            l.x = std::min(l.x, p.x); l.y = std::min(l.y, p.y); l.z = std::min(l.z, p.z);
            h.x = std::max(h.x, p.x); h.y = std::max(h.y, p.y); h.z = std::max(h.z, p.z);
          }
          d[w] = (h.x - l.x) * (h.x - l.x) + (h.y - l.y) * (h.y - l.y) + (h.z - l.z) * (h.z - l.z);
        }
        std::nth_element(d.begin(), d.begin() + static_cast<ptrdiff_t>(nW / 2), d.end());
        return d[nW / 2];
      };
      const float dSort = nW ? median(true) : 0.f, dGiven = nW ? median(false) : 0.f;
      sorted[bi] = nW > 0 && (dSort <= 0.25f * dGiven ||   // half the diagonal
                              (4 * faces(true) <= 3 * faces(false) && dSort <= 4.f * dGiven));   // or fewer faces, at twice at most
      for (size_t k = 0; k < n; ++k) place[a + k] = static_cast<uint32_t>(a + (sorted[bi] ? static_cast<size_t>(code[k] & 0x7fffffffu) : k));
      if (!sorted[bi]) return;
      std::vector<float3> t(n);   // the block's points, then its normals, into their places
      for (std::vector<float3>* v : {&sens.p, &sens.n}) {
        for (size_t k = 0; k < n; ++k) t[k] = (*v)[place[a + k]];
        std::copy(t.begin(), t.end(), v->begin() + static_cast<ptrdiff_t>(a));
      }
    });
    if (std::find(sorted.begin(), sorted.end(), char(1)) == sorted.end()) place = std::vector<uint32_t>();   // every block as given
    out.stats.prepMs += ms(tSort);
    // A chunk that ends inside a sorted block writes its series and dump rows at their sensors' places (writeRows
    // below), which takes a file on disk; chunks of whole blocks write through, to a pipe as well. ftell does not tell
    // the two apart: on Windows it answers for a pipe.
    bool cut = false;
    for (size_t i = ncMax; i < nSens && !cut; i += ncMax) cut = i % kBlock != 0 && sorted[i / kBlock];
    const auto onDisk = [](std::FILE* f) {
#ifdef _WIN32
      struct _stat64 s;
      return !f || (_fstat64(_fileno(f), &s) == 0 && (s.st_mode & _S_IFMT) == _S_IFREG);
#else
      struct stat s;
      return !f || (fstat(fileno(f), &s) == 0 && S_ISREG(s.st_mode));
#endif
    };
    if (cut && !(onDisk(sf.get()) && onDisk(bf.get()))) {
      err = "cannot write " + (onDisk(sf.get()) ? opt.dumpBitsPath : opt.seriesPath) +
            ": the sensors are sorted for tracing and the chunks end inside the sorted blocks, which takes a file on disk";
      return false;
    }
  }
  if (g) {
    // a GAS without per-slot records has one, every slot's (ids may run to 65535 per mesh): opaque, of their one rho / glass
    const std::vector<Slot> one{first == SIZE_MAX ? Slot{} : slots[first]};
    const std::vector<uint32_t> none;   // the sensors' own indices only seed the reflected light
    if (!gpu_set_scene(*g, sens, D, err, reflect ? place : none) || !gpu_set_slots(*g, slotted ? slots : one, err)) return false;
  }
  sens = Sensors{};   // on the device now

  // ---- the result: N elements x (quantities x sides), quantity-major, written chunk by chunk ------------------------
  stage = "allocating the result";
  const size_t C = nQ * static_cast<size_t>(nS);
  out.columns.clear();
  for (size_t qi = 0; qi < nQ; ++qi)
    for (int s = 0; s < nS; ++s)
      out.columns.push_back(std::string(kQuantityNames[static_cast<size_t>(opt.quantities[qi])]) + ((opt.sides == Sides::Back || (opt.sides == Sides::Both && s == 1)) ? "_back" : "_front"));
  out.values.clear();
  out.f32.clear();
  if (opt.f32Columns) out.f32.assign(C * nElem, 0.f);
  else out.values.assign(nElem * C, 0.0);
  // quantity qi of sensor si (element si / nS, side si % nS): the summed weights, as rates where the quantity is one
  const auto store = [&](size_t si, size_t qi, double v) {
    const Quantity q = opt.quantities[qi];
    if (q == Quantity::Irradiance) v = durationHours > 0 ? v * 1000.0 / durationHours : 0.0;
    else if (q == Quantity::Illuminance) v = durationHours > 0 ? v / durationHours : 0.0;
    const size_t e = si / static_cast<size_t>(nS), col = qi * static_cast<size_t>(nS) + si % static_cast<size_t>(nS);
    if (opt.f32Columns) out.f32[col * nElem + e] = static_cast<float>(v);
    else out.values[e * C + col] = v;
  };

  if (g) {
    stage = "tracing";
    const unsigned flags = gpu_ray_flags(opt.cullBackfaces, translucent);
    Bounce bounce;
    bounce.N = unsigned(opt.bounces); bounce.M = unsigned(opt.bounceSamples); bounce.mf = opt.mf; bounce.north = opt.north; bounce.cancel = opt.cancel;
    std::vector<double> tmp, tmp2;
    std::vector<float> G, E;
    std::vector<float3> sunVec(nSun);
    std::vector<float> sunW(nSun, 0.f);
    std::vector<int> sunCol(nSun, 0);
    for (size_t j = 0; j < nSun; ++j) {
      sunVec[j] = D[sun0 + j];
      const int cidx = colOf[static_cast<size_t>(sunStep[j])];
      sunCol[j] = cidx < 0 ? 0 : cidx;
      const double dtj = steps[static_cast<size_t>(sunStep[j])].dt;
      // per-step sun strength (W/m2 or lux) = cumulative weight / dt; ladybug mode: sun already inside the patches
      sunW[j] = (ladybug || cidx < 0 || dtj <= 0) ? 0.f : static_cast<float>((seriesVis ? sunVis[j] : sunRad[j] * 1000.0) / dtj);
    }
    // A chunk's rows (as the device holds them) into a file of one row per sensor: as they are, or, the sensors sorted,
    // each at its sensor's row, lowest first. A chunk of whole blocks goes on where the one before ended, without a
    // seek (at: where the file stands, from its first row); one that ends inside a sorted block leaves gaps for the next.
    // ponytail: a seek per run of rows there, into gaps the file system first fills with zeros (600,000 sensors' series
    // of 3.6 GB: 35 -> 49 s); mark the file sparse, or sort smaller blocks, if runs with small chunks write big series
    std::vector<uint32_t> ord;
    long long sfAt = 0, bfAt = 0;
    const auto writeRows = [&](std::FILE* f, long row0, long long& at, const void* rows, size_t rowBytes, size_t i0, size_t nc) {
      if (rowBytes == 0) return true;
      if (place.empty()) return std::fwrite(rows, rowBytes, nc, f) == nc;
      ord.resize(nc);
      std::iota(ord.begin(), ord.end(), 0u);
      std::sort(ord.begin(), ord.end(), [&](uint32_t x, uint32_t y) { return place[i0 + x] < place[i0 + y]; });
      for (uint32_t k : ord) {
        const long long to = static_cast<long long>(place[i0 + k]) * static_cast<long long>(rowBytes);
#ifdef _WIN32
        if (to != at && _fseeki64(f, row0 + to, SEEK_SET)) return false;
#else
        if (to != at && fseeko(f, static_cast<off_t>(row0 + to), SEEK_SET)) return false;
#endif
        if (std::fwrite(static_cast<const char*>(rows) + k * rowBytes, rowBytes, 1, f) != 1) return false;
        at = to + static_cast<long long>(rowBytes);
      }
      return true;
    };
    for (size_t i0 = 0; i0 < nSens; i0 += ncMax) {
      if (cancelled()) return false;
      const size_t nc = std::min(ncMax, nSens - i0);
      if (!gpu_trace(*g, i0, nc, flags, err, opt.cancel)) return false;
      // the reflected light first: it writes only its own rows (dDc), so the reduces see the trace's visibility as before
      if (reflect && !gpu_bounce(*g, i0, nc, gpu_bounce_flags(opt.cullBackfaces), bounce, err)) return false;
      tmp.assign(nc, 0.0);
      tmp2.assign(nc, 0.0);
      const auto tRed = Clk::now();
      for (size_t qi = 0; qi < nQ; ++qi) {
        if (!gpu_reduce(*g, nc, Wq[qi].data(), opt.quantities[qi] != Quantity::SunHours, tmp.data(), err)) return false;
        const bool dc = !Wdc[qi].empty();
        if (dc && !gpu_reduce_dc(*g, nc, Wdc[qi].data(), tmp2.data(), err)) return false;
        for (size_t i = 0; i < nc; ++i) store(place.empty() ? i0 + i : place[i0 + i], qi, dc ? tmp[i] + tmp2[i] : tmp[i]);   // the same double sum as before
      }
      out.stats.reduceMs += ms(tRed);
      if (opt.progress) opt.progress->store(double(i0 + nc) / double(nSens));
      if (bf && translucent) {   // direction-major bytes on the device -> row-major [nc x nDir] rows, the suns in step order
        if (!gpu_download_bytes(*g, nc, byteBuf, err)) return false;
        byteRows.resize(nc * nDir);
        for (size_t d = 0; d < nDir; ++d) {
          const size_t at = d < sun0 || sunAt.empty() ? d : sun0 + sunAt[d - sun0];
          for (size_t i = 0; i < nc; ++i) byteRows[i * nDir + d] = byteBuf[at * nc + i];
        }
        if (!writeRows(bf.get(), bf0, bfAt, byteRows.data(), nDir, i0, nc)) { err = "write failed: " + opt.dumpBitsPath; return false; }
      } else if (bf) {   // word-major on the device -> row-major [nc x nWords] rows
        if (!gpu_download_bits(*g, nc, bitsBuf, err)) return false;
        bitRows.resize(nc * nWords);
        for (size_t wi = 0; wi < nWords; ++wi)
          for (size_t i = 0; i < nc; ++i) bitRows[i * nWords + wi] = bitsBuf[wi * nc + i];
        if (!sunAt.empty())   // the suns' bits back in step order
          par_for(nc, [&](size_t i) {
            uint32_t* row = &bitRows[i * nWords];
            for (size_t j = 0; j < nSun; ++j) {
              const size_t at = sun0 + sunAt[j], d = sun0 + j;
              const uint32_t bit = bitsBuf[(at >> 5) * nc + i] >> (at & 31) & 1u;
              row[d >> 5] = (row[d >> 5] & ~(1u << (d & 31))) | bit << (d & 31);
            }
          });
        if (!writeRows(bf.get(), bf0, bfAt, bitRows.data(), 4 * nWords, i0, nc)) { err = "write failed: " + opt.dumpBitsPath; return false; }
      }
      if (series) {
        if (!gpu_reduce(*g, nc, Wg.data(), true, tmp.data(), err)) return false;
        G.resize(nc);
        for (size_t i = 0; i < nc; ++i) G[i] = static_cast<float>(tmp[i]);
        SeriesIn in;
        in.nSky = static_cast<unsigned>(nSky); in.row = rowOf.data(); in.P = P; in.T = Tup;
        std::vector<float> wsky(nSky);
        for (size_t d = 0; d < nSky; ++d) wsky[d] = ladybug ? pa.omega[static_cast<size_t>(rowOf[d])] : static_cast<float>(pa.omega[static_cast<size_t>(rowOf[d])] / K);
        in.wsky = wsky.data(); in.S = S.data(); in.g = gSeries.data(); in.G = G.data();
        in.sun0 = static_cast<unsigned>(sun0); in.nSun = static_cast<unsigned>(nSun);
        in.sunStep = sunCol.data(); in.sunVec = sunVec.data(); in.sunW = sunW.data();
        in.Sdc = reflect ? Sdc.data() : nullptr;
        E.assign(nc * static_cast<size_t>(Tup), 0.f);
        if (Tup > 0 && !gpu_series(*g, nc, in, E.data(), err)) return false;
        if (!writeRows(sf.get(), sf0, sfAt, E.data(), sizeof(float) * static_cast<size_t>(Tup), i0, nc)) { err = "write failed: " + opt.seriesPath; return false; }
      }
    }
    const GpuStats st1 = gpu_stats(*g);
    out.stats.traceMs = st1.traceMs - st0.traceMs;
    out.stats.bounceMs = st1.bounceMs - st0.bounceMs;
    out.stats.rays = st1.rays - st0.rays;
    out.stats.launches = st1.launches - st0.launches;
    out.stats.gasBytes = st1.gasBytes;
    if (opt.verbose) {
      GpuStats st = gpu_stats(*g);
      std::fprintf(stderr, "info: ray tracing: %s\n", gpu_backend(*g).c_str());
      std::fprintf(stderr, "info: GAS %.1f MB build %.0f ms, %zu launches, %.3g rays in %.0f ms (%.2f GRays/s)\n",
                   st.gasBytes / 1048576.0, st.buildMs, st.launches, static_cast<double>(st.rays), st.traceMs,
                   st.traceMs > 0 ? static_cast<double>(st.rays) / st.traceMs / 1e6 : 0.0);
      std::fprintf(stderr, "info: longest launch %.0f ms\n", st.maxLaunchMs);
#ifdef DAYLIGHT_RT_STATS
      cuda_rt_stats_print();
#endif
      if (st.buildOutputBytes)
        std::fprintf(stderr, "info: GAS build temp %.1f MB, uncompacted %.1f MB, chunk cap %.0f MB\n", st.buildTempBytes / 1048576.0,
                     st.buildOutputBytes / 1048576.0, chunkBytes / 1048576.0);
      if (reflect)
        std::fprintf(stderr, "info: reflected light: %d bounces, %d samples per sensor, %.3g paths in %.0f ms (%zu launches)%s\n", opt.bounces,
                     opt.bounceSamples, static_cast<double>(st.paths), st.bounceMs, st.bounceLaunches, differs ? ", a hit record per slot" : "");
    }
  }
  if (sf) {
    File hf(std::fopen((opt.seriesPath + ".hoys.txt").c_str(), "w"), std::fclose);
    if (hf) for (double h : seriesHoys) std::fprintf(hf.get(), "%.4f\n", h);
  }

  // ---- dumps -----------------------------------------------------------------------------------------------------
  if (!opt.dumpSun.empty()) {   // columns 7-9: Radiance sun.c at the exact location, for the gendaymtx -D comparison
    File f(std::fopen(opt.dumpSun.c_str(), "w"), std::fclose);
    if (!f) { err = "cannot write " + opt.dumpSun; return false; }
    std::fprintf(f.get(), "# hoy month day hour alt_deg azi_deg up alt_radiance_deg azi_radiance_deg up_radiance dni dhi   (north %.3f)\n", opt.north);
    for (size_t t = 0; t < T; ++t) {
      double altR, aziR;
      sun_radiance(lat, -lon, -15.0 * tz, steps[t].jd, steps[t].hour, altR, aziR);
      std::fprintf(f.get(), "%.4f %d %d %.4f %.6f %.6f %d %.6f %.6f %d %.4f %.4f\n", steps[t].hoy, steps[t].month, steps[t].day, steps[t].hour,
                   suns[t].alt, suns[t].azi, suns[t].up ? 1 : 0, altR / kDeg, aziR / kDeg, altR > -0.2665 * kDeg ? 1 : 0, steps[t].dni, steps[t].dhi);
    }
  }
  if (!opt.dumpSky.empty()) {   // the two gendaymtx -A ASCII blocks (ground row first)
    File f(std::fopen(opt.dumpSky.c_str(), "w"), std::fclose);
    if (!f) { err = "cannot write " + opt.dumpSky; return false; }
    const char* head[2] = {"# gendaymtx -s -A ascii rows (ground row first), %.3g\n", "# gendaymtx -d -A ascii rows (ground row first), %.3g\n"};
    for (size_t b = 0; b < 2; ++b) {
      std::fputs(head[b], f.get());
      for (size_t r = 0; r <= Pz; ++r) {
        const float* v = &lbDif3g[b * 3 * (Pz + 1) + 3 * r];
        std::fprintf(f.get(), "%.3g %.3g %.3g\n", v[0], v[1], v[2]);
      }
    }
  }
  return true;
}

bool run(const std::vector<SimulationMeshView>& meshes, const Weather* w, const Options& opt, Result& out, std::string& err) {
  // A model too big for this machine's memory fails the run, never the caller: everything the run allocated on the host
  // is freed by the unwinding, the GPU state keeps whatever scene it had installed (a build that failed installed none).
  const char* stage = "preparing the run";
  try {
    return run_daylight(meshes, w, opt, out, err, stage);
  } catch (const std::bad_alloc&) {
    out = Result{};
    err = std::string("out of memory: host memory ran out while ") + stage;
  } catch (const std::exception& e) {
    out = Result{};
    err = std::string("internal error while ") + stage + ": " + e.what();
  }
  return false;
}

bool run(const std::vector<SimulationMesh>& meshes, const Weather* w, const Options& opt, Result& out, std::string& err) {
  return run(views_of(meshes), w, opt, out, err);
}

}  // namespace daylight

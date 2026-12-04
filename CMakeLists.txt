cmake_minimum_required(VERSION 3.27)
project(daylight LANGUAGES C CXX CUDA)   # C: tests/c_abi.c

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CUDA_STANDARD 17)
# Own knob, not CMAKE_CUDA_ARCHITECTURES: project() (ours, or the server's before add_subdirectory) already cached nvcc's 52.
set(DAYLIGHT_CUDA_ARCHITECTURES "75-real;75-virtual" CACHE STRING "CUDA_ARCHITECTURES of the CUDA sources (the OptiX-IR stays compute_75)")
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL")

find_package(CUDAToolkit 12.6 REQUIRED)

# Ray tracing backends: the CUDA BVH (src/bvh.cpp, src/trace_cuda.cu) is always built; OptiX beside it when its headers
# are here (AUTO), required (ON) or left out (OFF). At run time DAYLIGHT_BACKEND=auto|optix|cuda picks one (gpu.cu).
# OptiX headers come from the installed SDK or an OptiX headers checkout (NVIDIA proprietary, never committed).
set(DAYLIGHT_OPTIX AUTO CACHE STRING "OptiX backend: AUTO (when optix.h is found), ON or OFF")
set_property(CACHE DAYLIGHT_OPTIX PROPERTY STRINGS AUTO ON OFF)
if(DEFINED ENV{OptiX_INSTALL_DIR})
  set(OPTIX_DEFAULT "$ENV{OptiX_INSTALL_DIR}")
elseif(WIN32)
  set(OPTIX_DEFAULT "C:/ProgramData/NVIDIA Corporation/OptiX SDK 9.0.0")
else()
  set(OPTIX_DEFAULT "/usr/local/optix")
endif()
set(OPTIX_INSTALL_DIR "${OPTIX_DEFAULT}" CACHE PATH "OptiX SDK root (contains include/optix.h)")
set(OPTIX_INCLUDE "${OPTIX_INSTALL_DIR}/include")
if(DAYLIGHT_OPTIX STREQUAL "OFF")
  set(WITH_OPTIX OFF)
elseif(EXISTS "${OPTIX_INCLUDE}/optix.h")
  set(WITH_OPTIX ON)
elseif(DAYLIGHT_OPTIX STREQUAL "ON")
  message(FATAL_ERROR "optix.h not found under ${OPTIX_INCLUDE}; set OPTIX_INSTALL_DIR, or DAYLIGHT_OPTIX=AUTO / OFF")
else()
  set(WITH_OPTIX OFF)
endif()
message(STATUS "Ray tracing backends: CUDA BVH, OptiX ${WITH_OPTIX}")

# earcut.hpp (ISC): n-gon triangulation.
include(FetchContent)
FetchContent_Declare(earcut GIT_REPOSITORY https://github.com/mapbox/earcut.hpp GIT_TAG v2.2.4 GIT_SHALLOW TRUE SOURCE_SUBDIR include)
FetchContent_MakeAvailable(earcut)

# The device programs (src/trace_dev.cu): OptiX device program -> OptiX-IR -> embedded byte array, and the same source as
# CUDA kernels (src/trace_cuda.cu). Only places with --use_fast_math: visibility, transmittance, reflected-light paths,
# views' directions and plane distances (division and sqrt within ~2 ulp, denormals flushed); the CUDA intersector
# rounds what must be exact per operation.
set(GEN "${CMAKE_CURRENT_BINARY_DIR}/gen")
set(CORE_SRC src/mesh.cpp src/sky.cpp src/solar.cpp src/run.cpp src/views.cpp src/cli.cpp src/gpu.cu src/trace_cuda.cu src/bvh.cpp)
if(WITH_OPTIX)
  file(MAKE_DIRECTORY "${GEN}")
  add_custom_command(OUTPUT "${GEN}/trace.optixir"
    COMMAND "${CMAKE_CUDA_COMPILER}" -optix-ir -arch=compute_75 --use_fast_math -m64 -std=c++17
            -ccbin "${CMAKE_CXX_COMPILER}" -I "${OPTIX_INCLUDE}" -I "${CMAKE_CURRENT_SOURCE_DIR}/src"
            "${CMAKE_CURRENT_SOURCE_DIR}/src/trace_dev.cu" -o "${GEN}/trace.optixir"
    DEPENDS src/trace_dev.cu src/params.h src/glass.h
    COMMENT "nvcc -optix-ir trace_dev.cu" VERBATIM)
  add_custom_command(OUTPUT "${GEN}/trace_optixir.h"
    COMMAND "${CMAKE_COMMAND}" -DIN=${GEN}/trace.optixir -DOUT=${GEN}/trace_optixir.h -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/embed.cmake"
    DEPENDS "${GEN}/trace.optixir" cmake/embed.cmake
    COMMENT "embed trace.optixir" VERBATIM)
  list(APPEND CORE_SRC "${GEN}/trace_optixir.h")
endif()
set_source_files_properties(src/trace_cuda.cu PROPERTIES COMPILE_OPTIONS "--use_fast_math")
# tinybvh's SAH builder needs AVX2 + FMA (x86-64 since 2013); the rest of the core keeps the baseline ISA.
if(MSVC)
  set_source_files_properties(src/bvh.cpp PROPERTIES COMPILE_OPTIONS "/arch:AVX2")
elseif(CMAKE_SYSTEM_PROCESSOR MATCHES "x86_64|AMD64|amd64")
  set_source_files_properties(src/bvh.cpp PROPERTIES COMPILE_OPTIONS "-mavx2;-mfma")
endif()

if(MSVC)
  set(CXX_WARN /W4 /WX /permissive- /fp:precise /utf-8 /EHsc)
  set(C_WARN /W4 /WX /utf-8)
  set(CUDA_HOST_WARN -Xcompiler=/W3)   # ponytail: /W3 on the nvcc host TUs, CUDA headers trip /W4 /WX
else()
  # unique_ptr<FILE, decltype(&fclose)>: fclose's nonnull; aggregates with their last members left to their defaults
  set(CXX_WARN -Wall -Wextra -Wno-ignored-attributes -Wno-missing-field-initializers)
  set(C_WARN -Wall -Wextra -Wno-format-truncation)   # snprintf into path buffers: truncation is checked where it matters
  set(CUDA_HOST_WARN -Xcompiler=-Wall)
endif()
# cudart_static pulls the static CRT into MSVC links; we are /MD
set(NO_STATIC_CRT $<$<CXX_COMPILER_ID:MSVC>:/NODEFAULTLIB:libcmt>)

add_library(daylightcore STATIC ${CORE_SRC})
set_target_properties(daylightcore PROPERTIES CUDA_ARCHITECTURES "${DAYLIGHT_CUDA_ARCHITECTURES}")
target_include_directories(daylightcore PUBLIC src PRIVATE "${earcut_SOURCE_DIR}/include" third_party/tinybvh)
if(WITH_OPTIX)
  target_include_directories(daylightcore PRIVATE "${OPTIX_INCLUDE}" "${GEN}")
endif()
find_package(Threads REQUIRED)   # tinybvh's threaded builds
target_link_libraries(daylightcore PUBLIC CUDA::cudart_static Threads::Threads)
target_compile_definitions(daylightcore PRIVATE WIN32_LEAN_AND_MEAN NOMINMAX _CRT_SECURE_NO_WARNINGS DAYLIGHT_OPTIX=$<BOOL:${WITH_OPTIX}>)
# The counter build of the CUDA backend (src/rt_cuda.cuh): -v prints what the rays cost in nodes and triangles, and
# every build of a tree prints it in numbers (src/bvh.cpp). Slow; for tuning the tracer, in a build directory of its
# own (presets vs2022-stats and release-stats).
option(DAYLIGHT_RT_STATS "count the CUDA tracer's work (slow; tuning only)" OFF)
if(DAYLIGHT_RT_STATS)
  target_compile_definitions(daylightcore PRIVATE DAYLIGHT_RT_STATS=1)
endif()
target_compile_options(daylightcore PRIVATE
  $<$<COMPILE_LANGUAGE:CXX>:${CXX_WARN}>
  $<$<COMPILE_LANGUAGE:CUDA>:${CUDA_HOST_WARN}>)
set_target_properties(daylightcore PROPERTIES POSITION_INDEPENDENT_CODE ON)   # linked into the shared daylight_c
if(NOT WIN32)   # <time.h>'s variable `int daylight` against namespace daylight: src/glibc_daylight.h in every TU
  target_compile_options(daylightcore PUBLIC "SHELL:-include ${CMAKE_CURRENT_SOURCE_DIR}/src/glibc_daylight.h")
endif()

add_executable(daylight_cli src/main.cpp)
set_target_properties(daylight_cli PROPERTIES OUTPUT_NAME daylight)
target_link_libraries(daylight_cli PRIVATE daylightcore)
target_compile_definitions(daylight_cli PRIVATE _CRT_SECURE_NO_WARNINGS NOMINMAX)
target_compile_options(daylight_cli PRIVATE ${CXX_WARN})
target_link_options(daylight_cli PRIVATE ${NO_STATIC_CRT})

add_executable(views_cli src/main.cpp)   # the same main, the views flags and run
set_target_properties(views_cli PROPERTIES OUTPUT_NAME views)
target_link_libraries(views_cli PRIVATE daylightcore)
target_compile_definitions(views_cli PRIVATE VIEWS_CLI _CRT_SECURE_NO_WARNINGS NOMINMAX)
target_compile_options(views_cli PRIVATE ${CXX_WARN})
target_link_options(views_cli PRIVATE ${NO_STATIC_CRT})

# The C ABI (src/daylight_c.h, docs/c-abi.md): daylight_c.dll beside the exes, what the C#, Python and Node bindings
# load; named so it never collides with a managed Daylight.dll. The static core inside, as in the exes (gpu.cu's OptiX
# function table once in this module, cudart_static, /MD).
add_library(daylight_c SHARED src/c_api.cpp)
target_link_libraries(daylight_c PRIVATE daylightcore)
target_include_directories(daylight_c INTERFACE src)
target_compile_definitions(daylight_c PRIVATE DAYLIGHT_C_BUILD _CRT_SECURE_NO_WARNINGS NOMINMAX)
target_compile_options(daylight_c PRIVATE ${CXX_WARN})
target_link_options(daylight_c PRIVATE ${NO_STATIC_CRT})
if(NOT WIN32)   # export dl_* alone, not the static core, cudart and libstdc++ templates inside: no clash with a host's own
  target_link_options(daylight_c PRIVATE "-Wl,--version-script=${CMAKE_CURRENT_SOURCE_DIR}/cmake/daylight_c.map")
  set_target_properties(daylight_c PROPERTIES LINK_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/cmake/daylight_c.map")
endif()

file(GLOB CHECK_SRC CONFIGURE_DEPENDS tests/check*.cpp)
add_executable(check ${CHECK_SRC})
target_link_libraries(check PRIVATE daylightcore)
target_compile_definitions(check PRIVATE _CRT_SECURE_NO_WARNINGS NOMINMAX)
target_compile_options(check PRIVATE ${CXX_WARN})
target_link_options(check PRIVATE ${NO_STATIC_CRT})

enable_testing()
# The GPU tests, per backend: as built (DAYLIGHT_BACKEND unset: OptiX when it starts, else the CUDA BVH) and, with OptiX
# built in, again on the CUDA backend (suffix _cuda, outputs in cuda/, and a skip fails them: they must run). One GPU test
# at a time (RESOURCE_LOCK): check writes scratch files beside its fixtures.
function(daylight_gpu_tests sfx out)
  set(T "${CMAKE_CURRENT_SOURCE_DIR}/tests")
  file(MAKE_DIRECTORY "${out}")
  add_test(NAME check${sfx} COMMAND check "${T}")
  add_test(NAME cli_smoke${sfx} COMMAND daylight_cli "${T}/box.obj" --lat 41.98 --lon -87.92 --tz -6
           --quantity sunhours --time 06-21T12:00 --out "${out}/smoke.txt")
  add_test(NAME cli_smoke_npy${sfx} COMMAND daylight_cli "${T}/box.obj" --lat 41.98 --lon -87.92 --tz -6
           --quantity sunhours --time 06-21T12:00 --out "${out}/smoke.npy")
  add_test(NAME cli_smoke_clearsky${sfx} COMMAND daylight_cli "${T}/box.obj" --clear-sky --lat 41.98 --lon -87.92
           --quantity radiation --time 06-21T12:00 --out "${out}/smoke_cs.txt")
  add_test(NAME views_smoke${sfx} COMMAND views_cli "${T}/box.obj" --target ground=lawn --reach en17037
           --out "${out}/views_smoke.txt")
  add_test(NAME views_smoke_npy${sfx} COMMAND views_cli "${T}/box.obj" --fov 360 --offset 1.6 --sides both
           --dump-rays "${out}/views_rays.npy" --out "${out}/views_smoke.npy")
  # The C ABI from plain C through the DLL (a static core here would be tested instead), against the two .npy smokes.
  add_test(NAME c_abi${sfx} COMMAND c_abi "${T}" "${out}")
  set_tests_properties(cli_smoke_npy${sfx} views_smoke_npy${sfx} PROPERTIES FIXTURES_SETUP cli_npy${sfx})
  set_tests_properties(c_abi${sfx} PROPERTIES FIXTURES_REQUIRED cli_npy${sfx} TIMEOUT 300)
  set(all check${sfx} cli_smoke${sfx} cli_smoke_npy${sfx} cli_smoke_clearsky${sfx} views_smoke${sfx} views_smoke_npy${sfx} c_abi${sfx})
  set_tests_properties(${all} PROPERTIES RESOURCE_LOCK gpu)
  if(sfx)
    set_tests_properties(${all} PROPERTIES ENVIRONMENT DAYLIGHT_BACKEND=cuda FAIL_REGULAR_EXPRESSION "skip: (no|views)")
  endif()
endfunction()
# Named c_abi.c, not check*.cpp: the glob above would pull it into check.
add_executable(c_abi tests/c_abi.c)
target_link_libraries(c_abi PRIVATE daylight_c)
target_compile_definitions(c_abi PRIVATE _CRT_SECURE_NO_WARNINGS)
target_compile_options(c_abi PRIVATE ${C_WARN})
daylight_gpu_tests("" "${CMAKE_CURRENT_BINARY_DIR}")
if(WITH_OPTIX)
  daylight_gpu_tests(_cuda "${CMAKE_CURRENT_BINARY_DIR}/cuda")
endif()

# examples/ (docs/cpp.md, docs/c-abi.md), built and run only when this is the top-level project: a host that adds this
# repo with add_subdirectory (the app server) gets the libraries without them.
if(PROJECT_IS_TOP_LEVEL)
  add_executable(example_cpp examples/cpp/example.cpp)
  target_link_libraries(example_cpp PRIVATE daylightcore)
  target_compile_options(example_cpp PRIVATE ${CXX_WARN})
  target_link_options(example_cpp PRIVATE ${NO_STATIC_CRT})
  add_executable(example_c examples/c/example.c)
  target_link_libraries(example_c PRIVATE daylight_c)
  target_compile_definitions(example_c PRIVATE _CRT_SECURE_NO_WARNINGS)
  target_compile_options(example_c PRIVATE ${C_WARN})
  add_test(NAME example_cpp COMMAND example_cpp "${CMAKE_CURRENT_SOURCE_DIR}/tests")
  add_test(NAME example_c COMMAND example_c "${CMAKE_CURRENT_SOURCE_DIR}/tests")
endif()

option(DAYLIGHT_USD "USD input for the CLI via bindings/cpp (fetches LightUSD)" OFF)
if(DAYLIGHT_USD)
  add_subdirectory(bindings/cpp)
  target_compile_definitions(daylight_cli PRIVATE DAYLIGHT_USD)
  target_link_libraries(daylight_cli PRIVATE daylight_usd)   # carries the bindings/cpp include dir
  target_compile_definitions(views_cli PRIVATE DAYLIGHT_USD)
  target_link_libraries(views_cli PRIVATE daylight_usd)
  add_test(NAME cli_usd COMMAND daylight_cli "${CMAKE_CURRENT_SOURCE_DIR}/bindings/cpp/box.usda" --lat 41.98 --lon -87.92 --tz -6
           --quantity sunhours --time 06-21T12:00 --out "${CMAKE_CURRENT_BINARY_DIR}/usd_smoke.txt")
endif()

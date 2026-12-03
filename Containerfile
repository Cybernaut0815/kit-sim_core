# SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
# kit-sim_core on Linux: the daylight and views CLIs and libdaylight_c.so. The CUDA ray tracing backend runs wherever
# CUDA does (Podman or Docker on WSL2 included); OptiX is compiled in as well and is used where the host's driver
# brings libnvoptix into the container (README, Deployment), else the tools fall back to CUDA by themselves.
#
#   podman build -t kit-sim-core .
#   podman run --rm --device nvidia.com/gpu=all -v ./models:/data kit-sim-core \
#       daylight /data/site.obj --clear-sky --lat 52.5 --lon 13.4 -o /data/out.npy -v
#
# The tests need a GPU, so they run in the build stage's image, not during the build:
#   podman build --target build -t kit-sim-core-build .
#   podman run --rm --device nvidia.com/gpu=all kit-sim-core-build ctest --preset linux-release
#
# --build-arg OPTIX=OFF leaves OptiX out. With OPTIX=ON the OptiX headers (build time only) come from NVIDIA's
# optix-dev repository; a copy of an SDK's include/ works too (--build-context optix=<SDK dir>, then COPY --from=optix).
ARG CUDA=12.6.3

FROM docker.io/nvidia/cuda:${CUDA}-devel-ubuntu24.04 AS build
ARG OPTIX=ON
ARG OPTIX_DEV_TAG=v9.0.0
RUN apt-get update && apt-get install -y --no-install-recommends cmake ninja-build git ca-certificates locales \
    && locale-gen de_DE.UTF-8 && rm -rf /var/lib/apt/lists/*
RUN if [ "$OPTIX" = ON ]; then git clone --depth 1 --branch "$OPTIX_DEV_TAG" https://github.com/NVIDIA/optix-dev /opt/optix; fi
ENV OptiX_INSTALL_DIR=/opt/optix
WORKDIR /src
COPY . .
# Device code for every GPU generation CUDA 12 knows from Volta on (the OptiX-IR stays compute_75: RTX and newer).
RUN cmake --preset linux -DDAYLIGHT_OPTIX=$OPTIX \
      "-DDAYLIGHT_CUDA_ARCHITECTURES=70-real;75-real;80-real;86-real;89-real;90-real;90-virtual" \
    && cmake --build --preset linux-release

FROM docker.io/nvidia/cuda:${CUDA}-base-ubuntu24.04
COPY --from=build /src/build/RelWithDebInfo/daylight /src/build/RelWithDebInfo/views /usr/local/bin/
COPY --from=build /src/build/RelWithDebInfo/libdaylight_c.so /usr/local/lib/
COPY --from=build /src/src/daylight_c.h /usr/local/include/
# Docker's --gpus mounts the driver's libraries by this list (Podman's CDI spec decides by itself); add `graphics`
# on a host with the full driver to give OptiX its libnvoptix and libnvidia-rtcore.
ENV NVIDIA_DRIVER_CAPABILITIES=compute,utility
WORKDIR /data
CMD ["daylight", "--help"]

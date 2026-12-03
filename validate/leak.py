# SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
"""Leak probe of the ray tracing backends: sensors inside closed, tessellated shells must stay dark.

  uv run python -I leak.py --exe PATH [--sensors 100000] [--backend auto,cuda]

Two shells around 100,000 small sensor triangles at random places and orientations: an icosphere (327,680 triangles,
radius 500 m: no edge along an axis) and a box of 200 x 150 x 90 m with its faces in 1.37 m quads (every edge along an
axis, the leaves' boxes flat). An annual run at sky density 2 sends 5.6e8 rays per shell; a ray that slips between two
triangles lights its sensor, so every value must be exactly 0. Exit 1 when a sensor is lit or a run fails. --backend
lists DAYLIGHT_BACKEND values (auto: OptiX where it starts). Coordinates are far from the origin on purpose (the CLI
recentres the scene)."""
import argparse
import os
import subprocess
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
OUT = HERE / '_out' / 'leak'
BOSTON = HERE / '_dl' / 'epw' / 'USA_MA_Boston-City.WSO_TMY.epw'
C = np.array([812.3, -455.7, 61.9])


def write(path, v, f):
    with open(path, 'w') as fh:
        np.savetxt(fh, v, fmt='v %.9g %.9g %.9g')
        np.savetxt(fh, np.asarray(f) + 1, fmt='f' + ' %d' * len(f[0]))


def icosphere(level, radius):
    t = (1 + 5 ** 0.5) / 2
    v = [(-1, t, 0), (1, t, 0), (-1, -t, 0), (1, -t, 0), (0, -1, t), (0, 1, t), (0, -1, -t), (0, 1, -t), (t, 0, -1), (t, 0, 1), (-t, 0, -1), (-t, 0, 1)]
    f = [(0, 11, 5), (0, 5, 1), (0, 1, 7), (0, 7, 10), (0, 10, 11), (1, 5, 9), (5, 11, 4), (11, 10, 2), (10, 7, 6), (7, 1, 8),
         (3, 9, 4), (3, 4, 2), (3, 2, 6), (3, 6, 8), (3, 8, 9), (4, 9, 5), (2, 4, 11), (6, 2, 10), (8, 6, 7), (9, 8, 1)]
    v = [np.array(p, float) / np.linalg.norm(p) for p in v]
    for _ in range(level):
        mid, nf = {}, []

        def m(a, b):   # the vertex on the sphere between a and b, one per edge
            k = (min(a, b), max(a, b))
            if k not in mid:
                p = v[a] + v[b]
                v.append(p / np.linalg.norm(p))
                mid[k] = len(v) - 1
            return mid[k]
        for a, b, c in f:
            ab, bc, ca = m(a, b), m(b, c), m(c, a)
            nf += [(a, ab, ca), (b, bc, ab), (c, ca, bc), (ab, bc, ca)]
        f = nf
    return np.array(v) * radius + C, f


def box(size, h):
    """A closed box around C: each face a grid of quads of about h (vertices shared within a face, doubled on the box's edges)."""
    v, f, half = [], [], np.asarray(size) / 2
    for ax in range(3):
        a, b = (ax + 1) % 3, (ax + 2) % 3
        na, nb = int(round(2 * half[a] / h)), int(round(2 * half[b] / h))
        ga, gb = np.meshgrid(np.linspace(-half[a], half[a], na + 1), np.linspace(-half[b], half[b], nb + 1), indexing='ij')
        q = (np.arange(na)[:, None] * (nb + 1) + np.arange(nb)[None, :]).ravel()
        for side in (-1, 1):
            p = np.zeros((ga.size, 3))
            p[:, ax], p[:, a], p[:, b] = side * half[ax], ga.ravel(), gb.ravel()
            f += [np.stack([q, q + nb + 1, q + nb + 2, q + 1], axis=1) + sum(len(x) for x in v)]
            v.append(p + C)
    return np.concatenate(v), np.concatenate(f)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--exe', default=str(HERE.parent / 'build' / 'RelWithDebInfo' / 'daylight.exe'))
    ap.add_argument('--sensors', type=int, default=100_000)
    ap.add_argument('--backend', default='auto,cuda')
    a = ap.parse_args()
    if not Path(a.exe).exists() or not BOSTON.exists():
        sys.exit(f'error: {a.exe} or {BOSTON} missing: build the CLI, run setup.py')
    OUT.mkdir(parents=True, exist_ok=True)
    rng, n = np.random.default_rng(7), a.sensors
    p = rng.normal(size=(n, 3))
    p *= (40 * rng.random(n) ** (1 / 3) / np.linalg.norm(p, axis=1))[:, None]   # within 40 m of C: inside both shells
    e = rng.normal(size=(2, n, 3))
    e *= 0.05 / np.linalg.norm(e, axis=2)[:, :, None]
    write(OUT / 'sensors.obj', np.concatenate([p + C, p + C + e[0], p + C + e[1]]), np.arange(n)[:, None] + n * np.arange(3)[None, :])
    write(OUT / 'sphere.obj', *icosphere(7, 500.0))
    write(OUT / 'box.obj', *box((200.0, 150.0, 90.0), 1.37))
    bad = 0
    for backend in a.backend.split(','):
        for shell in ('sphere', 'box'):
            r = subprocess.run([a.exe, str(OUT / 'sensors.obj'), '--context', str(OUT / f'{shell}.obj'), '--no-self-occlude', '--epw', str(BOSTON),
                                '--sky-density', '2', '--quantity', 'radiation,sunhours', '--out', str(OUT / 'out.npy'), '-v'],
                               capture_output=True, text=True, errors='replace', env={**os.environ, 'DAYLIGHT_BACKEND': backend})
            if r.returncode:
                bad += 1
                print(f'FAIL {backend} {shell}: exit {r.returncode}: {r.stderr.strip().splitlines()[-1][:200]}')
                continue
            lit = int((np.load(OUT / 'out.npy') != 0).any(axis=1).sum())
            info = [line.split(': ', 1)[1] for line in r.stderr.splitlines() if 'ray tracing:' in line or 'rays in' in line]
            bad += lit > 0
            print(f'{"ok  " if lit == 0 else "FAIL"} {shell}: {lit} of {n} sensors lit  ({"; ".join(info)})')
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())

# Copyright 2025 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

import os

import numpy as np

# Vector register length in bits.
#
# Supplied by the build as CORALNPU_VLEN (see RVV_VLEN in
# tests/cocotb/build_defs.bzl, which derives both this and the `VLEN_<n>` define
# handed to the RTL from one constant). The default is only for running these
# helpers outside bazel.
#
# This value MUST match the RTL. Nothing checks it, and a mismatch does not fail
# in any obvious way: the tests just drive more elements than the hardware has
# lanes and the surplus comes back wrong, which looks like a corruption bug in
# the vector unit rather than a configuration error.
VLEN = int(os.environ.get("CORALNPU_VLEN", "64"))
VLENB = VLEN // 8

# Widest supported element, in bits. Zve32x/Zve32f => 32.
ELEN = 32

# Maps
DTYPE_TO_SEW = {
    np.uint8: 0b000,
    np.uint16: 0b001,
    np.uint32: 0b010,
}

SEWS = [
    0b000,
    0b001,
    0b010,
]

SEW_TO_BITS = {
    0b000: 8,
    0b001: 16,
    0b010: 32,
}

# vtype.vlmul encoding -> the multiplier it denotes. Fractional LMULs use the
# top half of the encoding space. mf8 (0b101) is deliberately absent: it is only
# legal at SEW=8 and none of these suites exercise it.
LMUL_TO_FRACTION = [
    (0b110, 0.25),
    (0b111, 0.5),
    (0b000, 1),
    (0b001, 2),
    (0b010, 4),
    (0b011, 8),
]


def vlmax(sew, lmul):
    """VLMAX = VLEN * LMUL / SEW, for a vtype sew/vlmul encoding pair."""
    fraction = dict(LMUL_TO_FRACTION)[lmul]
    return int(VLEN * fraction // SEW_TO_BITS[sew])


# Every (vlmul, VLMAX) pair legal at each SEW, smallest LMUL first.
#
# Derived rather than tabulated. The lower bound is the RVV constraint
# LMUL >= SEW/ELEN -- at ELEN=32 that admits mf4 for SEW=8, mf2 for SEW=16 and
# m1 for SEW=32, which is exactly the hand-written table this replaced. At
# VLEN=128 it reproduces that table entry for entry; at VLEN=64 every VLMAX
# halves.
SEW_TO_LMULS_AND_VLMAXS = {
    sew: [
        (lmul, vlmax(sew, lmul))
        for lmul, fraction in LMUL_TO_FRACTION
        if fraction >= SEW_TO_BITS[sew] / ELEN and vlmax(sew, lmul) >= 1
    ]
    for sew in SEWS
}

# EMUL is how many architectural registers a group spans, so fractional LMULs
# all occupy one. Independent of VLEN.
LMUL_TO_EMUL = {
    0b110: 1,
    0b111: 1,
    0b000: 1,
    0b001: 2,
    0b010: 4,
    0b011: 8,
}


def construct_vtype(ma, ta, sew, lmul):
    """Constructs the vtype register."""
    return (ma << 7) | (ta << 6) | (sew << 3) | lmul

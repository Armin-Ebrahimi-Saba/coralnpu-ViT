# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Common generator flags shared between simulation and production targets."""

RVV_CORE_MINI_AXI_COMMON_GEN_FLAGS = [
    "--enableFetchL0=False",
    "--fetchDataBits=128",
    "--lsuDataBits=128",
    "--enableRvv=True",
    "--enableFloat=True",
    "--enableZfbfmin=True",
    "--enableVectorBf16=True",
    "--useAxi",
]

VME_CORE_MINI_AXI_COMMON_GEN_FLAGS = RVV_CORE_MINI_AXI_COMMON_GEN_FLAGS + [
    "--enableVme=True",
]

# Integer-only VME: the configuration the FPGA SoC builds (SoCChiselConfig.scala:
# enableFloat=false, enableVme=true). Without float there is no ZVE32F_ON, so
# Zvt's FP lanes are compiled out and the FP matmul decodes as illegal.
VME_INT_CORE_MINI_AXI_COMMON_GEN_FLAGS = [
    "--enableFetchL0=False",
    "--fetchDataBits=128",
    "--lsuDataBits=128",
    "--enableRvv=True",
    "--enableFloat=False",
    "--enableZfbfmin=False",
    "--enableVectorBf16=False",
    "--enableVme=True",
    # Match the board: single-issue scalar core, no divider.
    "--instructionLanes=1",
    "--enableDvu=False",
    "--lsuMaxVregs=2",
    # Registered branch redirect, as on the board (SoCChiselConfig).
    "--registerBranchRedirect=True",
    "--useAxi",
]

#!/bin/bash
# Copyright 2025 Google LLC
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
#
# Programs the RVLab board (Nexys Video, xc7a200t) over the on-board FT2232H
# using Vivado's hardware manager. Volatile: the bitstream is lost on power
# cycle.

set -eu -o pipefail

usage() {
    echo "Usage:"
    echo "  load_bitstream.sh --bitstream chip_rvlab.bit [options]"
    echo ""
    echo "Options:"
    echo "  -b, --bitstream  Path to bitstream file to load"
    echo "      --device     hw_device name (default: xc7a200t_0)"
    echo "  -h, --help       Display this help message and exit"
    echo ""
    exit 1
}

DEVICE="xc7a200t_0"

while [[ "$#" -gt 0 ]]; do
    case "${1}" in
        -b|--bitstream)
            BITSTREAM_PATH="$2"; shift 2 ;;
        --device)
            DEVICE="$2"; shift 2 ;;
        -h|--help)
            usage ;;
        *)
            echo "Unknown option: $1"; usage ;;
    esac
done

if [[ ! -v BITSTREAM_PATH ]]; then
    echo "[ERROR] specify the bitstream with --bitstream"
    exit 1
fi

if [[ ! -f "${BITSTREAM_PATH}" ]]; then
    echo "[ERROR] bitstream file not found: ${BITSTREAM_PATH}"
    exit 1
fi

if ! command -v vivado > /dev/null; then
    echo "[ERROR] vivado not found on PATH"
    exit 1
fi

BITSTREAM_ABS=$(readlink -f "${BITSTREAM_PATH}")
TCL=$(mktemp --suffix=.tcl)
trap 'rm -f "${TCL}"' EXIT

cat > "${TCL}" <<EOF
open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target
set device [get_hw_devices ${DEVICE}]
current_hw_device \$device
refresh_hw_device -update_hw_probes false \$device
set_property PROGRAM.FILE {${BITSTREAM_ABS}} \$device
program_hw_devices \$device
close_hw_manager
EOF

vivado -mode batch -nojournal -nolog -source "${TCL}"

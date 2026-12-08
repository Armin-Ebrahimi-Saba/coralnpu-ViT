#!/bin/bash
# One board run of the engine: program the FPGA, load weights/image/program
# (and a graph for MiDaS/YuNet), wait for the program to finish, then save
# the console log and the int16 result.
#   ./run_model.sh <name> <weights.bin> <image.dav2img> <n_outputs> [graph.bin] [elf]
# Needs PROG_TCL (Vivado programming script, hw target *B) in the environment.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); cd "$HERE"
NAME=$1 BLOB=$2 IMG=$3 NOUT=$4 GRAPH=${5:-} ELF=${6:-$HERE/out/dav2.elf}
OUTD=$HERE/results/$NAME; mkdir -p "$OUTD"
VIV=${VIVADO:-/home/armin/bin/Vivado/2022.2/bin/vivado}
(cd "$(dirname "$PROG_TCL")" && timeout 300 "$VIV" -mode batch -nojournal -nolog -source "$PROG_TCL" | grep -E "DONE=|ERROR")
G=""
if [ -n "$GRAPH" ]; then
  # the debug system bus writes whole words only: pad to a multiple of 4
  cp "$GRAPH" "$OUTD/graph.bin"
  truncate -s $(( ($(stat -c %s "$GRAPH") + 3) / 4 * 4 )) "$OUTD/graph.bin"
  G="set GRAPH $OUTD/graph.bin;"
fi
timeout 900 openocd -f coralnpu_ocd.cfg -f dmi_lib.tcl -c "$G set BLOB $BLOB; set IMG $IMG; set ELF $ELF" \
  -f run_dav2.tcl 2>&1 | grep -E "ddr|LOAD|STARTED|Error" | tee "$OUTD/load.txt"
start=$(date +%s)
while :; do
  sleep 30
  s=$(timeout 120 openocd -f coralnpu_ocd.cfg -f dmi_lib.tcl -f log_dav2.tcl 2>&1 | grep STATUS | awk '{print $2}')
  echo "$(date +%T) state=$s"
  case "$s" in 0xd0dec0de|0xdead*|0xe117*) break;; esac
  [ $(( $(date +%s) - start )) -gt ${RUN_TIMEOUT:-5400} ] && { echo TIMEOUT; break; }
done
timeout 600 openocd -f coralnpu_ocd.cfg -f dmi_lib.tcl -c "set DDR 1" -f log_dav2.tcl 2>&1 | sed -n '/STATUS/,/LOG_END/p' > "$OUTD/log.txt"
t0=$(date +%s.%N)
timeout 900 openocd -f coralnpu_ocd.cfg -f dmi_lib.tcl -c "set OUT $OUTD/result.hex; set NWORDS $(( 2 + (NOUT + 1) / 2 ))" -f read_result.tcl 2>&1 | grep RESULT
echo "result read: $(echo "$(date +%s.%N) - $t0" | bc) s" | tee "$OUTD/result_time.txt"

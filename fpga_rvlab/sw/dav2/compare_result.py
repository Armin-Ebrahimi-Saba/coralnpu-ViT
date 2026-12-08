"""Compare the board's DAv2 result with the host build and the float reference.

usage: python3 -I compare_result.py <result.hex> <host_depth.f32> [ref_depth.npy]
"""
import sys
import numpy as np

words = [int(l, 16) for l in open(sys.argv[1]) if l.strip()]
m, sh = np.int32(np.uint32(words[0])), np.int32(np.uint32(words[1]))
raw = np.array(words[2:], dtype=np.uint32)
q = np.empty(raw.size * 2, dtype=np.int16)
q[0::2] = (raw & 0xFFFF).astype(np.uint16).view(np.int16)
q[1::2] = (raw >> 16).astype(np.uint16).view(np.int16)
host = np.fromfile(sys.argv[2], dtype=np.float32)
q = q[:host.size]
board = (q.astype(np.float64) * np.ldexp(float(m), -int(sh))).astype(np.float32)
print(f"scale m={m} sh={sh}; {host.size} outputs")
print(f"board vs host: {int(np.sum(board.view(np.uint32) != host.view(np.uint32)))} values differ"
      f" (max |diff| {float(np.max(np.abs(board - host))):.3g})")
if len(sys.argv) > 3:
    ref = np.load(sys.argv[3]).ravel()
    d = board - ref
    print(f"board vs float reference: MAE {np.abs(d).mean():.5f} RMSE {np.sqrt((d ** 2).mean()):.5f}"
          f" (reference range {ref.min():.3f}..{ref.max():.3f}), corr {np.corrcoef(board, ref)[0, 1]:.6f}")
board.tofile(sys.argv[1] + ".f32")

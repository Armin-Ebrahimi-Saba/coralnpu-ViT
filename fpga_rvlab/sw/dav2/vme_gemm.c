/* int16 x int8 -> int32 GEMM on the CoralNPU Zvt matrix engine (VME).
 *
 *   acc[m*N + n] = sum_k a[n*a_stride + k] * w[m*w_stride + k]
 *
 * Bit-identical to the engine's scalar kernel (dav2_qgemm_ref), so the rest
 * of the engine cannot tell which one ran.
 *
 * The VME at VLEN=64 has TE = 8 and, with NUM_MT = 4, a single int32
 * accumulator tile (mt0). Its integer matmul is int8(A) x uint8(B) only
 * (vtmms; signed B is not reachable), C[i][j] += sum_r A[r][i] * B[r][j]
 * over tk <= 3 rows per instruction. So:
 *   A = weights, k-major panels of 8 output channels (signed int8 as is);
 *   B = activation bytes, k-major panels of 8 rows, unsigned:
 *       lo = a & 0xff,  hi = (a >> 8) + 128,  a = 256*(hi - 128) + lo
 *   sum w*a = 256 * (H - 128 * sum_k w) + L,   H = sum w*hi, L = sum w*lo
 * computed mod 2^32, which is exact because the true sum fits in int32.
 * Two passes (H, L) per 8x8 output tile, each read out of mt0.
 *
 * Weights that live in the blob are packed once, on first use, into a cache
 * in DDR3 (a model-load step: the second frame runs with every panel
 * ready). Weights computed at run time are packed per call.
 *
 * Memory: activation panels in DTCM (dav2_scratch, 32 KB: 16 bytes per k
 * per 8-row group); the current weight panel in SRAM. K beyond what fits is
 * split, the later slices accumulating into acc. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "vme.h"
#include "dav2.h"

#define BLOB_LO      0x80000000u
#define BLOB_HI      0x81D00000u    /* GRAPH_ADDR: the blob ends below */
#define WCACHE_LO    0x88000000u
#define WCACHE_HI    0x8C000000u
#define WTMP_ADDR    0x8C000000u    /* per-call packing of run-time weights */
#define DTCM_BYTES   (DAV2_SCRATCH_ELEMS * 2)
#define KMAX         1152           /* 16*KMAX <= DTCM_BYTES, multiple of 3; also sizes the SRAM panels */

typedef struct {
    const int8_t *w;
    int ws, K, M;
    int8_t *panel;     /* [Mp/8][Kp][8] */
    int32_t *wsum;     /* [Mp] */
} wce_t;

static wce_t wc[256];
static int nwc;
static uint32_t wc_top = WCACHE_LO;
static int wc_full_warned;

static int8_t wpan[8 * KMAX] __attribute__((aligned(16)));     /* SRAM */
static int8_t wstage[8 * KMAX] __attribute__((aligned(16)));
static int32_t Hb[TE * TE] __attribute__((aligned(16)));
static int32_t Lb[TE * TE] __attribute__((aligned(16)));

/* counters, printed by dav2_vme_report() */
uint64_t vme_cyc_wpack, vme_cyc_apack, vme_cyc_mm, vme_cyc_out, vme_cyc_wcopy;
uint64_t vme_macs, vme_calls;
static inline uint32_t mcyc(void) { uint32_t t; __asm__ volatile("csrr %0, mcycle" : "=r"(t)); return t; }

static inline int kpad(int K) { return (K + 2) / 3 * 3; }

/* Copy n bytes with 16-byte vector accesses (e8, LMUL 2 = 2 vregs, the
 * board LSU's limit). One DDR3 access per 16 bytes instead of per 4. Uses
 * v24/v25, which the VME helpers leave alone; the next tile_pass resets
 * vtype. */
static inline void vcopy8(void *dst, const void *src, int n)
{
    int8_t *d = (int8_t *)dst;
    const int8_t *s = (const int8_t *)src;
    while (n > 0) {
        size_t vl;
        __asm__ volatile("vsetvli %0, %1, e8, m2, ta, ma" : "=r"(vl) : "r"(n));
        __asm__ volatile("vle8.v v24, (%0)\n\tvse8.v v24, (%1)" :: "r"(s), "r"(d) : "v24", "v25", "memory");
        s += vl; d += vl; n -= (int)vl;
    }
}

/* Pack w (M x K, row stride ws) into k-major 8-channel panels at dst, with
 * the per-channel sums. Staged through SRAM: byte stores to DDR3 are slow. */
static void pack_weights(const int8_t *w, int ws, int K, int M, int8_t *dst, int32_t *wsum)
{
    const int Kp = kpad(K), Mp = (M + 7) & ~7;
    const int words = ((((uintptr_t)w | (uintptr_t)ws) & 3) == 0) && (K % 4 == 0);
    for (int mb = 0; mb < Mp / 8; mb++) {
        memset(wstage, 0, (size_t)Kp * 8);
        for (int i = 0; i < 8; i++) {
            const int m = mb * 8 + i;
            int32_t s = 0;
            if (m < M) {
                const int8_t *row = w + (size_t)m * ws;
                if (words) {
                    const uint32_t *r32 = (const uint32_t *)row;
                    for (int k = 0; k < K; k += 4) {
                        uint32_t v = r32[k >> 2];
                        int8_t b0 = (int8_t)v, b1 = (int8_t)(v >> 8), b2 = (int8_t)(v >> 16), b3 = (int8_t)(v >> 24);
                        wstage[(k + 0) * 8 + i] = b0;
                        wstage[(k + 1) * 8 + i] = b1;
                        wstage[(k + 2) * 8 + i] = b2;
                        wstage[(k + 3) * 8 + i] = b3;
                        s += b0 + b1 + b2 + b3;
                    }
                } else {
                    for (int k = 0; k < K; k++) {
                        int8_t b = row[k];
                        wstage[k * 8 + i] = b;
                        s += b;
                    }
                }
            }
            wsum[m] = s;
        }
        uint32_t *d = (uint32_t *)(dst + (size_t)mb * Kp * 8);
        const uint32_t *src = (const uint32_t *)wstage;
        for (int x = 0; x < Kp * 2; x++) d[x] = src[x];
    }
}

static wce_t *get_panels(const int8_t *w, int ws, int K, int M)
{
    for (int i = 0; i < nwc; i++)
        if (wc[i].w == w && wc[i].ws == ws && wc[i].K == K && wc[i].M == M) return &wc[i];
    static wce_t tmp;
    const int Kp = kpad(K), Mp = (M + 7) & ~7;
    const uint32_t bytes = ((uint32_t)Mp * Kp + 15u) & ~15u, sbytes = (uint32_t)Mp * 4u;
    const uint32_t wa = (uint32_t)(uintptr_t)w;
    wce_t *e = &tmp;
    uint32_t base = WTMP_ADDR;
    if (wa >= BLOB_LO && wa < BLOB_HI && nwc < (int)(sizeof wc / sizeof wc[0]) &&
        wc_top + bytes + sbytes <= WCACHE_HI) {
        e = &wc[nwc++];
        base = wc_top;
        wc_top += bytes + sbytes;
    } else if (wa >= BLOB_LO && wa < BLOB_HI && !wc_full_warned) {
        wc_full_warned = 1;
        printf("vme: weight cache full, packing per call\n");
    }
    e->w = w; e->ws = ws; e->K = K; e->M = M;
    e->panel = (int8_t *)base;
    e->wsum = (int32_t *)(base + bytes);
    uint32_t t = mcyc();
    pack_weights(w, ws, K, M, e->panel, e->wsum);
    vme_cyc_wpack += mcyc() - t;
    return e;
}

/* Pack rows n0 .. n0+8*groups-1 of a (K columns) into lo/hi panels
 * [g][Kp][8]. Rows past N and columns past K are left as they are: the
 * matching weights are zero, or the outputs are discarded. */
static void pack_acts(const int16_t *a, int as, int n0, int groups, int N, int K, int Kp,
                      uint8_t *lo, uint8_t *hi)
{
    const int words = ((((uintptr_t)a | ((uintptr_t)as * 2u)) & 3) == 0) && (K % 2 == 0);
    for (int g = 0; g < groups; g++) {
        for (int j = 0; j < 8; j++) {
            const int n = n0 + g * 8 + j;
            if (n >= N) break;
            const int16_t *row = a + (size_t)n * as;
            uint8_t *l = lo + (size_t)g * Kp * 8 + j, *h = hi + (size_t)g * Kp * 8 + j;
            if (words) {
                const uint32_t *r32 = (const uint32_t *)row;
                for (int k = 0; k < K; k += 2) {
                    uint32_t v = r32[k >> 1];
                    l[k * 8] = (uint8_t)v;
                    h[k * 8] = (uint8_t)(((int32_t)(int16_t)v >> 8) + 128);
                    l[k * 8 + 8] = (uint8_t)(v >> 16);
                    h[k * 8 + 8] = (uint8_t)(((int32_t)v >> 24) + 128);
                }
            } else {
                for (int k = 0; k < K; k++) {
                    int16_t v = row[k];
                    l[k * 8] = (uint8_t)v;
                    h[k * 8] = (uint8_t)((v >> 8) + 128);
                }
            }
        }
    }
}

static inline void tile_pass(const int8_t *wp, const uint8_t *bp, int Kp, int32_t *out)
{
    vme_cfg_moves();
    vme_zero0();
    vme_cfg_mm(3);
    for (int k = 0; k < Kp; k += 3) vme_step3(wp + k * 8, bp + k * 8);
    vme_cfg_moves();
    for (int i = 0; i < TE; i++) vme_store_row((uint32_t)i, out + i * TE);
}

static void gemm_core(const int16_t *a, int as, const int8_t *w, int ws, int32_t *acc,
                      int N, int K, int M, int accumulate)
{
    const int Kp = kpad(K), Mp = (M + 7) & ~7;
    wce_t *e = get_panels(w, ws, K, M);
    int G = DTCM_BYTES / (16 * Kp);
    if (G > (N + 7) / 8) G = (N + 7) / 8;
    uint8_t *lo = (uint8_t *)dav2_scratch;
    uint8_t *hi = lo + (size_t)G * Kp * 8;
    for (int n0 = 0; n0 < N; n0 += 8 * G) {
        int groups = (N - n0 + 7) / 8;
        if (groups > G) groups = G;
        uint32_t t = mcyc();
        pack_acts(a, as, n0, groups, N, K, Kp, lo, hi);
        vme_cyc_apack += mcyc() - t;
        for (int mb = 0; mb < Mp / 8; mb++) {
            t = mcyc();
            vcopy8(wpan, e->panel + (size_t)mb * Kp * 8, Kp * 8);
            uint32_t t1 = mcyc();
            vme_cyc_wcopy += t1 - t;
            for (int g = 0; g < groups; g++) {
                uint32_t t2 = mcyc();
                tile_pass(wpan, hi + (size_t)g * Kp * 8, Kp, Hb);
                tile_pass(wpan, lo + (size_t)g * Kp * 8, Kp, Lb);
                uint32_t t3 = mcyc();
                vme_cyc_mm += t3 - t2;
                for (int i = 0; i < 8; i++) {
                    const int m = mb * 8 + i;
                    if (m >= M) break;
                    const uint32_t c = 128u * (uint32_t)e->wsum[m];
                    int32_t *dst = acc + (size_t)m * N + n0 + g * 8;
                    const int nv = (N - n0 - g * 8) < 8 ? (N - n0 - g * 8) : 8;
                    for (int j = 0; j < nv; j++) {
                        uint32_t v = (((uint32_t)Hb[i * 8 + j] - c) << 8) + (uint32_t)Lb[i * 8 + j];
                        dst[j] = (int32_t)(accumulate ? (uint32_t)dst[j] + v : v);
                    }
                }
                vme_cyc_out += mcyc() - t3;
            }
        }
    }
}


#ifdef DAV2_VME_CHECK
/* Sampled check of every call against the scalar definition. */
uint32_t vme_chk_calls, vme_chk_bad;
static void vme_check(const char *what, const int16_t *a, int as, const void *wv, int ws, int w16,
                      int wsh, const int32_t *acc, int N, int K, int M)
{
    static uint32_t x = 1;
    int bad = 0;
    vme_chk_calls++;
    for (int t = 0; t < 48; t++) {
        x = x * 1103515245u + 12345u;
        int m = (int)((x >> 8) % (uint32_t)M);
        x = x * 1103515245u + 12345u;
        int n = (int)((x >> 8) % (uint32_t)N);
        if (t == 0) { m = M - 1; n = N - 1; }
        int32_t r = 0;
        for (int k = 0; k < K; k++) {
            int32_t wk = w16 ? ((int32_t)((const int16_t *)wv)[(size_t)m * ws + k] >> wsh)
                             : (int32_t)((const int8_t *)wv)[(size_t)m * ws + k];
            r += (int32_t)a[(size_t)n * as + k] * wk;
        }
        if (acc[(size_t)m * N + n] != r) {
            if (bad == 0)
                printf("VME CHECK %s N=%d K=%d M=%d as=%d ws=%d wsh=%d: acc[%d][%d]=%ld exp %ld a=%p w=%p\n",
                       what, N, K, M, as, ws, wsh, m, n, (long)acc[(size_t)m * N + n], (long)r,
                       (const void *)a, wv);
            bad++;
        }
    }
    if (bad) vme_chk_bad++;
}
#endif

void dav2_vme_gemm(const int16_t *a, int a_stride, const int8_t *w, int w_stride,
                   int32_t *acc, int N, int K, int M)
{
    if (N <= 0 || M <= 0) return;
    vme_calls++;
    vme_macs += (uint64_t)N * K * M;
    if (K <= 0) {
        for (int m = 0; m < M; m++) for (int n = 0; n < N; n++) acc[(size_t)m * N + n] = 0;
        return;
    }
    /* split K so that a slice's activation panels fit in DTCM */
    const int slices = (K + KMAX - 1) / KMAX;
    const int ks = (K + slices - 1) / slices;
    for (int k0 = 0, s = 0; k0 < K; k0 += ks, s++) {
        const int kn = (K - k0) < ks ? (K - k0) : ks;
        gemm_core(a + k0, a_stride, w + k0, w_stride, acc, N, kn, M, s > 0);
    }
#ifdef DAV2_VME_CHECK
    vme_check("gemm8", a, a_stride, w, w_stride, 0, 0, acc, N, K, M);
#endif
}

extern uint64_t vme_cyc_g16, vme_macs16;
void dav2_vme_report(void)
{
#ifdef DAV2_VME_CHECK
    extern uint32_t vme_chk_calls, vme_chk_bad;
    printf("VME CHECK: %lu calls checked, %lu with mismatches\n", (unsigned long)vme_chk_calls, (unsigned long)vme_chk_bad);
#endif
    printf("vme gemm: %lu calls, %lu.%03lu GMAC; kcycles: matmul %lu, act pack %lu, "
           "weight copy %lu, output %lu, weight pack %lu; %d panels %lu KB\n"
           "vme gemm16: %lu.%03lu GMAC, %lu kcycles\n",
           (unsigned long)vme_calls, (unsigned long)(vme_macs / 1000000000ull),
           (unsigned long)(vme_macs / 1000000ull % 1000ull),
           (unsigned long)(vme_cyc_mm / 1000u), (unsigned long)(vme_cyc_apack / 1000u),
           (unsigned long)(vme_cyc_wcopy / 1000u), (unsigned long)(vme_cyc_out / 1000u),
           (unsigned long)(vme_cyc_wpack / 1000u), nwc,
           (unsigned long)((wc_top - WCACHE_LO) / 1024u),
           (unsigned long)(vme_macs16 / 1000000000ull), (unsigned long)(vme_macs16 / 1000000ull % 1000ull),
           (unsigned long)(vme_cyc_g16 / 1000u));
}

void dav2_vme_reset_counters(void)
{
    vme_cyc_wpack = vme_cyc_apack = vme_cyc_mm = vme_cyc_out = vme_cyc_wcopy = 0;
    vme_macs = vme_calls = 0;
    vme_cyc_g16 = vme_macs16 = 0;
}

/* ---- int16 x int16 (the attention's score and context GEMMs) ----------
 *
 *   acc[m*N + n] = sum_k a[n*as + k] * (w[m*ws + k] >> wsh)
 * and, if st, st[2m] / st[2m+1] = max / min over n of acc[m][n].
 *
 * The weight is split too: w = 256*wh + (wl - 128) + 128 with wh = w >> 8
 * and wl - 128 both signed int8, so
 *   sum w*a = 256 * sum wh*a + sum (wl-128)*a + 128 * sum_k a
 * and each sum over int8 x int16 is the two-pass product above: four VME
 * passes per tile. Returns 0 (caller computes on the CPU) for shapes whose
 * packed weights or row sums do not fit the static buffers. */
static int32_t rowsum[256];
static int32_t Hb2[TE * TE] __attribute__((aligned(16)));
static int32_t Lb2[TE * TE] __attribute__((aligned(16)));
uint64_t vme_cyc_g16;
uint64_t vme_macs16;

int dav2_vme_gemm16(const int16_t *a, int as, const int16_t *w, int ws, int wsh,
                    int32_t *acc, int N, int K, int M, int32_t *st)
{
    const int Kp = kpad(K), Mp = (M + 7) & ~7;
    if (N <= 0 || M <= 0 || K <= 0 || N > (int)(sizeof rowsum / sizeof rowsum[0]) ||
        16 * Kp > (int)sizeof wstage || Mp > (int)(sizeof rowsum / sizeof rowsum[0]) ||
        16 * Kp > DTCM_BYTES)
        return 0;
    uint32_t t0 = mcyc();
    vme_calls++;
    vme_macs16 += (uint64_t)N * K * M;
    /* Weights -> wh panels then wl panels in wstage, as many 8-channel
     * blocks per batch as fit; the activations are packed again per batch
     * (for the attention shapes that is one or two batches). */
    static int32_t wsh_sum[256], wsl_sum[256];
    const int MB = (int)sizeof wstage / (16 * Kp);       /* m-blocks per batch */
    int G = DTCM_BYTES / (16 * Kp);
    if (G > (N + 7) / 8) G = (N + 7) / 8;
    uint8_t *lo = (uint8_t *)dav2_scratch, *hi = lo + (size_t)G * Kp * 8;
    if (st) for (int m = 0; m < M; m++) { st[2 * m] = -2147483647 - 1; st[2 * m + 1] = 2147483647; }
    for (int mb0 = 0; mb0 < Mp / 8; mb0 += MB) {
        const int nmb = (Mp / 8 - mb0) < MB ? (Mp / 8 - mb0) : MB;
        int8_t *ph = wstage, *pl = wstage + (size_t)nmb * 8 * Kp;
        memset(wstage, 0, (size_t)2 * nmb * 8 * Kp);
        for (int mi = 0; mi < nmb * 8; mi++) {
            const int m = mb0 * 8 + mi;
            if (m >= M) { wsh_sum[m] = wsl_sum[m] = 0; continue; }
            const int16_t *row = w + (size_t)m * ws;
            int8_t *dh = ph + (size_t)(mi >> 3) * Kp * 8 + (mi & 7);
            int8_t *dl = pl + (size_t)(mi >> 3) * Kp * 8 + (mi & 7);
            int32_t sh_ = 0, sl_ = 0;
            for (int k = 0; k < K; k++) {
                int32_t v = (int32_t)row[k] >> wsh;
                int8_t hb = (int8_t)(v >> 8), lb = (int8_t)((v & 0xff) - 128);
                dh[k * 8] = hb; dl[k * 8] = lb;
                sh_ += hb; sl_ += lb;
            }
            wsh_sum[m] = sh_; wsl_sum[m] = sl_;
        }
        for (int n0 = 0; n0 < N; n0 += 8 * G) {
            int groups = (N - n0 + 7) / 8;
            if (groups > G) groups = G;
            pack_acts(a, as, n0, groups, N, K, Kp, lo, hi);
            for (int n = n0; n < n0 + groups * 8 && n < N; n++) {
                const int16_t *r = a + (size_t)n * as;
                int32_t s = 0;
                for (int k = 0; k < K; k++) s += r[k];
                rowsum[n] = s;
            }
            for (int mbl = 0; mbl < nmb; mbl++) {
                const int mb = mb0 + mbl;
                const int8_t *wh = ph + (size_t)mbl * Kp * 8, *wl = pl + (size_t)mbl * Kp * 8;
                for (int g = 0; g < groups; g++) {
                    const uint8_t *bh = hi + (size_t)g * Kp * 8, *bl = lo + (size_t)g * Kp * 8;
                    tile_pass(wh, bh, Kp, Hb);
                    tile_pass(wh, bl, Kp, Lb);
                    tile_pass(wl, bh, Kp, Hb2);
                    tile_pass(wl, bl, Kp, Lb2);
                    for (int i = 0; i < 8; i++) {
                        const int m = mb * 8 + i;
                        if (m >= M) break;
                        const uint32_t ch = 128u * (uint32_t)wsh_sum[m], cl = 128u * (uint32_t)wsl_sum[m];
                        int32_t *dst = acc + (size_t)m * N + n0 + g * 8;
                        const int nv = (N - n0 - g * 8) < 8 ? (N - n0 - g * 8) : 8;
                        int32_t mx = st ? st[2 * m] : 0, mn = st ? st[2 * m + 1] : 0;
                        for (int j = 0; j < nv; j++) {
                            const int x = i * 8 + j;
                            uint32_t sh8 = (((uint32_t)Hb[x] - ch) << 8) + (uint32_t)Lb[x];
                            uint32_t sl8 = (((uint32_t)Hb2[x] - cl) << 8) + (uint32_t)Lb2[x];
                            int32_t v = (int32_t)((sh8 << 8) + sl8 + 128u * (uint32_t)rowsum[n0 + g * 8 + j]);
                            dst[j] = v;
                            if (v > mx) mx = v;
                            if (v < mn) mn = v;
                        }
                        if (st) { st[2 * m] = mx; st[2 * m + 1] = mn; }
                    }
                }
            }
        }
    }
    vme_cyc_g16 += mcyc() - t0;
#ifdef DAV2_VME_CHECK
    vme_check("gemm16", a, as, w, ws, 1, wsh, acc, N, K, M);
    if (st) {
        for (int m = 0; m < M; m++) {
            int32_t mx = -2147483647 - 1, mn = 2147483647;
            for (int n = 0; n < N; n++) { int32_t v = acc[(size_t)m * N + n]; if (v > mx) mx = v; if (v < mn) mn = v; }
            if (st[2 * m] != mx || st[2 * m + 1] != mn) { printf("VME CHECK gemm16 stats m=%d\n", m); vme_chk_bad++; break; }
        }
    }
#endif
    return 1;
}

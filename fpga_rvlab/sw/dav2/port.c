/* DAv2 engine on CoralNPU (Nexys Video, //fpga_rvlab): board support.
 *
 * The engine sources are the rvlab project's (~/Public/rvlab/src/sw/project),
 * built with DAV2_NO_ACCEL so the GEMM runs on this core.
 *
 * The host (run_dav2.tcl) loads the weight blob and the image into DDR3 over
 * JTAG system-bus before it releases the core, so there is no handshake: the
 * program runs one frame, leaves the result in DDR3 and stops.
 *
 * Output goes to UART0 (FT2232 channel B, 115200 8N1) and is mirrored into a
 * 2 KB ring in SRAM (polled over JTAG while running) and a 60 KB ring in
 * DDR3 (read over JTAG once the program has stopped).
 *
 * This core has no divider (enableDvu = false). Our code is built with
 * -mno-div; the libgcc/newlib multilib still has DIV/REM instructions, which
 * trap as illegal and are emulated in port_trap(). */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <errno.h>

#include "dav2.h"
#include "dav2_blob_config.h"
#include "dav2_graph.h"

#define GRAPH_ADDR   0x81D00000u   /* a graph file (MiDaS, YuNet) or a zero word */

// Must match the bitstream's clk_main (UART baud and timings derive from it):
// 18 MHz for bit/chip_rvlab_18mhz.bit; build with -DCLK_HZ=35000000u for the 35 MHz build.
#ifndef CLK_HZ
#define CLK_HZ       18000000u
#endif
#define UART0        0x40000000u
#define BLOB_ADDR    0x80000000u
#define IMAGE_ADDR   0x81E00000u
#define STATUS_ADDR  0x81F00000u
#define LOG_ADDR     0x81F01000u
#define LOG_SIZE     0x0000F000u
#define RESULT_ADDR  0x81F10000u
#define ARENA_ADDR   0x82000000u
#define ARENA_SIZE   (64u << 20)
#define HEAP_ADDR    0x86000000u
#define HEAP_SIZE    (16u << 20)

#define REG32(a) (*(volatile uint32_t *)(uintptr_t)(a))

/* Status block, read by the host over JTAG. */
enum {
    ST_STATE = 0,     /* see ST_* below */
    ST_CYC_LO, ST_CYC_HI,   /* inference cycles */
    ST_MEPC, ST_MCAUSE, ST_MTVAL,
    ST_DIVTRAPS,
    ST_LOGPOS,        /* bytes written into the log ring */
    ST_PROGRESS,      /* dav2_progress() calls */
    ST_RESULT_N,      /* int16 outputs at RESULT_ADDR + 8 */
    ST_F1_CYC,        /* frame 1 cycles (includes weight packing) */
    ST_N
};
#define STATE_BOOT   0xB0070001u
#define STATE_RUN    0xB0070002u
#define STATE_DONE   0xD0DEC0DEu
#define STATE_FATAL  0xDEAD0000u   /* | mcause */
#define STATE_EXIT   0xE1170000u   /* | exit code */

/* In SRAM (.hostio, 0x2003F7C0): status words then a 2 KB console ring. */
struct hostio { uint32_t st[16]; char ring[2048]; };
static struct hostio hostio __attribute__((section(".hostio"), used));
volatile uint32_t *const st = hostio.st;
#define RING_SIZE 2048u

/* ------------------------------------------------------------- console */

void uart_init(void)
{
    const uint32_t nco = (uint32_t)(((uint64_t)115200 << 20) / CLK_HZ);
    REG32(UART0 + 0x10) = (nco << 16) | 3u;
}

static void con_putc(char c)
{
    while (REG32(UART0 + 0x14) & 1u)
        ;
    REG32(UART0 + 0x1c) = (uint8_t)c;
    uint32_t p = st[ST_LOGPOS];
    ((volatile char *)LOG_ADDR)[p % LOG_SIZE] = c;
    ((volatile char *)hostio.ring)[p % RING_SIZE] = c;
    st[ST_LOGPOS] = p + 1;
}

static void con_puts(const char *s) { while (*s) con_putc(*s++); }

static void con_hex(uint32_t v)
{
    for (int i = 7; i >= 0; i--) con_putc("0123456789abcdef"[(v >> (4 * i)) & 15]);
}

int _write(int fd, const char *buf, int n)
{
    (void)fd;
    for (int i = 0; i < n; i++) {
        if (buf[i] == '\n') con_putc('\r');
        con_putc(buf[i]);
    }
    return n;
}

void *_sbrk(ptrdiff_t incr)
{
    static uint32_t brk = HEAP_ADDR;
    if (brk + (uint32_t)incr > HEAP_ADDR + HEAP_SIZE) { errno = ENOMEM; return (void *)-1; }
    uint32_t old = brk;
    brk += (uint32_t)incr;
    return (void *)old;
}

int _close(int fd) { (void)fd; return -1; }
int _fstat(int fd, struct stat *s) { (void)fd; s->st_mode = S_IFCHR; return 0; }
int _isatty(int fd) { (void)fd; return 1; }
int _lseek(int fd, int off, int w) { (void)fd; (void)off; (void)w; return 0; }
int _read(int fd, char *b, int n) { (void)fd; (void)b; (void)n; return 0; }
int _getpid(void) { return 1; }
int _kill(int pid, int sig) { (void)pid; (void)sig; errno = EINVAL; return -1; }

void port_exit(int code)
{
    fflush(stdout);
    st[ST_STATE] = STATE_EXIT | ((uint32_t)code & 0xffffu);
    for (;;) __asm__ volatile("wfi");
}

void _exit(int code) { port_exit(code); }

/* -------------------------------------------------------------- division */

/* Shift-subtract division, so that -mno-div code never needs a DIV. These
 * replace the libgcc routines of the same name, which the rv32im multilib
 * implements with the DIV instruction this core lacks. */
static uint32_t udivmod32(uint32_t n, uint32_t d, uint32_t *rem)
{
    if (d == 0) { *rem = n; return 0xffffffffu; }
    uint32_t q = 0, r = 0;
    for (int i = 31; i >= 0; i--) {
        /* r < d before the shift, so 2r+1 can exceed 32 bits when d has its
         * top bit set (libgcc's 64-bit division normalises divisors that
         * way); the carry then means r >= d for certain. */
        const uint32_t carry = r >> 31;
        r = (r << 1) | ((n >> i) & 1u);
        if (carry || r >= d) { r -= d; q |= 1u << i; }
    }
    *rem = r;
    return q;
}

uint32_t __udivsi3(uint32_t n, uint32_t d) { uint32_t r; return udivmod32(n, d, &r); }
uint32_t __umodsi3(uint32_t n, uint32_t d) { uint32_t r; udivmod32(n, d, &r); return r; }
int32_t __divsi3(int32_t n, int32_t d)
{
    if (d == 0) return -1;
    if (n == INT32_MIN && d == -1) return INT32_MIN;
    uint32_t r, q = udivmod32(n < 0 ? -(uint32_t)n : (uint32_t)n,
                               d < 0 ? -(uint32_t)d : (uint32_t)d, &r);
    return ((n < 0) != (d < 0)) ? -(int32_t)q : (int32_t)q;
}
int32_t __modsi3(int32_t n, int32_t d)
{
    if (d == 0) return n;
    if (n == INT32_MIN && d == -1) return 0;
    uint32_t r;
    udivmod32(n < 0 ? -(uint32_t)n : (uint32_t)n, d < 0 ? -(uint32_t)d : (uint32_t)d, &r);
    return n < 0 ? -(int32_t)r : (int32_t)r;
}

/* Illegal-instruction handler: emulate DIV, DIVU, REM, REMU (RV32M,
 * opcode 0x33, funct7 1, funct3 4..7) with RISC-V semantics. Anything else
 * is fatal and reported. */
void port_trap(uint32_t *x)
{
    uint32_t mcause, mepc, mtval;
    __asm__ volatile("csrr %0, mcause" : "=r"(mcause));
    __asm__ volatile("csrr %0, mepc" : "=r"(mepc));
    __asm__ volatile("csrr %0, mtval" : "=r"(mtval));
    if (mcause == 2) {
        uint32_t insn = *(volatile uint32_t *)mepc;
        uint32_t f3 = (insn >> 12) & 7, rd = (insn >> 7) & 31;
        if ((insn & 0x7f) == 0x33 && (insn >> 25) == 1 && f3 >= 4) {
            uint32_t a = x[(insn >> 15) & 31], b = x[(insn >> 20) & 31], v;
            switch (f3) {
            case 4: v = (uint32_t)__divsi3((int32_t)a, (int32_t)b); break;
            case 5: v = __udivsi3(a, b); break;
            case 6: v = (uint32_t)__modsi3((int32_t)a, (int32_t)b); break;
            default: v = __umodsi3(a, b); break;
            }
            if (rd) x[rd] = v;
            st[ST_DIVTRAPS] = st[ST_DIVTRAPS] + 1;
            __asm__ volatile("csrw mepc, %0" :: "r"(mepc + 4));
            return;
        }
    }
    st[ST_MEPC] = mepc;
    st[ST_MCAUSE] = mcause;
    st[ST_MTVAL] = mtval;
    st[ST_STATE] = STATE_FATAL | (mcause & 0xffffu);
    con_puts("\r\nFATAL trap mcause=");
    con_hex(mcause);
    con_puts(" mepc=");
    con_hex(mepc);
    con_puts(" mtval=");
    con_hex(mtval);
    con_puts(" ra=");
    con_hex(x[1]);
    con_puts("\r\n");
    for (;;) __asm__ volatile("wfi");
}

/* ------------------------------------------------------------- services */

uint64_t cycles64(void)
{
    uint32_t hi, lo, hi2;
    do {
        __asm__ volatile("csrr %0, mcycleh" : "=r"(hi));
        __asm__ volatile("csrr %0, mcycle" : "=r"(lo));
        __asm__ volatile("csrr %0, mcycleh" : "=r"(hi2));
    } while (hi != hi2);
    return ((uint64_t)hi << 32) | lo;
}

uint64_t dav2_cycles(void) { return cycles64(); }

static uint64_t t_start;

void dav2_progress(const char *stage)
{
    st[ST_PROGRESS] = st[ST_PROGRESS] + 1;
    uint32_t ms = (uint32_t)((cycles64() - t_start) / (CLK_HZ / 1000u));
    printf("  [%s] t=%lu ms\n", stage, (unsigned long)ms);
}

/* ------------------------------------------------------------------ main */

#ifndef PORT_NO_MAIN
#ifdef DAV2_VME
void dav2_vme_gemm(const int16_t *a, int a_stride, const int8_t *w, int w_stride,
                   int32_t *acc, int N, int K, int M);
void dav2_vme_report(void);
void dav2_vme_reset_counters(void);
int dav2_vme_gemm16(const int16_t *a, int as, const int16_t *w, int ws, int wsh,
                    int32_t *acc, int N, int K, int M, int32_t *st);

/* The VME GEMM against a plain scalar reference, on shapes that cover the
 * edges: partial tiles in N and M, K not a multiple of 3, strided rows,
 * and a K large enough to be split. */
static int vme_selftest(void)
{
    static const int shapes[][5] = {   /* N, K, M, a_stride, w_stride */
        {13, 50, 11, 50, 50}, {82, 384, 24, 384, 384}, {9, 64, 70, 1152, 64},
        {25, 3456, 9, 3456, 3456}, {17, 31, 5, 37, 33},
    };
    int16_t *a = (int16_t *)0x8D000000u;
    int8_t *w = (int8_t *)0x8D400000u;
    int32_t *acc = (int32_t *)0x8D800000u;
    uint32_t x = 12345;
    int bad_total = 0;
    for (unsigned s = 0; s < sizeof shapes / sizeof shapes[0]; s++) {
        const int N = shapes[s][0], K = shapes[s][1], M = shapes[s][2];
        const int as = shapes[s][3], ws = shapes[s][4];
        for (int i = 0; i < N * as; i++) { x = x * 1103515245u + 12345u; a[i] = (int16_t)((int)(x >> 16) % 16383 - 8191); }
        for (int i = 0; i < M * ws; i++) { x = x * 1103515245u + 12345u; w[i] = (int8_t)(x >> 24); }
        /* extremes: the int16 range and -128 weights */
        a[0] = -32768; a[1] = 32767; w[0] = -128; w[1] = 127;
        dav2_vme_gemm(a, as, w, ws, acc, N, K, M);
        int bad = 0;
        for (int m = 0; m < M; m++)
            for (int n = 0; n < N; n++) {
                int32_t r = 0;
                for (int k = 0; k < K; k++) r += (int32_t)a[n * as + k] * w[m * ws + k];
                if (acc[m * N + n] != r) {
                    if (bad < 3) printf("  selftest %d: acc[%d][%d]=%ld exp %ld\n", s, m, n,
                                        (long)acc[m * N + n], (long)r);
                    bad++;
                }
            }
        printf("vme selftest N=%d K=%d M=%d: %s (%d bad)\n", N, K, M, bad ? "FAIL" : "ok", bad);
        bad_total += bad;
    }
    /* int16 x int16 with weight shift and column statistics */
    static const int s16[][6] = {   /* N, K, M, a_stride, w_stride, wsh */
        {82, 64, 82, 1152, 64, 0}, {82, 84, 64, 84, 84, 0}, {19, 64, 13, 70, 66, 3},
    };
    int16_t *w16 = (int16_t *)0x8D400000u;
    int32_t *st16 = (int32_t *)0x8DC00000u;
    for (unsigned s = 0; s < sizeof s16 / sizeof s16[0]; s++) {
        const int N = s16[s][0], K = s16[s][1], M = s16[s][2], as = s16[s][3], ws = s16[s][4], sh = s16[s][5];
        for (int i = 0; i < N * as; i++) { x = x * 1103515245u + 12345u; a[i] = (int16_t)((int)(x >> 16) % 16383 - 8191); }
        for (int i = 0; i < M * ws; i++) { x = x * 1103515245u + 12345u; w16[i] = (int16_t)(x >> 16); }
        a[0] = -32768; w16[0] = -32768; w16[1] = 32767;
        int ok = dav2_vme_gemm16(a, as, w16, ws, sh, acc, N, K, M, st16);
        int bad = ok ? 0 : 1;
        for (int m = 0; ok && m < M; m++) {
            int32_t mx = -2147483647 - 1, mn = 2147483647;
            for (int n = 0; n < N; n++) {
                int32_t r = 0;
                for (int k = 0; k < K; k++) r += (int32_t)a[n * as + k] * ((int32_t)w16[m * ws + k] >> sh);
                if (r > mx) mx = r;
                if (r < mn) mn = r;
                if (acc[m * N + n] != r) {
                    if (bad < 3) printf("  selftest16 %d: acc[%d][%d]=%ld exp %ld\n", s, m, n,
                                        (long)acc[m * N + n], (long)r);
                    bad++;
                }
            }
            if (st16[2 * m] != mx || st16[2 * m + 1] != mn) bad++;
        }
        printf("vme selftest16 N=%d K=%d M=%d wsh=%d: %s (%d bad)\n", N, K, M, sh, bad ? "FAIL" : "ok", bad);
        bad_total += bad;
    }
    return bad_total;
}
#endif

static int g_in_size = DAV2_INPUT_SIZE, g_graph;
static size_t g_arena_mark;   /* the arena after main's own allocations (graph references) */

static uint32_t run_frame(const char *tag, dav2_cfg_t *cfg, int16_t *depth, dav2_xf_t *scale)
{
    dav2_arena_release(g_arena_mark);
    dav2_set_image((const int16_t *)IMAGE_ADDR,
                   *(const uint32_t *)(IMAGE_ADDR + (uint32_t)g_in_size * g_in_size * 3u * 2u));
#ifdef DAV2_VME
    dav2_vme_reset_counters();
#endif
    uint32_t traps0 = st[ST_DIVTRAPS];
    printf("\n== %s\n", tag);
    t_start = cycles64();
    if (g_graph) {
        if (dav2_graph_run(depth, scale)) printf("FATAL: graph run failed\n");
    } else {
        dav2_infer(cfg, depth, scale);
    }
    uint64_t dc = cycles64() - t_start;
    uint32_t ms = (uint32_t)(dc / (CLK_HZ / 1000u));
    printf("%s: %lu kcycles = %lu.%03lu s, div traps %lu\n", tag, (unsigned long)(dc / 1000u),
           (unsigned long)(ms / 1000u), (unsigned long)(ms % 1000u),
           (unsigned long)(st[ST_DIVTRAPS] - traps0));
#ifdef DAV2_VME
    dav2_vme_report();
#endif
    return (uint32_t)dc;
}

int main(void)
{
    for (int i = 0; i < ST_N; i++) st[i] = 0;
    st[ST_STATE] = STATE_BOOT;
    uart_init();
    printf("\nDAv2 engine on CoralNPU, %u MHz\n", (unsigned)(CLK_HZ / 1000000u));
#ifdef DAV2_VME
    if (vme_selftest()) {
        printf("FATAL: VME GEMM self-test failed\n");
        port_exit(3);
    }
#endif
    dav2_blob_init((const void *)BLOB_ADDR);

    const int out_size = DAV2_PATCH_GRID * DAV2_PATCH;
    int npix = out_size * out_size;
    /* A graph at GRAPH_ADDR (from the host) selects the graph interpreter
     * and sets the input size and output count; otherwise the fixed DAv2. */
    /* the graph's weight references live in the arena; frames release to
     * the mark taken after them */
    dav2_arena_init((void *)ARENA_ADDR, ARENA_SIZE);
    if (dav2_graph_load((const void *)GRAPH_ADDR) == 0) {
        g_graph = 1;
        g_in_size = dav2_graph_input_size();
        npix = dav2_graph_output_count();
        printf("graph: %lu operations, input %d x %d, %d outputs\n",
               (unsigned long)((const dav2_graph_hdr_t *)GRAPH_ADDR)->n_ops, g_in_size, g_in_size, npix);
    } else {
        printf("graph: none, the fixed DAv2 engine runs\n");
    }
    g_arena_mark = dav2_arena_mark();
    int32_t *hdr = (int32_t *)RESULT_ADDR;
    int16_t *depth = (int16_t *)(RESULT_ADDR + 8u);
    dav2_cfg_t cfg = { DAV2_INPUT_SIZE, DAV2_PATCH_GRID, DAV2_N_TOKENS };
    dav2_xf_t scale;

    st[ST_STATE] = STATE_RUN;
#if defined(DAV2_VME) && !defined(DAV2_ONE_FRAME)
    /* frame 1 also packs every weight panel; frame 2 is inference only */
    st[ST_F1_CYC] = run_frame("frame 1 (packs weights)", &cfg, depth, &scale);
    uint32_t dc = run_frame("frame 2 (inference only)", &cfg, depth, &scale);
#else
    uint32_t dc = run_frame("frame 1", &cfg, depth, &scale);
#endif
    hdr[0] = scale.m;
    hdr[1] = scale.sh;
    st[ST_CYC_LO] = dc;
    st[ST_CYC_HI] = 0;
    st[ST_RESULT_N] = (uint32_t)npix;
    if (dav2_arena_failed)
        printf("FATAL: activation arena exhausted\n");
    printf("arena peak %lu KB\n", (unsigned long)(dav2_arena_peak() / 1024u));
    printf("DAV2_RESULT_Q %d 0x%08lx\nDAV2_RESULT_END\n", npix, (unsigned long)RESULT_ADDR);
    fflush(stdout);
    st[ST_STATE] = STATE_DONE;
    for (;;) __asm__ volatile("wfi");
}
#endif /* PORT_NO_MAIN */

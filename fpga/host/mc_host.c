/* mc_host.c -- runs one program on the MC-RISCV SoC in the
 * Icicle kit's fabric (APB on FIC3 at 0x4100_0000, see rtl/fpga/mc_fpga_top.v)
 * from Linux on the MSS, through /dev/mem. It does what tb/tb_fpga.v does over
 * APB: hold the SoC in reset, load the program (NOP-filled), the side table
 * and a cleared shared memory, configure, run until done while draining the
 * console, then print the same summary and RESULT line, so that
 * scripts/fpga_check.py --board can compare the board with Verilator key by key.
 *
 * usage: mc_host +HEX=file [+STAB=file] [+POLICY=n ...] [+PREHEX=file +PRESTAB=file]
 *   the plusargs of tb_fpga.v, with the same defaults.
 * build (on the board): gcc -O2 -o mc_host mc_host.c
 */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define MC_BASE   0x41000000UL
#define MC_SPAN   0x100000UL
#define RAM_WORDS 32768
#define SH_WORDS  32768
#define LAT       4

static volatile uint32_t *mc;
static void wr(uint32_t a, uint32_t d) { mc[a >> 2] = d; }
static uint32_t rd(uint32_t a) { return mc[a >> 2]; }

static int argc_g;
static char **argv_g;
static const char *sarg(const char *k) {
    size_t n = strlen(k);
    for (int i = 1; i < argc_g; i++)
        if (argv_g[i][0] == '+' && !strncmp(argv_g[i] + 1, k, n) && argv_g[i][n + 1] == '=')
            return argv_g[i] + n + 2;
    return NULL;
}
static long long iarg(const char *k, long long def) {
    const char *s = sarg(k);
    return s ? strtoll(s, NULL, 10) : def;
}

static uint32_t img[RAM_WORDS];
static uint64_t simg[RAM_WORDS];

/* $readmemh of plain hex words, one per line, from address 0 */
static void readmemh(const char *fn, void *dst, int wide) {
    FILE *f = fopen(fn, "r");
    if (!f) { perror(fn); exit(2); }
    char line[128];
    int i = 0;
    while (i < RAM_WORDS && fgets(line, sizeof line, f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '\n' || *p == '\0' || (p[0] == '/' && p[1] == '/')) continue;
        if (*p == '@') { i = (int)strtol(p + 1, NULL, 16); continue; }
        unsigned long long v = strtoull(p, NULL, 16);
        if (wide) ((uint64_t *)dst)[i++] = v & 0x3FFFFFFFFULL;
        else      ((uint32_t *)dst)[i++] = (uint32_t)v;
    }
    fclose(f);
}

static void load(const char *hx, const char *stf) {
    wr(0x80000, 0);                                    /* hold the SoC in reset */
    for (int i = 0; i < RAM_WORDS; i++) img[i] = 0x00000013;
    readmemh(hx, img, 0);
    memset(simg, 0, sizeof simg);
    if (stf) readmemh(stf, simg, 1);
    for (int i = 0; i < RAM_WORDS; i++) wr(i * 4, img[i]);
    for (int i = 0; i < RAM_WORDS; i++) {
        if (i == 0 || (simg[i] >> 32) != (simg[i - 1] >> 32)) wr(0x80010, (uint32_t)(simg[i] >> 32));
        wr(0x20000 + i * 4, (uint32_t)simg[i]);
    }
    for (int i = 0; i < SH_WORDS; i++) wr(0x40000 + i * 4, 0);
}

static long long policy, period, budget, mode, defer, hibudget, lo, gap, clo, bmcfg, lapred, credit, pace;
static unsigned long long maxcyc;

static void configure(void) {
    wr(0x80008, (uint32_t)maxcyc); wr(0x8000C, (uint32_t)(maxcyc >> 32));
    wr(0x80020, policy); wr(0x80024, period); wr(0x80028, budget);
    wr(0x8002C, mode);   wr(0x80030, defer);  wr(0x80034, clo);
    wr(0x80038, bmcfg | (iarg("LAOUT", 0) ? 16 : 0));  wr(0x8003C, lapred); wr(0x80040, credit);
    wr(0x80044, pace);   wr(0x80048, lo);     wr(0x8004C, gap);
    wr(0x80050, hibudget >= 0 ? (0x80000000u | (uint32_t)hibudget) : 0);
}

static void drain(int show) {
    for (;;) {
        uint32_t v = rd(0x80200);
        if (!(v & 0x100)) break;
        if (show) putchar(v & 0xFF);
    }
}

static double wall;                                    /* run time of the last run in seconds, by the clock of Linux */
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + 1e-9 * t.tv_nsec; }

static void run_it(int show) {
    double t0 = now();
    wr(0x80000, 1);
    while (!(rd(0x80004) & 4)) {
        drain(show);
        usleep(200);
    }
    wall = now() - t0;
    drain(show);
    fflush(stdout);
}

int main(int argc, char **argv) {
    argc_g = argc; argv_g = argv;
    const char *hexfile = sarg("HEX") ? sarg("HEX") : "sw/hi_task.hex";
    const char *stabfile = sarg("STAB");
    policy = iarg("POLICY", 0);  period = iarg("PERIOD", 100); budget = iarg("BUDGET", 4);
    mode = iarg("MODE", 0);      defer = iarg("DEFER", 0);     hibudget = iarg("HIBUDGET", -1);
    lo = iarg("LO", 14);         gap = iarg("GAP", 0);         maxcyc = iarg("MAXCYC", 2000000);
    clo = iarg("CLO", 0x7fffffff); bmcfg = iarg("BMCFG", 0);   lapred = iarg("LAPRED", 0);
    credit = iarg("CREDIT", 0);  pace = iarg("PACE", 0);

    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (fd < 0) { perror("/dev/mem"); return 2; }
    mc = mmap(NULL, MC_SPAN, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MC_BASE);
    if (mc == MAP_FAILED) { perror("mmap"); return 2; }

    if (sarg("PREHEX")) {
        load(sarg("PREHEX"), sarg("PRESTAB"));
        configure();
        run_it(0);
    }
    load(hexfile, stabfile);
    configure();
    run_it(1);

    uint32_t status = rd(0x80004), exitc = rd(0x80014), c[29];
    for (int i = 0; i < 29; i++) c[i] = rd(0x80100 + i * 4);
    unsigned long long cycles = ((unsigned long long)c[1] << 32) | c[0];
    printf("\n---- %s after %llu cycles, exit code %u ----\n", (status & 1) ? "halted" : "TIMEOUT", cycles, exitc);
    if (status & 8) printf("WARNING: console overflow\n");
    printf("WALL seconds=%.6f mhz=%.3f\n", wall, cycles / wall / 1e6);   /* the clock of the SoC, measured */
    printf("RESULT lat=%d policy=%lld period=%lld budget=%lld mode=%lld lo=%lld gap=%lld halted=%u exit=%u "
           "cycles=%llu jobs=%u job_min=%u job_max=%u hi_lat_max=%u lo_acc=%u job_acc=%u clo=%lld bmcfg=%lld "
           "ovr=%u switches=%u irqs=%u irq_lat_max=%u credit=%lld pace=%lld lo_job=%u lo_job_min=%u "
           "lo_wait_max=%u stall_max=%u alone_max=%u lo_free=%u quiet_pct=%u oracle_pct=%u lapred=%lld "
           "unsound=%u job_acc_in=%u isr_cyc_max=%u isr_acc_max=%u quiet_n=%u oracle_n=%u run_n=%u crc=%08x\n",
           LAT, policy, period, budget, mode, lo, gap, status & 1, exitc, cycles,
           c[2], c[2] ? c[3] : 0, c[4], c[11], c[7], c[9], (long long)(uint32_t)clo, bmcfg, c[26], c[27], c[22], c[23],
           credit, pace, c[12], c[13], c[14], c[15], c[16], c[17],
           c[19] ? (unsigned)(100.0 * c[18] / c[19]) : 0, c[19] ? (unsigned)(100.0 * c[20] / c[19]) : 0,
           lapred, c[21], c[10], c[24], c[25], c[18], c[20], c[19], c[28]);
    return 0;
}

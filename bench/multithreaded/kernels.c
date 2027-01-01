// The kernels of the multithreaded benchmarks (`bench/multithreaded/run.jl`; `bench/README.md` says what each does), in C with OpenMP.
// They are the same algorithms as `kernels.jl`. `./kernels name...` runs the kernels that are named (all of them if there is none), and prints
// a line `name seconds checksum` for each: the seconds are the mean of 32 runs, after one that is not timed.

#include <math.h>
#include <omp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <pthread.h>

static double now(void) { return omp_get_wtime(); }

// runtime kernels

static double compute(long n) {
    double s = 0.0;
    #pragma omp parallel for reduction(+:s) schedule(static)
    for (long i = 1; i <= n; i++) { double x = i * 1.0e-6; s += sin(x) * cos(x); }
    return s;
}

static double small_work(long i) { return sqrt((double)i) + 1.0; }

static double many_tasks(long n) {
    double s = 0.0;
    #pragma omp parallel
    #pragma omp single
    for (long i = 1; i <= n; i++) {
        #pragma omp task firstprivate(i) shared(s)
        { double v = small_work(i);
          #pragma omp atomic
          s += v; }
    }
    return s;
}

static double alloc_work(long i) {
    double *v = malloc(4096 * sizeof(double));
    for (long j = 1; j <= 4096; j++) v[j - 1] = sqrt((double)(i + j));
    double s = 0.0;
    for (int j = 0; j < 4096; j++) s += v[j];
    free(v);
    return s;
}

static double allocating(long n) {
    double s = 0.0;
    #pragma omp parallel for reduction(+:s) schedule(static)
    for (long i = 1; i <= n; i++) s += alloc_work(i);
    return s;
}

static double stream(double *a, double *b, double *c, long n) {
    #pragma omp parallel for schedule(static)
    for (long i = 0; i < n; i++) a[i] = b[i] + 3.0 * c[i];
    return a[n - 1] + a[0];
}

static double matmul(double *C, double *A, double *B, long n) {
    #pragma omp parallel for schedule(static)
    for (long i = 0; i < n; i++)
        for (long j = 0; j < n; j++) {
            double s = 0.0;
            for (long k = 0; k < n; k++) s += A[i + k * n] * B[k + j * n];
            C[i + j * n] = s;
        }
    return C[n * n - 1] + C[0];
}

static long fib(long n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
static long pfib(long n, long cutoff) {
    if (n <= cutoff) return fib(n);
    long a, b;
    #pragma omp task shared(a)
    a = pfib(n - 1, cutoff);
    b = pfib(n - 2, cutoff);
    #pragma omp taskwait
    return a + b;
}
static double pfib_top(long n, long cutoff) {
    long r;
    #pragma omp parallel
    #pragma omp single
    r = pfib(n, cutoff);
    return (double)r;
}

static double atomic_count(long n) {
    long c = 0;
    #pragma omp parallel for schedule(static)
    for (long i = 0; i < n; i++) {
        // (sequentially consistent, as `Threads.atomic_add!` is: `omp atomic` alone is relaxed, which is less work)
        #pragma omp atomic seq_cst
        c++;
    }
    return (double)c;
}

static double locked_count(long n) {
    long c = 0;
    #pragma omp parallel for schedule(static)
    for (long i = 0; i < n; i++) {
        #pragma omp critical
        c++;
    }
    return (double)c;
}

// A pipeline: the thread that calls puts the items in a queue of 256 (a mutex and two condition variables, as a `Channel` is), and `nt` workers take them, do a
// little work on each and add the result to a total under a lock.
static uint64_t item_work(long x) {
    uint64_t h = (uint64_t)x;
    for (int k = 0; k < 100; k++) { h = h * 0x9e3779b97f4a7c15ULL + 0x7f4a7c15ULL; h ^= h >> 29; }
    return h & 0xffff;
}

typedef struct {
    long items[256];
    long head, count;
    int closed;
    pthread_mutex_t lock;
    pthread_cond_t not_empty, not_full;
    pthread_mutex_t total_lock;
    long total;
} pipeline_t;

static void *pipeline_worker(void *arg) {
    pipeline_t *p = arg;
    for (;;) {
        pthread_mutex_lock(&p->lock);
        while (p->count == 0 && !p->closed) pthread_cond_wait(&p->not_empty, &p->lock);
        if (p->count == 0) { pthread_mutex_unlock(&p->lock); return NULL; }
        long x = p->items[p->head];
        p->head = (p->head + 1) % 256;
        p->count--;
        pthread_cond_signal(&p->not_full);
        pthread_mutex_unlock(&p->lock);
        long v = (long)item_work(x);
        pthread_mutex_lock(&p->total_lock);
        p->total += v;
        pthread_mutex_unlock(&p->total_lock);
    }
}

static double channel_pipeline(long n, int nt) {
    pipeline_t p = { .head = 0, .count = 0, .closed = 0, .total = 0 };
    pthread_mutex_init(&p.lock, NULL); pthread_mutex_init(&p.total_lock, NULL);
    pthread_cond_init(&p.not_empty, NULL); pthread_cond_init(&p.not_full, NULL);
    pthread_t *workers = malloc(nt * sizeof(pthread_t));
    for (int i = 0; i < nt; i++) pthread_create(&workers[i], NULL, pipeline_worker, &p);
    for (long i = 1; i <= n; i++) {
        pthread_mutex_lock(&p.lock);
        while (p.count == 256) pthread_cond_wait(&p.not_full, &p.lock);
        p.items[(p.head + p.count) % 256] = i;
        p.count++;
        pthread_cond_signal(&p.not_empty);
        pthread_mutex_unlock(&p.lock);
    }
    pthread_mutex_lock(&p.lock); p.closed = 1; pthread_cond_broadcast(&p.not_empty); pthread_mutex_unlock(&p.lock);
    for (int i = 0; i < nt; i++) pthread_join(workers[i], NULL);
    free(workers);
    return (double)p.total;
}

// The random number generator of the kernels that need one: xoshiro256++, which is the generator that Julia (and so StaticRuntime) has by default (four words
// of state for each thread), so that the same work is done for each random number. Its state is seeded from a number by splitmix64, as Julia does.
typedef struct { uint64_t s[4]; } xoshiro_t;

static inline uint64_t splitmix64(uint64_t *x) {
    uint64_t z = (*x += 0x9e3779b97f4a7c15ULL);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return z ^ (z >> 31);
}

static inline xoshiro_t xoshiro_seed(uint64_t seed) {
    xoshiro_t r;
    for (int i = 0; i < 4; i++) r.s[i] = splitmix64(&seed);
    return r;
}

static inline uint64_t rotl64(uint64_t x, int k) { return (x << k) | (x >> (64 - k)); }

// a number in [0, 1) with 53 random bits
static inline double rnd(xoshiro_t *r) {
    uint64_t *s = r->s;
    uint64_t result = rotl64(s[0] + s[3], 23) + s[0];
    uint64_t t = s[1] << 17;
    s[2] ^= s[0]; s[3] ^= s[1]; s[1] ^= s[2]; s[0] ^= s[3];
    s[2] ^= t;
    s[3] = rotl64(s[3], 45);
    return (result >> 11) * (1.0 / 9007199254740992.0);
}

static double monte_carlo(long n) {
    long hits = 0;
    #pragma omp parallel reduction(+:hits)
    {
        xoshiro_t r = xoshiro_seed(88172645463325252ULL + 7919ULL * omp_get_thread_num());
        #pragma omp for schedule(static)
        for (long i = 0; i < n; i++) {
            double x = rnd(&r);
            double y = rnd(&r);
            hits += x * x + y * y <= 1.0;
        }
    }
    return 4.0 * hits / n;
}

// science kernels

static void accelerations(double *ax, double *ay, double *az, double *x, double *y, double *z, double *m, long n) {
    #pragma omp parallel for schedule(static)
    for (long i = 0; i < n; i++) {
        double xi = x[i], yi = y[i], zi = z[i], axi = 0, ayi = 0, azi = 0;
        for (long j = 0; j < n; j++) {
            double dx = x[j] - xi, dy = y[j] - yi, dz = z[j] - zi;
            double r2 = dx * dx + dy * dy + dz * dz + 1.0e-3;
            double w = m[j] / (r2 * sqrt(r2));
            axi += dx * w; ayi += dy * w; azi += dz * w;
        }
        ax[i] = axi; ay[i] = ayi; az[i] = azi;
    }
}

static double nbody(long n, int steps) {
    double *x = malloc(n * 8), *y = malloc(n * 8), *z = malloc(n * 8), *m = malloc(n * 8);
    double *vx = calloc(n, 8), *vy = calloc(n, 8), *vz = calloc(n, 8), *ax = calloc(n, 8), *ay = calloc(n, 8), *az = calloc(n, 8);
    for (long i = 1; i <= n; i++) { x[i-1] = sin(0.37 * i); y[i-1] = cos(0.73 * i); z[i-1] = sin(1.1 * i) * cos(0.2 * i); m[i-1] = 1.0 / n; }
    double dt = 1.0e-3;
    for (int s = 0; s < steps; s++) {
        accelerations(ax, ay, az, x, y, z, m, n);
        for (long i = 0; i < n; i++) {
            vx[i] += dt * ax[i]; vy[i] += dt * ay[i]; vz[i] += dt * az[i];
            x[i] += dt * vx[i]; y[i] += dt * vy[i]; z[i] += dt * vz[i];
        }
    }
    double t = 0; for (long i = 0; i < n; i++) t += x[i] + y[i] + z[i];
    free(x); free(y); free(z); free(m); free(vx); free(vy); free(vz); free(ax); free(ay); free(az);
    return t;
}

static double heat(long n, int steps) {
    double *a = calloc(n * n, 8), *b = calloc(n * n, 8);
    a[(n / 2 - 1) + (n / 2 - 1) * n] = 1000.0;
    for (int s = 0; s < steps; s++) {
        #pragma omp parallel for schedule(static)
        for (long j = 1; j < n - 1; j++)
            for (long i = 1; i < n - 1; i++)
                b[i + j * n] = 0.25 * (a[i - 1 + j * n] + a[i + 1 + j * n] + a[i + (j - 1) * n] + a[i + (j + 1) * n]);
        double *t = a; a = b; b = t;
    }
    double t = 0; for (long i = 0; i < n * n; i++) t += a[i];
    free(a); free(b);
    return t;
}

static void ising_color(int8_t *s, long n, int color, double p4, double p8, uint64_t seed) {
    #pragma omp parallel
    {
        xoshiro_t st = xoshiro_seed(seed + 7919ULL * (omp_get_thread_num() + 1));
        #pragma omp for schedule(static)
        for (long j = 0; j < n; j++) {
            long jm = j == 0 ? n - 1 : j - 1, jp = j == n - 1 ? 0 : j + 1;
            for (long i = 0; i < n; i++) {
                if (((i + 1 + j + 1) & 1) != color) continue;
                long im = i == 0 ? n - 1 : i - 1, ip = i == n - 1 ? 0 : i + 1;
                int nb = s[im + j * n] + s[ip + j * n] + s[i + jm * n] + s[i + jp * n];
                int de = 2 * s[i + j * n] * nb;
                if (de <= 0 || rnd(&st) < (de == 4 ? p4 : p8)) s[i + j * n] = -s[i + j * n];
            }
        }
    }
}

static double ising(long n, int sweeps) {
    int8_t *s = malloc(n * n);
    for (long i = 0; i < n * n; i++) s[i] = 1;
    double t = 2.3, p4 = exp(-4 / t), p8 = exp(-8 / t);
    for (int k = 0; k < sweeps; k++) { ising_color(s, n, 0, p4, p8, 88172645463325252ULL + k * 2); ising_color(s, n, 1, p4, p8, 88172645463325252ULL + k * 2 + 1); }
    long total = 0; for (long i = 0; i < n * n; i++) total += s[i];
    free(s);
    return fabs((double)total) / (n * n);
}

typedef struct { long *rowptr, *colval; double *nzval; long rows; } csr;

static csr poisson(long n) {
    long rows = n * n, nnz = 5 * rows;
    csr a = { malloc((rows + 1) * 8), malloc(nnz * 8), malloc(nnz * 8), rows };
    long k = 0; a.rowptr[0] = 0;
    for (long j = 0; j < n; j++) for (long i = 0; i < n; i++) {
        long row = j * n + i;
        if (j > 0) { a.colval[k] = row - n; a.nzval[k++] = -1.0; }
        if (i > 0) { a.colval[k] = row - 1; a.nzval[k++] = -1.0; }
        a.colval[k] = row; a.nzval[k++] = 4.0;
        if (i < n - 1) { a.colval[k] = row + 1; a.nzval[k++] = -1.0; }
        if (j < n - 1) { a.colval[k] = row + n; a.nzval[k++] = -1.0; }
        a.rowptr[row + 1] = k;
    }
    return a;
}

static void spmv(double *y, csr *a, double *x) {
    #pragma omp parallel for schedule(static)
    for (long i = 0; i < a->rows; i++) { double s = 0; for (long k = a->rowptr[i]; k < a->rowptr[i + 1]; k++) s += a->nzval[k] * x[a->colval[k]]; y[i] = s; }
}

static double dot(double *x, double *y, long n) {
    double s = 0;
    #pragma omp parallel for reduction(+:s) schedule(static)
    for (long i = 0; i < n; i++) s += x[i] * y[i];
    return s;
}

static double cg(csr *a, long n, int iterations) {
    double *x = calloc(n, 8), *r = malloc(n * 8), *p = malloc(n * 8), *ap = calloc(n, 8);
    for (long i = 0; i < n; i++) r[i] = p[i] = 1.0;
    double rs = dot(r, r, n);
    for (int it = 0; it < iterations; it++) {
        spmv(ap, a, p);
        double alpha = rs / dot(p, ap, n);
        #pragma omp parallel for schedule(static)
        for (long i = 0; i < n; i++) { x[i] += alpha * p[i]; r[i] -= alpha * ap[i]; }
        double rsnew = dot(r, r, n), beta = rsnew / rs;
        #pragma omp parallel for schedule(static)
        for (long i = 0; i < n; i++) p[i] = r[i] + beta * p[i];
        rs = rsnew;
    }
    free(x); free(r); free(p); free(ap);
    return sqrt(rs);
}

static double mandelbrot(long w, long h, int maxit) {
    long total = 0;
    #pragma omp parallel for schedule(dynamic, 1) reduction(+:total)
    for (long y = 0; y < h; y++) {
        double ci = -1.0 + 2.0 * y / (h - 1);
        for (long px = 0; px < w; px++) {
            double cr = -2.0 + 3.0 * px / (w - 1), zr = 0, zi = 0; int k = 0;
            while (k < maxit && zr * zr + zi * zi <= 4.0) { double t = zr * zr - zi * zi + cr; zi = 2.0 * zr * zi + ci; zr = t; k++; }
            total += k;
        }
    }
    return (double)total;
}

static double trajectory(long i, int steps, double dt) {
    double x = 1.0 + 1.0e-3 * i, y = 1.0, z = 1.0;
    #define LZ(X, Y, Z, a, b, c) { a = 10.0 * ((Y) - (X)); b = (X) * (28.0 - (Z)) - (Y); c = (X) * (Y) - (8.0 / 3.0) * (Z); }
    for (int s = 0; s < steps; s++) {
        double k1x, k1y, k1z, k2x, k2y, k2z, k3x, k3y, k3z, k4x, k4y, k4z;
        LZ(x, y, z, k1x, k1y, k1z)
        LZ(x + 0.5 * dt * k1x, y + 0.5 * dt * k1y, z + 0.5 * dt * k1z, k2x, k2y, k2z)
        LZ(x + 0.5 * dt * k2x, y + 0.5 * dt * k2y, z + 0.5 * dt * k2z, k3x, k3y, k3z)
        LZ(x + dt * k3x, y + dt * k3y, z + dt * k3z, k4x, k4y, k4z)
        x += dt / 6.0 * (k1x + 2.0 * k2x + 2.0 * k3x + k4x);
        y += dt / 6.0 * (k1y + 2.0 * k2y + 2.0 * k3y + k4y);
        z += dt / 6.0 * (k1z + 2.0 * k2z + 2.0 * k3z + k4z);
    }
    return x;
}

static double lorenz_ensemble(long ntraj, int steps) {
    double *out = malloc(ntraj * 8), total = 0;
    #pragma omp parallel for schedule(static)
    for (long i = 1; i <= ntraj; i++) out[i - 1] = trajectory(i, steps, 0.002);
    for (long i = 0; i < ntraj; i++) total += out[i];
    free(out);
    return total;
}

static void bin_particles(long *cellstart, long *fillpos, long *order, long *cellof, double *x, double *y, double *z, double len, long nc, long n) {
    double inv = nc / len;
    for (long c = 0; c <= nc * nc * nc; c++) cellstart[c] = 0;
    for (long i = 0; i < n; i++) {
        long cx = (long)floor(x[i] * inv), cy = (long)floor(y[i] * inv), cz = (long)floor(z[i] * inv);
        if (cx > nc - 1) cx = nc - 1; if (cy > nc - 1) cy = nc - 1; if (cz > nc - 1) cz = nc - 1;
        long c = cx + nc * (cy + nc * cz);
        cellof[i] = c;
        cellstart[c + 1]++;
    }
    cellstart[0] = 0;
    for (long c = 0; c < nc * nc * nc; c++) { cellstart[c + 1] += cellstart[c]; fillpos[c] = cellstart[c]; }
    for (long i = 0; i < n; i++) { long c = cellof[i]; order[fillpos[c]++] = i; }
}

static void lj_forces(double *fx, double *fy, double *fz, double *x, double *y, double *z, long *cellstart, long *order, long *cellof, double len, long nc, double rc2, long n) {
    #pragma omp parallel for schedule(static)
    for (long i = 0; i < n; i++) {
        double xi = x[i], yi = y[i], zi = z[i], sx = 0, sy = 0, sz = 0;
        long c = cellof[i], cx = c % nc, cy = (c / nc) % nc, cz = c / (nc * nc);
        for (long dz = -1; dz <= 1; dz++) for (long dy = -1; dy <= 1; dy++) for (long dx = -1; dx <= 1; dx++) {
            long cc = (cx + dx + nc) % nc + nc * ((cy + dy + nc) % nc + nc * ((cz + dz + nc) % nc));
            for (long k = cellstart[cc]; k < cellstart[cc + 1]; k++) {
                long j = order[k];
                if (j == i) continue;
                double ddx = xi - x[j], ddy = yi - y[j], ddz = zi - z[j];
                ddx -= len * rint(ddx / len); ddy -= len * rint(ddy / len); ddz -= len * rint(ddz / len);
                double r2 = ddx * ddx + ddy * ddy + ddz * ddz;
                if (r2 < rc2) {
                    double inv2 = 1.0 / r2, s6 = inv2 * inv2 * inv2, f = 24.0 * inv2 * s6 * (2.0 * s6 - 1.0);
                    sx += f * ddx; sy += f * ddy; sz += f * ddz;
                }
            }
        }
        fx[i] = sx; fy[i] = sy; fz[i] = sz;
    }
}

static double md(long side, int steps) {
    long n = side * side * side;
    double a = cbrt(1.0 / 0.8), len = side * a;
    long nc = (long)floor(len / 2.5);
    double *x = calloc(n, 8), *y = calloc(n, 8), *z = calloc(n, 8), *vx = calloc(n, 8), *vy = calloc(n, 8), *vz = calloc(n, 8), *fx = calloc(n, 8), *fy = calloc(n, 8), *fz = calloc(n, 8);
    for (long k = 0; k < side; k++) for (long j = 0; j < side; j++) for (long i = 0; i < side; i++) {
        long q = i + side * (j + side * k), p = q + 1;
        x[q] = (i + 0.5) * a + 0.05 * sin(1.7 * p); y[q] = (j + 0.5) * a + 0.05 * sin(2.9 * p); z[q] = (k + 0.5) * a + 0.05 * sin(4.1 * p);
        vx[q] = 0.5 * sin(12.9898 * p); vy[q] = 0.5 * sin(78.233 * p); vz[q] = 0.5 * sin(37.719 * p);
    }
    long *cellstart = calloc(nc * nc * nc + 1, 8), *fillpos = calloc(nc * nc * nc, 8), *order = calloc(n, 8), *cellof = calloc(n, 8);
    double dt = 0.004;
    bin_particles(cellstart, fillpos, order, cellof, x, y, z, len, nc, n);
    lj_forces(fx, fy, fz, x, y, z, cellstart, order, cellof, len, nc, 6.25, n);
    for (int s = 0; s < steps; s++) {
        for (long i = 0; i < n; i++) {
            vx[i] += 0.5 * dt * fx[i]; vy[i] += 0.5 * dt * fy[i]; vz[i] += 0.5 * dt * fz[i];
            x[i] += dt * vx[i]; y[i] += dt * vy[i]; z[i] += dt * vz[i];
            x[i] -= len * floor(x[i] / len); y[i] -= len * floor(y[i] / len); z[i] -= len * floor(z[i] / len);
        }
        bin_particles(cellstart, fillpos, order, cellof, x, y, z, len, nc, n);
        lj_forces(fx, fy, fz, x, y, z, cellstart, order, cellof, len, nc, 6.25, n);
        for (long i = 0; i < n; i++) { vx[i] += 0.5 * dt * fx[i]; vy[i] += 0.5 * dt * fy[i]; vz[i] += 0.5 * dt * fz[i]; }
    }
    double ke = 0; for (long i = 0; i < n; i++) ke += 0.5 * (vx[i] * vx[i] + vy[i] * vy[i] + vz[i] * vz[i]);
    free(x); free(y); free(z); free(vx); free(vy); free(vz); free(fx); free(fy); free(fz); free(cellstart); free(fillpos); free(order); free(cellof);
    return ke;
}

static void quicksort(double *a, long lo, long hi) {
    while (hi - lo > 16) {
        long mid = (lo + hi) >> 1; double t;
        if (a[mid] < a[lo]) { t = a[mid]; a[mid] = a[lo]; a[lo] = t; }
        if (a[hi] < a[lo]) { t = a[hi]; a[hi] = a[lo]; a[lo] = t; }
        if (a[hi] < a[mid]) { t = a[hi]; a[hi] = a[mid]; a[mid] = t; }
        double p = a[mid]; long i = lo, j = hi;
        while (i <= j) {
            while (a[i] < p) i++;
            while (a[j] > p) j--;
            if (i <= j) { t = a[i]; a[i] = a[j]; a[j] = t; i++; j--; }
        }
        if (j - lo < hi - i) { quicksort(a, lo, j); lo = i; } else { quicksort(a, i, hi); hi = j; }
    }
    for (long k = lo + 1; k <= hi; k++) { double v = a[k]; long m = k - 1; while (m >= lo && a[m] > v) { a[m + 1] = a[m]; m--; } a[m + 1] = v; }
}

static void merge_halves(double *a, double *tmp, long lo, long mid, long hi) {
    long i = lo, j = mid + 1, k = lo;
    while (i <= mid && j <= hi) { if (a[j] < a[i]) tmp[k++] = a[j++]; else tmp[k++] = a[i++]; }
    while (i <= mid) tmp[k++] = a[i++];
    while (j <= hi) tmp[k++] = a[j++];
    for (long m = lo; m <= hi; m++) a[m] = tmp[m];
}

static void parallel_sort(double *a, double *tmp, long lo, long hi, int depth) {
    if (depth == 0 || hi - lo < 50000) { quicksort(a, lo, hi); return; }
    long mid = (lo + hi) >> 1;
    #pragma omp task
    parallel_sort(a, tmp, lo, mid, depth - 1);
    parallel_sort(a, tmp, mid + 1, hi, depth - 1);
    #pragma omp taskwait
    merge_halves(a, tmp, lo, mid, hi);
}

static double psort_run(double *orig, double *a, double *tmp, long n) {
    for (long i = 0; i < n; i++) a[i] = orig[i];
    int nt = omp_get_max_threads();
    int depth = nt <= 1 ? 0 : (int)ceil(log2((double)nt)) + 1;
    #pragma omp parallel
    #pragma omp single
    parallel_sort(a, tmp, 0, n - 1, depth);
    return a[0] + a[(n >> 1) - 1] + a[n - 1];
}

// whether the kernel `name` is to run (the names on the command line, or all)
static int want(int argc, char **argv, const char *name) {
    if (argc < 2) return 1;
    for (int i = 1; i < argc; i++) if (strcmp(argv[i], name) == 0) return 1;
    return 0;
}

// the mean of the times of `REPS` runs of `expr`, after one that is not timed (as in `kernels.jl`), and the result of the last
#define REPS 32
#define MEAN(name, expr) do { double total = 0, r = (expr); for (int k = 0; k < REPS; k++) { double t0 = now(); r = (expr); total += now() - t0; } printf("%s %g %.17g\n", name, total / REPS, r); } while (0)

int main(int argc, char **argv) {
    // runtime kernels
    if (want(argc, argv, "compute")) MEAN("compute", compute(100000000L));
    if (want(argc, argv, "many_tasks")) MEAN("many_tasks", many_tasks(100000L));
    if (want(argc, argv, "allocating")) MEAN("allocating", allocating(20000L));
    if (want(argc, argv, "stream")) {
        long n = 40000000L;
        double *a = calloc(n, 8), *b = malloc(n * 8), *c = malloc(n * 8);
        for (long i = 0; i < n; i++) { b[i] = 1.0; c[i] = 2.0; }
        MEAN("stream", stream(a, b, c, n));
        free(a); free(b); free(c);
    }
    if (want(argc, argv, "matmul")) {
        long m = 640;
        double *A = malloc(m * m * 8), *B = malloc(m * m * 8), *C = calloc(m * m, 8);
        for (long i = 0; i < m * m; i++) { A[i] = 1.0; B[i] = 2.0; }
        MEAN("matmul", matmul(C, A, B, m));
        free(A); free(B); free(C);
    }
    if (want(argc, argv, "pfib")) MEAN("pfib", pfib_top(38, 24));
    if (want(argc, argv, "atomic")) MEAN("atomic", atomic_count(8000000L));
    if (want(argc, argv, "locked")) MEAN("locked", locked_count(2000000L));
    if (want(argc, argv, "channel")) MEAN("channel", channel_pipeline(200000L, omp_get_max_threads()));
    if (want(argc, argv, "monte_carlo")) MEAN("monte_carlo", monte_carlo(80000000L));
    // science kernels
    if (want(argc, argv, "nbody")) MEAN("nbody", nbody(3000, 10));
    if (want(argc, argv, "heat")) MEAN("heat", heat(1500, 100));
    if (want(argc, argv, "ising")) MEAN("ising", ising(512, 30));
    if (want(argc, argv, "cg")) {
        csr a = poisson(600);
        MEAN("cg", cg(&a, 600L * 600L, 200));
    }
    if (want(argc, argv, "mandelbrot")) MEAN("mandelbrot", mandelbrot(1000, 800, 500));
    if (want(argc, argv, "lorenz")) MEAN("lorenz", lorenz_ensemble(8000, 1000));
    if (want(argc, argv, "md")) MEAN("md", md(28, 20));
    if (want(argc, argv, "psort")) {
        long sn = 4000000L;
        double *orig = malloc(sn * 8), *sa = malloc(sn * 8), *stmp = malloc(sn * 8);
        uint64_t st = 0x2545f4914f6cdd1dULL;
        for (long i = 0; i < sn; i++) { st ^= st << 13; st ^= st >> 7; st ^= st << 17; orig[i] = (st >> 11) * (1.0 / 9007199254740992.0); }
        MEAN("psort", psort_run(orig, sa, stmp, sn));
    }
    return 0;
}

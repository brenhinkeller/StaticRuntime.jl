// Scalar elementary functions in a loop (bench/math/run.jl): the same as kernels.jl, with the C library.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#define N 4000000L
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC_RAW, &t); return (double)(t.tv_sec % 100000) * 1e9 + (double)t.tv_nsec; }
extern double __sinpi(double);
extern double __exp10(double);

#define OP(name, expr, lo, hi) do { \
    for (long i = 0; i < N; i++) xs[i] = (lo) + ((hi) - (lo)) * fmod((i + 1) * 0.6180339887498949, 1.0); \
    double s = 0, best = 1e30; \
    for (int r = 0; r < 6; r++) { __asm__ volatile("" ::: "memory"); double t0 = now(); s = 0; for (long i = 0; i < N; i++) { double x = xs[i]; s += (expr); } __asm__ volatile("" :: "w"(s) : "memory"); double t = now() - t0; if (r > 0 && t < best) best = t; } \
    printf("%s %g %.17g\n", name, best / N, s); } while (0)

int main(void) {
    double *xs = malloc(N * sizeof(double));
    __asm__ volatile("" : "+r"(xs) :: "memory");
    OP("exp", exp(x), -20.0, 20.0);
    OP("exp2", exp2(x), -20.0, 20.0);
    OP("exp10", __exp10(x), -10.0, 10.0);
    OP("expm1", expm1(x), -5.0, 5.0);
    OP("log", log(x), 1.0e-3, 1.0e3);
    OP("log2", log2(x), 1.0e-3, 1.0e3);
    OP("log10", log10(x), 1.0e-3, 1.0e3);
    OP("log1p", log1p(x), 0.0, 10.0);
    OP("sin", sin(x), -10.0, 10.0);
    OP("cos", cos(x), -10.0, 10.0);
    OP("tan", tan(x), -1.4, 1.4);
    OP("sinpi", __sinpi(x), -10.0, 10.0);
    OP("asin", asin(x), -1.0, 1.0);
    OP("acos", acos(x), -1.0, 1.0);
    OP("atan", atan(x), -10.0, 10.0);
    OP("atan2", atan2(x, 1.5 - x), -3.0, 3.0);
    OP("sinh", sinh(x), -5.0, 5.0);
    OP("cosh", cosh(x), -5.0, 5.0);
    OP("tanh", tanh(x), -5.0, 5.0);
    OP("cbrt", cbrt(x), -100.0, 100.0);
    OP("hypot", hypot(x, 1.5 - x), -3.0, 3.0);
    OP("pow", pow(x, 0.5 * x), 0.1, 10.0);
    OP("sqrt", sqrt(x), 0.0, 100.0);
    return 0;
}

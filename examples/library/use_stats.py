# Calls the functions of build/libstats on NumPy arrays: `python3 use_stats.py build/libstats.dylib`
import ctypes, sys, time
import numpy as np
from numpy.ctypeslib import ndpointer

lib = ctypes.CDLL(sys.argv[1])
lib.smooth.argtypes = [ndpointer(np.float64), ndpointer(np.float64), ctypes.c_long, ctypes.c_double]
lib.smooth.restype = None

x = np.random.default_rng(1).standard_normal(100_000)
alpha = 0.1

out = np.empty_like(x)
times = []
for _ in range(5):
    start = time.perf_counter()
    lib.smooth(out, x, len(x), alpha)
    times.append(time.perf_counter() - start)
compiled = min(times)  # (the best of five: the first call also loads what it needs)

reference = np.empty_like(x)
start = time.perf_counter()
acc = x[0]
for i in range(len(x)):
    acc = alpha * x[i] + (1 - alpha) * acc
    reference[i] = acc
loop = time.perf_counter() - start

print(f"smooth: {compiled * 1e3:.2f} ms compiled, {loop * 1e3:.2f} ms in a Python loop; same: {np.allclose(out, reference, rtol=1e-12)}")

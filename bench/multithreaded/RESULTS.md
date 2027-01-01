# Multithreaded reference results

Times of the kernels in [`bench/multithreaded/`](.) on an Apple M1 Max (10 cores, arm64, macOS) with Julia 1.14, in seconds: smaller is faster. The page is the data behind the summary in the [benchmarks README](../README.md#multithreaded-benchmarks-multithreaded).

Each kernel is run six ways:

* **C** and **C+opt**: the same kernel in C with OpenMP, as a reference for what the hardware allows. `C` is built with `-O2` (the pipeline of the default `optimize = :O2`) and `C+opt` with `-O2 -march=native -ffast-math`, which (like `optimize` below) may change the last digits of an answer.
* **static** and **static+opt**: the StaticRuntime executable with its default options (`optimize = :O2`), and with `optimize = true` (`:O2` and the options that change the last digits).
* **Julia**: the same source run by `julia -tN`.
* **JuliaC**: the same source made into an executable by [JuliaC](https://github.com/JuliaLang/JuliaC.jl) (`--trim=safe`) and run with `JULIA_NUM_THREADS`.

Each time is the average of thirty-two runs inside one process (after one that is not timed, so start-up and compilation do not count), and the fastest time of each row is in bold. Timings vary from run to run, `locked` and `atomic` at high thread counts most (`locked` at 8 threads has taken anywhere from 0.06 s to 0.7 s), so read the tables as the shape of the comparison, and rerun a kernel (`run.jl nbody 8`) before drawing a conclusion from one row. The numbers come from `run.jl optimize 1 2 4 6 8`.

## How to read the figures

Each panel is one kernel, with the number of threads along the bottom. Going up the side is *total core time*: the time of the run multiplied by the number of threads. If a kernel scales perfectly (twice the threads, half the time) its line is flat; the more it climbs, the more the threads are spending waiting on each other, on shared memory, or on starting and joining tasks. Every panel has its own logarithmic axis, so the same distance means the same ratio in every panel.

The colors are the same as in the tables: C in blue, static in red (`static+opt` is the bold dashed line over it), Julia and JuliaC in green (JuliaC dotted). The figures are made from the tables on this page by `julia +1.14 --project=bench/multithreaded bench/multithreaded/plot_times.jl`, so run that again when a table changes. The rows of the tables are written by `run.jl optimize update` (see the [README](../README.md#how-the-benchmarks-work)), not copied.

## The runtime kernels

These are small programs that each lean on one part of the runtime: tasks, locks, allocation, atomics, memory bandwidth. Their times are far apart from each other, and a difference between C and Julia here is often about how the runtime schedules work rather than about how fast the code is.

![Total core time of each runtime kernel, for C, C+opt, static, static+opt, Julia and JuliaC at 1, 2, 4, 6 and 8 threads](runtime_times.png)

| Kernel | Threads | $\color{#257de0}{\text{C (s)}}$ | $\color{#257de0}{\text{C+opt (s)}}$ | $\color{#A2142F}{\text{static (s)}}$ | $\color{#A2142F}{\text{static+opt (s)}}$ | $\color{#4aa832}{\text{Julia (s)}}$ | $\color{#4aa832}{\text{JuliaC (s)}}$ |
|---|---:|---:|---:|---:|---:|---:|---:|
| `compute` | 1 | 0.4911 | 0.4921 | 0.4964 | **0.4272** | 1.018 | 0.9985 |
| `compute` | 2 | 0.2508 | 0.2517 | 0.2565 | **0.22** | 0.5271 | 0.5167 |
| `compute` | 4 | 0.1291 | 0.129 | 0.1324 | **0.1133** | 0.2709 | 0.266 |
| `compute` | 6 | 0.08616 | 0.08609 | 0.08825 | **0.07559** | 0.181 | 0.1775 |
| `compute` | 8 | 0.06508 | 0.06534 | 0.06638 | **0.05703** | 0.1363 | 0.1342 |
| `allocating` | 1 | 0.1018 | **0.03469** | 0.04036 | 0.04081 | 0.07243 | 0.08256 |
| `allocating` | 2 | 0.05223 | **0.0184** | 0.02389 | 0.02329 | 0.0467 | 0.0488 |
| `allocating` | 4 | 0.02694 | **0.01161** | 0.01658 | 0.01585 | 0.01581 | 0.03151 |
| `allocating` | 6 | 0.01918 | **0.006472** | 0.01562 | 0.01537 | 0.01332 | 0.02035 |
| `allocating` | 8 | 0.01393 | **0.004707** | 0.01611 | 0.01479 | 0.0142 | 0.01294 |
| `many_tasks` | 1 | 0.002315 | **0.002275** | 0.01711 | 0.01919 | 0.02407 | 0.03507 |
| `many_tasks` | 2 | **0.02089** | 0.02376 | 0.03002 | 0.0297 | 0.05498 | 0.05505 |
| `many_tasks` | 4 | 0.06574 | 0.0732 | 0.03313 | **0.02849** | 0.05961 | 0.07353 |
| `many_tasks` | 6 | 0.08243 | 0.09648 | **0.06034** | 0.06192 | 0.06056 | 0.07344 |
| `many_tasks` | 8 | 0.09814 | 0.09429 | 0.06941 | 0.0701 | **0.06276** | 0.07705 |
| `stream` | 1 | 0.01244 | 0.01191 | 0.01225 | 0.01327 | 0.01449 | **0.01184** |
| `stream` | 2 | 0.006454 | 0.01003 | 0.006515 | **0.006372** | 0.008795 | 0.00638 |
| `stream` | 4 | 0.008603 | 0.00902 | 0.00675 | **0.006636** | 0.007682 | 0.007801 |
| `stream` | 6 | **0.006501** | 0.00674 | 0.006684 | 0.006942 | 0.006945 | 0.00674 |
| `stream` | 8 | 0.006742 | 0.006557 | 0.006525 | **0.00648** | 0.00664 | 0.006486 |
| `matmul` | 1 | 0.2923 | **0.1844** | 0.2312 | 0.1887 | 0.2335 | 0.2289 |
| `matmul` | 2 | 0.1463 | 0.09403 | 0.1152 | **0.09311** | 0.1162 | 0.1166 |
| `matmul` | 4 | 0.0775 | 0.05627 | 0.05882 | **0.04759** | 0.05884 | 0.06167 |
| `matmul` | 6 | 0.05201 | **0.03296** | 0.04024 | 0.03373 | 0.04024 | 0.04042 |
| `matmul` | 8 | 0.039 | 0.02494 | 0.03113 | **0.02477** | 0.03102 | 0.03076 |
| `pfib` | 1 | 0.1178 | 0.118 | 0.1129 | **0.1126** | 0.1689 | 0.2121 |
| `pfib` | 2 | 0.0604 | 0.06052 | **0.05567** | 0.05641 | 0.07667 | 0.1019 |
| `pfib` | 4 | 0.03109 | 0.03182 | **0.02812** | 0.02832 | 0.03942 | 0.05241 |
| `pfib` | 6 | 0.02116 | 0.02127 | **0.01891** | 0.01901 | 0.02667 | 0.03576 |
| `pfib` | 8 | 0.01618 | 0.01611 | **0.01431** | 0.01446 | 0.0203 | 0.02757 |
| `atomic` | 1 | 0.0553 | **0.05487** | 0.056 | 0.05566 | 0.05848 | 0.05523 |
| `atomic` | 2 | 0.1477 | 0.1505 | **0.1307** | 0.14 | 0.133 | 0.1331 |
| `atomic` | 4 | 0.2757 | 0.3192 | 0.234 | **0.2237** | 0.2825 | 0.2951 |
| `atomic` | 6 | 0.3686 | 0.3631 | 0.3394 | **0.3253** | 0.3466 | 0.3461 |
| `atomic` | 8 | 0.36 | **0.3503** | 0.3928 | 0.3687 | 0.3867 | 0.3685 |
| `locked` | 1 | 0.02683 | 0.02684 | **0.01758** | 0.01773 | 0.02859 | 0.02839 |
| `locked` | 2 | 0.194 | 0.216 | 0.06337 | **0.05418** | 0.07069 | 0.06272 |
| `locked` | 4 | 0.5447 | 0.7903 | 0.2042 | 0.177 | **0.05733** | 0.05786 |
| `locked` | 6 | 0.8676 | 0.8906 | 0.3353 | 0.3338 | **0.05004** | 0.0577 |
| `locked` | 8 | 0.9497 | 0.9197 | 0.4672 | 0.4749 | **0.05026** | 0.0541 |
| `channel` | 1 | 0.04252 | 0.04692 | 0.04062 | **0.03968** | 0.05942 | 0.05768 |
| `channel` | 2 | 0.09371 | 0.09454 | 0.04536 | 0.04697 | **0.03113** | 0.03436 |
| `channel` | 4 | 0.0954 | 0.1023 | 0.06422 | **0.05602** | 0.07253 | 0.08074 |
| `channel` | 6 | 0.09236 | 0.09191 | 0.06522 | **0.05455** | 0.0861 | 0.08828 |
| `channel` | 8 | 0.08838 | 0.0886 | **0.05752** | 0.07168 | 0.08956 | 0.09065 |

## The science kernels

These are shaped like real simulation codes: a loop over time steps with a parallel loop in each step (so every step forks and joins), and no allocation in the hot loop. They tend to scale alike, which is why they fit one picture.

![Total core time of each science kernel, for C, C+opt, static, static+opt, Julia and JuliaC at 1, 2, 4, 6 and 8 threads](science_times.png)

| Kernel | Threads | $\color{#257de0}{\text{C (s)}}$ | $\color{#257de0}{\text{C+opt (s)}}$ | $\color{#A2142F}{\text{static (s)}}$ | $\color{#A2142F}{\text{static+opt (s)}}$ | $\color{#4aa832}{\text{Julia (s)}}$ | $\color{#4aa832}{\text{JuliaC (s)}}$ |
|---|---:|---:|---:|---:|---:|---:|---:|
| `nbody` | 1 | 0.1059 | 0.0585 | 0.1096 | **0.05809** | 0.1122 | 0.1118 |
| `nbody` | 2 | 0.05503 | **0.02929** | 0.05621 | 0.02964 | 0.05588 | 0.05651 |
| `nbody` | 4 | 0.02985 | 0.01714 | 0.0293 | **0.01552** | 0.02932 | 0.02927 |
| `nbody` | 6 | 0.01952 | 0.01101 | 0.02026 | **0.01069** | 0.02021 | 0.01972 |
| `nbody` | 8 | 0.01566 | 0.009104 | 0.01535 | **0.008354** | 0.01659 | 0.01592 |
| `heat` | 1 | **0.07551** | 0.0756 | 0.0759 | 0.0784 | 0.088 | 0.07872 |
| `heat` | 2 | 0.04914 | 0.05351 | 0.04098 | **0.04077** | 0.04988 | 0.04817 |
| `heat` | 4 | 0.05483 | 0.05174 | 0.05034 | 0.05635 | **0.03934** | 0.04061 |
| `heat` | 6 | 0.03513 | 0.033 | 0.03346 | 0.03351 | 0.03313 | **0.03221** |
| `heat` | 8 | 0.02643 | **0.02428** | 0.02685 | 0.02722 | 0.03326 | 0.03127 |
| `ising` | 1 | **0.03869** | 0.03893 | 0.04209 | 0.04264 | 0.04271 | 0.0418 |
| `ising` | 2 | **0.02137** | 0.02139 | 0.0236 | 0.02152 | 0.02412 | 0.02327 |
| `ising` | 4 | 0.01425 | 0.01518 | 0.01392 | 0.01261 | 0.01388 | **0.01258** |
| `ising` | 6 | 0.01157 | 0.01165 | 0.01026 | 0.009518 | 0.01079 | **0.009388** |
| `ising` | 8 | 0.01241 | 0.01273 | **0.009207** | 0.009252 | 0.01604 | 0.012 |
| `cg` | 1 | 0.4375 | 0.4323 | 0.4432 | **0.3486** | 0.4685 | 0.4588 |
| `cg` | 2 | 0.2671 | 0.2721 | 0.2445 | **0.1932** | 0.3034 | 0.2853 |
| `cg` | 4 | 0.2172 | 0.2462 | 0.1986 | **0.1853** | 0.2134 | 0.2255 |
| `cg` | 6 | 0.1999 | 0.1991 | 0.1644 | **0.159** | 0.1748 | 0.172 |
| `cg` | 8 | 0.1835 | 0.1855 | 0.1627 | **0.1478** | 0.2146 | 0.1964 |
| `mandelbrot` | 1 | 0.3231 | 0.3834 | 0.3369 | **0.3156** | 0.3432 | 0.3389 |
| `mandelbrot` | 2 | 0.1663 | 0.196 | 0.1684 | **0.1581** | 0.1681 | 0.1747 |
| `mandelbrot` | 4 | 0.08608 | 0.106 | 0.08772 | **0.08217** | 0.0879 | 0.08832 |
| `mandelbrot` | 6 | 0.05673 | 0.0672 | 0.05944 | **0.05515** | 0.05964 | 0.05931 |
| `mandelbrot` | 8 | 0.04313 | 0.05107 | 0.04538 | **0.04248** | 0.04545 | 0.04473 |
| `lorenz` | 1 | **0.128** | 0.1319 | 0.1659 | 0.1339 | 0.1688 | 0.1671 |
| `lorenz` | 2 | 0.06568 | 0.0665 | 0.08291 | **0.06496** | 0.08354 | 0.08647 |
| `lorenz` | 4 | 0.0347 | 0.03772 | 0.0438 | **0.03391** | 0.0439 | 0.04516 |
| `lorenz` | 6 | **0.02264** | 0.02291 | 0.02953 | 0.02276 | 0.02972 | 0.02928 |
| `lorenz` | 8 | **0.01706** | 0.01723 | 0.02202 | 0.01771 | 0.02325 | 0.02214 |
| `md` | 1 | 0.401 | **0.3731** | 0.4557 | 0.3867 | 0.4635 | 0.4486 |
| `md` | 2 | 0.2077 | 0.1923 | 0.2338 | **0.1863** | 0.2386 | 0.2345 |
| `md` | 4 | 0.1161 | 0.1032 | 0.1244 | **0.09914** | 0.127 | 0.1254 |
| `md` | 6 | 0.07686 | 0.07109 | 0.08922 | **0.06972** | 0.08907 | 0.08623 |
| `md` | 8 | 0.06038 | **0.05572** | 0.07111 | 0.05925 | 0.07017 | 0.06766 |
| `psort` | 1 | **0.3021** | 0.3028 | 0.3229 | 0.3336 | 0.3192 | 0.319 |
| `psort` | 2 | 0.1696 | **0.1696** | 0.1737 | 0.175 | 0.178 | 0.1789 |
| `psort` | 4 | 0.1225 | 0.1182 | 0.1089 | **0.107** | 0.1104 | 0.1121 |
| `psort` | 6 | 0.1007 | 0.09858 | 0.09095 | **0.08989** | 0.09343 | 0.09222 |
| `psort` | 8 | 0.09051 | 0.08997 | 0.07901 | **0.07702** | 0.07859 | 0.07855 |
| `monte_carlo` | 1 | 0.1855 | 0.1936 | 0.1932 | **0.1389** | 0.195 | 0.194 |
| `monte_carlo` | 2 | 0.09584 | 0.09885 | 0.09905 | **0.06719** | 0.0995 | 0.09909 |
| `monte_carlo` | 4 | 0.04984 | 0.05369 | 0.05088 | **0.03443** | 0.05132 | 0.05128 |
| `monte_carlo` | 6 | 0.03301 | 0.03413 | 0.03411 | **0.02408** | 0.03433 | 0.03421 |
| `monte_carlo` | 8 | 0.02499 | 0.02575 | 0.02634 | **0.0195** | 0.02564 | 0.02624 |

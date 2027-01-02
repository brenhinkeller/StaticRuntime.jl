// Written by `compile_shlib` (StaticRuntime.jl), with the library: the types of its functions, as Julia has them (its arguments are named as in Julia, or `arg1`, ... in order).
export interface Library {
  render_(counts: Float32Array | bigint | null, width: number | bigint, height: number | bigint, cr: number, ci: number, step: number, maxit: number | bigint): void;
  render_threads_(counts: Float32Array | bigint | null, width: number | bigint, height: number | bigint, cr: number, ci: number, step: number, maxit: number | bigint): void;
}

/** loads the library that is next to this file */
export function load(options?: { imports?: Record<string, (...args: any[]) => any> }): Promise<Library>;

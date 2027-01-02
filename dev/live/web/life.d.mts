// Written by `compile_shlib` (StaticRuntime.jl), with the library: the types of its functions, as Julia has them (its arguments are named as in Julia, or `arg1`, ... in order).
export interface Library {
  step_(next: Uint8Array | string | bigint | null, cells: Uint8Array | string | bigint | null, width: number | bigint, height: number | bigint): void;
  population(cells: Uint8Array | string | bigint | null, n: number | bigint): number | bigint;
}

/** loads the library that is next to this file */
export function load(options?: { imports?: Record<string, (...args: any[]) => any> }): Promise<Library>;

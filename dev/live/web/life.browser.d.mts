// Written by `compile_shlib` (StaticRuntime.jl), with the library: the types of its functions, as Julia has them (its arguments are named as in Julia, or `arg1`, ... in order).
export interface LoadOptions {
  /** the functions of the page that Julia calls (`@jsimport`), by their names */
  imports?: Record<string, (...args: any[]) => any>;
  stdout?: (text: string) => void;
  stderr?: (text: string) => void;
  env?: Record<string, string>;
}

export interface Library {
  step_(next: Uint8Array | string | bigint | null, cells: Uint8Array | string | bigint | null, width: number | bigint, height: number | bigint): void;
  population(cells: Uint8Array | string | bigint | null, n: number | bigint): number | bigint;
  /** the files that the library has, which are in memory */
  files: { readFile(path: string): Uint8Array; list(path?: string): string[]; fs: unknown };
}

/** the module of the library, as a URL or a path to fetch, a `Response`, or its bytes */
export function load(source: string | URL | Response | ArrayBuffer | Uint8Array | WebAssembly.Module, options?: LoadOptions): Promise<Library>;
/** throws where the engine has no relaxed `fma` that fuses (which the library needs) */
export function checkRelaxedFma(bytes: Uint8Array): void;

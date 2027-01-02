// Written by `compile_shlib` (StaticRuntime.jl), with the library: the types of its functions, as Julia has them (its arguments are named as in Julia, or `arg1`, ... in order).
export interface Result<T> { value: T; seconds: number }
export interface WorkerOptions {
  /** one library for every call, so that what a call leaves in it is there for the next */ keep?: boolean;
  /** where the files of the library are, for a page that has them under other names */ files?: { browser?: string; wasm?: string };
}
export type Latest<T> = Result<T> | { superseded: true }

export class Julia {
  constructor(handlers?: Record<string, (...args: any[]) => void>, options?: WorkerOptions);
  render_(counts: Float32Array | bigint | null, width: number | bigint, height: number | bigint, cr: number, ci: number, step: number, maxit: number | bigint): Promise<{ value: void; seconds: number }>;
  render_threads_(counts: Float32Array | bigint | null, width: number | bigint, height: number | bigint, cr: number, ci: number, step: number, maxit: number | bigint): Promise<{ value: void; seconds: number }>;
  /** a function of the library by its name: a typed array that is given is written into when the promise is resolved */
  call(name: string, ...args: unknown[]): Promise<Result<unknown>>;
  /** the same for a slider: one call runs at a time, and of those made while it runs only the last is made, the others being answered with `{ superseded: true }` */
  latest(name: string, ...args: unknown[]): Promise<Latest<unknown>>;
  /** a function that is called again when an input (an element of a form, an `Observable` of Bonito, or a function) changes: `render` is given each result that is not replaced, and the values of the call */
  bind(name: string, args: unknown[], options?: { render?: (result: Result<unknown>, ...values: unknown[]) => void; on?: unknown[]; onerror?: (error: Error) => void }): { update(): Promise<void>; stop(): void };
  /** stops what runs, and fails what waits */
  terminate(): void;
}

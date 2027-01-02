// The library of `life.jl`, used from TypeScript (Node.js 24 or later runs this file by removing the types: `node check.ts`). `build.jl` wrote `site/life.d.mts` with the library,
// which gives the types of its functions: the arrays are `Uint8Array`s, the sizes `number | bigint` (an `Int` of Julia is 64 bits), and what `population` returns is the same.
import { load } from './site/life.mjs';

const life = await load();
const width = 8, height = 8;
let cells = new Uint8Array(width * height);
// a glider
for (const [x, y] of [[1, 0], [2, 1], [0, 2], [1, 2], [2, 2]]) cells[y * width + x] = 1;

for (let generation = 0; generation <= 4; generation++) {
  const alive = Number(life.population(cells, cells.length));
  console.log(`generation ${generation}: ${alive} alive, ${Array.from(cells).join('')}`);
  const next = new Uint8Array(cells.length);
  life.step_(next, cells, width, height);
  cells = next;
}

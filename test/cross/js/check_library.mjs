// `node js/check_library.mjs path/to/library.mjs`: calls the functions of `library_tests.jl`, and exits with a status of 1 where one does not do what it should
import { pathToFileURL } from 'node:url';
const { load } = await import(pathToFileURL(process.argv[2]));
const seen = [];
let library;
const imports = {
  progress: (step, total, fraction) => { seen.push([step, total, fraction]); if (total === 99) library.checked(4); if (total === 98) return undefined; return step < 3; },
  narrow: (a, b, c, x) => { seen.push([a, b, c, x]); return a - 1; },
  done: () => { seen.push('done'); },
  path: (...given) => { seen.push(given); },
  samples: (n) => new Float64Array(n).map((_, i) => i + 0.5),
  counts: (n) => new Int32Array([n, 2 * n, -n]),
  flags: () => new Uint8Array([1, 0, 1, 1]),
  greeting: (name) => (name === 'wörld' ? 'héllo ' + name : 7),
};
const lib = await load({ imports });
let failed = false;
const check = (what, got, want) => { if (String(got) !== String(want)) { failed = true; console.log(`FAILED ${what}: got ${got}, want ${want}`); } };
const throws = (what, f) => { try { f(); check(what, 'no error', 'an error'); } catch (e) { return e.message; } return ''; };
check('a typed array', lib.total(new Float64Array([1, 2, 3.5]), 3), 6.5);
const x = new Float64Array([3, 1, 2]);
check('no result', lib.sorted_(x, 3), undefined);
check('a result in an array', x, '1,2,3');
check('a string', lib.shout('héllo'), 5);
check('a Bool', [lib.even(4), lib.even(-3)], 'true,false');
for (let k = 1; k <= 30; k++) lib.remember(k);
check('state between calls', lib.remember(1000), [...Array(30).keys()].reduce((s, i) => s + 3 * String(i + 1).length, 12));
check('a function', lib.checked(16), 4);
throws('the wrong type', () => lib.total([1, 2], 2));
check('a call after an argument of the wrong type', lib.checked(9), 3);
throws('an error', () => lib.checked(-1));
check('a call after an error', throws('stopped', () => lib.checked(1)).includes('load it again'), true);
check('loading again', (await load({ imports })).checked(25), 5);

// functions of the page
library = await load({ imports });
check('a function of the page stops a loop', library.steps(10), 3);
check('what it was given', JSON.stringify(seen), '[[1,10,0.1],[2,10,0.2],[3,10,0.3],"done"]');
seen.length = 0;
check('narrow values', [library.narrowed(5), JSON.stringify(seen)], '-6,[[-5,65535,true,1.5]]');
check('entering the library again', throws('re-entry', () => library.steps(99)).includes("can't be entered again"), true);
library = await load({ imports });
check('a result of the wrong type', throws('wrong type', () => library.steps(98)).includes('has to return a Bool'), true);
seen.length = 0;
library = await load({ imports });
library.send(3);
const described = seen.map((given) => given.map((x) => (typeof x === 'string' ? JSON.stringify(x) : `${x.constructor.name}[${x}]`)).join(' '));
check('arrays and a string', described[0], 'Float64Array[0.5,1,1.5] BigInt64Array[1,2,3] Uint8Array[1,0,1] Float32Array[1,2,3] "påth 3"');
check('empty arrays, and the first is not changed', described[1] + ' ' + seen[0][0][0], 'Float64Array[-1,1,1.5] BigInt64Array[] Uint8Array[] Float32Array[] "" 0.5');
// arrays and strings that the page returns
const answers = async (replaced, n = 4) => {
  const given = await load({ imports: { ...imports, ...replaced } });
  try { return given.fetched(n); } catch (e) { return e.message; }
};
// (8000 for the sum of the samples, 8 and 3 elements of the counts, 3 flags, and the 13 bytes of the string)
check('what the page returned', await answers({}), 3013308008000);
check('an array of the wrong type', String(await answers({ samples: () => [1, 2] })).includes('has to return a Vector{Float64}'), true);
check('a string that is not one', String(await answers({ greeting: () => 7 })).includes('has to return a String'), true);
check('nothing', String(await answers({ flags: () => undefined })).includes('has to return a Vector{Bool}'), true);
check('a missing function', await load().then(() => 'loaded', (e) => e.message.includes('give it as imports.')), true);
console.log(failed ? 'failed' : 'ok');
process.exitCode = failed ? 1 : 0;

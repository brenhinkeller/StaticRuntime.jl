// the functions of a library: `const library = await load(); library.name(...)`
export async function load({ imports } = {}) {
  const host = instantiate(platform, fs.readFileSync(wasmPath), imports);
  host.instance.exports.__static_init();
  return wrapLibrary(host, SIGNATURES);
}

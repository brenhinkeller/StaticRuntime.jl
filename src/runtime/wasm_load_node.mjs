// the functions of a library: `const library = await load(); library.name(...)`
export async function load() {
  const host = instantiate(platform, fs.readFileSync(wasmPath));
  host.instance.exports.__static_init();
  return wrapLibrary(host, SIGNATURES);
}

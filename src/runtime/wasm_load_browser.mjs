// the functions of a library: `const library = await load('name.wasm', { stdout }); library.name(...)`. `library.files` is the files that it has, which are in memory
export async function load(source, options = {}) {
  const { bytes, platform, results } = await browserPlatform(source, options);
  const host = instantiate(platform, bytes, options.imports);
  host.instance.exports.__static_init();
  return Object.assign(wrapLibrary(host, SIGNATURES), { files: results });
}

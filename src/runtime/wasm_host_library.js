// The functions of a library for wasm64 (`compile_shlib`), called from JavaScript with ordinary values. `signatures` says what each takes and returns, by the names of Julia's types (`Int64`, `Float64`,
// `Ptr{Float64}`, ...). For a pointer to numbers, a typed array of that element type is copied into the memory of the library for the call, and copied back after it (so it is where results are written too);
// a string is its UTF-8 bytes with a zero after them, for `Ptr{UInt8}`; `null` is a null pointer; a `BigInt` is an address as it is. A function that stops the program (an error that is not caught) leaves the
// library unusable, as it would a process: the calls after it throw, and the library has to be loaded again.
const TYPED_ARRAYS = { Int8: Int8Array, UInt8: Uint8Array, Int16: Int16Array, UInt16: Uint16Array, Int32: Int32Array, UInt32: Uint32Array, Int64: BigInt64Array, UInt64: BigUint64Array, Float32: Float32Array, Float64: Float64Array };

// the accessor of a `DataView` for a type: the values of the integers that are narrower than 8 bytes are in the low bytes of their slot
const accessor = (type) => (type.startsWith('Ptr{') || type === 'UInt64' ? 'BigUint64' : type === 'Int64' ? 'BigInt64' : type === 'Bool' ? 'Uint8' : type.startsWith('U') ? type.replace('UInt', 'Uint') : type);
const setSlot = (view, at, type, value) => view[`set${accessor(type)}`](at, value, true);
const getSlot = (view, at, type) => view[`get${accessor(type)}`](at, true);

function wrapLibrary(host, signatures) {
  let stopped = null, running = null;
  const safe = (x) => (x >= BigInt(Number.MIN_SAFE_INTEGER) && x <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(x) : x);
  function toWasm(value, type, copies, where) {
    if (type.startsWith('Ptr{')) {
      if (value === null) return 0n;
      if (typeof value === 'bigint') return value;
      const element = type.slice(4, -1), TypedArray = TYPED_ARRAYS[element];
      let bytes;
      if (typeof value === 'string' && (element === 'UInt8' || element === 'Int8')) bytes = new TextEncoder().encode(value + '\0');
      else if (TypedArray && value instanceof TypedArray) bytes = new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
      else throw new TypeError(`${where} is a ${type}: give ${TypedArray ? `a ${TypedArray.name}, ` : ''}null or an address (a BigInt)`);
      const address = host.allocate(BigInt(bytes.length));
      if (address === 0n) throw new RangeError('out of memory');
      host.bytes().set(bytes, Number(address));
      copies.push({ address, bytes: typeof value === 'string' ? null : bytes });
      return address;
    }
    if (type === 'Float64' || type === 'Float32') {
      if (typeof value !== 'number') throw new TypeError(`${where} is a ${type}: give a number`);
      return value;
    }
    if (type === 'Bool') return value ? 1 : 0;
    if (typeof value !== 'bigint' && !Number.isInteger(value)) throw new TypeError(`${where} is an ${type}: give an integer`);
    return type === 'Int64' || type === 'UInt64' ? BigInt(value) : Number(value);
  }
  function fromWasm(value, type) {
    if (type === 'Bool') return value !== 0;
    if (type === 'Int64' || type === 'UInt64') return safe(value);
    return value;
  }
  const library = {};
  Object.entries(signatures).forEach(([name, { args, ret }], k) => {
    library[name] = (...values) => {
      if (stopped) throw new Error(`the library stopped in an earlier call of ${stopped}: load it again`);
      if (running) throw new Error(`${name} was called by a function that ${running} called: a library can't be entered again`);
      if (values.length !== args.length) throw new TypeError(`${name} takes ${args.length} arguments, not ${values.length}`);
      const copies = [];
      try {
        const converted = values.map((v, i) => toWasm(v, args[i], copies, `argument ${i + 1} of ${name}`));
        let result;
        running = name;
        try {
          // (a slot of 8 bytes for each argument, and one for the result)
          const slots = host.allocate(BigInt(8 * (converted.length + 1))), at = Number(slots);
          converted.forEach((v, i) => setSlot(host.view(), at + 8 * i, args[i], v));
          const out = at + 8 * converted.length;
          host.instance.exports.static_library_call(BigInt(k + 1), slots, BigInt(out));
          result = ret === 'Nothing' ? undefined : getSlot(host.view(), out, ret);
          host.release(slots);
        } catch (e) {
          stopped = name;
          if (e instanceof host.Exit) throw new Error(`${name} stopped with status ${e.code} (what it said is on the standard error)`);
          throw e;
        } finally {
          running = null;
          host.flush();
        }
        for (const c of copies) if (c.bytes) c.bytes.set(host.bytes().subarray(Number(c.address), Number(c.address) + c.bytes.length));
        return fromWasm(result, ret);
      } finally {
        for (const c of copies) host.release(c.address);
      }
    };
  });
  return library;
}

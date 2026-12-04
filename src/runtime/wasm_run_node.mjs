// what a program does after its host is defined
process.exitCode = runProgram(platform, fs.readFileSync(wasmPath), [wasmPath, ...process.argv.slice(2)]);

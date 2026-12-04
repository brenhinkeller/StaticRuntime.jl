export async function run(source, options = {}) {
  const { bytes, platform, finish, results } = await browserPlatform(source, options);
  const exitCode = runProgram(platform, bytes, ['program', ...(options.args ?? [])]);
  finish();
  return { exitCode, ...results };
}

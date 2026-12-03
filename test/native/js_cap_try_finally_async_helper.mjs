// Helper for js_cap_try_finally_async.march: a promise that settles on a
// later macrotask, so code after the call really runs after other code.
export async function delayAdd(a, b) {
  await new Promise((r) => setTimeout(r, 1));
  return a + b;
}

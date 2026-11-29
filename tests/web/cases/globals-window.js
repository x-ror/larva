// The Window profile's global surface: no Node name is reachable from a page, and
// the Web APIs this suite covers are, against what a Chrome page sees. Each name is
// read twice: as a property of the global object, and as a free name from this
// script's own scope (a direct eval resolves it through the whole scope chain, as a
// bare `typeof name` here would). A name one way reaches and the other does not — a
// global lexical binding, a module-style wrapper handing the script `require` or
// `process` as parameters — is a divergence on its own. An indirect eval would see
// only the global scope and miss the wrapper.
const both = (name) => typeof globalThis[name] + ' ' + eval('typeof ' + name);
const names = [
  'process',
  'require',
  'module',
  'exports',
  '__filename',
  '__dirname',
  'Buffer',
  'global',
  'setImmediate',
  'clearImmediate',
  '__lava_precache',
  '__lavaDrainNextTicks',
  '__lava_tl_drain',
];
for (const name of names) print(name + ' ' + both(name));

const web = [
  'fetch',
  'Request',
  'Response',
  'Headers',
  'URL',
  'URLSearchParams',
  'ReadableStream',
  'WritableStream',
  'TransformStream',
  'TextEncoder',
  'TextDecoder',
  'Blob',
  'File',
  'AbortController',
  'AbortSignal',
  'structuredClone',
  'atob',
  'btoa',
  'queueMicrotask',
  'setTimeout',
  'setInterval',
  'clearTimeout',
  'clearInterval',
];
for (const name of web) print(name + ' ' + both(name));
print('crypto ' + typeof crypto + ' ' + typeof crypto.getRandomValues);
print('performance ' + typeof performance + ' ' + typeof performance.now);
print('console ' + typeof console + ' ' + typeof console.log);

// Which argument forms of clearTimeout(id) reach timer `id`, and what a conversion that
// fails throws. The id is a WebIDL `long`: ToNumber, truncation and modulo 2^32, so
// every numeric spelling of N cancels it, N ± 2^32 and N + 2^33 included. A BigInt (or
// its wrapper), a Symbol, an object with no primitive and a non-callable
// Symbol.toPrimitive throw a TypeError with the binding's prefix; an error valueOf
// throws propagates as it is. Each timer is armed for 1 ms and checked 30 ms later.
// Moved from pkg/runtime js_clear_globals_read_an_id_like_chrome, which compared the
// same script with a hand-made Chrome recording.
const forms = [
  ['N', (id) => id],
  ['"N"', (id) => String(id)],
  ['"N.0"', (id) => id + '.0'],
  ['" N"', (id) => ' ' + id],
  ['"0xN"', (id) => '0x' + id.toString(16)],
  ['"+N"', (id) => '+' + id],
  ['"0N"', (id) => '0' + id],
  ['N+0.5', (id) => id + 0.5],
  ['N+2^32', (id) => id + 4294967296],
  ['N-2^32', (id) => id - 4294967296],
  ['N+2^33', (id) => id + 8589934592],
  ['[N]', (id) => [id]],
  ['String obj', (id) => new String(String(id))],
  ['BigInt', (id) => BigInt(id)],
  ['BigInt obj', (id) => Object(BigInt(id))],
  ['Symbol', () => Symbol()],
  [
    'throwing valueOf',
    () => ({
      valueOf() {
        throw new RangeError('from valueOf');
      },
    }),
  ],
  [
    'no primitive',
    () => ({
      valueOf() {
        return {};
      },
      toString() {
        return {};
      },
    }),
  ],
  ['bad toPrimitive', () => ({ [Symbol.toPrimitive]: 1 })],
];
const fired = {};
const threw = {};
for (const [name, f] of forms) {
  const id = +setTimeout(() => {
    fired[name] = true;
  }, 1);
  try {
    clearTimeout(f(id));
  } catch (e) {
    threw[name] = e.name + ': ' + e.message;
  }
  // V8 renders the offending value and object into this one message, which Lava does
  // not (clear_timeout_web_cb's Deviates: line); only the binding prefix is compared.
  if (name === 'bad toPrimitive' && threw[name]) {
    threw[name] = threw[name].slice(0, threw[name].indexOf(':', 11) + 1);
  }
}
const iv = +setInterval(() => {
  fired.interval = true;
  clearInterval(iv);
}, 1);
clearInterval(iv + 0.25);
let intervalThrew = 'no throw';
try {
  clearInterval(Symbol());
} catch (e) {
  intervalThrew = e.name + ': ' + e.message;
}
setTimeout(() => {
  for (const [n] of forms) {
    print(n + ': ' + (fired[n] ? 'fired' : 'cancelled') + (threw[n] ? ' (' + threw[n] + ')' : ''));
  }
  print('interval+0.25: ' + (fired.interval ? 'fired' : 'cancelled'));
  print('clearInterval(Symbol): ' + intervalThrew);
}, 30);

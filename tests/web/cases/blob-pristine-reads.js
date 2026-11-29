// Blob and the blob: URL registry must not call a REPLACED global or prototype method
// at call time. Every spy forwards to the original, so the only observable is whether
// it was called; the log is printed after the spies are lifted. The object-URL id is
// printed only by its shape.
// Ported from tests/node-compat/cases/78-blob-pristine-reads.js (node:crypto,
// node:buffer.resolveObjectURL and process.platform have no page counterpart).
const log = [];
let armed = false;
const RA = Reflect.apply;
const restore = [];
function spyMethod(owner, key, label) {
  const orig = owner[key];
  restore.push(() => (owner[key] = orig));
  owner[key] = function (...args) {
    if (armed) log.push(label);
    return RA(orig, this, args);
  };
}
spyMethod(globalThis.crypto, 'randomUUID', 'crypto.randomUUID');
spyMethod(ArrayBuffer, 'isView', 'ArrayBuffer.isView');
spyMethod(Map.prototype, 'set', 'Map.prototype.set');
spyMethod(Map.prototype, 'get', 'Map.prototype.get');
spyMethod(Map.prototype, 'delete', 'Map.prototype.delete');
spyMethod(String.prototype, 'charCodeAt', 'String.prototype.charCodeAt');
spyMethod(String.prototype, 'toLowerCase', 'String.prototype.toLowerCase');
const StringOrig = String;
globalThis.String = function (v) {
  if (armed) log.push('String');
  return StringOrig(v);
};
Object.defineProperty(ArrayBuffer, Symbol.hasInstance, {
  configurable: true,
  value(v) {
    if (armed) log.push('ArrayBuffer[Symbol.hasInstance]');
    return Function.prototype[Symbol.hasInstance].call(ArrayBuffer, v);
  },
});

armed = true;
const u8 = new Uint8Array([0x61, 0x62, 0x63, 0x64]);
const blob = new Blob(
  ['x\ny', u8.subarray(1, 3), new DataView(u8.buffer, 2, 2), new ArrayBuffer(2), 7],
  { type: 'Text/Plain' },
);
const url = URL.createObjectURL(blob);
URL.revokeObjectURL(url);
armed = false;

globalThis.String = StringOrig;
delete ArrayBuffer[Symbol.hasInstance];
for (const r of restore) r();
print('log: ' + JSON.stringify(log));
print('size: ' + blob.size + ' type: ' + blob.type);
print('url shape: ' + url.startsWith('blob:' + ORIGIN + '/'));

// A view part's window is the view's own, not what the %TypedArray% and DataView
// byteOffset/byteLength accessors answer: forged to select the start of the backing
// store, they would hand the Blob "SECRE" instead of each view's "ab".
const TA = Object.getPrototypeOf(Uint8Array.prototype);
const saved = [];
function forge(owner, key, value) {
  saved.push([owner, key, Object.getOwnPropertyDescriptor(owner, key)]);
  Object.defineProperty(owner, key, {
    configurable: true,
    get() {
      return value;
    },
  });
}
const backing = new Uint8Array([0x53, 0x45, 0x43, 0x52, 0x45, 0x54, 0x61, 0x62]); // SECRETab
const view = backing.subarray(6, 8);
const dv = new DataView(backing.buffer, 6, 2);
forge(TA, 'byteOffset', 0);
forge(TA, 'byteLength', 6);
forge(DataView.prototype, 'byteOffset', 0);
forge(DataView.prototype, 'byteLength', 6);
const windowed = new Blob([view, dv]);
for (const [o, k, d] of saved) Object.defineProperty(o, k, d);
windowed.text().then((s) => print('view windows: ' + JSON.stringify(s) + ' size ' + windowed.size));

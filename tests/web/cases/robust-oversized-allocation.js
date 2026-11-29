// A Blob part shaped like a huge byte array, an object whose length is 2**53, is no
// buffer: the (Blob or BufferSource or USVString) union turns it into the string
// "[object Object]", and nothing is reserved for its length. A part converter that
// took any array-like for bytes would try to copy 2**53 of them.
// The typed-array and ArrayBuffer requests past 2**53 - 1 this case used to print
// (RangeError each, before any memory is reserved) are JSC's own checks; they passed
// with every line of Larva's code deleted, so they went (PR 3w of #178).
const part = { length: 2 ** 53 };
try {
  const blob = new Blob([part]);
  blob
    .text()
    .then((s) => print('huge array-like part: size ' + blob.size + ' ' + JSON.stringify(s)));
} catch (e) {
  print('huge array-like part: ' + e.constructor.name);
}

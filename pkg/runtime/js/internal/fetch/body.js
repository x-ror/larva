// The Body mixin Request and Response share, plus the byte/stream plumbing behind it
// (bytes <-> text, chunk coercion, the transport-fed response stream) — the Lava side
// of undici's lib/web/fetch/body.js. The fetch driver (internal/fetch) also takes
// concatChunks/chunkToBytes/makeTransportStream from here, so there is one copy.
//
// Request's and Response's state lives in one record per object, held in a WeakMap
// only these modules reach (newState/stateOf), not in own properties: a page reads
// Blink's attributes off the prototypes and finds nothing on the instance, and the
// record doubles as the brand check every member makes ("Illegal invocation" on a
// foreign receiver, Chrome 158).
(function (require, module) {
  'use strict';

  // The public Web Streams implementation (internal/webstreams/index.js). fetch builds
  // response bodies and consumes request bodies through this same ReadableStream
  // type, so `response.body` is a real, standard ReadableStream — not a fetch-only
  // fork. The `_internal` helpers let the transport drive a stream's controller
  // (enqueue/close/error + desiredSize backpressure) without re-implementing the
  // controller plumbing here.
  var webStreams = require('internal/webstreams/index');
  var streamInternal = webStreams._internal;
  var P = require('internal/primordials');
  var StringP = P.String;
  var Uint8ArrayP = P.Uint8Array;
  var ArrayBufferP = P.ArrayBuffer;
  var ArrayBufferIsView = P.ArrayBufferIsView;
  var ArrayBufferPrototypeGetByteLength = P.ArrayBufferPrototypeGetByteLength;
  var ArrayPrototypePush1 = P.ArrayPrototypePush1;
  var JSONParse = P.JSONParse;
  var ObjectDefineProperty = P.ObjectDefineProperty;
  var ObjectGetOwnPropertyDescriptor = P.ObjectGetOwnPropertyDescriptor;
  var ReflectOwnKeys = P.ReflectOwnKeys;
  var PromiseReject = P.PromiseReject;
  var PromiseResolve = P.PromiseResolve;
  var StringPrototypeCharCodeAt = P.StringPrototypeCharCodeAt;
  var TypedArrayPrototypeGetBuffer = P.TypedArrayPrototypeGetBuffer;
  var TypedArrayPrototypeGetByteOffset = P.TypedArrayPrototypeGetByteOffset;
  var TypedArrayPrototypeGetByteLength = P.TypedArrayPrototypeGetByteLength;
  var Uint8ArrayPrototypeSet = P.Uint8ArrayPrototypeSet;
  var WeakMapPrototypeGet = P.WeakMapPrototypeGet;
  var WeakMapPrototypeSet = P.WeakMapPrototypeSet;
  var SymbolAsyncIterator = P.Symbol.asyncIterator;

  var webErrors = require('internal/web_errors');
  var typeError = webErrors.typeError;
  var illegalInvocation = webErrors.illegalInvocation;

  var TEXT_PLAIN = 'text/plain;charset=UTF-8';
  var FORM_URLENCODED = 'application/x-www-form-urlencoded;charset=UTF-8';

  // Shared, lazily-created codecs. TextEncoder.encode / TextDecoder.decode
  // (non-streaming) are stateless across calls, so a single instance each is
  // reused across every body conversion instead of allocating one per call —
  // the previous per-call `new TextEncoder()/new TextDecoder()` sat on the hot
  // path (every Request/Response body, every .text()/.json()). They are created
  // on first use rather than at load time: loader.js may eager-require this
  // module before encoding.js installs the TextEncoder/TextDecoder globals, so
  // capturing them at load time would cache null and silently fall back to a
  // (wrong) latin1 round-trip (issue #43). getEncoder/getDecoder return null
  // only if the global never appears, in which case the latin1 fallbacks apply.
  var sharedEncoder = null;
  var sharedDecoder = null;
  function getEncoder() {
    if (sharedEncoder === null && typeof TextEncoder !== 'undefined')
      sharedEncoder = new TextEncoder();
    return sharedEncoder;
  }
  function getDecoder() {
    if (sharedDecoder === null && typeof TextDecoder !== 'undefined')
      sharedDecoder = new TextDecoder();
    return sharedDecoder;
  }

  // --- per-object state --------------------------------------------------------------

  var states = new P.WeakMap();

  // newState registers `target` as a `kind` ('Request' or 'Response') and returns its
  // record; stateOf answers the record, or undefined for any other object.
  function newState(target, kind) {
    var state = {
      __proto__: null,
      kind: kind,
      bodyStream: null,
      bodyBytes: null,
      bodyUsed: false,
      headers: null,
    };
    WeakMapPrototypeSet(states, target, state);
    return state;
  }

  function stateOf(target, kind) {
    if (target === null || (typeof target !== 'object' && typeof target !== 'function')) {
      return undefined;
    }

    var state = WeakMapPrototypeGet(states, target);
    return state !== undefined && state.kind === kind ? state : undefined;
  }

  // --- extracting a body -------------------------------------------------------------

  function isBlob(value) {
    return require('internal/blob').isBlob(value);
  }

  // A FormData body's multipart bytes and Content-Type, or null for any other body.
  // Request and Response extract it before anything else looks at the body: the
  // boundary in the type must be the one in the bytes.
  function extractFormData(body) {
    return require('internal/formdata').extractFormData(body);
  }

  function isURLSearchParams(value) {
    return value instanceof require('internal/url').URLSearchParams;
  }

  // The Content-Type the fetch standard's "extract a body" gives `body`: a string's,
  // a URLSearchParams', or a Blob's own type when it has one; null otherwise (bytes,
  // streams, an absent body). Chrome 158: tests/web/cases/fetch-body-utf8,
  // fetch-classes, fetch-network.
  function extractContentType(body) {
    if (body === null || body === undefined) return null;
    if (typeof body === 'string') return TEXT_PLAIN;
    if (isBlob(body)) {
      var type = require('internal/blob').typeOf(body);
      return type === '' ? null : type;
    }

    if (isURLSearchParams(body)) return FORM_URLENCODED;
    if (body instanceof ArrayBufferP || ArrayBufferIsView(body)) return null;
    if (streamInternal.isReadableStream(body)) return null;
    // A Lava-only async-iterable request body (isStreamLikeBody) carries no type.
    if (typeof body === 'object' && typeof body[SymbolAsyncIterator] === 'function') return null;
    // Anything else is stringified (WebIDL's USVString arm of BodyInit).
    return TEXT_PLAIN;
  }

  // Body storage stays byte-exact; request bodies and response bytes must not
  // round-trip through latin1 text. Only an absent body (null/undefined) is null: an
  // empty one — '', an empty Blob, a zero-length buffer — is zero bytes, so its
  // `body` is an empty stream, as the fetch standard's "extract a body" gives it and
  // Chrome 158 shows (tests/web/cases/fetch-body-empty).
  function bodyToBytes(body) {
    if (body === null || body === undefined) return null;
    if (body instanceof Uint8ArrayP) return body;
    if (body instanceof ArrayBufferP) return new Uint8ArrayP(body);
    if (ArrayBufferIsView(body)) {
      return new Uint8ArrayP(
        TypedArrayPrototypeGetBuffer(body),
        TypedArrayPrototypeGetByteOffset(body),
        TypedArrayPrototypeGetByteLength(body),
      );
    }

    // A Blob/File body: join its in-memory chunks synchronously. Lava's Blob keeps
    // its bytes in memory, so no async read is needed. Branded by its private field
    // (internal/blob), not `instanceof` the replaceable global. A Blob used as a
    // *request* body instead takes Request's async streamBody path and never reaches
    // here.
    var blobBytes = require('internal/blob').blobBytes(body);
    if (blobBytes !== null) return blobBytes;
    var text = typeof body === 'string' ? body : StringP(body);
    var encoder = getEncoder();
    if (encoder) return encoder.encode(text);
    var bytes = new Uint8ArrayP(text.length);
    for (var i = 0; i < text.length; i++) bytes[i] = StringPrototypeCharCodeAt(text, i) & 0xff;
    return bytes;
  }

  // initBody stores `bodyInit` on `state`: EITHER an in-memory byte body (bodyBytes,
  // the fast path for JS-constructed bodies and buffered request bodies) OR a
  // streaming body (bodyStream, fed by the transport or handed in by the page). The
  // buffered readers drain the stream when present, so streaming and buffering share
  // one consumption path and a body is consumed at most once.
  function initBody(state, bodyInit) {
    if (streamInternal.isReadableStream(bodyInit)) {
      state.bodyStream = bodyInit;
      state.bodyBytes = undefined;
    } else {
      state.bodyStream = null;
      state.bodyBytes = bodyToBytes(bodyInit); // Uint8Array | null
    }

    state.bodyUsed = false;
  }

  // bytesToText UTF-8 decodes stored bytes (matches Node's Body.text(); a latin1
  // fallback keeps things working if TextDecoder is somehow unavailable).
  function bytesToText(bytes) {
    if (bytes === null || bytes === undefined) return '';
    var decoder = getDecoder();
    if (decoder) return decoder.decode(bytes);
    var s = '';
    for (var i = 0; i < bytes.length; i++) s += StringP.fromCharCode(bytes[i]);
    return s;
  }

  // concatChunks joins an array of Uint8Array chunks into one. Returns null for an
  // empty list (an absent body) and the single chunk as-is when there is only one.
  function concatChunks(chunks) {
    if (chunks.length === 0) return null;
    if (chunks.length === 1) return chunks[0];
    var total = 0;
    for (var i = 0; i < chunks.length; i++) total += chunks[i].length;
    var out = new Uint8ArrayP(total);
    var off = 0;
    for (var j = 0; j < chunks.length; j++) {
      Uint8ArrayPrototypeSet(out, chunks[j], off);
      off += chunks[j].length;
    }
    return out;
  }

  // chunkToBytes coerces a value yielded by a streaming request body (string,
  // ArrayBuffer, typed-array view, or Uint8Array) to bytes.
  function chunkToBytes(chunk) {
    if (chunk instanceof Uint8ArrayP) return chunk;
    if (chunk instanceof ArrayBufferP) return new Uint8ArrayP(chunk);
    if (ArrayBufferIsView(chunk)) {
      return new Uint8ArrayP(
        TypedArrayPrototypeGetBuffer(chunk),
        TypedArrayPrototypeGetByteOffset(chunk),
        TypedArrayPrototypeGetByteLength(chunk),
      );
    }

    var encoder = getEncoder();
    var text = typeof chunk === 'string' ? chunk : StringP(chunk);
    if (encoder) return encoder.encode(text);
    var bytes = new Uint8ArrayP(text.length);
    for (var i = 0; i < text.length; i++) bytes[i] = StringPrototypeCharCodeAt(text, i) & 0xff;
    return bytes;
  }

  // isStreamLikeBody recognizes a request body that cannot be turned into bytes
  // synchronously: a Blob, a ReadableStream, or an async iterable. These are collected
  // asynchronously in fetch() before the request is sent.
  function isStreamLikeBody(b) {
    if (b === null || b === undefined || typeof b === 'string') return false;
    if (b instanceof ArrayBufferP || ArrayBufferIsView(b)) return false;
    if (isBlob(b)) return true;
    if (streamInternal.isReadableStream(b)) return true;
    if (typeof b === 'object' && typeof b[SymbolAsyncIterator] === 'function') return true;
    return false;
  }

  // BODY_HWM is the response-body high-water mark in bytes. When more than this
  // many undelivered bytes are queued in the response ReadableStream, its
  // desiredSize goes non-positive and the native transport pauses the socket read
  // until the consumer drains below it (backpressure). A byte stream sizes its queue
  // in bytes by definition, so no size algorithm is needed.
  var BODY_HWM = 64 * 1024;

  // makeTransportStream builds a response-body byte stream fed by the native
  // transport (Chrome's network bodies are byte streams: tests/web/cases/
  // streams-body-bytes "fetch byob"). It returns the public stream plus push handles
  // the transport's sink uses: enqueue(bytes) returns whether to keep reading
  // (desiredSize > 0), close() / error(err) settle the stream. enqueue/close are
  // no-ops once the consumer cancelled, so a late chunk is harmless. A chunk's buffer
  // is transferred into the stream, which is sound because the native transport
  // (fetch.odin's fetch_deliver) hands over a buffer it keeps no reference to.
  function makeTransportStream(hooks) {
    return streamInternal.createTransportByteStream(hooks, BODY_HWM);
  }

  // streamFromBytes wraps an in-memory body in a byte stream so .body is a real
  // ReadableStream a BYOB reader can read, as in Chrome. The bytes are copied out per
  // read, never enqueued themselves: enqueue would detach them, and a clone or the
  // Blob the body came from may share them. Nothing runs before the first read, so
  // merely reading `.body` does not flip bodyUsed. One chunk carries the whole body,
  // as Chrome's in-memory bodies do (streams-body-bytes "resp str default").
  function streamFromBytes(bytes) {
    var size = TypedArrayPrototypeGetByteLength(bytes);
    return streamInternal.createBytesSourceStream([bytes], size, size);
  }

  // The body stream a page sees (`body`), made on first read for an in-memory body.
  function bodyStreamOf(state) {
    if (state.bodyStream) return state.bodyStream;
    if (state.bodyBytes === null || state.bodyBytes === undefined) return null;
    state.bodyStream = streamFromBytes(state.bodyBytes);
    return state.bodyStream;
  }

  // The fetch standard's "unusable": the body was read, or its stream disturbed.
  function bodyUsedOf(state) {
    if (state.bodyUsed) return true;
    if (state.bodyStream) return state.bodyStream._disturbed;
    return false;
  }

  // Takes the body for one of the readers and settles with `finish` applied to its
  // bytes (Uint8Array, or null for an empty body). A used or locked body is a rejection
  // made now, not after a tick, which is when Chrome's settles (a foreign receiver's
  // rejection, made just as early, must not overtake it).
  function consume(state, op, finish) {
    if (bodyUsedOf(state)) {
      return PromiseReject(typeError(state.kind, op, 'body stream already read'));
    }

    if (state.bodyStream && state.bodyStream._reader !== undefined) {
      return PromiseReject(typeError(state.kind, op, 'body stream is locked'));
    }

    state.bodyUsed = true;
    if (state.bodyStream) {
      var collected = streamInternal.collectTransportByteStream(state.bodyStream);
      if (collected !== null) return drainOwned(collected, finish);
      return drain(state.bodyStream, finish);
    }

    try {
      return PromiseResolve(finish(state.bodyBytes, false));
    } catch (e) {
      // Invalid JSON rejects (WHATWG fetch semantics).
      return PromiseReject(e);
    }
  }

  // The fast path for a fetched body the page never touched: the transport's chunks,
  // collected without a read() per chunk (webstreams collectTransportByteStream), are
  // joined once and handed to `finish` as OWNED — no page code holds them, so
  // arrayBuffer() and bytes() may return the joined buffer instead of a copy of it.
  //
  // What it buys, against 8ecd066 (the generic drain below, plus that copy): 0.90x and
  // 0.92x for text(), 0.67x and 0.71x for arrayBuffer() over two runs; against the
  // default-stream body before #145 (243a89a), 0.87x and 0.72x. Each ratio is the
  // in-page time of 30 fetches of a 4 MiB body a local node server writes 64 KiB at a
  // time, median of 7 launches per binary, alternating which runs first; an A/A run
  // of this binary read 0.99x and 0.98x.
  async function drainOwned(collected, finish) {
    var chunks = await collected;
    return finish(concatChunks(chunks), true);
  }

  // The generic path: any other stream, read through a reader. The reader is never
  // released, as the fetch standard's "fully read" never releases its own: a consumed
  // body stays locked (Chrome 158, tests/web/cases/fetch-body-consume "text").
  async function drain(stream, finish) {
    var reader = stream.getReader();
    var chunks = [];
    for (;;) {
      var r = await reader.read();
      if (r.done) break;
      ArrayPrototypePush1(chunks, r.value);
    }

    return finish(concatChunks(chunks), false);
  }

  // The body as a Uint8Array the caller may hand to the page: `bytes` itself when it
  // is `owned` (drainOwned's), a copy otherwise — an in-memory body is shared with
  // its clones and its Blob, and a page stream's chunks are the page's.
  function copyBytes(bytes, owned) {
    if (bytes === null || bytes === undefined) return new Uint8ArrayP(0);
    if (owned) return bytes;
    var copy = new Uint8ArrayP(bytes.length);
    Uint8ArrayPrototypeSet(copy, bytes, 0);
    return copy;
  }

  // An owned body that spans its whole buffer is returned as that buffer; the native
  // transport allocates every chunk exactly sized, and concatChunks joins into an
  // exactly sized buffer, so that is every owned body.
  function toArrayBuffer(bytes, owned) {
    var view = copyBytes(bytes, owned);
    var buffer = TypedArrayPrototypeGetBuffer(view);
    if (
      TypedArrayPrototypeGetByteOffset(view) === 0 &&
      TypedArrayPrototypeGetByteLength(view) === ArrayBufferPrototypeGetByteLength(buffer)
    ) {
      return buffer;
    }

    return TypedArrayPrototypeGetBuffer(copyBytes(view, false));
  }

  function toJSON(bytes) {
    return JSONParse(bytesToText(bytes));
  }

  function rejectReceiver(iface, op) {
    return PromiseReject(typeError(iface, op, 'Illegal invocation'));
  }

  /**
   * Defines the Body mixin's members (fetch standard) on `proto`, the prototype of
   * the `iface` interface ('Request' or 'Response'): the `body` and `bodyUsed`
   * attributes and the arrayBuffer/blob/bytes/json/text readers. Each member is its
   * own function per interface, as WebIDL defines a mixin's members on each interface
   * that includes it, so a foreign receiver is named in the interface it was called on.
   * @param {object} proto
   * @param {string} iface
   * @throws {TypeError} `Illegal invocation` from the attributes, and as a rejection
   *   `Failed to execute 'text' on 'Response': Illegal invocation` from the readers,
   *   for a receiver that is not an `iface`; `… body stream already read` /
   *   `… body stream is locked` for an unusable body.
   * @node Chrome 158 (tests/web/cases/fetch-webidl): the rejections, their text and
   *   their order. (streams-body-bytes): `body` is a byte stream (a BYOB reader
   *   works) for an in-memory, cloned or fetched body; a page's own stream is
   *   returned as given. (fetch-body-empty): an empty body ('', an empty Blob or
   *   buffer) is an empty byte stream, not null. (fetch-body-consume): a fetched
   *   body a reader consumed is locked and disturbed while it is read.
   * @deviates textStream() is absent (shape-fetch's known gap).
   */
  function defineBody(proto, iface) {
    var members = {
      get body() {
        var state = stateOf(this, iface);
        if (state === undefined) throw illegalInvocation();
        return bodyStreamOf(state);
      },
      get bodyUsed() {
        var state = stateOf(this, iface);
        if (state === undefined) throw illegalInvocation();
        return bodyUsedOf(state);
      },
      arrayBuffer() {
        var state = stateOf(this, iface);
        if (state === undefined) return rejectReceiver(iface, 'arrayBuffer');
        return consume(state, 'arrayBuffer', toArrayBuffer);
      },
      // The body as a Blob typed by the Content-Type header ('' without one), as the
      // fetch standard's "consume body" does for blob(). Late-bound: internal/blob's
      // class is the implementation, not the replaceable global.
      blob() {
        var state = stateOf(this, iface);
        if (state === undefined) return rejectReceiver(iface, 'blob');
        var type = require('internal/fetch/headers').getRaw(state.headers, 'content-type');
        return consume(state, 'blob', function (bytes) {
          var BlobCtor = require('internal/blob').BlobImpl;
          return new BlobCtor(bytes === null || bytes === undefined ? [] : [bytes], {
            __proto__: null,
            type: type === null ? '' : type,
          });
        });
      },
      // The body parsed by its Content-Type (internal/formdata parseBody).
      formData() {
        var state = stateOf(this, iface);
        if (state === undefined) return rejectReceiver(iface, 'formData');
        var type = require('internal/fetch/headers').getRaw(state.headers, 'content-type');
        return consume(state, 'formData', function (bytes) {
          return require('internal/formdata').parseBody(bytes, type);
        });
      },
      bytes() {
        var state = stateOf(this, iface);
        if (state === undefined) return rejectReceiver(iface, 'bytes');
        return consume(state, 'bytes', copyBytes);
      },
      json() {
        var state = stateOf(this, iface);
        if (state === undefined) return rejectReceiver(iface, 'json');
        return consume(state, 'json', toJSON);
      },
      text() {
        var state = stateOf(this, iface);
        if (state === undefined) return rejectReceiver(iface, 'text');
        return consume(state, 'text', bytesToText);
      },
    };
    var keys = ReflectOwnKeys(members);
    for (var i = 0; i < keys.length; i++) {
      ObjectDefineProperty(proto, keys[i], ObjectGetOwnPropertyDescriptor(members, keys[i]));
    }
  }

  module.exports = {
    newState: newState,
    stateOf: stateOf,
    initBody: initBody,
    defineBody: defineBody,
    extractContentType: extractContentType,
    extractFormData: extractFormData,
    isStreamLikeBody: isStreamLikeBody,
    isBlob: isBlob,
    bodyStreamOf: bodyStreamOf,
    bodyUsedOf: bodyUsedOf,
    chunkToBytes: chunkToBytes,
    concatChunks: concatChunks,
    makeTransportStream: makeTransportStream,
  };
});

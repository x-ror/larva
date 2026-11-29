/**
 * @fileoverview ErrorEvent and PromiseRejectionEvent (HTML §8.1.4.6, §8.1.5.4), the
 * global reportError(), and HTML's "report an exception" for the page: every error no
 * page code caught — a classic script's, a timer's, a microtask's, an event listener's
 * (internal/event_target), a fetch callback's — is an `error` ErrorEvent at the window
 * first, and only an error no handler canceled is the page's uncaught error ("Uncaught …"
 * on stderr, exit code 1). A rejection no handler took is an `unhandledrejection`
 * PromiseRejectionEvent the same way.
 *
 * Two entries reach `report` and `reportRejection` below, and they are wired once, at this
 * module's eval, through internal/deferred's setReporters: from JS, deferred's
 * reportException (a listener's throw, dispatched before the next listener runs, as in
 * Chrome); from Odin, report_uncaught and unhandled_rejection_cb (pkg/runtime/uncaught.odin),
 * which call them before they print anything.
 *
 * HTML's "error reporting mode": an error thrown while an `error` event is being
 * dispatched (a throwing onerror) is not dispatched again; it is printed.
 *
 * Instantiated eagerly (the loader names it after internal/event_target), so every
 * capture below is pristine.
 *
 * @module lava/internal/error_event
 */

(function (require, module) {
  'use strict';

  var P = require('internal/primordials');
  var webErrors = require('internal/web_errors');
  var nativeShape = require('internal/native_shape');
  var eventTarget = require('internal/event_target');
  var deferred = require('internal/deferred');
  var ErrorPrototypeToString = P.ErrorPrototypeToString;
  var NumberP = P.Number;
  var ObjectGetOwnPropertyDescriptor = P.ObjectGetOwnPropertyDescriptor;
  var ObjectPrototypeToString = P.ObjectPrototypeToString;
  var StringP = P.String;
  var StringPrototypeCharCodeAt = P.StringPrototypeCharCodeAt;
  var EventImpl = eventTarget.EventImpl;
  var EVENT_INTERNAL = eventTarget.EVENT_INTERNAL;
  var newEventState = eventTarget.newEventState;
  var readEventInit = eventTarget.readEventInit;
  var dispatchTrusted = eventTarget.dispatchTrusted;
  var argumentsRequired = webErrors.argumentsRequired;
  var attributeContext = webErrors.attributeContext;
  var toDOMString = webErrors.toDOMString;
  var typeError = webErrors.typeError;
  var illegalInvocation = webErrors.illegalInvocation;
  // The page's window: internal/event_target made the global one at its eval.
  var WINDOW = globalThis;

  // Hands the platform's own fields to a constructor; no page argument is it.
  var INTERNAL = { __proto__: null };

  // WebIDL `unsigned long`: ToNumber, then modulo 2^32 (NaN and the infinities are 0).
  function toUnsignedLong(value) {
    return NumberP(value) >>> 0;
  }

  // Bound in the static blocks: the only readers of the private fields.
  var errorOf;
  var isErrorEvent;
  var errorFields;
  var rejectionOf;

  /**
   * new ErrorEvent(type, eventInitDict)
   * @param {*} type DOMString.
   * @param {{message?: string, filename?: string, lineno?: number, colno?: number, error?: *}} [eventInitDict]
   * @throws {TypeError} as Event's, with `ErrorEvent` in the context and `ErrorEventInit`
   *   as the dictionary.
   * @node Chrome 158, tests/dom/cases/dom-error-events.page: the defaults are "", "", 0,
   *   0 and undefined; the members message, filename, lineno, colno, error, in that order.
   * @deviates The ErrorEventInit members are read after EventInit's, not interleaved
   *   with them in lexicographic order (as internal/xhr's ProgressEvent).
   */
  class ErrorEvent extends EventImpl {
    #message;
    #filename;
    #lineno;
    #colno;
    #error;

    constructor(type, eventInitDict) {
      var state;
      var message = '';
      var filename = '';
      var lineno = 0;
      var colno = 0;
      var error;
      if (type === INTERNAL) {
        // eventInitDict is the platform's report record (reportRecord).
        state = newEventState('error');
        state.cancelable = true;
        message = eventInitDict.message;
        filename = eventInitDict.filename;
        lineno = eventInitDict.lineno;
        colno = eventInitDict.colno;
        error = eventInitDict.error;
      } else {
        if (arguments.length < 1) throw typeError('ErrorEvent', undefined, argumentsRequired(1, 0));
        state = newEventState(toDOMString(type, 'ErrorEvent'));
        readEventInit(state, eventInitDict, 'ErrorEvent', 'ErrorEventInit');
        if (eventInitDict !== undefined && eventInitDict !== null) {
          var v = eventInitDict.colno;
          if (v !== undefined) colno = toUnsignedLong(v);
          error = eventInitDict.error;
          v = eventInitDict.filename;
          if (v !== undefined) filename = toDOMString(v, 'ErrorEvent');
          v = eventInitDict.lineno;
          if (v !== undefined) lineno = toUnsignedLong(v);
          v = eventInitDict.message;
          if (v !== undefined) message = toDOMString(v, 'ErrorEvent');
        }
      }

      super(EVENT_INTERNAL, state);
      this.#message = message;
      this.#filename = filename;
      this.#lineno = lineno;
      this.#colno = colno;
      this.#error = error;
    }

    get message() {
      return errorOf(this).#message;
    }

    get filename() {
      return errorOf(this).#filename;
    }

    get lineno() {
      return errorOf(this).#lineno;
    }

    get colno() {
      return errorOf(this).#colno;
    }

    get error() {
      return errorOf(this).#error;
    }

    static {
      errorOf = function (o) {
        if (typeof o !== 'object' || o === null || !(#message in o)) throw illegalInvocation();
        return o;
      };
      isErrorEvent = function (o) {
        return typeof o === 'object' && o !== null && #message in o;
      };
      errorFields = function (o) {
        return [o.#message, o.#filename, o.#lineno, o.#colno, o.#error];
      };
    }
  }

  /**
   * new PromiseRejectionEvent(type, eventInitDict)
   * @param {*} type DOMString.
   * @param {{promise: Object, reason?: *}} eventInitDict
   * @throws {TypeError} as Event's; `… Failed to read the 'promise' property from
   *   'PromiseRejectionEventInit': Required member is undefined.`
   * @node Chrome 158, tests/dom/cases/dom-error-events.page: length 2; `promise` is the
   *   object given; members promise, reason.
   * @deviates A non-object `promise` is kept rather than refused.
   */
  class PromiseRejectionEvent extends EventImpl {
    #promise;
    #reason;

    constructor(type, eventInitDict) {
      var state;
      var promise;
      var reason;
      if (type === INTERNAL) {
        state = newEventState('unhandledrejection');
        state.cancelable = true;
        promise = eventInitDict.promise;
        reason = eventInitDict.reason;
      } else {
        if (arguments.length < 2) {
          throw typeError(
            'PromiseRejectionEvent',
            undefined,
            argumentsRequired(2, arguments.length),
          );
        }

        state = newEventState(toDOMString(type, 'PromiseRejectionEvent'));
        readEventInit(state, eventInitDict, 'PromiseRejectionEvent', 'PromiseRejectionEventInit');
        promise =
          eventInitDict === undefined || eventInitDict === null ? undefined : eventInitDict.promise;
        if (promise === undefined) {
          throw typeError(
            'PromiseRejectionEvent',
            undefined,
            attributeContext('PromiseRejectionEventInit', 'promise', false) +
              'Required member is undefined.',
          );
        }

        reason = eventInitDict.reason;
      }

      super(EVENT_INTERNAL, state);
      this.#promise = promise;
      this.#reason = reason;
    }

    get promise() {
      return rejectionOf(this).#promise;
    }

    get reason() {
      return rejectionOf(this).#reason;
    }

    static {
      rejectionOf = function (o) {
        if (typeof o !== 'object' || o === null || !(#promise in o)) throw illegalInvocation();
        return o;
      };
    }
  }

  // An own data property of `o`, read without running page code: what JSC records on
  // an error it threw (`line`, `column`, `sourceURL`). undefined for anything else.
  function ownData(o, key) {
    var d = ObjectGetOwnPropertyDescriptor(o, key);
    return d === undefined ? undefined : d.value;
  }

  // The text after "Uncaught ": V8's, `Name: message` for an error (Error.prototype.toString,
  // which reads both off it), the value's string otherwise.
  function describe(error) {
    try {
      if (typeof error === 'object' && error !== null) {
        var tag = ObjectPrototypeToString(error);
        if (tag === '[object Error]' || tag === '[object DOMException]') {
          return ErrorPrototypeToString(error);
        }

        return tag;
      }

      if (typeof error === 'symbol') return 'Symbol()';
      return StringP(error);
    } catch (e) {
      return '';
    }
  }

  // The ErrorEvent fields of a thrown value: where JSC says the error was thrown when it
  // is one JSC made; the document's URL, line 0, otherwise.
  function reportRecord(error) {
    var filename;
    var lineno;
    var colno;
    if ((typeof error === 'object' && error !== null) || typeof error === 'function') {
      filename = ownData(error, 'sourceURL');
      lineno = ownData(error, 'line');
      colno = ownData(error, 'column');
    }

    return {
      __proto__: null,
      message: 'Uncaught ' + describe(error),
      filename: typeof filename === 'string' && isURL(filename) ? filename : documentURL(),
      lineno: typeof lineno === 'number' ? lineno >>> 0 : 0,
      colno: typeof colno === 'number' ? colno >>> 0 : 0,
      error: error,
    };
  }

  // Whether `s` starts with a URL scheme (`http:`, `blob:`): an external script's name.
  // An inline script runs under the document's file path (pkg/runtime/page_html.odin),
  // where Chrome names the document's URL. Two letters at least, so `C:\` is a path.
  function isURL(s) {
    for (var i = 0; i < s.length; i++) {
      var c = StringPrototypeCharCodeAt(s, i);
      if (c === 0x3a) return i >= 2;
      var alpha = (c >= 0x61 && c <= 0x7a) || (c >= 0x41 && c <= 0x5a);
      var other = (c >= 0x30 && c <= 0x39) || c === 0x2b || c === 0x2d || c === 0x2e;
      if (!alpha && (i === 0 || !other)) return false;
    }

    return false;
  }

  var location = null;
  function documentURL() {
    // A require inside a function: internal/location is instantiated after this module.
    if (location === null) location = require('internal/location');
    try {
      return location.documentURL();
    } catch (e) {
      return '';
    }
  }

  // True while an `error` event is being dispatched (HTML's error reporting mode).
  var reporting = false;

  /**
   * HTML's "report an exception": fires `error` at the window for `error`.
   * @param {*} error What was thrown.
   * @returns {boolean} true when a handler canceled it — the page handled it, nothing is
   *   printed; false otherwise, including when it was not dispatched (error reporting
   *   mode: an error thrown by an `error` handler).
   * @node Chrome 158, tests/dom/cases/dom-error-events.page: cancelable, not bubbling,
   *   trusted; message `Uncaught <Name>: <message>`, filename the document's URL for an
   *   inline script; window.onerror sees (message, filename, lineno, colno, error).
   * @deviates lineno and colno are JSC's (`line`/`column` on the error, 0 for a thrown
   *   non-error), not V8's; the case pins only their type.
   */
  function report(error) {
    if (reporting) return false;
    reporting = true;
    try {
      return !dispatchTrusted(WINDOW, new ErrorEvent(INTERNAL, reportRecord(error)));
    } finally {
      reporting = false;
    }
  }

  /**
   * HTML's "notify about rejected promises" for one promise: fires `unhandledrejection` at
   * the window.
   * @param {Promise} promise
   * @param {*} reason
   * @returns {boolean} true when a handler canceled it (nothing is printed).
   * @node Chrome 158 fires it in a task after the rejecting one; no recorded case can
   *   observe it before `load`, so its shape rests on tests/dom/cases/dom-error-events.page
   *   (the constructor) and pkg/runtime/error_events_test.odin.
   * @deviates Fired from JSC's rejection callback at the microtask checkpoint, not in a
   *   task of its own: a handler attached in the next task does not take it back.
   */
  function reportRejection(promise, reason) {
    var event = new PromiseRejectionEvent(INTERNAL, {
      __proto__: null,
      promise: promise,
      reason: reason,
    });
    return !dispatchTrusted(WINDOW, event);
  }

  deferred.setReporters(report, reportRejection);

  nativeShape.defineInterface({
    name: 'ErrorEvent',
    impl: ErrorEvent,
    length: 1,
    parent: eventTarget.Event,
    members: ['message', 'filename', 'lineno', 'colno', 'error', 'constructor', '@@toStringTag'],
  });
  nativeShape.defineInterface({
    name: 'PromiseRejectionEvent',
    impl: PromiseRejectionEvent,
    length: 2,
    parent: eventTarget.Event,
    members: ['promise', 'reason', 'constructor', '@@toStringTag'],
  });

  /**
   * reportError(e): reports `e` as an uncaught exception, now.
   * @node Chrome 158, tests/dom/cases/dom-error-events.page: the `error` event runs before
   *   reportError returns; length 1.
   * @deviates none
   */
  nativeShape.defineOperation(
    'reportError',
    function (e) {
      if (arguments.length < 1) throw typeError('Window', 'reportError', argumentsRequired(1, 0));
      deferred.reportException(e);
    },
    1,
  );

  module.exports = P.ObjectFreeze({
    __proto__: null,
    report: report,
    isErrorEvent: isErrorEvent,
    // The window's onerror's five arguments, off an ErrorEvent's private fields (a page
    // can replace the getters).
    errorFields: errorFields,
  });
});

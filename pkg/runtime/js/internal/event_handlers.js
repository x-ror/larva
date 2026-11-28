/**
 * @fileoverview Event handlers (HTML §8.1.8): the `on<type>` IDL attributes of
 * HTMLElement, Document and the window (GlobalEventHandlers, WindowEventHandlers, Chrome's
 * extras), and the event handler content attributes (`<button onclick="…">`,
 * `<body onload="…">`) they share their value with.
 *
 * An event handler is one record per target and type: its value — null, a callback, or a
 * content attribute's source not yet compiled — and the listener entry it holds in the
 * target's list while it is non-null (internal/event_target attachListener). The entry is
 * added when the handler first becomes non-null and keeps its place while the value
 * changes; null (an IDL set to a non-object, a removed attribute) takes it out, and the
 * next value goes to the end (Chrome 158, tests/dom/cases/dom-event-handlers.page).
 *
 * A content attribute's source is compiled on first use — the dispatch that runs it, or
 * a read of the IDL attribute — as HTML's "getting the current value of the event
 * handler" does: a function named `on<type>` taking `event` (the window's onerror takes
 * `event, source, lineno, colno, error`), with the document, the element's form owner and
 * the element on its scope chain, in that order (outermost first). One that does not
 * compile reports its SyntaxError (internal/error_event) and reads null. The parser's
 * attributes are picked up when the element's listener list is first made
 * (event_target's hostScan): before any listener a script could add to it, so the
 * attribute's handler comes first, as the parser set it first. `<body>`'s window
 * handlers (onload, onerror, …) are the window's; they are picked up the first time the
 * window's list is touched after the body exists (windowTouch).
 *
 * The window's attributes are own accessors of the global, installed at this module's
 * eval for every page (with a document or without); HTMLElement's, HTMLBodyElement's and
 * Document's are prototype members internal/dom lays out with the rest of each interface.
 *
 * Instantiated eagerly (the loader names it after internal/error_event), so every
 * capture below is pristine.
 *
 * @module lava/internal/event_handlers
 */

(function (require, module) {
  'use strict';

  var P = require('internal/primordials');
  var nativeShape = require('internal/native_shape');
  var eventTarget = require('internal/event_target');
  var errorEvent = require('internal/error_event');
  var reportException = require('internal/deferred').reportException;
  var FunctionP = P.Function;
  var ObjectDefineProperty = P.ObjectDefineProperty;
  var ReflectApply = P.ReflectApply;
  var StringPrototypeCharCodeAt = P.StringPrototypeCharCodeAt;
  var StringPrototypeSlice = P.StringPrototypeSlice;
  var StringPrototypeSplit = P.StringPrototypeSplit;
  var StringPrototypeToLowerCase = P.StringPrototypeToLowerCase;
  var WeakMapP = P.WeakMap;
  var WeakMapPrototypeGet = P.WeakMapPrototypeGet;
  var WeakMapPrototypeSet = P.WeakMapPrototypeSet;
  var attachListener = eventTarget.attachListener;
  var detachHandler = eventTarget.detachHandler;
  var cancelEvent = eventTarget.cancelEvent;
  var touchListeners = eventTarget.touchListeners;
  var isErrorEvent = errorEvent.isErrorEvent;
  var errorFields = errorEvent.errorFields;
  var WINDOW = globalThis;

  // The handler attributes each prototype has in Chrome 158, in its own-key order
  // (Object.getOwnPropertyNames filtered to `on…`, headless Chrome for Testing
  // 158.0.8127.36): HTMLElement's are GlobalEventHandlers plus Chrome's extras; Document's
  // add its own first; the window's lack the clipboard three and add WindowEventHandlers
  // and the device ones; HTMLBodyElement's are the window's it forwards to. Element's own
  // (onbeforecopy, onfullscreenchange, …) are not modeled.
  var ELEMENT_TYPES = split(
    'abort beforeinput beforematch beforetoggle blur cancel canplay canplaythrough change click close command ' +
      'contentvisibilityautostatechange contextlost contextmenu contextrestored cuechange dblclick drag dragend ' +
      'dragenter dragleave dragover dragstart drop durationchange emptied ended error focus formdata input invalid ' +
      'keydown keypress keyup load loadeddata loadedmetadata loadstart mousedown mouseenter mouseleave mousemove ' +
      'mouseout mouseover mouseup mousewheel pause play playing progress ratechange reset resize scroll scrollend ' +
      'securitypolicyviolation seeked seeking select slotchange stalled submit suspend timeupdate toggle ' +
      'volumechange waiting webkitanimationend webkitanimationiteration webkitanimationstart webkittransitionend ' +
      'wheel auxclick gotpointercapture lostpointercapture pointerdown pointermove pointerup pointercancel ' +
      'pointerover pointerout pointerenter pointerleave selectstart selectionchange animationcancel animationend ' +
      'animationiteration animationstart transitionrun transitionstart transitionend transitioncancel ' +
      'beforexrselect copy cut paste installresult scrollsnapchange scrollsnapchanging pointerrawupdate',
  );
  var DOCUMENT_TYPES = split(
    'readystatechange pointerlockchange pointerlockerror beforecopy beforecut beforepaste freeze ' +
      'prerenderingchange resume search visibilitychange fullscreenchange fullscreenerror ' +
      'webkitfullscreenchange webkitfullscreenerror abort beforeinput beforematch beforetoggle blur cancel canplay ' +
      'canplaythrough change click close command contentvisibilityautostatechange contextlost contextmenu ' +
      'contextrestored cuechange dblclick drag dragend dragenter dragleave dragover dragstart drop durationchange ' +
      'emptied ended error focus formdata input invalid keydown keypress keyup load loadeddata loadedmetadata ' +
      'loadstart mousedown mouseenter mouseleave mousemove mouseout mouseover mouseup mousewheel pause play ' +
      'playing progress ratechange reset resize scroll scrollend securitypolicyviolation seeked seeking select ' +
      'slotchange stalled submit suspend timeupdate toggle volumechange waiting webkitanimationend ' +
      'webkitanimationiteration webkitanimationstart webkittransitionend wheel auxclick gotpointercapture ' +
      'lostpointercapture pointerdown pointermove pointerup pointercancel pointerover pointerout pointerenter ' +
      'pointerleave selectstart selectionchange animationcancel animationend animationiteration animationstart ' +
      'transitionrun transitionstart transitionend transitioncancel beforexrselect copy cut paste ' +
      'pointerrawupdate installresult scrollsnapchange scrollsnapchanging',
  );
  var WINDOW_TYPES = split(
    'pagereveal search appinstalled beforeinstallprompt abort beforeinput beforematch beforetoggle blur cancel ' +
      'canplay canplaythrough change click close command contentvisibilityautostatechange contextlost ' +
      'contextmenu contextrestored cuechange dblclick drag dragend dragenter dragleave dragover dragstart drop ' +
      'durationchange emptied ended error focus formdata input invalid keydown keypress keyup load loadeddata ' +
      'loadedmetadata loadstart mousedown mouseenter mouseleave mousemove mouseout mouseover mouseup mousewheel ' +
      'pause play playing progress ratechange reset resize scroll scrollend securitypolicyviolation seeked ' +
      'seeking select slotchange stalled submit suspend timeupdate toggle volumechange waiting ' +
      'webkitanimationend webkitanimationiteration webkitanimationstart webkittransitionend wheel auxclick ' +
      'gotpointercapture lostpointercapture pointerdown pointermove pointerup pointercancel pointerover ' +
      'pointerout pointerenter pointerleave selectstart selectionchange animationcancel animationend ' +
      'animationiteration animationstart transitionrun transitionstart transitionend transitioncancel ' +
      'beforexrselect afterprint beforeprint beforeunload hashchange languagechange message messageerror ' +
      'offline online pagehide pageshow popstate rejectionhandled storage unhandledrejection unload ' +
      'devicemotion deviceorientation deviceorientationabsolute pointerrawupdate pageswap installresult ' +
      'scrollsnapchange scrollsnapchanging gamepadconnected gamepaddisconnected',
  );
  var BODY_TYPES = split(
    'blur error focus load resize scroll afterprint beforeprint beforeunload hashchange languagechange message ' +
      'messageerror offline online pagehide pageshow popstate rejectionhandled storage unhandledrejection unload ' +
      'gamepadconnected gamepaddisconnected',
  );

  function split(list) {
    return StringPrototypeSplit(list, ' ');
  }

  function setOf(list) {
    var set = { __proto__: null };
    for (var i = 0; i < list.length; i++) set[list[i]] = true;
    return set;
  }

  // Content attribute name (lowercase, without `on`) → handled here: an element's own,
  // and the ones `<body>` forwards to the window instead.
  var ELEMENT_SET = setOf(ELEMENT_TYPES);
  var BODY_SET = setOf(BODY_TYPES);

  // The records: the window's in one table, a node's in a table of its own.
  var windowRecords = { __proto__: null };
  var nodeRecords = new WeakMapP();

  // The natives internal/dom binds (install): null on a page with no document.
  var nNodeType = null;
  var nLocalName = null;
  var nParent = null;
  var nAttributes = null;
  var nDocument = null;
  var nBody = null;
  // The body whose attributes went to the window, once found (windowTouch).
  var scannedBody = null;

  function recordsOf(target) {
    if (target === WINDOW) return windowRecords;
    var table = WeakMapPrototypeGet(nodeRecords, target);
    if (table === undefined) {
      table = { __proto__: null };
      WeakMapPrototypeSet(nodeRecords, target, table);
    }

    return table;
  }

  function recordOf(target, type) {
    var table = recordsOf(target);
    var rec = table[type];
    if (rec === undefined) {
      rec = {
        __proto__: null,
        target: target,
        type: type,
        value: null,
        // A content attribute's source, until compiled; null otherwise.
        source: null,
        // The element whose attribute it is (the compile's scope); null for the window's.
        owner: null,
        entry: null,
      };
      table[type] = rec;
    }

    return rec;
  }

  // The handler becomes non-null: its listener goes to the end of the list, unless it
  // already has one.
  function activate(rec) {
    if (rec.entry === null) rec.entry = attachListener(rec.target, rec.type, processorOf(rec));
  }

  function deactivate(rec) {
    if (rec.entry !== null) {
      detachHandler(rec.target, rec.type, rec.entry);
      rec.entry = null;
    }
  }

  // The IDL attribute's setter: [LegacyTreatNonObjectAsNull], any object is kept.
  function setValue(target, type, value) {
    var rec = recordOf(target, type);
    rec.source = null;
    rec.owner = null;
    rec.value =
      (typeof value === 'object' && value !== null) || typeof value === 'function' ? value : null;
    if (rec.value === null) {
      deactivate(rec);
    } else {
      activate(rec);
    }
  }

  // HTML's "getting the current value of the event handler": compiles a content
  // attribute's source on first use.
  function currentValue(rec) {
    if (rec.source !== null) {
      var source = rec.source;
      rec.source = null;
      rec.value = compile(rec, source);
    }

    return rec.value;
  }

  // The handler's listener: HTML's "event handler processing algorithm".
  function processorOf(rec) {
    return function (event) {
      var handler = currentValue(rec);
      // WebIDL "invoke a callback function": a non-callable object is invoked as
      // returning undefined (Chrome 158, tests/web/cases/history-events).
      if (typeof handler !== 'function') return;
      if (rec.type === 'error' && rec.target === WINDOW && isErrorEvent(event)) {
        // The window's onerror, for an ErrorEvent: its fields as five arguments, and
        // `true` cancels.
        if (ReflectApply(handler, this, errorFields(event)) === true) cancelEvent(event);
        return;
      }

      var result = ReflectApply(handler, this, [event]);
      if (rec.type === 'beforeunload') {
        if (result !== undefined && result !== null) cancelEvent(event);
      } else if (result === false) {
        cancelEvent(event);
      }
    };
  }

  // The form owner of a form-associated element: its nearest form ancestor (the `form`
  // content attribute is not consulted).
  var FORM_ASSOCIATED = setOf([
    'button',
    'fieldset',
    'input',
    'object',
    'output',
    'select',
    'textarea',
    'img',
  ]);

  function formOwner(el) {
    if (FORM_ASSOCIATED[nLocalName(el)] !== true) return null;
    for (var p = nParent(el); p !== null; p = nParent(p)) {
      if (nNodeType(p) === 1 && nLocalName(p) === 'form') return p;
    }

    return null;
  }

  // The compiled handler: a sloppy function in the global scope, inside one `with` per
  // scope object, whose own source text is `function on<type>(<params>) {\n<body>\n}` —
  // what Chrome's toString() prints. The body is parsed on its own first, so one that
  // closes the function early (`}`) is a SyntaxError rather than a way out of it. The
  // scopes reach the `with`s as `arguments[i]` of the outer function, which the handler's
  // own `arguments` shadows: nothing of this wrapper is a name the body can see.
  function compile(rec, body) {
    var params =
      rec.type === 'error' && rec.target === WINDOW
        ? 'event, source, lineno, colno, error'
        : 'event';
    var scopes = [];
    var owner = rec.owner;
    if (nDocument !== null) scopes[0] = nDocument();
    if (owner !== null) {
      var form = formOwner(owner);
      if (form !== null) scopes[scopes.length] = form;
      scopes[scopes.length] = owner;
    }

    var head = '';
    for (var i = 0; i < scopes.length; i++) head += 'with (arguments[' + i + ']) ';
    try {
      FunctionP(params, body);
      var outer = FunctionP(
        head + 'return function on' + rec.type + '(' + params + ') {\n' + body + '\n};',
      );
      return ReflectApply(outer, undefined, scopes);
    } catch (e) {
      reportException(e);
      return null;
    }
  }

  // A content attribute set (or changed) on `el`: the handler's value becomes its source,
  // compiled on first use. `<body>`'s window handlers are the window's.
  function attributeSet(el, type, source) {
    var target = el;
    if (BODY_SET[type] === true && isBody(el)) {
      target = WINDOW;
    } else if (ELEMENT_SET[type] !== true) {
      return;
    }

    var rec = recordOf(target, type);
    rec.value = null;
    rec.source = source;
    rec.owner = target === WINDOW ? null : el;
    activate(rec);
  }

  function attributeUnset(el, type) {
    var target = el;
    if (BODY_SET[type] === true && isBody(el)) {
      target = WINDOW;
    } else if (ELEMENT_SET[type] !== true) {
      return;
    }

    var rec = recordOf(target, type);
    rec.value = null;
    rec.source = null;
    deactivate(rec);
  }

  function isBody(el) {
    return nBody !== null && nBody() === el;
  }

  // The `on…` type of an attribute name, lowercased; null for any other name. The first
  // two code units are checked before anything is allocated: most names are not handlers.
  function handlerType(name) {
    if (name.length < 3) return null;
    var c0 = StringPrototypeCharCodeAt(name, 0) | 0x20;
    var c1 = StringPrototypeCharCodeAt(name, 1) | 0x20;
    if (c0 !== 0x6f || c1 !== 0x6e) return null;
    return StringPrototypeToLowerCase(StringPrototypeSlice(name, 2, name.length));
  }

  // event_target's hostScan: the element's event handler content attributes, as the
  // parser (or innerHTML, or cloneNode) left them, before anything else reaches its list.
  function scanNode(node) {
    if (nAttributes === null || nNodeType(node) !== 1) return;
    var attrs = nAttributes(node);
    for (var i = 0; i < attrs.length; i += 4) {
      if (attrs[i] !== 0) continue;
      var type = handlerType(attrs[i + 1]);
      if (type !== null && (ELEMENT_SET[type] === true || BODY_SET[type] === true)) {
        attributeSet(node, type, attrs[i + 3]);
      }
    }
  }

  // event_target's windowTouch: the body's attributes, the first time the window's list
  // is reached with a body in the document.
  function touchWindow() {
    if (scannedBody !== null || nBody === null) return;
    var body = nBody();
    if (body === null) return;
    scannedBody = body;
    touchListeners(body);
  }

  eventTarget.setHandlerHooks(scanNode, touchWindow);

  // The getter and setter of one IDL attribute on `target` (the window), or on the node
  // `this` (a prototype's, receiver-checked by `check`).
  function accessorFor(type, fixed, check) {
    return {
      get: function () {
        var target = fixed !== null ? fixed : this;
        if (check !== null) check(target);
        touchListeners(target);
        var table = recordsOf(target);
        var rec = table[type];
        return rec === undefined ? null : currentValue(rec);
      },
      set: function (value) {
        var target = fixed !== null ? fixed : this;
        if (check !== null) check(target);
        touchListeners(target);
        setValue(target, type, value);
      },
    };
  }

  // The window's own attributes: enumerable, configurable accessors with native-shaped
  // `get on<type>` / `set on<type>` (Chrome 158, tests/web/cases/history-events).
  for (var w = 0; w < WINDOW_TYPES.length; w++) {
    var name = 'on' + WINDOW_TYPES[w];
    var acc = accessorFor(WINDOW_TYPES[w], WINDOW, null);
    ObjectDefineProperty(WINDOW, name, {
      __proto__: null,
      get: nativeShape.wrapGetter(name, acc.get),
      set: nativeShape.wrapSetter(name, acc.set),
      enumerable: true,
      configurable: true,
    });
  }

  // Defines `types`' attributes on an implementation prototype and returns their member
  // names, for internal/native_shape to lay out; `forward` makes them the window's.
  function defineOn(proto, types, forward) {
    var names = [];
    for (var i = 0; i < types.length; i++) {
      var acc = forward ? forwarded(types[i]) : accessorFor(types[i], null, checkNode);
      ObjectDefineProperty(proto, 'on' + types[i], {
        __proto__: null,
        get: acc.get,
        set: acc.set,
        enumerable: true,
        configurable: true,
      });
      names[i] = 'on' + types[i];
    }

    return names;
  }

  // HTMLBodyElement's: the window's handler, through the body.
  function forwarded(type) {
    var acc = accessorFor(type, WINDOW, null);
    return {
      get: function () {
        checkNode(this);
        return ReflectApply(acc.get, WINDOW, []);
      },
      set: function (value) {
        checkNode(this);
        ReflectApply(acc.set, WINDOW, [value]);
      },
    };
  }

  function checkNode(o) {
    // internal/dom's nodeType native: `Illegal invocation` for anything but a node. Before
    // install there is no node to receive these.
    if (nNodeType !== null) nNodeType(o);
  }

  /**
   * Binds internal/dom's natives: once per page, from its install.
   * @param {Object} n nodeType, localName, parent, attributes, document and body.
   */
  function install(n) {
    nNodeType = n.nodeType;
    nLocalName = n.localName;
    nParent = n.parent;
    nAttributes = n.attributes;
    nDocument = n.document;
    nBody = n.body;
  }

  /**
   * An element's content attribute `name` was set (setAttribute, an IDL reflection):
   * the handler it names, if any, takes its new source.
   * @param {Object} el
   * @param {string} name As set; matched ASCII case-insensitively.
   * @param {string} value
   */
  function attributeChanged(el, name, value) {
    var type = handlerType(name);
    if (type === null) return;
    // The scan first: a node whose list is made now picks the attribute up there.
    touchListeners(el);
    attributeSet(el, type, value);
  }

  /**
   * An element's content attribute `name` is about to be removed.
   * @param {Object} el
   * @param {string} name
   * @param {boolean} present Whether the element has it.
   */
  function attributeRemoving(el, name, present) {
    var type = handlerType(name);
    if (type === null || !present) return;
    touchListeners(el);
    attributeUnset(el, type);
  }

  module.exports = P.ObjectFreeze({
    __proto__: null,
    install: install,
    attributeChanged: attributeChanged,
    attributeRemoving: attributeRemoving,
    elementMembers: function (proto) {
      return defineOn(proto, ELEMENT_TYPES, false);
    },
    documentMembers: function (proto) {
      return defineOn(proto, DOCUMENT_TYPES, false);
    },
    bodyMembers: function (proto) {
      return defineOn(proto, BODY_TYPES, true);
    },
  });
});

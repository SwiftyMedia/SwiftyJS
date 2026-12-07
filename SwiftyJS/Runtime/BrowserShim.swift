//
//  BrowserShim.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation

/// What the runtime's global scope looks like
public enum JSEnvironment: Sendable {
    /// Plain JavaScriptCore plus the web basics (timers, encoding, crypto)
    case bare
    /// Adds a headless page: `window`, `document`, `navigator`, `location`, storage, observers, DOM stubs; no layout or network
    case browser(BrowserProfile = .default)
}

/// Identity the browser shim reports
public struct BrowserProfile: Sendable, Codable, Equatable {
    /// `navigator.userAgent`
    public var userAgent: String
    /// `navigator.platform`
    public var platform: String
    /// `navigator.vendor`
    public var vendor: String
    /// `navigator.language`
    public var language: String
    /// `navigator.languages`
    public var languages: [String]
    /// Page URL, used for `location` and `document.URL`
    public var href: String
    /// `screen.width`
    public var screenWidth: Int
    /// `screen.height`
    public var screenHeight: Int
    /// `window.devicePixelRatio`
    public var devicePixelRatio: Double
    /// `navigator.hardwareConcurrency`
    public var hardwareConcurrency: Int
    /// `navigator.maxTouchPoints`
    public var maxTouchPoints: Int

    public init(
        userAgent: String,
        platform: String,
        vendor: String = "Apple Computer, Inc.",
        language: String = "en-US",
        languages: [String] = ["en-US", "en"],
        href: String = "https://www.youtube.com/",
        screenWidth: Int = 1440,
        screenHeight: Int = 900,
        devicePixelRatio: Double = 2,
        hardwareConcurrency: Int = 8,
        maxTouchPoints: Int = 0
    ) {
        self.userAgent = userAgent
        self.platform = platform
        self.vendor = vendor
        self.language = language
        self.languages = languages
        self.href = href
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.devicePixelRatio = devicePixelRatio
        self.hardwareConcurrency = hardwareConcurrency
        self.maxTouchPoints = maxTouchPoints
    }

    /// Desktop Safari on macOS at youtube.com
    public static let `default` = BrowserProfile(
        userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.6 Safari/605.1.15",
        platform: "MacIntel"
    )

    /// Same identity with a different page URL
    public func at(_ href: String) -> BrowserProfile {
        var copy = self
        copy.href = href
        return copy
    }
}

enum BrowserShim {
    static func script(for profile: BrowserProfile) -> String {
        let json = (try? JSONEncoder().encode(profile)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "(\(body))(\(json));"
    }

    private static let body = #"""
    function (P) {
      'use strict';
      var G = globalThis;
      function noop() {}
      function hidden(obj, name, value) {
        Object.defineProperty(obj, name, { value: value, writable: true, configurable: true, enumerable: false });
      }
      ['window', 'self', 'top', 'parent', 'frames', 'globalThis'].forEach(function (n) { hidden(G, n, G); });
      G.length = 0;
      G.closed = false;
      G.name = '';
      G.opener = null;
      G.frameElement = null;
      G.isSecureContext = true;
      G.origin = '';

      // Events
      function Event(type, init) {
        this.type = String(type); init = init || {};
        this.bubbles = !!init.bubbles; this.cancelable = !!init.cancelable; this.composed = !!init.composed;
        this.defaultPrevented = false; this.timeStamp = performance.now(); this.isTrusted = false;
        this.target = null; this.currentTarget = null;
      }
      Event.prototype.preventDefault = function () { if (this.cancelable) this.defaultPrevented = true; };
      Event.prototype.stopPropagation = noop;
      Event.prototype.stopImmediatePropagation = noop;
      function CustomEvent(type, init) { Event.call(this, type, init); this.detail = init && init.detail !== undefined ? init.detail : null; }
      CustomEvent.prototype = Object.create(Event.prototype);
      function MessageEvent(type, init) { Event.call(this, type, init); this.data = init && init.data; this.origin = (init && init.origin) || ''; }
      MessageEvent.prototype = Object.create(Event.prototype);

      function EventTarget() {}
      EventTarget.prototype.addEventListener = function (type, fn) {
        if (!fn) return;
        var map = this.__listeners || (hidden(this, '__listeners', {}), this.__listeners);
        (map[type] = map[type] || []).push(fn);
      };
      EventTarget.prototype.removeEventListener = function (type, fn) {
        var list = this.__listeners && this.__listeners[type];
        if (!list) return;
        var i = list.indexOf(fn);
        if (i >= 0) list.splice(i, 1);
      };
      EventTarget.prototype.dispatchEvent = function (event) {
        var list = this.__listeners && this.__listeners[event.type];
        event.target = event.target || this; event.currentTarget = this;
        if (list) list.slice().forEach(function (fn) {
          try { typeof fn === 'function' ? fn.call(this, event) : fn.handleEvent(event); } catch (e) { console.error(e); }
        }, this);
        var handler = this['on' + event.type];
        if (typeof handler === 'function') { try { handler.call(this, event); } catch (e) { console.error(e); } }
        return !event.defaultPrevented;
      };
      G.Event = Event; G.CustomEvent = CustomEvent; G.MessageEvent = MessageEvent; G.EventTarget = EventTarget;
      ['ErrorEvent', 'PromiseRejectionEvent', 'UIEvent', 'MouseEvent', 'KeyboardEvent', 'FocusEvent', 'PointerEvent', 'TouchEvent', 'ProgressEvent']
        .forEach(function (n) { var C = function (t, i) { Event.call(this, t, i); }; C.prototype = Object.create(Event.prototype); G[n] = C; });
      Object.getOwnPropertyNames(EventTarget.prototype).forEach(function (k) {
        if (k !== 'constructor') hidden(G, k, EventTarget.prototype[k]);
      });

      // DOM stubs
      function style() {
        return { cssText: '', setProperty: noop, removeProperty: function () { return ''; }, getPropertyValue: function () { return ''; } };
      }
      function NodeList(items) { var self = items || []; self.item = function (i) { return self[i] || null; }; return self; }
      function Node() {}
      Node.prototype = Object.create(EventTarget.prototype);
      Node.ELEMENT_NODE = 1; Node.TEXT_NODE = 3; Node.COMMENT_NODE = 8; Node.DOCUMENT_NODE = 9; Node.DOCUMENT_FRAGMENT_NODE = 11;
      function Element(tag, ownerDocument) {
        tag = String(tag || 'div');
        this.tagName = this.nodeName = tag.charAt(0) === '#' ? tag : tag.toUpperCase();
        this.localName = tag.toLowerCase();
        this.nodeType = tag === '#text' ? 3 : tag === '#comment' ? 8 : tag === '#fragment' ? 11 : 1;
        this.ownerDocument = ownerDocument || null;
        this.parentNode = this.parentElement = null;
        this.childNodes = NodeList([]); this.children = NodeList([]);
        this.attributes = []; this.dataset = {}; this.style = style();
        this.id = ''; this.className = ''; this.innerHTML = ''; this.outerHTML = ''; this.textContent = ''; this.nodeValue = null;
        this.hidden = false; this.src = ''; this.href = '';
        this.offsetWidth = this.offsetHeight = this.clientWidth = this.clientHeight = this.scrollWidth = this.scrollHeight = 0;
        this.offsetTop = this.offsetLeft = this.scrollTop = this.scrollLeft = 0;
        var classes = [];
        this.classList = {
          add: function () { for (var i = 0; i < arguments.length; i++) if (classes.indexOf(arguments[i]) < 0) classes.push(arguments[i]); },
          remove: function () {
            for (var i = 0; i < arguments.length; i++) { var j = classes.indexOf(arguments[i]); if (j >= 0) classes.splice(j, 1); }
          },
          contains: function (c) { return classes.indexOf(c) >= 0; },
          toggle: function (c) { var j = classes.indexOf(c); if (j >= 0) { classes.splice(j, 1); return false; } classes.push(c); return true; },
          item: function (i) { return classes[i] || null; },
          get length() { return classes.length; }
        };
      }
      Element.prototype = Object.create(Node.prototype);
      Element.prototype.constructor = Element;
      Object.defineProperty(Element.prototype, 'firstChild', { get: function () { return this.childNodes[0] || null; } });
      Object.defineProperty(Element.prototype, 'lastChild', { get: function () { return this.childNodes[this.childNodes.length - 1] || null; } });
      Object.defineProperty(Element.prototype, 'isConnected', { get: function () { return !!this.parentNode; } });
      Element.prototype.setAttribute = function (k, v) {
        k = String(k); v = String(v);
        for (var i = 0; i < this.attributes.length; i++) if (this.attributes[i].name === k) { this.attributes[i].value = v; return; }
        this.attributes.push({ name: k, value: v });
        if (k === 'id') this.id = v; else if (k === 'class') this.className = v;
      };
      Element.prototype.getAttribute = function (k) {
        for (var i = 0; i < this.attributes.length; i++) if (this.attributes[i].name === String(k)) return this.attributes[i].value;
        return null;
      };
      Element.prototype.hasAttribute = function (k) { return this.getAttribute(k) !== null; };
      Element.prototype.removeAttribute = function (k) { this.attributes = this.attributes.filter(function (a) { return a.name !== String(k); }); };
      Element.prototype.appendChild = function (child) {
        if (child && child.nodeType === 11) {
          var kids = child.childNodes.slice();
          for (var i = 0; i < kids.length; i++) this.appendChild(kids[i]);
          return child;
        }
        if (child.parentNode) child.parentNode.removeChild(child);
        this.childNodes.push(child); if (child.nodeType === 1) this.children.push(child);
        child.parentNode = this; child.parentElement = this.nodeType === 1 ? this : null;
        if (child.tagName === 'SCRIPT' && typeof child.onload === 'function') {
          var c = child;
          setTimeout(function () { c.onload({ type: 'load', target: c }); }, 0);
        }
        return child;
      };
      Element.prototype.append = function () {
        for (var i = 0; i < arguments.length; i++) {
          var item = arguments[i];
          this.appendChild(typeof item === 'string' ? this.ownerDocument.createTextNode(item) : item);
        }
      };
      Element.prototype.prepend = Element.prototype.append;
      Element.prototype.insertBefore = function (child) { return this.appendChild(child); };
      Element.prototype.replaceChild = function (child, old) { this.removeChild(old); return this.appendChild(child); };
      Element.prototype.removeChild = function (child) {
        var i = this.childNodes.indexOf(child); if (i >= 0) this.childNodes.splice(i, 1);
        var j = this.children.indexOf(child); if (j >= 0) this.children.splice(j, 1);
        child.parentNode = child.parentElement = null; return child;
      };
      Element.prototype.remove = function () { if (this.parentNode) this.parentNode.removeChild(this); };
      Element.prototype.cloneNode = function () {
        var e = new Element(this.localName, this.ownerDocument); e.attributes = this.attributes.slice(); return e;
      };
      Element.prototype.contains = function (node) { while (node) { if (node === this) return true; node = node.parentNode; } return false; };
      Element.prototype.hasChildNodes = function () { return this.childNodes.length > 0; };
      Element.prototype.getElementsByTagName = function (tag) {
        tag = String(tag).toUpperCase(); var out = [];
        (function walk(n) { n.children.forEach(function (c) { if (tag === '*' || c.tagName === tag) out.push(c); walk(c); }); })(this);
        return NodeList(out);
      };
      Element.prototype.getElementsByClassName = function () { return NodeList([]); };
      Element.prototype.querySelector = function () { return null; };
      Element.prototype.querySelectorAll = function () { return NodeList([]); };
      Element.prototype.matches = function () { return false; };
      Element.prototype.closest = function () { return null; };
      Element.prototype.getBoundingClientRect = function () { return { x: 0, y: 0, top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 }; };
      Element.prototype.getClientRects = function () { return []; };
      Element.prototype.focus = noop; Element.prototype.blur = noop; Element.prototype.click = noop;
      Element.prototype.scrollIntoView = noop; Element.prototype.attachShadow = function () { return new Element('#fragment', this.ownerDocument); };
      Element.prototype.animate = function () { return { cancel: noop, finish: noop, play: noop, pause: noop }; };
      // Media and canvas exist but report no support
      Element.prototype.canPlayType = function () { return ''; };
      Element.prototype.play = function () { return Promise.reject(new Error('NotAllowedError')); };
      Element.prototype.pause = noop; Element.prototype.load = noop;
      Element.prototype.getContext = function () { return null; };
      Element.prototype.toDataURL = function () { return 'data:,'; };
      G.Node = Node; G.Element = Element; G.HTMLElement = Element; G.SVGElement = Element; G.Text = Element; G.Comment = Element;
      G.DocumentFragment = Element; G.NodeList = Array; G.HTMLCollection = Array;
      ['HTMLDivElement', 'HTMLSpanElement', 'HTMLScriptElement', 'HTMLIFrameElement', 'HTMLVideoElement', 'HTMLAudioElement',
       'HTMLMediaElement', 'HTMLCanvasElement', 'HTMLImageElement', 'HTMLInputElement', 'HTMLAnchorElement', 'HTMLStyleElement',
       'HTMLLinkElement', 'HTMLBodyElement', 'HTMLHeadElement', 'HTMLHtmlElement', 'HTMLTemplateElement', 'HTMLButtonElement']
        .forEach(function (n) { G[n] = Element; });

      // Location
      var url = String(P.href || 'https://www.youtube.com/');
      var m = /^(\w+:)\/\/([^/:?#]+)(?::(\d+))?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(url) || [];
      var location = {
        href: url, protocol: m[1] || 'https:', hostname: m[2] || '', port: m[3] || '',
        pathname: m[4] || '/', search: m[5] || '', hash: m[6] || '',
        ancestorOrigins: { length: 0, item: function () { return null; }, contains: function () { return false; } },
        assign: noop, replace: noop, reload: noop
      };
      location.host = location.hostname + (location.port ? ':' + location.port : '');
      location.origin = location.protocol + '//' + location.host;
      location.toString = function () { return this.href; };
      G.location = location;
      G.origin = location.origin;

      // Document
      var document = new Element('#document');
      document.nodeType = 9; document.nodeName = '#document'; document.ownerDocument = null;
      var html = new Element('html', document), head = new Element('head', document), body = new Element('body', document);
      html.appendChild(head); html.appendChild(body); document.appendChild(html);
      var cookieJar = {};
      Object.defineProperty(document, 'cookie', {
        get: function () { return Object.keys(cookieJar).map(function (k) { return k + '=' + cookieJar[k]; }).join('; '); },
        set: function (v) {
          var kv = String(v).split(';')[0]; var i = kv.indexOf('=');
          if (i > 0) cookieJar[kv.slice(0, i).trim()] = kv.slice(i + 1).trim();
        }
      });
      Object.assign(document, {
        documentElement: html, head: head, body: body, scrollingElement: html, location: location,
        URL: url, documentURI: url, baseURI: url, referrer: '', domain: location.hostname, title: '',
        readyState: 'complete', visibilityState: 'visible', hidden: false, characterSet: 'UTF-8', charset: 'UTF-8',
        contentType: 'text/html', compatMode: 'CSS1Compat', currentScript: null, activeElement: body, defaultView: G,
        fullscreenEnabled: false, fullscreenElement: null, pictureInPictureEnabled: false, designMode: 'off', dir: '',
        fonts: { ready: Promise.resolve(), check: function () { return true; }, load: function () { return Promise.resolve([]); }, add: noop },
        implementation: { hasFeature: function () { return true; }, createHTMLDocument: function () { return document; } },
        styleSheets: [], scripts: NodeList([]), forms: NodeList([]), images: NodeList([]), links: NodeList([]),
        createElement: function (t) { return new Element(t, document); },
        createElementNS: function (ns, t) { return new Element(t, document); },
        createTextNode: function (t) { var e = new Element('#text', document); e.textContent = e.nodeValue = String(t); return e; },
        createComment: function (t) { var e = new Element('#comment', document); e.nodeValue = String(t); return e; },
        createDocumentFragment: function () { return new Element('#fragment', document); },
        createEvent: function () {
          var e = new Event('');
          e.initEvent = function (t, b, c) { this.type = t; this.bubbles = !!b; this.cancelable = !!c; };
          e.initCustomEvent = e.initEvent;
          return e;
        },
        createRange: function () {
          return {
            setStart: noop, setEnd: noop, selectNodeContents: noop, getBoundingClientRect: Element.prototype.getBoundingClientRect,
            createContextualFragment: function () { return new Element('#fragment', document); }
          };
        },
        createTreeWalker: function () { return { nextNode: function () { return null; } }; },
        getElementById: function () { return null; },
        getElementsByName: function () { return NodeList([]); },
        hasFocus: function () { return true; },
        execCommand: function () { return false; },
        exitFullscreen: function () { return Promise.resolve(); },
        getSelection: function () { return null; },
        elementFromPoint: function () { return null; }
      });
      G.document = document;
      G.Document = Element; G.HTMLDocument = Element;

      // Navigator, screen, viewport
      var plugins = []; plugins.item = function () { return null; }; plugins.namedItem = function () { return null; }; plugins.refresh = noop;
      G.navigator = {
        userAgent: P.userAgent, appVersion: String(P.userAgent).replace(/^Mozilla\//, ''), appName: 'Netscape', appCodeName: 'Mozilla',
        product: 'Gecko', productSub: '20030107', platform: P.platform, vendor: P.vendor, vendorSub: '',
        language: P.language, languages: P.languages.slice(), onLine: true, cookieEnabled: true,
        hardwareConcurrency: P.hardwareConcurrency, maxTouchPoints: P.maxTouchPoints, webdriver: false, pdfViewerEnabled: true,
        doNotTrack: null, plugins: plugins, mimeTypes: plugins,
        javaEnabled: function () { return false; }, sendBeacon: function () { return true; },
        vibrate: function () { return false; },
        getGamepads: function () { return []; },
        mediaDevices: { enumerateDevices: function () { return Promise.resolve([]); }, addEventListener: noop, removeEventListener: noop },
        permissions: { query: function () { return Promise.resolve({ state: 'prompt', addEventListener: noop }); } },
        storage: {
          estimate: function () { return Promise.resolve({ quota: 0, usage: 0 }); },
          persisted: function () { return Promise.resolve(false); }
        },
        clipboard: { writeText: function () { return Promise.reject(new Error('NotAllowedError')); } },
        userActivation: { hasBeenActive: false, isActive: false }
      };
      G.Navigator = function Navigator() {};
      G.screen = { width: P.screenWidth, height: P.screenHeight, availWidth: P.screenWidth, availHeight: P.screenHeight - 25,
        availTop: 25, availLeft: 0, colorDepth: 24, pixelDepth: 24,
        orientation: { type: 'landscape-primary', angle: 0, addEventListener: noop, removeEventListener: noop } };
      G.innerWidth = G.outerWidth = Math.min(1280, P.screenWidth);
      G.innerHeight = Math.min(720, P.screenHeight); G.outerHeight = G.innerHeight + 80;
      G.devicePixelRatio = P.devicePixelRatio;
      G.scrollX = G.scrollY = G.pageXOffset = G.pageYOffset = 0; G.screenX = G.screenY = G.screenLeft = G.screenTop = 0;
      G.visualViewport = {
        width: G.innerWidth, height: G.innerHeight, scale: 1, offsetLeft: 0, offsetTop: 0, addEventListener: noop, removeEventListener: noop
      };
      G.scrollTo = G.scroll = G.scrollBy = G.focus = G.blur = G.print = G.stop = noop;
      G.alert = noop; G.confirm = function () { return false; }; G.prompt = function () { return null; };
      G.open = function () { return null; }; G.close = noop;
      G.postMessage = function (data) {
        var e = new MessageEvent('message', { data: data, origin: location.origin });
        setTimeout(function () { G.dispatchEvent(e); }, 0);
      };
      G.getComputedStyle = function () { return style(); };
      G.matchMedia = function (q) {
        return {
          matches: false, media: String(q), onchange: null,
          addListener: noop, removeListener: noop, addEventListener: noop, removeEventListener: noop
        };
      };
      G.requestAnimationFrame = function (cb) { return setTimeout(function () { cb(performance.now()); }, 16); };
      G.cancelAnimationFrame = function (id) { clearTimeout(id); };
      G.requestIdleCallback = function (cb) {
        return setTimeout(function () { cb({ didTimeout: false, timeRemaining: function () { return 50; } }); }, 1);
      };
      G.cancelIdleCallback = function (id) { clearTimeout(id); };
      G.history = { length: 1, state: null, scrollRestoration: 'auto', pushState: noop, replaceState: noop, back: noop, forward: noop, go: noop };

      // Storage
      function Storage() { hidden(this, '__data', {}); }
      Storage.prototype.getItem = function (k) { return Object.prototype.hasOwnProperty.call(this.__data, k) ? this.__data[k] : null; };
      Storage.prototype.setItem = function (k, v) { this.__data[String(k)] = String(v); };
      Storage.prototype.removeItem = function (k) { delete this.__data[k]; };
      Storage.prototype.clear = function () { hidden(this, '__data', {}); };
      Storage.prototype.key = function (i) { return Object.keys(this.__data)[i] || null; };
      Object.defineProperty(Storage.prototype, 'length', { get: function () { return Object.keys(this.__data).length; } });
      G.Storage = Storage; G.localStorage = new Storage(); G.sessionStorage = new Storage();

      // Observers, workers, network: all inert
      function Observer() { this.observe = noop; this.unobserve = noop; this.disconnect = noop; this.takeRecords = function () { return []; }; }
      G.MutationObserver = Observer; G.IntersectionObserver = Observer; G.ResizeObserver = Observer; G.PerformanceObserver = Observer;
      G.PerformanceObserver.supportedEntryTypes = [];
      G.Image = function (w, h) { var e = new Element('img', document); e.width = w || 0; e.height = h || 0; return e; };
      G.Audio = function () { return new Element('audio', document); };
      function XMLHttpRequest() { this.readyState = 0; this.status = 0; this.responseText = ''; this.response = null; }
      XMLHttpRequest.prototype = Object.create(EventTarget.prototype);
      XMLHttpRequest.prototype.open = function () { this.readyState = 1; };
      XMLHttpRequest.prototype.setRequestHeader = noop; XMLHttpRequest.prototype.abort = noop;
      XMLHttpRequest.prototype.getAllResponseHeaders = function () { return ''; };
      XMLHttpRequest.prototype.getResponseHeader = function () { return null; };
      XMLHttpRequest.prototype.send = function () {
        var xhr = this;
        setTimeout(function () { xhr.readyState = 4; xhr.dispatchEvent(new Event('error')); xhr.dispatchEvent(new Event('loadend')); }, 0);
      };
      G.XMLHttpRequest = XMLHttpRequest;
      G.fetch = function () { return Promise.reject(new TypeError('Network access is disabled in SwiftyJS')); };
      G.WebSocket = function () { throw new Error('WebSocket is unavailable'); };
      G.Worker = function () { throw new Error('Worker is unavailable'); };
      function MessageChannel() {
        var a = new EventTarget(), b = new EventTarget();
        a.postMessage = function (d) { setTimeout(function () { b.dispatchEvent(new MessageEvent('message', { data: d })); }, 0); };
        b.postMessage = function (d) { setTimeout(function () { a.dispatchEvent(new MessageEvent('message', { data: d })); }, 0); };
        a.start = b.start = a.close = b.close = noop;
        this.port1 = a; this.port2 = b;
      }
      G.MessageChannel = MessageChannel;
      G.BroadcastChannel = function () { this.postMessage = noop; this.close = noop; this.addEventListener = noop; };
      G.Blob = function (parts, opts) { this.size = 0; this.type = (opts && opts.type) || ''; };
      G.URL = G.URL || function URL(href) { this.href = String(href); this.toString = function () { return this.href; }; };
      G.URL.createObjectURL = function () { return 'blob:' + location.origin + '/' + crypto.randomUUID(); };
      G.URL.revokeObjectURL = noop;
      G.trustedTypes = undefined;
    }
    """#
}

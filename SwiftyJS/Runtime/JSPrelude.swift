//
//  JSPrelude.swift
//  SwiftyJS
//
//  Created by 686udjie on 06/12/2026.
//

import Foundation

/// Web basics JavaScriptCore lacks, backed by `__swiftyjs_native`
/// Natives are captured in a closure, then deleted from the global scope so page scripts can't reach them
enum JSPrelude {
    static let core = #"""
    (function (native) {
      'use strict';
      var G = globalThis;
      function define(name, value) {
        Object.defineProperty(G, name, { value: value, writable: true, configurable: true, enumerable: false });
      }

      // Timers: Swift schedules each id on the runtime queue, then calls fire(id)
      var timers = new Map();
      var nextTimerId = 1;
      function schedule(fn, delay, args, repeat) {
        var id = nextTimerId++;
        var ms = Number(delay) || 0;
        if (ms < 0) ms = 0;
        timers.set(id, { fn: fn, args: args, repeat: repeat ? Math.max(ms, 1) : 0 });
        native.setTimer(id, ms);
        return id;
      }
      function clear(id) {
        if (timers.delete(id)) native.clearTimer(id);
      }
      G.__swiftyjs_fireTimer = function (id) {
        var timer = timers.get(id);
        if (!timer) return;
        if (timer.repeat) native.setTimer(id, timer.repeat); else timers.delete(id);
        if (typeof timer.fn === 'function') timer.fn.apply(G, timer.args);
        else if (typeof timer.fn === 'string') (0, eval)(timer.fn);
      };
      define('setTimeout', function setTimeout(fn, delay) {
        return schedule(fn, delay, Array.prototype.slice.call(arguments, 2), false);
      });
      define('setInterval', function setInterval(fn, delay) {
        return schedule(fn, delay, Array.prototype.slice.call(arguments, 2), true);
      });
      define('clearTimeout', function clearTimeout(id) { clear(id); });
      define('clearInterval', function clearInterval(id) { clear(id); });
      define('setImmediate', function setImmediate(fn) {
        return schedule(fn, 0, Array.prototype.slice.call(arguments, 1), false);
      });
      define('clearImmediate', function clearImmediate(id) { clear(id); });
      define('queueMicrotask', function queueMicrotask(fn) {
        Promise.resolve().then(function () { fn(); });
      });

      // Encoding
      define('btoa', function btoa(s) { return native.btoa(String(s)); });
      define('atob', function atob(s) { return native.atob(String(s)); });
      function TextEncoder() {}
      TextEncoder.prototype.encoding = 'utf-8';
      TextEncoder.prototype.encode = function (s) { return native.utf8Encode(s === undefined ? '' : String(s)); };
      TextEncoder.prototype.encodeInto = function (s, dest) {
        var bytes = native.utf8Encode(String(s));
        var n = Math.min(bytes.length, dest.length);
        dest.set(bytes.subarray(0, n));
        return { read: String(s).length, written: n };
      };
      define('TextEncoder', TextEncoder);
      function TextDecoder(label) { this.encoding = String(label || 'utf-8').toLowerCase(); }
      TextDecoder.prototype.decode = function (input) {
        if (input === undefined) return '';
        var view = input instanceof ArrayBuffer ? new Uint8Array(input)
          : new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
        if (this.encoding === 'latin1' || this.encoding === 'iso-8859-1') {
          var out = '';
          for (var i = 0; i < view.length; i += 8192) {
            out += String.fromCharCode.apply(null, view.subarray(i, i + 8192));
          }
          return out;
        }
        return native.utf8Decode(view);
      };
      define('TextDecoder', TextDecoder);

      // Crypto: random only, no subtle
      var crypto = {
        getRandomValues: function (array) { return native.randomFill(array); },
        randomUUID: function () {
          var b = native.randomFill(new Uint8Array(16));
          b[6] = (b[6] & 0x0f) | 0x40; b[8] = (b[8] & 0x3f) | 0x80;
          var h = Array.prototype.map.call(b, function (x) { return (x + 256).toString(16).slice(1); }).join('');
          return h.slice(0, 8) + '-' + h.slice(8, 12) + '-' + h.slice(12, 16) + '-' + h.slice(16, 20) + '-' + h.slice(20);
        }
      };
      define('crypto', crypto);

      // Performance
      var timeOrigin = Date.now() - native.now();
      var marks = [];
      define('performance', {
        timeOrigin: timeOrigin,
        now: function () { return native.now(); },
        mark: function (name) { marks.push({ name: name, entryType: 'mark', startTime: native.now(), duration: 0 }); },
        measure: function () {},
        clearMarks: function () { marks = []; },
        getEntries: function () { return marks.slice(); },
        getEntriesByType: function (t) { return marks.filter(function (m) { return m.entryType === t; }); },
        getEntriesByName: function (n) { return marks.filter(function (m) { return m.name === n; }); },
        toJSON: function () { return { timeOrigin: timeOrigin }; }
      });

      // Console -> SwiftyJS.log
      function format(args) {
        return Array.prototype.map.call(args, function (a) {
          if (typeof a === 'string') return a;
          if (a instanceof Error) return a.name + ': ' + a.message;
          try { return JSON.stringify(a); } catch (e) { return String(a); }
        }).join(' ');
      }
      var consoleObject = {};
      ['debug', 'log', 'info', 'warn', 'error', 'trace'].forEach(function (level) {
        consoleObject[level] = function () {
          native.log(level === 'log' || level === 'trace' ? 'info' : level, format(arguments));
        };
      });
      ['group', 'groupCollapsed', 'groupEnd', 'time', 'timeEnd', 'timeLog', 'count', 'countReset', 'table', 'dir', 'assert']
        .forEach(function (name) { consoleObject[name] = function () {}; });
      define('console', consoleObject);
    })(globalThis.__swiftyjs_native);
    """#
}

import Foundation

/// JavaScript installed into every function context before user code runs.
/// Provides a Workers-style subset of Web APIs on top of the native bridge `__native`.
nonisolated enum JSPrelude {
    static let source = #"""
(function (g) {
  'use strict';
  const N = g.__native;
  try { delete g.__native; } catch (e) {}
  g.self = g;
  g.global = g;

  // Typed arrays passed to native code must start at byte offset 0 of their buffer.
  const plain = (u) => (u.byteOffset === 0 && u.byteLength === u.buffer.byteLength) ? u : u.slice();
  function toBytes(b) {
    if (b instanceof Uint8Array) return b;
    if (b instanceof ArrayBuffer) return new Uint8Array(b);
    if (ArrayBuffer.isView(b)) return new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
    throw new TypeError('Expected ArrayBuffer or ArrayBufferView');
  }

  // ---------- console ----------
  const fmt = (args) => args.map((a) => {
    if (typeof a === 'string') return a;
    if (a instanceof Error) return a.stack ? (String(a) + '\n' + a.stack) : String(a);
    try { const s = JSON.stringify(a); return s === undefined ? String(a) : s; } catch (e) { return String(a); }
  }).join(' ');
  g.console = {
    log: (...a) => N.log('log', fmt(a)),
    info: (...a) => N.log('info', fmt(a)),
    debug: (...a) => N.log('debug', fmt(a)),
    warn: (...a) => N.log('warn', fmt(a)),
    error: (...a) => N.log('error', fmt(a)),
    trace: (...a) => N.log('debug', fmt(a)),
  };

  // ---------- timers ----------
  let timerSeq = 0;
  const timers = new Map();
  g.setTimeout = (fn, ms, ...args) => {
    const id = ++timerSeq;
    timers.set(id, { fn, args, repeat: 0 });
    N.schedule(id, Math.max(0, Number(ms) || 0));
    return id;
  };
  g.setInterval = (fn, ms, ...args) => {
    const id = ++timerSeq;
    const every = Math.max(1, Number(ms) || 0);
    timers.set(id, { fn, args, repeat: every });
    N.schedule(id, every);
    return id;
  };
  g.clearTimeout = g.clearInterval = (id) => { timers.delete(id); };
  g.__pocket_fireTimer = (id) => {
    const t = timers.get(id);
    if (!t) return;
    if (t.repeat) N.schedule(id, t.repeat); else timers.delete(id);
    try { if (typeof t.fn === 'function') t.fn(...t.args); }
    catch (e) { console.error('Uncaught error in timer:', e); }
  };
  g.queueMicrotask = (fn) => { Promise.resolve().then(fn).catch((e) => console.error('Uncaught error in microtask:', e)); };

  // ---------- encoding ----------
  class TextEncoder {
    get encoding() { return 'utf-8'; }
    encode(s = '') { return N.utf8Encode(String(s)); }
    encodeInto(s, dest) { const b = this.encode(s); const n = Math.min(b.length, dest.length); dest.set(b.subarray(0, n)); return { read: s.length, written: n }; }
  }
  class TextDecoder {
    constructor(label = 'utf-8') {
      const l = String(label).toLowerCase();
      if (l !== 'utf-8' && l !== 'utf8') throw new RangeError('Only utf-8 is supported');
      this.encoding = 'utf-8';
    }
    decode(b) { if (b === undefined || b === null) return ''; return N.utf8Decode(plain(toBytes(b))); }
  }
  g.TextEncoder = TextEncoder;
  g.TextDecoder = TextDecoder;
  g.btoa = (s) => N.btoa(String(s));
  g.atob = (s) => N.atob(String(s));

  // ---------- crypto ----------
  g.crypto = {
    randomUUID: () => N.randomUUID(),
    getRandomValues: (arr) => {
      if (arr.byteLength > 65536) throw new RangeError('getRandomValues: too many bytes');
      new Uint8Array(arr.buffer, arr.byteOffset, arr.byteLength).set(N.randomBytes(arr.byteLength));
      return arr;
    },
    subtle: {
      digest: (alg, data) => {
        const name = (typeof alg === 'string' ? alg : alg && alg.name || '').toUpperCase();
        try { return Promise.resolve(N.digest(name, plain(toBytes(data))).buffer); }
        catch (e) { return Promise.reject(e); }
      },
    },
  };

  // ---------- DOMException / AbortController ----------
  class DOMException extends Error {
    constructor(message = '', name = 'Error') { super(message); this.name = name; }
  }
  g.DOMException = DOMException;

  class EventTargetLite {
    constructor() { this._listeners = {}; }
    addEventListener(type, fn) { (this._listeners[type] = this._listeners[type] || []).push(fn); }
    removeEventListener(type, fn) { this._listeners[type] = (this._listeners[type] || []).filter((f) => f !== fn); }
    dispatchEvent(ev) {
      const h = this['on' + ev.type];
      if (typeof h === 'function') { try { h.call(this, ev); } catch (e) { console.error(e); } }
      for (const f of (this._listeners[ev.type] || []).slice()) { try { f.call(this, ev); } catch (e) { console.error(e); } }
      return true;
    }
  }
  g.EventTarget = EventTargetLite;
  g.Event = class Event { constructor(type) { this.type = type; } };

  class AbortSignal extends EventTargetLite {
    constructor() { super(); this.aborted = false; this.reason = undefined; this.onabort = null; }
    throwIfAborted() { if (this.aborted) throw this.reason; }
    _abort(reason) {
      if (this.aborted) return;
      this.aborted = true;
      this.reason = reason === undefined ? new DOMException('This operation was aborted', 'AbortError') : reason;
      this.dispatchEvent({ type: 'abort', target: this });
    }
    static abort(reason) { const c = new AbortController(); c.abort(reason); return c.signal; }
    static timeout(ms) {
      const c = new AbortController();
      setTimeout(() => c.abort(new DOMException('The operation timed out', 'TimeoutError')), ms);
      return c.signal;
    }
    static any(signals) {
      const c = new AbortController();
      for (const s of signals) {
        if (s.aborted) { c.abort(s.reason); break; }
        s.addEventListener('abort', () => c.abort(s.reason));
      }
      return c.signal;
    }
  }
  class AbortController {
    constructor() { this.signal = new AbortSignal(); }
    abort(reason) { this.signal._abort(reason); }
  }
  g.AbortSignal = AbortSignal;
  g.AbortController = AbortController;

  // ---------- URLSearchParams / URL ----------
  const dec = (s) => { try { return decodeURIComponent(s.replace(/\+/g, ' ')); } catch (e) { return s; } };
  const enc = (s) => encodeURIComponent(s).replace(/%20/g, '+').replace(/[!'()~]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());

  class URLSearchParams {
    constructor(init) {
      this._list = [];
      this._url = null;
      if (init === undefined || init === null) return;
      if (typeof init === 'string') this._parse(init);
      else if (init instanceof URLSearchParams) this._list = init._list.map((p) => [p[0], p[1]]);
      else if (typeof init[Symbol.iterator] === 'function') { for (const [k, v] of init) this._list.push([String(k), String(v)]); }
      else { for (const k of Object.keys(init)) this._list.push([k, String(init[k])]); }
    }
    _parse(s) {
      this._list = [];
      if (s.startsWith('?')) s = s.slice(1);
      if (!s) return;
      for (const part of s.split('&')) {
        if (!part) continue;
        const i = part.indexOf('=');
        this._list.push(i < 0 ? [dec(part), ''] : [dec(part.slice(0, i)), dec(part.slice(i + 1))]);
      }
    }
    _update() { if (this._url) { const q = this.toString(); this._url._search = q ? '?' + q : ''; } }
    append(k, v) { this._list.push([String(k), String(v)]); this._update(); }
    delete(k) { k = String(k); this._list = this._list.filter((p) => p[0] !== k); this._update(); }
    get(k) { k = String(k); const p = this._list.find((p) => p[0] === k); return p ? p[1] : null; }
    getAll(k) { k = String(k); return this._list.filter((p) => p[0] === k).map((p) => p[1]); }
    has(k) { k = String(k); return this._list.some((p) => p[0] === k); }
    set(k, v) {
      k = String(k); v = String(v);
      const i = this._list.findIndex((p) => p[0] === k);
      if (i < 0) this._list.push([k, v]);
      else { this._list[i][1] = v; this._list = this._list.filter((p, j) => j <= i || p[0] !== k); }
      this._update();
    }
    sort() { this._list.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0)); this._update(); }
    forEach(cb, thisArg) { for (const [k, v] of this._list) cb.call(thisArg, v, k, this); }
    keys() { return this._list.map((p) => p[0])[Symbol.iterator](); }
    values() { return this._list.map((p) => p[1])[Symbol.iterator](); }
    entries() { return this._list.map((p) => [p[0], p[1]])[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
    get size() { return this._list.length; }
    toString() { return this._list.map(([k, v]) => enc(k) + '=' + enc(v)).join('&'); }
  }
  g.URLSearchParams = URLSearchParams;

  class URL {
    constructor(input, base) {
      const p = N.parseURL(String(input instanceof URL ? input.href : input),
                           base === undefined || base === null ? null : String(base instanceof URL ? base.href : base));
      if (!p) throw new TypeError('Invalid URL: ' + input);
      this._assign(p);
    }
    _assign(p) {
      this._protocol = p.protocol; this._username = p.username; this._password = p.password;
      this._hostname = p.hostname; this._port = p.port; this._pathname = p.pathname || '/';
      this._search = p.search; this._hash = p.hash;
      this._params = new URLSearchParams(this._search);
      this._params._url = this;
    }
    get protocol() { return this._protocol; }
    set protocol(v) { v = String(v); this._protocol = v.endsWith(':') ? v : v + ':'; }
    get username() { return this._username; }
    set username(v) { this._username = String(v); }
    get password() { return this._password; }
    set password(v) { this._password = String(v); }
    get hostname() { return this._hostname; }
    set hostname(v) { this._hostname = String(v); }
    get port() { return this._port; }
    set port(v) { this._port = String(v); }
    get host() { return this._hostname + (this._port ? ':' + this._port : ''); }
    set host(v) {
      v = String(v);
      const i = v.lastIndexOf(':');
      if (i > 0 && !v.endsWith(']')) { this._hostname = v.slice(0, i); this._port = v.slice(i + 1); }
      else { this._hostname = v; this._port = ''; }
    }
    get origin() { return this._protocol + '//' + this.host; }
    get pathname() { return this._pathname; }
    set pathname(v) { v = String(v); this._pathname = v.startsWith('/') ? v : '/' + v; }
    get search() { return this._search; }
    set search(v) { v = String(v); this._search = v && v !== '?' ? (v.startsWith('?') ? v : '?' + v) : ''; this._params._parse(this._search); }
    get searchParams() { return this._params; }
    get hash() { return this._hash; }
    set hash(v) { v = String(v); this._hash = v && v !== '#' ? (v.startsWith('#') ? v : '#' + v) : ''; }
    get href() {
      const auth = this._username ? this._username + (this._password ? ':' + this._password : '') + '@' : '';
      return this._protocol + '//' + auth + this.host + this._pathname + this._search + this._hash;
    }
    set href(v) { this._assign(new URL(v)); }
    toString() { return this.href; }
    toJSON() { return this.href; }
    static canParse(i, b) { try { new URL(i, b); return true; } catch (e) { return false; } }
  }
  g.URL = URL;

  // ---------- Headers ----------
  class Headers {
    constructor(init) {
      this._m = new Map();
      if (init === undefined || init === null) return;
      if (init instanceof Headers) { for (const [k, v] of init._pairs()) this.append(k, v); }
      else if (typeof init[Symbol.iterator] === 'function') { for (const [k, v] of init) this.append(k, v); }
      else { for (const k of Object.keys(init)) this.append(k, init[k]); }
    }
    append(k, v) { k = String(k).toLowerCase(); v = String(v).trim(); const e = this._m.get(k); if (e) e.push(v); else this._m.set(k, [v]); }
    set(k, v) { this._m.set(String(k).toLowerCase(), [String(v).trim()]); }
    get(k) { const e = this._m.get(String(k).toLowerCase()); return e ? e.join(', ') : null; }
    getSetCookie() { return (this._m.get('set-cookie') || []).slice(); }
    has(k) { return this._m.has(String(k).toLowerCase()); }
    delete(k) { this._m.delete(String(k).toLowerCase()); }
    forEach(cb, t) { for (const [k, v] of this.entries()) cb.call(t, v, k, this); }
    entries() { return [...this._m.keys()].sort().map((k) => [k, this._m.get(k).join(', ')])[Symbol.iterator](); }
    keys() { return [...this._m.keys()].sort()[Symbol.iterator](); }
    values() { return [...this._m.keys()].sort().map((k) => this._m.get(k).join(', '))[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
    _pairs() { const out = []; for (const [k, vs] of this._m) for (const v of vs) out.push([k, v]); return out; }
  }
  g.Headers = Headers;

  // ---------- Body / Request / Response ----------
  function extractBody(body) {
    if (body === undefined || body === null) return null;
    if (typeof body === 'string') return { bytes: N.utf8Encode(body), type: 'text/plain;charset=UTF-8' };
    if (body instanceof URLSearchParams) return { bytes: N.utf8Encode(body.toString()), type: 'application/x-www-form-urlencoded;charset=UTF-8' };
    if (body instanceof ArrayBuffer || ArrayBuffer.isView(body)) return { bytes: toBytes(body).slice(), type: null };
    if (body instanceof Blob) return { bytes: body._bytes, type: body.type || null };
    return { bytes: N.utf8Encode(String(body)), type: 'text/plain;charset=UTF-8' };
  }

  class Blob {
    constructor(parts = [], opts = {}) {
      const chunks = parts.map((p) => (p instanceof Blob ? p._bytes : typeof p === 'string' ? N.utf8Encode(p) : toBytes(p)));
      const len = chunks.reduce((n, c) => n + c.length, 0);
      const out = new Uint8Array(len);
      let o = 0;
      for (const c of chunks) { out.set(c, o); o += c.length; }
      this._bytes = out;
      this.type = opts.type ? String(opts.type).toLowerCase() : '';
    }
    get size() { return this._bytes.length; }
    text() { return Promise.resolve(N.utf8Decode(plain(this._bytes))); }
    arrayBuffer() { return Promise.resolve(this._bytes.slice().buffer); }
    bytes() { return Promise.resolve(this._bytes.slice()); }
    slice(a, b, type) { const r = new Blob([], { type }); r._bytes = this._bytes.slice(a, b); return r; }
  }
  g.Blob = Blob;

  class Body {
    _initBody(body, headers) {
      const r = extractBody(body);
      this._bytes = r ? r.bytes : null;
      this.bodyUsed = false;
      if (r && r.type && !headers.has('content-type')) headers.set('content-type', r.type);
    }
    _consume() {
      if (this.bodyUsed) return Promise.reject(new TypeError('Body has already been consumed'));
      this.bodyUsed = true;
      return Promise.resolve(this._bytes || new Uint8Array(0));
    }
    get body() { return this._bytes; }
    arrayBuffer() { return this._consume().then((b) => b.slice().buffer); }
    bytes() { return this._consume().then((b) => b.slice()); }
    text() { return this._consume().then((b) => N.utf8Decode(plain(b))); }
    json() { return this.text().then((t) => JSON.parse(t)); }
    blob() { return this._consume().then((b) => { const r = new Blob([], { type: this.headers.get('content-type') || '' }); r._bytes = b; return r; }); }
    formData() { return Promise.reject(new TypeError('formData() is not supported')); }
  }

  class Request extends Body {
    constructor(input, init = {}) {
      super();
      let url, method = 'GET', headers = null, body = null, signal = null, redirect = 'follow';
      if (input instanceof Request) {
        url = input.url; method = input.method; headers = new Headers(input.headers);
        body = input._bytes; signal = input.signal; redirect = input.redirect;
      } else {
        url = String(input instanceof URL ? input.href : input);
      }
      if (init.method !== undefined) method = String(init.method).toUpperCase();
      if (init.headers !== undefined) headers = new Headers(init.headers);
      if (!headers) headers = new Headers();
      if (init.body !== undefined) body = init.body;
      if (init.signal) signal = init.signal;
      if (init.redirect) redirect = init.redirect;
      if (body !== null && body !== undefined && (method === 'GET' || method === 'HEAD')) {
        throw new TypeError('Request with GET/HEAD method cannot have body');
      }
      this.url = url;
      this.method = method;
      this.headers = headers;
      this.signal = signal || new AbortController().signal;
      this.redirect = redirect;
      this._initBody(body, headers);
    }
    clone() { return new Request(this); }
  }
  g.Request = Request;

  class Response extends Body {
    constructor(body = null, init = {}) {
      super();
      this.status = init.status === undefined ? 200 : (init.status | 0);
      if (this.status !== 0 && (this.status < 200 || this.status > 599)) throw new RangeError('Invalid status ' + init.status);
      this.statusText = init.statusText || '';
      this.headers = new Headers(init.headers);
      this.type = 'default';
      this.url = init.url || '';
      this.redirected = !!init.redirected;
      this._initBody(body, this.headers);
    }
    get ok() { return this.status >= 200 && this.status < 300; }
    clone() {
      const r = new Response(null, { status: this.status || 200, statusText: this.statusText, headers: this.headers, url: this.url });
      r.status = this.status;
      r._bytes = this._bytes;
      return r;
    }
    static json(data, init = {}) {
      const h = new Headers(init.headers);
      if (!h.has('content-type')) h.set('content-type', 'application/json');
      return new Response(JSON.stringify(data), Object.assign({}, init, { headers: h }));
    }
    static redirect(url, status = 302) { return new Response(null, { status, headers: { location: String(url) } }); }
    static error() { const r = new Response(null, { status: 0 }); r.type = 'error'; return r; }
  }
  g.Response = Response;

  // ---------- fetch ----------
  let fetchSeq = 0;
  const pendingFetches = new Map();
  g.fetch = function fetch(input, init) {
    let req;
    try { req = new Request(input, init); } catch (e) { return Promise.reject(e); }
    return new Promise((resolve, reject) => {
      if (req.signal.aborted) { reject(req.signal.reason); return; }
      const id = ++fetchSeq;
      pendingFetches.set(id, { resolve, reject });
      req.signal.addEventListener('abort', () => {
        if (pendingFetches.delete(id)) { N.cancelFetch(id); reject(req.signal.reason); }
      });
      N.fetch(id, req.url, req.method, req._pairsForFetch ? req._pairsForFetch() : req.headers._pairs(),
              req._bytes ? plain(req._bytes) : null, req.redirect);
    });
  };
  g.__pocket_fetchDone = (id, error, status, statusText, headerPairs, bytes, finalURL, redirected) => {
    const p = pendingFetches.get(id);
    if (!p) return;
    pendingFetches.delete(id);
    if (error) { p.reject(new TypeError('fetch failed: ' + error)); return; }
    const headers = new Headers(headerPairs);
    // The native client already decoded the body.
    headers.delete('content-encoding');
    headers.delete('content-length');
    const res = new Response(null, { status: status === 0 ? 0 : status, statusText, headers, url: finalURL, redirected });
    res._bytes = bytes;
    p.resolve(res);
  };

  // ---------- process (Node compatibility) ----------
  g.process = {
    env: {},
    platform: 'ios',
    version: 'v0.0.0-pocket',
    versions: {},
    argv: [],
    cwd: () => '/',
    nextTick: (fn, ...args) => queueMicrotask(() => fn(...args)),
  };

  // ---------- module shims ----------
  g.module = { exports: {} };
  g.exports = g.module.exports;
  g.__pocket_listeners = [];
  g.addEventListener = (type, fn) => { if (type === 'fetch') g.__pocket_listeners.push(fn); };

  // ---------- dispatch ----------
  let handler = null;
  g.__pocket_setHandler = () => {
    let mod = g.__pocket_default;
    if (mod === undefined) {
      const ex = g.module.exports;
      mod = ex && ex.default !== undefined ? ex.default : ex;
    }
    if (mod && typeof mod.fetch === 'function') {
      handler = (req, env, ctx) => mod.fetch(req, env, ctx);
    } else if (typeof mod === 'function') {
      handler = (req, env, ctx) => mod(req, env, ctx);
    } else if (g.__pocket_listeners.length) {
      handler = (req, env, ctx) => new Promise((resolve, reject) => {
        let responded = false;
        const ev = {
          type: 'fetch', request: req,
          respondWith(p) { responded = true; Promise.resolve(p).then(resolve, reject); },
          waitUntil(p) { ctx.waitUntil(p); },
          passThroughOnException() {},
        };
        for (const l of g.__pocket_listeners) l(ev);
        if (!responded) reject(new Error('fetch listener did not call respondWith()'));
      });
    }
    return handler !== null;
  };

  g.__pocket_setEnv = (env) => {
    g.__pocket_env = Object.freeze(Object.assign({}, env));
    g.process.env = Object.assign({}, env);
  };

  g.__pocket_dispatch = (id, method, url, headerPairs, bytes) => {
    let req;
    try {
      req = new Request(url, {
        method,
        headers: headerPairs,
        body: (method === 'GET' || method === 'HEAD' || !bytes || bytes.length === 0) ? undefined : bytes,
      });
    } catch (e) { N.fail(id, String(e)); return; }
    const ctx = {
      waitUntil(p) { Promise.resolve(p).catch((e) => console.error('waitUntil rejected:', e)); },
      passThroughOnException() {},
    };
    Promise.resolve()
      .then(() => handler(req, g.__pocket_env, ctx))
      .then((res) => {
        if (!(res instanceof Response)) {
          throw new TypeError('Handler must return a Response, got ' + (res === null ? 'null' : typeof res));
        }
        N.respond(id, res.status, res.headers._pairs(), res._bytes ? plain(res._bytes) : null);
      })
      .catch((e) => {
        N.fail(id, e && e.stack ? String(e) + '\n' + e.stack : String(e));
      });
  };
})(globalThis);
"""#
}

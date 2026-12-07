// iPad Web 层测试夹具：线路级 Native mock（与 Swift 同协议）、本机 HTTP 媒体服务 mock、合成 CENC MP4。
'use strict';
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const path = require('node:path');
const vm = require('node:vm');
const zlib = require('node:zlib');
const esbuild = require('../../node_modules/esbuild');
const { buildOptions, paths } = require('../bundle.cjs');
const protocol = require('../web/native-protocol.js');

const newDocId = () => crypto.randomBytes(18).toString('base64url');
const CONFIG = Object.freeze({ origin: 'http://127.0.0.1:52817', sid: 'TestSession_0123456789abcdef', syncPrefix: 'hg-sync:test-prefix:', docId: newDocId() });
const b64 = value => Buffer.from(value).toString('base64');
const unb64 = value => Buffer.from(String(value || ''), 'base64');
const json = value => JSON.parse(JSON.stringify(value));
const SEAL_KEY = crypto.randomBytes(32);

const bundles = new Map();
async function bundle(entry, extra = {}) {
  const key = `${entry}:${JSON.stringify(Object.keys(extra))}`;
  if (!bundles.has(key)) {
    const result = await esbuild.build({ ...buildOptions, ...extra, entryPoints: [path.resolve(paths.web, entry)], format: 'cjs', minify: false,
      write: false, outdir: path.join(paths.build, 'test-bundles'), logLevel: 'silent' });
    bundles.set(key, result.outputFiles.find(file => file.path.endsWith('.js')).text);
  }
  return bundles.get(key);
}

function createClock() {
  let offset = 0;
  const realNow = Date.now.bind(Date);
  const now = () => realNow() + offset;
  class FakeDate extends Date {
    constructor(...args) { if (args.length) super(...args); else super(now()); }
    static now() { return now(); }
  }
  return { now, advance(ms) { offset += ms; }, Date: FakeDate };
}

/** 与 Swift 同协议的 Native：sync(jsonString) → jsonString，post(message)。 */
function createNative({ state = null, privateFiles = {}, router = () => ({ status: 404, body: '' }), secure = true, failWrites = false } = {}) {
  const store = {
    state, writes: 0, privates: new Map(Object.entries(privateFiles)), media: new Map(), persisted: new Set(),
    syncLog: [], posts: [], requests: [], cancelled: [], awake: [], decrypts: [], external: [], context: null,
  };
  const error = (message, code) => Object.assign(new Error(message), { code });
  const token = () => `${crypto.randomUUID()}.mp4`;
  const handlers = {
    readState: () => store.state,
    writeState: ({ data }) => {
      if (failWrites) throw error('disk full', 'STORAGE_FAILED');
      JSON.parse(data); store.writes++; store.state = data; return null;
    },
    readPrivate: ({ name }) => { assert.ok(protocol.PRIVATE_FILES.includes(name)); return store.privates.has(name) ? store.privates.get(name) : null; },
    writePrivate: ({ name, data }) => { assert.ok(protocol.PRIVATE_FILES.includes(name)); store.privates.set(name, data); return null; },
    deletePrivate: ({ name }) => { store.privates.delete(name); return null; },
    secureStorageAvailable: () => secure,
    seal: ({ data }) => {
      const nonce = crypto.randomBytes(12), cipher = crypto.createCipheriv('aes-256-gcm', SEAL_KEY, nonce);
      const body = Buffer.concat([cipher.update(Buffer.from(data, 'utf8')), cipher.final()]);
      return b64(Buffer.concat([nonce, body, cipher.getAuthTag()]));
    },
    unseal: ({ data }) => {
      const raw = unb64(data), decipher = crypto.createDecipheriv('aes-256-gcm', SEAL_KEY, raw.subarray(0, 12));
      decipher.setAuthTag(raw.subarray(raw.length - 16));
      try { return Buffer.concat([decipher.update(raw.subarray(12, raw.length - 16)), decipher.final()]).toString('utf8'); }
      catch { throw error('凭据解密失败', 'SEAL_FAILED'); }
    },
    random: ({ length }) => { assert.ok(length >= 1 && length <= 1024); return b64(crypto.randomBytes(length)); },
    digest: ({ algorithm, data }) => { assert.ok(protocol.DIGEST_ALGORITHMS.includes(algorithm)); return crypto.createHash(algorithm).update(unb64(data)).digest('base64'); },
    crypt: ({ decrypt, algorithm, key, iv, padding, data }) => {
      assert.ok(protocol.CIPHER_ALGORITHMS.includes(algorithm));
      const cipher = (decrypt ? crypto.createDecipheriv : crypto.createCipheriv)(algorithm, unb64(key), iv ? unb64(iv) : null);
      if (algorithm !== 'aes-128-ctr') cipher.setAutoPadding(padding);
      return b64(Buffer.concat([cipher.update(unb64(data)), cipher.final()]));
    },
    gzip: ({ data }) => b64(zlib.gzipSync(unb64(data))),
    gunzip: ({ data, maxOutputLength }) => b64(zlib.gunzipSync(unb64(data), { maxOutputLength })),
    mediaSize: ({ token: name }) => store.media.get(name)?.length || 0,
    deleteMedia: ({ token: name }) => { store.media.delete(name); store.persisted.delete(name); return null; },
    persistMedia: ({ token: name }) => { if (!store.media.has(name)) throw error('missing', 'ENOENT'); store.persisted.add(name); return null; },
    clearMedia: () => {
      let files = 0, bytes = 0;
      for (const [name, data] of [...store.media]) if (!store.persisted.has(name)) { files++; bytes += data.length; store.media.delete(name); }
      return { files, bytes };
    },
  };
  const respond = ({ id, docId }, value) => setImmediate(() => {
    if (store.cancelled.includes(id)) return;
    store.context[protocol.CALLBACKS.response](id, JSON.stringify(value), docId);
  });
  async function request(message) {
    const req = { id: message.id, url: message.url, method: message.method, headers: message.headers, media: message.media,
      body: message.body == null ? null : unb64(message.body), timeout: message.timeout, maxBytes: message.maxBytes };
    store.requests.push(req);
    let result;
    try { result = await router(req, store); } catch (failure) { result = { error: failure.message, code: failure.code || 'ERR_NETWORK' }; }
    if (store.cancelled.includes(message.id)) return;
    if (result?.error) return respond(message, { error: result.error, code: result.code });
    const status = result?.status ?? 200, headers = Object.fromEntries(Object.entries(result?.headers || {}).map(([name, value]) => [name.toLowerCase(), value]));
    const raw = result?.body == null ? Buffer.alloc(0) : Buffer.isBuffer(result.body) ? result.body : typeof result.body === 'string' ? Buffer.from(result.body) : Buffer.from(JSON.stringify(result.body));
    if (message.media) {
      if (status < 200 || status >= 300) return respond(message, { status, headers, bytes: 0, token: null });
      if (raw.length > message.maxBytes) return respond(message, { error: '视频过大', code: 'MEDIA_TOO_LARGE' });
      const name = token();
      store.media.set(name, Buffer.from(raw));
      store.context[protocol.CALLBACKS.progress](message.id, raw.length, raw.length, message.docId);
      return respond(message, { status, headers, bytes: raw.length, token: name });
    }
    respond(message, { status, headers, body: b64(raw), url: message.url });
  }
  function decrypt(message) {
    store.decrypts.push(message);
    const source = store.media.get(message.token);
    if (!source) return respond(message, { error: '缺少源文件', code: 'ENOENT' });
    try {
      const output = applyPlan(source, { ...message, newMoov: unb64(message.newMoov) }, unb64(message.key));
      const name = token();
      store.media.set(name, output);
      store.media.delete(message.token);
      respond(message, { token: name, bytes: output.length });
    } catch (failure) { respond(message, { error: failure.message, code: 'INVALID_PLAN' }); }
  }
  const Native = {
    sync(raw) {
      const message = JSON.parse(raw);
      assert.equal(message.v, protocol.PROTOCOL_VERSION);
      store.syncLog.push(message.op);
      const handler = handlers[message.op];
      if (!handler) return JSON.stringify({ ok: false, error: '未知操作', code: 'UNKNOWN_OP' });
      try { return JSON.stringify({ ok: true, data: handler(message) ?? null }); }
      catch (failure) { return JSON.stringify({ ok: false, error: failure.message, code: failure.code || 'TEST_ERROR' }); }
    },
    post(message) {
      assert.equal(message.v, protocol.PROTOCOL_VERSION);
      assert.equal(message.docId, store.context[protocol.CONFIG_GLOBAL].docId);
      store.posts.push(json(message));
      if (message.op === 'request') void request(message);
      else if (message.op === 'cancel') store.cancelled.push(message.target);
      else if (message.op === 'decryptMediaFile') decrypt(message);
      else if (message.op === 'openAccountLogin') respond(message, { opened: true });
      else if (message.op === 'awake') store.awake.push(message.enabled);
      else if (message.op === 'openExternalUrl') { store.external.push(message.url); respond(message, { opened: true }); }
      else throw new Error(`unknown async op ${message.op}`);
    },
  };
  return { Native, store };
}

/** Swift decryptMediaFile 的参考实现：按计划在「磁盘」上解密并替换 moov。 */
function applyPlan(source, plan, key) {
  const { jobs, newMoov, moovOff, moovSize, end } = plan;
  assert.ok(moovOff >= 0 && moovOff + moovSize <= end && end <= source.length, 'plan bounds');
  const work = Buffer.from(source.subarray(0, end));
  let last = -1;
  for (const [off, size, iv] of jobs) {
    assert.ok(off >= last && off + size <= end, 'jobs sorted and bounded');
    assert.ok(off + size <= moovOff || off >= moovOff + moovSize, 'jobs avoid moov');
    last = off + size;
    const nonce = unb64(iv);
    assert.equal(nonce.length, 8);
    const decipher = crypto.createDecipheriv('aes-128-ctr', key, Buffer.concat([nonce, Buffer.alloc(8)]));
    Buffer.concat([decipher.update(work.subarray(off, off + size)), decipher.final()]).copy(work, off);
  }
  return Buffer.concat([work.subarray(0, moovOff), Buffer.from(newMoov), work.subarray(moovOff + moovSize, end)]);
}

/** 本机 HTTP 服务 mock：/media/<token>?sid= 支持单段 Range；/openhongguo.wasm。 */
function createFetch(store, { wasm = null, ignoreRange = false, mutateRange = reply => reply } = {}) {
  const calls = [];
  const fetch = async (input, init = {}) => {
    const url = new URL(String(input));
    const call = { url: url.href, range: init.headers?.Range || null, bytesRead: 0, canceled: false };
    calls.push(call);
    const response = (status, body = Buffer.alloc(0), type = 'video/mp4', extraHeaders = {}) => ({
      ok: status >= 200 && status < 300, status,
      headers: new Headers({ 'content-type': type, 'content-length': String(body.length), ...extraHeaders }),
      body: { cancel: async () => { call.canceled = true; } },
      arrayBuffer: async () => { call.bytesRead += body.length; return body.buffer.slice(body.byteOffset, body.byteOffset + body.length); },
    });
    const sids = url.searchParams.getAll('sid');
    if (url.origin !== CONFIG.origin || sids.length !== 1 || sids[0] !== CONFIG.sid) return response(403);
    if (url.pathname === '/openhongguo.wasm' && wasm) return response(200, wasm, 'application/octet-stream');
    const token = url.pathname.match(/^\/media\/([^/]+)$/)?.[1];
    const data = token && store.media.get(token);
    if (!data) return response(404);
    const range = !ignoreRange && /^bytes=(\d+)-(\d+)$/.exec(init.headers?.Range || '');
    if (!range) return response(200, data);
    const start = Number(range[1]), end = Math.min(data.length - 1, Number(range[2]));
    return mutateRange(response(206, data.subarray(start, end + 1), 'video/mp4', { 'content-range': `bytes ${start}-${end}/${data.length}` }), call);
  };
  return { fetch, calls };
}

function createContext({ native, clock = createClock(), config = CONFIG, fetch, extra = {} } = {}) {
  const storage = new Map(), documentListeners = new Map();
  const classes = new Set();
  const context = {
    console, URL, URLSearchParams, TextEncoder, TextDecoder, AbortController, AbortSignal, Event, EventTarget,
    setTimeout, clearTimeout, setInterval, clearInterval, setImmediate, queueMicrotask, structuredClone,
    crypto: crypto.webcrypto, performance, WebAssembly, Date: clock.Date, Native: native, __HG_IOS_CONFIG__: config,
    localStorage: { getItem: key => storage.get(key) ?? null, setItem: (key, value) => storage.set(key, String(value)), removeItem: key => storage.delete(key) },
    document: {
      hidden: false, pictureInPictureElement: null,
      documentElement: { classList: { add: name => classes.add(name), toggle: (name, on) => (on ? classes.add(name) : classes.delete(name)), contains: name => classes.has(name) } },
      addEventListener: (name, fn) => documentListeners.set(name, [...(documentListeners.get(name) || []), fn]),
      querySelectorAll: () => [],
    },
    addEventListener() {}, removeEventListener() {}, innerWidth: 1180, innerHeight: 820,
    fetch, module: { exports: {} }, ...extra,
  };
  context.window = context;
  context.exports = context.module.exports;
  vm.createContext(context);
  return { context, classes, documentListeners };
}

async function load(entry, options = {}) {
  const code = await bundle(entry);
  const native = options.native || createNative(options.nativeOptions);
  const { context, classes, documentListeners } = createContext({ ...options, native: native.Native });
  native.store.context = context;
  // 与生产 IIFE 一样把模块顶层变量关在函数作用域内，避免覆盖注入的 globalThis.Native。
  vm.runInContext(`(function (module, exports) {\n${code}\n})(module, module.exports);`, context, { filename: `ios-${entry}` });
  return { exports: context.module.exports, context, store: native.store, classes, documentListeners };
}

const until = async (check, timeout = 15000) => {
  const started = Date.now();
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() - started > timeout) throw new Error('等待条件超时');
    await new Promise(resolve => setTimeout(resolve, 5));
  }
};

// ===== 合成 CENC MP4（视频 encv/avc1 + 音频 enca/mp4a，senc/saio/saiz 由 rebuildMoov 剪除） =====
const u32 = n => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b; };
const u16 = n => { const b = Buffer.alloc(2); b.writeUInt16BE(n); return b; };
const box = (type, ...parts) => { const body = Buffer.concat(parts); return Buffer.concat([u32(body.length + 8), Buffer.from(type, 'latin1'), body]); };
const full = (type, version, flags, ...parts) => box(type, Buffer.from([version, (flags >> 16) & 255, (flags >> 8) & 255, flags & 255]), ...parts);

function syntheticCencMp4({ layout = 'moov-first', key = crypto.randomBytes(16), seed = 1 } = {}) {
  const random = crypto.createHash('sha256').update(`seed:${seed}`).digest();
  let counter = 0;
  const bytes = n => { const out = Buffer.alloc(n); for (let i = 0; i < n; i++) out[i] = random[(i + counter) % random.length] ^ (i * 31 + counter++) & 255; return out; };
  const sinf = original => box('sinf', box('frma', Buffer.from(original, 'latin1')), full('schm', 0, 0, Buffer.from('cenc'), u32(0x10000)),
    box('schi', full('tenc', 0, 0, Buffer.from([0, 0, 1, 8]), bytes(16))));
  const encv = box('encv', Buffer.alloc(6), u16(1), Buffer.alloc(16), u16(720), u16(1280), u32(0x480000), u32(0x480000), u32(0), u16(1), Buffer.alloc(32), u16(24), u16(0xffff),
    box('avcC', Buffer.from([1, 0x64, 0, 0x1f, 0xff, 0xe1]), u16(4), bytes(4), Buffer.from([1]), u16(2), bytes(2)), sinf('avc1'));
  const enca = box('enca', Buffer.alloc(6), u16(1), Buffer.alloc(8), u16(2), u16(16), u32(0), u32(44100 * 65536),
    full('esds', 0, 0, bytes(23)), sinf('mp4a'));
  const tracks = [
    { entry: encv, sizes: [301, 47, 1024, 15, 0, 515], chunks: [3, 3] },
    { entry: enca, sizes: [33, 64, 17, 200], chunks: [2, 2] },
  ];
  for (const track of tracks) {
    track.plain = track.sizes.map(size => bytes(size));
    track.ivs = track.sizes.map(() => bytes(8));
    track.cipher = track.plain.map((plain, index) => {
      const cipher = crypto.createCipheriv('aes-128-ctr', key, Buffer.concat([track.ivs[index], Buffer.alloc(8)]));
      return Buffer.concat([cipher.update(plain), cipher.final()]);
    });
  }
  // mdat 内按块交错排列：视频块 0、音频块 0、视频块 1、音频块 1。
  const order = [[0, 0], [1, 0], [0, 1], [1, 1]];
  const layoutChunks = () => {
    const parts = [], offsets = tracks.map(() => []);
    let cursor = 0;
    for (const [trackIndex, chunk] of order) {
      const track = tracks[trackIndex], first = track.chunks.slice(0, chunk).reduce((a, b) => a + b, 0);
      offsets[trackIndex].push(cursor);
      for (let i = first; i < first + track.chunks[chunk]; i++) { parts.push(track.cipher[i]); cursor += track.cipher[i].length; }
    }
    return { body: Buffer.concat(parts), offsets };
  };
  const { body: mdatBody, offsets: relative } = layoutChunks();
  const moovFor = base => box('moov', full('mvhd', 0, 0, bytes(96)), ...tracks.map((track, index) => box('trak', full('tkhd', 0, 3, bytes(80)),
    box('mdia', full('mdhd', 0, 0, bytes(20)), full('hdlr', 0, 0, bytes(25)), box('minf', box('dinf', full('dref', 0, 0, u32(0))), box('stbl',
      full('stsd', 0, 0, u32(1), track.entry),
      full('stts', 0, 0, u32(1), u32(track.sizes.length), u32(1000)),
      full('stsc', 0, 0, u32(1), u32(1), u32(track.chunks[0]), u32(1)),
      full('stsz', 0, 0, u32(0), u32(track.sizes.length), ...track.sizes.map(u32)),
      full('stco', 0, 0, u32(track.chunks.length), ...relative[index].map(offset => u32(base + offset))),
      full('saiz', 0, 0, Buffer.from([8]), u32(track.sizes.length)),
      full('saio', 0, 0, u32(1), u32(0)),
      full('senc', 0, 0, u32(track.sizes.length), ...track.ivs)))))));
  const ftyp = box('ftyp', Buffer.from('isom'), u32(0x200), Buffer.from('isomiso2avc1mp41'));
  const free = box('free', bytes(13));
  const placeholder = moovFor(0);
  let file;
  if (layout === 'moov-first') {
    const base = ftyp.length + placeholder.length + 8;
    file = Buffer.concat([ftyp, moovFor(base), box('mdat', mdatBody), free]);
  } else {
    const base = ftyp.length + 8;
    file = Buffer.concat([ftyp, box('mdat', mdatBody), moovFor(base), free]);
  }
  return { file, key, plain: tracks.map(track => track.plain) };
}

module.exports = {
  CONFIG, newDocId, b64, unb64, json, bundle, load, createNative, createFetch, createClock, createContext, applyPlan, until, syntheticCencMp4, protocol,
};

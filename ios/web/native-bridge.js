// SPDX-License-Identifier: GPL-3.0-only
// iPad WKWebView 原生桥：协议定义见 ./native-protocol.js。
// 线路层只有两个原语：sync(jsonString) → jsonString 与 post(messageObject)。
// 生产环境由 window.prompt / webkit.messageHandlers.native 提供；Node 测试可预先注入
// globalThis.Native = { sync, post }，与 Swift 走完全相同的编码与回调路径。
import protocol from './native-protocol.js';

const {
  PROTOCOL_VERSION, CONFIG_GLOBAL, MESSAGE_HANDLER, CALLBACKS, PRIVATE_FILES, DIGEST_ALGORITHMS,
  CIPHER_ALGORITHMS, MEDIA_TOKEN_PATTERN, SID_PATTERN, DOC_ID_PATTERN, ORIGIN_PATTERN, LIMITS, ERROR_CODES, ROUTES,
} = protocol;

const BASE64 = /^[A-Za-z0-9+/]*={0,2}$/;

function nativeError(message, code) {
  return Object.assign(new Error(message || '原生操作失败'), { code: code || ERROR_CODES.BRIDGE_UNAVAILABLE });
}

function readConfig() {
  const raw = globalThis[CONFIG_GLOBAL];
  if (!raw || typeof raw !== 'object') return null;
  const origin = String(raw.origin || ''), sid = String(raw.sid || ''), syncPrefix = String(raw.syncPrefix || '');
  const port = Number(origin.match(ORIGIN_PATTERN)?.[1]);
  if (!(port >= 1024 && port <= 65535) || !SID_PATTERN.test(sid) || syncPrefix.length < 8 || syncPrefix.length > 128) return null;
  const { docId } = raw;
  if (typeof docId !== 'string' || !DOC_ID_PATTERN.test(docId)) return null;
  if (raw.version != null && raw.version !== PROTOCOL_VERSION) return null;
  return Object.freeze({ origin, sid, syncPrefix, docId });
}

export const iosConfig = readConfig();

function link() {
  const injected = globalThis.Native;
  if (iosConfig && injected && typeof injected.sync === 'function' && typeof injected.post === 'function') return injected;
  const handler = globalThis.webkit?.messageHandlers?.[MESSAGE_HANDLER];
  if (iosConfig && handler && typeof globalThis.prompt === 'function') {
    return { sync: raw => globalThis.prompt(iosConfig.syncPrefix + raw), post: message => handler.postMessage(message) };
  }
  throw nativeError('iPad 原生桥不可用，请重新打开应用', ERROR_CODES.BRIDGE_UNAVAILABLE);
}

export function callSync(op, args = {}) {
  const raw = link().sync(JSON.stringify({ v: PROTOCOL_VERSION, op, ...args }));
  let reply = null;
  try { reply = typeof raw === 'string' ? JSON.parse(raw) : null; } catch { /* Reported below without echoing native text. */ }
  if (!reply || typeof reply !== 'object' || typeof reply.ok !== 'boolean') throw nativeError('原生桥未返回有效结果', ERROR_CODES.BRIDGE_UNAVAILABLE);
  if (!reply.ok) throw nativeError(String(reply.error || '原生操作失败'), String(reply.code || ERROR_CODES.STORAGE_FAILED));
  return reply.data === undefined ? null : reply.data;
}

let sequence = 0;
const pending = new Map();

globalThis[CALLBACKS.progress] = (id, received, total, docId) => {
  if (!iosConfig || docId !== iosConfig.docId) return;
  const task = pending.get(id);
  if (!task?.onProgress || !Number.isFinite(received) || !Number.isFinite(total) || received < 0 || total < 0) return;
  try { task.onProgress({ received, total }); } catch { /* A progress observer must not interrupt the transfer. */ }
};

globalThis[CALLBACKS.response] = (id, raw, docId) => {
  if (!iosConfig || docId !== iosConfig.docId) return;
  const task = pending.get(id);
  if (!task) return;
  task.finish();
  let reply;
  try { reply = typeof raw === 'string' ? JSON.parse(raw) : raw; } catch { reply = null; }
  if (!reply || typeof reply !== 'object') task.reject(nativeError('原生桥返回了无法解析的结果', ERROR_CODES.BRIDGE_UNAVAILABLE));
  else if (reply.error) task.reject(nativeError(String(reply.error), String(reply.code || ERROR_CODES.NETWORK)));
  else task.resolve(reply);
};

export function callAsync(op, args = {}, { signal, onProgress, timeoutMs = 0 } = {}) {
  return new Promise((resolve, reject) => {
    const id = ++sequence;
    let timer;
    const finish = () => {
      pending.delete(id);
      clearTimeout(timer);
      signal?.removeEventListener('abort', cancel);
    };
    const cancel = () => {
      finish();
      try { postOneWay('cancel', { target: id }); } catch { /* The page is already rejecting this request. */ }
      reject(Object.assign(new Error('已取消'), { code: ERROR_CODES.CANCELED, name: 'CanceledError' }));
    };
    if (signal?.aborted) { reject(Object.assign(new Error('已取消'), { code: ERROR_CODES.CANCELED, name: 'CanceledError' })); return; }
    pending.set(id, { resolve, reject, finish, onProgress: typeof onProgress === 'function' ? onProgress : null });
    signal?.addEventListener('abort', cancel, { once: true });
    // A lost native callback must not leave UI work waiting forever.
    if (timeoutMs > 0) timer = setTimeout(() => {
      finish();
      try { postOneWay('cancel', { target: id }); } catch { /* Best effort only. */ }
      reject(nativeError('原生请求超时', ERROR_CODES.TIMEOUT));
    }, timeoutMs);
    try { link().post({ ...args, v: PROTOCOL_VERSION, op, id, docId: iosConfig.docId }); }
    catch (error) { finish(); reject(error); }
  });
}

export function postOneWay(op, args = {}) {
  link().post({ ...args, v: PROTOCOL_VERSION, op, docId: iosConfig.docId });
}

const privateName = name => {
  if (!PRIVATE_FILES.includes(name)) throw nativeError('私有资料路径不在白名单内', ERROR_CODES.INVALID_ARGUMENT);
  return name;
};
const mediaToken = token => {
  if (!MEDIA_TOKEN_PATTERN.test(String(token || ''))) throw nativeError('视频令牌无效', ERROR_CODES.INVALID_ARGUMENT);
  return String(token);
};
const base64 = value => {
  const text = String(value ?? '');
  if (text.length % 4 || !BASE64.test(text)) throw nativeError('二进制数据编码无效', ERROR_CODES.INVALID_ARGUMENT);
  return text;
};
const base64Result = value => {
  if (value == null) return null;
  return base64(value);
};

export function mediaUrl(token) {
  if (!iosConfig) throw nativeError('iPad 本机媒体服务未就绪', ERROR_CODES.BRIDGE_UNAVAILABLE);
  return `${iosConfig.origin}${ROUTES.media(mediaToken(token))}?sid=${encodeURIComponent(iosConfig.sid)}`;
}

export function wasmUrl() {
  if (!iosConfig) throw nativeError('iPad 本机资源服务未就绪', ERROR_CODES.BRIDGE_UNAVAILABLE);
  return `${iosConfig.origin}${ROUTES.wasm}?sid=${encodeURIComponent(iosConfig.sid)}`;
}

/** 本机媒体 URL → 令牌；拒绝其他来源、其他会话和任何多余路径。 */
export function tokenFromMediaUrl(value) {
  if (!iosConfig) return null;
  try {
    const url = new URL(String(value));
    const token = url.pathname.match(/^\/media\/([^/]+)$/)?.[1];
    const sids = url.searchParams.getAll('sid');
    if (url.origin !== iosConfig.origin || sids.length !== 1 || sids[0] !== iosConfig.sid || !MEDIA_TOKEN_PATTERN.test(token || '')) return null;
    return token;
  } catch { return null; }
}

export const Native = Object.freeze({
  readState: () => {
    const value = callSync('readState');
    if (value != null && typeof value !== 'string') throw nativeError('本机资料格式无效', ERROR_CODES.STORAGE_FAILED);
    return value;
  },
  writeState: data => { callSync('writeState', { data: String(data) }); },
  readPrivate: name => base64Result(callSync('readPrivate', { name: privateName(name) })),
  writePrivate: (name, data) => { callSync('writePrivate', { name: privateName(name), data: base64(data) }); },
  deletePrivate: name => { callSync('deletePrivate', { name: privateName(name) }); },
  secureStorageAvailable: () => {
    try { return callSync('secureStorageAvailable') === true; } catch { return false; }
  },
  seal: text => base64(callSync('seal', { data: String(text) })),
  unseal: data => {
    const value = callSync('unseal', { data: base64(data) });
    if (typeof value !== 'string') throw nativeError('凭据解密失败', ERROR_CODES.SEAL_FAILED);
    return value;
  },
  random: length => {
    if (!Number.isSafeInteger(length) || length < 1 || length > LIMITS.randomBytes) throw nativeError('随机数长度无效', ERROR_CODES.INVALID_ARGUMENT);
    return base64(callSync('random', { length }));
  },
  digest: (algorithm, data) => {
    if (!DIGEST_ALGORITHMS.includes(algorithm)) throw nativeError(`不支持的摘要算法：${algorithm}`, ERROR_CODES.INVALID_ARGUMENT);
    return base64(callSync('digest', { algorithm, data: base64(data) }));
  },
  crypt: ({ decrypt, algorithm, key, iv, padding, data }) => {
    if (!CIPHER_ALGORITHMS.includes(algorithm)) throw nativeError(`不支持的加密算法：${algorithm}`, ERROR_CODES.INVALID_ARGUMENT);
    return base64(callSync('crypt', { decrypt: decrypt === true, algorithm, key: base64(key), iv: iv ? base64(iv) : '', padding: padding !== false, data: base64(data) }));
  },
  gzip: data => base64(callSync('gzip', { data: base64(data) })),
  gunzip: (data, maxOutputLength) => base64(callSync('gunzip', { data: base64(data), maxOutputLength })),
  mediaSize: token => {
    const size = Number(callSync('mediaSize', { token: mediaToken(token) }));
    return Number.isSafeInteger(size) && size > 0 ? size : 0;
  },
  deleteMedia: token => { callSync('deleteMedia', { token: mediaToken(token) }); },
  persistMedia: token => { callSync('persistMedia', { token: mediaToken(token) }); },
  clearMedia: () => callSync('clearMedia') || { files: 0, bytes: 0 },
  request: (options, { signal, onProgress } = {}) => {
    const timeout = Math.max(LIMITS.requestTimeoutMinMs, Math.min(LIMITS.requestTimeoutMaxMs, Number(options.timeout) || 15000));
    return callAsync('request', {
      url: String(options.url), method: String(options.method || 'GET').toUpperCase(), headers: options.headers || {}, timeout,
      body: options.body == null ? null : base64(options.body), media: options.media === true,
      maxBytes: options.media === true ? Math.min(LIMITS.mediaBytes, Number(options.maxBytes) || LIMITS.mediaBytes)
        : Math.min(LIMITS.responseBodyBytes, Number(options.maxBytes) || LIMITS.responseBodyBytes),
    }, { signal, onProgress, timeoutMs: options.media === true ? 0 : timeout + 5000 });
  },
  cancel: id => postOneWay('cancel', { target: id }),
  decryptMediaFile: (args, { signal } = {}) => callAsync('decryptMediaFile', { ...args, token: mediaToken(args.token) }, { signal }),
  openAccountLogin: () => callAsync('openAccountLogin'),
  awake: enabled => { try { postOneWay('awake', { enabled: enabled === true }); } catch { /* Screen wake is best effort. */ } },
  openExternalUrl: url => callAsync('openExternalUrl', { url: String(url) }, { timeoutMs: 15000 }),
});

export { protocol };

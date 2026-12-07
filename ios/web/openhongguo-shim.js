// SPDX-License-Identifier: GPL-3.0-only
// openhongguo 0.4.x 的 WKWebView 适配：导出契约与 node_modules/openhongguo/index.js 一致。
// - Go 运行时：index.html 先以 <script> 加载随包的 wasm_exec.js（定义 globalThis.Go，需 crypto.getRandomValues），
//   再从本机服务 fetch /openhongguo.wasm?sid=… 启动；同一页面只启动一次。
// - 设备档案：fileProfileStore 一律映射到原生私有白名单 openhongguo.anonymous.json。
// - 网络：默认 transport 走 iOS axios 兼容层（URLSession）；桌面 openhongguo-source.js 的 axiosTransport
//   会显式传入同一实现，所有请求都受原生主机校验约束。
import { Buffer } from 'buffer/';
import axios from './node/axios.cjs';
import { Native, wasmUrl } from './native-bridge.js';

const PROFILE = 'openhongguo.anonymous.json';
const MAX_BODY = 8 << 20;

/** SearchFilter 是综合 tab 的搜索筛选项（SearchOptions.filters 的取值）。 */
export const SearchFilter = Object.freeze({
  ShortPlay: 'content_type_short_play',
  Comic: 'content_type_dynamic_comic',
  AIComic: 'content_type_ai_dynamic_comic',
  Film: 'content_type_long_video',
  Unwatched: 'search_range_unread',
});

/** OpenhongguoError 是 SDK 返回的错误，code 对应 Go SDK 的哨兵错误。 */
export class OpenhongguoError extends Error {
  constructor({ code = 'UNKNOWN', message = '', retryable = false, retryAfterMs = 0 } = {}) {
    super(message);
    this.name = 'OpenhongguoError';
    this.code = code;
    this.retryable = retryable;
    this.retryAfterMs = retryAfterMs;
  }
}

let runtime;

async function startRuntime() {
  if (globalThis.__openhongguo) return globalThis.__openhongguo;
  if (typeof globalThis.crypto?.getRandomValues !== 'function') {
    throw new OpenhongguoError({ code: 'UNKNOWN', message: 'openhongguo: 当前系统缺少安全随机数' });
  }
  if (typeof globalThis.Go !== 'function') throw new OpenhongguoError({ code: 'UNKNOWN', message: 'openhongguo: wasm_exec.js 未加载' });
  const go = new globalThis.Go();
  const response = await fetch(wasmUrl(), { cache: 'no-store' });
  if (!response.ok) throw new OpenhongguoError({ code: 'UNKNOWN', message: `openhongguo: wasm 加载失败（HTTP ${response.status}）` });
  let instance;
  if (typeof WebAssembly.instantiateStreaming === 'function' && /application\/wasm/i.test(response.headers.get('content-type') || '')) {
    ({ instance } = await WebAssembly.instantiateStreaming(response, go.importObject));
  } else {
    ({ instance } = await WebAssembly.instantiate(await response.arrayBuffer(), go.importObject));
  }
  go.run(instance); // Go 的 main 一直挂起，不会返回
  if (!globalThis.__openhongguo) throw new OpenhongguoError({ code: 'UNKNOWN', message: 'openhongguo: wasm did not start' });
  return globalThis.__openhongguo;
}

function loadRuntime() {
  runtime ??= startRuntime().catch(error => {
    runtime = undefined;
    throw error;
  });
  return runtime;
}

/** 与桌面一致的默认档案路径；iPad 上只作为标识，实际读写见 fileProfileStore。 */
export function defaultProfilePath() {
  return '/ios-private/openhongguo/anonymous.json';
}

/** 设备档案存入原生私有白名单（原生侧原子写、排除备份）。path 参数仅为兼容桌面签名。 */
export function fileProfileStore(_path = defaultProfilePath()) {
  return {
    async load() {
      const value = Native.readPrivate(PROFILE);
      return value == null ? null : Buffer.from(value, 'base64').toString('utf8');
    },
    async save(json) {
      Native.writePrivate(PROFILE, Buffer.from(String(json), 'utf8').toString('base64'));
    },
    async reset() {
      Native.deletePrivate(PROFILE);
      Native.deletePrivate(`${PROFILE}.tmp`);
    },
  };
}

/** memoryProfileStore 只在内存里保存设备档案，页面关闭后丢失。 */
export function memoryProfileStore() {
  let saved = null;
  return {
    async load() { return saved; },
    async save(json) { saved = json; },
    async reset() { saved = null; },
  };
}

/** 与显式 axiosTransport 一样，保留原生仍未解码的字节及其响应头，交给 WASM。 */
export function nativeTransport({ timeoutMs = 30_000 } = {}) {
  return async req => {
    const response = await axios({
      method: req.method || 'GET', url: req.url, headers: req.headers || {},
      ...(req.body?.length ? { data: Buffer.from(req.body) } : {}),
      ...(req.signal ? { signal: req.signal } : {}),
      responseType: 'arraybuffer', transformResponse: [data => data], decompress: false, maxContentLength: MAX_BODY,
      maxRedirects: 5, timeout: timeoutMs, validateStatus: () => true,
    });
    const headers = {}, cookies = {};
    for (const [name, value] of Object.entries(response.headers || {})) {
      if (name === 'set-cookie') {
        for (const line of value) {
          const pair = String(line).split(';', 1)[0], index = pair.indexOf('=');
          if (index > 0) cookies[pair.slice(0, index).trim()] = pair.slice(index + 1).trim();
        }
      } else if (name !== 'cookie') headers[name] = String(value);
    }
    return { status: response.status, headers, cookies, body: new Uint8Array(Buffer.from(response.data || [])) };
  };
}
export const nodeTransport = nativeTransport;

function toError(error) {
  if (error instanceof Error) return error;
  return new OpenhongguoError(error);
}

/** createClient 创建一个客户端。首次请求时，SDK 注册一台匿名设备，并通过 profile 保存下来。 */
export async function createClient(options = {}) {
  const rt = await loadRuntime();
  const {
    profile = fileProfileStore(),
    transport = nativeTransport({ timeoutMs: options.timeoutMs }),
    log, apiOrigin, registerOrigin, distributionOrigin,
    retryAttempts = 3, deviceResets = 2, device, signerUrl, signerToken,
  } = options;
  const store = typeof profile === 'string' ? fileProfileStore(profile) : profile;
  const res = rt.newClient({
    transport,
    profile: store,
    log,
    options: JSON.stringify({ apiOrigin, registerOrigin, distributionOrigin, retryAttempts, deviceResets, device, signerUrl, signerToken }),
  });
  if (res.error) throw new OpenhongguoError(res.error);
  return new Client(res.call);
}

/** Client 包装 Go SDK 的方法；每个方法返回 Promise。 */
export class Client {
  #call;

  constructor(call) {
    this.#call = call;
  }

  async #invoke(name, ...args) {
    let out;
    try {
      out = await this.#call(name, JSON.stringify(args));
    } catch (error) {
      throw toError(error);
    }
    return out === undefined || out === 'null' ? undefined : JSON.parse(out);
  }

  discover(options = {}) { return this.#invoke('discover', options); }
  search(query, options = {}) { return this.#invoke('search', query, options); }
  suggest(prefix) { return this.#invoke('suggest', prefix); }
  hotSearch() { return this.#invoke('hotSearch'); }
  searchCues() { return this.#invoke('searchCues'); }
  newReleases(query = {}) { return this.#invoke('newReleases', query); }
  getSeries(seriesId) { return this.#invoke('getSeries', seriesId); }
  getSeriesBatch(seriesIds) { return this.#invoke('getSeriesBatch', seriesIds); }
  listEpisodes(seriesId, options = {}) { return this.#invoke('listEpisodes', seriesId, options); }
  listDanmaku(seriesId, episodeId, options = {}) { return this.#invoke('listDanmaku', seriesId, episodeId, options); }
  seasons(seriesId) { return this.#invoke('seasons', seriesId); }
  seriesRecommend(seriesId) { return this.#invoke('seriesRecommend', seriesId); }
  getAlbum(albumId) { return this.#invoke('getAlbum', albumId); }
  shortRank(query = {}) { return this.#invoke('shortRank', query); }
  shortFilterPanel(genre = '') { return this.#invoke('shortFilterPanel', genre); }
  shortFilter(query = {}) { return this.#invoke('shortFilter', query); }
  ranking(activityId, rankListId) { return this.#invoke('ranking', activityId, rankListId); }
  rankRows(cellId, offset = 0) { return this.#invoke('rankRows', cellId, offset); }
  rankGroups() { return this.#invoke('rankGroups'); }
  person(userId) { return this.#invoke('person', userId); }
  personWorks(userId, cursor = '') { return this.#invoke('personWorks', userId, cursor); }
  categories(categoryId) { return this.#invoke('categories', categoryId); }
  categoryLanding(categoryId, options = {}) { return this.#invoke('categoryLanding', categoryId, options); }
  resolvePlayback(episodeId) { return this.#invoke('resolvePlayback', episodeId); }
  resetDevice() { return this.#invoke('resetDevice'); }

  /** discoverAll 沿着游标逐部返回一个书城频道的剧，并去掉跨页重复的剧。 */
  discoverAll(options = {}, { maxPages = Infinity } = {}) {
    return this.#walk(cursor => this.discover({ ...options, cursor }), options.cursor, maxPages);
  }

  /** searchAll 沿着游标逐部返回搜索结果，并去掉跨页重复的剧。 */
  searchAll(query, options = {}, { maxPages = Infinity } = {}) {
    return this.#walk(cursor => this.search(query, { ...options, cursor }), options.cursor, maxPages);
  }

  async *#walk(fetchPage, cursor, maxPages) {
    const seen = new Set();
    for (let pages = 0; pages < maxPages; pages++) {
      const page = await fetchPage(cursor ?? '');
      for (const item of page.items ?? []) {
        if (seen.has(item.id)) continue;
        seen.add(item.id);
        yield item;
      }
      if (!page.has_more || !page.cursor) return;
      cursor = page.cursor;
    }
  }
}

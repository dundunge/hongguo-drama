// SPDX-License-Identifier: GPL-3.0-only
// iPad 版 window.electronAPI：对齐桌面 v8.5 preload.js 的全部 150 个键（ios/build/contract.json 自动同步）。
// 未接入的方法统一返回 { success:false, code:'IOS_UNAVAILABLE' }，不会让共享页面崩溃。
import { Buffer } from 'buffer/';
import hongguo from '../../src/native/hongguo.js';
import { browseList as appCatalog } from '../../src/native/hongguo-app-catalog.js';
import { browseList as webCatalog } from '../../src/native/catalog.js';
import { searchApp } from '../../src/native/hongguo-app-search.js';
import { searchHongguo } from '../../src/native/hongguo-search.js';
import seriesSearch from '../../src/native/series-search.js';
import xifan from '../../src/native/xifan.js';
import hema from '../../src/native/hema.js';
import { fetchPublicDetails } from '../../src/native/public-details.js';
import { fetchEpisodeComments } from '../../src/native/episode-comments.js';
import { createAccountService } from '../../src/native/account-session.js';
import { fetchDanmaku, setDeviceIdentityFile } from '../../src/native/danmaku.js';
import * as history from '../../src/native/watch-history.js';
import sourceOrder from './node/source-order.cjs';
import { Native, protocol, tokenFromMediaUrl, mediaUrl } from './native-bridge.js';
import { prepareMedia } from './media.js';
import contract from '../build/contract.json';

export const APP_INFO = Object.freeze({ version: '8.5.0', buildVersion: '8.5.1', platform: 'ios', brand: '红果短剧', appName: '红果短剧 iPad', mobile: true });
const { MEDIA_TOKEN_PATTERN } = protocol;
const LOCAL_FILE_URL = /^hongguo-local:\/\/f\/([^/?#]+)$/;
const SERIES_ID = /^(?:\d{1,30}|xifan:[A-Za-z0-9_-]{1,200}:[A-Za-z0-9_-]{1,200}|hema:[A-Za-z0-9_-]{1,200})$/;
const UNSUPPORTED_SOURCE = /^(?:reelshort|dramabox|custom):/;
const QUALITIES = ['auto', '720p', '1080p'];
const SOURCE_REJECTION = /^(BUSINESS_REJECTED|DEVICE_REGISTRATION_FAILED|SECURITY_BLOCKED)$/;

export const DEFAULT_SETTINGS = Object.freeze({
  root: '应用私有下载目录', download_quality: 'auto', online_quality: 'auto', cache_next_episode: true, compat_mode: false,
  auto_delete_watched: false, show_danmaku_controls: true, max_concurrent: 2, picture_in_picture_mode: 'native',
  export_text: [], download_metadata: false, search_app_enabled: false, watch_updates_enabled: true, watch_sequels_enabled: true,
  app_updates_enabled: false, fast_conversion: false, playback_source_order: [...sourceOrder.SOURCE_IDS], builtin_sources: {},
});
const isBoolean = value => typeof value === 'boolean';
/** 共享页面可保存的设置及校验规则；其余字段一律拒绝，避免写入桌面专属或越界值。 */
export const SETTING_RULES = Object.freeze({
  download_quality: value => QUALITIES.includes(value),
  online_quality: value => [...QUALITIES, 'compat'].includes(value),
  cache_next_episode: isBoolean, auto_delete_watched: isBoolean, show_danmaku_controls: isBoolean,
  watch_updates_enabled: isBoolean, watch_sequels_enabled: isBoolean, search_app_enabled: isBoolean,
  compat_mode: isBoolean, download_metadata: isBoolean, fast_conversion: isBoolean,
  max_concurrent: value => Number.isInteger(value) && value >= 1 && value <= 3,
  picture_in_picture_mode: value => ['native', 'custom'].includes(value),
  export_text: value => Array.isArray(value) && value.length === 0,
});

const events = new Map();
let pendingStorageError = null;
const emit = (name, value) => {
  if (name === 'onStorageError' && !events.get(name)?.size) pendingStorageError = value;
  events.get(name)?.forEach(callback => { try { callback(value); } catch (error) { console.error(`HG:event:${name}:${error?.name || 'Error'}`); } });
};
const listen = name => callback => {
  if (typeof callback !== 'function') return () => {};
  if (!events.has(name)) events.set(name, new Set());
  events.get(name).add(callback);
  // 启动时的资料错误在页面注册监听后补发一次。
  if (name === 'onStorageError' && pendingStorageError) { const value = pendingStorageError; pendingStorageError = null; queueMicrotask(() => callback(value)); }
  return () => events.get(name)?.delete(callback);
};
const unavailable = () => async () => ({ success: false, code: 'IOS_UNAVAILABLE', error: '此功能尚未接入 iPad 版' });
export const api = Object.fromEntries(contract.map(name => [name, name.startsWith('on') ? listen(name) : unavailable(name)]));

const clone = value => value === undefined ? undefined : JSON.parse(JSON.stringify(value));
const success = (extra = {}) => ({ success: true, ...extra });
const guarded = fn => async (...args) => {
  try { return await fn(...args); }
  catch (error) {
    return { success: false, error: error?.message || '操作失败', code: error?.code, cancelled: error?.code === 'ERR_CANCELED',
      ...(error?.sources ? { sources: error.sources } : {}) };
  }
};
const fail = (message, code) => { throw Object.assign(new Error(message), code ? { code } : {}); };

// ===== 本机资料：读取失败时进入只读保护，绝不用空资料覆盖原文件 =====
const emptyState = () => ({ version: 1, series: [], tasks: [], playback: {}, settings: {}, files: [] });
let state, stateLocked = false;
try {
  const raw = Native.readState();
  state = raw ? JSON.parse(raw) : emptyState();
  if (!state || typeof state !== 'object' || !Array.isArray(state.series) || !Array.isArray(state.tasks)
    || !state.playback || typeof state.playback !== 'object' || !state.settings || typeof state.settings !== 'object') throw new Error('格式无效');
  if (!Array.isArray(state.files)) state.files = [];
} catch {
  state = emptyState();
  stateLocked = true;
  emit('onStorageError', { error: '本机资料读取失败，已进入只读保护、不再写入以免覆盖原资料；请保留应用数据后反馈问题' });
}
const save = () => {
  if (stateLocked) {
    emit('onStorageError', { error: '本机资料处于只读保护，未保存本次更改' });
    fail('本机资料处于只读保护，未保存本次更改', 'STATE_LOCKED');
  }
  try { Native.writeState(JSON.stringify(state)); }
  catch { emit('onStorageError', { error: '本机保存失败，请检查剩余空间' }); fail('本机保存失败', 'STORAGE_FAILED'); }
};
const settings = () => ({ ...DEFAULT_SETTINGS, ...state.settings });
sourceOrder.setSourceOrder(settings().playback_source_order);

// ===== 账号、弹幕身份 =====
setDeviceIdentityFile('danmaku.identity');
/** 账号凭据：Keychain 主密钥 AES-GCM（原生 seal / unseal），密文落在私有白名单 account.session。 */
export const sessionSafeStorage = Object.freeze({
  isEncryptionAvailable: () => Native.secureStorageAvailable(),
  encryptString: value => Buffer.from(Native.seal(value), 'base64'),
  decryptString: value => Native.unseal(Buffer.from(value).toString('base64')),
});
const account = createAccountService({ filePath: 'account.session', safeStorage: sessionSafeStorage });
let accountStorageWarning = '';
function publishAccountUpdate(result) {
  if (result.success && typeof result.signedIn === 'boolean') accountStorageWarning = result.signedIn ? result.storageWarning || '' : '';
  emit('onAccountUpdated', result);
  return result;
}

// ===== 剧集登记与文件索引 =====
const seriesFor = id => state.series.find(row => row.series_id === String(id));
const taskFor = (id, index) => state.tasks.findLast(row => row.hongguoInfo.series_id === String(id) && row.hongguoInfo.vid_index === Number(index));
const mediaBytes = token => { try { return Native.mediaSize(token); } catch { return 0; } };
const fileFor = (id, index) => state.files.find(row => row.seriesId === String(id) && row.index === Number(index) && mediaBytes(row.token) > 0);
const controllers = new Map(), pausedControllers = new Set(), online = new Map();
const queue = { paused: true, workers: 0 };
for (const task of state.tasks) {
  task.title ||= `${task.hongguoInfo?.series_title || seriesFor(task.hongguoInfo?.series_id)?.series_title || '短剧'} 第${task.hongguoInfo?.vid_index || '?'}集`;
  if (['pending', 'downloading'].includes(task.status)) task.status = 'stopped';
  if (task.token && !mediaBytes(task.token)) { delete task.token; task.status = 'failed'; task.error = '下载文件缺失，请重试'; }
}
// 上次会话遗留的在线缓存（含未完成下载）一律清理；已下载文件在持久区，不受影响。
try { Native.clearMedia(); } catch { console.info('HG:media:startup_cleanup_failed'); }

function normalizeSeries(data, id) {
  if (!data || String(data.series_id) !== id || !Array.isArray(data.episodes) || !data.episodes.length || data.episodes.length > 5000) {
    fail('来源返回的剧集与请求不一致', 'INVALID_RESPONSE');
  }
  const episodes = data.episodes.map((row, index) => ({
    vid: String(row.vid), vid_index: Number(row.vid_index) > 0 ? Number(row.vid_index) : index + 1,
    title: String(row.title || ''), locked: row.locked === true,
    ...(row.content_type ? { content_type: String(row.content_type) } : {}),
    ...(row.web_available != null ? { web_available: row.web_available } : {}),
  }));
  if (new Set(episodes.map(row => row.vid)).size !== episodes.length) fail('来源分集数据重复', 'INVALID_RESPONSE');
  return {
    series_id: id, series_title: String(data.series_title || '未命名短剧'), cover: String(data.cover || ''),
    description: String(data.description || ''), source: String(data.source || ''), content_type: data.content_type || undefined,
    total: episodes.length, episode_count: Number(data.episode_count) || episodes.length, episodes,
  };
}

/** 剧集解析：纯数字 ID / 红果官网链接 / 分享短链（逐跳跟随取 series_id）/ xifan: / hema:。
 *  分集按桌面 v8.5 链路补全：openhongguo → App video_detail → 官网详情（vid_list）→ 备用接口。 */
async function resolveSeries(input, { force = false } = {}) {
  const raw = String(input ?? '').trim();
  if (!raw || raw.length > 8192) fail('请输入剧集编号、红果官网链接或分享短链');
  if (UNSUPPORTED_SOURCE.test(raw)) fail('此来源尚未接入 iPad 版', 'IOS_UNAVAILABLE');
  const id = /^(?:xifan|hema):/.test(raw) ? raw : String(await hongguo.resolveSeriesId(raw));
  if (UNSUPPORTED_SOURCE.test(id)) fail('此来源尚未接入 iPad 版', 'IOS_UNAVAILABLE');
  if (!SERIES_ID.test(id)) fail('剧集编号无效');
  const data = normalizeSeries(await hongguo.fetchEpisodeList(id, { force }), id);
  const old = seriesFor(id);
  state.series = [data, ...state.series.filter(row => row.series_id !== id)];
  if (state.playback[id]) state.playback[id] = history.applyEpisodeUpdate(state.playback[id], old, data);
  save();
  return success({ data: clone(data) });
}

function episodeRows(id) {
  const series = seriesFor(id);
  if (!series) return null;
  const rows = series.episodes.map(row => {
    const task = taskFor(id, row.vid_index), file = fileFor(id, row.vid_index), complete = !!file;
    return { ...row, status: complete ? 'completed' : task?.status === 'completed' ? 'missing' : task?.status || 'missing',
      progress: task?.progress || 0, taskId: task?.id || null, error: task?.error || '',
      fileUrl: complete ? `hongguo-local://f/${file.token}` : null, fileSize: complete ? mediaBytes(file.token) : 0,
      actualQuality: file?.quality || task?.actualQuality, savePath: complete ? file.token : null };
  });
  return { ...clone(series), episodes: rows, completedCount: rows.filter(row => row.status === 'completed').length };
}

// ===== 下载队列：1–3 并发（默认 2），暂停/停止可恢复，完成后持久化 =====
const maxConcurrent = () => SETTING_RULES.max_concurrent(settings().max_concurrent) ? settings().max_concurrent : 2;

function pump() {
  while (!queue.paused && queue.workers < maxConcurrent()) {
    const task = state.tasks.find(row => row.status === 'pending' && !controllers.has(row.id));
    if (!task) return;
    queue.workers++;
    runTask(task).finally(() => { queue.workers--; pump(); });
  }
}

async function runTask(task) {
  const controller = new AbortController();
  controllers.set(task.id, controller);
  Object.assign(task, { status: 'downloading', progress: 0, error: '' });
  try { save(); }
  catch { task.status = 'stopped'; controllers.delete(task.id); queue.paused = true; emit('onDownloadQueueChanged'); return; }
  emit('onDownloadQueueChanged');
  let media;
  try {
    media = await prepareMedia({ vid: task.hongguoInfo.vid, seriesId: task.hongguoInfo.series_id, quality: task.quality, signal: controller.signal,
      onProgress: (phase, stats = {}) => {
        task.progress = phase === 'decrypting' ? 100 : stats.total > 0 ? Math.min(100, Math.round(stats.received / stats.total * 100)) : 0;
        Object.assign(task, { receivedBytes: stats.received || 0, totalBytes: stats.total || 0, speed: stats.bytesPerSecond || 0 });
        emit('onDownloadProgress', { id: task.id, progress: task.progress, phase, ...stats, receivedBytes: task.receivedBytes, totalBytes: task.totalBytes, speed: task.speed });
      } });
    if (controller.signal.aborted) {
      Native.deleteMedia(media.token);
      if (pausedControllers.has(task.id) && !queue.paused) task.status = 'pending';
      return;
    }
    Native.persistMedia(media.token);
    state.files.push({ seriesId: task.hongguoInfo.series_id, index: task.hongguoInfo.vid_index, token: media.token, quality: media.quality });
    Object.assign(task, { token: media.token, status: 'completed', progress: 100, size: media.bytes, fileSize: media.bytes,
      actualQuality: media.quality, savePath: media.token, endTime: Date.now() });
    save(); emit('onDownloadCompleted', clone(task));
  } catch (error) {
    const resumed = controller.signal.aborted && pausedControllers.has(task.id) && !queue.paused;
    if (controller.signal.aborted) task.status = resumed ? 'pending' : 'stopped';
    else { task.status = 'failed'; task.error = error.message; }
    if (SOURCE_REJECTION.test(error.code || '')) {
      queue.paused = true;
      for (const pending of state.tasks) if (pending.status === 'pending') pending.status = 'stopped';
    }
    try { save(); } catch { /* onStorageError already reported. */ }
    if (!resumed) emit(controller.signal.aborted ? 'onDownloadStopped' : 'onDownloadFailed', clone(task));
  } finally {
    controllers.delete(task.id); pausedControllers.delete(task.id); emit('onDownloadQueueChanged');
  }
}

async function enqueue(payload) {
  const series = seriesFor(payload?.seriesId);
  if (!series) fail('未找到剧集，请先打开详情');
  if (!Array.isArray(payload.episodes) || !payload.episodes.length) fail('请选择下载集数');
  if (payload.export?.length) fail('iPad 版暂不支持文字导出，请取消文字导出后下载');
  if (payload.quality && !QUALITIES.includes(payload.quality)) fail('下载画质无效');
  const selected = payload.episodes.map(item => {
    const ep = series.episodes.find(row => row.vid === String(item?.vid) && row.vid_index === Number(item?.vid_index) && !row.locked);
    if (!ep) fail('分集与当前剧集不匹配');
    return ep;
  });
  let added = 0;
  for (const ep of selected) {
    const previous = taskFor(series.series_id, ep.vid_index);
    if (fileFor(series.series_id, ep.vid_index) || (previous && ['pending', 'downloading'].includes(previous.status))) continue;
    const task = { id: crypto.randomUUID(), title: `${series.series_title} 第${ep.vid_index}集`, status: 'pending', progress: 0,
      startTime: Date.now(), quality: payload.quality || settings().download_quality,
      hongguoInfo: { series_id: series.series_id, series_title: series.series_title, vid: ep.vid, vid_index: ep.vid_index, ep_title: ep.title } };
    state.tasks.push(task); added++;
    emit('onDownloadTaskAdded', clone(task));
  }
  save(); queue.paused = false; pump(); emit('onDownloadQueueChanged');
  return success({ added, count: added });
}

function releaseOnline(requestId) {
  const entry = online.get(requestId);
  if (!entry) return;
  online.delete(requestId);
  entry.controller.abort();
  if (entry.media) { try { Native.deleteMedia(entry.media.token); } catch { console.info('HG:media:release_failed'); } }
}

// ===== 搜索：红果（官网接口 + App 补搜，含续季补搜）/ 西饭 / 河马 =====
const normalizeTitle = value => String(value || '').normalize('NFKC').toLowerCase().replace(/[\s\p{P}\p{S}]+/gu, '');
function sourceEnabled(source) {
  if (!source || source === 'hongguo' || source === 'all') return true;
  if (['xifan', 'hema'].includes(source)) return settings().builtin_sources?.[source] !== false;
  return false;
}
async function searchHongguoSource(keyword, { page = 1, deadline, fuzzy = true } = {}) {
  const query = normalizeTitle(keyword);
  const hasMatch = rows => !!query && rows.some(row => normalizeTitle(row.series_title).includes(query));
  if (settings().search_app_enabled) {
    try {
      const app = await searchApp(keyword, { page, deadline });
      if (app.results?.length && hasMatch(app.results)) return { ...app, success: true, channel: 'app' };
    } catch (error) { console.info(`HG:search:app_failed:${error?.code || 'ERROR'}`); }
  }
  const web = await searchHongguo(keyword, { page, deadline });
  let results = web.results || [];
  if (fuzzy && page === 1 && !hasMatch(results)) {
    try {
      const app = await searchApp(keyword, { page: 1, deadline });
      const merged = new Map(results.map(row => [String(row.series_id), row]));
      for (const row of app.results || []) if (hasMatch([row]) && !merged.has(String(row.series_id))) merged.set(String(row.series_id), { ...row, app_search: true });
      results = [...merged.values()];
    } catch (error) { console.info(`HG:search:app_supplement_failed:${error?.code || 'ERROR'}`); }
  }
  return { ...web, success: true, results, channel: 'web', page, hasMore: !!web.hasMore, nextPage: web.hasMore ? page + 1 : null };
}
async function searchAtSource(keyword, options = {}) {
  const page = options.page ?? 1;
  if (!Number.isSafeInteger(page) || page < 1 || page > 50) fail('搜索页码必须是 1 至 50 的整数');
  const source = options.source && options.source !== 'all' ? options.source : 'hongguo';
  if (!sourceEnabled(source)) fail('此来源未开启或尚未接入 iPad 版');
  if (source === 'xifan' || source === 'hema') {
    const result = await (source === 'xifan' ? xifan : hema).search(keyword, page, { deadline: options.deadline });
    return { ...result, channel: source, page };
  }
  if (page > 1 && options.channel === 'app') return { ...await searchApp(keyword, { page, cursor: options.cursor || null, deadline: options.deadline }), success: true, channel: 'app', page };
  return searchHongguoSource(keyword, { page, deadline: options.deadline, fuzzy: options.fuzzy !== false });
}

// ===== 历史 =====
const recordPosition = (id, index, seconds, metadata) => {
  const series = seriesFor(id);
  if (!series) fail('剧集未登记');
  state.playback[id] = history.recordPlayback(state.playback[id], series, Number(index), Number(seconds), Date.now(), metadata);
  save();
};

Object.assign(api, {
  platform: 'ios',
  getAppInfo: async () => ({ ...APP_INFO }),
  getWindowLayout: async () => 'portrait', getAlwaysOnTop: async () => false,
  getSettings: async () => clone(settings()),
  saveSettings: guarded(async patch => {
    if (!patch || typeof patch !== 'object' || Array.isArray(patch)) fail('设置格式无效，未保存');
    const entries = Object.entries(patch);
    if (entries.some(([key]) => !Object.hasOwn(SETTING_RULES, key))) fail('包含 iPad 版尚未接入的设置，未保存');
    if (entries.some(([key, value]) => !SETTING_RULES[key](value))) fail('设置值无效，未保存');
    const previous = state.settings;
    state.settings = { ...previous, ...clone(patch) };
    try { save(); } catch (error) { state.settings = previous; throw error; }
    if ('max_concurrent' in patch) pump();
    globalThis.dispatchEvent?.(new CustomEvent('hongguo-playback-settings', { detail: clone(settings()) }));
    return success();
  }),
  getPlaybackSourceOrder: async () => success({ order: sourceOrder.getSourceOrder(), availability: { sdk: false } }),
  setPlaybackSourceOrder: guarded(async value => {
    const order = sourceOrder.normalizeSourceOrder(value), previous = state.settings;
    state.settings = { ...previous, playback_source_order: order };
    try { save(); } catch (error) { state.settings = previous; throw error; }
    sourceOrder.setSourceOrder(order);
    return success({ order, availability: { sdk: false } });
  }),
  getMediaSources: async () => success({ sources: [{ id: 'hongguo', label: '红果' }, { id: 'xifan', label: '西饭' }, { id: 'hema', label: '河马' }]
    .filter(source => sourceEnabled(source.id)) }),
  setBuiltinSourceEnabled: guarded(async (id, enabled) => {
    if (!['xifan', 'hema'].includes(id) || typeof enabled !== 'boolean') fail('来源开关无效');
    const previous = state.settings;
    state.settings = { ...previous, builtin_sources: { ...(previous.builtin_sources || {}), [id]: enabled } };
    try { save(); } catch (error) { state.settings = previous; throw error; }
    emit('onMediaSourcesChanged');
    return success();
  }),
  browseCategories: async () => [['real-drama', '真人剧'], ['comic-drama', '漫剧'], ['ai-drama', 'AI剧'], ['hot-drama', '综合热播榜', 'rank'],
    ['hot-real-drama', '真人热播榜', 'rank'], ['hot-comic-drama', '漫剧热播榜', 'rank'], ['hot-ai-drama', 'AI 热播榜', 'rank']]
    .map(([slug, label, group]) => ({ slug, label, ...(group ? { group } : {}) })),
  browseList: guarded(async (options = {}) => {
    const source = options.source || 'hongguo';
    if (!sourceEnabled(source)) return { success: false, results: [], error: '此来源已关闭或尚未接入 iPad 版' };
    if (source === 'xifan') return xifan.browseList(options);
    if (source === 'hema') return hema.browseList(options);
    if (options.catalogChannel != null && !['app', 'web'].includes(options.catalogChannel)) fail('不支持的红果目录线路');
    return options.catalogChannel === 'web' ? webCatalog(options) : appCatalog(options);
  }),
  searchSeries: guarded(async (keyword, options = {}) => {
    const kw = String(keyword || '').trim();
    if (!kw || kw.length > 200) fail('请输入 1 至 200 字的搜索词');
    const deadline = Date.now() + 20000;
    return seriesSearch.searchSeries(kw, (query, call) => searchAtSource(query, { ...options, deadline, ...(call || {}) }), state.series, { deadline });
  }),
  searchSeriesMore: guarded(async (keyword, options = {}) => {
    if (!Number.isSafeInteger(options?.page) || options.page < 2 || options.page > 50) fail('加载更多页码必须是 2 至 50 的整数');
    return searchAtSource(String(keyword || '').trim(), { ...options, deadline: Date.now() + 12000, fuzzy: false });
  }),
  searchResolve: guarded(input => resolveSeries(input)),
  hongguoResolve: guarded(input => resolveSeries(input)),
  getSeriesList: async options => clone(state.series.filter(row => !options?.downloadedOnly || state.files.some(file => file.seriesId === row.series_id && mediaBytes(file.token) > 0))),
  getSeriesEpisodes: guarded(async id => {
    const data = episodeRows(String(id));
    return data ? success({ data }) : { success: false, code: 'SERIES_NOT_FOUND', error: '请先打开剧集详情' };
  }),
  getSeriesProgress: async () => {
    const progress = {};
    for (const series of state.series) {
      const rows = episodeRows(series.series_id);
      progress[series.series_id] = { completed: rows.completedCount, total: rows.episodes.length };
    }
    return success({ progress, pending: [] });
  },
  warmSeriesProgress: guarded(async id => {
    const rows = episodeRows(String(id || ''));
    if (!rows) fail('剧集未登记');
    return success({ progress: { completed: rows.completedCount, total: rows.episodes.length } });
  }),
  playSeries: guarded(async payload => {
    if (!seriesFor(payload?.seriesId)) return { success: false, code: 'SERIES_NOT_FOUND', error: '请先打开剧集详情' };
    emit('onNavigate', { page: 'player', payload: clone(payload) });
    return success();
  }),
  forgetSeries: guarded(async id => {
    if (state.tasks.some(task => task.hongguoInfo.series_id === id && ['pending', 'downloading'].includes(task.status))) fail('请先停止该剧下载');
    state.series = state.series.filter(row => row.series_id !== id); save(); return success();
  }),
  getPublicDetails: guarded((seriesId, vid) => fetchPublicDetails(seriesId, vid)),
  getEpisodeComments: guarded(options => fetchEpisodeComments(options)),
  getEpisodeDanmaku: guarded(options => fetchDanmaku(options)),
  getAccountStatus: guarded(async () => {
    const result = await account.status();
    if (!result.signedIn) accountStorageWarning = '';
    return accountStorageWarning ? { ...result, storageWarning: accountStorageWarning } : result;
  }),
  openAccountWebLogin: guarded(async () => { await Native.openAccountLogin(); return success(); }),
  startAccountLogin: guarded(() => account.startLogin()),
  pollAccountLogin: guarded(async id => {
    const result = await account.pollLogin(id);
    if (result.status === 'signed-in') publishAccountUpdate(result);
    return result;
  }),
  cancelAccountLogin: async id => account.cancelLogin(id),
  logoutAccount: guarded(async () => publishAccountUpdate(await account.logout())),
  getAccountHistory: guarded(options => account.history(options)),
  getAccountFavorites: guarded(() => account.favorites()),
  playAccountHistory: guarded(async id => {
    const row = account.row(String(id));
    if (!row) fail('账号观看记录不存在，请刷新');
    if (!seriesFor(id)) await resolveSeries(String(id));
    const ep = seriesFor(id).episodes.find(item => item.vid === row.episode_id);
    if (!ep) fail('来源分集与账号记录不匹配');
    recordPosition(String(id), ep.vid_index, row.currentTime, { duration: row.duration });
    return api.playSeries({ seriesId: String(id), vidIndex: ep.vid_index, resume: true });
  }),
  playAccountFavorite: guarded(async id => {
    if (!seriesFor(id)) await resolveSeries(String(id));
    return api.playSeries({ seriesId: String(id), resume: true });
  }),
  findSeriesSequels: guarded(async id => {
    const series = seriesFor(id);
    if (!series) fail('剧集未登记');
    const result = await api.searchSeries(history.sequelKeyword(series));
    return success({ results: history.findSequels(series, result.results || []) });
  }),
  getPlaybackPosition: async id => clone(state.playback[id] || null),
  savePlaybackPosition: guarded(async (id, index, seconds, metadata) => {
    recordPosition(String(id), index, seconds, metadata);
    emit('onWatchHistoryUpdated');
    return success();
  }),
  getWatchHistory: async () => success({ results: history.listHistory(state.series, state.playback) }),
  removeWatchHistory: guarded(async id => { delete state.playback[id]; save(); emit('onWatchHistoryUpdated', { removedSeriesId: id }); return success(); }),
  acknowledgeWatchUpdates: guarded(async (id, snapshot) => {
    if (state.playback[id]) { state.playback[id] = history.acknowledge(state.playback[id], snapshot); save(); }
    return success();
  }),
  checkWatchHistoryItem: guarded(async id => { await resolveSeries(String(id), { force: true }); emit('onWatchHistoryUpdated'); return success(); }),
  refreshWatchHistory: guarded(async () => {
    const rows = history.listHistory(state.series, state.playback).slice(0, 10);
    let failed = 0;
    for (let index = 0; index < rows.length; index++) {
      try { await resolveSeries(rows[index].series_id, { force: true }); } catch { failed++; }
      emit('onWatchHistoryProgress', { checked: index + 1, total: rows.length });
    }
    emit('onWatchHistoryUpdated');
    return success({ checked: rows.length, failed });
  }),
  // 本机文件：hongguo-local://f/<token> → 本机 HTTP Range 地址；不读 Base64、不建 Blob。
  openLocalPlayback: guarded(async fileUrl => {
    const token = String(fileUrl || '').match(LOCAL_FILE_URL)?.[1] || tokenFromMediaUrl(fileUrl);
    if (!MEDIA_TOKEN_PATTERN.test(token || '') || !state.files.some(file => file.token === token) || mediaBytes(token) <= 0) fail('本机视频未登记或已失效');
    return success({ url: mediaUrl(token) });
  }),
  releaseLocalPlayback: async () => success(),
  prepareOnlinePlay: guarded(async payload => {
    const series = seriesFor(payload?.seriesId);
    if (!series?.episodes.some(ep => ep.vid === String(payload.vid) && ep.vid_index === Number(payload.vidIndex) && !ep.locked)) fail('播放分集与剧集不匹配');
    const quality = payload.quality || 'auto';
    if (!QUALITIES.includes(quality)) fail('在线播放画质无效');
    releaseOnline(payload.requestId);
    const entry = { controller: new AbortController(), prefetch: !!payload.prefetch, vid: String(payload.vid) };
    online.set(payload.requestId, entry);
    try {
      entry.media = await prepareMedia({ vid: payload.vid, seriesId: series.series_id, quality, signal: entry.controller.signal,
        allowLowerQuality: payload.allowLowerQuality === true, contentType: payload.contentType,
        onProgress: (phase, stats = {}) => {
          const percent = phase === 'decrypting' ? 100 : stats.total > 0 ? Math.min(100, Math.round(stats.received / stats.total * 100)) : 0;
          emit('onOnlinePlayProgress', { requestId: payload.requestId, vid: payload.vid, phase, percent, ...stats });
        } });
      if (entry.controller.signal.aborted || online.get(payload.requestId) !== entry) {
        Native.deleteMedia(entry.media.token);
        fail('已取消', 'ERR_CANCELED');
      }
      return success({ url: entry.media.url, token: entry.media.token, codec: entry.media.codec, quality: entry.media.quality,
        bytes: entry.media.bytes, source: entry.media.source, streamId: entry.media.token, cached: false, streaming: false });
    } catch (error) {
      if (online.get(payload.requestId) === entry) online.delete(payload.requestId);
      throw error;
    }
  }),
  releaseOnlinePlay: async payload => { releaseOnline(payload?.requestId); return success(); },
  promoteOnlinePlay: async payload => {
    const entry = online.get(payload?.requestId);
    if (!entry) return { success: false, error: '准备任务已结束' };
    entry.prefetch = false;
    return success();
  },
  onlineCacheStatus: async () => success({ count: [...online.values()].filter(row => row.media).length,
    bytes: [...online.values()].reduce((sum, row) => sum + (row.media?.bytes || 0), 0) }),
  clearOnlineCache: guarded(async () => {
    for (const id of [...online.keys()]) releaseOnline(id);
    if (!state.tasks.some(task => task.status === 'downloading')) Native.clearMedia();
    return success();
  }),
  clearSeriesPlaybackCache: guarded(async seriesId => {
    const vids = new Set(seriesFor(seriesId)?.episodes.map(ep => ep.vid) || []);
    for (const [id, entry] of [...online]) if (vids.has(entry.vid)) releaseOnline(id);
    return success();
  }),
  compatCacheStatus: async () => success({ files: 0, bytes: 0, maxBytes: 0 }),
  clearCompatCache: async () => success({ count: 0, freed: 0 }),
  getFfmpegStatus: async () => ({ available: false, error: 'iPad 版使用系统硬件解码，不提供兼容转换' }),
  setEpisodePanelOpen: async () => success(),
  openExternalUrl: guarded(async url => {
    let target;
    try { target = new URL(String(url)); } catch { fail('链接无效'); }
    if (target.protocol !== 'https:' || target.username || target.password) fail('仅支持打开 https 网页链接');
    const result = await Native.openExternalUrl(target.href);
    return result?.opened === false ? { success: false, error: '系统未能打开链接' } : success();
  }),
  hongguoDownloadBatch: guarded(enqueue),
  downloadSingleEpisode: guarded(async (id, index, quality) => {
    const ep = seriesFor(id)?.episodes.find(row => row.vid_index === Number(index));
    if (!ep) fail('分集不存在');
    return enqueue({ seriesId: String(id), episodes: [ep], quality });
  }),
  downloadFollowingEpisodes: guarded(async (id, index, quality) => {
    const series = seriesFor(id);
    if (!Number.isSafeInteger(index) || index < 1) fail('起始集数无效');
    if (!series?.episodes.some(ep => ep.vid_index === index)) fail('未找到起始分集，请重新打开剧集');
    const episodes = series.episodes.filter(ep => ep.vid_index >= index && !ep.locked && !fileFor(series.series_id, ep.vid_index)
      && !['pending', 'downloading'].includes(taskFor(series.series_id, ep.vid_index)?.status));
    if (!episodes.length) return success({ count: 0 });
    return enqueue({ seriesId: series.series_id, episodes, quality });
  }),
  getDownloadTasks: async () => clone(state.tasks), getMergeTasks: async () => [],
  getQueueStatus: async () => ({ active: controllers.size, queued: state.tasks.filter(task => task.status === 'pending').length,
    paused: queue.paused, maxConcurrent: maxConcurrent() }),
  stopDownload: guarded(async id => {
    const task = state.tasks.find(row => row.id === id);
    if (!task) fail('任务不存在');
    if (task.status === 'completed') return success();
    task.status = 'stopped'; save(); controllers.get(id)?.abort(); emit('onDownloadStopped', clone(task));
    return success();
  }),
  pauseAll: guarded(async () => {
    queue.paused = true;
    for (const task of state.tasks) if (['pending', 'downloading'].includes(task.status)) task.status = 'stopped';
    save();
    for (const [id, controller] of controllers) { pausedControllers.add(id); controller.abort(); }
    emit('onDownloadQueueChanged');
    return success();
  }),
  resumeAll: guarded(async () => {
    for (const task of state.tasks) {
      if (controllers.has(task.id)) continue;
      if (['stopped', 'failed'].includes(task.status)) { task.status = 'pending'; task.error = ''; }
    }
    save(); queue.paused = false; pump(); emit('onDownloadQueueChanged');
    return success();
  }),
  retryTask: guarded(async id => {
    const task = state.tasks.find(row => row.id === id);
    if (!task) fail('任务不存在');
    if (controllers.has(id)) fail('任务正在停止，请稍后重试');
    if (!['failed', 'stopped'].includes(task.status)) return success();
    task.status = 'pending'; task.error = ''; save(); queue.paused = false; pump(); emit('onDownloadQueueChanged');
    return success();
  }),
  retryTasks: guarded(async ids => { for (const id of ids || []) await api.retryTask(id); return success(); }),
  getStorageUsage: async () => {
    const series = state.series.map(row => {
      const files = state.files.filter(file => file.seriesId === row.series_id && mediaBytes(file.token) > 0);
      return { series_id: row.series_id, files: files.length, bytes: files.reduce((sum, file) => sum + mediaBytes(file.token), 0), merged: 0 };
    });
    return success({ series, totalFiles: series.reduce((sum, row) => sum + row.files, 0), totalBytes: series.reduce((sum, row) => sum + row.bytes, 0) });
  },
  deleteEpisodeFile: guarded(async (id, index) => {
    const matches = row => row.hongguoInfo.series_id === String(id) && row.hongguoInfo.vid_index === Number(index);
    if (state.tasks.some(row => matches(row) && controllers.has(row.id))) fail('请先停止下载');
    let count = 0, freed = 0;
    for (const file of state.files.filter(row => row.seriesId === String(id) && row.index === Number(index))) {
      const bytes = mediaBytes(file.token);
      Native.deleteMedia(file.token);
      if (bytes) { count++; freed += bytes; }
    }
    state.files = state.files.filter(row => row.seriesId !== String(id) || row.index !== Number(index));
    for (const task of state.tasks.filter(matches)) {
      if (task.token) Native.deleteMedia(task.token);
      delete task.token; task.status = 'stopped'; task.progress = 0;
    }
    save(); emit('onDownloadQueueChanged');
    return success({ count, freed });
  }),
  cleanupWatchedEpisode: guarded(async (id, index) => {
    const result = await api.deleteEpisodeFile(id, index);
    if (!result.success) return result;
    return success({ deleted: result.count > 0, count: result.count, freed: result.freed });
  }),
});

api.deleteTasksWithFiles = guarded(async (ids, deleteFiles) => {
  if (!Array.isArray(ids)) fail('任务编号无效');
  for (const id of ids) {
    const task = state.tasks.find(row => row.id === id);
    if (task && task.status !== 'completed') { task.status = 'stopped'; controllers.get(id)?.abort(); }
  }
  for (const task of state.tasks.filter(row => ids.includes(row.id))) {
    if (deleteFiles && task.token) { Native.deleteMedia(task.token); state.files = state.files.filter(file => file.token !== task.token); }
  }
  state.tasks = state.tasks.filter(row => !ids.includes(row.id));
  save(); emit('onDownloadQueueChanged');
  return success();
});
api.deleteTaskWithFiles = (id, files) => api.deleteTasksWithFiles([id], files);
api.deleteTask = id => api.deleteTasksWithFiles([id], false);
api.deleteTasks = ids => api.deleteTasksWithFiles(ids, false);
api.deleteSeriesFiles = guarded(async id => {
  for (const index of [...new Set(state.files.filter(row => row.seriesId === String(id)).map(row => row.index))]) {
    const result = await api.deleteEpisodeFile(id, index);
    if (!result.success) return result;
  }
  return success();
});
api.deleteAllDownloaded = guarded(async () => {
  for (const id of [...new Set(state.files.map(file => file.seriesId))]) {
    const result = await api.deleteSeriesFiles(id);
    if (!result.success) return result;
  }
  return success();
});

// ===== 原生回调与页面生命周期 =====
globalThis[protocol.CALLBACKS.accountCookie] = async cookie => {
  const result = await guarded(value => account.completeWebLogin(value))(cookie);
  publishAccountUpdate(result);
  if (!result.success) emit('onStorageError', { error: result.error });
};
globalThis[protocol.CALLBACKS.accountLoginClosed] = () => emit('onAccountUpdated', { success: false, cancelled: true });

const inPictureInPicture = video => video.webkitPresentationMode === 'picture-in-picture' || document.pictureInPictureElement === video;
export function pausePlayback() {
  // 系统画中画中的视频需要在后台继续播放。
  for (const video of document.querySelectorAll('video')) if (!inPictureInPicture(video)) video.pause();
  if (![...document.querySelectorAll('video')].some(video => !video.paused)) Native.awake(false);
}
globalThis[protocol.CALLBACKS.appState] = value => { if (value === 'background') pausePlayback(); };

export function installPageHooks(target = globalThis) {
  const doc = target.document;
  if (!doc) return;
  const syncOrientation = () => doc.documentElement.classList.toggle('device-landscape', target.innerWidth > target.innerHeight);
  doc.documentElement.classList.add('platform-ios');
  syncOrientation();
  target.addEventListener('resize', syncOrientation);
  target.addEventListener('orientationchange', syncOrientation);
  doc.addEventListener('visibilitychange', () => { if (doc.hidden) pausePlayback(); });
  doc.addEventListener('play', event => { if (event.target.tagName === 'VIDEO') Native.awake(true); }, true);
  for (const name of ['pause', 'ended']) doc.addEventListener(name, event => {
    if (event.target.tagName === 'VIDEO' && ![...doc.querySelectorAll('video')].some(video => !video.paused)) Native.awake(false);
  }, true);
  target.pausePlayback = pausePlayback;
  target.electronAPI = api;
}

installPageHooks();

/** iPad 自有页面（我的 / 设置）跳转到共享页面：复用 App 的 onNavigate 监听。 */
export function navigate(page, payload) {
  emit('onNavigate', payload ? { page, payload: clone(payload) } : { page });
}

export { resolveSeries, stateLocked as startedLocked };

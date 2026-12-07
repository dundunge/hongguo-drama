'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const path = require('node:path');
const { paths } = require('../bundle.cjs');
const h = require('./harness.cjs');

const desktop = require(path.join(paths.repo, 'src/native/hongguo.js'));
const SID = '7300000000000000001', SID_WEB = '7300000000000000002', SID_DL = '7300000000000000003';
const vidOf = (sid, n) => `${sid.slice(0, 15)}${String(n).padStart(4, '0')}`;
const MEDIA_URL = new RegExp(`^${h.CONFIG.origin.replace(/[.:/]/g, '\\$&')}/media/[0-9a-f-]{36}\\.mp4\\?sid=${h.CONFIG.sid}$`);
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

function routerHtml(sid, vids, extra = {}) {
  const data = { isSuccess: true, series_id: sid, seriesDetail: { series_id: sid, series_name: '测试短剧', series_cover: 'https://p3-novel.byteimg.com/c.jpg', vid_list: vids, ...extra } };
  return `<html><script>window._ROUTER_DATA = ${JSON.stringify({ loaderData: { 'player_(series_id)/page': data } })};</script></html>`;
}

/** 上游模拟：App 签名接口全部 500；官网提供分享跳转、详情页（#217 缩水 v1_ 列表）与公开兜底。 */
function createUpstream({ encrypted, plainMedia = crypto.randomBytes(4096), mediaDelay = 0 } = {}) {
  const log = [], inflight = { now: 0, max: 0 };
  const router = async req => {
    const url = new URL(req.url);
    log.push(`${req.method} ${url.hostname}${url.pathname}`);
    if (/(?:^|\.)(?:fqnovel|snssdk)\.com$/.test(url.hostname)) return { status: 500, body: '' };
    if (url.hostname === 'hongguoduanju.com') {
      if (url.pathname === '/s/AbCdEf') return { status: 302, headers: { Location: `https://hongguoduanju.com/player/${SID}?from=share` } };
      if (url.pathname === '/api/video/protected/fallback-play-info') {
        const item = JSON.parse(req.body.toString()).item_id;
        if (/^v1_/.test(item)) return { status: 200, headers: { 'Content-Type': 'application/json' },
          body: { code: 0, main_url: `https://v3-web.qznovelvod.com/public/${item}.mp4`, url_expire: Math.floor(Date.now() / 1000) + 3600 } };
        return { status: 200, body: { code: 1, error: 'public_fallback_unavailable' } };
      }
      const sid = url.pathname.match(/^\/player\/(\d+)$/)?.[1] || url.searchParams.get('series_id');
      if (sid === SID) return { status: 200, body: routerHtml(SID, Array.from({ length: 10 }, (_, i) => `v1_PublicToken${String(i + 1).padStart(4, '0')}`), { episode_cnt: 60 }) };
      if (sid === SID_WEB) return { status: 200, body: routerHtml(SID_WEB, Array.from({ length: 12 }, (_, i) => vidOf(SID_WEB, i + 1)), { episode_cnt: 12 }) };
      return { status: 404, body: '' };
    }
    if (req.media) {
      inflight.now++; inflight.max = Math.max(inflight.max, inflight.now);
      try {
        if (mediaDelay) await sleep(mediaDelay);
        if (url.pathname.startsWith('/enc/')) return { status: 200, body: encrypted.file };
        return { status: 200, headers: { 'Content-Type': 'video/mp4' }, body: plainMedia };
      } finally { inflight.now--; }
    }
    return { status: 503, body: '' };
  };
  return { router, log, inflight, plainMedia };
}

/** openhongguo Go 运行时替身：与 WASM 暴露的 __openhongguo.newClient 同一接口。 */
function fakeOpenhongguo(mode) {
  const calls = [];
  return { calls, runtime: { newClient: () => ({ call: async (name, raw) => {
    const args = JSON.parse(raw);
    calls.push(name);
    if (name === 'getSeriesBatch') {
      if (args[0][0] !== SID && args[0][0] !== SID_DL) throw { code: 'CONTENT_UNAVAILABLE', message: 'not found' };
      const sid = args[0][0], count = sid === SID ? 60 : 3;
      return JSON.stringify([{ series: { id: sid, title: '测试短剧', episode_count: count, cover_url: 'https://p3-novel.byteimg.com/c.jpg', content_type: '1004' },
        episodes: Array.from({ length: count }, (_, i) => ({ id: vidOf(sid, i + 1), series_id: sid, number: i + 1, title: `第${i + 1}集`, playable: true })) }]);
    }
    if (name === 'resolvePlayback') {
      const current = mode.value;
      if (current === 'limited') throw { code: 'ANONYMOUS_LIMITED', message: 'anonymous device limited', retryable: true };
      const vid = args[0], encrypted = current === 'encrypted';
      return JSON.stringify({ playback: { episode_id: vid, duration_seconds: 60, protected: encrypted,
        streams: [...(current === 'bytevc2' ? [] : [{ url: `https://v9-cdn.fqnovelvod.com/${encrypted ? 'enc' : 'plain'}/${vid}.mp4`, codec: 'h264', width: 720, height: 1280, definition: '720p' }]),
          { url: `https://v9-cdn.fqnovelvod.com/bvc2/${vid}.mp4`, codec: 'bytevc2', width: 1080, height: 1920 }] },
        contentKey: encrypted ? { key: mode.key.toString('hex') } : null });
    }
    if (name === 'resetDevice') return 'null';
    throw { code: 'UNKNOWN', message: name };
  } }) } };
}

async function loadBridge({ state = null, mode = { value: 'limited' }, upstream = createUpstream(), nativeOptions = {}, clock = h.createClock() } = {}) {
  const native = h.createNative({ state: state && JSON.stringify(state), router: upstream.router, ...nativeOptions });
  const { fetch, calls: fetchCalls } = h.createFetch(native.store);
  const openhongguo = fakeOpenhongguo(mode);
  const loaded = await h.load('bridge.js', { native, fetch, clock, extra: { __openhongguo: openhongguo.runtime } });
  return { ...loaded, api: loaded.exports.api, upstream, openhongguo, clock, fetchCalls };
}

test('同步 prompt / 异步 postMessage 线路协议：前缀、版本、白名单、错误码、进度、取消与媒体地址签发', async () => {
  // 真实 WKWebView 线路：不注入 Native，只提供 prompt 与 webkit.messageHandlers.native。
  const prompts = [], posted = [];
  const extra = {
    Native: undefined,
    prompt: text => {
      prompts.push(text);
      assert.ok(text.startsWith(h.CONFIG.syncPrefix));
      const message = JSON.parse(text.slice(h.CONFIG.syncPrefix.length));
      if (message.op === 'readPrivate') return JSON.stringify({ ok: true, data: h.b64('凭据') });
      if (message.op === 'mediaSize') return JSON.stringify({ ok: true, data: 1234 });
      return JSON.stringify({ ok: false, error: '磁盘已满', code: 'STORAGE_FAILED' });
    },
    webkit: { messageHandlers: { native: { postMessage: message => posted.push(JSON.parse(JSON.stringify(message))) } } },
  };
  const native = h.createNative();
  const { context } = h.createContext({ native: undefined, extra });
  native.store.context = context;
  const vm = require('node:vm');
  vm.runInContext(`(function (module, exports) {\n${await h.bundle('native-bridge.js')}\n})(module, module.exports);`, context);
  const bridge = context.module.exports;
  assert.equal(Buffer.from(bridge.Native.readPrivate('account.session'), 'base64').toString(), '凭据');
  assert.deepEqual(JSON.parse(prompts[0].slice(h.CONFIG.syncPrefix.length)), { v: 1, op: 'readPrivate', name: 'account.session' });
  assert.throws(() => bridge.Native.readPrivate('../state.json'), error => error.code === 'INVALID_ARGUMENT');
  assert.throws(() => bridge.Native.mediaSize('../../etc/passwd'), error => error.code === 'INVALID_ARGUMENT');
  assert.equal(prompts.length, 1, '白名单外的名称不得到达原生层');
  assert.throws(() => bridge.Native.writeState('{}'), error => error.code === 'STORAGE_FAILED' && error.message === '磁盘已满');
  assert.equal(bridge.Native.mediaSize('12345678-1234-1234-1234-123456789abc.mp4'), 1234);

  const progress = [];
  const pending = bridge.Native.request({ url: 'https://hongguoduanju.com/', headers: { Accept: '*/*' }, timeout: 2000 }, { onProgress: value => progress.push(h.json(value)) });
  const sent = posted.at(-1);
  assert.equal(sent.v, 1); assert.equal(sent.op, 'request'); assert.ok(Number.isSafeInteger(sent.id) && sent.id > 0);
  assert.deepEqual({ url: sent.url, method: sent.method, media: sent.media, body: sent.body, timeout: sent.timeout }, { url: 'https://hongguoduanju.com/', method: 'GET', media: false, body: null, timeout: 2000 });
  assert.equal(sent.maxBytes, h.protocol.LIMITS.responseBodyBytes);
  assert.equal(sent.docId, h.CONFIG.docId);
  context.__nativeProgress(sent.id, 10, 20, sent.docId);
  context.__nativeResponse(sent.id, JSON.stringify({ status: 200, headers: {}, body: h.b64('ok') }), sent.docId);
  assert.equal(Buffer.from((await pending).body, 'base64').toString(), 'ok');
  assert.deepEqual(progress, [{ received: 10, total: 20 }]);

  const controller = new context.AbortController();
  const cancelled = bridge.Native.request({ url: 'https://hongguoduanju.com/x', media: true }, { signal: controller.signal });
  const mediaRequest = posted.at(-1);
  assert.equal(mediaRequest.maxBytes, 256 * 1024 * 1024);
  controller.abort();
  await assert.rejects(cancelled, error => error.code === 'ERR_CANCELED');
  assert.deepEqual(posted.at(-1), { v: 1, op: 'cancel', target: mediaRequest.id, docId: h.CONFIG.docId });
  context.__nativeResponse(mediaRequest.id, '{"status":200}', mediaRequest.docId); // 取消后的迟到回调被忽略
  bridge.Native.awake(true);
  assert.deepEqual(posted.at(-1), { v: 1, op: 'awake', enabled: true, docId: h.CONFIG.docId });

  const failed = bridge.Native.decryptMediaFile({ token: '12345678-1234-1234-1234-123456789abc.mp4', jobs: [] });
  context.__nativeResponse(posted.at(-1).id, JSON.stringify({ error: '计划无效', code: 'INVALID_PLAN' }), h.CONFIG.docId);
  await assert.rejects(failed, error => error.code === 'INVALID_PLAN');

  const token = '12345678-1234-1234-1234-123456789abc.mp4';
  assert.equal(bridge.mediaUrl(token), `${h.CONFIG.origin}/media/${token}?sid=${h.CONFIG.sid}`);
  assert.equal(bridge.tokenFromMediaUrl(bridge.mediaUrl(token)), token);
  assert.equal(bridge.tokenFromMediaUrl(`${h.CONFIG.origin}/media/${token}?sid=other_session_00000`), null);
  for (const secondSid of [h.CONFIG.sid, 'other_session_00000']) {
    assert.equal(bridge.tokenFromMediaUrl(`${bridge.mediaUrl(token)}&sid=${secondSid}`), null);
  }
  assert.equal(bridge.tokenFromMediaUrl(`http://127.0.0.1:1/media/${token}?sid=${h.CONFIG.sid}`), null);
  assert.throws(() => bridge.mediaUrl('x.mp4'), /令牌/);
});

test('缺少启动注入、文档代次无效或协议版本不符时拒绝工作', async () => {
  for (const config of [null, { ...h.CONFIG, origin: 'http://evil.example:80' }, { ...h.CONFIG, sid: 'short' }, { ...h.CONFIG, version: 2 },
    ...[undefined, 1234567890123456, 'a'.repeat(15), 'a'.repeat(65), 'a'.repeat(23) + '+'].map(docId => ({ ...h.CONFIG, docId }))]) {
    const { context } = h.createContext({ native: undefined, config, extra: { prompt: () => '{"ok":true}', webkit: { messageHandlers: { native: { postMessage() {} } } } } });
    const vm = require('node:vm');
    vm.runInContext(`(function (module, exports) {\n${await h.bundle('native-bridge.js')}\n})(module, module.exports);`, context);
    assert.equal(context.module.exports.iosConfig, null);
    assert.throws(() => context.module.exports.Native.readState(), error => error.code === 'IOS_BRIDGE_UNAVAILABLE');
  }
});

test('主帧跨文档后复用 id=1，旧文档和缺少 docId 的响应及进度均被丢弃', async () => {
  const oldDoc = await h.load('native-bridge.js'), newDoc = await h.load('native-bridge.js', { config: { ...h.CONFIG, docId: h.newDocId() } });
  const progress = [];
  const request = { url: 'https://hongguoduanju.com/example' };
  const previous = oldDoc.exports.Native.request(request);
  const current = newDoc.exports.Native.request(request, { onProgress: value => progress.push(value.received) });
  const [oldMessage] = oldDoc.store.posts, [newMessage] = newDoc.store.posts;
  assert.equal(oldMessage.id, 1);
  assert.equal(newMessage.id, 1);
  assert.notEqual(oldMessage.docId, newMessage.docId);
  const response = newDoc.context.__nativeResponse, update = newDoc.context.__nativeProgress;
  let settled = false;
  current.then(() => { settled = true; });
  response(1, '{"status":418}', oldMessage.docId);
  response(1, '{"status":418}');
  update(1, 11, 20, oldMessage.docId);
  update(1, 12, 20);
  await Promise.resolve();
  assert.equal(settled, false);
  assert.deepEqual(progress, []);
  update(1, 13, 20, newMessage.docId);
  response(1, '{"status":200}', newMessage.docId);
  assert.equal((await current).status, 200);
  assert.deepEqual(progress, [13]);
  await previous;
});

test('本机资料：损坏状态进入只读保护、不覆盖原文件；默认设置对齐 v8.5；保存失败回滚', async () => {
  const locked = await loadBridge({ nativeOptions: { state: '{"series": [broken' } });
  const errors = [];
  locked.api.onStorageError(value => errors.push(value.error));
  await sleep(0);
  assert.match(errors[0], /只读保护/);
  const result = await locked.api.saveSettings({ cache_next_episode: false });
  assert.equal(result.success, false);
  assert.equal(result.code, 'STATE_LOCKED');
  assert.equal(locked.store.writes, 0);
  assert.equal(locked.store.state, '{"series": [broken', '原文件保持不变');

  const fresh = await loadBridge();
  const settings = h.json(await fresh.api.getSettings());
  for (const [key, value] of Object.entries({ compat_mode: false, online_quality: 'auto', download_quality: 'auto', cache_next_episode: true, picture_in_picture_mode: 'native', max_concurrent: 2 })) {
    assert.deepEqual(settings[key], value, key);
  }
  assert.deepEqual(settings.playback_source_order, ['openhongguo', 'app', 'web']);

  const failing = await loadBridge({ nativeOptions: { failWrites: true } });
  const failed = await failing.api.saveSettings({ max_concurrent: 3 });
  assert.equal(failed.success, false);
  assert.equal((await failing.api.getSettings()).max_concurrent, 2, '写入失败后内存设置回滚');
});

test('saveSettings 白名单与类型/范围校验', async () => {
  const { api, store } = await loadBridge();
  const good = { download_quality: '1080p', online_quality: 'compat', cache_next_episode: false, auto_delete_watched: true, show_danmaku_controls: false,
    max_concurrent: 3, watch_updates_enabled: false, watch_sequels_enabled: false, picture_in_picture_mode: 'custom', search_app_enabled: true, compat_mode: true, export_text: [] };
  for (const [key, value] of Object.entries(good)) assert.equal((await api.saveSettings({ [key]: value })).success, true, key);
  assert.equal((await api.saveSettings(good)).success, true);
  const writes = store.writes;
  for (const patch of [{ max_concurrent: 4 }, { max_concurrent: 0 }, { max_concurrent: 1.5 }, { max_concurrent: '2' }, { download_quality: '4k' },
    { online_quality: '360p' }, { picture_in_picture_mode: 'floating' }, { cache_next_episode: 'yes' }, { export_text: ['srt'] },
    { root: '/var/mobile' }, { proxy_url: 'http://x' }, { stealth_wake_region: {} }, { custom_sources: [] }, null, [], 'x']) {
    const result = await api.saveSettings(patch);
    assert.equal(result.success, false, JSON.stringify(patch));
  }
  assert.equal(store.writes, writes, '被拒绝的设置不写盘');
  const saved = h.json(await api.getSettings());
  assert.equal(saved.max_concurrent, 3);
  assert.equal(saved.root, '应用私有下载目录');
  const order = h.json(await api.setPlaybackSourceOrder(['web', 'sdk', 'web', 'evil', 'app']));
  assert.deepEqual(order, { success: true, order: ['web', 'app', 'openhongguo'], availability: { sdk: false } });
  assert.deepEqual(h.json(await api.getPlaybackSourceOrder()).order, ['web', 'app', 'openhongguo']);
});

test('剧集解析：分享短链跳转取 series_id，openhongguo 补全官网缩水分集；openhongguo/App 失败时回退官网详情', { timeout: 60000 }, async () => {
  const { api, upstream, openhongguo } = await loadBridge();
  const shared = h.json(await api.hongguoResolve('看这部剧 https://hongguoduanju.com/s/AbCdEf 。'));
  assert.equal(shared.success, true, shared.error);
  assert.equal(shared.data.series_id, SID);
  assert.equal(shared.data.total, 60, '官网只给 10 个 v1_ 令牌时仍得到完整 60 集');
  assert.equal(shared.data.source, 'openhongguo');
  assert.ok(shared.data.episodes.every((ep, i) => ep.vid === vidOf(SID, i + 1) && ep.vid_index === i + 1));
  assert.ok(upstream.log.includes('GET hongguoduanju.com/s/AbCdEf'));
  assert.ok(openhongguo.calls.includes('getSeriesBatch'));
  assert.equal(h.json(await api.hongguoResolve(SID)).data.total, 60, '纯数字 ID');

  const web = h.json(await api.hongguoResolve(`https://hongguoduanju.com/player/${SID_WEB}`));
  assert.equal(web.success, true, web.error);
  assert.equal(web.data.source, 'web');
  assert.equal(web.data.total, 12);
  const order = upstream.log.filter(line => /fqnovel|hongguoduanju\.com\/(?:player|detail)/.test(line));
  assert.ok(order.findIndex(line => line.includes('fqnovel')) < order.findLastIndex(line => line.includes(`/player/${SID_WEB}`) || line.includes('/detail')), 'App 详情先于官网详情尝试');
  const listed = h.json(await api.getSeriesList());
  assert.deepEqual(listed.map(row => row.series_id), [SID_WEB, SID]);
  for (const input of ['', 'reelshort:abc', 'custom:x', 'x'.repeat(9000)]) assert.equal((await api.hongguoResolve(input)).success, false, input);
});

test('播放取址：openhongguo 限流冷却 60 秒内跳过，回退 App 再到官网公开兜底（v1_ 映射）；冷却后恢复并走磁盘 CENC 解密', { timeout: 90000 }, async () => {
  const key = crypto.randomBytes(16), encrypted = h.syntheticCencMp4({ key, seed: 11 });
  const mode = { value: 'limited', key };
  const upstream = createUpstream({ encrypted });
  const { api, store, openhongguo, clock, fetchCalls } = await loadBridge({ mode, upstream });
  assert.equal((await api.hongguoResolve(SID)).success, true);
  const resolvePlayback = () => openhongguo.calls.filter(name => name === 'resolvePlayback').length;
  const progress = [];
  api.onOnlinePlayProgress(value => progress.push(value.phase));

  const first = h.json(await api.prepareOnlinePlay({ requestId: 'r1', seriesId: SID, vid: vidOf(SID, 1), vidIndex: 1, quality: 'auto', allowLowerQuality: true }));
  assert.equal(first.success, true, first.error);
  assert.match(first.url, MEDIA_URL, '播放地址是本机 HTTP Range 地址');
  assert.doesNotMatch(first.url, /^blob:/);
  assert.equal(first.source, 'web');
  assert.ok(store.media.get(first.token).equals(upstream.plainMedia), '原生落盘内容即播放内容');
  assert.equal(resolvePlayback(), 1);
  const fallback = upstream.log.filter(line => line.includes('fallback-play-info'));
  assert.equal(fallback.length, 2, '先用数字 vid，再用 v1_ 令牌重试');
  const firstApp = upstream.log.findIndex(line => line.includes('fqnovel.com'));
  const firstFallback = upstream.log.findIndex(line => line.includes('fallback-play-info'));
  assert.ok(firstApp >= 0 && firstApp < firstFallback, 'App 签名接口在官网兜底之前尝试');
  assert.ok(upstream.log.some(line => line.startsWith('GET v3-web.qznovelvod.com/public/v1_PublicToken0001')));
  assert.ok(progress.includes('downloading'));

  const second = h.json(await api.prepareOnlinePlay({ requestId: 'r2', seriesId: SID, vid: vidOf(SID, 2), vidIndex: 2, quality: 'auto', allowLowerQuality: true }));
  assert.equal(second.success, true, second.error);
  assert.equal(resolvePlayback(), 1, '60 秒冷却内不再请求 openhongguo');
  assert.ok(upstream.log.some(line => line.includes('v1_PublicToken0002')));

  clock.advance(61_000);
  mode.value = 'encrypted';
  const third = h.json(await api.prepareOnlinePlay({ requestId: 'r3', seriesId: SID, vid: vidOf(SID, 3), vidIndex: 3, quality: 'auto', allowLowerQuality: true }));
  assert.equal(third.success, true, third.error);
  assert.equal(resolvePlayback(), 2, '冷却结束后恢复 openhongguo');
  assert.equal(third.source, 'openhongguo');
  assert.equal(third.codec, 'h264', 'ByteVC2 备选被跳过');
  assert.match(third.url, MEDIA_URL);
  assert.equal(store.decrypts.length, 1, '加密片只跨桥一次解密计划');
  const plan = store.decrypts[0];
  assert.ok(!('data' in plan) && plan.newMoov.length < 64 * 1024, '计划只含 moov，不含整片 Base64');
  assert.ok(store.media.get(third.token).equals(desktop.decryptMp4Buffer(Buffer.from(encrypted.file), key)), '与桌面解密结果逐字节一致');
  assert.ok(!store.media.has(plan.token), '密文文件已删除');
  const ranges = fetchCalls.map(call => call.range);
  assert.ok(ranges.length > 0 && ranges.every(range => /^bytes=\d+-\d+$/.test(range)), 'JS 只经 Range 读取 box 头与 moov');

  for (const id of ['r1', 'r2', 'r3']) await api.releaseOnlinePlay({ requestId: id });
  for (const token of [first.token, second.token, third.token]) assert.ok(!store.media.has(token), '释放后删除缓存文件');
  const mismatch = await api.prepareOnlinePlay({ requestId: 'x', seriesId: SID, vid: vidOf(SID, 4), vidIndex: 5 });
  assert.equal(mismatch.success, false);
});

test('下载队列：默认 2 并发、完成后持久化、本机 Range 播放、容量统计与删除', { timeout: 60000 }, async () => {
  const series = { series_id: SID_DL, series_title: '下载剧', total: 3, episodes: [1, 2, 3].map(n => ({ vid: vidOf(SID_DL, n), vid_index: n, title: `第${n}集` })) };
  const upstream = createUpstream({ mediaDelay: 60 });
  const { api, store } = await loadBridge({ state: { series: [series], tasks: [], playback: {}, settings: {} }, mode: { value: 'plain' }, upstream });
  const completed = [];
  api.onDownloadCompleted(task => completed.push(task.hongguoInfo.vid_index));
  const queued = h.json(await api.hongguoDownloadBatch({ seriesId: SID_DL, episodes: series.episodes, quality: 'auto' }));
  assert.deepEqual(queued, { success: true, added: 3, count: 3 });
  assert.equal((await api.hongguoDownloadBatch({ seriesId: SID_DL, episodes: series.episodes })).added, 0, '进行中的分集不重复入队');
  await h.until(() => completed.length === 3);
  assert.equal(upstream.inflight.max, 2, '默认最多 2 集并发');
  assert.equal(store.persisted.size, 3, '完成的文件转入持久区');
  const episodes = h.json(await api.getSeriesEpisodes(SID_DL)).data;
  assert.equal(episodes.completedCount, 3);
  const ep = episodes.episodes[0];
  assert.match(ep.fileUrl, /^hongguo-local:\/\/f\/[0-9a-f-]{36}\.mp4$/);
  const local = h.json(await api.openLocalPlayback(ep.fileUrl));
  assert.match(local.url, MEDIA_URL);
  assert.equal((await api.openLocalPlayback('hongguo-local://f/ffffffff-ffff-ffff-ffff-ffffffffffff.mp4')).success, false);
  assert.equal((await api.releaseLocalPlayback(local.url)).success, true);
  const usage = h.json(await api.getStorageUsage());
  assert.equal(usage.totalFiles, 3);
  assert.equal(usage.totalBytes, upstream.plainMedia.length * 3);
  const progress = h.json(await api.getSeriesProgress());
  assert.deepEqual(progress.progress[SID_DL], { completed: 3, total: 3 });
  const removed = h.json(await api.cleanupWatchedEpisode(SID_DL, 1));
  assert.deepEqual(removed, { success: true, deleted: true, count: 1, freed: upstream.plainMedia.length });
  assert.equal(h.json(await api.getStorageUsage()).totalFiles, 2);
  assert.equal((await api.getQueueStatus()).maxConcurrent, 2);
  await api.saveSettings({ max_concurrent: 1 });
  assert.equal((await api.getQueueStatus()).maxConcurrent, 1);
  assert.equal((await api.hongguoDownloadBatch({ seriesId: SID_DL, episodes: [series.episodes[0]], export: ['srt'] })).success, false, '文字导出明确拒绝');
  assert.equal(h.json(await api.deleteAllDownloaded()).success, true);
  assert.equal(h.json(await api.getStorageUsage()).totalFiles, 0);
  assert.equal(store.media.size, 0);
});

test('暂停/恢复/停止：中途取消清理缓存，恢复后完成', { timeout: 60000 }, async () => {
  const series = { series_id: SID_DL, series_title: '下载剧', total: 1, episodes: [{ vid: vidOf(SID_DL, 1), vid_index: 1, title: '第1集' }] };
  const upstream = createUpstream({ mediaDelay: 300 });
  const { api, store } = await loadBridge({ state: { series: [series], tasks: [], playback: {}, settings: {} }, mode: { value: 'plain' }, upstream });
  await api.downloadSingleEpisode(SID_DL, 1, 'auto');
  await h.until(() => store.posts.some(post => post.op === 'request' && post.media));
  assert.equal((await api.pauseAll()).success, true);
  assert.equal(h.json(await api.getDownloadTasks())[0].status, 'stopped');
  assert.ok(store.posts.some(post => post.op === 'cancel'), '暂停时取消原生下载');
  await api.resumeAll();
  await h.until(async () => h.json(await api.getDownloadTasks())[0].status === 'completed');
  assert.equal(store.media.size, 1);
});

test('西饭 / 河马分派与来源开关；未接入来源明确拒绝', async () => {
  const { api, upstream } = await loadBridge();
  const hosts = () => upstream.log.map(line => line.split(' ')[1].split('/')[0]);
  await api.browseList({ source: 'xifan', category: '', page: 1 });
  assert.ok(hosts().includes('xifan-api-cn.youlishipin.com'));
  await api.searchSeries('测试', { source: 'hema' });
  assert.ok(hosts().includes('www.kuaikaw.cn'));
  const xifanResolve = await api.hongguoResolve('xifan:src_1:drama_1');
  assert.equal(xifanResolve.success, false);
  assert.ok(upstream.log.filter(line => line.includes('youlishipin')).length >= 2, 'xifan: 前缀进入西饭分集接口');
  assert.deepEqual(h.json(await api.getMediaSources()).sources.map(row => row.id), ['hongguo', 'xifan', 'hema']);
  const changes = [];
  api.onMediaSourcesChanged(() => changes.push(1));
  assert.equal((await api.setBuiltinSourceEnabled('xifan', false)).success, true);
  assert.equal(changes.length, 1);
  assert.deepEqual(h.json(await api.getMediaSources()).sources.map(row => row.id), ['hongguo', 'hema']);
  const before = upstream.log.length;
  assert.equal((await api.browseList({ source: 'xifan' })).success, false);
  assert.equal(upstream.log.length, before, '关闭的来源不发请求');
  for (const id of ['reelshort', 'dramabox', 'custom:abc']) assert.equal((await api.browseList({ source: id })).success, false, id);
  assert.equal((await api.setBuiltinSourceEnabled('reelshort', true)).success, false);
});

test('openhongguo 仅提供 ByteVC2，按源顺序回退 App H.264 并交付本机播放地址', async () => {
  const upstream = createUpstream();
  const address = 'https://v9-cdn.fqnovelvod.com/app/fallback.mp4';
  let appAvailable = true;
  const router = async req => {
    const url = new URL(req.url);
    if (appAvailable && url.pathname.includes('device_register')) {
      return { body: { device_id: '12345', install_id: '54321' } };
    }
    if (appAvailable && url.hostname === 'reading.snssdk.com' && url.pathname.includes('multi_video_model')) {
      return { body: { data: { 1004: { [vidOf(SID_DL, 1)]: { video_model: { video_list: {
        video_1: { main_url: address, codec_type: 'h264', vwidth: 720, vheight: 1280, encrypt: false },
      } } } } } } };
    }
    return upstream.router(req);
  };
  const { api, store, openhongguo, fetchCalls } = await loadBridge({ mode: { value: 'bytevc2' }, upstream: { ...upstream, router } });
  assert.equal((await api.hongguoResolve(SID_DL)).success, true);
  const play = (episode, id) => api.prepareOnlinePlay({ requestId: id, seriesId: SID_DL, vid: vidOf(SID_DL, episode), vidIndex: episode, quality: 'auto' });
  const result = await play(1, 'avc');
  assert.equal(result.success, true, result.error);
  assert.equal(result.source, 'app');
  assert.equal(result.codec, 'h264');
  assert.match(result.url, MEDIA_URL);
  assert.deepEqual(store.requests.filter(req => req.media).map(req => req.url), [address]);
  const { fetch } = h.createFetch(store);
  const range = await fetch(result.url, { headers: { Range: 'bytes=0-15' } });
  assert.equal(range.status, 206);
  assert.deepEqual(Buffer.from(await range.arrayBuffer()), upstream.plainMedia.subarray(0, 16));
  assert.equal(fetchCalls.length, 0, '明文 MP4 无需 CENC 探测');
  assert.equal(openhongguo.calls.filter(name => name === 'resolvePlayback').length, 1);
  appAvailable = false;
  const exhausted = await play(2, 'unsupported');
  assert.equal(exhausted.success, false);
  assert.equal(exhausted.code, 'UNSUPPORTED_CODEC');
  assert.deepEqual(h.json(exhausted.sources[0]), { source: 'openhongguo', code: 'UNSUPPORTED_CODEC', message: '本集仅返回 iPad 无法播放的候选，其中包含 ByteVC2' });
  await api.releaseOnlinePlay({ requestId: 'avc' });
});

test('ByteVC2 与 HLS 候选：自动切换 H.264/HEVC，无兼容片源时报 UNSUPPORTED_CODEC', async () => {
  const { exports } = await h.load('media.js');
  const pick = info => h.json(exports.playableCandidates(info)).map(row => row.codec);
  assert.deepEqual(pick({ url: 'https://a.example/1.mp4', codec: 'bytevc2', candidates: [{ url: 'https://a.example/2.mp4', codec: 'hevc' }, { url: 'https://a.example/3.m3u8', codec: 'h264', format: 'hls' }] }), ['hevc']);
  assert.deepEqual(pick({ url: 'https://a.example/1.mp4', codec: '', source: 'web' }), []);
  assert.deepEqual(pick({ url: 'https://a.example/2.m3u8?x=1', codec: 'h264', candidates: [{ url: 'https://a.example/3.mp4', codec: 'av1' }] }), []);
  assert.throws(() => exports.playableCandidates({ url: 'https://a.example/1.mp4', codec: 'bytevc2' }), error => error.code === 'UNSUPPORTED_CODEC' && /ByteVC2/.test(error.message));
});

test('CENC Range 拒绝 HTTP 200、错误 Content-Range 和 moov 短读，始终避免整集缓冲', async () => {
  const { exports, store } = await h.load('media.js');
  const { file, key } = h.syntheticCencMp4();
  const token = `${crypto.randomUUID()}.mp4`;
  store.media.set(token, file);
  const scenarios = [
    { options: { ignoreRange: true }, error: /HTTP 200/, noBodyRead: true },
    { options: { mutateRange: reply => { reply.headers.set('content-range', `bytes 1-16/${file.length}`); return reply; } }, error: /响应头不匹配/, noBodyRead: true },
    { options: { mutateRange: (reply, call) => {
      const [start, end] = call.range.slice(6).split('-').map(Number);
      if (end - start + 1 > 16) {
        const read = reply.arrayBuffer;
        reply.arrayBuffer = async () => (await read()).slice(0, -1);
      }
      return reply;
    } }, error: /字节数不符/ },
  ];
  for (const { options, error, noBodyRead } of scenarios) {
    const { fetch, calls } = h.createFetch(store, options);
    await assert.rejects(exports.decryptOnDisk(token, key, { fetchImpl: fetch }), failure => failure.code === 'LOCAL_MEDIA_READ_FAILED' && error.test(failure.message));
    assert.ok(calls.every(call => call.range && call.bytesRead < file.length));
    if (noBodyRead) assert.ok(calls[0].canceled && calls[0].bytesRead === 0);
  }
  assert.equal(store.decrypts.length, 0);
});

test('账号凭据经 Keychain seal 加密落在私有白名单；网页登录 Cookie 回调；外链仅放行 https', async () => {
  const { api, store, context } = await loadBridge();
  assert.equal((await api.openAccountWebLogin()).success, true);
  assert.ok(store.posts.some(post => post.op === 'openAccountLogin'));
  const updates = [];
  api.onAccountUpdated(value => updates.push(value));
  await context.__nativeAccountCookie('sessionid=abc');
  assert.equal(updates.length, 1);
  assert.equal(updates[0].success, false, '验证失败的登录态不落盘');
  assert.ok(![...store.privates.keys()].includes('account.session'));
  assert.equal((await api.openExternalUrl('http://example.com')).success, false);
  assert.equal((await api.openExternalUrl('javascript:alert(1)')).success, false);
  assert.equal((await api.openExternalUrl('https://github.com/jackotom/hongguo-drama')).success, true);
  assert.deepEqual(store.external, ['https://github.com/jackotom/hongguo-drama']);
});

test('账号会话存储：桌面原子写经 fs 白名单映射，内容为 Keychain seal 密文', async () => {
  const fs = require('node:fs');
  const entry = path.join(paths.build, 'test-entries', 'account-store.js');
  fs.mkdirSync(path.dirname(entry), { recursive: true });
  fs.writeFileSync(entry, "export { sessionSafeStorage } from '../../web/bridge.js';\nexport { secureSessionStore } from '../../../src/native/account-session.js';\n");
  const { exports, store } = await h.load(entry);
  const session = exports.secureSessionStore({ filePath: 'account.session', safeStorage: exports.sessionSafeStorage });
  session.save({ cookie: 'sessionid=very-secret-cookie', uid: '42' });
  const sealed = Buffer.from(store.privates.get('account.session'), 'base64');
  assert.ok(sealed.length > 28);
  assert.ok(!sealed.toString('latin1').includes('very-secret-cookie'), '落盘内容必须是密文');
  assert.ok(!store.privates.has('account.session.tmp'), '临时文件已 rename');
  assert.equal(h.json(session.load()).cookie, 'sessionid=very-secret-cookie');
  session.clear();
  assert.ok(!store.privates.has('account.session'));
});

test('Keychain 不可用时登录降级提示由事件发出、状态查询继续返回、退出后清除', async () => {
  const { api, store, context } = await loadBridge({ nativeOptions: { secure: false, router: req => {
    if (new URL(req.url).pathname === '/passport/account/info/v2/') return { body: { data: { user_id_str: '42', name: '测试用户' } } };
    return { status: 404 };
  } } });
  const updates = [];
  api.onAccountUpdated(value => updates.push(value));
  await context.__nativeAccountCookie('sessionid=mock-session');
  assert.equal(updates[0].signedIn, true);
  assert.match(updates[0].storageWarning, /只保留到应用退出/);
  assert.equal((await api.getAccountStatus()).storageWarning, updates[0].storageWarning);
  assert.equal(store.privates.has('account.session'), false);
  assert.equal((await api.logoutAccount()).success, true);
  assert.equal((await api.getAccountStatus()).storageWarning, undefined);
});

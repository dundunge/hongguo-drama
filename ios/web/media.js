// SPDX-License-Identifier: GPL-3.0-only
// iPad 播放 / 下载的媒体准备：
//   1. 取址：共用 source-order 回退链，各来源按 iPad 的 MP4 和编码要求筛选后才能入选。
//   2. 下载：Native.request({ media:true }) 由 Swift 流式落盘，只回传 token，不经 Base64。
//   3. 加密：经本机 HTTP Range 只读顶层 box 头与 moov → buildCencDecryptPlanFromMoov →
//      Native.decryptMediaFile 由 Swift 在磁盘上 AES-128-CTR 解密并替换 moov。
//   4. 播放：`${origin}/media/<token>?sid=<sid>`（HTTP 206 Range 流式，无 Blob）。
import { Buffer } from 'buffer/';
import hongguo from '../../src/native/hongguo.js';
import { buildCencDecryptPlanFromMoov, deriveKey, locateMoov, plannedSize, readTopLevelBoxes } from 'ios-decrypt';
import { Native, mediaUrl, protocol } from './native-bridge.js';
import { isPublicMediaUrl } from './node/web-media-guard.cjs';

const { LIMITS, MEDIA_TOKEN_PATTERN } = protocol;
const PLAYABLE = new Set(['h264', 'avc', 'avc1', 'hevc', 'h265', 'h265_hvc1', 'hvc1', 'hev1', 'bytevc1']);
const RECOVERABLE = new Set(['HTTP_403', 'HTTP_404', 'HTTP_410', 'MEDIA_REDIRECT_REJECTED', 'MEDIA_INCOMPLETE']);
const canceled = () => Object.assign(new Error('已取消'), { code: 'ERR_CANCELED' });
const throwIfCanceled = signal => { if (signal?.aborted) throw canceled(); };

export const isByteVc2 = codec => String(codec || '').toLowerCase() === 'bytevc2';

export function unsupportedCodecError() {
  return Object.assign(new Error('当前 iPad 版暂不支持 ByteVC2 编码；已尝试自动切换 H.264/HEVC 片源但未找到，请切换画质或稍后重试'), { code: 'UNSUPPORTED_CODEC' });
}

const noCompatibleSource = () => Object.assign(new Error('本集暂未提供兼容的 H.264/HEVC MP4 片源'), { code: 'NO_COMPATIBLE_SOURCE' });
const isHls = (url, format) => String(format || '').toLowerCase() === 'hls' || /\.m3u8$/i.test(String(url || '').split(/[?#]/, 1)[0]);
const isPlayableCodec = codec => PLAYABLE.has(String(codec || '').toLowerCase());

/** 播放候选：主地址 + 片源自带备选（不改写签名地址与密钥），去重并按可播放性排序。 */
export function playableCandidates(info) {
  const seen = new Set(), playable = [];
  const rows = [info, ...(info?.variants || []), ...(info?.candidates || [])].filter(row => row?.url);
  for (const candidate of rows) {
    if (!isPlayableCodec(candidate.codec) || isHls(candidate.url, candidate.format)) continue;
    const identity = JSON.stringify([candidate.url, candidate.contentKey, candidate.spadeA, candidate.userAgent, candidate.referer]);
    if (seen.has(identity)) continue;
    seen.add(identity);
    playable.push(candidate);
  }
  if (!playable.length && rows.some(row => isByteVc2(row.codec))) throw unsupportedCodecError();
  return playable;
}

const ipadPlayback = Object.freeze({
  cacheKey: 'ipad-mp4',
  select(info) {
    const candidates = playableCandidates(info);
    if (!candidates.length) throw noCompatibleSource();
    return { ...candidates[0], candidates };
  },
  filterStreams(streams) {
    // Apply container/codec rules before openhongguo ranks streams by quality.
    const compatible = streams.filter(stream => isPlayableCodec(stream.codec) && !stream.hls)
      .map(stream => ({ ...stream, url: isHls(stream.url) ? '' : stream.url,
        backup_url: isHls(stream.backup_url) ? '' : stream.backup_url }))
      .filter(stream => stream.url || stream.backup_url);
    if (compatible.length) return compatible;
    if (streams.some(stream => isByteVc2(stream.codec))) throw unsupportedCodecError();
    throw noCompatibleSource();
  },
  isPlayableCodec,
});

export async function resolvePlayInfo(vid, seriesId, { quality = 'auto', allowLowerQuality = false, contentType, signal } = {}) {
  throwIfCanceled(signal);
  const info = await hongguo.fetchPlayUrlSingle(String(vid), seriesId == null ? '' : String(seriesId), {
    quality, signal, playbackFilter: ipadPlayback, allowLowerQuality: allowLowerQuality === true,
    ...(contentType ? { content_type: String(contentType) } : {}),
  });
  throwIfCanceled(signal);
  if (!info?.url) {
    if (info?.code === 'UNSUPPORTED_CODEC' || info?.sources?.some(source => source.code === 'UNSUPPORTED_CODEC')) {
      throw Object.assign(unsupportedCodecError(), { sources: info.sources });
    }
    throw Object.assign(new Error(info?.error || '未获取到有效播放地址'), {
      code: info?.code === 'ERR_CANCELED' ? 'ERR_CANCELED' : info?.code || (info?.locked ? 'EPISODE_LOCKED' : 'NO_PLAYABLE_SOURCE'),
      ...(info?.sources ? { sources: info.sources } : {}), ...(info?.locked ? { locked: true } : {}),
    });
  }
  // Directly dispatched third-party sources also use the same compatibility rules.
  return ipadPlayback.select(info);
}

function contentKeyOf(candidate) {
  if (candidate.contentKey) {
    if (!/^[a-f0-9]{32}$/i.test(candidate.contentKey)) throw new Error('片源解密密钥格式无效');
    return Buffer.from(candidate.contentKey, 'hex');
  }
  if (candidate.spadeA) {
    const key = deriveKey(candidate.spadeA);
    if (!key || key.length !== 16) throw new Error('密钥派生失败');
    return key;
  }
  return null;
}

function safeDelete(token) {
  if (!MEDIA_TOKEN_PATTERN.test(token || '')) return;
  try { Native.deleteMedia(token); } catch { console.info('HG:media:cleanup_failed'); }
}

/** 与桌面 requestMedia 一致：App 片源先不带 Referer，403 时切换一次 Referer 再试。 */
async function downloadToDisk(candidate, signal, onProgress) {
  const headers = { 'User-Agent': candidate.userAgent || 'Mozilla/5.0' };
  if (candidate.referer) headers.Referer = candidate.referer;
  for (let attempt = 0; ; attempt++) {
    try { return await followMedia(candidate.url, headers, signal, onProgress); }
    catch (error) {
      if (signal?.aborted || error.code !== 'HTTP_403' || attempt || !['app', 'api'].includes(candidate.source)) throw error;
      if (headers.Referer) delete headers.Referer;
      else headers.Referer = 'https://novelquickapp.com/';
    }
  }
}

async function followMedia(start, headers, signal, onProgress) {
  let url = start;
  for (let hops = 0; hops <= 4; hops++) {
    let target;
    try { target = new URL(url); } catch { throw Object.assign(new Error('片源地址无效'), { code: 'MEDIA_REDIRECT_REJECTED' }); }
    if (target.protocol !== 'https:' || !isPublicMediaUrl(target.href)) throw Object.assign(new Error('片源地址不受支持'), { code: 'MEDIA_REDIRECT_REJECTED' });
    const started = Date.now();
    const reply = await Native.request({ url: target.href, method: 'GET', headers, timeout: 30000, media: true, maxBytes: LIMITS.mediaBytes }, {
      signal, onProgress: value => onProgress?.({ ...value, bytesPerSecond: value.received * 1000 / Math.max(1, Date.now() - started) }),
    });
    const status = Number(reply.status) || 0;
    const location = reply.headers?.location || reply.headers?.Location;
    if ([301, 302, 303, 307, 308].includes(status) && location) { url = new URL(location, target).href; continue; }
    if (status < 200 || status >= 300) throw Object.assign(new Error(`片源请求失败（HTTP ${status}）`), { code: `HTTP_${status}` });
    if (!MEDIA_TOKEN_PATTERN.test(reply.token || '')) throw new Error('视频落盘失败');
    const bytes = Native.mediaSize(reply.token);
    if (!bytes || bytes > LIMITS.mediaBytes || (Number(reply.bytes) && Number(reply.bytes) !== bytes)) {
      safeDelete(reply.token);
      throw Object.assign(new Error('视频下载不完整，请重试'), { code: 'MEDIA_INCOMPLETE' });
    }
    return { token: reply.token, bytes };
  }
  throw Object.assign(new Error('片源跳转次数过多'), { code: 'MEDIA_REDIRECT_REJECTED' });
}

/** 本机服务的每段 206 都必须与请求范围和当前磁盘文件大小完全一致。 */
function rangeReader(token, total, signal, fetchImpl = globalThis.fetch) {
  const url = mediaUrl(token);
  const invalidRange = detail => Object.assign(new Error(`本机视频分段读取失败（${detail}）`), { code: 'LOCAL_MEDIA_READ_FAILED' });
  return async (start, end) => {
    const response = await fetchImpl(url, { headers: { Range: `bytes=${start}-${end - 1}` }, cache: 'no-store', signal });
    const length = end - start;
    if (response.status !== 206 || response.headers.get('content-range') !== `bytes ${start}-${end - 1}/${total}`
        || response.headers.get('content-length') !== String(length)) {
      await response.body?.cancel().catch(() => {});
      throw invalidRange(response.status === 206 ? '分段响应头不匹配' : `HTTP ${response.status}`);
    }
    let bytes;
    try { bytes = Buffer.from(await response.arrayBuffer()); }
    catch { throwIfCanceled(signal); throw invalidRange('分段响应中断'); }
    if (bytes.length !== length) throw invalidRange('分段响应字节数不符');
    return bytes;
  };
}

/** 加密片：只读 box 头与 moov 生成计划，交给 Swift 落盘解密；返回明文 token。 */
export async function decryptOnDisk(token, key, { signal, fetchImpl } = {}) {
  const total = Native.mediaSize(token);
  const read = rangeReader(token, total, signal, fetchImpl);
  const { boxes, end } = await readTopLevelBoxes(read, total);
  const moov = locateMoov(boxes);
  throwIfCanceled(signal);
  const moovBytes = await read(moov.off, moov.off + moov.size);
  const plan = buildCencDecryptPlanFromMoov({ moov: moovBytes, moovOff: moov.off, moovSize: moov.size, end, total }, key);
  throwIfCanceled(signal);
  const result = await Native.decryptMediaFile({
    token, key: key.toString('base64'), jobs: plan.jobs, newMoov: plan.newMoov.toString('base64'),
    moovOff: plan.moovOff, moovSize: plan.moovSize, end: plan.end,
  }, { signal });
  if (!MEDIA_TOKEN_PATTERN.test(result?.token || '') || result.token === token) throw new Error('视频解密结果无效');
  const bytes = Native.mediaSize(result.token);
  if (bytes !== plannedSize(plan)) { safeDelete(result.token); throw new Error('视频解密结果不完整'); }
  return { token: result.token, bytes };
}

/**
 * 准备一集：返回 { token, bytes, codec, quality, url, source }。url 为本机 Range 播放地址。
 * 失败时清理本次产生的全部临时文件；调用方负责在释放时 deleteMedia(token)。
 */
export async function prepareMedia({ vid, seriesId, quality = 'auto', allowLowerQuality = false, contentType, signal, onProgress, fetchImpl } = {}) {
  onProgress?.('preparing');
  const info = await resolvePlayInfo(vid, seriesId, { quality, allowLowerQuality, contentType, signal });
  let failure;
  for (const candidate of info.candidates.slice(0, 6)) {
    let encrypted, plain;
    try {
      const key = contentKeyOf(candidate);
      onProgress?.('downloading', { received: 0, total: 0 });
      encrypted = await downloadToDisk(candidate, signal, stats => onProgress?.('downloading', stats));
      throwIfCanceled(signal);
      plain = encrypted;
      if (key) {
        onProgress?.('decrypting', { received: encrypted.bytes, total: encrypted.bytes });
        plain = await decryptOnDisk(encrypted.token, key, { signal, fetchImpl });
        safeDelete(encrypted.token);
      }
      throwIfCanceled(signal);
      const codec = String(candidate.codec).toLowerCase();
      return { token: plain.token, bytes: plain.bytes, codec, quality: candidate.quality || info.quality || quality,
        url: mediaUrl(plain.token), source: candidate.source || info.source || '' };
    } catch (error) {
      if (plain && plain !== encrypted) safeDelete(plain.token);
      if (encrypted) safeDelete(encrypted.token);
      failure = signal?.aborted ? canceled() : error;
      if (signal?.aborted || !RECOVERABLE.has(error.code)) throw failure;
    }
  }
  throw failure;
}

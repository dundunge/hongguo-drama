// SPDX-License-Identifier: GPL-3.0-only
// 从桌面 src/native/hongguo.js 抽取已审计的 MP4 box 解析、deriveKey 与 rebuildMoov，生成 iPad 用的
// ios/build/ios-decrypt.js。生成物只产出「解密计划」：不改动输入、不把整片编成 Base64，
// 真正的 AES-128-CTR 由 Swift 在磁盘上完成（规则见 native-protocol.js 的 decryptMediaFile）。
'use strict';

function between(source, startMarker, endMarker, label) {
  const start = source.indexOf(startMarker);
  const end = start < 0 ? -1 : source.indexOf(endMarker, start + startMarker.length);
  if (start < 0 || end < 0) throw new Error(`桌面解密代码锚点已变化（${label}），请复核 iPad 移植`);
  return source.slice(start, end);
}

function patch(text, anchor, replacement, label) {
  if (text.split(anchor).length !== 2) throw new Error(`桌面解密代码锚点已变化（${label}），请复核 iPad 移植`);
  return text.replace(anchor, replacement);
}

// 桌面逐样本解密循环的语义必须与「计划」一致：越界样本跳过、只解密有 IV 的样本、取 IV 前 8 字节。
const DESKTOP_SAMPLE_LOOP = [
  '  for (const ti of trackInfo) {',
  '    for (let i = 0; i < ti.offs.length; i++) {',
  '      const off = ti.offs[i];',
  '      const sz = ti.sizes[i];',
  '      if (off + sz > total) continue;',
  '      if (i < ti.ivs.length) {',
  '        const nonce = ti.ivs[i].subarray(0, 8);',
];

function extract(desktop) {
  const avBase64Decode = between(desktop, 'function avBase64Decode(s) {', '/**\n * spade_a -> 16 字节 AES Key', 'avBase64Decode');
  const deriveKey = between(desktop, 'function deriveKey(spadeA) {', '/**\n * AES-128-ECB 加密', 'deriveKey');
  const parseBoxes = between(desktop, 'function parseBoxes(data, start, end) {', '/**\n * 重建 moov box', 'parseBoxes');
  const rebuildMoov = between(desktop, 'function rebuildMoov(data, moovOff, moovSize, top) {', '/**\n * 解密 CENC-AES-CTR', 'rebuildMoov');
  if (!rebuildMoov.includes('if (v >= moovOff + moovSize) {') || !rebuildMoov.includes("['senc', 'saio', 'saiz', 'sgpd', 'sbgp']")) {
    throw new Error('桌面 rebuildMoov 偏移修正逻辑已变化，请复核 iPad 移植');
  }
  const decrypt = between(desktop, 'function decryptMp4Buffer(data, key) {', '/**\n * 解密 MP4 文件并保存', 'decryptMp4Buffer');
  const loopAt = decrypt.indexOf(DESKTOP_SAMPLE_LOOP.join('\n'));
  if (loopAt < 0) throw new Error('桌面 CENC 采样循环语义已变化，请复核 iPad 解密计划');
  if (!decrypt.includes('const newMoov = rebuildMoov(data, moov.off, moov.size, top);') || !decrypt.includes("if (typ === 'moov') {\n      out.push(newMoov);")) {
    throw new Error('桌面 moov 替换输出逻辑已变化，请复核 iPad 解密计划');
  }
  let tracks = between(decrypt, '  function getBox(boxes, typ) {', DESKTOP_SAMPLE_LOOP[0], 'trackInfo');
  // 仅收紧异常输入（合法文件结果不变），避免恶意 moov 触发巨量循环或错位读取。
  tracks = patch(tracks, '    const n = data.readUInt32BE(stsz.off + 16);', `    const n = data.readUInt32BE(stsz.off + 16);
    if (n > MAX_SAMPLES || (ss === 0 && stsz.size < 20 + n * 4)) throw new Error('视频采样表无效');`, 'stsz');
  tracks = patch(tracks, '    const nc = data.readUInt32BE(stco.off + 12);', `    const nc = data.readUInt32BE(stco.off + 12);
    if (nc > MAX_SAMPLES || stco.size < 16 + nc * 4) throw new Error('视频块表无效');`, 'stco');
  tracks = patch(tracks, '    const ns = data.readUInt32BE(stsc.off + 12);', `    const ns = data.readUInt32BE(stsc.off + 12);
    if (ns > MAX_SAMPLES || stsc.size < 16 + ns * 12) throw new Error('视频块映射无效');`, 'stsc');
  tracks = patch(tracks, '      const sc = data.readUInt32BE(senc.off + 12);', `      const sc = data.readUInt32BE(senc.off + 12);
      if (sc > MAX_SAMPLES || senc.size < 16 + sc * 8 || (data.readUInt32BE(senc.off + 8) & 0x2)) throw new Error('视频加密格式不受支持');`, 'senc');
  return { avBase64Decode, deriveKey, parseBoxes, rebuildMoov, tracks };
}

// 计划运行时（随生成物一起打包；只依赖全局 Buffer）。
const PLAN_RUNTIME = String.raw`
/** 顶层 box 遍历：与桌面 decryptMp4Buffer 末尾输出循环同一停止规则，end 为最后一个合法 box 的结尾。 */
function topLevelBoxes(data, total = data.length) {
  const boxes = [];
  let off = 0;
  while (off + 8 <= total && boxes.length <= MAX_TOP_LEVEL) {
    let size = data.readUInt32BE(off);
    const typ = data.subarray(off + 4, off + 8).toString('latin1');
    let hdr = 8;
    if (size === 1) {
      if (off + 16 > total) break;
      size = Number(data.readBigUInt64BE(off + 8));
      hdr = 16;
    } else if (size === 0) size = total - off;
    if (!Number.isSafeInteger(size) || size < hdr || off + size > total) break;
    boxes.push({ typ, off, size, hdr });
    off += size;
  }
  return { boxes, end: off };
}

/** 同上，但通过 readRange(start, end) 只读取 box 头（本机 HTTP Range），不读入整片。 */
async function readTopLevelBoxes(readRange, total) {
  if (!Number.isSafeInteger(total) || total < 8) throw new Error('视频文件无效');
  const boxes = [];
  let off = 0;
  while (off + 8 <= total && boxes.length <= MAX_TOP_LEVEL) {
    const head = Buffer.from(await readRange(off, Math.min(total, off + 16)));
    if (head.length < 8) throw new Error('视频文件读取不完整');
    let size = head.readUInt32BE(0);
    const typ = head.subarray(4, 8).toString('latin1');
    let hdr = 8;
    if (size === 1) {
      if (off + 16 > total || head.length < 16) break;
      size = Number(head.readBigUInt64BE(8));
      hdr = 16;
    } else if (size === 0) size = total - off;
    if (!Number.isSafeInteger(size) || size < hdr || off + size > total) break;
    boxes.push({ typ, off, size, hdr });
    off += size;
  }
  return { boxes, end: off };
}

function locateMoov(boxes) {
  const moovs = boxes.filter(box => box.typ === 'moov');
  if (!moovs.length) throw new Error('no moov box found in MP4');
  if (moovs.length > 1) throw new Error('视频含多个 moov，iPad 版暂不支持');
  if (boxes.length > MAX_TOP_LEVEL) throw new Error('视频顶层结构过多');
  if (moovs[0].size > MAX_MOOV) throw new Error('视频索引过大');
  return moovs[0];
}

/**
 * 只凭 moov 原始字节生成解密计划。moov 必须是调用方独占的拷贝（rebuildMoov 会就地修正 stco）。
 * 返回 { jobs, newMoov, moovOff, moovSize, end }；jobs 为 [off, size, iv8Base64]，按 off 升序且互不重叠。
 */
function buildCencDecryptPlanFromMoov({ moov, moovOff, moovSize, end, total }, key) {
  if (!Buffer.isBuffer(moov) || moov.length !== moovSize || moovSize < 8) throw new Error('视频索引读取不完整');
  if (!Number.isSafeInteger(moovOff) || !Number.isSafeInteger(end) || !Number.isSafeInteger(total)
    || moovOff < 0 || moovOff + moovSize > end || end > total) throw new Error('视频容器长度无效');
  if (!Buffer.isBuffer(key) || key.length !== 16) throw new Error('视频解密密钥无效');
  const top = parseBoxes(moov, 0, moov.length);
  if (top.length !== 1 || top[0].typ !== 'moov' || top[0].size !== moovSize) throw new Error('视频索引结构无效');
  const trackInfo = collectCencTracks(moov, top);
  const jobs = [];
  for (const ti of trackInfo) {
    for (let i = 0; i < ti.offs.length; i++) {
      const off = ti.offs[i];
      const sz = ti.sizes[i];
      if (off + sz > total) continue;
      if (i < ti.ivs.length) {
        if (!Number.isSafeInteger(off) || !Number.isSafeInteger(sz) || off < 0 || off + sz > end) throw new Error('视频采样越界');
        if (sz > 0) jobs.push([off, sz, Buffer.from(ti.ivs[i].subarray(0, 8)).toString('base64')]);
      }
    }
  }
  if (jobs.length > MAX_JOBS) throw new Error('视频采样过多');
  jobs.sort((left, right) => left[0] - right[0]);
  for (let i = 0; i < jobs.length; i++) {
    const [off, size] = jobs[i];
    if (off < moovOff + moovSize && off + size > moovOff) throw new Error('视频采样与索引重叠');
    if (i && jobs[i - 1][0] + jobs[i - 1][1] > off) throw new Error('视频采样相互重叠');
  }
  const newMoov = rebuildMoov(moov, moovOff, moovSize, top);
  return { jobs, newMoov, moovOff, moovSize, end };
}

/** 整片内存版：不修改 buffer，只拷贝 moov。供测试与 Range 不可用时兜底。 */
function buildCencDecryptPlan(buffer, key) {
  const { boxes, end } = topLevelBoxes(buffer);
  const moov = locateMoov(boxes);
  return buildCencDecryptPlanFromMoov({
    moov: Buffer.from(buffer.subarray(moov.off, moov.off + moov.size)), moovOff: moov.off, moovSize: moov.size, end, total: buffer.length,
  }, key);
}

/** 按计划拼出的明文总长度（Swift 输出必须与之相等）。 */
function plannedSize(plan) {
  return plan.end - plan.moovSize + plan.newMoov.length;
}
`;

function generateDecryptModule(desktop) {
  const parts = extract(desktop);
  return `// AUTO-GENERATED by ios/web/decrypt-plan.cjs from src/native/hongguo.js — 请勿手改。
// SPDX-License-Identifier: GPL-3.0-only
'use strict';
const MAX_SAMPLES = 1000000;
const MAX_JOBS = 500000;
const MAX_TOP_LEVEL = 64;
const MAX_MOOV = 32 * 1024 * 1024;

${parts.avBase64Decode}
${parts.deriveKey}
${parts.parseBoxes}
${parts.rebuildMoov}
function collectCencTracks(data, top) {
${parts.tracks}
  return trackInfo;
}
${PLAN_RUNTIME}
module.exports = {
  deriveKey, parseBoxes, rebuildMoov, collectCencTracks, topLevelBoxes, readTopLevelBoxes, locateMoov,
  buildCencDecryptPlan, buildCencDecryptPlanFromMoov, plannedSize,
};
`;
}

module.exports = { generateDecryptModule, extract };

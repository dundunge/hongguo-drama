// SPDX-License-Identifier: GPL-3.0-only
// Swift Core 实跑单测夹具：node ios/tests/swift-core-fixtures.cjs <outDir>
//   protocol.json          native-protocol.js 全部常量（Swift 侧逐项比对 ProtocolConstants / BridgeDispatcher）
//   vectors.json           Node crypto / zlib 生成的 MD5/SHA/AES-128-CBC/ECB/CTR/gzip 交叉向量
//   cenc-<layout>.*        合成 CENC MP4（moov-first / mdat-first）+ iOS 解密计划 + 桌面 decryptMp4Buffer 期望明文
//   big.*                  多窗口（跨 256KB）解密计划 + 参考实现期望输出，用于流式与取消测试
'use strict';
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');

const out = path.resolve(process.argv[2] || '');
if (!process.argv[2]) throw new Error('usage: node swift-core-fixtures.cjs <outDir>');
fs.mkdirSync(out, { recursive: true });

const ios = path.resolve(__dirname, '..');
const repo = path.resolve(ios, '..');
const protocol = require(path.join(ios, 'web/native-protocol.js'));
const h = require('./harness.cjs');
const desktop = require(path.join(repo, 'src/native/hongguo.js'));
const planner = require(path.join(ios, 'build/ios-decrypt.js'));
const b64 = value => Buffer.from(value).toString('base64');

// ---------- 协议常量 ----------
fs.writeFileSync(path.join(out, 'protocol.json'), JSON.stringify({
  PROTOCOL_VERSION: protocol.PROTOCOL_VERSION, CONFIG_GLOBAL: protocol.CONFIG_GLOBAL, MESSAGE_HANDLER: protocol.MESSAGE_HANDLER,
  CALLBACKS: protocol.CALLBACKS, SYNC_OPS: Object.keys(protocol.SYNC_OPS), ASYNC_OPS: Object.keys(protocol.ASYNC_OPS),
  PRIVATE_FILES: protocol.PRIVATE_FILES, DIGEST_ALGORITHMS: protocol.DIGEST_ALGORITHMS, CIPHER_ALGORITHMS: protocol.CIPHER_ALGORITHMS,
  MEDIA_TOKEN_PATTERN: protocol.MEDIA_TOKEN_PATTERN.source, SID_PATTERN: protocol.SID_PATTERN.source, DOC_ID_PATTERN: protocol.DOC_ID_PATTERN.source,
  ORIGIN_PATTERN: protocol.ORIGIN_PATTERN.source, LIMITS: protocol.LIMITS, API_HOST_SUFFIXES: protocol.API_HOST_SUFFIXES,
  ERROR_CODES: protocol.ERROR_CODES, ROUTES: { wasm: protocol.ROUTES.wasm, media: protocol.ROUTES.media('TOKEN'), staticAssets: protocol.ROUTES.staticAssets },
}, null, 2));

// ---------- 密码学 / 压缩交叉向量 ----------
const seeded = (label, size) => {
  const chunks = [];
  for (let i = 0; chunks.length * 64 < size; i++) chunks.push(crypto.createHash('sha512').update(`${label}:${i}`).digest());
  return Buffer.concat(chunks).subarray(0, size);
};
const lengths = [0, 1, 15, 16, 17, 31, 32, 33, 100, 1000, 4096 + 7];
const digests = [];
for (const algorithm of protocol.DIGEST_ALGORITHMS) {
  for (const size of [0, 1, 55, 56, 64, 127, 128, 1000]) {
    const input = seeded(`digest-${algorithm}-${size}`, size);
    digests.push({ algorithm, input: b64(input), output: crypto.createHash(algorithm).update(input).digest('base64') });
  }
}
const ciphers = [];
const ivs = {
  normal: seeded('iv', 16),
  carry64: Buffer.from('0123456789abcdefffffffffffffffff', 'hex'), // 低 64 位进位到高 64 位
  wrap128: Buffer.from('fffffffffffffffffffffffffffffffe', 'hex'), // 128 位整体回绕
};
for (const algorithm of protocol.CIPHER_ALGORITHMS) {
  for (const padding of [true, false]) {
    if (algorithm === 'aes-128-ctr' && !padding) continue;
    for (const size of lengths) {
      if (algorithm !== 'aes-128-ctr' && !padding && size % 16) continue;
      for (const [ivName, iv] of Object.entries(algorithm === 'aes-128-ctr' ? ivs : algorithm === 'aes-128-cbc' ? { normal: ivs.normal } : { none: null })) {
        const key = seeded(`key-${algorithm}-${size}-${ivName}`, 16), input = seeded(`plain-${algorithm}-${size}-${ivName}`, size);
        const cipher = crypto.createCipheriv(algorithm, key, iv);
        if (algorithm !== 'aes-128-ctr') cipher.setAutoPadding(padding);
        const output = Buffer.concat([cipher.update(input), cipher.final()]);
        ciphers.push({ algorithm, padding, key: b64(key), iv: iv ? b64(iv) : '', input: b64(input), output: b64(output), label: `${algorithm}/${padding}/${size}/${ivName}` });
      }
    }
  }
}
const text = Buffer.from('红果短剧 iPad 原生桥 gzip 交叉向量 '.repeat(200), 'utf8');
const bomb = zlib.gzipSync(Buffer.alloc(protocol.LIMITS.gzipBytes + 1024 * 1024));
const corrupt = Buffer.from(zlib.gzipSync(text));
corrupt[corrupt.length - 6] ^= 0xff; // CRC32 被篡改
const gzip = {
  plain: b64(text), gzipped: b64(zlib.gzipSync(text, { level: 9 })),
  multiMember: b64(Buffer.concat([zlib.gzipSync(Buffer.from('first-')), zlib.gzipSync(Buffer.from('second'))])),
  bomb: b64(bomb), corrupt: b64(corrupt), truncated: b64(zlib.gzipSync(text).subarray(0, 40)),
};
fs.writeFileSync(path.join(out, 'vectors.json'), JSON.stringify({ digests, ciphers, gzip }));

// ---------- 合成 CENC：桌面 decryptMp4Buffer 为期望值 ----------
const writePlan = (name, file, plan, key, expected) => {
  fs.writeFileSync(path.join(out, `${name}.src.mp4`), file);
  fs.writeFileSync(path.join(out, `${name}.expected.mp4`), expected);
  fs.writeFileSync(path.join(out, `${name}.plan.json`), JSON.stringify({
    key: b64(key), jobs: plan.jobs, newMoov: b64(plan.newMoov), moovOff: plan.moovOff, moovSize: plan.moovSize, end: plan.end,
  }));
};
for (const layout of ['moov-first', 'mdat-first']) {
  const sample = h.syntheticCencMp4({ layout, seed: 20 + layout.length });
  const expected = desktop.decryptMp4Buffer(Buffer.from(sample.file), sample.key);
  const plan = planner.buildCencDecryptPlan(Buffer.from(sample.file), sample.key);
  if (!h.applyPlan(sample.file, plan, sample.key).equals(expected)) throw new Error(`${layout}: 计划参考实现与桌面不一致`);
  writePlan(`cenc-${layout}`, sample.file, plan, sample.key, expected);
}

// ---------- 多窗口大文件：样本跨 256KB 边界，moov 位于中部 ----------
{
  const key = seeded('big-key', 16), size = 3 * 1024 * 1024 + 12345;
  const file = Buffer.from(seeded('big-file', size));
  Buffer.from([0, 0, 0, 16, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6f, 0x6d, 0, 0, 2, 0]).copy(file, 0); // ftyp 头
  const moovOff = 1200 * 1024, moovSize = 4096, end = size - 777;
  const jobs = [];
  let cursor = 64;
  for (let i = 0; cursor < end; i++) {
    const length = [1, 15, 300000, 4096, 262144, 262145, 70000, 0, 99999][i % 9];
    let off = cursor + (i % 3) * 11;
    if (off < moovOff + moovSize && off + length > moovOff) off = moovOff + moovSize + 5;
    if (off + length > end) break;
    jobs.push([off, length, b64(seeded(`big-iv-${i}`, 8))]);
    cursor = off + length;
  }
  const plan = { jobs, newMoov: seeded('big-moov', 2048), moovOff, moovSize, end };
  const expected = h.applyPlan(file, plan, key);
  writePlan('big', file, plan, key, expected);
}
console.log(`swift-core fixtures → ${out}`);

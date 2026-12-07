// node:crypto 子集：随机数、摘要与 AES 全部经 iOS 原生同步原语（CryptoKit / CommonCrypto）。
import { Buffer } from 'buffer/';
import { Native } from '../native-bridge.js';

export function randomBytes(length) {
  if (!Number.isSafeInteger(length) || length < 0) throw new RangeError('randomBytes 长度无效');
  const parts = [];
  for (let left = length; left > 0; left -= 1024) parts.push(Buffer.from(Native.random(Math.min(1024, left)), 'base64'));
  return Buffer.concat(parts, length);
}

export function randomUUID() {
  const bytes = randomBytes(16);
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

export function createHash(algorithm) {
  const name = String(algorithm).toLowerCase(), chunks = [];
  return {
    update(data, encoding) { chunks.push(typeof data === 'string' ? Buffer.from(data, encoding || 'utf8') : Buffer.from(data)); return this; },
    digest(encoding) {
      const result = Buffer.from(Native.digest(name, Buffer.concat(chunks).toString('base64')), 'base64');
      return encoding ? result.toString(encoding) : result;
    },
  };
}

function cipher(decrypt, algorithm, key, iv) {
  const chunks = [];
  let padding = true, finished = false;
  return {
    setAutoPadding(value = true) { padding = value !== false; return this; },
    update(data, encoding) {
      if (finished) throw new Error('加解密流已结束');
      chunks.push(typeof data === 'string' ? Buffer.from(data, encoding || 'utf8') : Buffer.from(data));
      return Buffer.alloc(0);
    },
    final() {
      if (finished) throw new Error('加解密流已结束');
      finished = true;
      return Buffer.from(Native.crypt({ decrypt, algorithm: String(algorithm).toLowerCase(), key: Buffer.from(key).toString('base64'),
        iv: iv ? Buffer.from(iv).toString('base64') : '', padding, data: Buffer.concat(chunks).toString('base64') }), 'base64');
    },
  };
}

export const createCipheriv = (algorithm, key, iv) => cipher(false, algorithm, key, iv);
export const createDecipheriv = (algorithm, key, iv) => cipher(true, algorithm, key, iv);
export const webcrypto = globalThis.crypto;
export default { randomBytes, randomUUID, createHash, createCipheriv, createDecipheriv, webcrypto };

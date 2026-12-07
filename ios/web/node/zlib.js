// node:zlib 子集：gzip 由 iOS 原生完成，输入与输出都限制在 2MB。
import { Buffer } from 'buffer/';
import { Native, protocol } from '../native-bridge.js';

const LIMIT = protocol.LIMITS.gzipBytes;

export function gzipSync(data) {
  const input = Buffer.from(data);
  if (input.length > LIMIT) throw new RangeError('gzip input exceeds limit');
  return Buffer.from(Native.gzip(input.toString('base64')), 'base64');
}

export function gunzipSync(data, { maxOutputLength = LIMIT } = {}) {
  if (!Number.isSafeInteger(maxOutputLength) || maxOutputLength < 1 || maxOutputLength > LIMIT) throw new RangeError('Invalid gzip output limit');
  const input = Buffer.from(data);
  if (input.length > LIMIT) throw new RangeError('Compressed gzip data exceeds limit');
  const output = Buffer.from(Native.gunzip(input.toString('base64'), maxOutputLength), 'base64');
  if (output.length > maxOutputLength) throw new RangeError('Gzip output exceeds limit');
  return output;
}

export default { gzipSync, gunzipSync };

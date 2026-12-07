// esbuild inject：为桌面 CommonJS 模块提供 Buffer / process 绑定（不写入 window 全局）。
import { Buffer } from 'buffer/';

const toString = Buffer.prototype.toString;
Buffer.prototype.toString = function toStringWithBase64Url(encoding, ...args) {
  return encoding === 'base64url'
    ? toString.call(this, 'base64', ...args).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
    : toString.call(this, encoding, ...args);
};
const from = Buffer.from;
Buffer.from = function fromWithBase64Url(value, encoding, ...args) {
  if (typeof value === 'string' && encoding === 'base64url') {
    const text = value.replace(/-/g, '+').replace(/_/g, '/');
    return from.call(this, text + '='.repeat((4 - text.length % 4) % 4), 'base64');
  }
  return from.call(this, value, encoding, ...args);
};

const process = {
  pid: 1, platform: 'ios', env: {}, versions: {}, argv: [],
  cwd: () => '/', nextTick: (fn, ...args) => queueMicrotask(() => fn(...args)),
};

export { Buffer, process };

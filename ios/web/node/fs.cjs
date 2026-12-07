// node:fs 同步子集：只允许原生私有资料白名单（account.session / danmaku.identity 等）。
// 桌面账号存储的「临时文件 + rename」原子写被映射为白名单内的 .tmp 名称，再由原生原子写落盘。
const { Buffer } = require('buffer/');
const { Native, protocol } = require('../native-bridge.js');

const allowed = new Set(protocol.PRIVATE_FILES);
const descriptors = new Map();
let nextDescriptor = 100;

function fsError(message, code) { return Object.assign(new Error(message), { code }); }
function privateName(value) {
  const text = String(value || '');
  const base = text.split('/').pop();
  // account.session.<pid>.<random>.tmp → account.session.tmp
  const temporary = base.match(/^(account\.session|openhongguo\.anonymous\.json)\.[^/]*\.tmp$/)?.[1];
  const name = temporary ? `${temporary}.tmp` : base;
  if (!allowed.has(name) || (text.includes('/') && !text.startsWith('/ios-private/'))) throw fsError('iPad 私有资料路径无效', 'EACCES');
  return name;
}
function read(name) {
  const value = Native.readPrivate(name);
  if (value == null) throw fsError('资料不存在', 'ENOENT');
  return Buffer.from(value, 'base64');
}
function encode(value, options) {
  const encoding = typeof options === 'string' ? options : options?.encoding;
  return typeof value === 'string' ? Buffer.from(value, encoding || 'utf8') : Buffer.from(value);
}

module.exports = {
  readFileSync(file, options) {
    const data = read(privateName(file));
    const encoding = typeof options === 'string' ? options : options?.encoding;
    return encoding ? data.toString(encoding) : data;
  },
  writeFileSync(file, value, options) {
    if (typeof file === 'number') {
      const entry = descriptors.get(file);
      if (!entry) throw fsError('文件句柄无效', 'EBADF');
      entry.chunks.push(encode(value, options));
      return;
    }
    const name = privateName(file);
    if ((typeof options === 'object' && options?.flag === 'wx') && Native.readPrivate(name) != null) throw fsError('资料已存在', 'EEXIST');
    Native.writePrivate(name, encode(value, options).toString('base64'));
  },
  existsSync(file) {
    try { return Native.readPrivate(privateName(file)) != null; } catch { return false; }
  },
  openSync(file, flags = 'r') {
    const name = privateName(file);
    if (!/^w/.test(String(flags))) throw fsError('仅支持写入句柄', 'EINVAL');
    const fd = nextDescriptor++;
    descriptors.set(fd, { name, chunks: [] });
    return fd;
  },
  closeSync(fd) {
    const entry = descriptors.get(fd);
    if (!entry) throw fsError('文件句柄无效', 'EBADF');
    descriptors.delete(fd);
    Native.writePrivate(entry.name, Buffer.concat(entry.chunks).toString('base64'));
  },
  fsyncSync(fd) { if (!descriptors.has(fd)) throw fsError('文件句柄无效', 'EBADF'); },
  renameSync(from, to) {
    const source = privateName(from), target = privateName(to);
    Native.writePrivate(target, read(source).toString('base64'));
    Native.deletePrivate(source);
  },
  unlinkSync(file) {
    const name = privateName(file);
    if (Native.readPrivate(name) == null) throw fsError('资料不存在', 'ENOENT');
    Native.deletePrivate(name);
  },
  mkdirSync() {}, chmodSync() {},
};

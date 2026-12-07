// POSIX 路径子集：仅供桌面模块拼接私有资料名称（实际读写见 fs.cjs 白名单映射）。
const normalize = value => {
  const absolute = value.startsWith('/'), parts = [];
  for (const part of value.split('/')) {
    if (!part || part === '.') continue;
    if (part === '..') parts.pop(); else parts.push(part);
  }
  return (absolute ? '/' : '') + parts.join('/') || (absolute ? '/' : '.');
};
const join = (...parts) => normalize(parts.filter(part => part !== '').map(String).join('/'));
const dirname = value => { const text = String(value); const index = text.lastIndexOf('/'); return index > 0 ? text.slice(0, index) : index === 0 ? '/' : '.'; };
const basename = (value, ext) => { const name = String(value).split('/').filter(Boolean).pop() || ''; return ext && name.endsWith(ext) ? name.slice(0, -ext.length) : name; };
const extname = value => { const name = basename(value); const index = name.lastIndexOf('.'); return index > 0 ? name.slice(index) : ''; };
const resolve = (...parts) => normalize(parts.reduce((current, part) => String(part).startsWith('/') ? String(part) : `${current}/${part}`, '/'));
module.exports = { sep: '/', delimiter: ':', normalize, join, dirname, basename, extname, resolve, isAbsolute: value => String(value).startsWith('/') };
module.exports.posix = module.exports;

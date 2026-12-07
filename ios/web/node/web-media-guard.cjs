// 与桌面 web-media-guard 的 URL 判定一致；DNS 层防护由 iOS URLSession 白名单与公网主机校验承担。
const BLOCKED_V4 = [['0.0.0.0', 8], ['10.0.0.0', 8], ['100.64.0.0', 10], ['127.0.0.0', 8], ['169.254.0.0', 16], ['172.16.0.0', 12],
  ['192.0.0.0', 24], ['192.0.2.0', 24], ['192.168.0.0', 16], ['198.18.0.0', 15], ['198.51.100.0', 24], ['203.0.113.0', 24], ['224.0.0.0', 3]];

function ipv4(value) {
  const parts = value.split('.');
  if (parts.length !== 4 || parts.some(part => !/^(0|[1-9]\d{0,2})$/.test(part) || Number(part) > 255)) return null;
  return parts.reduce((number, part) => (number * 256) + Number(part), 0);
}
function inV4(address, [base, prefix]) {
  const size = 2 ** (32 - prefix);
  return Math.floor(address / size) === Math.floor(ipv4(base) / size);
}
function ipv6Groups(value) {
  if (!/^[0-9a-f:.]+$/i.test(value) || !value.includes(':')) return null;
  let text = value.toLowerCase();
  const v4 = text.match(/^(.*:)(\d+\.\d+\.\d+\.\d+)$/);
  if (v4) {
    const number = ipv4(v4[2]); if (number === null) return null;
    text = `${v4[1]}${Math.floor(number / 65536).toString(16)}:${(number % 65536).toString(16)}`;
  }
  const halves = text.split('::');
  if (halves.length > 2) return null;
  const head = halves[0] ? halves[0].split(':') : [], tail = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  const missing = 8 - head.length - tail.length;
  if ((halves.length === 1 && missing !== 0) || missing < 0) return null;
  const groups = [...head, ...Array(halves.length === 2 ? missing : 0).fill('0'), ...tail];
  if (groups.length !== 8 || groups.some(group => !/^[0-9a-f]{1,4}$/.test(group))) return null;
  return groups.map(group => parseInt(group, 16));
}
function isPublicAddress(host) {
  const v4 = ipv4(host);
  if (v4 !== null) return !BLOCKED_V4.some(range => inV4(v4, range));
  const groups = ipv6Groups(host);
  if (!groups) return false;
  if (groups.slice(0, 5).every(group => group === 0) && groups[5] === 0xffff) {
    return isPublicAddress(`${groups[6] >> 8}.${groups[6] & 255}.${groups[7] >> 8}.${groups[7] & 255}`);
  }
  if ((groups[0] & 0xe000) !== 0x2000) return false; // 仅全球单播 2000::/3
  if (groups[0] === 0x2001 && (groups[1] === 0x0db8 || groups[1] === 0)) return false;
  return groups[0] !== 0x2002;
}
function isPublicMediaUrl(value) {
  try {
    const url = new URL(value);
    if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) return false;
    const host = url.hostname.replace(/^\[|\]$/g, '').replace(/\.$/, '').toLowerCase();
    if (ipv4(host) !== null || host.includes(':')) return isPublicAddress(host);
    if (/^[\d.]+$/.test(host)) return false;
    return host.includes('.') && !/(^|\.)(localhost|local|internal|lan|home)$/.test(host);
  } catch { return false; }
}

module.exports = { isPublicMediaUrl, webMediaRequestOptions: () => ({}), warmOfficialDns: async () => {} };

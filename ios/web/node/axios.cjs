// axios 兼容层：桌面来源模块（app-source / hongguo / openhongguo-source / 西饭 / 河马 …）的全部
// HTTP 请求都经此进入 iOS URLSession。原生层不自动跟随重定向，这里逐跳校验 https 与公网主机。
const { Buffer } = require('buffer/');
const { Native, protocol } = require('../native-bridge.js');
const { isPublicMediaUrl } = require('./web-media-guard.cjs');

const { LIMITS } = protocol;
const REDIRECTS = new Set([301, 302, 303, 307, 308]);

function axiosError(message, code, response) {
  const error = new Error(message);
  error.name = code === 'ERR_CANCELED' ? 'CanceledError' : 'AxiosError';
  error.code = code;
  error.isAxiosError = true;
  if (response) { error.response = response; error.status = response.status; }
  return error;
}

function buildUrl(url, params) {
  const target = new URL(String(url));
  const entries = params instanceof URLSearchParams ? [...params.entries()] : Object.entries(params || {});
  for (const [name, value] of entries) {
    if (value === undefined || value === null) continue;
    for (const item of Array.isArray(value) ? value : [value]) target.searchParams.append(name, item instanceof Date ? item.toISOString() : String(item));
  }
  return target.href;
}

function hasHeader(headers, name) { return Object.keys(headers).some(key => key.toLowerCase() === name.toLowerCase()); }
function dropHeader(headers, name) { for (const key of Object.keys(headers)) if (key.toLowerCase() === name.toLowerCase()) delete headers[key]; }

function encodeBody(data, headers) {
  if (data === undefined || data === null) return null;
  if (typeof data === 'string') return Buffer.from(data, 'utf8');
  if (data instanceof ArrayBuffer) return Buffer.from(new Uint8Array(data));
  if (ArrayBuffer.isView(data)) return Buffer.from(data.buffer, data.byteOffset, data.byteLength);
  if (data instanceof URLSearchParams) {
    if (!hasHeader(headers, 'content-type')) headers['Content-Type'] = 'application/x-www-form-urlencoded;charset=utf-8';
    return Buffer.from(data.toString(), 'utf8');
  }
  if (!hasHeader(headers, 'content-type')) headers['Content-Type'] = 'application/json';
  return Buffer.from(JSON.stringify(data), 'utf8');
}

function normalizeHeaders(raw) {
  const headers = {};
  for (const [name, value] of Object.entries(raw || {})) {
    const key = String(name).toLowerCase();
    headers[key] = key === 'set-cookie' ? (Array.isArray(value) ? value.map(String) : [String(value)]) : Array.isArray(value) ? String(value[0]) : String(value);
  }
  return headers;
}

function transportCode(error) {
  if (error.code === 'ERR_CANCELED') return 'ERR_CANCELED';
  if (error.code === 'ETIMEDOUT') return 'ECONNABORTED';
  return error.code || 'ERR_NETWORK';
}

function decodeBody(config, body, headers, limit) {
  if (config.decompress === false || !headers['content-encoding'] || !body.length) return body;
  const codings = headers['content-encoding'].toLowerCase().split(',').map(value => value.trim()).filter(value => value !== 'identity');
  if (!codings.length) return body;
  // URLSession 通常已解压；仍带编码的响应必须先解码才能交给文本与 JSON 解析。
  if (codings.length !== 1 || !['gzip', 'x-gzip'].includes(codings[0])) {
    throw axiosError('响应使用了 iPad 版不支持的内容编码', 'ERR_BAD_RESPONSE');
  }
  let decoded;
  try { decoded = Buffer.from(Native.gunzip(body.toString('base64'), Math.min(limit, LIMITS.gzipBytes)), 'base64'); }
  catch { throw axiosError('无法解压响应或解压后正文超过上限', 'ERR_BAD_RESPONSE'); }
  delete headers['content-encoding'];
  delete headers['content-length'];
  return decoded;
}

function decode(config, body, headers, status) {
  const type = config.responseType || 'json';
  if (type === 'stream' || type === 'blob' || type === 'document') throw axiosError(`iPad 版不支持 responseType=${type}`, 'ERR_NOT_SUPPORT');
  let data = type === 'arraybuffer' ? body : body.toString('utf8');
  const transforms = config.transformResponse == null ? null : [].concat(config.transformResponse);
  if (!transforms) {
    if (type === 'json' && typeof data === 'string' && data.trim()) {
      try { data = JSON.parse(data); } catch { /* axios silentJSONParsing：保留原文 */ }
    }
    return data;
  }
  for (const transform of transforms) data = transform.call(config, data, headers, status);
  return data;
}

async function request(configOrUrl, maybeConfig) {
  const config = typeof configOrUrl === 'string' ? { ...(maybeConfig || {}), url: configOrUrl } : { ...(configOrUrl || {}) };
  if (!config.url) throw axiosError('缺少请求地址', 'ERR_BAD_OPTION');
  const headers = { Accept: 'application/json, text/plain, */*' };
  for (const [name, value] of Object.entries(config.headers || {})) {
    if (value === undefined || value === null || typeof value === 'object') continue;
    dropHeader(headers, name);
    headers[name] = String(value);
  }
  let url = buildUrl(config.url, config.params);
  let method = String(config.method || 'GET').toUpperCase();
  let body = encodeBody(config.data, headers);
  if (body && body.length > LIMITS.requestBodyBytes) throw axiosError('请求体过大', 'ERR_BAD_REQUEST');
  const maxRedirects = Number.isSafeInteger(config.maxRedirects) && config.maxRedirects >= 0 ? config.maxRedirects : 5;
  const limit = Number(config.maxContentLength) > 0 ? Math.min(Number(config.maxContentLength), LIMITS.responseBodyBytes) : LIMITS.responseBodyBytes;
  const timeout = Number(config.timeout) > 0 ? Number(config.timeout) : 30000;
  for (let hops = 0; ; hops++) {
    let reply;
    try {
      reply = await Native.request({ url, method, headers, timeout, body: body ? body.toString('base64') : null, media: false, maxBytes: limit },
        { signal: config.signal });
    } catch (error) {
      const code = transportCode(error);
      throw axiosError(code === 'ERR_CANCELED' ? 'canceled' : code === 'ECONNABORTED' ? `timeout of ${timeout}ms exceeded` : error.message, code);
    }
    const status = Number(reply.status) || 0;
    const responseHeaders = normalizeHeaders(reply.headers);
    const location = responseHeaders.location;
    if (REDIRECTS.has(status) && location && maxRedirects > 0) {
      if (hops >= maxRedirects) throw axiosError('Maximum number of redirects exceeded', 'ERR_FR_TOO_MANY_REDIRECTS');
      const next = new URL(location, url);
      if (next.protocol !== 'https:' || !isPublicMediaUrl(next.href)) throw axiosError('来源跳转地址不受支持', 'SECURITY_BLOCKED');
      if (typeof config.beforeRedirect === 'function') {
        config.beforeRedirect({ protocol: next.protocol, hostname: next.hostname, port: next.port, path: `${next.pathname}${next.search}`, href: next.href, headers },
          { status, headers: responseHeaders }, { url });
      }
      if (status === 303 || ((status === 301 || status === 302) && method === 'POST')) {
        method = 'GET'; body = null; dropHeader(headers, 'content-type');
      }
      if (next.host !== new URL(url).host) { dropHeader(headers, 'authorization'); dropHeader(headers, 'cookie'); }
      url = next.href;
      continue;
    }
    const raw = Buffer.from(String(reply.body || ''), 'base64');
    if (raw.length > limit) throw axiosError(`maxContentLength size of ${limit} exceeded`, 'ERR_BAD_RESPONSE');
    const response = { status, statusText: '', headers: responseHeaders, config, request: { res: { responseUrl: url } } };
    response.data = decode(config, decodeBody(config, raw, responseHeaders, limit), responseHeaders, status);
    const valid = typeof config.validateStatus === 'function' ? config.validateStatus(status) : config.validateStatus === null || (status >= 200 && status < 300);
    if (!valid) throw axiosError(`Request failed with status code ${status}`, status >= 500 ? 'ERR_BAD_RESPONSE' : 'ERR_BAD_REQUEST', response);
    return response;
  }
}

function create(defaults = {}) {
  const merge = config => ({ ...defaults, ...config, headers: { ...(defaults.headers || {}), ...(config?.headers || {}) } });
  const instance = (configOrUrl, maybeConfig) => request(merge(typeof configOrUrl === 'string' ? { ...(maybeConfig || {}), url: configOrUrl } : configOrUrl));
  instance.request = config => instance(config);
  for (const method of ['get', 'delete', 'head', 'options']) instance[method] = (url, config = {}) => instance({ ...config, url, method });
  for (const method of ['post', 'put', 'patch']) instance[method] = (url, data, config = {}) => instance({ ...config, url, data, method });
  instance.defaults = { headers: {}, ...defaults };
  instance.create = next => create(merge(next));
  instance.isCancel = error => error?.code === 'ERR_CANCELED' || error?.name === 'CanceledError';
  instance.isAxiosError = error => error?.isAxiosError === true;
  return instance;
}

const axios = create();
module.exports = axios;
module.exports.default = axios;

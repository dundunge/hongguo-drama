// SPDX-License-Identifier: GPL-3.0-only
'use strict';
/**
 * 红果短剧 iPad 版 · Native 桥协议 v1（JS ⇄ Swift 唯一契约来源）
 * =====================================================================
 * 阶段 2 的 Swift 壳（ios/App/）必须逐项对齐本文件；JS 侧所有原生调用只经
 * ios/web/native-bridge.js，测试 mock 也只按本协议实现。
 *
 * 一、启动注入（WKUserScript，injectionTime = .atDocumentStart，forMainFrameOnly = true）
 *    window.__HG_IOS_CONFIG__ = Object.freeze({
 *      origin:     'http://127.0.0.1:<port>',   // 本机 HTTP 服务（静态资源 + 媒体 Range）
 *      sid:        '<本次启动随机令牌>',          // ≥ 16 位 [A-Za-z0-9_-]，每次启动重新生成
 *      syncPrefix: '<同步 prompt 前缀>',         // 例如 'hg-sync:' + 随机串，Swift 只拦截此前缀
 *      docId:      '<当前主帧文档代次>',          // 18 字节随机数的无填充 Base64URL；新文档重新生成
 *      version:    1,                            // 可选；缺省视为 PROTOCOL_VERSION
 *    });
 *    同时注册 WKScriptMessageHandler：window.webkit.messageHandlers.native。
 *
 * 二、同步原语（高频、轻量、纯本地；严禁大视频与任何网络 I/O）
 *    JS：  raw = window.prompt(syncPrefix + JSON.stringify({ v: 1, op, ...args }))
 *    Swift：WKUIDelegate.runJavaScriptTextInputPanelWithPrompt 仅在 prompt 以 syncPrefix 开头、
 *          且 frame.isMainFrame、frame.securityOrigin 与 origin 一致时处理；
 *          completionHandler(JSON) 同步返回：
 *            成功 { "ok": true,  "data": <见 SYNC_OPS 各项> }
 *            失败 { "ok": false, "error": "<中文可读原因>", "code": "<ERROR_CODES 之一>" }
 *          不以 syncPrefix 开头的 prompt 一律按普通对话框处理（返回 nil），不得执行任何 op。
 *    所有二进制均为标准 Base64（带 = 填充）。
 *
 * 三、异步能力（网络、磁盘大文件、系统界面）
 *    JS：  window.webkit.messageHandlers.native.postMessage({ v: 1, op, id, ...args, docId })
 *          id 为本页面内单调递增的正整数（Number.isSafeInteger）。
 *    Swift 回调（evaluateJavaScript，主线程，参数必须经 JSON 编码，禁止字符串拼接未转义内容）：
 *          window.__nativeResponse(id, jsonString, docId)        // 活动文档的结果；失败为 {"error","code"}
 *          window.__nativeProgress(id, received, total, docId)   // 可选，≥150ms 节流，total 未知为 0
 *    两端静默丢弃文档代次不匹配的消息。cancel / awake 同样携带 docId，无 id、无回调。
 *
 * 四、本机 HTTP 服务（Swift 监听 127.0.0.1 随机端口，仅接受回环连接）
 *    GET  /                     → index.html（静态资源来自 App 包内 web-assets/）
 *    GET  /app.js /app.css /boot.js /wasm_exec.js /index.html
 *    GET  /openhongguo.wasm?sid=<sid>   Content-Type: application/wasm；sid 不符 403
 *    GET|HEAD /media/<token>?sid=<sid>  Content-Type: video/mp4；Accept-Ranges: bytes；
 *         必须支持单段 Range（206 + Content-Range），无 Range 时 200 全量；
 *         sid 不符 403，token 不符 MEDIA_TOKEN_PATTERN 或文件不存在 404；
 *         同时在 Caches/episodes/（在线缓存）与 Application Support/media/（已下载）中查找。
 *    WASM 与媒体 URL 必须恰好携带一个 sid。所有响应加 Cache-Control: no-store；不提供目录列表，不接受 .. 或编码斜杠。
 *
 * 五、URLSession 约束（request op）
 *    - 仅 https；主机必须是公网域名（拒绝 IP 字面量、localhost、*.local 等）。
 *    - 非媒体请求（media=false）分两级：
 *        a) 主机匹配 API_HOST_SUFFIXES（后缀匹配，含子域）：允许任意方法、请求体与 Cookie 头；
 *        b) 其他公网 https 主机：仅允许无请求体的 GET/HEAD，且必须剥离 Cookie / Authorization 头
 *           （用于分享短链逐跳解析等匿名读取），响应仍受 maxBytes 限制。
 *      媒体请求（media=true）仅允许 GET，主机只需满足公网 https 约束（片源 CDN 不固定）。
 *    - 网络错误码映射：超时 ETIMEDOUT、无法解析 ENOTFOUND、拒绝连接 ECONNREFUSED、连接中断 ECONNRESET、
 *      无网络 ENETUNREACH、TLS 失败 EPROTO、取消 ERR_CANCELED、其余 ERR_NETWORK。
 *    - 不自动跟随重定向（willPerformHTTPRedirection → completionHandler(nil)），把 3xx 与
 *      location 原样返回；跳转由 JS 逐跳校验后重新发起。
 *    - 不使用系统 Cookie（httpShouldSetCookies=false、httpCookieStorage=nil），Cookie 头由 JS 设定。
 *    - 原生解压 gzip/deflate/br 后删除 content-encoding 与 content-length；未知编码保留这两个头和原始正文。
 *    - 响应头名一律小写；set-cookie 以字符串数组返回，其余为单个字符串。
 */

const PROTOCOL_VERSION = 1;
const CONFIG_GLOBAL = '__HG_IOS_CONFIG__';
const MESSAGE_HANDLER = 'native';

/** Swift → JS 全局回调名。 */
const CALLBACKS = Object.freeze({
  response: '__nativeResponse', // (id:number, json:string, docId:string)
  progress: '__nativeProgress', // (id:number, received:number, total:number, docId:string)
  accountCookie: '__nativeAccountCookie', // (cookie:string) 登录页关闭前提取到的红果 Cookie 串
  accountLoginClosed: '__nativeAccountLoginClosed', // () 用户未登录即关闭模态页
  appState: '__nativeAppState', // ('background' | 'foreground')
});

/**
 * 同步原语：op → 入参 / 返回 data 说明。
 * name 必须在 PRIVATE_FILES 内；token 必须匹配 MEDIA_TOKEN_PATTERN。
 */
const SYNC_OPS = Object.freeze({
  readState: '{} → string | null（Application Support/state.json 原文；不存在返回 null）',
  writeState: '{ data:string } → null（原子写：同目录临时文件 + fsync + rename；data 必须是合法 JSON）',
  readPrivate: '{ name } → base64 | null',
  writePrivate: '{ name, data:base64 } → null（原子写，NSFileProtectionComplete，排除 iCloud 备份）',
  deletePrivate: '{ name } → null（不存在视为成功）',
  secureStorageAvailable: '{} → boolean（Keychain 中 AES-GCM 主密钥可用）',
  seal: '{ data:string(UTF-8) } → base64（AES.GCM.seal(...).combined，主密钥存 Keychain，kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly）',
  unseal: '{ data:base64 } → string(UTF-8)（认证失败返回 ok:false, code:SEAL_FAILED）',
  random: '{ length:1…1024 } → base64（SecRandomCopyBytes）',
  digest: '{ algorithm:md5|sha256|sha512, data:base64 } → base64（CryptoKit Insecure.MD5 / SHA256 / SHA512）',
  crypt: '{ decrypt:boolean, algorithm:aes-128-cbc|aes-128-ecb|aes-128-ctr, key:base64(16B), iv:base64(16B)|"", padding:boolean, data:base64 } → base64'
    + '（CommonCrypto；padding 仅对 cbc/ecb 生效，为 PKCS#7；ctr 的 iv 为 128 位大端计数器初值）',
  gzip: '{ data:base64 } → base64（输入 ≤ LIMITS.gzipBytes）',
  gunzip: '{ data:base64, maxOutputLength:1…LIMITS.gzipBytes } → base64（输出超限返回 code:LIMIT_EXCEEDED，校验 CRC）',
  mediaSize: '{ token } → number（字节数；不存在为 0）',
  deleteMedia: '{ token } → null（缓存区与持久区都删除；不存在视为成功）',
  persistMedia: '{ token } → null（Caches/episodes → Application Support/media，同名，isExcludedFromBackup）',
  clearMedia: '{} → { files:number, bytes:number }（仅清空 Caches/episodes 在线缓存，不动已下载）',
});

/**
 * 异步能力：op → 入参 / __nativeResponse 结果说明。
 */
const ASYNC_OPS = Object.freeze({
  request: '{ id, url, method, headers:{}, timeout:ms, body:base64|null, media:boolean, maxBytes:number }'
    + ' → media=false: { status, headers, body:base64, url }；media=true 且 2xx: { status, headers, bytes, token }'
    + '（流式写入 Caches/episodes/<token>，超过 min(maxBytes, LIMITS.mediaBytes) 立即中止并删除，code:MEDIA_TOO_LARGE；'
    + '非 2xx 不落盘，返回 { status, headers, bytes:0, token:null }）',
  cancel: '{ target:id }（单向；取消对应 URLSessionTask，并以 code:ERR_CANCELED 回调 target，或静默丢弃）',
  decryptMediaFile: '{ id, token, key:base64(16B), jobs:[[off,size,iv8:base64],…], newMoov:base64, moovOff, moovSize, end }'
    + ' → { token:plainToken, bytes }。见下方 CENC 落盘解密规则。',
  openAccountLogin: '{ id } → { opened:true }；随后在用户完成或关闭时回调 __nativeAccountCookie / __nativeAccountLoginClosed',
  awake: '{ enabled:boolean }（单向；UIApplication.shared.isIdleTimerDisabled）',
  openExternalUrl: '{ id, url } → { opened:boolean }（仅 https，UIApplication.shared.open）',
});

/**
 * CENC 落盘解密规则（decryptMediaFile，Swift 后台队列执行，禁止整文件读入内存）：
 *   1. 源文件 S = token 对应文件；校验 0 ≤ moovOff，moovOff + moovSize ≤ end ≤ size(S)。
 *   2. jobs 已按 off 升序、互不重叠、且都不与 [moovOff, moovOff+moovSize) 相交；Swift 仍须复核，
 *      违反即 code:INVALID_PLAN 失败。每个 job 的 off + size ≤ end。
 *   3. 每个 job：counter = iv8(8 字节) ‖ 0x0000000000000000，AES-128-CTR(key) 解密 S[off, off+size)。
 *   4. 输出 P = S[0, moovOff)（已解密） ‖ newMoov ‖ S[moovOff+moovSize, end)（已解密），
 *      写入 Caches/episodes/<新 token>，成功后删除 S；失败删除半成品、保留 S 由 JS 清理。
 *   5. 支持 cancel(target:id) 中途取消。
 */

/** 私有资料白名单（Application Support/private/<name>）。 */
const PRIVATE_FILES = Object.freeze([
  'account.session',
  'account.session.tmp',
  'danmaku.identity',
  'openhongguo.anonymous.json',
  'openhongguo.anonymous.json.tmp',
]);

const DIGEST_ALGORITHMS = Object.freeze(['md5', 'sha256', 'sha512']);
const CIPHER_ALGORITHMS = Object.freeze(['aes-128-cbc', 'aes-128-ecb', 'aes-128-ctr']);

/** 媒体令牌：Swift 以 UUID().uuidString.lowercased() + ".mp4" 生成。 */
const MEDIA_TOKEN_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp4$/;
const SID_PATTERN = /^[A-Za-z0-9_-]{16,128}$/;
/** 文档代次校验，与 BridgeDispatcher.docIdPattern 一致。 */
const DOC_ID_PATTERN = /^[A-Za-z0-9_-]{16,64}$/;
const ORIGIN_PATTERN = /^http:\/\/127\.0\.0\.1:(\d{2,5})$/;

const LIMITS = Object.freeze({
  gzipBytes: 2 * 1024 * 1024,
  randomBytes: 1024,
  requestBodyBytes: 2 * 1024 * 1024,
  responseBodyBytes: 8 * 1024 * 1024,
  mediaBytes: 256 * 1024 * 1024,
  moovBytes: 32 * 1024 * 1024,
  decryptJobs: 500000,
  requestTimeoutMinMs: 500,
  requestTimeoutMaxMs: 60000,
  topLevelBoxes: 64,
});

/** 非媒体请求的主机后缀白名单（与桌面各来源模块使用的域名一致）。 */
const API_HOST_SUFFIXES = Object.freeze([
  'hongguoduanju.com', // 官网目录、详情、搜索、公开兜底、账号网页协议
  'fqnovel.com', // App 播放、详情、注册、评论/弹幕
  'snssdk.com', // App 备用接口
  'novelquickapp.com',
  'byteimg.com', // 账号头像、海报
  'youlishipin.com', // 西饭
  'kuaikaw.cn', // 河马
  'reelshort.com',
  'dramabox.com',
  'dramaboxdb.com',
]);

/** 错误码（Swift 与 JS 共用；JS 侧会把 code 原样带给业务层）。 */
const ERROR_CODES = Object.freeze({
  INVALID_ARGUMENT: 'INVALID_ARGUMENT',
  UNKNOWN_OP: 'UNKNOWN_OP',
  PROTOCOL_MISMATCH: 'PROTOCOL_MISMATCH',
  NOT_FOUND: 'ENOENT',
  STORAGE_FAILED: 'STORAGE_FAILED',
  SEAL_FAILED: 'SEAL_FAILED',
  LIMIT_EXCEEDED: 'LIMIT_EXCEEDED',
  HOST_BLOCKED: 'SECURITY_BLOCKED',
  TIMEOUT: 'ETIMEDOUT',
  NETWORK: 'ERR_NETWORK',
  CANCELED: 'ERR_CANCELED',
  MEDIA_TOO_LARGE: 'MEDIA_TOO_LARGE',
  INVALID_PLAN: 'INVALID_PLAN',
  BRIDGE_UNAVAILABLE: 'IOS_BRIDGE_UNAVAILABLE',
  HOST_NOT_FOUND: 'ENOTFOUND',
  CONNECTION_REFUSED: 'ECONNREFUSED',
  CONNECTION_RESET: 'ECONNRESET',
  NETWORK_UNREACHABLE: 'ENETUNREACH',
  TLS_FAILED: 'EPROTO',
});

/** 本机 HTTP 服务路径。 */
const ROUTES = Object.freeze({
  media: token => `/media/${token}`,
  wasm: '/openhongguo.wasm',
  staticAssets: Object.freeze(['index.html', 'app.js', 'app.css', 'boot.js', 'wasm_exec.js']),
});

module.exports = {
  PROTOCOL_VERSION, CONFIG_GLOBAL, MESSAGE_HANDLER, CALLBACKS, SYNC_OPS, ASYNC_OPS, PRIVATE_FILES,
  DIGEST_ALGORITHMS, CIPHER_ALGORITHMS, MEDIA_TOKEN_PATTERN, SID_PATTERN, DOC_ID_PATTERN, ORIGIN_PATTERN, LIMITS,
  API_HOST_SUFFIXES, ERROR_CODES, ROUTES,
};

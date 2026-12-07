// SPDX-License-Identifier: GPL-3.0-only
// Swift Core 实跑单测（macOS 命令行）：bash ios/scripts/test-swift-core.sh
// 与 ios/App/Core/*.swift 一起编译；夹具由 ios/tests/swift-core-fixtures.cjs（Node crypto / 桌面 decryptMp4Buffer）生成。
import CryptoKit
import Foundation
import Network

// MARK: - 断言

enum T {
    static var passed = 0
    static var failed = 0
    static var section = ""

    static func begin(_ name: String) {
        section = name
        print("▶ \(name)")
    }

    static func check(_ condition: @autoclosure () -> Bool, _ name: String, line: Int = #line) {
        if condition() { passed += 1 } else { failed += 1; print("  ✗ [\(section)] \(name)（第 \(line) 行）") }
    }

    static func equal<V: Equatable>(_ actual: V, _ expected: V, _ name: String, line: Int = #line) {
        if actual == expected { passed += 1 } else {
            failed += 1
            print("  ✗ [\(section)] \(name)（第 \(line) 行）\n      实际：\(String(describing: actual).prefix(300))\n      期望：\(String(describing: expected).prefix(300))")
        }
    }

    static func throwsCode(_ code: HGErrorCode, _ name: String, line: Int = #line, _ body: () throws -> Void) {
        do {
            try body()
            failed += 1
            print("  ✗ [\(section)] \(name)：未抛出 \(code.rawValue)（第 \(line) 行）")
        } catch let error as BridgeError {
            equal(error.code, code, name, line: line)
        } catch {
            failed += 1
            print("  ✗ [\(section)] \(name)：抛出非 BridgeError \(error)（第 \(line) 行）")
        }
    }
}

// MARK: - 工具

let fm = FileManager.default

func b64(_ text: String) -> Data { Data(base64Encoded: text)! }

func loadJSON(_ url: URL) -> Any { try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) }

func parseJSON(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

func makeStorage(_ root: URL, _ name: String) -> StorageService {
    let base = root.appendingPathComponent(name, isDirectory: true)
    return try! StorageService(roots: .init(applicationSupport: base.appendingPathComponent("support"), caches: base.appendingPathComponent("caches")))
}

func pseudoRandom(_ count: Int, seed: UInt8) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    var state = UInt32(seed) &* 2_654_435_761 &+ 1
    for index in 0..<count {
        state = state &* 1_664_525 &+ 1_013_904_223
        bytes[index] = UInt8(truncatingIfNeeded: state >> 24)
    }
    return Data(bytes)
}

func files(in directory: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).sorted() }

@discardableResult
func runNode(_ script: String, _ arguments: [String] = [], stdin: Data? = nil) -> (status: Int32, output: Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["node", "-e", script] + arguments
    let output = Pipe(), input = Pipe()
    process.standardOutput = output
    process.standardInput = input
    try! process.run()
    if let stdin { input.fileHandleForWriting.write(stdin) }
    try? input.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, data)
}

// MARK: - 协议常量（与 native-protocol.js 逐项比对）

func testProtocol(_ fixtures: URL) {
    T.begin("ProtocolConstants ⇄ native-protocol.js")
    let js = loadJSON(fixtures.appendingPathComponent("protocol.json")) as! [String: Any]
    T.equal(js["PROTOCOL_VERSION"] as? Int, HGProtocol.version, "PROTOCOL_VERSION")
    T.equal(js["CONFIG_GLOBAL"] as? String, HGProtocol.configGlobal, "CONFIG_GLOBAL")
    T.equal(js["MESSAGE_HANDLER"] as? String, HGProtocol.messageHandler, "MESSAGE_HANDLER")
    let callbacks = js["CALLBACKS"] as! [String: String]
    T.equal(callbacks, ["response": HGProtocol.Callback.response, "progress": HGProtocol.Callback.progress,
                        "accountCookie": HGProtocol.Callback.accountCookie, "accountLoginClosed": HGProtocol.Callback.accountLoginClosed,
                        "appState": HGProtocol.Callback.appState], "CALLBACKS")
    T.equal(js["SYNC_OPS"] as! [String], BridgeDispatcher.syncOps, "SYNC_OPS 17 项且顺序一致")
    T.equal(BridgeDispatcher.syncOps.count, 17, "SYNC_OPS 数量")
    T.equal(js["ASYNC_OPS"] as! [String], BridgeDispatcher.asyncOps, "ASYNC_OPS 6 项且顺序一致")
    T.equal(js["PRIVATE_FILES"] as! [String], HGProtocol.privateFiles, "PRIVATE_FILES")
    T.equal(js["DIGEST_ALGORITHMS"] as! [String], HGProtocol.digestAlgorithms, "DIGEST_ALGORITHMS")
    T.equal(js["CIPHER_ALGORITHMS"] as! [String], HGProtocol.cipherAlgorithms, "CIPHER_ALGORITHMS")
    T.equal(js["MEDIA_TOKEN_PATTERN"] as? String, HGProtocol.mediaTokenPattern, "MEDIA_TOKEN_PATTERN")
    T.equal(js["SID_PATTERN"] as? String, HGProtocol.sidPattern, "SID_PATTERN")
    T.equal(js["DOC_ID_PATTERN"] as? String, BridgeDispatcher.docIdPattern, "DOC_ID_PATTERN")
    T.equal(js["ORIGIN_PATTERN"] as? String, HGProtocol.originPattern, "ORIGIN_PATTERN")
    T.equal(js["API_HOST_SUFFIXES"] as! [String], HGProtocol.apiHostSuffixes, "API_HOST_SUFFIXES")
    let limits = js["LIMITS"] as! [String: Int]
    let swiftLimits: [String: Int] = [
        "gzipBytes": HGProtocol.Limits.gzipBytes, "randomBytes": HGProtocol.Limits.randomBytes,
        "requestBodyBytes": HGProtocol.Limits.requestBodyBytes, "responseBodyBytes": HGProtocol.Limits.responseBodyBytes,
        "mediaBytes": Int(HGProtocol.Limits.mediaBytes), "moovBytes": HGProtocol.Limits.moovBytes,
        "decryptJobs": HGProtocol.Limits.decryptJobs, "requestTimeoutMinMs": HGProtocol.Limits.requestTimeoutMinMs,
        "requestTimeoutMaxMs": HGProtocol.Limits.requestTimeoutMaxMs, "topLevelBoxes": HGProtocol.Limits.topLevelBoxes,
    ]
    T.equal(limits, swiftLimits, "LIMITS")
    let codes = js["ERROR_CODES"] as! [String: String]
    T.equal(codes.count, 19, "ERROR_CODES 数量 19/19")
    T.equal(Set(codes.keys), Set(HGErrorCode.protocolKeys.keys), "ERROR_CODES 键集合")
    for (key, value) in codes { T.equal(HGErrorCode.protocolKeys[key]?.rawValue, value, "ERROR_CODES.\(key)") }
    let routes = js["ROUTES"] as! [String: Any]
    T.equal(routes["wasm"] as? String, HGProtocol.Routes.wasm, "ROUTES.wasm")
    T.equal(routes["media"] as? String, HGProtocol.Routes.media("TOKEN"), "ROUTES.media")
    T.equal(routes["staticAssets"] as! [String], HGProtocol.Routes.staticAssets, "ROUTES.staticAssets")
    T.check(HGProtocol.isMediaToken(HGProtocol.newMediaToken()), "newMediaToken 匹配 MEDIA_TOKEN_PATTERN")
    T.check(!HGProtocol.isMediaToken("../" + HGProtocol.newMediaToken()), "令牌拒绝路径前缀")
    T.check(!HGProtocol.isMediaToken(HGProtocol.newMediaToken().uppercased()), "令牌拒绝大写")
    T.check(HGProtocol.isSid("TestSession_0123456789abcdef"), "合法 sid")
    T.check(!HGProtocol.isSid("short"), "过短 sid")
}

// MARK: - HostGuard

func testHostGuard() {
    T.begin("HostGuard")
    let rejected = [
        "http://example.com/", "https://1.2.3.4/", "https://8.8.8.8:443/", "https://127.1/", "https://0x7f000001/", "https://2130706433/",
        "https://[::1]/", "https://[::ffff:127.0.0.1]/", "https://[2001:db8::1]/", "https://localhost/", "https://foo.localhost/",
        "https://printer.local/", "https://a.b.internal/", "https://example/", "https://user:pw@example.com/", "https://user@example.com/",
        "https://example.com\\@evil.com/", "https://example.com:8443/", "https://exa mple.com/", "ftp://example.com/", "https://例子.com/",
        "https:///path", "", "javascript:alert(1)",
    ]
    for url in rejected { T.check(HostGuard.publicHTTPS(url) == nil, "拒绝 \(url)") }
    T.equal(HostGuard.publicHTTPS("https://Example.COM/path?q=1")?.host, "example.com", "公网域名归一化小写")
    T.equal(HostGuard.publicHTTPS("https://example.com:443/")?.host, "example.com", "显式 443 端口")
    T.equal(HostGuard.publicHTTPS("https://api.hongguoduanju.com./x")?.host, "api.hongguoduanju.com", "去掉末尾点")
    T.check(HostGuard.isAPIHost("hongguoduanju.com") && HostGuard.isAPIHost("api5-normal-lq.fqnovel.com"), "API 白名单含子域")
    T.check(!HostGuard.isAPIHost("evilhongguoduanju.com") && !HostGuard.isAPIHost("fqnovel.com.evil.com"), "API 白名单拒绝伪后缀")

    T.equal(try? HostGuard.checkRequest(url: "https://api.fqnovel.com/x", method: "post", hasBody: true, media: false).tier, .api, "白名单 POST 带体")
    T.equal(try? HostGuard.checkRequest(url: "https://example.com/s", method: "GET", hasBody: false, media: false).tier, .anonymous, "非白名单匿名 GET")
    T.equal(try? HostGuard.checkRequest(url: "https://example.com/s", method: "HEAD", hasBody: false, media: false).tier, .anonymous, "非白名单匿名 HEAD")
    T.throwsCode(.hostBlocked, "非白名单 POST") { _ = try HostGuard.checkRequest(url: "https://example.com/", method: "POST", hasBody: false, media: false) }
    T.throwsCode(.hostBlocked, "非白名单 GET 带体") { _ = try HostGuard.checkRequest(url: "https://example.com/", method: "GET", hasBody: true, media: false) }
    T.throwsCode(.hostBlocked, "伪后缀不享受白名单") { _ = try HostGuard.checkRequest(url: "https://evilhongguoduanju.com/", method: "POST", hasBody: true, media: false) }
    T.equal(try? HostGuard.checkRequest(url: "https://v3-cdn.example.net/a.mp4", method: "GET", hasBody: false, media: true).tier, .media, "媒体任意公网 CDN")
    T.throwsCode(.hostBlocked, "媒体 POST") { _ = try HostGuard.checkRequest(url: "https://cdn.example.net/", method: "POST", hasBody: false, media: true) }
    T.throwsCode(.hostBlocked, "媒体 http") { _ = try HostGuard.checkRequest(url: "http://cdn.example.net/", method: "GET", hasBody: false, media: true) }
    T.throwsCode(.invalidArgument, "非法方法") { _ = try HostGuard.checkRequest(url: "https://example.com/", method: "G T", hasBody: false, media: false) }
    T.throwsCode(.hostBlocked, "IP 字面量") { _ = try HostGuard.checkRequest(url: "https://10.0.0.1/", method: "GET", hasBody: false, media: false) }

    let input = ["Cookie": "sid=1", "Authorization": "Bearer x", "User-Agent": "UA", "Host": "evil", "Content-Length": "9",
                 "X-Bad": "a\r\nInjected: 1", "Bad Name": "v", "Proxy-Foo": "1", "Accept-Encoding": "identity"]
    let anonymous = HostGuard.sanitizedHeaders(input, tier: .anonymous, host: "example.com")
    T.equal(anonymous, ["User-Agent": "UA"], "匿名主机剥离 Cookie/Authorization 与受管/非法头")
    let api = HostGuard.sanitizedHeaders(input, tier: .api, host: "api.fqnovel.com")
    T.equal(api, ["Cookie": "sid=1", "Authorization": "Bearer x", "User-Agent": "UA"], "白名单主机保留凭据头")
    T.equal(HostGuard.sanitizedHeaders(["Cookie": "a"], tier: .media, host: "cdn.example.net"), [:], "非白名单媒体剥离 Cookie")
    T.equal(HostGuard.sanitizedHeaders(["Cookie": "a"], tier: .media, host: "v.fqnovel.com"), ["Cookie": "a"], "白名单媒体保留 Cookie")
    T.check(HostGuard.externalURL("https://github.com/x") != nil && HostGuard.externalURL("http://github.com/") == nil, "外部链接仅公网 https")
}

// MARK: - CryptoService

func testCrypto(_ fixtures: URL) {
    T.begin("CryptoService ⇄ Node crypto / zlib")
    let vectors = loadJSON(fixtures.appendingPathComponent("vectors.json")) as! [String: Any]
    for item in vectors["digests"] as! [[String: String]] {
        T.equal(try? CryptoService.digest(algorithm: item["algorithm"]!, data: b64(item["input"]!)), b64(item["output"]!), "digest \(item["algorithm"]!)")
    }
    var cipherCount = 0
    for item in vectors["ciphers"] as! [[String: Any]] {
        let algorithm = item["algorithm"] as! String, padding = item["padding"] as! Bool, label = item["label"] as! String
        let key = b64(item["key"] as! String), iv = b64(item["iv"] as! String), input = b64(item["input"] as! String), output = b64(item["output"] as! String)
        T.equal(try? CryptoService.crypt(decrypt: false, algorithm: algorithm, key: key, iv: iv, padding: padding, data: input), output, "加密 \(label)")
        T.equal(try? CryptoService.crypt(decrypt: true, algorithm: algorithm, key: key, iv: iv, padding: padding, data: output), input, "解密 \(label)")
        cipherCount += 1
    }
    T.check(cipherCount >= 60, "AES 交叉向量数量 \(cipherCount)")
    let key = Data(repeating: 7, count: 16), iv = Data(repeating: 9, count: 16)
    T.throwsCode(.invalidArgument, "密钥长度错误") { _ = try CryptoService.crypt(decrypt: false, algorithm: "aes-128-cbc", key: Data(count: 8), iv: iv, padding: true, data: Data()) }
    T.throwsCode(.invalidArgument, "无填充非 16 倍数") { _ = try CryptoService.crypt(decrypt: false, algorithm: "aes-128-ecb", key: key, iv: Data(), padding: false, data: Data(count: 5)) }
    // 与 OpenSSL 一致的严格 PKCS#7：尾字节 0、尾部 01 02、填充长度 > 16 都必须报错。
    for (label, tail) in [("尾字节 0", [UInt8](repeating: 0, count: 16)), ("尾部 01 02", [UInt8](repeating: 1, count: 14) + [1, 2]),
                          ("填充长度 17", [UInt8](repeating: 17, count: 16)), ("填充不一致", [UInt8](repeating: 4, count: 13) + [3, 4, 4])] {
        for algorithm in ["aes-128-cbc", "aes-128-ecb"] {
            T.throwsCode(.invalidArgument, "\(algorithm) 错误填充：\(label)") {
                let plain = Data(count: 16) + Data(tail)
                let bogus = try CryptoService.crypt(decrypt: false, algorithm: algorithm, key: key, iv: iv, padding: false, data: plain)
                _ = try CryptoService.crypt(decrypt: true, algorithm: algorithm, key: key, iv: iv, padding: true, data: bogus)
            }
        }
    }
    T.throwsCode(.invalidArgument, "未知算法") { _ = try CryptoService.crypt(decrypt: false, algorithm: "aes-256-gcm", key: key, iv: iv, padding: true, data: Data()) }
    // CTR 流式分段处理与整段一致。
    let plain = pseudoRandom(1000, seed: 3)
    let whole = try! CryptoService.crypt(decrypt: false, algorithm: "aes-128-ctr", key: key, iv: iv, padding: true, data: plain)
    var stream = try! AESCTRStream(key: key, counter: iv)
    let pieces = [plain[0..<1], plain[1..<17], plain[17..<500], plain[500..<1000]].map { try! stream.process(Data($0)) }
    T.equal(pieces.reduce(Data(), +), whole, "CTR 跨 update 连续计数")

    T.equal(try? CryptoService.random(length: 32).count, 32, "random 32")
    T.check((try? CryptoService.random(length: 32)) != (try? CryptoService.random(length: 32)), "random 两次不同")
    T.throwsCode(.invalidArgument, "random 0") { _ = try CryptoService.random(length: 0) }
    T.throwsCode(.invalidArgument, "random 1025") { _ = try CryptoService.random(length: 1025) }

    let gzip = vectors["gzip"] as! [String: String]
    let text = b64(gzip["plain"]!)
    T.equal(try? CryptoService.gunzip(b64(gzip["gzipped"]!), maxOutputLength: HGProtocol.Limits.gzipBytes), text, "gunzip(Node gzip)")
    T.equal(try? CryptoService.gunzip(b64(gzip["multiMember"]!), maxOutputLength: 100), Data("first-second".utf8), "多成员 gzip 与 Node 一致")
    let swiftGzip = try! CryptoService.gzip(text)
    T.equal(try? CryptoService.gunzip(swiftGzip, maxOutputLength: text.count), text, "gzip/gunzip 往返（恰好等于上限）")
    let nodeCheck = runNode("let d='';process.stdin.on('data',c=>d+=c).on('end',()=>process.stdout.write(require('zlib').gunzipSync(Buffer.from(d,'base64'))))",
                            stdin: Data(swiftGzip.base64EncodedString().utf8))
    T.equal(nodeCheck.output, text, "Node gunzip(Swift gzip) 逐字节一致")
    T.throwsCode(.limitExceeded, "zip 炸弹超过 gzipBytes") { _ = try CryptoService.gunzip(b64(gzip["bomb"]!), maxOutputLength: HGProtocol.Limits.gzipBytes) }
    T.throwsCode(.limitExceeded, "输出超过 maxOutputLength") { _ = try CryptoService.gunzip(swiftGzip, maxOutputLength: text.count - 1) }
    T.throwsCode(.invalidArgument, "CRC 被篡改") { _ = try CryptoService.gunzip(b64(gzip["corrupt"]!), maxOutputLength: HGProtocol.Limits.gzipBytes) }
    T.throwsCode(.invalidArgument, "截断的 gzip") { _ = try CryptoService.gunzip(b64(gzip["truncated"]!), maxOutputLength: HGProtocol.Limits.gzipBytes) }
    T.throwsCode(.invalidArgument, "maxOutputLength 越界") { _ = try CryptoService.gunzip(swiftGzip, maxOutputLength: HGProtocol.Limits.gzipBytes + 1) }
    T.throwsCode(.limitExceeded, "gzip 输入超过上限") { _ = try CryptoService.gzip(Data(count: HGProtocol.Limits.gzipBytes + 1)) }

    let sealer = KeychainSealer(store: InMemorySealKeyStore())
    T.check(sealer.isAvailable, "Sealer 可用")
    let secret = "账号 sessionid=abc; 🍉 \u{2028}"
    let sealed = try! sealer.seal(secret)
    T.equal(sealed.count, 12 + Data(secret.utf8).count + 16, "AES.GCM combined = nonce ‖ 密文 ‖ tag")
    T.equal(try? sealer.unseal(sealed), secret, "seal/unseal 往返")
    T.check((try? sealer.seal(secret)) != sealed, "每次 nonce 随机")
    var tampered = sealed
    tampered[tampered.count - 1] ^= 1
    T.throwsCode(.sealFailed, "篡改 tag") { _ = try sealer.unseal(tampered) }
    tampered = sealed
    tampered[14] ^= 0x80
    T.throwsCode(.sealFailed, "篡改密文") { _ = try sealer.unseal(tampered) }
    T.throwsCode(.sealFailed, "过短数据") { _ = try sealer.unseal(Data(count: 10)) }
    T.throwsCode(.sealFailed, "其他主密钥无法解开") { _ = try KeychainSealer(store: InMemorySealKeyStore()).unseal(sealed) }
}

// MARK: - StorageService

func testStorage(_ root: URL) {
    T.begin("StorageService")
    let storage = makeStorage(root, "storage")
    T.equal(try? storage.readState(), .some(nil), "state 不存在返回 nil")
    T.throwsCode(.invalidArgument, "state 非 JSON") { try storage.writeState("{bad") }
    try! storage.writeState("{\"a\":1}")
    try! storage.writeState("{\"a\":2,\"中文\":\"值\"}")
    T.equal(try? storage.readState(), "{\"a\":2,\"中文\":\"值\"}", "state 原子覆盖")
    T.check(!files(in: storage.stateURL.deletingLastPathComponent()).contains { $0.hasPrefix(StorageService.atomicTempPrefix) }, "原子写无残留临时文件")

    for name in HGProtocol.privateFiles {
        try! storage.writePrivate(name, data: Data(name.utf8))
        T.equal(try? storage.readPrivate(name), Data(name.utf8), "private 读写 \(name)")
    }
    for bad in ["../state.json", "account.session/../../x", "/etc/passwd", "", "Account.session", "account.session\u{0}"] {
        T.throwsCode(.invalidArgument, "private 白名单拒绝 \(bad.debugDescription)") { _ = try storage.readPrivate(bad) }
        T.throwsCode(.invalidArgument, "private 白名单拒绝写 \(bad.debugDescription)") { try storage.writePrivate(bad, data: Data()) }
    }
    try! storage.deletePrivate("danmaku.identity")
    try! storage.deletePrivate("danmaku.identity")
    T.equal(try? storage.readPrivate("danmaku.identity"), .some(nil), "删除后返回 nil，重复删除成功")
    T.throwsCode(.limitExceeded, "private 过大") { try storage.writePrivate("account.session", data: Data(count: HGProtocol.Limits.privateFileBytes + 1)) }

    let token = HGProtocol.newMediaToken(), payload = pseudoRandom(5000, seed: 9)
    try! payload.write(to: try! storage.episodeURL(token))
    T.equal(try? storage.mediaSize(token), 5000, "mediaSize 在线缓存")
    T.equal(try? storage.mediaSize(HGProtocol.newMediaToken()), 0, "mediaSize 不存在为 0")
    T.throwsCode(.invalidArgument, "mediaSize 非法令牌") { _ = try storage.mediaSize("../x.mp4") }
    try! storage.persistMedia(token)
    T.check(!fm.fileExists(atPath: try! storage.episodeURL(token).path), "persist 后在线缓存移走")
    T.equal(try? Data(contentsOf: try! storage.persistedURL(token)), payload, "persist 内容完整")
    T.equal(try? storage.mediaSize(token), 5000, "mediaSize 已下载")
    try! storage.persistMedia(token)
    T.check(true, "persist 幂等")
    T.throwsCode(.notFound, "persist 不存在") { try storage.persistMedia(HGProtocol.newMediaToken()) }
    T.check(storage.resolveMediaFile(token) == (try! storage.persistedURL(token)), "resolveMediaFile 查找已下载")

    let cached = HGProtocol.newMediaToken()
    try! Data(count: 1234).write(to: try! storage.episodeURL(cached))
    try! Data(count: 10).write(to: storage.episodesDirectory.appendingPathComponent(HGProtocol.newMediaToken() + ".tmp"))
    let cleared = storage.clearMedia()
    T.equal(cleared.files, 2, "clearMedia 文件数（含半成品）")
    T.equal(cleared.bytes, 1244, "clearMedia 字节数")
    T.equal(try? storage.mediaSize(token), 5000, "clearMedia 不动已下载")
    try! storage.deleteMedia(token)
    try! storage.deleteMedia(token)
    T.equal(try? storage.mediaSize(token), 0, "deleteMedia 双区删除且幂等")

    try! Data(count: 1).write(to: storage.mediaDirectory.appendingPathComponent("x.mp4.tmp"))
    try! Data(count: 1).write(to: storage.privateDirectory.appendingPathComponent(StorageService.atomicTempPrefix + "zz"))
    T.equal(storage.cleanupOnLaunch(), 2, "启动清理只删半成品")
    // 符号链接不被当作媒体文件。
    let link = HGProtocol.newMediaToken()
    try! fm.createSymbolicLink(atPath: try! storage.episodeURL(link).path, withDestinationPath: "/etc/hosts")
    T.check(storage.resolveMediaFile(link) == nil, "符号链接令牌不可解析")
}

// MARK: - CencDecryptor

func planArgs(_ fixtures: URL, _ name: String, token: String, mutate: (inout [String: Any]) -> Void = { _ in }) -> BridgeArgs {
    var raw = loadJSON(fixtures.appendingPathComponent("\(name).plan.json")) as! [String: Any]
    raw["token"] = token
    mutate(&raw)
    return BridgeArgs(raw)
}

func stage(_ fixtures: URL, _ name: String, into storage: StorageService, persisted: Bool = false) -> String {
    let token = HGProtocol.newMediaToken()
    let target = persisted ? try! storage.persistedURL(token) : try! storage.episodeURL(token)
    try! fm.copyItem(at: fixtures.appendingPathComponent("\(name).src.mp4"), to: target)
    return token
}

func testCenc(_ fixtures: URL, _ root: URL) {
    T.begin("CencDecryptor ⇄ 桌面 decryptMp4Buffer")
    let storage = makeStorage(root, "cenc")
    let decryptor = CencDecryptor(storage: storage)
    for name in ["cenc-moov-first", "cenc-mdat-first", "big"] {
        let persisted = name == "big"
        let token = stage(fixtures, name, into: storage, persisted: persisted)
        let plan = try! CencDecryptor.parsePlan(planArgs(fixtures, name, token: token))
        do {
            let result = try decryptor.decrypt(token: token, plan: plan, cancel: CancellationFlag())
            let output = try Data(contentsOf: try storage.episodeURL(result.token))
            let expected = try Data(contentsOf: fixtures.appendingPathComponent("\(name).expected.mp4"))
            T.equal(output.count, expected.count, "\(name) 输出长度")
            T.check(output == expected, "\(name) 流式落盘解密与期望逐字节一致")
            T.equal(result.bytes, Int64(expected.count), "\(name) 返回 bytes")
            T.equal(plan.outputSize, Int64(expected.count), "\(name) plannedSize")
            T.check(storage.resolveMediaFile(token) == nil, "\(name) 成功后删除源文件")
            T.check(HGProtocol.isMediaToken(result.token), "\(name) 新令牌合法")
        } catch {
            T.check(false, "\(name) 解密失败：\(error)")
        }
    }

    let invalid: [(String, (inout [String: Any]) -> Void)] = [
        ("end 超出文件", { $0["end"] = 10_000_000 }),
        ("moov 越过 end", { $0["moovOff"] = ($0["end"] as! Int) - 10 }),
        ("负 moovOff", { $0["moovOff"] = -1 }),
        ("样本重叠", { var jobs = $0["jobs"] as! [[Any]]; jobs[1][0] = jobs[0][0]; $0["jobs"] = jobs }),
        ("样本未升序", { var jobs = $0["jobs"] as! [[Any]]; jobs.swapAt(2, 3); $0["jobs"] = jobs }),
        ("样本与 moov 相交", { var jobs = $0["jobs"] as! [[Any]]; jobs.append([($0["moovOff"] as! Int) + 1, 4, "AAAAAAAAAAA="]); $0["jobs"] = jobs }),
        ("样本越过 end", { var jobs = $0["jobs"] as! [[Any]]; jobs.append([$0["end"] as! Int, 1, "AAAAAAAAAAA="]); $0["jobs"] = jobs }),
        ("IV 非 8 字节", { var jobs = $0["jobs"] as! [[Any]]; jobs[0][2] = "AAAAAAA="; $0["jobs"] = jobs }),
        ("条目格式错误", { $0["jobs"] = [[1, 2]] }),
        ("小数偏移", { var jobs = $0["jobs"] as! [[Any]]; jobs[0][0] = 1.5; $0["jobs"] = jobs }),
    ]
    for (label, mutate) in invalid {
        let token = stage(fixtures, "big", into: storage)
        T.throwsCode(.invalidPlan, "INVALID_PLAN：\(label)") {
            let plan = try CencDecryptor.parsePlan(planArgs(fixtures, "big", token: token, mutate: mutate))
            _ = try decryptor.decrypt(token: token, plan: plan, cancel: CancellationFlag())
        }
        T.check(storage.resolveMediaFile(token) != nil, "失败保留源文件：\(label)")
        try? storage.deleteMedia(token)
    }
    T.throwsCode(.invalidArgument, "密钥长度错误") {
        _ = try CencDecryptor.parsePlan(planArgs(fixtures, "big", token: HGProtocol.newMediaToken()) { $0["key"] = "AAAA" })
    }
    T.throwsCode(.notFound, "源文件不存在") {
        let token = HGProtocol.newMediaToken()
        _ = try decryptor.decrypt(token: token, plan: try CencDecryptor.parsePlan(planArgs(fixtures, "big", token: token)), cancel: CancellationFlag())
    }
    let token = stage(fixtures, "big", into: storage)
    let flag = CancellationFlag()
    flag.cancel()
    T.throwsCode(.canceled, "取消标记生效") {
        _ = try decryptor.decrypt(token: token, plan: try CencDecryptor.parsePlan(planArgs(fixtures, "big", token: token)), cancel: flag)
    }
    T.check(storage.resolveMediaFile(token) != nil, "取消后保留源文件")
    T.check(!files(in: storage.episodesDirectory).contains { $0.hasSuffix(".tmp") }, "失败 / 取消无半成品残留")
}

// MARK: - 本机 HTTP 服务

struct HTTPResult {
    let status: Int
    let headers: [String: String]
    let body: Data
}

let httpSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 10
    return URLSession(configuration: configuration)
}()

func http(_ port: UInt16, _ path: String, method: String = "GET", headers: [String: String] = [:]) -> HTTPResult? {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
    request.httpMethod = method
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    let done = DispatchSemaphore(value: 0)
    var result: HTTPResult?
    httpSession.dataTask(with: request) { data, response, _ in
        if let http = response as? HTTPURLResponse {
            var fields: [String: String] = [:]
            for (key, value) in http.allHeaderFields { fields[(key as! String).lowercased()] = "\(value)" }
            result = HTTPResult(status: http.statusCode, headers: fields, body: data ?? Data())
        }
        done.signal()
    }.resume()
    _ = done.wait(timeout: .now() + 15)
    return result
}

/// 原始 TCP 客户端：逐段发送（可间隔），读取到对端关闭；返回状态码与完整响应文本。
func rawHTTP(_ port: UInt16, _ chunks: [Data], delayMs: UInt32 = 0) -> (status: Int, text: String) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else { return (-1, "") }
    for chunk in chunks {
        _ = chunk.withUnsafeBytes { send(fd, $0.baseAddress, chunk.count, 0) }
        if delayMs > 0 { usleep(delayMs * 1000) }
    }
    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let count = recv(fd, &buffer, buffer.count, 0)
        if count <= 0 { break }
        response.append(buffer, count: count)
    }
    let text = String(decoding: response, as: UTF8.self)
    let status = text.split(separator: " ", maxSplits: 2).dropFirst().first.flatMap { Int($0) } ?? -1
    return (status, text)
}

func testServer(_ root: URL) {
    T.begin("LocalLoopbackServer（127.0.0.1 真实 HTTP）")
    T.equal(ByteRange.parse(nil, size: 10), .none, "无 Range")
    T.equal(ByteRange.parse("bytes=0-4", size: 10), .range(0, 4), "a-b")
    T.equal(ByteRange.parse("bytes=5-", size: 10), .range(5, 9), "a-")
    T.equal(ByteRange.parse("bytes=-3", size: 10), .range(7, 9), "-n")
    T.equal(ByteRange.parse("bytes=-30", size: 10), .range(0, 9), "后缀大于长度")
    T.equal(ByteRange.parse("bytes=3-999999999999999999999", size: 10), .range(3, 9), "结尾溢出截断")
    T.equal(ByteRange.parse("bytes=10-", size: 10), .unsatisfiable, "起点越界")
    T.equal(ByteRange.parse("bytes=-0", size: 10), .unsatisfiable, "空后缀")
    T.equal(ByteRange.parse("bytes=0-", size: 0), .unsatisfiable, "空文件")
    T.equal(ByteRange.parse("bytes=5-1", size: 10), .none, "倒序忽略")
    T.equal(ByteRange.parse("bytes=0-1,3-4", size: 10), .none, "多段忽略")
    T.equal(ByteRange.parse("items=0-1", size: 10), .none, "非 bytes 单位忽略")
    T.check(LocalLoopbackServer.isLoopbackPeer(.hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: 1)), "对端 127.0.0.1")
    T.check(!LocalLoopbackServer.isLoopbackPeer(.hostPort(host: .ipv4(IPv4Address("127.0.0.2")!), port: 1)), "拒绝 127.0.0.2")
    T.check(!LocalLoopbackServer.isLoopbackPeer(.hostPort(host: .ipv6(.loopback), port: 1)), "拒绝 ::1")
    T.check(!LocalLoopbackServer.isLoopbackPeer(.hostPort(host: .ipv4(IPv4Address("192.168.1.2")!), port: 1)), "拒绝局域网")
    T.check(LoopbackRouter.constantTimeEquals("abc", "abc") && !LoopbackRouter.constantTimeEquals("abc", "abd")
            && !LoopbackRouter.constantTimeEquals("abc", "abcd") && !LoopbackRouter.constantTimeEquals("", "a"), "恒定时间比对")

    let assets = root.appendingPathComponent("web-assets", isDirectory: true)
    try! fm.createDirectory(at: assets, withIntermediateDirectories: true)
    var bodies: [String: Data] = [:]
    for (index, name) in ["index.html", "app.js", "app.css", "wasm_exec.js"].enumerated() {
        bodies[name] = Data("/* \(name) */ ".utf8) + pseudoRandom(1000 + index * 300_000, seed: UInt8(index))
        try! bodies[name]!.write(to: assets.appendingPathComponent(name))
    }
    bodies["openhongguo.wasm"] = Data([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]) + pseudoRandom(700_000, seed: 77)
    try! bodies["openhongguo.wasm"]!.write(to: assets.appendingPathComponent("openhongguo.wasm"))
    try! Data("secret".utf8).write(to: assets.appendingPathComponent("secret.txt"))
    try! fm.createSymbolicLink(atPath: assets.appendingPathComponent("boot.js").path, withDestinationPath: "/etc/hosts")

    let storage = makeStorage(root, "server")
    let media = pseudoRandom(1_000_003, seed: 42), token = HGProtocol.newMediaToken()
    try! media.write(to: try! storage.episodeURL(token))
    let persisted = HGProtocol.newMediaToken(), persistedBody = pseudoRandom(4321, seed: 5)
    try! persistedBody.write(to: try! storage.persistedURL(persisted))
    let empty = HGProtocol.newMediaToken()
    try! Data().write(to: try! storage.episodeURL(empty))

    let sid = HGBase64.url(try! CryptoService.random(length: 32))
    let server = LocalLoopbackServer(webAssetsDir: assets, sid: sid, storage: storage)
    let port: UInt16
    do { port = try server.start() } catch { T.check(false, "服务启动失败 \(error)"); return }
    T.check(port >= 1024, "随机高端口 \(port)")
    T.equal(server.origin, "http://127.0.0.1:\(port)", "origin")
    T.check(server.origin.range(of: HGProtocol.originPattern, options: .regularExpression) != nil, "origin 匹配 ORIGIN_PATTERN")

    let root200 = http(port, "/")
    T.equal(root200?.status, 200, "GET / 200")
    T.equal(root200?.body, bodies["index.html"], "GET / → index.html")
    T.equal(root200?.headers["content-type"], "text/html; charset=utf-8", "index.html 类型")
    T.equal(root200?.headers["cache-control"], "no-store", "Cache-Control: no-store")
    T.equal(root200?.headers["x-content-type-options"], "nosniff", "nosniff")
    for name in ["index.html", "app.js", "app.css", "wasm_exec.js"] {
        let result = http(port, "/\(name)?v=1")
        T.equal(result?.status, 200, "GET /\(name) 200")
        T.check(result?.body == bodies[name], "GET /\(name) 内容一致（\(bodies[name]!.count)B）")
    }
    T.equal(http(port, "/app.js")?.headers["content-type"], "text/javascript; charset=utf-8", "app.js 类型")
    T.equal(http(port, "/boot.js")?.status, 404, "符号链接资源 404")
    T.equal(http(port, "/secret.txt")?.status, 404, "非白名单静态文件 404")
    T.equal(http(port, "/web-assets/")?.status, 404, "无目录列表")
    let wasm = http(port, "/openhongguo.wasm?sid=\(sid)")
    T.equal(wasm?.status, 200, "wasm 正确 sid 200")
    T.equal(wasm?.headers["content-type"], "application/wasm", "wasm Content-Type")
    T.check(wasm?.body == bodies["openhongguo.wasm"], "wasm 内容一致")
    T.equal(http(port, "/openhongguo.wasm?sid=wrong_sid_0123456789")?.status, 403, "wasm 错 sid 403")
    T.equal(http(port, "/openhongguo.wasm")?.status, 403, "wasm 缺 sid 403")
    T.equal(http(port, "/openhongguo.wasm?sid=\(sid)&sid=\(sid)")?.status, 403, "wasm 重复 sid 403")

    let mediaPath = "/media/\(token)?sid=\(sid)"
    let full = http(port, mediaPath)
    T.equal(full?.status, 200, "media 无 Range 200")
    T.check(full?.body == media, "media 全量内容一致（1MB 分块背压流式）")
    T.equal(full?.headers["content-length"], "1000003", "media Content-Length")
    T.equal(full?.headers["accept-ranges"], "bytes", "Accept-Ranges")
    T.equal(full?.headers["content-type"], "video/mp4", "video/mp4")
    T.equal(full?.headers["cache-control"], "no-store", "media no-store")
    let head = http(port, mediaPath, method: "HEAD")
    T.equal(head?.status, 200, "HEAD 200")
    T.equal(head?.headers["content-length"], "1000003", "HEAD Content-Length")
    T.equal(head?.body.count, 0, "HEAD 无响应体")
    let ranges: [(String, Int, Int)] = [("bytes=100-199", 100, 199), ("bytes=0-0", 0, 0), ("bytes=-500", 1_000_003 - 500, 1_000_002),
                                        ("bytes=999000-", 999_000, 1_000_002), ("bytes=1000-600000", 1000, 600_000),
                                        ("bytes=262143-524288", 262_143, 524_288), ("bytes=5-99999999", 5, 1_000_002)]
    for (header, start, end) in ranges {
        let result = http(port, mediaPath, headers: ["Range": header])
        T.equal(result?.status, 206, "\(header) → 206")
        T.equal(result?.headers["content-range"], "bytes \(start)-\(end)/1000003", "\(header) Content-Range")
        T.equal(result?.headers["content-length"], String(end - start + 1), "\(header) Content-Length")
        T.check(result?.body == media.subdata(in: start..<(end + 1)), "\(header) 内容一致")
    }
    let headRange = http(port, mediaPath, method: "HEAD", headers: ["Range": "bytes=10-19"])
    T.equal(headRange?.status, 206, "HEAD + Range 206")
    T.equal(headRange?.body.count, 0, "HEAD + Range 无响应体")
    let unsatisfiable = http(port, mediaPath, headers: ["Range": "bytes=1000003-"])
    T.equal(unsatisfiable?.status, 416, "越界 Range 416")
    T.equal(unsatisfiable?.headers["content-range"], "bytes */1000003", "416 Content-Range")
    T.equal(http(port, "/media/\(empty)?sid=\(sid)", headers: ["Range": "bytes=0-"])?.status, 416, "空文件 Range 416")
    T.equal(http(port, "/media/\(empty)?sid=\(sid)")?.status, 200, "空文件无 Range 200")
    T.equal(http(port, mediaPath, headers: ["Range": "bytes=0-1,5-6"])?.body.count, 1_000_003, "多段 Range 退化为 200 全量")
    T.check(http(port, "/media/\(persisted)?sid=\(sid)")?.body == persistedBody, "已下载区（Application Support/media）可播放")
    T.equal(http(port, "/media/\(token)?sid=bad_sid_0123456789abc")?.status, 403, "media 错 sid 403")
    T.equal(http(port, "/media/\(token)")?.status, 403, "media 缺 sid 403")
    T.equal(http(port, "/media/\(HGProtocol.newMediaToken())?sid=\(sid)")?.status, 404, "media 不存在 404")
    T.equal(http(port, "/media/not-a-token.mp4?sid=\(sid)")?.status, 404, "media 非法令牌 404")
    T.equal(http(port, "/media/\(token.uppercased())?sid=\(sid)")?.status, 404, "media 大写令牌 404")
    T.equal(http(port, "/media/?sid=\(sid)")?.status, 404, "media 空令牌 404")
    T.equal(http(port, "/media/\(token)", method: "POST")?.status, 405, "POST 405")
    T.equal(http(port, "/media/x%2f..%2fstate.json?sid=\(sid)")?.status, 400, "编码斜杠 400")
    T.equal(http(port, "/media/x%5cstate.json?sid=\(sid)")?.status, 400, "编码反斜杠 400")

    let request = { (target: String, host: String) in Data("GET \(target) HTTP/1.1\r\nHost: \(host)\r\n\r\n".utf8) }
    let hostHeader = "127.0.0.1:\(port)"
    T.equal(rawHTTP(port, [request("/../index.html", hostHeader)]).status, 400, "原始 .. 400")
    T.equal(rawHTTP(port, [request("/media/../index.html?sid=\(sid)", hostHeader)]).status, 400, "media/.. 400")
    T.equal(rawHTTP(port, [request("/%2e%2e/index.html", hostHeader)]).status, 400, "编码点号 400")
    T.equal(rawHTTP(port, [request("//etc/passwd", hostHeader)]).status, 400, "双斜杠 400")
    T.equal(rawHTTP(port, [request("http://127.0.0.1/index.html", hostHeader)]).status, 400, "绝对形式目标 400")
    T.equal(rawHTTP(port, [request("/app.js", "evil.example:80")]).status, 403, "Host 不符 403（防 DNS 重绑定）")
    T.equal(rawHTTP(port, [Data("GET /app.js HTTP/1.1\r\nHost: \(hostHeader)\r\nHost: x\r\n\r\n".utf8)]).status, 400, "重复 Host 400")
    T.equal(rawHTTP(port, [Data("GARBAGE\r\n\r\n".utf8)]).status, 400, "畸形请求行 400")
    let huge = Data("GET /app.js HTTP/1.1\r\nX-Pad: \(String(repeating: "a", count: 17_000))".utf8)
    T.equal(rawHTTP(port, [huge]).status, 431, "超长请求头 431")
    let split = request("/media/\(token)?sid=\(sid)", hostHeader).dropLast(2) + Data("Range: bytes=0-9\r\n\r\n".utf8)
    let pieces = stride(from: 0, to: split.count, by: 7).map { Data(split[split.startIndex + $0..<min(split.startIndex + $0 + 7, split.endIndex)]) }
    let reassembled = rawHTTP(port, pieces, delayMs: 2)
    T.equal(reassembled.status, 206, "TCP 拆包（7 字节一段）正确重组")
    T.check(reassembled.text.contains("Content-Range: bytes 0-9/1000003"), "拆包请求 Range 生效")

    // 并发：多个大响应同时流式发送。
    let group = DispatchGroup()
    let lock = NSLock()
    var ok = 0
    for _ in 0..<6 {
        group.enter()
        DispatchQueue.global().async {
            if http(port, mediaPath)?.body == media { lock.lock(); ok += 1; lock.unlock() }
            group.leave()
        }
    }
    _ = group.wait(timeout: .now() + 30)
    T.equal(ok, 6, "6 路并发全量流式一致")

    // 防端口劫持：监听不复用端点，其他进程即使设置 SO_REUSEADDR + SO_REUSEPORT 也无法绑定同一端口。
    let intruder = socket(AF_INET, SOCK_STREAM, 0)
    var on: Int32 = 1
    setsockopt(intruder, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(intruder, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
    let hijack = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(intruder, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    let hijackErrno = errno
    close(intruder)
    T.check(hijack != 0 && hijackErrno == EADDRINUSE, "SO_REUSEPORT 抢占同端口被拒（EADDRINUSE）")

    let alive = try? server.ensureRunning()
    T.equal(alive?.port, port, "ensureRunning 存活不变")
    T.equal(alive?.changed, false, "ensureRunning 存活未变更")
    server.stop()
    T.check(!server.isRunning, "stop 后不再运行")
    let started = Date()
    let rebound = try? server.ensureRunning()
    T.check(Date().timeIntervalSince(started) < 2 * LocalLoopbackServer.startTimeout + 1, "恢复耗时有上界")
    if let rebound {
        T.check(server.isRunning, "失效后恢复监听")
        T.equal(rebound.changed, rebound.port != port, "端口变化时 changed=true（调用方须重载页面）")
        T.equal(http(rebound.port, "/app.js")?.status, 200, "恢复后在（可能更换的）端口继续服务")
        T.equal(server.origin, "http://127.0.0.1:\(rebound.port)", "origin 跟随新端口")
    } else {
        T.check(false, "ensureRunning 恢复失败")
    }
    server.stop()
}

// MARK: - BridgeDispatcher

final class StubURLProtocol: URLProtocol {
    static var mediaBody = pseudoRandom(600_000, seed: 21)
    static let gzipPlain = Data(String(repeating: "{\"红果\":\"gzip 明文\"}", count: 300).utf8)
    static let gzipBody = try! CryptoService.gzip(gzipPlain)
    static let gzipHuge = try! CryptoService.gzip(Data(count: 2_000_000))
    /// 真实 identity 字节：恰以 1f 8b 开头的二进制明文，绝不能被误当 gzip 解压。
    static let identityBody = Data([0x1f, 0x8b]) + pseudoRandom(5000, seed: 31)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        } else if let data = request.httpBody {
            body = data
        }
        let echo = ["X-Echo-Method": request.httpMethod ?? "", "X-Echo-Cookie": request.value(forHTTPHeaderField: "Cookie") ?? "",
                    "X-Echo-Authorization": request.value(forHTTPHeaderField: "Authorization") ?? ""]
        switch host {
        case "hang.example.com":
            return // 永不响应，等待取消
        case "media.example.com":
            reply(200, ["Content-Length": String(Self.mediaBody.count)], Self.mediaBody, chunked: true)
        case "media404.example.com":
            reply(404, [:], Data("missing".utf8))
        case "huge.example.com":
            reply(200, ["Content-Length": String(HGProtocol.Limits.mediaBytes + 1)], Data(count: 10))
        case "redirect.example.com":
            reply(302, ["Location": "https://next.example.com/"], Data())
        case "slow-media.example.com":
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
                self.reply(200, ["Content-Length": "4096"], pseudoRandom(4096, seed: 8))
            }
        case "gzip.example.com":
            // URLProtocol 替身不会被 URLSession 透明解压：正文是真实 gzip 字节，模拟「对端声明 gzip 但未被解压」。
            reply(200, ["Content-Encoding": "gzip", "Content-Length": String(Self.gzipBody.count), "Content-Type": "application/json"], Self.gzipBody)
        case "gzip-huge.example.com":
            reply(200, ["Content-Encoding": "gzip"], Self.gzipHuge)
        case "identity.example.com":
            reply(200, ["Content-Encoding": "identity", "Content-Length": String(Self.identityBody.count)], Self.identityBody)
        case "custom-encoding.example.com":
            reply(200, ["Content-Encoding": "x-hongguo-custom", "Content-Length": String(Self.gzipBody.count)], Self.gzipBody)
        default:
            reply(200, echo.merging(["Content-Type": "application/json", "Content-Encoding": "gzip", "Content-Length": String(body.count),
                                     "Set-Cookie": "a=1; Path=/, b=2; Expires=Wed, 06 Dec 2026 10:00:00 GMT; HttpOnly"]) { $1 }, body)
        }
    }

    fileprivate func reply(_ status: Int, _ headers: [String: String], _ body: Data, chunked: Bool = false) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if chunked {
            var offset = 0
            while offset < body.count {
                let end = min(offset + 65536, body.count)
                client?.urlProtocol(self, didLoad: body.subdata(in: offset..<end))
                offset = end
            }
        } else if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

func testNetworkGzipOverHTTP(_ root: URL) {
    T.begin("真实 HTTP gzip → URLSession → NetworkService")
    let parameters = NWParameters.tcp
    parameters.acceptLocalOnly = true
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    guard let listener = try? NWListener(using: parameters) else { T.check(false, "创建回环 HTTP 测试服务器"); return }
    defer { listener.cancel() }
    let queue = DispatchQueue(label: "test.http.gzip")
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { state in
        switch state {
        case .ready, .failed, .waiting: ready.signal()
        default: break
        }
    }
    let compressed = StubURLProtocol.gzipBody
    let response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: \(compressed.count)\r\nConnection: close\r\n\r\n".utf8) + compressed
    listener.newConnectionHandler = { connection in
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
            guard data?.isEmpty == false else { connection.cancel(); return }
            connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }
    listener.start(queue: queue)
    guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port else { T.check(false, "回环 HTTP 测试服务器就绪"); return }

    let network = NetworkService(storage: makeStorage(root, "wire-gzip"))
    defer { network.invalidate() }
    // 测试专用回环地址，直接构造请求；生产 JS 请求仍须经过 HostGuard 的公网 HTTPS 校验。
    let decision = HostGuard.Decision(url: URL(string: "http://127.0.0.1:\(port.rawValue)/gzip")!, host: "127.0.0.1", tier: .anonymous, method: "GET")
    let request = NetworkRequest(id: 1, decision: decision, headers: [:], timeoutMs: 5000, body: nil, media: false, maxBytes: 1_000_000)
    let recorder = Recorder()
    network.start(request) { result in
        recorder.bridgeRespond(id: request.id, json: BridgeDispatcher.encodeAsync(result), docId: "wire-gzip-test-document")
    }
    let result = recorder.wait(request.id, timeout: 8)
    guard let status = result?["status"] as? Int else {
        T.check(false, "未收到真实 HTTP gzip 响应（\(result?["code"] as? String ?? "无回调")）")
        return
    }
    T.equal(status, 200, "HTTP gzip 状态")
    T.equal(result.flatMap { HGBase64.decode($0["body"] as? String ?? "") }, StubURLProtocol.gzipPlain, "服务器确实发送 gzip，桥返回解压后的字节")
    let headers = result?["headers"] as? [String: Any]
    let length = headers?["content-length"] as? String
    T.check(headers != nil && headers?["content-encoding"] == nil && (length == nil || length == String(StubURLProtocol.gzipPlain.count)),
            "真实 gzip 解压后没有旧编码和长度头")
}

final class Recorder: BridgeResponder, BridgeUIDelegate {
    private let condition = NSCondition()
    private var responses: [Int: String] = [:]
    private(set) var progress: [Int: [(Int64, Int64)]] = [:]
    private(set) var docIds: [Int: String] = [:]
    var awake: [Bool] = []
    var logins = 0
    var loginOpens = true
    var external: [URL] = []

    func bridgeRespond(id: Int, json: String, docId: String) {
        condition.lock()
        if responses[id] != nil { print("  ✗ 重复回调 id=\(id)"); T.failed += 1 }
        responses[id] = json
        docIds[id] = docId
        condition.broadcast()
        condition.unlock()
    }

    func bridgeProgress(id: Int, received: Int64, total: Int64, docId: String) {
        condition.lock()
        progress[id, default: []].append((received, total))
        condition.unlock()
    }

    func bridgeOpenAccountLogin() -> Bool { logins += 1; return loginOpens }
    func bridgeSetAwake(_ enabled: Bool) { awake.append(enabled) }
    func bridgeOpenExternalURL(_ url: URL, completion: @escaping (Bool) -> Void) { external.append(url); completion(true) }

    func wait(_ id: Int, timeout: TimeInterval = 20) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while responses[id] == nil { if !condition.wait(until: deadline) { return nil } }
        return parseJSON(responses[id]!)
    }

    func has(_ id: Int) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return responses[id] != nil
    }

    func progressCount(_ id: Int) -> Int {
        condition.lock(); defer { condition.unlock() }
        return progress[id]?.count ?? 0
    }
}

func sync(_ dispatcher: BridgeDispatcher, _ message: [String: Any]) -> [String: Any] {
    var payload = message
    if payload["v"] == nil { payload["v"] = 1 }
    let json = String(data: try! JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!
    return parseJSON(dispatcher.handleSync(json))
}

func expectOK(_ reply: [String: Any], _ name: String, line: Int = #line) -> Any? {
    T.equal(reply["ok"] as? Bool, true, "\(name) ok", line: line)
    if reply["ok"] as? Bool != true { print("      \(reply)") }
    return reply["data"]
}

func expectFail(_ reply: [String: Any], _ code: HGErrorCode, _ name: String, line: Int = #line) {
    T.equal(reply["ok"] as? Bool, false, "\(name) ok=false", line: line)
    T.equal(reply["code"] as? String, code.rawValue, "\(name) code", line: line)
    T.check((reply["error"] as? String)?.isEmpty == false, "\(name) 有中文原因", line: line)
}

func makeDispatcher(_ root: URL, _ name: String) -> BridgeDispatcher {
    let storage = makeStorage(root, name)
    let network = NetworkService(storage: storage) { $0.protocolClasses = [StubURLProtocol.self] + ($0.protocolClasses ?? []) }
    return BridgeDispatcher(storage: storage, network: network, sealer: KeychainSealer(store: InMemorySealKeyStore()))
}

func testBridgeSync(_ fixtures: URL, _ root: URL) {
    T.begin("BridgeDispatcher 同步原语 JSON 往返")
    let d = makeDispatcher(root, "bridge-sync")
    var covered = Set<String>()
    let call = { (op: String, args: [String: Any]) -> [String: Any] in covered.insert(op); return sync(d, args.merging(["op": op]) { $1 }) }

    T.check(expectOK(call("readState", [:]), "readState 空") is NSNull, "readState 不存在 → null")
    T.check(expectOK(call("writeState", ["data": "{\"x\":[1,2]}"]), "writeState") is NSNull, "writeState → null")
    T.equal(expectOK(call("readState", [:]), "readState") as? String, "{\"x\":[1,2]}", "readState 原文")
    expectFail(call("writeState", ["data": "nope"]), .invalidArgument, "writeState 非 JSON")
    expectFail(call("writeState", [:]), .invalidArgument, "writeState 缺 data")

    T.check(expectOK(call("readPrivate", ["name": "account.session"]), "readPrivate 空") is NSNull, "readPrivate 不存在 → null")
    _ = expectOK(call("writePrivate", ["name": "account.session", "data": "AAEC/w=="]), "writePrivate")
    T.equal(expectOK(call("readPrivate", ["name": "account.session"]), "readPrivate") as? String, "AAEC/w==", "readPrivate base64")
    expectFail(call("writePrivate", ["name": "../x", "data": "AA=="]), .invalidArgument, "writePrivate 越权")
    expectFail(call("writePrivate", ["name": "account.session", "data": "A A="]), .invalidArgument, "writePrivate 非法 base64")
    expectFail(call("readPrivate", ["name": "nope"]), .invalidArgument, "readPrivate 越权")
    _ = expectOK(call("deletePrivate", ["name": "account.session"]), "deletePrivate")
    _ = expectOK(call("deletePrivate", ["name": "account.session"]), "deletePrivate 重复")
    T.check(expectOK(call("readPrivate", ["name": "account.session"]), "readPrivate 删除后") is NSNull, "删除后 null")

    T.equal(expectOK(call("secureStorageAvailable", [:]), "secureStorageAvailable") as? Bool, true, "secureStorageAvailable → true")
    let sealed = expectOK(call("seal", ["data": "会话🍉"]), "seal") as? String ?? ""
    T.check(HGBase64.decode(sealed) != nil, "seal 返回标准 base64")
    T.equal(expectOK(call("unseal", ["data": sealed]), "unseal") as? String, "会话🍉", "unseal 往返")
    var raw = HGBase64.decode(sealed) ?? Data(count: 40)
    raw[raw.count - 2] ^= 0x55
    expectFail(call("unseal", ["data": HGBase64.encode(raw)]), .sealFailed, "unseal 篡改")
    expectFail(call("unseal", ["data": "@@@"]), .sealFailed, "unseal 非法 base64")

    T.equal(HGBase64.decode(expectOK(call("random", ["length": 24]), "random") as? String ?? "")?.count, 24, "random 24 字节")
    expectFail(call("random", ["length": 0]), .invalidArgument, "random 0")
    expectFail(call("random", ["length": 1025]), .invalidArgument, "random 1025")
    expectFail(call("random", ["length": true]), .invalidArgument, "random 布尔")
    expectFail(call("random", ["length": 1.5]), .invalidArgument, "random 小数")

    let vectors = loadJSON(fixtures.appendingPathComponent("vectors.json")) as! [String: Any]
    let digest = (vectors["digests"] as! [[String: String]]).last!
    T.equal(expectOK(call("digest", ["algorithm": digest["algorithm"]!, "data": digest["input"]!]), "digest") as? String, digest["output"], "digest 与 Node 一致")
    expectFail(call("digest", ["algorithm": "sha1", "data": ""]), .invalidArgument, "digest 未知算法")
    for item in (vectors["ciphers"] as! [[String: Any]]).filter({ ($0["label"] as! String).hasSuffix("/100/normal") || ($0["label"] as! String).hasSuffix("/1000/none") }) {
        var args = item
        args.removeValue(forKey: "output"); args.removeValue(forKey: "label"); args["data"] = item["input"]; args.removeValue(forKey: "input")
        args["decrypt"] = false
        T.equal(expectOK(call("crypt", args), "crypt 加密") as? String, item["output"] as? String, "crypt \(item["label"]!) 加密")
        args["decrypt"] = true; args["data"] = item["output"]
        T.equal(expectOK(call("crypt", args), "crypt 解密") as? String, item["input"] as? String, "crypt \(item["label"]!) 解密")
    }
    expectFail(call("crypt", ["algorithm": "aes-128-cbc", "key": "AAAA", "iv": "", "data": ""]), .invalidArgument, "crypt 密钥长度")

    let gz = expectOK(call("gzip", ["data": HGBase64.encode(Data("hello hello hello".utf8))]), "gzip") as? String ?? ""
    T.equal(expectOK(call("gunzip", ["data": gz, "maxOutputLength": 100]), "gunzip") as? String, HGBase64.encode(Data("hello hello hello".utf8)), "gzip/gunzip 往返")
    expectFail(call("gunzip", ["data": gz, "maxOutputLength": 5]), .limitExceeded, "gunzip LIMIT_EXCEEDED")
    expectFail(call("gunzip", ["data": (vectors["gzip"] as! [String: String])["bomb"]!, "maxOutputLength": HGProtocol.Limits.gzipBytes]), .limitExceeded, "gunzip 炸弹")
    expectFail(call("gunzip", ["data": gz, "maxOutputLength": 0]), .invalidArgument, "gunzip 上限 0")

    let token = HGProtocol.newMediaToken()
    try! Data(count: 777).write(to: try! d.storage.episodeURL(token))
    T.equal(expectOK(call("mediaSize", ["token": token]), "mediaSize") as? Int, 777, "mediaSize")
    T.equal(expectOK(call("mediaSize", ["token": HGProtocol.newMediaToken()]), "mediaSize 0") as? Int, 0, "mediaSize 不存在 0")
    expectFail(call("mediaSize", ["token": "../../state.json"]), .invalidArgument, "mediaSize 非法令牌")
    _ = expectOK(call("persistMedia", ["token": token]), "persistMedia")
    T.check(fm.fileExists(atPath: try! d.storage.persistedURL(token).path), "persistMedia 移入 Application Support/media")
    expectFail(call("persistMedia", ["token": HGProtocol.newMediaToken()]), .notFound, "persistMedia 不存在 ENOENT")
    let cached = HGProtocol.newMediaToken()
    try! Data(count: 300).write(to: try! d.storage.episodeURL(cached))
    let cleared = expectOK(call("clearMedia", [:]), "clearMedia") as? [String: Any]
    T.equal(cleared?["files"] as? Int, 1, "clearMedia files")
    T.equal(cleared?["bytes"] as? Int, 300, "clearMedia bytes")
    _ = expectOK(call("deleteMedia", ["token": token]), "deleteMedia")
    _ = expectOK(call("deleteMedia", ["token": token]), "deleteMedia 幂等")
    T.equal(expectOK(call("mediaSize", ["token": token]), "mediaSize 删除后") as? Int, 0, "deleteMedia 后为 0")

    T.equal(covered, Set(BridgeDispatcher.syncOps), "17 个 SYNC_OPS 全部覆盖")
    expectFail(sync(d, ["op": "request"]), .unknownOp, "异步 op 不得走同步通道")
    expectFail(sync(d, ["op": "rm -rf"]), .unknownOp, "未知 op")
    expectFail(sync(d, ["op": "readState", "v": 2]), .protocolMismatch, "协议版本不符")
    expectFail(sync(d, ["op": "readState", "v": "1"]), .protocolMismatch, "协议版本类型不符")
    expectFail(parseJSON(d.handleSync("not json")), .invalidArgument, "非 JSON")
    expectFail(parseJSON(d.handleSync("[1,2]")), .invalidArgument, "非对象")
}

func testBridgeAsync(_ fixtures: URL, _ root: URL) {
    T.begin("BridgeDispatcher 异步能力 / 取消联动")
    let d = makeDispatcher(root, "bridge-async")
    let r = Recorder()
    let doc = "DocumentAlpha_0123456789"
    d.beginDocument(doc)
    var nextId = 100
    func post(_ op: String, _ args: [String: Any] = [:], id: Bool = true) -> Int {
        nextId += 1
        var message: [String: Any] = ["v": 1, "op": op, "docId": doc]
        if id { message["id"] = nextId }
        d.handleAsync(message.merging(args) { $1 } as NSDictionary, ui: r, responder: r)
        return nextId
    }

    let api = r.wait(post("request", ["url": "https://api.fqnovel.com/v1?x=1", "method": "POST", "body": "aGVsbG8=", "timeout": 5000,
                                       "headers": ["Cookie": "sessionid=abc", "Content-Type": "application/json"], "media": false, "maxBytes": 1000]))
    T.equal(api?["status"] as? Int, 200, "request API status")
    T.equal(api?["body"] as? String, "aGVsbG8=", "request 请求体 / 响应体 base64 往返")
    let headers = api?["headers"] as? [String: Any] ?? [:]
    T.equal(headers["x-echo-method"] as? String, "POST", "方法透传，头名小写")
    T.equal(headers["x-echo-cookie"] as? String, "sessionid=abc", "白名单主机保留 Cookie")
    T.equal(headers["set-cookie"] as? [String], ["a=1; Path=/", "b=2; Expires=Wed, 06 Dec 2026 10:00:00 GMT; HttpOnly"], "set-cookie 数组且保留 Expires 逗号")
    T.check(headers["content-encoding"] == nil && headers["content-length"] == nil, "删除 content-encoding / content-length")
    T.equal(api?["url"] as? String, "https://api.fqnovel.com/v1?x=1", "返回最终 url")

    let anon = r.wait(post("request", ["url": "https://share.example.com/s/1", "method": "GET", "headers": ["Cookie": "x=1", "Authorization": "t"]]))
    T.equal((anon?["headers"] as? [String: Any])?["x-echo-cookie"] as? String, "", "匿名主机剥离 Cookie")
    T.equal((anon?["headers"] as? [String: Any])?["x-echo-authorization"] as? String, "", "匿名主机剥离 Authorization")
    let redirect = r.wait(post("request", ["url": "https://redirect.example.com/", "method": "GET"]))
    T.equal(redirect?["status"] as? Int, 302, "3xx 原样返回")
    T.equal((redirect?["headers"] as? [String: Any])?["location"] as? String, "https://next.example.com/", "location 原样返回")
    T.equal(r.wait(post("request", ["url": "https://share.example.com/", "method": "POST", "body": "aGk="]))?["code"] as? String, "SECURITY_BLOCKED", "匿名 POST 拦截")
    T.equal(r.wait(post("request", ["url": "http://api.fqnovel.com/", "method": "GET"]))?["code"] as? String, "SECURITY_BLOCKED", "http 拦截")
    T.equal(r.wait(post("request", ["url": "https://192.168.1.1/", "method": "GET"]))?["code"] as? String, "SECURITY_BLOCKED", "内网 IP 拦截")

    let mediaId = post("request", ["url": "https://media.example.com/v.mp4", "method": "GET", "media": true, "maxBytes": 10_000_000])
    let media = r.wait(mediaId)
    T.equal(media?["status"] as? Int, 200, "media status")
    T.equal(media?["bytes"] as? Int, StubURLProtocol.mediaBody.count, "media bytes")
    if let token = media?["token"] as? String {
        T.check(HGProtocol.isMediaToken(token), "media 令牌合法")
        T.equal(try? Data(contentsOf: d.storage.episodeURL(token)), StubURLProtocol.mediaBody, "media 流式落盘内容一致")
    } else {
        T.check(false, "media 未返回令牌")
    }
    T.check(r.progressCount(mediaId) >= 1, "media 进度回调")
    let missing = r.wait(post("request", ["url": "https://media404.example.com/v.mp4", "media": true]))
    T.equal(missing?["status"] as? Int, 404, "media 非 2xx status")
    T.check(missing?["token"] is NSNull && missing?["bytes"] as? Int == 0, "media 非 2xx 不落盘")
    T.equal(r.wait(post("request", ["url": "https://huge.example.com/v.mp4", "media": true]))?["code"] as? String, "MEDIA_TOO_LARGE", "media 超限")

    // 响应正文定稿：真实 gzip 字节原生解压；真实 identity 字节（恰以 1f 8b 开头）原样；未知编码保留头与字节。
    let gz = r.wait(post("request", ["url": "https://gzip.example.com/a", "maxBytes": 1_000_000]))
    T.equal(gz.flatMap { HGBase64.decode($0["body"] as? String ?? "") }, StubURLProtocol.gzipPlain, "gzip 字节由原生解压为明文")
    T.check((gz?["headers"] as? [String: Any])?["content-encoding"] == nil, "已解压后删除 content-encoding")
    T.check((gz?["headers"] as? [String: Any])?["content-length"] == nil, "已解压后删除 content-length")
    let identity = r.wait(post("request", ["url": "https://identity.example.com/a", "maxBytes": 1_000_000]))
    T.equal(identity.flatMap { HGBase64.decode($0["body"] as? String ?? "") }, StubURLProtocol.identityBody, "identity 字节原样（不误解压 1f 8b 开头的明文）")
    T.check((identity?["headers"] as? [String: Any])?["content-encoding"] == nil, "identity 删除 content-encoding")
    let custom = r.wait(post("request", ["url": "https://custom-encoding.example.com/a", "maxBytes": 1_000_000]))
    T.equal(custom.flatMap { HGBase64.decode($0["body"] as? String ?? "") }, StubURLProtocol.gzipBody, "未知编码保留原始字节")
    T.equal((custom?["headers"] as? [String: Any])?["content-encoding"] as? String, "x-hongguo-custom", "未知编码保留 content-encoding")
    T.equal(r.wait(post("request", ["url": "https://gzip-huge.example.com/a", "maxBytes": 100_000]))?["code"] as? String, "LIMIT_EXCEEDED",
            "解压结果超过 maxBytes → LIMIT_EXCEEDED")
    T.check(!files(in: d.storage.episodesDirectory).contains { $0.hasSuffix(".tmp") }, "下载失败无半成品")

    let hang = post("request", ["url": "https://hang.example.com/", "method": "GET", "timeout": 60000])
    Thread.sleep(forTimeInterval: 0.2)
    T.check(!r.has(hang), "挂起请求尚未回调")
    _ = post("cancel", ["target": hang], id: false)
    T.equal(r.wait(hang, timeout: 5)?["code"] as? String, "ERR_CANCELED", "cancel 中断网络请求 → ERR_CANCELED")

    // 解密：先正常完成一个，再排队两个大任务并立即取消。
    let small = stage(fixtures, "cenc-moov-first", into: d.storage)
    var plan = loadJSON(fixtures.appendingPathComponent("cenc-moov-first.plan.json")) as! [String: Any]
    plan["token"] = small
    let decrypted = r.wait(post("decryptMediaFile", plan))
    let expected = try! Data(contentsOf: fixtures.appendingPathComponent("cenc-moov-first.expected.mp4"))
    T.equal(decrypted?["bytes"] as? Int, expected.count, "decryptMediaFile bytes")
    if let token = decrypted?["token"] as? String {
        T.check((try? Data(contentsOf: d.storage.episodeURL(token))) == expected, "decryptMediaFile 输出与桌面一致")
    } else {
        T.check(false, "decryptMediaFile 未返回令牌 \(String(describing: decrypted))")
    }
    // 构造约 48MB 的大计划：单个跨窗口大样本，保证取消时仍在处理。
    func bigJob() -> (Int, String) {
        let token = HGProtocol.newMediaToken(), size = 48 * 1024 * 1024
        let url = try! d.storage.episodeURL(token)
        fm.createFile(atPath: url.path, contents: nil)
        let handle = try! FileHandle(forWritingTo: url)
        handle.write(Data([0, 0, 0, 16, 0x66, 0x74, 0x79, 0x70]) + Data(count: 8))
        try! handle.truncate(atOffset: UInt64(size))
        try! handle.close()
        let id = post("decryptMediaFile", ["token": token, "key": HGBase64.encode(Data(count: 16)), "jobs": [[16, size - 16 - 64, "AAAAAAAAAAA="]],
                                           "newMoov": "", "moovOff": size - 64, "moovSize": 64, "end": size])
        return (id, token)
    }
    let first = bigJob(), second = bigJob()
    _ = post("cancel", ["target": first.0], id: false)
    _ = post("cancel", ["target": second.0], id: false)
    T.equal(r.wait(first.0)?["code"] as? String, "ERR_CANCELED", "cancel 中断进行中的解密")
    T.equal(r.wait(second.0)?["code"] as? String, "ERR_CANCELED", "cancel 中断排队中的解密")
    T.check(d.storage.resolveMediaFile(first.1) != nil && d.storage.resolveMediaFile(second.1) != nil, "取消后保留源文件")
    T.check(!files(in: d.storage.episodesDirectory).contains { $0.hasSuffix(".tmp") }, "取消后无解密半成品")
    T.equal(d.activeDecrypts, 0, "解密任务表清空")
    var badPlan = plan
    badPlan["token"] = stage(fixtures, "cenc-mdat-first", into: d.storage)
    badPlan["end"] = 999_999_999
    T.equal(r.wait(post("decryptMediaFile", badPlan))?["code"] as? String, "INVALID_PLAN", "decryptMediaFile 越界计划")
    badPlan["token"] = "../evil.mp4"
    T.equal(r.wait(post("decryptMediaFile", badPlan))?["code"] as? String, "INVALID_ARGUMENT", "decryptMediaFile 非法令牌")

    T.equal(r.wait(post("openAccountLogin"))?["opened"] as? Bool, true, "openAccountLogin → opened:true")
    r.loginOpens = false
    T.equal(r.wait(post("openAccountLogin"))?["opened"] as? Bool, false, "宿主未能弹出登录页 → opened:false")
    r.loginOpens = true
    T.equal(r.logins, 2, "每次都询问宿主")
    _ = post("awake", ["enabled": true], id: false)
    _ = post("awake", ["enabled": false], id: false)
    _ = post("awake", ["enabled": "yes"], id: false)
    T.equal(r.awake, [true, false], "awake 单向且只接受布尔")
    T.equal(r.wait(post("openExternalUrl", ["url": "https://github.com/hongguo"]))?["opened"] as? Bool, true, "openExternalUrl https")
    T.equal(r.wait(post("openExternalUrl", ["url": "http://github.com/"]))?["code"] as? String, "SECURITY_BLOCKED", "openExternalUrl http 拦截")
    T.equal(r.wait(post("openExternalUrl", ["url": "https://localhost/"]))?["code"] as? String, "SECURITY_BLOCKED", "openExternalUrl localhost 拦截")
    T.equal(r.external.map(\.absoluteString), ["https://github.com/hongguo"], "仅放行公网 https")
    T.equal(r.wait(post("format-disk"))?["code"] as? String, "UNKNOWN_OP", "未知异步 op")
    T.equal(r.wait(post("readState"))?["code"] as? String, "UNKNOWN_OP", "同步 op 不得走异步通道")
    nextId += 1
    d.handleAsync(["v": 9, "op": "request", "id": nextId, "docId": doc] as NSDictionary, ui: r, responder: r)
    T.equal(r.wait(nextId)?["code"] as? String, "PROTOCOL_MISMATCH", "异步协议版本不符")
    let noId = post("request", ["url": "https://api.fqnovel.com/"], id: false)
    Thread.sleep(forTimeInterval: 0.3)
    T.check(!r.has(noId), "缺 id 的请求被忽略")
    d.handleAsync("garbage", ui: r, responder: r)
    T.check(true, "非字典消息被忽略")
    nextId += 1
    d.handleAsync(["v": 1, "op": "openAccountLogin", "id": nextId] as NSDictionary, ui: r, responder: r)
    nextId += 1
    d.handleAsync(["v": 1, "op": "openAccountLogin", "id": nextId, "docId": "OtherDocument_0123456789"] as NSDictionary, ui: r, responder: r)
    Thread.sleep(forTimeInterval: 0.1)
    T.check(!r.has(nextId) && !r.has(nextId - 1), "缺 docId 或非活动 docId 的消息被丢弃")
    T.check(Set(r.docIds.values) == [doc], "全部回调携带所属 docId")
}

/// 页面重载 / WebContent 恢复 / 端口变更：新旧文档同号请求互不串扰，旧文档在途任务取消，迟到落盘文件清理。
func testDocumentGenerations(_ fixtures: URL, _ root: URL) {
    T.begin("BridgeDispatcher 文档代次隔离（docId）")
    let d = makeDispatcher(root, "bridge-docs")
    let r = Recorder()
    let old = "DocumentOld_0123456789ab", new = "DocumentNew_0123456789ab"
    func post(_ docId: String, _ id: Int, _ op: String, _ args: [String: Any]) {
        d.handleAsync(["v": 1, "op": op, "id": id, "docId": docId].merging(args) { $1 } as NSDictionary, ui: r, responder: r)
    }
    d.beginDocument(old)
    post(old, 1, "request", ["url": "https://hang.example.com/", "timeout": 60000])
    post(old, 2, "request", ["url": "https://slow-media.example.com/v.mp4", "media": true])
    // id=3：约 48MB 的大解密占住串行解密队列；id=4：排在其后的小解密。切换代次时两者都必须被取消。
    let size = 48 * 1024 * 1024, bigToken = HGProtocol.newMediaToken()
    let bigURL = try! d.storage.episodeURL(bigToken)
    fm.createFile(atPath: bigURL.path, contents: Data([0, 0, 0, 16, 0x66, 0x74, 0x79, 0x70]) + Data(count: 8))
    let handle = try! FileHandle(forWritingTo: bigURL)
    try! handle.truncate(atOffset: UInt64(size))
    try! handle.close()
    post(old, 3, "decryptMediaFile", ["token": bigToken, "key": HGBase64.encode(Data(count: 16)), "jobs": [[16, size - 80, "AAAAAAAAAAA="]],
                                      "newMoov": "", "moovOff": size - 64, "moovSize": 64, "end": size])
    let token = stage(fixtures, "cenc-moov-first", into: d.storage)
    var plan = loadJSON(fixtures.appendingPathComponent("cenc-moov-first.plan.json")) as! [String: Any]
    plan["token"] = token
    post(old, 4, "decryptMediaFile", plan)
    let before = Set(files(in: d.storage.episodesDirectory))

    d.beginDocument(new) // 等价于宿主在主帧重载 / 进程恢复 / 端口变更时切换代次
    T.equal(d.activeDocId, new, "活动 docId 切换")
    post(new, 1, "request", ["url": "https://api.fqnovel.com/echo", "method": "POST", "body": "bmV3"])
    let fresh = r.wait(1)
    T.equal(fresh?["body"] as? String, "bmV3", "新文档同号 id=1 正常完成（内部编号不冲突）")
    T.equal(r.docIds[1], new, "回调属于新文档")
    Thread.sleep(forTimeInterval: 0.8) // 等旧文档的慢速媒体 / 解密 / 取消全部落定
    T.check(!r.has(2) && !r.has(3) && !r.has(4), "旧文档的迟到结果一律丢弃")
    T.equal(d.activeTasks, 0, "旧文档在途任务全部取消并出表")
    let after = Set(files(in: d.storage.episodesDirectory))
    T.check(after.subtracting(before).isEmpty, "旧文档迟到的新落盘媒体被删除（无孤儿文件）")
    T.check(!after.contains { $0.hasSuffix(".tmp") }, "无半成品残留")
    // 取消与完成竞态：旧文档的成功结果在换代后才到达 → 不回调，且其中的新落盘媒体被删除。
    let orphan = HGProtocol.newMediaToken()
    try! Data(count: 128).write(to: try! d.storage.episodeURL(orphan))
    d.deliver(.success(["status": 200, "bytes": 128, "token": orphan]), id: 7, docId: old, responder: r)
    T.check(!r.has(7), "迟到成功结果不回调")
    T.check(d.storage.resolveMediaFile(orphan) == nil, "迟到成功结果的落盘媒体被删除")
    let kept = HGProtocol.newMediaToken()
    try! Data(count: 16).write(to: try! d.storage.episodeURL(kept))
    d.deliver(.success(["token": kept, "bytes": 16]), id: 8, docId: new, responder: r)
    T.check(r.has(8) && d.storage.resolveMediaFile(kept) != nil, "活动文档的结果照常交付且不删文件")
    post(old, 9, "openAccountLogin", [:])
    Thread.sleep(forTimeInterval: 0.05)
    T.check(!r.has(9), "旧文档的新消息被拒绝")
    d.cancelAllForDocument(new)
    T.check(true, "重复取消安全")
}

func testKeychainDiagnostics() {
    T.begin("Keychain 失败诊断（OSStatus）")
    let error = KeychainSealKeyStore.failure("SecItemAdd", -34018)
    T.equal(error.code, .sealFailed, "Keychain 失败为 SEAL_FAILED")
    T.check(error.message.contains("OSStatus -34018") && error.message.hasPrefix("安全存储不可用"), "受控消息附带 OSStatus：\(error.message)")
    final class Failing: SealKeyStore {
        func loadOrCreateKey() throws -> SymmetricKey { throw KeychainSealKeyStore.failure("SecItemCopyMatching", -25308) }
    }
    let sealer = KeychainSealer(store: Failing())
    T.check(!sealer.isAvailable, "钥匙串不可用时 secureStorageAvailable=false")
    do { _ = try sealer.seal("secret-cookie"); T.check(false, "seal 应失败") } catch let failure as BridgeError {
        T.check(failure.message.contains("OSStatus -25308") && !failure.message.contains("secret-cookie"), "seal 保留 OSStatus 且不含明文")
    } catch { T.check(false, "seal 抛出非 BridgeError") }
    do { _ = try sealer.unseal(Data(count: 40)); T.check(false, "unseal 应失败") } catch let failure as BridgeError {
        T.check(failure.message.contains("OSStatus -25308"), "unseal 保留 OSStatus")
    } catch { T.check(false, "unseal 抛出非 BridgeError") }
}

// MARK: - Swift → JS 回调脚本

func testJSCallback() {
    T.begin("JSCallback 安全编码（Node 实际执行）")
    let tricky = "\"</script><script>alert(1)</script>'\\\n\u{2028}\u{2029}${x}`🍉"
    guard let script = JSCallback.script(HGProtocol.Callback.response, [7, tricky]) else { T.check(false, "生成脚本失败"); return }
    T.check(!script.contains("\u{2028}") && !script.contains("\u{2029}"), "U+2028/2029 已转义")
    let result = runNode("""
        const window = {}; let got = null;
        window.__nativeResponse = (...args) => { got = args; };
        window.__nativeProgress = () => { throw new Error('wrong callback'); };
        eval(process.argv[1]);
        process.stdout.write(JSON.stringify(got));
        """, [script])
    T.equal(result.status, 0, "Node 执行回调脚本")
    let decoded = (try? JSONSerialization.jsonObject(with: result.output)) as? [Any]
    T.equal(decoded?.first as? Int, 7, "id 原样")
    T.equal(decoded?.last as? String, tricky, "任意字符串原样到达 JS")
    let missing = runNode("const window = {}; eval(process.argv[1]); process.stdout.write('ok')",
                          [JSCallback.script(HGProtocol.Callback.appState, ["foreground"])!])
    T.equal(String(decoding: missing.output, as: UTF8.self), "ok", "回调未定义时静默")
    T.check(JSCallback.script("alert", ["x"]) == nil, "非协议回调名拒绝")
    T.check(JSCallback.script(HGProtocol.Callback.progress, [1, Double.nan]) == nil, "非法 JSON 参数拒绝")
}

// MARK: - 登录页 Cookie

func testAccountCookies() {
    T.begin("AccountCookies（登录页导航白名单与 Cookie 提取）")
    for url in ["https://hongguoduanju.com/", "https://www.hongguoduanju.com/login?a=1", "https://HONGGUODUANJU.com:443/"] {
        T.check(AccountCookies.isOfficialLoginURL(URL(string: url)!), "允许 \(url)")
    }
    for url in ["http://hongguoduanju.com/", "https://evilhongguoduanju.com/", "https://hongguoduanju.com.evil.com/",
                "https://user@hongguoduanju.com/", "https://hongguoduanju.com:8443/", "https://fqnovel.com/", "about:blank"] {
        T.check(!AccountCookies.isOfficialLoginURL(URL(string: url)!), "拒绝 \(url)")
    }
    func cookie(_ domain: String, _ name: String, _ value: String, path: String = "/", expires: Date? = nil) -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.domain: domain, .path: path, .name: name, .value: value]
        if let expires { properties[.expires] = expires }
        return HTTPCookie(properties: properties)!
    }
    let cookies = [
        cookie(".fqnovel.com", "sessionid", "from-fq"), cookie(".fqnovel.com", "odin_tt", "o1"),
        cookie(".hongguoduanju.com", "sessionid", "abc"), cookie("www.hongguoduanju.com", "passport_csrf_token", "t"),
        cookie(".hongguoduanju.com", "expired", "x", expires: Date(timeIntervalSinceNow: -60)),
        cookie(".evil.com", "stolen", "1"), cookie(".evilhongguoduanju.com", "fake", "1"),
    ]
    let header = AccountCookies.header(from: cookies)
    let pairs = Set(header.components(separatedBy: "; "))
    T.equal(pairs, ["sessionid=abc", "passport_csrf_token=t", "odin_tt=o1"], "仅提取红果 / 番茄域，同名以红果为准，排除过期与他域")
    T.check(header.hasPrefix("passport_csrf_token=t; sessionid=abc"), "红果域优先、子域在前：\(header)")
    T.check(AccountCookies.hasSession(cookies), "检测到 sessionid")
    T.check(!AccountCookies.hasSession([cookie(".hongguoduanju.com", "sessionid_ss", "")]), "空 sessionid 不算登录")
    T.check(!AccountCookies.hasSession([cookie(".fqnovel.com", "sessionid", "x")]), "仅番茄域 sessionid 不触发自动完成")
    T.equal(AccountCookies.header(from: []), "", "无 Cookie 为空串")
}

// MARK: - 入口

@main
struct SwiftCoreTests {
    static func main() {
        guard let fixturesPath = ProcessInfo.processInfo.environment["HG_SWIFT_FIXTURES"] else {
            print("缺少 HG_SWIFT_FIXTURES（请通过 ios/scripts/test-swift-core.sh 运行）")
            exit(2)
        }
        let fixtures = URL(fileURLWithPath: fixturesPath, isDirectory: true)
        let root = fm.temporaryDirectory.appendingPathComponent("hg-swift-core-\(UUID().uuidString)", isDirectory: true)
        try! fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let started = Date()
        testProtocol(fixtures)
        testHostGuard()
        testCrypto(fixtures)
        testStorage(root)
        testCenc(fixtures, root)
        testServer(root)
        testBridgeSync(fixtures, root)
        testBridgeAsync(fixtures, root)
        testNetworkGzipOverHTTP(root)
        testDocumentGenerations(fixtures, root)
        testKeychainDiagnostics()
        testJSCallback()
        testAccountCookies()
        print(String(format: "Swift Core：%d 通过，%d 失败（%.1fs）", T.passed, T.failed, Date().timeIntervalSince(started)))
        try? fm.removeItem(at: root)
        exit(T.failed == 0 ? 0 : 1)
    }
}

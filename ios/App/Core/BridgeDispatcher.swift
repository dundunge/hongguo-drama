// SPDX-License-Identifier: GPL-3.0-only
// Native 桥分发器（native-protocol.js 第二、三节）：
//   handleSync(jsonString) -> jsonString      17 个 SYNC_OPS，{ ok:true, data } / { ok:false, error, code }
//   handleAsync(payload, ui:, responder:)     6 个 ASYNC_OPS，经 responder 每个 id 恰好回调一次
// 文档代次隔离：每次主帧加载由宿主 beginDocument(docId)；异步消息必须携带当前 docId，回调同样带 docId。
// 换代时旧文档的全部在途网络 / 解密立即取消，迟到结果一律丢弃，其中新落盘的媒体文件直接删除（无人接收）。
// 本文件只依赖 Foundation，UI 能力（登录页、常亮、外部链接）经 BridgeUIDelegate 注入，供 macOS 单测直接驱动。
import Foundation

// MARK: - 入参解析

/// 桥消息入参：JSONSerialization / WKScriptMessage.body 解出的字典。
struct BridgeArgs {
    let raw: [String: Any]

    init(_ raw: [String: Any]) { self.raw = raw }

    func string(_ key: String) throws -> String {
        guard let value = raw[key] as? String else { throw BridgeError.invalid("参数 \(key) 必须是字符串") }
        return value
    }

    func optionalString(_ key: String) throws -> String? {
        guard let value = raw[key], !(value is NSNull) else { return nil }
        guard let text = value as? String else { throw BridgeError.invalid("参数 \(key) 必须是字符串") }
        return text
    }

    func bool(_ key: String) throws -> Bool {
        guard let value = try optionalBool(key) else { throw BridgeError.invalid("参数 \(key) 必须是布尔值") }
        return value
    }

    func optionalBool(_ key: String) throws -> Bool? {
        guard let value = raw[key], !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber, Self.isBoolean(number) else { throw BridgeError.invalid("参数 \(key) 必须是布尔值") }
        return number.boolValue
    }

    func int(_ key: String) throws -> Int64 {
        guard let value = Self.integer(raw[key]) else { throw BridgeError.invalid("参数 \(key) 必须是整数") }
        return value
    }

    /// 严格标准 Base64（带 = 填充）。
    func data(_ key: String) throws -> Data {
        guard let text = raw[key] as? String, let data = HGBase64.decode(text) else {
            throw BridgeError.invalid("参数 \(key) 不是有效的 Base64")
        }
        return data
    }

    /// JS 安全整数（|n| ≤ 2^53-1，且无小数部分）；布尔值、字符串、NaN 一律拒绝。
    static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, !isBoolean(number) else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded(.towardZero) == double, abs(double) <= 9_007_199_254_740_991 else { return nil }
        return Int64(double)
    }

    static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}

// MARK: - 宿主回调

/// UIKit 宿主能力；dispatcher 保证在主线程调用。
protocol BridgeUIDelegate: AnyObject {
    /// 返回登录页是否真正处于展示状态（成功弹出或已在展示）。
    func bridgeOpenAccountLogin() -> Bool
    func bridgeSetAwake(_ enabled: Bool)
    func bridgeOpenExternalURL(_ url: URL, completion: @escaping (Bool) -> Void)
}

/// Swift → JS 回调出口；可能在任意线程调用，实现方负责切回主线程执行 evaluateJavaScript。
protocol BridgeResponder: AnyObject {
    func bridgeRespond(id: Int, json: String, docId: String)
    func bridgeProgress(id: Int, received: Int64, total: Int64, docId: String)
}

/// Swift → JS 回调脚本：参数一律经 JSONSerialization 编码成数组字面量，绝不拼接未转义内容。
enum JSCallback {
    static let allowed: Set<String> = [
        HGProtocol.Callback.response, HGProtocol.Callback.progress, HGProtocol.Callback.accountCookie,
        HGProtocol.Callback.accountLoginClosed, HGProtocol.Callback.appState,
    ]

    static func script(_ name: String, _ arguments: [Any]) -> String? {
        guard allowed.contains(name), JSONSerialization.isValidJSONObject(arguments),
              let data = try? JSONSerialization.data(withJSONObject: arguments),
              var list = String(data: data, encoding: .utf8) else { return nil }
        // JSON 合法但旧引擎把 U+2028/2029 视为行终止符：显式转义。
        list = list.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return "(function(f,a){if(typeof f==='function'){f.apply(null,a);}})(window[\"\(name)\"],\(list));void 0;"
    }
}

// MARK: - 分发器

final class BridgeDispatcher {
    static let maxSyncMessageBytes = 32 * 1024 * 1024
    static let syncOps: [String] = [
        "readState", "writeState", "readPrivate", "writePrivate", "deletePrivate", "secureStorageAvailable", "seal", "unseal",
        "random", "digest", "crypt", "gzip", "gunzip", "mediaSize", "deleteMedia", "persistMedia", "clearMedia",
    ]
    static let asyncOps: [String] = ["request", "cancel", "decryptMediaFile", "openAccountLogin", "awake", "openExternalUrl"]

    let storage: StorageService
    let network: NetworkService
    let sealer: KeychainSealer
    private let decryptor: CencDecryptor
    private let decryptQueue = DispatchQueue(label: "io.github.hongguo.ipad.decrypt", qos: .userInitiated)
    private let lock = NSLock()
    private var activeDocument: String?
    private var nextInternalId = 0
    /// 文档内桥 id → 在途任务（网络任务使用全局唯一的内部 id，避免新旧文档同号请求在 NetworkService 中冲突）。
    private var inflight: [String: [Int: Inflight]] = [:]

    private enum Inflight {
        case network(internalId: Int)
        case decrypt(CancellationFlag)
    }

    init(storage: StorageService, network: NetworkService, sealer: KeychainSealer) {
        self.storage = storage
        self.network = network
        self.sealer = sealer
        decryptor = CencDecryptor(storage: storage)
    }

    /// 当前仍在运行（含排队）的解密任务数，供测试观察。
    var activeDecrypts: Int {
        lock.lock(); defer { lock.unlock() }
        return inflight.values.reduce(0) { sum, rows in
            sum + rows.values.filter { if case .decrypt = $0 { return true } else { return false } }.count
        }
    }

    /// 当前仍在运行的异步任务数（网络 + 解密），供测试观察。
    var activeTasks: Int {
        lock.lock(); defer { lock.unlock() }
        return inflight.values.reduce(0) { $0 + $1.count }
    }

    var activeDocId: String? {
        lock.lock(); defer { lock.unlock() }
        return activeDocument
    }

    // MARK: 文档代次

    static let docIdPattern = "^[A-Za-z0-9_-]{16,64}$"

    static func isDocId(_ value: String) -> Bool { value.range(of: docIdPattern, options: .regularExpression) != nil }

    /// 主帧开始加载新文档：切换活动 docId，并取消旧文档的全部在途任务。
    func beginDocument(_ docId: String) {
        precondition(Self.isDocId(docId), "docId 格式无效")
        lock.lock()
        let previous = activeDocument
        activeDocument = docId
        lock.unlock()
        if let previous, previous != docId { cancelAllForDocument(previous) }
    }

    /// 取消某文档的全部在途下载 / 解密 / 网络请求；它们的迟到结果会因 docId 失配被丢弃并清理落盘文件。
    func cancelAllForDocument(_ docId: String) {
        lock.lock()
        let rows = inflight.removeValue(forKey: docId) ?? [:]
        lock.unlock()
        for task in rows.values {
            switch task {
            case .network(let internalId): network.cancel(id: internalId)
            case .decrypt(let flag): flag.cancel()
            }
        }
    }

    private func isActive(_ docId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return activeDocument == docId
    }

    // MARK: 同步原语

    func handleSync(_ json: String) -> String {
        do {
            guard json.utf8.count <= Self.maxSyncMessageBytes else { throw BridgeError(.limitExceeded, "同步消息过大") }
            let message = try Self.parseMessage(Data(json.utf8))
            let op = try Self.checkedOp(message)
            let value = try runSync(op, BridgeArgs(message))
            return Self.encode(["ok": true, "data": value ?? NSNull()])
        } catch let error as BridgeError {
            return Self.encode(["ok": false, "error": error.message, "code": error.code.rawValue])
        } catch {
            return Self.encode(["ok": false, "error": "原生操作失败", "code": HGErrorCode.storageFailed.rawValue])
        }
    }

    private func runSync(_ op: String, _ args: BridgeArgs) throws -> Any? {
        switch op {
        case "readState":
            return try storage.readState()
        case "writeState":
            try storage.writeState(try args.string("data"))
            return nil
        case "readPrivate":
            return try storage.readPrivate(try args.string("name")).map(HGBase64.encode)
        case "writePrivate":
            let name = try args.string("name")
            try storage.writePrivate(name, data: try args.data("data"))
            return nil
        case "deletePrivate":
            try storage.deletePrivate(try args.string("name"))
            return nil
        case "secureStorageAvailable":
            return sealer.isAvailable
        case "seal":
            return HGBase64.encode(try sealer.seal(try args.string("data")))
        case "unseal":
            guard let text = args.raw["data"] as? String, let data = HGBase64.decode(text) else {
                throw BridgeError(.sealFailed, "凭据解密失败")
            }
            return try sealer.unseal(data)
        case "random":
            guard let length = BridgeArgs.integer(args.raw["length"]), length >= 1, length <= Int64(HGProtocol.Limits.randomBytes) else {
                throw BridgeError.invalid("随机数长度无效")
            }
            return HGBase64.encode(try CryptoService.random(length: Int(length)))
        case "digest":
            return HGBase64.encode(try CryptoService.digest(algorithm: try args.string("algorithm"), data: try args.data("data")))
        case "crypt":
            let ivText = try args.optionalString("iv") ?? ""
            guard let iv = HGBase64.decode(ivText) else { throw BridgeError.invalid("参数 iv 不是有效的 Base64") }
            let output = try CryptoService.crypt(
                decrypt: try args.optionalBool("decrypt") ?? false, algorithm: try args.string("algorithm"), key: try args.data("key"),
                iv: iv, padding: try args.optionalBool("padding") ?? true, data: try args.data("data"))
            return HGBase64.encode(output)
        case "gzip":
            return HGBase64.encode(try CryptoService.gzip(try args.data("data")))
        case "gunzip":
            guard let limit = BridgeArgs.integer(args.raw["maxOutputLength"]), limit >= 1, limit <= Int64(HGProtocol.Limits.gzipBytes) else {
                throw BridgeError.invalid("解压输出上限无效")
            }
            return HGBase64.encode(try CryptoService.gunzip(try args.data("data"), maxOutputLength: Int(limit)))
        case "mediaSize":
            return NSNumber(value: try storage.mediaSize(try args.string("token")))
        case "deleteMedia":
            try storage.deleteMedia(try args.string("token"))
            return nil
        case "persistMedia":
            try storage.persistMedia(try args.string("token"))
            return nil
        case "clearMedia":
            let result = storage.clearMedia()
            return ["files": result.files, "bytes": NSNumber(value: result.bytes)]
        default:
            throw BridgeError(.unknownOp, "未知的同步操作")
        }
    }

    // MARK: 异步能力

    /// payload 为 WKScriptMessage.body（NSDictionary），必须携带当前活动 docId，否则静默丢弃。
    /// 须在主线程调用（UI 能力直接在调用线程执行）。
    func handleAsync(_ payload: Any, ui: BridgeUIDelegate?, responder: BridgeResponder) {
        guard let message = payload as? [String: Any], let docId = message["docId"] as? String, isActive(docId) else { return }
        let id = BridgeArgs.integer(message["id"]).flatMap { $0 > 0 ? Int(exactly: $0) : nil }
        let reply: (Result<[String: Any], BridgeError>) -> Void = { [weak self, weak responder] result in
            guard let id else { return }
            self?.deliver(result, id: id, docId: docId, responder: responder)
        }
        let op: String
        do {
            op = try Self.checkedOp(message)
        } catch let error as BridgeError {
            reply(.failure(error))
            return
        } catch {
            return
        }
        let args = BridgeArgs(message)
        switch op {
        case "cancel":
            if let target = BridgeArgs.integer(message["target"]).flatMap({ Int(exactly: $0) }) { cancel(target: target, docId: docId) }
        case "awake":
            if let enabled = try? args.bool("enabled") { ui?.bridgeSetAwake(enabled) }
        default:
            guard let id else { return } // 有回调的能力必须携带正整数 id
            switch op {
            case "request": startRequest(id: id, docId: docId, args, responder: responder, reply: reply)
            case "decryptMediaFile": startDecrypt(id: id, docId: docId, args, reply: reply)
            case "openAccountLogin":
                guard let ui else { reply(.failure(BridgeError(.bridgeUnavailable, "登录页不可用"))); return }
                reply(.success(["opened": ui.bridgeOpenAccountLogin()]))
            case "openExternalUrl":
                guard let raw = try? args.string("url"), let url = HostGuard.externalURL(raw) else {
                    reply(.failure(BridgeError(.hostBlocked, "仅允许打开公网 https 链接")))
                    return
                }
                guard let ui else { reply(.failure(BridgeError(.bridgeUnavailable, "无法打开外部链接"))); return }
                ui.bridgeOpenExternalURL(url) { opened in reply(.success(["opened": opened])) }
            default:
                reply(.failure(BridgeError(.unknownOp, "未知的异步操作")))
            }
        }
    }

    /// 只把结果交给仍处于活动状态的文档；失配时丢弃，并删除结果里无人接收的新落盘媒体。
    /// （internal 仅为让单测确定性地覆盖「取消与完成竞态后迟到的成功结果」。）
    func deliver(_ result: Result<[String: Any], BridgeError>, id: Int, docId: String, responder: BridgeResponder?) {
        guard isActive(docId), let responder else {
            if case .success(let value) = result, let token = value["token"] as? String, HGProtocol.isMediaToken(token) {
                try? storage.deleteMedia(token)
            }
            return
        }
        responder.bridgeRespond(id: id, json: Self.encodeAsync(result), docId: docId)
    }

    /// cancel(target:id)：在当前文档内取消对应网络传输或 CENC 解密；未知 id 静默忽略。
    func cancel(target: Int, docId: String) {
        lock.lock()
        let task = inflight[docId]?[target]
        lock.unlock()
        switch task {
        case .network(let internalId)?: network.cancel(id: internalId)
        case .decrypt(let flag)?: flag.cancel()
        case nil: break
        }
    }

    /// 登记在途任务；同一文档内 id 重复返回 false。
    private func register(_ task: Inflight, id: Int, docId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard activeDocument == docId, inflight[docId]?[id] == nil else { return false }
        inflight[docId, default: [:]][id] = task
        return true
    }

    private func unregister(id: Int, docId: String) {
        lock.lock(); defer { lock.unlock() }
        inflight[docId]?.removeValue(forKey: id)
        if inflight[docId]?.isEmpty == true { inflight.removeValue(forKey: docId) }
    }

    private func startRequest(id: Int, docId: String, _ args: BridgeArgs, responder: BridgeResponder,
                              reply: @escaping (Result<[String: Any], BridgeError>) -> Void) {
        lock.lock()
        nextInternalId += 1
        let internalId = nextInternalId
        lock.unlock()
        let request: NetworkRequest
        do {
            request = try NetworkRequest.parse(id: internalId, args)
        } catch {
            reply(.failure(error as? BridgeError ?? BridgeError.invalid("请求参数无效")))
            return
        }
        guard register(.network(internalId: internalId), id: id, docId: docId) else {
            reply(.failure(BridgeError.invalid("请求编号重复")))
            return
        }
        network.start(request, progress: { [weak self, weak responder] received, total in
            guard let self, self.isActive(docId) else { return }
            responder?.bridgeProgress(id: id, received: received, total: total, docId: docId)
        }, completion: { [weak self] result in
            self?.unregister(id: id, docId: docId)
            reply(result)
        })
    }

    private func startDecrypt(id: Int, docId: String, _ args: BridgeArgs, reply: @escaping (Result<[String: Any], BridgeError>) -> Void) {
        let token: String, plan: DecryptPlan
        do {
            token = try args.string("token")
            plan = try CencDecryptor.parsePlan(args)
        } catch {
            reply(.failure(error as? BridgeError ?? BridgeError(.invalidPlan, "解密计划无效")))
            return
        }
        let flag = CancellationFlag()
        guard register(.decrypt(flag), id: id, docId: docId) else {
            reply(.failure(BridgeError.invalid("请求编号重复")))
            return
        }
        decryptQueue.async { [decryptor, weak self] in
            let result: Result<[String: Any], BridgeError>
            do {
                let output = try decryptor.decrypt(token: token, plan: plan, cancel: flag)
                result = .success(["token": output.token, "bytes": NSNumber(value: output.bytes)])
            } catch {
                result = .failure(error as? BridgeError ?? BridgeError.storage("视频解密失败"))
            }
            self?.unregister(id: id, docId: docId)
            reply(result)
        }
    }

    // MARK: 编码

    private static func parseMessage(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data), let message = object as? [String: Any] else {
            throw BridgeError.invalid("同步消息不是 JSON 对象")
        }
        return message
    }

    private static func checkedOp(_ message: [String: Any]) throws -> String {
        guard BridgeArgs.integer(message["v"]) == Int64(HGProtocol.version) else {
            throw BridgeError(.protocolMismatch, "原生桥协议版本不匹配")
        }
        guard let op = message["op"] as? String, !op.isEmpty else { throw BridgeError(.unknownOp, "缺少操作名") }
        return op
    }

    static func encode(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object), let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":\"原生结果编码失败\",\"code\":\"STORAGE_FAILED\"}"
        }
        return text
    }

    /// 异步结果：成功为结果对象本身，失败为 { error, code }。
    static func encodeAsync(_ result: Result<[String: Any], BridgeError>) -> String {
        switch result {
        case .success(let value):
            guard let data = try? JSONSerialization.data(withJSONObject: value), let text = String(data: data, encoding: .utf8) else {
                return "{\"error\":\"原生结果编码失败\",\"code\":\"ERR_NETWORK\"}"
            }
            return text
        case .failure(let error):
            return encode(["error": error.message, "code": error.code.rawValue])
        }
    }
}

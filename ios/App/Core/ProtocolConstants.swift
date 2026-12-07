// SPDX-License-Identifier: GPL-3.0-only
// Native 桥协议 v1 常量：逐项镜像 ios/web/native-protocol.js（唯一契约来源）。
// swift-core-tests 会把本文件与 JS 导出的常量逐项比对，任何一侧改动都必须同步另一侧。
import Foundation

enum HGProtocol {
    static let version = 1
    static let configGlobal = "__HG_IOS_CONFIG__"
    static let messageHandler = "native"

    /// Swift → JS 全局回调名。
    enum Callback {
        static let response = "__nativeResponse"
        static let progress = "__nativeProgress"
        static let accountCookie = "__nativeAccountCookie"
        static let accountLoginClosed = "__nativeAccountLoginClosed"
        static let appState = "__nativeAppState"
    }

    /// 私有资料白名单（Application Support/private/<name>）。
    static let privateFiles: [String] = [
        "account.session",
        "account.session.tmp",
        "danmaku.identity",
        "openhongguo.anonymous.json",
        "openhongguo.anonymous.json.tmp",
    ]

    static let digestAlgorithms: [String] = ["md5", "sha256", "sha512"]
    static let cipherAlgorithms: [String] = ["aes-128-cbc", "aes-128-ecb", "aes-128-ctr"]

    static let mediaTokenPattern = "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.mp4$"
    static let sidPattern = "^[A-Za-z0-9_-]{16,128}$"
    static let originPattern = "^http:\\/\\/127\\.0\\.0\\.1:(\\d{2,5})$"

    enum Limits {
        static let gzipBytes = 2 * 1024 * 1024
        static let randomBytes = 1024
        static let requestBodyBytes = 2 * 1024 * 1024
        static let responseBodyBytes = 8 * 1024 * 1024
        static let mediaBytes: Int64 = 256 * 1024 * 1024
        static let moovBytes = 32 * 1024 * 1024
        static let decryptJobs = 500_000
        static let requestTimeoutMinMs = 500
        static let requestTimeoutMaxMs = 60_000
        static let topLevelBoxes = 64

        // 以下为 Swift 侧额外防护上限（协议未规定，JS 正常使用远低于此值）。
        static let stateBytes = 16 * 1024 * 1024
        static let privateFileBytes = 4 * 1024 * 1024
        static let httpHeaderBytes = 16 * 1024
    }

    /// 非媒体请求的主机后缀白名单（后缀精确或子域匹配）。
    static let apiHostSuffixes: [String] = [
        "hongguoduanju.com",
        "fqnovel.com",
        "snssdk.com",
        "novelquickapp.com",
        "byteimg.com",
        "youlishipin.com",
        "kuaikaw.cn",
        "reelshort.com",
        "dramabox.com",
        "dramaboxdb.com",
    ]

    enum Routes {
        static let mediaPrefix = "/media/"
        static let wasm = "/openhongguo.wasm"
        static let staticAssets: [String] = ["index.html", "app.js", "app.css", "boot.js", "wasm_exec.js"]
        static func media(_ token: String) -> String { mediaPrefix + token }
    }

    private static let mediaTokenRegex = try! NSRegularExpression(pattern: mediaTokenPattern)
    private static let sidRegex = try! NSRegularExpression(pattern: sidPattern)

    static func isMediaToken(_ value: String) -> Bool { matches(mediaTokenRegex, value) }
    static func isSid(_ value: String) -> Bool { matches(sidRegex, value) }
    static func isPrivateFile(_ name: String) -> Bool { privateFiles.contains(name) }

    private static func matches(_ regex: NSRegularExpression, _ value: String) -> Bool {
        let range = NSRange(value.startIndex..., in: value)
        return regex.firstMatch(in: value, options: [.anchored], range: range)?.range == range
    }

    /// 新媒体令牌：UUID().uuidString.lowercased() + ".mp4"。
    static func newMediaToken() -> String { UUID().uuidString.lowercased() + ".mp4" }
}

/// 错误码：与 native-protocol.js ERROR_CODES 一一对应（含协议第五节的 5 个网络细分码）。
enum HGErrorCode: String, CaseIterable {
    case invalidArgument = "INVALID_ARGUMENT"
    case unknownOp = "UNKNOWN_OP"
    case protocolMismatch = "PROTOCOL_MISMATCH"
    case notFound = "ENOENT"
    case storageFailed = "STORAGE_FAILED"
    case sealFailed = "SEAL_FAILED"
    case limitExceeded = "LIMIT_EXCEEDED"
    case hostBlocked = "SECURITY_BLOCKED"
    case timeout = "ETIMEDOUT"
    case network = "ERR_NETWORK"
    case canceled = "ERR_CANCELED"
    case mediaTooLarge = "MEDIA_TOO_LARGE"
    case invalidPlan = "INVALID_PLAN"
    case bridgeUnavailable = "IOS_BRIDGE_UNAVAILABLE"
    // 协议第五节的 URLSession 错误细分。
    case hostNotFound = "ENOTFOUND"
    case connectionRefused = "ECONNREFUSED"
    case connectionReset = "ECONNRESET"
    case networkUnreachable = "ENETUNREACH"
    case tlsFailed = "EPROTO"

    /// 与 JS ERROR_CODES 键名的对应关系（全部 19 项）。
    static let protocolKeys: [String: HGErrorCode] = [
        "INVALID_ARGUMENT": .invalidArgument, "UNKNOWN_OP": .unknownOp, "PROTOCOL_MISMATCH": .protocolMismatch,
        "NOT_FOUND": .notFound, "STORAGE_FAILED": .storageFailed, "SEAL_FAILED": .sealFailed,
        "LIMIT_EXCEEDED": .limitExceeded, "HOST_BLOCKED": .hostBlocked, "TIMEOUT": .timeout, "NETWORK": .network,
        "CANCELED": .canceled, "MEDIA_TOO_LARGE": .mediaTooLarge, "INVALID_PLAN": .invalidPlan,
        "BRIDGE_UNAVAILABLE": .bridgeUnavailable, "HOST_NOT_FOUND": .hostNotFound, "CONNECTION_REFUSED": .connectionRefused,
        "CONNECTION_RESET": .connectionReset, "NETWORK_UNREACHABLE": .networkUnreachable, "TLS_FAILED": .tlsFailed,
    ]
}

/// 桥层统一错误：message 为中文可读原因，绝不包含 URL、Cookie、密钥等敏感原文。
struct BridgeError: Error, Equatable {
    let code: HGErrorCode
    let message: String

    init(_ code: HGErrorCode, _ message: String) {
        self.code = code
        self.message = message
    }

    static func invalid(_ message: String) -> BridgeError { BridgeError(.invalidArgument, message) }
    static func storage(_ message: String) -> BridgeError { BridgeError(.storageFailed, message) }
    static let canceled = BridgeError(.canceled, "已取消")
}

enum HGBase64 {
    /// 严格标准 Base64（带 = 填充，长度为 4 的倍数，不接受空白）。
    static func decode(_ text: String) -> Data? {
        if text.isEmpty { return Data() }
        guard text.utf8.count % 4 == 0 else { return nil }
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"), UInt8(ascii: "="):
                continue
            default:
                return nil
            }
        }
        return Data(base64Encoded: text)
    }

    static func encode(_ data: Data) -> String { data.base64EncodedString() }

    static func url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

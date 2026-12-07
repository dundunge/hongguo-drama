// SPDX-License-Identifier: GPL-3.0-only
// URLSession 安全边界（native-protocol.js 第五节）：
//   - 仅 https、默认端口 443、无 userinfo；主机必须是公网域名（拒绝任何 IP 字面量、localhost、*.local 等）。
//   - 非媒体：API_HOST_SUFFIXES 允许任意方法 / 请求体 / Cookie；其他公网主机仅允许无请求体 GET/HEAD 并剥离凭据头。
//   - 媒体：仅无请求体 GET；openExternalUrl 仅公网 https。
import Foundation

enum HostGuard {
    enum Tier: Equatable {
        case api        // 白名单接口主机
        case anonymous  // 其他公网主机：匿名只读
        case media      // 片源 CDN
    }

    struct Decision {
        let url: URL
        let host: String
        let tier: Tier
        let method: String
    }

    static let apiMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
    static let anonymousMethods: Set<String> = ["GET", "HEAD"]
    /// 非公网的保留顶级域 / 后缀。
    static let blockedSuffixes: [String] = [
        "localhost", "local", "localdomain", "internal", "intranet", "lan", "home", "corp", "private",
        "arpa", "onion", "test", "invalid",
    ]
    /// URLSession 自行管理或可被滥用的头。
    static let managedHeaders: Set<String> = [
        "host", "content-length", "connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te",
        "trailer", "expect", "accept-encoding",
    ]
    static let credentialHeaders: Set<String> = ["cookie", "authorization", "proxy-authorization"]

    /// 公网 https URL → (URL, 归一化主机名)；不合规返回 nil。
    static func publicHTTPS(_ raw: String) -> (url: URL, host: String)? {
        guard !raw.isEmpty, raw.utf8.count <= 8192 else { return nil }
        for scalar in raw.unicodeScalars where scalar.value <= 0x20 || scalar.value == 0x7f || scalar.value > 0x7e { return nil }
        guard let components = URLComponents(string: raw), components.scheme?.lowercased() == "https" else { return nil }
        guard components.percentEncodedUser == nil, components.percentEncodedPassword == nil else { return nil }
        // 双保险：authority 段内出现 @ 一律视为携带 userinfo。
        if let schemeEnd = raw.range(of: "://") {
            let rest = raw[schemeEnd.upperBound...]
            let authority = rest.prefix { !"/?#".contains($0) }
            if authority.contains("@") || authority.contains("\\") { return nil }
        }
        if let port = components.port, port != 443 { return nil }
        guard let rawHost = components.percentEncodedHost, let host = normalizedPublicHost(rawHost),
              let url = components.url else { return nil }
        return (url, host)
    }

    /// 公网域名判定：拒绝 IPv4（含简写/十六进制）、IPv6、IPv4 映射 IPv6、单标签主机与保留后缀。
    static func normalizedPublicHost(_ value: String) -> String? {
        var host = value.lowercased()
        if host.hasPrefix("[") || host.contains(":") || host.contains("%") { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= 253 else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty, label.utf8.count <= 63, !label.hasPrefix("-"), !label.hasSuffix("-") else { return nil }
            for byte in label.utf8 {
                let ok = (byte >= 0x61 && byte <= 0x7a) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2d || byte == 0x5f
                if !ok { return nil }
            }
        }
        // WHATWG：末标签为纯数字或 0x 前缀即按 IPv4 解析。
        let last = String(labels[labels.count - 1])
        if last.allSatisfy({ $0.isASCII && $0.isNumber }) || last.hasPrefix("0x") { return nil }
        for suffix in blockedSuffixes where host == suffix || host.hasSuffix("." + suffix) { return nil }
        return host
    }

    static func isAPIHost(_ host: String) -> Bool {
        HGProtocol.apiHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// request op 的统一入口：返回放行决策或 SECURITY_BLOCKED / INVALID_ARGUMENT。
    static func checkRequest(url raw: String, method rawMethod: String, hasBody: Bool, media: Bool) throws -> Decision {
        let method = rawMethod.uppercased()
        guard !method.isEmpty, method.utf8.count <= 16, method.utf8.allSatisfy({ $0 >= 0x41 && $0 <= 0x5a }) else {
            throw BridgeError.invalid("请求方法无效")
        }
        guard let target = publicHTTPS(raw) else {
            throw BridgeError(.hostBlocked, "仅允许访问公网 https 地址")
        }
        if media {
            guard method == "GET", !hasBody else { throw BridgeError(.hostBlocked, "媒体请求仅允许无请求体的 GET") }
            return Decision(url: target.url, host: target.host, tier: .media, method: method)
        }
        if isAPIHost(target.host) {
            guard apiMethods.contains(method) else { throw BridgeError(.hostBlocked, "不支持的请求方法") }
            return Decision(url: target.url, host: target.host, tier: .api, method: method)
        }
        guard anonymousMethods.contains(method), !hasBody else {
            throw BridgeError(.hostBlocked, "非接口主机仅允许无请求体的 GET/HEAD")
        }
        return Decision(url: target.url, host: target.host, tier: .anonymous, method: method)
    }

    /// 清洗 JS 传入的请求头：非法名 / 含控制字符的值丢弃；URLSession 管理的头丢弃；非白名单主机剥离凭据头。
    static func sanitizedHeaders(_ headers: [String: String], tier: Tier, host: String) -> [String: String] {
        var result: [String: String] = [:]
        var names: [String: String] = [:] // 小写 → 实际写入的键，保证同名头只保留最后一个
        let keepCredentials = tier == .api || (tier == .media && isAPIHost(host))
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) {
            let lower = name.lowercased()
            guard isToken(name), name.utf8.count <= 256, value.utf8.count <= 16 * 1024 else { continue }
            guard !value.unicodeScalars.contains(where: { ($0.value < 0x20 && $0.value != 0x09) || $0.value == 0x7f }) else { continue }
            if managedHeaders.contains(lower) || (lower.hasPrefix("proxy-") && lower != "proxy-authorization") { continue }
            if credentialHeaders.contains(lower) && !keepCredentials { continue }
            if let previous = names[lower] { result.removeValue(forKey: previous) }
            names[lower] = name
            result[name] = value
        }
        return result
    }

    /// openExternalUrl：仅公网 https。
    static func externalURL(_ raw: String) -> URL? { publicHTTPS(raw)?.url }

    private static func isToken(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
                || "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }
}

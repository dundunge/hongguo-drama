// SPDX-License-Identifier: GPL-3.0-only
// 红果官网登录页（LoginWebViewController）的纯逻辑：导航白名单、登录态判定与 Cookie 串拼接。
// 与桌面 account-controller.js / Android MainActivity.showLogin 一致：主帧只允许 https 的 hongguoduanju.com 及其子域。
import Foundation

enum AccountCookies {
    static let loginURL = URL(string: "https://hongguoduanju.com/")!
    /// Cookie 提取范围，按优先级排列：同名 Cookie 以红果官网为准。
    static let cookieDomains = ["hongguoduanju.com", "fqnovel.com"]
    /// 出现任一非空值即视为已登录（与桌面 createWebLoginObserver 相同）。
    static let sessionCookieNames: Set<String> = ["sessionid", "sessionid_ss"]

    /// 登录页主帧导航白名单：https + hongguoduanju.com（含子域）+ 默认端口 + 无 userinfo。
    static func isOfficialLoginURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return host == "hongguoduanju.com" || host.hasSuffix(".hongguoduanju.com")
    }

    static func domainMatches(_ cookieDomain: String, _ domain: String) -> Bool {
        var value = cookieDomain.lowercased()
        if value.hasPrefix(".") { value.removeFirst() }
        return value == domain || value.hasSuffix("." + domain)
    }

    static func hasSession(_ cookies: [HTTPCookie], now: Date = Date()) -> Bool {
        cookies.contains { cookie in
            sessionCookieNames.contains(cookie.name) && !cookie.value.isEmpty && isUsable(cookie, now: now)
                && domainMatches(cookie.domain, cookieDomains[0])
        }
    }

    /// 提取 hongguoduanju.com / fqnovel.com 的有效 Cookie，拼成 "name=value; name2=value2"；同名只保留首个。
    static func header(from cookies: [HTTPCookie], now: Date = Date()) -> String {
        var seen = Set<String>()
        var parts: [String] = []
        for domain in cookieDomains {
            let matching = cookies.filter { domainMatches($0.domain, domain) && isUsable($0, now: now) }
                .sorted { ($0.domain.count, $0.path.count, $0.name) > ($1.domain.count, $1.path.count, $1.name) }
            for cookie in matching where seen.insert(cookie.name).inserted {
                parts.append("\(cookie.name)=\(cookie.value)")
            }
        }
        return parts.joined(separator: "; ")
    }

    private static func isUsable(_ cookie: HTTPCookie, now: Date) -> Bool {
        if let expires = cookie.expiresDate, expires <= now { return false }
        let unsafe: (Unicode.Scalar) -> Bool = { $0.value < 0x20 || $0.value == 0x7f || $0 == ";" }
        return !cookie.name.isEmpty && !cookie.name.unicodeScalars.contains(where: { unsafe($0) || $0 == "=" })
            && !cookie.value.unicodeScalars.contains(where: unsafe)
    }
}

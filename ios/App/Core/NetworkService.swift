// SPDX-License-Identifier: GPL-3.0-only
// request op：独立 ephemeral URLSession，不跟随重定向、不用系统 Cookie、不用缓存。
//   media=false → { status, headers, body:base64, url }（响应体受 maxBytes 限制）
//   media=true  → 2xx 流式写入 Caches/episodes/<token>.tmp，完成后原子改名，返回 { status, headers, bytes, token }；
//                 非 2xx 不落盘，返回 { status, headers, bytes:0, token:null }；超过上限立即中止 MEDIA_TOO_LARGE。
// URLSession 会透明解压 gzip/deflate/br；非媒体正文经 finalizeBody 定稿为明确的明文（必要时原生 gunzip），
// 只有确认已解压时才删除 content-encoding 与 content-length，未知编码原样保留。
import Foundation

struct NetworkRequest {
    let id: Int
    let decision: HostGuard.Decision
    let headers: [String: String]
    let timeoutMs: Int
    let body: Data?
    let media: Bool
    let maxBytes: Int64

    static func parse(id: Int, _ args: BridgeArgs) throws -> NetworkRequest {
        let url = try args.string("url")
        let method = try args.optionalString("method") ?? "GET"
        let media = try args.optionalBool("media") ?? false
        var body: Data?
        if args.raw["body"] != nil, !(args.raw["body"] is NSNull) {
            body = try args.data("body")
            if body!.isEmpty { body = nil }
        }
        if let body, body.count > HGProtocol.Limits.requestBodyBytes { throw BridgeError(.limitExceeded, "请求体过大") }
        let decision = try HostGuard.checkRequest(url: url, method: method, hasBody: body != nil, media: media)
        var headers: [String: String] = [:]
        if let raw = args.raw["headers"], !(raw is NSNull) {
            guard let dict = raw as? [String: Any] else { throw BridgeError.invalid("请求头格式无效") }
            for (name, value) in dict {
                if let text = value as? String { headers[name] = text }
                else if let number = value as? NSNumber, !BridgeArgs.isBoolean(number) { headers[name] = number.stringValue }
            }
        }
        let timeout = BridgeArgs.integer(args.raw["timeout"]).map(Int.init) ?? 15_000
        let limit = media ? HGProtocol.Limits.mediaBytes : Int64(HGProtocol.Limits.responseBodyBytes)
        var maxBytes = BridgeArgs.integer(args.raw["maxBytes"]) ?? limit
        if maxBytes <= 0 || maxBytes > limit { maxBytes = limit }
        return NetworkRequest(
            id: id, decision: decision,
            headers: HostGuard.sanitizedHeaders(headers, tier: decision.tier, host: decision.host),
            timeoutMs: min(max(timeout, HGProtocol.Limits.requestTimeoutMinMs), HGProtocol.Limits.requestTimeoutMaxMs),
            body: body, media: media, maxBytes: maxBytes)
    }

    func urlRequest() -> URLRequest {
        var request = URLRequest(url: decision.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Double(timeoutMs) / 1000)
        request.httpMethod = decision.method
        request.httpShouldHandleCookies = false
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }
}

final class NetworkService: NSObject, URLSessionDataDelegate {
    typealias Completion = (Result<[String: Any], BridgeError>) -> Void
    typealias Progress = (_ received: Int64, _ total: Int64) -> Void

    static let progressInterval: TimeInterval = 0.15
    /// URLSession 会透明解码的内容编码。
    static let decodedEncodings: Set<String> = ["gzip", "x-gzip", "deflate", "br"]

    private final class Transfer {
        let request: NetworkRequest
        let progress: Progress?
        let completion: Completion
        var task: URLSessionDataTask?
        var finished = false
        var canceledByUser = false
        var failure: BridgeError?
        var response: HTTPURLResponse?
        var body = Data()
        // media
        var fd: Int32 = -1
        var target: (token: String, temp: URL, final: URL)?
        var received: Int64 = 0
        var total: Int64 = 0
        var lastProgress = Date.distantPast

        init(request: NetworkRequest, progress: Progress?, completion: @escaping Completion) {
            self.request = request
            self.progress = progress
            self.completion = completion
        }
    }

    private let storage: StorageService
    private let stateQueue = DispatchQueue(label: "io.github.hongguo.ipad.network")
    private var session: URLSession!
    private var transfers: [Int: Transfer] = [:]   // taskIdentifier → transfer
    private var byBridgeId: [Int: Int] = [:]       // bridge id → taskIdentifier

    init(storage: StorageService, configure: ((URLSessionConfiguration) -> Void)? = nil) {
        self.storage = storage
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForResource = 30 * 60
        configure?(configuration)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.underlyingQueue = stateQueue
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func invalidate() { session.invalidateAndCancel() }

    func start(_ request: NetworkRequest, progress: Progress? = nil, completion: @escaping Completion) {
        stateQueue.async { [self] in
            let transfer = Transfer(request: request, progress: progress, completion: completion)
            if byBridgeId[request.id] != nil {
                transfer.finished = true
                completion(.failure(BridgeError.invalid("请求编号重复")))
                return
            }
            let task = session.dataTask(with: request.urlRequest())
            transfer.task = task
            transfers[task.taskIdentifier] = transfer
            byBridgeId[request.id] = task.taskIdentifier
            task.resume()
        }
    }

    /// cancel(target:id)：以 ERR_CANCELED 回调；未知 id 静默忽略。
    func cancel(id: Int) {
        stateQueue.async { [self] in
            guard let identifier = byBridgeId[id], let transfer = transfers[identifier] else { return }
            transfer.canceledByUser = true
            transfer.task?.cancel()
        }
    }

    var activeCount: Int { stateQueue.sync { transfers.count } }

    // MARK: URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // 3xx + location 原样交给 JS 逐跳校验
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = transfers[dataTask.taskIdentifier], !transfer.finished else { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse else {
            fail(transfer, BridgeError(.network, "响应格式无效"))
            completionHandler(.cancel)
            return
        }
        transfer.response = http
        guard transfer.request.media else { completionHandler(.allow); return }
        guard (200..<300).contains(http.statusCode) else {
            finish(transfer, .success(["status": http.statusCode, "headers": Self.strippingTransparentEncoding(Self.normalizedHeaders(http)),
                                       "bytes": 0, "token": NSNull()]))
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > transfer.request.maxBytes {
            fail(transfer, BridgeError(.mediaTooLarge, "视频过大"))
            completionHandler(.cancel)
            return
        }
        transfer.total = max(http.expectedContentLength, 0)
        let target = storage.newEpisodeTarget()
        let fd = open(target.temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            fail(transfer, BridgeError.storage("无法创建视频缓存文件"))
            completionHandler(.cancel)
            return
        }
        transfer.fd = fd
        transfer.target = target
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfers[dataTask.taskIdentifier], !transfer.finished else { return }
        if transfer.request.media {
            guard transfer.fd >= 0 else { return }
            if transfer.received + Int64(data.count) > transfer.request.maxBytes {
                fail(transfer, BridgeError(.mediaTooLarge, "视频过大"))
                dataTask.cancel()
                return
            }
            guard Self.writeAll(transfer.fd, data) else {
                fail(transfer, BridgeError.storage("视频缓存写入失败（空间不足？）"))
                dataTask.cancel()
                return
            }
            transfer.received += Int64(data.count)
            let now = Date()
            if now.timeIntervalSince(transfer.lastProgress) >= Self.progressInterval {
                transfer.lastProgress = now
                transfer.progress?(transfer.received, transfer.total)
            }
        } else {
            if transfer.body.count + data.count > Int(transfer.request.maxBytes) {
                fail(transfer, BridgeError(.limitExceeded, "响应体超过上限"))
                dataTask.cancel()
                return
            }
            transfer.body.append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = transfers.removeValue(forKey: task.taskIdentifier) else { return }
        byBridgeId.removeValue(forKey: transfer.request.id)
        if transfer.finished { closeAndDiscard(transfer); return }
        if let error {
            let failure = transfer.canceledByUser ? BridgeError.canceled : Self.mapError(error)
            fail(transfer, failure)
            return
        }
        guard let http = transfer.response else { fail(transfer, BridgeError(.network, "未收到响应")); return }
        let headers = Self.normalizedHeaders(http)
        if transfer.request.media {
            let headers = Self.strippingTransparentEncoding(headers)
            guard let target = transfer.target, transfer.fd >= 0 else { fail(transfer, BridgeError.storage("视频缓存写入失败")); return }
            close(transfer.fd)
            transfer.fd = -1
            do {
                try storage.commitEpisode(temp: target.temp, final: target.final)
            } catch {
                fail(transfer, error as? BridgeError ?? BridgeError.storage("视频缓存写入失败"))
                return
            }
            transfer.target = nil
            transfer.progress?(transfer.received, max(transfer.total, transfer.received))
            finish(transfer, .success(["status": http.statusCode, "headers": headers, "bytes": transfer.received, "token": target.token]))
        } else {
            do {
                let final = try Self.finalizeBody(transfer.body, headers: headers, maxBytes: Int(transfer.request.maxBytes))
                finish(transfer, .success(["status": http.statusCode, "headers": final.headers, "body": HGBase64.encode(final.body),
                                           "url": transfer.request.decision.url.absoluteString]))
            } catch {
                fail(transfer, error as? BridgeError ?? BridgeError(.network, "响应解压失败"))
            }
        }
    }

    // MARK: completion helpers（均在 stateQueue）

    private func finish(_ transfer: Transfer, _ result: Result<[String: Any], BridgeError>) {
        guard !transfer.finished else { return }
        transfer.finished = true
        transfer.completion(result)
    }

    private func fail(_ transfer: Transfer, _ error: BridgeError) {
        closeAndDiscard(transfer)
        finish(transfer, .failure(error))
    }

    private func closeAndDiscard(_ transfer: Transfer) {
        if transfer.fd >= 0 { close(transfer.fd); transfer.fd = -1 }
        if let target = transfer.target { unlink(target.temp.path); transfer.target = nil }
        transfer.body = Data()
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    // MARK: header / error mapping

    /// 头名小写；set-cookie → [String]；其余单字符串。编码头的处理见 finalizeBody / strippingTransparentEncoding。
    static func normalizedHeaders(_ response: HTTPURLResponse) -> [String: Any] {
        var merged: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            guard let name = (key as? String)?.lowercased() else { continue }
            let text = (value as? String) ?? "\(value)"
            if let existing = merged[name] { merged[name] = existing + ", " + text } else { merged[name] = text }
        }
        var result: [String: Any] = [:]
        for (name, value) in merged {
            result[name] = name == "set-cookie" ? splitSetCookie(value) : value
        }
        return result
    }

    /// content-encoding 的编码列表（小写、去空白）；无该头返回 nil。
    static func contentCodings(_ headers: [String: Any]) -> [String]? {
        guard let encoding = headers["content-encoding"] as? String else { return nil }
        return encoding.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func isTransparent(_ codings: [String]) -> Bool {
        !codings.isEmpty && codings.allSatisfy { decodedEncodings.contains($0) || $0 == "identity" }
    }

    /// 媒体响应：URLSession 已透明解码的编码头删除（正文即落盘字节）。
    static func strippingTransparentEncoding(_ headers: [String: Any]) -> [String: Any] {
        guard let codings = contentCodings(headers), isTransparent(codings) else { return headers }
        var result = headers
        result.removeValue(forKey: "content-encoding")
        result.removeValue(forKey: "content-length")
        return result
    }

    /// 非媒体正文定稿：返回给 JS 的正文必须是「明确已解压的明文」。
    ///   - 无 content-encoding：原样；
    ///   - 全部为 gzip/deflate/br/identity：若正文仍是 gzip 字节（1f 8b，例如对端重复声明或未被透明解压），
    ///     原生按 maxBytes 解压，再删除 content-encoding 与 content-length；
    ///   - 含未知编码：正文与响应头都原样保留，交由调用方（如 decompress:false 的 openhongguo）处理。
    static func finalizeBody(_ body: Data, headers: [String: Any], maxBytes: Int) throws -> (body: Data, headers: [String: Any]) {
        guard let codings = contentCodings(headers), isTransparent(codings) else { return (body, headers) }
        var output = body
        if codings.contains(where: { $0 == "gzip" || $0 == "x-gzip" }), body.starts(with: [0x1f, 0x8b]) {
            do {
                output = try CryptoService.inflateGzip(body, limit: max(1, maxBytes))
            } catch let error as BridgeError where error.code == .limitExceeded {
                throw BridgeError(.limitExceeded, "响应体超过上限")
            } catch {
                output = body // 已透明解压、恰以 1f 8b 开头的二进制明文：保持原样
            }
        }
        var result = headers
        result.removeValue(forKey: "content-encoding")
        result.removeValue(forKey: "content-length")
        return (output, result)
    }

    /// CFNetwork 用 ", " 合并多条 Set-Cookie；只在逗号后紧跟 `name=` 时切分，保留 Expires=Wed, 06 Dec … 中的逗号。
    static func splitSetCookie(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        let chars = Array(value)
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if char == ",", startsCookiePair(chars, from: index + 1) {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { parts.append(trimmed) }
                current = ""
            } else {
                current.append(char)
            }
            index += 1
        }
        let trimmed = current.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { parts.append(trimmed) }
        return parts
    }

    private static func startsCookiePair(_ chars: [Character], from start: Int) -> Bool {
        var index = start
        while index < chars.count, chars[index] == " " || chars[index] == "\t" { index += 1 }
        let nameStart = index
        while index < chars.count {
            let char = chars[index]
            if char == "=" { return index > nameStart }
            if char == ";" || char == "," || char == " " || char == "\t" { return false }
            index += 1
        }
        return false
    }

    static func mapError(_ error: Error) -> BridgeError {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return BridgeError(.network, "网络请求失败") }
        switch nsError.code {
        case NSURLErrorTimedOut:
            return BridgeError(.timeout, "网络请求超时")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return BridgeError(.hostNotFound, "无法解析服务器地址")
        case NSURLErrorCannotConnectToHost:
            return BridgeError(.connectionRefused, "服务器拒绝连接")
        case NSURLErrorNetworkConnectionLost:
            return BridgeError(.connectionReset, "网络连接中断")
        case NSURLErrorNotConnectedToInternet, NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed, NSURLErrorCallIsActive:
            return BridgeError(.networkUnreachable, "当前没有可用网络")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired, NSURLErrorAppTransportSecurityRequiresSecureConnection:
            return BridgeError(.tlsFailed, "安全连接失败")
        case NSURLErrorCancelled:
            return BridgeError.canceled
        default:
            return BridgeError(.network, "网络请求失败")
        }
    }
}

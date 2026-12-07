// SPDX-License-Identifier: GPL-3.0-only
// 本机 HTTP 服务（native-protocol.js 第四节）：Network.framework，只绑定 127.0.0.1，只接受回环对端。
//   GET  /  /index.html /app.js /app.css /boot.js /wasm_exec.js      App 包内 web-assets/（无目录列表）
//   GET  /openhongguo.wasm?sid=<sid>                                 application/wasm；sid 不符 403
//   GET|HEAD /media/<token>?sid=<sid>                                video/mp4；单段 Range → 206；越界 416
// 每个连接只服务一个请求（Connection: close）；文件按 256KB 分块，上一块被网络栈接收后才读下一块（背压）。
import Foundation
import Network

final class LocalLoopbackServer {
    static let chunkSize = 256 * 1024
    static let maxConnections = 64
    static let headerTimeout: TimeInterval = 15
    static let stallTimeout: TimeInterval = 60
    static let startTimeout: TimeInterval = 2

    let webAssetsDir: URL
    let sid: String
    let storage: StorageService

    private let queue = DispatchQueue(label: "io.github.hongguo.ipad.http")
    private var listener: NWListener?
    private var running = false
    private var currentPort: UInt16 = 0
    private var connections: [ObjectIdentifier: LoopbackConnection] = [:]

    init(webAssetsDir: URL, sid: String, storage: StorageService) {
        self.webAssetsDir = webAssetsDir
        self.sid = sid
        self.storage = storage
    }

    deinit { listener?.cancel() }

    var port: UInt16 { queue.sync { currentPort } }
    var isRunning: Bool { queue.sync { running && listener != nil } }
    var origin: String { "http://127.0.0.1:\(port)" }
    var connectionCount: Int { queue.sync { connections.count } }

    /// 同步启动：优先绑定 preferredPort（仅尝试一次，不复用端点），失败立即取随机高端口；最坏耗时 2 × startTimeout。
    /// 会阻塞调用线程，必须在后台队列调用（不得在主线程或内部队列上调用）。
    @discardableResult
    func start(preferredPort: UInt16? = nil) throws -> UInt16 {
        stop()
        if let preferredPort, preferredPort >= 1024, let bound = bind(port: preferredPort) { return bound }
        guard let bound = bind(port: nil) else { throw BridgeError(.storageFailed, "本机媒体服务启动失败") }
        return bound
    }

    /// 停止监听并断开所有连接；等待旧监听真正关闭（最多 1 秒），以便随后重绑同一端口。不得在内部队列上调用。
    func stop() {
        let (old, open) = queue.sync { () -> (NWListener?, [LoopbackConnection]) in
            let snapshot = (listener, Array(connections.values))
            listener = nil
            running = false
            connections.removeAll()
            return snapshot
        }
        for connection in open { connection.cancel() }
        guard let old else { return }
        let closed = DispatchSemaphore(value: 0)
        old.stateUpdateHandler = { state in
            if case .cancelled = state { closed.signal() }
        }
        old.newConnectionHandler = nil
        old.cancel()
        _ = closed.wait(timeout: .now() + 1)
    }

    /// 回前台调用（后台队列）：监听失效（被系统回收 / 失败）时先试原端口，被占用（含 TIME_WAIT）则换随机端口，
    /// changed=true 时调用方必须用新 origin 重新注入配置并重载页面。
    func ensureRunning() throws -> (port: UInt16, changed: Bool) {
        let (alive, previous) = queue.sync { (running && listener != nil, currentPort) }
        if alive, previous != 0, Self.probe(port: previous) { return (previous, false) }
        let bound = try start(preferredPort: previous == 0 ? nil : previous)
        return (bound, bound != previous)
    }

    // MARK: listener

    private func bind(port: UInt16?) -> UInt16? {
        let parameters = NWParameters.tcp
        // 不复用端点：iOS 上所有 App 同 UID，开启复用（SO_REUSEPORT）会让其他 App 绑定同一端口分走带 sid 的请求。
        parameters.allowLocalEndpointReuse = false
        parameters.acceptLocalOnly = true
        let requested = port.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: requested)
        guard let candidate = try? NWListener(using: parameters) else { return nil }

        let ready = DispatchSemaphore(value: 0)
        var settled = false
        var boundPort: UInt16?
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            // 运行在 self.queue。
            switch state {
            case .ready:
                if !settled { settled = true; boundPort = candidate?.port?.rawValue; ready.signal() }
            case .failed, .cancelled, .waiting:
                if !settled { settled = true; ready.signal() }
                if let self, let candidate, self.listener === candidate { self.running = false }
            default:
                break
            }
        }
        candidate.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        candidate.start(queue: queue)
        let timedOut = ready.wait(timeout: .now() + Self.startTimeout) == .timedOut
        let bound: UInt16? = queue.sync {
            guard !timedOut, let value = boundPort, value != 0, port == nil || value == port else { return nil }
            listener = candidate
            running = true
            currentPort = value
            return value
        }
        if bound == nil { candidate.cancel() }
        return bound
    }

    private func accept(_ connection: NWConnection) {
        guard running, connections.count < Self.maxConnections, Self.isLoopbackPeer(connection.endpoint) else {
            connection.cancel()
            return
        }
        let router = LoopbackRouter(webAssetsDir: webAssetsDir, sid: sid, storage: storage, port: currentPort)
        let handler = LoopbackConnection(connection: connection, router: router)
        let key = ObjectIdentifier(handler)
        connections[key] = handler
        handler.onClose = { [weak self] in self?.queue.async { self?.connections.removeValue(forKey: key) } }
        handler.start()
    }

    /// 对端必须恰为 127.0.0.1（比较原始 4 字节，忽略接口标注）。
    static func isLoopbackPeer(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.rawValue == IPv4Address.loopback.rawValue
        case .name(let name, _): return name == "127.0.0.1"
        default: return false
        }
    }

    /// 非阻塞 TCP 连接探测（500ms），用于确认挂起恢复后监听套接字仍然有效。
    static func probe(port: UInt16, timeoutMs: Int32 = 500) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, timeoutMs) == 1 else { return false }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0 else { return false }
        return failure == 0
    }
}

// MARK: - 请求解析与路由（纯函数，不触碰网络）

struct LoopbackRequest {
    let method: String
    let path: String
    let query: [String: [String]]
    let headers: [String: String] // 头名小写

    /// 解析请求头块（不含末尾 \r\n\r\n）；失败返回 HTTP 状态码。
    static func parse(_ head: Data) -> Result<LoopbackRequest, LoopbackFailure> {
        guard head.count <= HGProtocol.Limits.httpHeaderBytes else { return .failure(.headerTooLarge) }
        guard let text = String(data: head, encoding: .utf8) else { return .failure(.badRequest) }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return .failure(.badRequest) }
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return .failure(.badRequest) }
        let method = parts[0], target = parts[1]
        guard !method.isEmpty, method.utf8.allSatisfy({ $0 >= 0x41 && $0 <= 0x5a }) else { return .failure(.badRequest) }
        guard target.hasPrefix("/"), target.utf8.count <= 8192,
              target.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f }), !target.contains("#") else { return .failure(.badRequest) }

        let pathPart: Substring, queryPart: Substring
        if let mark = target.firstIndex(of: "?") {
            pathPart = target[..<mark]
            queryPart = target[target.index(after: mark)...]
        } else {
            pathPart = target[...]
            queryPart = ""
        }
        let path = String(pathPart)
        let lowered = path.lowercased()
        // 拒绝路径穿越与编码分隔符（含编码点号），不做任何百分号解码。
        if path.contains("..") || path.contains("\\") || path.contains("//")
            || ["%2f", "%5c", "%2e", "%00"].contains(where: { lowered.contains($0) }) {
            return .failure(.badRequest)
        }

        var headers: [String: String] = [:]
        for line in lines {
            guard !line.isEmpty else { continue }
            guard let first = line.first, first != " ", first != "\t", let colon = line.firstIndex(of: ":") else {
                return .failure(.badRequest)
            }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy(Self.isTokenByte) else { return .failure(.badRequest) }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if ["host", "range"].contains(name), headers[name] != nil { return .failure(.badRequest) }
            headers[name] = headers[name].map { $0 + ", " + value } ?? value
        }

        var query: [String: [String]] = [:]
        for pair in queryPart.split(separator: "&") where !pair.isEmpty {
            let pieces = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = String(pieces[0]).removingPercentEncoding,
                  let value = (pieces.count > 1 ? String(pieces[1]) : "").removingPercentEncoding else { return .failure(.badRequest) }
            query[key, default: []].append(value)
        }
        return .success(LoopbackRequest(method: method, path: path, query: query, headers: headers))
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7a) || (byte >= 0x41 && byte <= 0x5a)
            || "!#$%&'*+-.^_`|~".utf8.contains(byte)
    }
}

enum LoopbackFailure: Error {
    case badRequest, headerTooLarge

    var status: Int { self == .badRequest ? 400 : 431 }
}

struct LoopbackResponse {
    enum Body {
        case none
        case data(Data)
        case file(fd: Int32, offset: Int64, length: Int64)
    }

    var status: Int
    var headers: [(String, String)]
    var body: Body

    static let reasons: [Int: String] = [
        200: "OK", 206: "Partial Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 416: "Range Not Satisfiable", 431: "Request Header Fields Too Large",
        500: "Internal Server Error", 503: "Service Unavailable",
    ]

    static func simple(_ status: Int, head: Bool = false, extra: [(String, String)] = []) -> LoopbackResponse {
        let text = Data(((reasons[status] ?? "Error") + "\n").utf8)
        return LoopbackResponse(status: status,
                                headers: [("Content-Type", "text/plain; charset=utf-8"), ("Content-Length", String(text.count))] + extra,
                                body: head ? .none : .data(text))
    }

    func serializedHead() -> Data {
        var text = "HTTP/1.1 \(status) \(Self.reasons[status] ?? "Status")\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
        text += "Cross-Origin-Resource-Policy: same-origin\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        return Data(text.utf8)
    }

    /// 释放未发送的文件描述符（HEAD 或发送失败时）。
    func releaseFile() {
        if case let .file(fd, _, _) = body { close(fd) }
    }
}

enum ByteRange: Equatable {
    case none                         // 无 Range 或语法无效 / 多段：按 RFC 9110 忽略，返回 200 全量
    case range(Int64, Int64)          // 闭区间 [start, end]
    case unsatisfiable

    static func parse(_ header: String?, size: Int64) -> ByteRange {
        guard let header else { return .none }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return .none }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return .none }
        let first = String(spec[..<dash]), last = String(spec[spec.index(after: dash)...])
        func number(_ text: String) -> Int64?? { // nil = 语法错误；.some(nil) = 数值溢出
            guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            return .some(Int64(text))
        }
        if first.isEmpty {
            guard let parsed = number(last) else { return .none }
            let suffix = parsed ?? Int64.max
            guard suffix > 0, size > 0 else { return .unsatisfiable }
            return .range(max(0, size - suffix), size - 1)
        }
        guard let parsedStart = number(first) else { return .none }
        guard let start = parsedStart else { return .unsatisfiable }
        var end = size - 1
        if !last.isEmpty {
            guard let parsedEnd = number(last) else { return .none }
            let requested = parsedEnd ?? Int64.max
            guard requested >= start else { return .none }
            end = min(requested, size - 1)
        }
        guard start < size else { return .unsatisfiable }
        return .range(start, end)
    }
}

struct LoopbackRouter {
    let webAssetsDir: URL
    let sid: String
    let storage: StorageService
    let port: UInt16

    static let contentTypes: [String: String] = [
        "index.html": "text/html; charset=utf-8", "app.js": "text/javascript; charset=utf-8",
        "app.css": "text/css; charset=utf-8", "boot.js": "text/javascript; charset=utf-8",
        "wasm_exec.js": "text/javascript; charset=utf-8", "openhongguo.wasm": "application/wasm",
    ]

    func route(_ request: LoopbackRequest) -> LoopbackResponse {
        let head = request.method == "HEAD"
        guard request.method == "GET" || head else { return .simple(405, extra: [("Allow", "GET, HEAD")]) }
        if let host = request.headers["host"], host != "127.0.0.1:\(port)" { return .simple(403, head: head) }

        if request.path == HGProtocol.Routes.wasm {
            guard sidMatches(request) else { return .simple(403, head: head) }
            return staticFile("openhongguo.wasm", head: head)
        }
        if request.path.hasPrefix(HGProtocol.Routes.mediaPrefix) {
            guard sidMatches(request) else { return .simple(403, head: head) }
            let token = String(request.path.dropFirst(HGProtocol.Routes.mediaPrefix.count))
            return media(token, range: request.headers["range"], head: head)
        }
        let name = request.path == "/" ? "index.html" : String(request.path.dropFirst())
        guard HGProtocol.Routes.staticAssets.contains(name) else { return .simple(404, head: head) }
        return staticFile(name, head: head)
    }

    /// sid 恰好出现一次且恒定时间相等。
    func sidMatches(_ request: LoopbackRequest) -> Bool {
        guard let values = request.query["sid"], values.count == 1 else { return false }
        return Self.constantTimeEquals(values[0], sid)
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        var diff = UInt64(a.count ^ b.count)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            diff |= UInt64(x ^ y)
        }
        return diff == 0
    }

    private func staticFile(_ name: String, head: Bool) -> LoopbackResponse {
        guard let (fd, size) = Self.openRegular(webAssetsDir.appendingPathComponent(name, isDirectory: false)) else {
            return .simple(404, head: head)
        }
        let response = LoopbackResponse(status: 200, headers: [
            ("Content-Type", Self.contentTypes[name] ?? "application/octet-stream"), ("Content-Length", String(size)),
        ], body: .file(fd: fd, offset: 0, length: size))
        return head ? Self.headOnly(response) : response
    }

    private func media(_ token: String, range header: String?, head: Bool) -> LoopbackResponse {
        let base: [(String, String)] = [("Content-Type", "video/mp4"), ("Accept-Ranges", "bytes")]
        guard HGProtocol.isMediaToken(token), let url = storage.resolveMediaFile(token), let (fd, size) = Self.openRegular(url) else {
            return .simple(404, head: head, extra: [("Accept-Ranges", "bytes")])
        }
        let response: LoopbackResponse
        switch ByteRange.parse(header, size: size) {
        case .none:
            response = LoopbackResponse(status: 200, headers: base + [("Content-Length", String(size))],
                                        body: .file(fd: fd, offset: 0, length: size))
        case let .range(start, end):
            let length = end - start + 1
            response = LoopbackResponse(status: 206, headers: base + [
                ("Content-Range", "bytes \(start)-\(end)/\(size)"), ("Content-Length", String(length)),
            ], body: .file(fd: fd, offset: start, length: length))
        case .unsatisfiable:
            close(fd)
            return LoopbackResponse(status: 416, headers: base + [("Content-Range", "bytes */\(size)"), ("Content-Length", "0")],
                                    body: .none)
        }
        return head ? Self.headOnly(response) : response
    }

    private static func headOnly(_ response: LoopbackResponse) -> LoopbackResponse {
        response.releaseFile()
        var copy = response
        copy.body = .none
        return copy
    }

    /// O_NOFOLLOW 打开并 fstat 确认为普通文件，避免检查与使用之间被替换。
    static func openRegular(_ url: URL) -> (Int32, Int64)? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { close(fd); return nil }
        return (fd, Int64(info.st_size))
    }
}

// MARK: - 单个连接

final class LoopbackConnection {
    private let connection: NWConnection
    private let router: LoopbackRouter
    private let queue = DispatchQueue(label: "io.github.hongguo.ipad.http.connection")
    private var buffer = Data()
    private var closed = false
    private var timer: DispatchWorkItem?
    private var openFD: Int32 = -1
    var onClose: (() -> Void)?

    init(connection: NWConnection, router: LoopbackRouter) {
        self.connection = connection
        self.router = router
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        queue.async { [self] in
            arm(LocalLoopbackServer.headerTimeout)
            receive()
        }
    }

    func cancel() { queue.async { [self] in finish() } }

    private func arm(_ seconds: TimeInterval) {
        timer?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.finish() }
        timer = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    /// TCP 可能把请求头拆成任意多段：累积直到出现 \r\n\r\n，超过 16KB 返回 431。
    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if let end = self.buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headBlock = self.buffer.subdata(in: self.buffer.startIndex..<end.lowerBound)
                self.buffer = Data()
                switch LoopbackRequest.parse(headBlock) {
                case .success(let request): self.send(self.router.route(request))
                case .failure(let failure): self.send(.simple(failure.status))
                }
                return
            }
            if self.buffer.count > HGProtocol.Limits.httpHeaderBytes {
                self.buffer = Data()
                self.send(.simple(431))
                return
            }
            if isComplete || error != nil { self.finish(); return }
            self.receive()
        }
    }

    private func send(_ response: LoopbackResponse) {
        arm(LocalLoopbackServer.stallTimeout)
        if case let .file(fd, _, _) = response.body { openFD = fd }
        connection.send(content: response.serializedHead(), completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            guard error == nil else { self.finish(); return }
            switch response.body {
            case .none: self.complete()
            case .data(let data): self.sendLast(data)
            case let .file(fd, offset, length): self.stream(fd: fd, offset: offset, remaining: length)
            }
        })
    }

    private func sendLast(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.finish() } else { self.complete() }
        })
    }

    /// 背压流式发送：每次 pread 一块，待网络栈处理完成后再读下一块，内存占用恒定。
    private func stream(fd: Int32, offset: Int64, remaining: Int64) {
        guard !closed else { return }
        guard remaining > 0 else { releaseFD(); complete(); return }
        let count = Int(min(Int64(LocalLoopbackServer.chunkSize), remaining))
        var chunk = Data(count: count)
        let filled = chunk.withUnsafeMutableBytes { raw -> Int in
            var got = 0
            while got < count {
                let n = pread(fd, raw.baseAddress! + got, count - got, off_t(offset) + off_t(got))
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                got += n
            }
            return got
        }
        guard filled == count else { finish(); return } // 文件被截断：中止连接，不发送不完整数据
        arm(LocalLoopbackServer.stallTimeout)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            guard error == nil else { self.finish(); return }
            self.stream(fd: fd, offset: offset + Int64(count), remaining: remaining - Int64(count))
        })
    }

    /// 发送 FIN 后关闭。
    private func complete() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.finish()
        })
    }

    private func releaseFD() {
        if openFD >= 0 { close(openFD); openFD = -1 }
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        timer = nil
        releaseFD()
        connection.stateUpdateHandler = nil
        connection.cancel()
        let callback = onClose
        onClose = nil
        callback?()
    }
}

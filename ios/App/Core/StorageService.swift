// SPDX-License-Identifier: GPL-3.0-only
// 本机存储：四个隔离位置，全部排除 iCloud 备份。
//   Application Support/state.json        前端状态（原子写）
//   Application Support/private/<name>    私有资料（PRIVATE_FILES 白名单，iOS 上 FileProtectionType.complete）
//   Caches/episodes/<token>               在线播放缓存（系统可回收）
//   Application Support/media/<token>     已下载剧集
// 所有令牌严格匹配 MEDIA_TOKEN_PATTERN（不含 / 与 ..），私有文件名严格白名单，杜绝路径穿越。
import Foundation

final class StorageService {
    struct Roots {
        let applicationSupport: URL
        let caches: URL

        static func standard() throws -> Roots {
            let fm = FileManager.default
            let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let caches = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            #if os(macOS)
            // macOS 下（仅用于命令行测试）避免写进共享目录根部。
            return Roots(applicationSupport: support.appendingPathComponent("io.github.hongguo.ipad", isDirectory: true),
                         caches: caches.appendingPathComponent("io.github.hongguo.ipad", isDirectory: true))
            #else
            return Roots(applicationSupport: support, caches: caches)
            #endif
        }
    }

    let stateURL: URL
    let privateDirectory: URL
    let episodesDirectory: URL
    let mediaDirectory: URL
    private let supportDirectory: URL
    private let lock = NSLock()

    static let atomicTempPrefix = ".hg-atomic-"

    init(roots: Roots) throws {
        supportDirectory = roots.applicationSupport
        stateURL = roots.applicationSupport.appendingPathComponent("state.json", isDirectory: false)
        privateDirectory = roots.applicationSupport.appendingPathComponent("private", isDirectory: true)
        mediaDirectory = roots.applicationSupport.appendingPathComponent("media", isDirectory: true)
        episodesDirectory = roots.caches.appendingPathComponent("episodes", isDirectory: true)
        for directory in [supportDirectory, privateDirectory, mediaDirectory, episodesDirectory] {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                Self.excludeFromBackup(directory)
            } catch {
                throw BridgeError.storage("无法创建本机存储目录")
            }
        }
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: privateDirectory.path)
        #endif
    }

    /// 启动清理：只删除遗留半成品（下载 / 解密 .tmp 与原子写临时文件），不触碰已持久化的 media 与在线缓存。
    @discardableResult
    func cleanupOnLaunch() -> Int {
        var removed = 0
        let fm = FileManager.default
        for directory in [episodesDirectory, mediaDirectory] {
            for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasSuffix(".tmp") || name.hasPrefix(Self.atomicTempPrefix) {
                if (try? fm.removeItem(at: directory.appendingPathComponent(name))) != nil { removed += 1 }
            }
        }
        for directory in [supportDirectory, privateDirectory] {
            for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(Self.atomicTempPrefix) {
                if (try? fm.removeItem(at: directory.appendingPathComponent(name))) != nil { removed += 1 }
            }
        }
        return removed
    }

    // MARK: state.json

    func readState() throws -> String? {
        lock.lock(); defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return nil }
        guard let data = try? Data(contentsOf: stateURL), let text = String(data: data, encoding: .utf8) else {
            throw BridgeError.storage("本机资料读取失败")
        }
        return text
    }

    func writeState(_ text: String) throws {
        let data = Data(text.utf8)
        guard data.count <= HGProtocol.Limits.stateBytes else { throw BridgeError(.limitExceeded, "本机资料过大") }
        guard (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else {
            throw BridgeError.invalid("本机资料不是合法 JSON")
        }
        lock.lock(); defer { lock.unlock() }
        try Self.atomicWrite(data, to: stateURL, protected: false)
    }

    // MARK: private/<name>

    private func privateURL(_ name: String) throws -> URL {
        guard HGProtocol.isPrivateFile(name) else { throw BridgeError.invalid("私有资料路径不在白名单内") }
        return privateDirectory.appendingPathComponent(name, isDirectory: false)
    }

    func readPrivate(_ name: String) throws -> Data? {
        let url = try privateURL(name)
        lock.lock(); defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else { throw BridgeError.storage("私有资料读取失败") }
        return data
    }

    func writePrivate(_ name: String, data: Data) throws {
        let url = try privateURL(name)
        guard data.count <= HGProtocol.Limits.privateFileBytes else { throw BridgeError(.limitExceeded, "私有资料过大") }
        lock.lock(); defer { lock.unlock() }
        try Self.atomicWrite(data, to: url, protected: true)
    }

    func deletePrivate(_ name: String) throws {
        let url = try privateURL(name)
        lock.lock(); defer { lock.unlock() }
        try Self.removeIfExists(url)
    }

    // MARK: media

    private func checkedToken(_ token: String) throws -> String {
        guard HGProtocol.isMediaToken(token) else { throw BridgeError.invalid("视频令牌无效") }
        return token
    }

    func episodeURL(_ token: String) throws -> URL {
        episodesDirectory.appendingPathComponent(try checkedToken(token), isDirectory: false)
    }

    func persistedURL(_ token: String) throws -> URL {
        mediaDirectory.appendingPathComponent(try checkedToken(token), isDirectory: false)
    }

    /// 本机 HTTP 服务 / 解密器查找令牌对应文件：先在线缓存，后已下载；不存在或非普通文件返回 nil。
    func resolveMediaFile(_ token: String) -> URL? {
        guard HGProtocol.isMediaToken(token) else { return nil }
        for directory in [episodesDirectory, mediaDirectory] {
            let url = directory.appendingPathComponent(token, isDirectory: false)
            if Self.regularFileSize(url) != nil { return url }
        }
        return nil
    }

    func mediaSize(_ token: String) throws -> Int64 {
        _ = try checkedToken(token)
        guard let url = resolveMediaFile(token) else { return 0 }
        return Self.regularFileSize(url) ?? 0
    }

    func deleteMedia(_ token: String) throws {
        let cached = try episodeURL(token), persisted = try persistedURL(token)
        try Self.removeIfExists(cached)
        try Self.removeIfExists(persisted)
    }

    func persistMedia(_ token: String) throws {
        let source = try episodeURL(token), target = try persistedURL(token)
        lock.lock(); defer { lock.unlock() }
        if Self.regularFileSize(source) == nil {
            if Self.regularFileSize(target) != nil { return } // 已持久化：幂等成功
            throw BridgeError(.notFound, "视频缓存不存在")
        }
        // Caches 与 Application Support 同属 App 容器卷，rename(2) 原子替换。
        if rename(source.path, target.path) != 0 {
            do {
                try Self.removeIfExists(target)
                try FileManager.default.copyItem(at: source, to: target)
                try FileManager.default.removeItem(at: source)
            } catch {
                throw BridgeError.storage("视频保存失败")
            }
        }
        Self.excludeFromBackup(target)
    }

    /// 仅清空 Caches/episodes（含半成品），不动已下载。
    func clearMedia() -> (files: Int, bytes: Int64) {
        var files = 0
        var bytes: Int64 = 0
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: episodesDirectory.path)) ?? [] {
            let url = episodesDirectory.appendingPathComponent(name, isDirectory: false)
            guard let size = Self.regularFileSize(url) else { continue }
            if (try? fm.removeItem(at: url)) != nil {
                files += 1
                bytes += size
            }
        }
        return (files, bytes)
    }

    /// 下载 / 解密的落盘路径：Caches/episodes/<token>.tmp，完成后由 commitEpisode 原子改名。
    func newEpisodeTarget() -> (token: String, temp: URL, final: URL) {
        let token = HGProtocol.newMediaToken()
        let final = episodesDirectory.appendingPathComponent(token, isDirectory: false)
        return (token, episodesDirectory.appendingPathComponent(token + ".tmp", isDirectory: false), final)
    }

    func commitEpisode(temp: URL, final: URL) throws {
        guard rename(temp.path, final.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw BridgeError.storage("视频缓存写入失败")
        }
        Self.excludeFromBackup(final)
    }

    // MARK: helpers

    static func regularFileSize(_ url: URL) -> Int64? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    static func removeIfExists(_ url: URL) throws {
        if unlink(url.path) != 0 && errno != ENOENT { throw BridgeError.storage("文件删除失败") }
    }

    static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    /// 原子写：同目录 O_EXCL 临时文件 → write 全量 → fsync → rename(2) 覆盖 → fsync 目录。
    static func atomicWrite(_ data: Data, to url: URL, protected: Bool) throws {
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(atomicTempPrefix + UUID().uuidString, isDirectory: false)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BridgeError.storage("本机存储写入失败") }
        var ok = true
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    ok = false
                    return
                }
                offset += written
            }
        }
        if ok && fsync(fd) != 0 { ok = false }
        close(fd)
        guard ok else {
            unlink(temp.path)
            throw BridgeError.storage("本机存储写入失败（空间不足或权限受限）")
        }
        #if os(iOS)
        if protected {
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: temp.path)
        }
        #endif
        guard rename(temp.path, url.path) == 0 else {
            unlink(temp.path)
            throw BridgeError.storage("本机存储写入失败")
        }
        let dirFD = open(directory.path, O_RDONLY | O_CLOEXEC)
        if dirFD >= 0 { fsync(dirFD); close(dirFD) }
        excludeFromBackup(url)
    }
}

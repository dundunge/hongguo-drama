// SPDX-License-Identifier: GPL-3.0-only
// 同步密码学原语：random / digest / crypt / gzip / gunzip / seal / unseal。
// AES 走 CommonCrypto（CTR 为 128 位大端计数器，与 Node/OpenSSL 逐字节一致），摘要走 CryptoKit，压缩链接系统 libz。
import Foundation
import CommonCrypto
import CryptoKit
import Security
import zlib

enum CryptoService {
    // MARK: random / digest

    static func random(length: Int) throws -> Data {
        guard length >= 1, length <= HGProtocol.Limits.randomBytes else { throw BridgeError.invalid("随机数长度无效") }
        var bytes = [UInt8](repeating: 0, count: length)
        guard SecRandomCopyBytes(kSecRandomDefault, length, &bytes) == errSecSuccess else {
            throw BridgeError(.storageFailed, "系统随机数不可用")
        }
        return Data(bytes)
    }

    static func digest(algorithm: String, data: Data) throws -> Data {
        switch algorithm {
        case "md5": return Data(Insecure.MD5.hash(data: data))
        case "sha256": return Data(SHA256.hash(data: data))
        case "sha512": return Data(SHA512.hash(data: data))
        default: throw BridgeError.invalid("不支持的摘要算法")
        }
    }

    // MARK: AES-128

    static func crypt(decrypt: Bool, algorithm: String, key: Data, iv: Data, padding: Bool, data: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 else { throw BridgeError.invalid("AES 密钥长度必须为 16 字节") }
        switch algorithm {
        case "aes-128-ctr":
            guard iv.count == kCCBlockSizeAES128 else { throw BridgeError.invalid("CTR 初始计数器必须为 16 字节") }
            var stream = try AESCTRStream(key: key, counter: iv)
            return try stream.process(data)
        case "aes-128-cbc":
            guard iv.count == kCCBlockSizeAES128 else { throw BridgeError.invalid("CBC 初始向量必须为 16 字节") }
            return try blockCrypt(decrypt: decrypt, options: padding ? CCOptions(kCCOptionPKCS7Padding) : 0, key: key, iv: iv, data: data, padding: padding)
        case "aes-128-ecb":
            let options = CCOptions(kCCOptionECBMode) | (padding ? CCOptions(kCCOptionPKCS7Padding) : 0)
            return try blockCrypt(decrypt: decrypt, options: options, key: key, iv: nil, data: data, padding: padding)
        default:
            throw BridgeError.invalid("不支持的加密算法")
        }
    }

    private static func blockCrypt(decrypt: Bool, options: CCOptions, key: Data, iv: Data?, data: Data, padding: Bool) throws -> Data {
        if (!padding || decrypt) && data.count % kCCBlockSizeAES128 != 0 {
            throw BridgeError.invalid(decrypt ? "密文长度不是 16 的倍数" : "未启用填充时明文长度必须是 16 的倍数")
        }
        if decrypt && padding && data.isEmpty { throw BridgeError.invalid("解密失败") }
        // 解密时不让 CommonCrypto 去填充（其校验比 OpenSSL 宽松），改为无填充解密后严格校验 PKCS#7。
        let stripPadding = decrypt && padding
        let options = stripPadding ? options & ~CCOptions(kCCOptionPKCS7Padding) : options
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = output.count
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    withIVPointer(iv) { ivPointer in
                        CCCrypt(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), options,
                                keyBytes.baseAddress, key.count, ivPointer, input.baseAddress, data.count,
                                out.baseAddress, capacity, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw BridgeError.invalid(decrypt ? "解密失败" : "加密失败") }
        output.count = moved
        if stripPadding {
            guard let last = output.last, last >= 1, Int(last) <= kCCBlockSizeAES128, Int(last) <= output.count,
                  output.suffix(Int(last)).allSatisfy({ $0 == last }) else {
                throw BridgeError.invalid("解密失败")
            }
            output.removeLast(Int(last))
        }
        return output
    }

    private static func withIVPointer<T>(_ iv: Data?, _ body: (UnsafeRawPointer?) -> T) -> T {
        guard let iv else { return body(nil) }
        return iv.withUnsafeBytes { body($0.baseAddress) }
    }

    // MARK: gzip / gunzip（系统 libz）

    static func gzip(_ data: Data) throws -> Data {
        guard data.count <= HGProtocol.Limits.gzipBytes else { throw BridgeError(.limitExceeded, "压缩输入超过上限") }
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw BridgeError.invalid("压缩器初始化失败")
        }
        defer { deflateEnd(&stream) }
        var output = Data()
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        var input = [UInt8](data)
        let total = input.count
        var status: Int32 = Z_OK
        try input.withUnsafeMutableBufferPointer { inPtr in
            stream.next_in = inPtr.baseAddress
            stream.avail_in = uInt(total)
            repeat {
                try buffer.withUnsafeMutableBufferPointer { outPtr in
                    stream.next_out = outPtr.baseAddress
                    stream.avail_out = uInt(chunk)
                    status = deflate(&stream, Z_FINISH)
                    guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                        throw BridgeError.invalid("压缩失败")
                    }
                    output.append(outPtr.baseAddress!, count: chunk - Int(stream.avail_out))
                }
            } while status != Z_STREAM_END
        }
        return output
    }

    /// 解压 gzip（windowBits = 15 + 32 自动识别头部）；libz 校验 CRC32 与 ISIZE；输出超过上限立即中止（防 zip 炸弹）。
    static func gunzip(_ data: Data, maxOutputLength: Int) throws -> Data {
        guard maxOutputLength >= 1, maxOutputLength <= HGProtocol.Limits.gzipBytes else {
            throw BridgeError.invalid("解压输出上限无效")
        }
        guard data.count <= HGProtocol.Limits.gzipBytes else { throw BridgeError(.limitExceeded, "压缩数据超过上限") }
        return try inflateGzip(data, limit: maxOutputLength)
    }

    /// gunzip 的内部实现（不含同步原语的 2MB 输入 / 输出约束）：NetworkService 用它把未透明解压的 gzip 正文
    /// 按 maxBytes 解压；输出超过 limit 抛 LIMIT_EXCEEDED。
    static func inflateGzip(_ data: Data, limit maxOutputLength: Int) throws -> Data {
        guard maxOutputLength >= 1 else { throw BridgeError.invalid("解压输出上限无效") }
        guard !data.isEmpty else { throw BridgeError.invalid("压缩数据为空") }
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw BridgeError.invalid("解压器初始化失败")
        }
        defer { inflateEnd(&stream) }
        var output = Data()
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        var input = [UInt8](data)
        let total = input.count
        try input.withUnsafeMutableBufferPointer { inPtr in
            stream.next_in = inPtr.baseAddress
            stream.avail_in = uInt(total)
            while true {
                var status: Int32 = Z_OK
                try buffer.withUnsafeMutableBufferPointer { outPtr in
                    stream.next_out = outPtr.baseAddress
                    stream.avail_out = uInt(chunk)
                    status = inflate(&stream, Z_NO_FLUSH)
                    let produced = chunk - Int(stream.avail_out)
                    if output.count + produced > maxOutputLength {
                        throw BridgeError(.limitExceeded, "解压结果超过上限")
                    }
                    output.append(outPtr.baseAddress!, count: produced)
                }
                switch status {
                case Z_STREAM_END:
                    // 与 Node 一致：紧随其后的 gzip 成员继续解压，其余尾随字节忽略。
                    let remaining = Int(stream.avail_in)
                    guard remaining >= 2, let next = stream.next_in, next[0] == 0x1f, next[1] == 0x8b else { return }
                    guard inflateReset(&stream) == Z_OK else { throw BridgeError.invalid("解压失败") }
                case Z_OK:
                    continue
                case Z_BUF_ERROR:
                    if stream.avail_in == 0 { throw BridgeError.invalid("压缩数据不完整") }
                    continue
                default:
                    throw BridgeError.invalid("压缩数据损坏或校验失败")
                }
            }
        }
        return output
    }
}

/// AES-128-CTR 流：counter 为完整 128 位大端计数器（与 Node/OpenSSL 一致，低 64 位溢出会进位到高 64 位并整体回绕），
/// 可跨多次 update 连续处理任意长度。
/// 注意：CommonCrypto 的 kCCModeOptionCTR_BE 只在低 64 位内递增，与 OpenSSL 不一致，因此这里用 AES-ECB 批量
/// 加密计数器块生成密钥流，再与输入异或。
struct AESCTRStream {
    private static let batchBlocks = 4096 // 每批 64KB 密钥流

    private final class State {
        let ecb: CCCryptorRef
        var counter: [UInt8]
        var keystream = [UInt8](repeating: 0, count: 16)
        var used = 16 // 当前密钥流块已消耗的字节数
        var counters = [UInt8](repeating: 0, count: AESCTRStream.batchBlocks * 16)
        var stream = [UInt8](repeating: 0, count: AESCTRStream.batchBlocks * 16)

        init(ecb: CCCryptorRef, counter: [UInt8]) {
            self.ecb = ecb
            self.counter = counter
        }

        deinit { CCCryptorRelease(ecb) }

        func increment() {
            var index = 15
            while index >= 0 {
                counter[index] &+= 1
                if counter[index] != 0 { return }
                index -= 1
            }
        }

        /// 生成 blocks 个连续计数器块的密钥流到 stream[0..<blocks*16]。
        func fill(_ blocks: Int) throws {
            for block in 0..<blocks {
                for byte in 0..<16 { counters[block * 16 + byte] = counter[byte] }
                increment()
            }
            var moved = 0
            let length = blocks * 16
            let status = counters.withUnsafeBytes { input in
                stream.withUnsafeMutableBytes { output in
                    CCCryptorUpdate(ecb, input.baseAddress, length, output.baseAddress, length, &moved)
                }
            }
            guard status == kCCSuccess, moved == length else { throw BridgeError.invalid("AES-CTR 处理失败") }
        }
    }

    private let state: State

    init(key: Data, counter: Data) throws {
        guard key.count == kCCKeySizeAES128, counter.count == kCCBlockSizeAES128 else {
            throw BridgeError.invalid("AES-CTR 参数长度无效")
        }
        var ref: CCCryptorRef?
        let status = key.withUnsafeBytes { keyBytes in
            CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeECB), CCAlgorithm(kCCAlgorithmAES),
                                    CCPadding(ccNoPadding), nil, keyBytes.baseAddress, kCCKeySizeAES128,
                                    nil, 0, 0, 0, &ref)
        }
        guard status == kCCSuccess, let ref else { throw BridgeError.invalid("AES-CTR 初始化失败") }
        state = State(ecb: ref, counter: [UInt8](counter))
    }

    mutating func process(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }
        var output = Data(count: data.count)
        try data.withUnsafeBytes { input in
            try output.withUnsafeMutableBytes { out in
                try update(input.baseAddress!, out.baseAddress!, data.count)
            }
        }
        return output
    }

    /// 原始指针版本：output 可以与 input 相同（逐字节异或），但不得部分重叠。
    func update(_ input: UnsafeRawPointer, _ output: UnsafeMutableRawPointer, _ count: Int) throws {
        let source = input.assumingMemoryBound(to: UInt8.self)
        let target = output.assumingMemoryBound(to: UInt8.self)
        var offset = 0
        // 1. 先用完上一次剩下的密钥流。
        while offset < count, state.used < 16 {
            target[offset] = source[offset] ^ state.keystream[state.used]
            state.used += 1
            offset += 1
        }
        // 2. 整块批量处理。
        while count - offset >= 16 {
            let blocks = min((count - offset) / 16, Self.batchBlocks)
            try state.fill(blocks)
            let length = blocks * 16
            state.stream.withUnsafeBufferPointer { stream in
                for index in 0..<length { target[offset + index] = source[offset + index] ^ stream[index] }
            }
            offset += length
        }
        // 3. 尾部不足一块：生成一个密钥流块并保留剩余部分给下一次 update。
        if offset < count {
            try state.fill(1)
            for index in 0..<16 { state.keystream[index] = state.stream[index] }
            state.used = 0
            while offset < count {
                target[offset] = source[offset] ^ state.keystream[state.used]
                state.used += 1
                offset += 1
            }
        }
    }
}

// MARK: - seal / unseal（AES-GCM，主密钥由可注入后端提供）

protocol SealKeyStore: AnyObject {
    /// 读取主密钥；不存在时生成并持久化。失败抛错。
    func loadOrCreateKey() throws -> SymmetricKey
}

/// 测试 / 无 Keychain 环境使用的内存后端。
final class InMemorySealKeyStore: SealKeyStore {
    private var key: SymmetricKey?
    private let lock = NSLock()
    init(key: SymmetricKey? = nil) { self.key = key }
    func loadOrCreateKey() throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        if let key { return key }
        let created = SymmetricKey(size: .bits256)
        key = created
        return created
    }
}

/// iOS 真机默认后端：Keychain 通用密码项，kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly（不随备份迁移）。
final class KeychainSealKeyStore: SealKeyStore {
    private let service: String
    private let account: String
    private let lock = NSLock()
    private var cached: SymmetricKey?

    init(service: String = "io.github.hongguo.ipad.seal", account: String = "master-key-v1") {
        self.service = service
        self.account = account
    }

    func loadOrCreateKey() throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        if let existing = try read() { cached = existing; return existing }
        let created = SymmetricKey(size: .bits256)
        let raw = created.withUnsafeBytes { Data($0) }
        var query = baseQuery()
        query[kSecValueData as String] = raw
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem, let existing = try read() { cached = existing; return existing }
        guard status == errSecSuccess else { throw Self.failure("SecItemAdd", status) }
        cached = created
        return created
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    private func read() throws -> SymmetricKey? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.failure("SecItemCopyMatching", status) }
        guard let data = item as? Data, data.count == 32 else { throw BridgeError(.sealFailed, "安全存储不可用（主密钥格式无效）") }
        return SymmetricKey(data: data)
    }

    /// 受控诊断：只带调用名与 OSStatus 数值（如 -34018 缺少钥匙串 entitlement），绝不包含密钥或凭据内容。
    static func failure(_ call: String, _ status: OSStatus) -> BridgeError {
        NSLog("[Hongguo] Keychain %@ 失败 OSStatus=%d", call, status)
        return BridgeError(.sealFailed, "\(keychainUnavailablePrefix)（\(call) OSStatus \(status)）")
    }

    static let keychainUnavailablePrefix = "安全存储不可用"
}

final class KeychainSealer {
    private let store: SealKeyStore

    init(store: SealKeyStore) { self.store = store }

    var isAvailable: Bool { (try? store.loadOrCreateKey()) != nil }

    /// UTF-8 文本 → AES.GCM.seal(...).combined（nonce 12B ‖ 密文 ‖ tag 16B）。
    func seal(_ text: String) throws -> Data {
        do {
            let key = try store.loadOrCreateKey()
            guard let combined = try AES.GCM.seal(Data(text.utf8), using: key).combined else {
                throw BridgeError(.sealFailed, "凭据加密失败")
            }
            return combined
        } catch let error as BridgeError where error.code == .sealFailed {
            throw error
        } catch {
            throw BridgeError(.sealFailed, "凭据加密失败")
        }
    }

    func unseal(_ data: Data) throws -> String {
        do {
            let key = try store.loadOrCreateKey()
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
            guard let text = String(data: plain, encoding: .utf8) else { throw BridgeError(.sealFailed, "凭据解密失败") }
            return text
        } catch let error as BridgeError where error.message.hasPrefix(KeychainSealKeyStore.keychainUnavailablePrefix) {
            throw error // 保留 Keychain OSStatus 诊断
        } catch {
            throw BridgeError(.sealFailed, "凭据解密失败")
        }
    }
}

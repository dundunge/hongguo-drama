// SPDX-License-Identifier: GPL-3.0-only
// decryptMediaFile：CENC 落盘流式解密（native-protocol.js「CENC 落盘解密规则」）。
//   P = S[0, moovOff)（已解密） ‖ newMoov ‖ S[moovOff+moovSize, end)（已解密）
// 以 256KB 窗口 pread → 就地 AES-128-CTR（iv8 ‖ 0x00×8，大端计数器）→ write，内存占用与片长无关。
import Foundation

/// 跨线程取消标记。
final class CancellationFlag {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }
}

struct DecryptJob: Equatable {
    let off: Int64
    let size: Int64
    let iv8: Data
}

struct DecryptPlan {
    let key: Data
    let jobs: [DecryptJob]
    let newMoov: Data
    let moovOff: Int64
    let moovSize: Int64
    let end: Int64

    var outputSize: Int64 { end - moovSize + Int64(newMoov.count) }
}

final class CencDecryptor {
    static let chunkSize = 256 * 1024
    private let storage: StorageService

    init(storage: StorageService) { self.storage = storage }

    /// 从桥消息解析计划（jobs 为 [[off, size, iv8Base64], …]）；格式错误报 INVALID_PLAN / INVALID_ARGUMENT。
    static func parsePlan(_ args: BridgeArgs) throws -> DecryptPlan {
        let key = try args.data("key")
        guard key.count == 16 else { throw BridgeError.invalid("解密密钥长度必须为 16 字节") }
        guard let rawJobs = args.raw["jobs"] as? [Any] else { throw BridgeError(.invalidPlan, "解密计划缺少 jobs") }
        guard rawJobs.count <= HGProtocol.Limits.decryptJobs else { throw BridgeError(.invalidPlan, "解密计划样本数超过上限") }
        var jobs: [DecryptJob] = []
        jobs.reserveCapacity(rawJobs.count)
        for item in rawJobs {
            guard let row = item as? [Any], row.count == 3,
                  let off = BridgeArgs.integer(row[0]), let size = BridgeArgs.integer(row[1]),
                  let ivText = row[2] as? String, let iv = HGBase64.decode(ivText) else {
                throw BridgeError(.invalidPlan, "解密计划条目格式无效")
            }
            jobs.append(DecryptJob(off: off, size: size, iv8: iv))
        }
        let newMoov = try args.data("newMoov")
        guard newMoov.count <= HGProtocol.Limits.moovBytes else { throw BridgeError(.invalidPlan, "新 moov 超过上限") }
        guard let moovOff = BridgeArgs.integer(args.raw["moovOff"]), let moovSize = BridgeArgs.integer(args.raw["moovSize"]),
              let end = BridgeArgs.integer(args.raw["end"]) else {
            throw BridgeError(.invalidPlan, "解密计划边界无效")
        }
        return DecryptPlan(key: key, jobs: jobs, newMoov: newMoov, moovOff: moovOff, moovSize: moovSize, end: end)
    }

    /// 计划复核：边界、上限、jobs 升序不重叠、不与 moov 相交、iv8 为 8 字节。
    static func validate(_ plan: DecryptPlan, fileSize: Int64) throws {
        let fail = { (reason: String) in BridgeError(.invalidPlan, reason) }
        guard plan.key.count == 16 else { throw fail("解密密钥长度无效") }
        guard plan.moovOff >= 0, plan.moovSize >= 0, plan.moovOff <= plan.end - plan.moovSize,
              plan.end <= fileSize else { throw fail("解密计划越界") }
        guard plan.newMoov.count <= HGProtocol.Limits.moovBytes else { throw fail("新 moov 超过上限") }
        guard plan.jobs.count <= HGProtocol.Limits.decryptJobs else { throw fail("解密计划样本数超过上限") }
        let moovEnd = plan.moovOff + plan.moovSize
        var last: Int64 = 0
        for job in plan.jobs {
            guard job.iv8.count == 8 else { throw fail("样本 IV 长度必须为 8 字节") }
            guard job.off >= 0, job.size >= 0, job.off <= plan.end - job.size else { throw fail("样本区间越界") }
            guard job.off >= last else { throw fail("样本未按偏移升序或互相重叠") }
            if job.size > 0 {
                guard job.off + job.size <= plan.moovOff || job.off >= moovEnd else { throw fail("样本与 moov 相交") }
                last = job.off + job.size
            }
        }
    }

    /// 执行解密；成功删除源文件并返回新令牌。失败 / 取消时删除半成品、保留源文件。
    func decrypt(token: String, plan: DecryptPlan, cancel: CancellationFlag) throws -> (token: String, bytes: Int64) {
        guard HGProtocol.isMediaToken(token) else { throw BridgeError.invalid("视频令牌无效") }
        guard let source = storage.resolveMediaFile(token), let fileSize = StorageService.regularFileSize(source) else {
            throw BridgeError(.notFound, "待解密视频不存在")
        }
        try Self.validate(plan, fileSize: fileSize)
        if cancel.isCancelled { throw BridgeError.canceled }

        let target = storage.newEpisodeTarget()
        let input = open(source.path, O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw BridgeError(.notFound, "待解密视频不存在") }
        defer { close(input) }
        let output = open(target.temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw BridgeError.storage("无法创建解密输出文件") }
        var outputOpen = true
        defer { if outputOpen { close(output) } }

        do {
            var writer = Writer(fd: output)
            var cursor = JobCursor(jobs: plan.jobs, key: plan.key)
            try copySegment(input: input, from: 0, to: plan.moovOff, writer: &writer, jobs: &cursor, cancel: cancel)
            try writer.write(plan.newMoov)
            try copySegment(input: input, from: plan.moovOff + plan.moovSize, to: plan.end, writer: &writer, jobs: &cursor, cancel: cancel)
            guard cursor.finished else { throw BridgeError(.invalidPlan, "解密计划存在未处理的样本") }
            guard writer.total == plan.outputSize else { throw BridgeError.storage("解密输出长度异常") }
            if cancel.isCancelled { throw BridgeError.canceled }
            guard fsync(output) == 0 else { throw BridgeError.storage("解密输出写入失败") }
            close(output)
            outputOpen = false
            try Self.verifyHeader(target.temp)
            try storage.commitEpisode(temp: target.temp, final: target.final)
        } catch {
            if outputOpen { close(output); outputOpen = false }
            unlink(target.temp.path)
            throw error
        }
        unlink(source.path)
        return (target.token, plan.outputSize)
    }

    /// 输出至少 12 字节且首个 box 为 ftyp。
    static func verifyHeader(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw BridgeError.storage("解密输出不可读") }
        defer { close(fd) }
        var header = [UInt8](repeating: 0, count: 12)
        let count = pread(fd, &header, 12, 0)
        guard count == 12, header[4] == 0x66, header[5] == 0x74, header[6] == 0x79, header[7] == 0x70 else {
            throw BridgeError(.invalidPlan, "解密结果不是有效的 MP4")
        }
    }

    // MARK: streaming

    private struct Writer {
        let fd: Int32
        var total: Int64 = 0

        mutating func write(_ data: Data) throws {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                try writeRaw(base, raw.count)
            }
        }

        mutating func writeRaw(_ base: UnsafeRawPointer, _ count: Int) throws {
            var offset = 0
            while offset < count {
                let written = Darwin.write(fd, base + offset, count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw BridgeError.storage("解密输出写入失败（空间不足？）")
                }
                offset += written
            }
            total += Int64(count)
        }
    }

    /// 按序消费 jobs；跨窗口的样本复用同一个 CTR 流。
    private struct JobCursor {
        let jobs: [DecryptJob]
        let key: Data
        var index = 0
        var active: AESCTRStream?

        var finished: Bool { active == nil && jobs[index...].allSatisfy { $0.size == 0 } }

        init(jobs: [DecryptJob], key: Data) {
            self.jobs = jobs
            self.key = key
        }

        /// 对窗口 [pos, pos+count) 内与样本相交的字节就地解密（借助 scratch 缓冲避免输入输出重叠）。
        mutating func apply(window: UnsafeMutableRawPointer, scratch: UnsafeMutableRawPointer, pos: Int64, count: Int) throws {
            let windowEnd = pos + Int64(count)
            while index < jobs.count {
                let job = jobs[index]
                if job.size == 0 { index += 1; continue }
                if job.off >= windowEnd { return }
                if active == nil {
                    var counter = job.iv8
                    counter.append(Data(count: 8))
                    active = try AESCTRStream(key: key, counter: counter)
                }
                let start = max(job.off, pos), stop = min(job.off + job.size, windowEnd)
                let offset = Int(start - pos), length = Int(stop - start)
                try active!.update(window + offset, scratch, length)
                (window + offset).copyMemory(from: scratch, byteCount: length)
                if job.off + job.size <= windowEnd {
                    active = nil
                    index += 1
                } else {
                    return
                }
            }
        }
    }

    private func copySegment(input: Int32, from start: Int64, to stop: Int64, writer: inout Writer,
                             jobs: inout JobCursor, cancel: CancellationFlag) throws {
        guard stop > start else { return }
        let size = Self.chunkSize
        let window = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { window.deallocate(); scratch.deallocate() }
        var pos = start
        while pos < stop {
            if cancel.isCancelled { throw BridgeError.canceled }
            let want = Int(min(Int64(size), stop - pos))
            var filled = 0
            while filled < want {
                let got = pread(input, window + filled, want - filled, off_t(pos) + off_t(filled))
                if got < 0 && errno == EINTR { continue }
                guard got > 0 else { throw BridgeError.storage("待解密视频读取失败") }
                filled += got
            }
            try jobs.apply(window: window, scratch: scratch, pos: pos, count: want)
            try writer.writeRaw(window, want)
            pos += Int64(want)
        }
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// 一次目录扫描的逻辑字节数；不含来源、临时文件、目录块或宿主自己的文件。
public struct BoneFileResourceStorageUsage: Equatable, Sendable {
    /// 按摘要去重的原始快照，包含目前未引用的文件。
    public let blobBytes: Int
    /// 实际存在的派生文本文件，复用原文时不重复计入。
    public let viewBytes: Int
    /// 所有可识别版本的持久元数据。
    public let metadataBytes: Int
    /// 配额口径：原文、视图和元数据之和。
    public let totalBytes: Int
    /// 总量中可由显式回收移除的部分，不能再加到总量上。
    public let reclaimableBytes: Int
}

/// Store 内部的私有目录布局。写操作在同一目录锁下完成，分页不扫描目录。
struct BoneFileResourceStorage: Sendable {
    /// 只在文件身份与状态时间均未改变时复用先前的摘要校验，不把路径当作内容证明。
    struct BlobIdentity: Equatable, Sendable {
        /// 文件系统设备与 inode 一起标识文件，状态时间用于发现原位改写。
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanoseconds: Int
    }

    /// 宿主提供的私有目录，同时作为协作写入锁的身份。
    let root: URL
    /// 本实例的导入上限；没有配额时不在导入过程中遍历存档。
    let maximumBytes: Int?
    /// 原始快照、元数据和独立转码视图分别管理。
    private var blobs: URL { root.appendingPathComponent("blobs", isDirectory: true) }
    private var metadata: URL { root.appendingPathComponent("metadata", isDirectory: true) }
    private var views: URL { root.appendingPathComponent("views", isDirectory: true) }

    /// 首次导入前建立私有目录；已有目录在提交锁内统一复核。
    func prepareForImport() throws {
        if try !directoryExists(metadata) { try withLock {} }
    }

    /// 只接受真实目录；仅不存在时返回 false，符号链接或权限错误中止操作。
    private func directoryExists(_ directory: URL) throws -> Bool {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw BoneFileResourceError.unavailable
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw BoneFileResourceError.unavailable }
        return true
    }

    /// 新目录限制为当前用户可访问；同目录初始化竞争时复查最终类型。
    private func ensureDirectory(_ directory: URL) throws {
        guard try !directoryExists(directory) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        } catch { throw BoneFileResourceError.unavailable }
        guard try directoryExists(directory) else { throw BoneFileResourceError.unavailable }
    }

    /// 使用独立打开的目录描述符协调多个实例；同步闭包内不挂起，退出或进程结束时释放。
    /// - Parameter body: 本次计量、提交或回收操作。
    /// - Returns: 已串行执行的操作结果。
    func withLock<Result>(_ body: () throws -> Result) throws -> Result {
        try Task.checkCancellation()
        guard root.isFileURL, !root.path.utf8.contains(0) else { throw BoneFileResourceError.unavailable }
        try ensureDirectory(root)
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BoneFileResourceError.unavailable }
        defer { _ = close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw BoneFileResourceError.unavailable }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        // 空布局按索引、原文、视图的顺序初始化；已有正文目录却没有索引属于数据损坏。
        if try !directoryExists(metadata) {
            guard try !directoryExists(blobs), try !directoryExists(views) else { throw BoneFileResourceError.unavailable }
            try ensureDirectory(metadata)
        }
        try ensureDirectory(blobs)
        try ensureDirectory(views)
        return try body()
    }

    /// 只对普通文件返回属性；仅路径确实不存在时返回 nil，权限错误不得当作空闲空间。
    private func fileInfo(_ url: URL) throws -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw BoneFileResourceError.unavailable
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size >= 0,
              info.st_size <= Int.max else { throw BoneFileResourceError.unavailable }
        return info
    }

    /// 返回普通文件的逻辑长度，沿用不跟随符号链接的检测。
    func fileSize(_ url: URL) throws -> Int? {
        try fileInfo(url).map { Int($0.st_size) }
    }

    /// 按原始摘要定位共享快照，不使用宿主展示名称。
    func blobURL(for reference: BoneFileResourceReference) -> URL {
        blobs.appendingPathComponent(reference.sha256 + ".blob", isDirectory: false)
    }

    /// 专用标记与旧版「摘要-编码」分离，旧视图丢失不能隐式切换到原文。
    func originalTextToken(_ reference: BoneFileResourceReference) -> String {
        reference.sha256 + "-raw-utf8"
    }

    /// 从持久标记解析读取位置，复用时要求类型、编码和原文长度一致。
    func textURL(for value: BoneFileResourceMetadata) throws -> URL {
        guard let token = value.normalizedTextPathToken else { throw BoneFileResourceError.invalidReference }
        if token == originalTextToken(value.reference) {
            guard value.originalEncoding == .utf8, value.normalizedUTF8ByteCount == value.reference.byteCount else {
                throw BoneFileResourceError.invalidReference
            }
            return blobURL(for: value.reference)
        }
        // 旧版分离视图也须绑定本条记录，语法合法的其他 token 不属于该引用。
        guard let encoding = value.originalEncoding, encoding != .automatic,
              token == value.reference.sha256 + "-" + encoding.rawValue else {
            throw BoneFileResourceError.invalidReference
        }
        return views.appendingPathComponent(token + ".utf8", isDirectory: false)
    }

    /// 依次覆盖版本、类型和最早仅按摘要命名的三种存档，首项是唯一写入位置。
    private func metadataNames(_ reference: BoneFileResourceReference) -> [String] {
        let base = reference.sha256 + "-" + reference.kind.rawValue
        return [base + "-" + reference.version + ".json", base + ".json", reference.sha256 + ".json"]
    }

    /// 解码有界记录并核对文件名。格式不明时拒绝估算引用，不能跳过后继续回收。
    private func decode(_ url: URL, size: Int) throws -> BoneFileResourceMetadata {
        guard size <= 16_384, let data = try? Data(contentsOf: url), data.count == size,
              let value = try? JSONDecoder().decode(BoneFileResourceMetadata.self, from: data),
              metadataNames(value.reference).contains(url.lastPathComponent) else {
            throw BoneFileResourceError.invalidReference
        }
        return value
    }

    /// 查找精确版本，旧式路径也可能存放同一摘要下的其他编码或类型。
    private func existing(_ reference: BoneFileResourceReference) throws -> BoneFileResourceMetadata? {
        for name in metadataNames(reference) {
            let url = metadata.appendingPathComponent(name, isDirectory: false)
            guard let size = try fileSize(url) else { continue }
            let value = try decode(url, size: size)
            if value.reference == reference { return value }
        }
        return nil
    }

    /// 恢复元数据并从同一次长度检查返回文件身份，首次读取或换文件时由 Store 重新计算摘要。
    func restore(_ reference: BoneFileResourceReference) throws -> (value: BoneFileResourceMetadata, identity: BlobIdentity) {
        do {
            guard root.isFileURL, !root.path.utf8.contains(0), try directoryExists(root),
                  try directoryExists(metadata), try directoryExists(blobs),
                  let value = try existing(reference), let info = try fileInfo(blobURL(for: reference)),
                  info.st_size == reference.byteCount else {
                throw BoneFileResourceError.expired
            }
            if reference.kind == .text {
                let text = try textURL(for: value)
                if text != blobURL(for: reference) {
                    guard try directoryExists(views), try fileSize(text) == value.normalizedUTF8ByteCount else {
                        throw BoneFileResourceError.expired
                    }
                }
            }
            #if canImport(Darwin)
            let changed = info.st_ctimespec
            #else
            let changed = info.st_ctim
            #endif
            return (value, .init(device: info.st_dev, inode: info.st_ino,
                                 seconds: changed.tv_sec, nanoseconds: changed.tv_nsec))
        } catch { throw BoneFileResourceError.expired }
    }

    /// 用已编码的实际长度检查增量；先发布正文，最后原子发布可被读取的元数据。
    /// - Parameters:
    ///   - value: 拟发布版本，命中既有版本时复用首次保存的元数据。
    ///   - original: 新原文的临时位置，已校验的共享原文不再搬运。
    ///   - view: 需要独立存储时的转码临时文件。
    /// - Returns: 可从本目录重新恢复的元数据。
    func publish(_ value: BoneFileResourceMetadata, original: URL?, view: URL?) throws -> BoneFileResourceMetadata {
        let reference = value.reference
        if let maximumBytes, maximumBytes < 0 { throw BoneFileResourceError.capacityExceeded }
        if try existing(reference) != nil { return try restore(reference).value }

        // 孤儿视图同样计入总量，复用前核实内容，不用同名残留文件替代新结果。
        var moves: [(source: URL, destination: URL, bytes: Int)] = []
        if let original { moves.append((original, blobURL(for: reference), reference.byteCount)) }
        if let view, let count = value.normalizedUTF8ByteCount {
            let destination = try textURL(for: value)
            if let size = try fileSize(destination) {
                guard size == count, FileManager.default.contentsEqual(atPath: view.path, andPath: destination.path) else {
                    throw BoneFileResourceError.expired
                }
            } else { moves.append((view, destination, count)) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        if let maximumBytes {
            var projected = try adding(inventory().usage.totalBytes, data.count)
            for move in moves { projected = try adding(projected, move.bytes) }
            guard projected <= maximumBytes else { throw BoneFileResourceError.capacityExceeded }
        }

        // 仅回滚本次成功移动的文件。元数据一旦发布，后续取消不能撤销已提交的引用。
        let destination = metadata.appendingPathComponent(metadataNames(reference)[0], isDirectory: false)
        let temporary = metadata.appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: false)
        var created: [URL] = []
        do {
            try Task.checkCancellation()
            try data.write(to: temporary, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            for move in moves {
                try FileManager.default.moveItem(at: move.source, to: move.destination)
                created.append(move.destination)
            }
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: temporary, to: destination)
            return value
        } catch {
            try? deleteFile(temporary)
            for url in created { try? deleteFile(url) }
            if error is CancellationError { throw error }
            throw BoneFileResourceError.unavailable
        }
    }

    /// 累计逻辑大小，避免受损或极大文件使总量溢出。
    private func adding(_ current: Int, _ size: Int) throws -> Int {
        guard size <= Int.max - current else { throw BoneFileResourceError.capacityExceeded }
        return current + size
    }

    /// 只枚举一层；无法列举目录时不得假定没有存档。
    private func entries(_ directory: URL) throws -> [URL] {
        do { return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch { throw BoneFileResourceError.unavailable }
    }

    /// 一次解析全部元数据，分离保留文件与本次显式撤销的精确引用。
    private func catalog(removing reference: BoneFileResourceReference? = nil) throws
        -> (bytes: Int, live: Set<String>, retired: Set<URL>, records: [URL]) {
        var bytes = 0
        // 原文与派生文件使用不同后缀；兼容大小写不敏感的应用文件系统。
        var live: Set<String> = []
        var retired: Set<URL> = []
        var records: [URL] = []
        for url in try entries(metadata) where url.pathExtension.lowercased() == "json" {
            try Task.checkCancellation()
            guard let size = try fileSize(url) else { throw BoneFileResourceError.unavailable }
            let value = try decode(url, size: size)
            bytes = try adding(bytes, size)
            var files = [blobURL(for: value.reference)]
            if value.reference.kind == .text { files.append(try textURL(for: value)) }
            if value.reference == reference {
                records.append(url)
                retired.formUnion(files)
            } else {
                live.formUnion(files.map { $0.lastPathComponent.lowercased() })
            }
        }
        return (bytes, live, retired, records)
    }

    /// 只识别 Store 确实生成的摘要和编码文件名，排除临时文件、未知格式与宿主文件。
    private func managed(_ name: String, view: Bool) -> Bool {
        let digest = name.prefix(64)
        guard digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return false
        }
        let suffix = name.dropFirst(64)
        if !view { return suffix == ".blob" }
        return BoneFileResourceEncoding.allCases.contains { $0 != .automatic && suffix == "-" + $0.rawValue + ".utf8" }
    }

    /// 以实际文件计量，不按引用数累计；返回相同快照下的可回收路径，供锁内消费。
    func inventory() throws -> (usage: BoneFileResourceStorageUsage, orphans: [URL]) {
        let index = try catalog()
        var orphans: [URL] = []
        var reclaimable = 0
        // 按目录累计普通文件大小，只把未被任何版本引用的文件加入候选。
        func measure(_ directory: URL, view: Bool) throws -> Int {
            var total = 0
            for url in try entries(directory) where managed(url.lastPathComponent, view: view) {
                try Task.checkCancellation()
                guard let size = try fileSize(url) else { throw BoneFileResourceError.unavailable }
                total = try adding(total, size)
                if !index.live.contains(url.lastPathComponent.lowercased()) {
                    orphans.append(url)
                    reclaimable = try adding(reclaimable, size)
                }
            }
            return total
        }
        let original = try measure(blobs, view: false)
        let derived = try measure(views, view: true)
        let total = try adding(adding(original, derived), index.bytes)
        return (.init(blobBytes: original, viewBytes: derived, metadataBytes: index.bytes,
                      totalBytes: total, reclaimableBytes: reclaimable), orphans)
    }

    /// 仅撤销指定版本及其不再共享的文件，不顺带清理其他孤儿。
    func remove(_ reference: BoneFileResourceReference) throws {
        let index = try catalog(removing: reference)
        guard !index.records.isEmpty else { throw BoneFileResourceError.expired }
        try Task.checkCancellation()
        for url in index.records { try deleteFile(url) }
        for url in index.retired where !index.live.contains(url.lastPathComponent.lowercased()) {
            try deleteFile(url)
        }
    }

    /// 只解除单个文件名，禁止递归删除目录，失败时不泄漏底层路径。
    func deleteFile(_ url: URL) throws {
        guard unlink(url.path) == 0 else { throw BoneFileResourceError.unavailable }
    }
}

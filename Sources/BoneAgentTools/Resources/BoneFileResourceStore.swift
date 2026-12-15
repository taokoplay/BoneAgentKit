import Foundation
import BoneAgentKit
import CryptoKit
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// 持久化文件资源存储。快照按 SHA-256 去重，元数据可在进程重启后重新加载。
public actor BoneFileResourceStore {
    public static let maximumFileBytes = 100 * 1_048_576
    public static let maximumNameBytes = 256
    public static let maximumChunkBytes = 65_536

    /// 统一持久路径、提交互斥与引用计量，不参与模型授权。
    private let storage: BoneFileResourceStorage
    /// 仅缓存本实例已验证的文件身份；快照被替换、改写或重新打开 Store 后重新校验。
    private var verifiedDigests: [String: BoneFileResourceStorage.BlobIdentity] = [:]

    /// 创建应用私有资源存储；调用方必须传入应用私有且可持久化的目录。
    /// - Parameter directory: 存储根目录，不应是用户可写的共享目录。
    public init(directory: URL) {
        self.init(directory: directory, maximumStorageBytes: nil)
    }

    /// 创建带持久化逻辑字节配额的 Store；同目录所有写入方应采用相同上限。
    /// - Parameters:
    ///   - directory: 应用私有的资源目录。
    ///   - maximumStorageBytes: 原文、派生视图与元数据的总上限；nil 不限制，负数拒绝导入。
    public init(directory: URL, maximumStorageBytes: Int?) {
        storage = BoneFileResourceStorage(root: directory, maximumBytes: maximumStorageBytes)
    }

    /// 扫描受管目录，返回含未引用文件的逻辑字节统计，不读取文件正文。
    public func storageUsage() throws -> BoneFileResourceStorageUsage {
        try storage.withLock { try storage.inventory().usage }
    }

    /// 显式回收没有任何元数据引用的受管原文与派生视图，不推断宿主会话是否过期。
    /// - Returns: 成功移除的逻辑字节数，不等于磁盘可用空间增量。
    @discardableResult
    public func collectGarbage() throws -> Int {
        try storage.withLock {
            // 全部引用解析成功后才能删除，避免因个别记录不可读误删共享文件。
            let inventory = try storage.inventory()
            for url in inventory.orphans {
                try Task.checkCancellation()
                try storage.deleteFile(url)
            }
            return inventory.usage.reclaimableBytes
        }
    }

    /// 导入文件、生成内容寻址原始快照，并在文本场景下生成 UTF-8 派生视图。
    /// - Parameters:
    ///   - source: 已获 Host 授权的本地文件 URL。
    ///   - name: 展示名称，不会作为路径使用。
    ///   - kind: 资源类型；automatic 根据文件头和扩展名做保守识别。
    ///   - encoding: 文本输入编码；非文本资源必须使用 automatic。
    ///   - maximumBytes: 原始文件大小上限。
    /// - Returns: 可跨进程恢复的资源元数据。
    public func importFile(source: URL, name: String? = nil, kind: BoneFileResourceKind? = nil,
                           encoding: BoneFileResourceEncoding = .automatic,
                           maximumBytes: Int = BoneFileResourceStore.maximumFileBytes) throws -> BoneFileResourceMetadata {
        try Task.checkCancellation()
        guard maximumBytes >= 0 else { throw BoneFileResourceError.capacityExceeded }
        guard source.isFileURL, !source.path.utf8.contains(0) else { throw BoneFileResourceError.notRegularFile }
        let input = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw BoneFileResourceError.unavailable }
        defer { _ = close(input) }
        var info = stat()
        guard fstat(input, &info) == 0 else { throw BoneFileResourceError.unavailable }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw BoneFileResourceError.notRegularFile }
        guard info.st_size >= 0, info.st_size <= maximumBytes else { throw BoneFileResourceError.capacityExceeded }

        let resolvedKind: BoneFileResourceKind
        if let kind {
            resolvedKind = kind
        } else if encoding != .automatic {
            // 用户显式选择了文本编码时，编码选择本身就是文本类型确认，不再受前缀探测限制。
            resolvedKind = .text
        } else {
            resolvedKind = try Self.detectKind(source: source, fd: input)
        }
        guard resolvedKind == .text || encoding == .automatic else { throw BoneFileResourceError.invalidRequest }
        let displayName = try Self.validatedName(name ?? source.lastPathComponent)
        try storage.prepareForImport()

        let staging = try Self.makeTemporaryFile(prefix: "bone-resource-")
        defer { _ = close(staging.fd); try? FileManager.default.removeItem(at: staging.url) }
        let digestAndCount = try Self.copyAndHash(input: input, output: staging.fd, limit: maximumBytes)
        let sha256 = digestAndCount.digest
        // 大文件校验和转码只操作私有临时快照，不占用同目录提交锁。
        let normalized = resolvedKind == .text
            ? try Self.normalizeText(source: staging.url, requested: encoding, maximumBytes: maximumBytes) : nil
        defer { if let url = normalized?.url { try? FileManager.default.removeItem(at: url) } }
        // 存储方式不进入版本摘要，原有引用和 UTF-8 字节游标保持不变。
        let version = Self.resourceVersion(sha256: sha256, kind: resolvedKind, encoding: normalized?.encoding ?? .automatic)
        let reference = try BoneFileResourceReference(id: sha256, version: version, sha256: sha256,
                                                       byteCount: digestAndCount.byteCount, kind: resolvedKind)
        let token = normalized.map { text in
            text.url == nil ? storage.originalTextToken(reference) : sha256 + "-" + text.encoding.rawValue
        }
        let value = try BoneFileResourceMetadata(name: displayName, reference: reference,
                                                 originalEncoding: normalized?.encoding,
                                                 normalizedUTF8ByteCount: normalized?.byteCount,
                                                 normalizedTextPathToken: token)
        return try storage.withLock {
            // 重复导入也要检查磁盘上的旧原文，不能将新来源的摘要当成旧文件的校验结果。
            let blob = storage.blobURL(for: reference)
            let exists = try storage.fileSize(blob) != nil
            if exists, try Self.fileDigest(at: blob) != sha256 { throw BoneFileResourceError.expired }
            return try storage.publish(value, original: exists ? nil : staging.url, view: normalized?.url)
        }
    }

    /// 从持久化元数据恢复资源；不会使用原始路径或重新取得文件授权。
    /// - Parameter reference: 之前签发的资源引用。
    /// - Returns: 当前存储中与引用完全一致的元数据。
    public func restore(_ reference: BoneFileResourceReference) throws -> BoneFileResourceMetadata {
        let (value, identity) = try storage.restore(reference)
        if verifiedDigests[reference.sha256] != identity {
            guard try Self.fileDigest(at: blobURL(for: reference)) == reference.sha256 else {
                throw BoneFileResourceError.expired
            }
            verifiedDigests[reference.sha256] = identity
        }
        return value
    }

    /// 按范围读取原始快照，不扫描文件前缀。
    /// - Parameter request: 精确资源版本和字节范围。
    /// - Returns: 有界二进制页。
    public func readBytes(_ request: BoneFileResourceByteReadRequest) throws -> BoneFileResourceBytePage {
        let value = try restore(request.reference)
        _ = value
        let fd = open(blobURL(for: request.reference).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw BoneFileResourceError.unavailable }
        defer { _ = close(fd) }
        let count = min(request.maximumBytes, request.reference.byteCount - request.offset)
        var data = Data(count: count)
        var filled = 0
        try data.withUnsafeMutableBytes { buffer in
            while filled < count {
                try Task.checkCancellation()
                let n = pread(fd, buffer.baseAddress!.advanced(by: filled), count - filled,
                               off_t(request.offset + filled))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw BoneFileResourceError.unavailable }
                filled += n
            }
        }
        return try BoneFileResourceBytePage(reference: request.reference, offset: request.offset, data: data)
    }

    /// 检查持久资源并生成对应的结构化派生视图。
    /// - Parameter reference: 精确资源版本引用。
    /// - Returns: 资源元数据及 PDF、Office 或归档目录。
    public func inspect(_ reference: BoneFileResourceReference) throws -> BoneFileResourceInspection {
        let value = try restore(reference)
        let blob = blobURL(for: reference)
        let format = try detectFormat(reference, metadata: value, blob: blob)
        switch reference.kind {
        case .pdf:
            return BoneFileResourceInspection(metadata: value, format: format,
                                              pdf: try BoneStructuredFileReaders.inspectPDF(at: blob))
        case .officeOpenXML:
            if format.protectionStatus == .passwordRequired || format.protectionStatus == .encrypted || format.protectionStatus == .unsupported {
                return BoneFileResourceInspection(metadata: value, format: format)
            }
            return BoneFileResourceInspection(metadata: value,
                                               format: format,
                                               office: try BoneStructuredFileReaders.inspectOffice(
                                                at: blob, fileExtension: URL(fileURLWithPath: value.name).pathExtension))
        case .archive:
            return BoneFileResourceInspection(metadata: value, format: format,
                                               archiveEntries: try BoneFileArchiveReader.listEntries(at: blob))
        case .text, .binary:
            return BoneFileResourceInspection(metadata: value, format: format)
        }
    }

    /// 探测已恢复资源的具体格式、编码和可用能力。
    /// - Parameter reference: 精确资源版本引用。
    /// - Returns: 绑定原始快照的格式描述。
    public func detectFormat(_ reference: BoneFileResourceReference) throws -> BoneFileResourceFormatInspection {
        let value = try restore(reference)
        return try detectFormat(reference, metadata: value, blob: blobURL(for: reference))
    }

    /// 按资源类型读取一个结构化窗口；每次调用都会重新校验持久快照。
    /// - Parameter request: 绑定引用、视图类型和有界定位信息的窗口请求。
    /// - Returns: 文本、PDF 页、Office 投影或归档条目的统一结果。
    public func readWindow(_ request: BoneFileResourceWindowRequest,
                           password: String? = nil) throws -> BoneFileResourceWindowResult {
        let value = try restore(request.reference)
        let blob = blobURL(for: request.reference)
        switch request.kind {
        case .text:
            let page = try readText(reference: request.reference, offset: request.offset,
                                    maximumBytes: request.maximumBytes)
            return BoneFileResourceWindowResult(reference: request.reference, kind: .text,
                                                text: page.text, nextOffset: page.nextOffset)
        case .pdfPage:
            guard request.reference.kind == .pdf, let pageIndex = request.pageIndex else {
                throw BoneFileResourceError.invalidRequest
            }
            let page = try BoneStructuredFileReaders.readPDFPage(at: blob, pageIndex: pageIndex,
                                                                  maximumBytes: request.maximumBytes,
                                                                  password: password)
            return BoneFileResourceWindowResult(reference: request.reference, kind: .pdfPage,
                                                text: page.text, pageIndex: page.pageIndex,
                                                isTruncated: page.isTruncated)
        case .officeText:
            guard request.reference.kind == .officeOpenXML else { throw BoneFileResourceError.invalidRequest }
            let page = try BoneStructuredFileReaders.readOfficeText(at: blob,
                                                                    fileExtension: URL(fileURLWithPath: value.name).pathExtension,
                                                                    offset: request.offset,
                                                                    maximumBytes: request.maximumBytes)
            return BoneFileResourceWindowResult(reference: request.reference, kind: .officeText,
                                                text: page.text, nextOffset: page.nextOffset)
        case .archiveEntry:
            guard request.reference.kind == .archive, let entryName = request.entryName else {
                throw BoneFileResourceError.invalidRequest
            }
            let page = try BoneFileArchiveReader.readEntry(at: blob, name: entryName,
                                                           offset: request.offset,
                                                           maximumBytes: request.maximumBytes)
            return BoneFileResourceWindowResult(reference: request.reference, kind: .archiveEntry,
                                                nextOffset: page.nextOffset, data: page.data,
                                                archiveEntry: page.entry)
        }
    }

    /// 读取 PDF 页面布局，密码只在本次调用中由 Host 临时提供。
    /// - Parameters:
    ///   - request: 绑定 PDF 资源和布局预算的请求。
    ///   - password: Host 临时提供的 PDF 密码。
    /// - Returns: 带原始引用和连续页游标的布局结果。
    public func readPDFLayout(_ request: BoneFileResourcePDFLayoutRequest,
                              password: String? = nil) throws -> BoneFileResourcePDFLayoutResult {
        guard request.reference.kind == .pdf else { throw BoneFileResourceError.invalidRequest }
        _ = try restore(request.reference)
        return try BoneStructuredFileReaders.readPDFLayout(at: blobURL(for: request.reference),
                                                           request: request, password: password)
    }

    /// 对 PDF 页面执行 OCR，密码只在本次调用中由 Host 临时提供。
    /// - Parameters:
    ///   - request: 绑定 PDF 资源和 OCR 预算的请求。
    ///   - password: Host 临时提供的 PDF 密码。
    /// - Returns: 带原始引用和连续页游标的 OCR 结果。
    public func recognizePDF(_ request: BoneFileResourceOCRRequest,
                             password: String? = nil) throws -> BoneFileResourceOCRResult {
        guard request.reference.kind == .pdf else { throw BoneFileResourceError.invalidRequest }
        _ = try restore(request.reference)
        return try BoneStructuredFileReaders.recognizePDF(at: blobURL(for: request.reference),
                                                          request: request, password: password)
    }

    /// 读取 Office 的段落、工作表/单元格或幻灯片结构，并重新校验持久快照。
    /// - Parameter request: 精确 Office 资源引用请求。
    /// - Returns: 带资源引用的结构化 Office 结果。
    public func readOfficeStructure(_ request: BoneFileResourceOfficeStructureRequest) throws
        -> BoneFileResourceOfficeStructureResult {
        let value = try restore(request.reference)
        let fileExtension = URL(fileURLWithPath: value.name).pathExtension
        let structure = try BoneStructuredFileReaders.readOfficeStructure(at: blobURL(for: request.reference),
                                                                            fileExtension: fileExtension)
        return BoneFileResourceOfficeStructureResult(reference: request.reference, structure: structure)
    }

    /// 列出归档条目；普通文本、PDF 和二进制资源不提供虚构目录。
    /// - Parameter reference: 精确归档资源版本引用。
    /// - Returns: 安全过滤后的条目目录。
    public func listEntries(_ reference: BoneFileResourceReference) throws -> [BoneFileArchiveEntry] {
        guard reference.kind == .archive else { throw BoneFileResourceError.unsupportedFormat }
        _ = try restore(reference)
        return try BoneFileArchiveReader.listEntries(at: blobURL(for: reference))
    }

    /// 读取已经规范化的文本页，复用既有 UTF-8 资源协议。
    /// - Parameter request: 现有 UTF-8 文本页请求。
    /// - Returns: 与旧 API 一致的文本页和 nextOffset。
    public func readText(reference: BoneFileResourceReference, offset: Int = 0,
                         maximumBytes: Int = 4_096) throws -> BoneToolTextResourcePage {
        guard reference.kind == .text else { throw BoneFileResourceError.unsupportedFormat }
        guard (4...65_536).contains(maximumBytes) else { throw BoneFileResourceError.invalidRequest }
        let metadata = try restore(reference)
        guard let count = metadata.normalizedUTF8ByteCount else {
            throw BoneFileResourceError.invalidReference
        }
        guard offset >= 0, offset <= count else { throw BoneToolTextResourceError.invalidReadRequest }
        let normalizedReference = try BoneToolTextResourceReference(
            id: reference.id, version: reference.version, utf8ByteCount: count
        )
        let fd = open(try storage.textURL(for: metadata).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw BoneFileResourceError.unavailable }
        defer { _ = close(fd) }
        let requested = min(maximumBytes, count - offset)
        var bytes = Data(count: requested)
        var filled = 0
        try bytes.withUnsafeMutableBytes { buffer in
            while filled < requested {
                try Task.checkCancellation()
                let n = pread(fd, buffer.baseAddress!.advanced(by: filled), requested - filled,
                               off_t(offset + filled))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw BoneFileResourceError.unavailable }
                filled += n
            }
        }
        guard bytes.first.map({ $0 & 0xc0 != 0x80 }) ?? true else { throw BoneToolTextResourceError.invalidOffset }
        let end = Self.completeUTF8Prefix(bytes)
        return try .init(reference: normalizedReference, offset: offset,
                         text: String(decoding: bytes.prefix(end), as: UTF8.self))
    }

    /// 删除一个持久资源及其派生文本视图；调用方应先撤销会话引用。
    /// - Parameter reference: 要删除的精确资源版本。
    public func remove(_ reference: BoneFileResourceReference) throws {
        try storage.withLock {
            _ = try restore(reference)
            try storage.remove(reference)
        }
        verifiedDigests.removeValue(forKey: reference.sha256)
    }

    /// 根据原始摘要、资源类型和实际解析编码生成稳定资源版本。
    /// - Parameters:
    ///   - sha256: 原始快照 SHA-256 摘要。
    ///   - kind: 资源的结构化读取类型。
    ///   - encoding: 文本实际解析编码，非文本资源使用 automatic。
    /// - Returns: 可写入资源引用的 64 个十六进制字符版本摘要。
    private static func resourceVersion(sha256: String, kind: BoneFileResourceKind,
                                        encoding: BoneFileResourceEncoding) -> String {
        let identity = sha256 + "\n" + kind.rawValue + "\n" + encoding.rawValue
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func blobURL(for reference: BoneFileResourceReference) -> URL {
        storage.blobURL(for: reference)
    }

    private static func validatedName(_ name: String) throws -> String {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= BoneFileResourceStore.maximumNameBytes, !value.contains("\0") else {
            throw BoneFileResourceError.invalidName
        }
        return value
    }

    private static func detectKind(source: URL, fd: Int32) throws -> BoneFileResourceKind {
        var header = Data(count: 8)
        let n = header.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, $0.count, 0) }
        guard n >= 0 else { throw BoneFileResourceError.unavailable }
        if n >= 5, String(data: header.prefix(5), encoding: .ascii) == "%PDF-" { return .pdf }
        if n >= 2, header[0] == 0x1F, header[1] == 0x8B { return .archive }
        if n >= 2, (header[0] == 0xFF && header[1] == 0xFE) || (header[0] == 0xFE && header[1] == 0xFF) {
            return .text
        }
        let ext = source.pathExtension.lowercased()
        if n >= 4, header[0] == 0x50, header[1] == 0x4B {
            return ["docx", "xlsx", "pptx"].contains(ext) ? .officeOpenXML : .archive
        }
        if n >= 8,
           Array(header.prefix(8)) == [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1],
           ["docx", "xlsx", "pptx"].contains(ext) {
            return .officeOpenXML
        }
        return canConfirmUTF8(fd: fd) ? .text : .binary
    }

    /// 从已验证快照生成格式描述，避免把路径或底层错误暴露到 Tool 边界。
    /// - Parameters:
    ///   - reference: 已校验的资源引用。
    ///   - metadata: 已校验的资源元数据。
    ///   - blob: 内容寻址快照路径。
    /// - Returns: 具体格式、MIME、能力和解析器身份。
    private func detectFormat(_ reference: BoneFileResourceReference,
                              metadata: BoneFileResourceMetadata,
                              blob: URL) throws -> BoneFileResourceFormatInspection {
        switch reference.kind {
        case .text:
            let encoding = metadata.originalEncoding ?? .utf8
            return try BoneFileResourceFormatInspection(
                family: .text,
                subtype: encoding.rawValue,
                mimeType: "text/plain",
                confidence: .high,
                encoding: encoding,
                capabilities: [.inspect, .readWindow, .readBytes],
                protectionStatus: .none,
                parserID: "foundation-text",
                parserVersion: "1"
            )
        case .pdf:
            let inspection = try BoneStructuredFileReaders.inspectPDF(at: blob)
            let contentIsProtected = inspection.isEncrypted && !inspection.allowsContentAccessibility
            let protectionStatus: BoneFileResourceProtectionStatus = inspection.isLocked
                ? .passwordRequired
                : (inspection.isEncrypted ? .encrypted : .none)
            let capabilities: [BoneFileResourceCapability] = inspection.isLocked || contentIsProtected
                ? [.inspect, .readBytes]
                : [.inspect, .readWindow, .readBytes, .readPDFLayout, .ocr]
            return try BoneFileResourceFormatInspection(
                family: .pdf,
                subtype: "pdf",
                mimeType: "application/pdf",
                confidence: .high,
                capabilities: capabilities,
                protectionStatus: protectionStatus,
                parserID: "pdfkit",
                parserVersion: "1",
                warnings: inspection.isEncrypted ? ["encrypted_pdf"] : []
            )
        case .officeOpenXML:
            let subtype = URL(fileURLWithPath: metadata.name).pathExtension.lowercased()
            let mimeType: String
            switch subtype {
            case "docx": mimeType = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            case "xlsx": mimeType = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            case "pptx": mimeType = "application/vnd.openxmlformats-officedocument.presentationml.presentation"
            default: throw BoneFileResourceError.unsupportedFormat
            }
            let prefix = try Self.readPrefix(at: blob, count: 8)
            let isEncryptedOffice = prefix == Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
            return try BoneFileResourceFormatInspection(
                family: .officeOpenXML,
                subtype: isEncryptedOffice ? "encrypted-office" : subtype,
                mimeType: mimeType,
                confidence: .high,
                capabilities: isEncryptedOffice ? [.inspect, .readBytes] : [.inspect, .readWindow, .structuredRead, .listEntries],
                protectionStatus: isEncryptedOffice ? .passwordRequired : .none,
                parserID: isEncryptedOffice ? nil : "ooxml",
                parserVersion: isEncryptedOffice ? nil : "1",
                warnings: isEncryptedOffice ? ["encrypted_office_container"] : []
            )
        case .archive:
            let prefix = try Self.readPrefix(at: blob, count: 2)
            let isGZIP = prefix == Data([0x1F, 0x8B])
            let encrypted: Bool
            if isGZIP {
                encrypted = false
            } else {
                encrypted = try BoneFileArchiveReader.listEntries(at: blob).contains(where: \.isEncrypted)
            }
            return try BoneFileResourceFormatInspection(
                family: .archive,
                subtype: isGZIP ? "gzip" : "zip",
                mimeType: isGZIP ? "application/gzip" : "application/zip",
                confidence: .high,
                capabilities: encrypted ? [.inspect, .listEntries] : [.inspect, .readWindow, .listEntries],
                protectionStatus: encrypted ? .encrypted : .none,
                parserID: "safe-archive",
                parserVersion: "1",
                warnings: encrypted ? ["encrypted_archive_entry"] : []
            )
        case .binary:
            return try BoneFileResourceFormatInspection(
                family: .binary,
                subtype: "binary",
                mimeType: "application/octet-stream",
                confidence: .medium,
                capabilities: [.inspect, .readBytes],
                protectionStatus: .none
            )
        }
    }

    /// 从私有快照读取固定长度前缀，用于格式身份探测。
    /// - Parameters:
    ///   - url: 已验证的快照路径。
    ///   - count: 需要读取的最大字节数。
    /// - Returns: 实际读取的前缀字节。
    private static func readPrefix(at url: URL, count: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw BoneFileResourceError.unavailable }
        defer { _ = close(fd) }
        var data = Data(count: count)
        let readCount = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, count, 0) }
        guard readCount >= 0 else { throw BoneFileResourceError.unavailable }
        data.removeSubrange(readCount..<data.count)
        return data
    }

    private static func canConfirmUTF8(fd: Int32) -> Bool {
        var buffer = Data(count: 65_536)
        let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, $0.count, 0) }
        guard n >= 0 else { return false }
        let prefix = buffer.prefix(n)
        let completeCount = completeUTF8Prefix(prefix)
        guard completeCount > 0 || prefix.isEmpty else { return false }
        return String(data: prefix.prefix(completeCount), encoding: .utf8) != nil
    }

    /// 创建应用临时目录内的私有 staging 文件；调用方负责在失败时关闭并删除。
    /// - Parameter prefix: 临时文件名前缀。
    /// - Returns: 已打开的文件描述符和路径。
    static func makeTemporaryFile(prefix: String) throws -> (fd: Int32, url: URL) {
        let directory = FileManager.default.temporaryDirectory
        var path = Array(directory.appendingPathComponent(prefix + "XXXXXX").path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw BoneFileResourceError.unavailable }
        let url = URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else {
            _ = close(fd)
            try? FileManager.default.removeItem(at: url)
            throw BoneFileResourceError.unavailable
        }
        return (fd, url)
    }

    /// 分块复制并计算 SHA-256，避免把整份文件装入内存。
    /// - Parameters:
    ///   - input: 输入文件描述符。
    ///   - output: staging 文件描述符。
    ///   - limit: 原始文件字节上限。
    /// - Returns: 原始字节数和十六进制 SHA-256。
    private static func copyAndHash(input: Int32, output: Int32, limit: Int) throws -> (byteCount: Int, digest: String) {
        var buffer = Data(count: BoneFileResourceStore.maximumChunkBytes)
        var total = 0
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let n = buffer.withUnsafeMutableBytes { pread(input, $0.baseAddress!, $0.count, off_t(total)) }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw BoneFileResourceError.unavailable }
            if n == 0 { break }
            guard n <= limit - total else { throw BoneFileResourceError.capacityExceeded }
            hasher.update(data: buffer.prefix(n))
            var written = 0
            try buffer.withUnsafeBytes { raw in
                while written < n {
                    let count = pwrite(output, raw.baseAddress!.advanced(by: written), n - written,
                                       off_t(total + written))
                    if count < 0 && errno == EINTR { try Task.checkCancellation(); continue }
                    guard count > 0 else { throw BoneFileResourceError.unavailable }
                    written += count
                }
            }
            total += n
        }
        return (total, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    /// 按用户选择或 BOM 严格解码文本，并以分块方式写出 UTF-8 派生视图。
    /// - Parameters:
    ///   - source: 已完成内容寻址复制的原始快照。
    ///   - requested: 用户选择的编码。
    ///   - maximumBytes: 规范化后 UTF-8 字节上限。
    /// - Returns: 实际编码、规范化长度和可选派生文件；无 BOM 的 UTF-8 直接复用已验证原文。
    private static func normalizeText(source: URL, requested: BoneFileResourceEncoding,
                                      maximumBytes: Int) throws -> (encoding: BoneFileResourceEncoding, byteCount: Int, url: URL?) {
        let input = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard input >= 0 else { throw BoneFileResourceError.unavailable }
        defer { _ = close(input) }
        var header = Data(count: 4)
        let headerCount = header.withUnsafeMutableBytes { pread(input, $0.baseAddress!, $0.count, 0) }
        guard headerCount >= 0 else { throw BoneFileResourceError.unavailable }
        let (encoding, skip): (BoneFileResourceEncoding, Int) = {
            let prefix = header.prefix(headerCount)
            switch requested {
            case .automatic:
                if prefix.starts(with: [0xEF, 0xBB, 0xBF]) { return (.utf8, 3) }
                if prefix.starts(with: [0xFF, 0xFE]) { return (.utf16LittleEndian, 2) }
                if prefix.starts(with: [0xFE, 0xFF]) { return (.utf16BigEndian, 2) }
                return (.utf8, 0)
            case .utf8: return (.utf8, prefix.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0)
            case .utf16LittleEndian: return (.utf16LittleEndian, prefix.starts(with: [0xFF, 0xFE]) ? 2 : 0)
            case .utf16BigEndian: return (.utf16BigEndian, prefix.starts(with: [0xFE, 0xFF]) ? 2 : 0)
            case .gbk: return (.gbk, 0)
            case .gb18030: return (.gb18030, 0)
            }
        }()
        let foundationEncoding: String.Encoding
        switch encoding {
        case .utf8: foundationEncoding = .utf8
        case .utf16LittleEndian: foundationEncoding = .utf16LittleEndian
        case .utf16BigEndian: foundationEncoding = .utf16BigEndian
        case .gbk, .gb18030:
            let charsetName = encoding == .gbk ? "GBK" : "GB18030"
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charsetName as CFString)
            guard cfEncoding != kCFStringEncodingInvalidId else { throw BoneFileResourceError.unsupportedEncoding }
            foundationEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        case .automatic: throw BoneFileResourceError.invalidEncoding
        }
        // 无需去 BOM 或转码时只验证每个完整前缀，不创建、写入或链接第二个文件。
        let staging = encoding == .utf8 && skip == 0 ? nil : try makeTemporaryFile(prefix: "bone-text-normalized-")
        defer { if let staging { _ = close(staging.fd) } }
        do {
            var inputOffset = skip
            var normalizedCount = 0
            var pending = Data()
            var sourceBuffer = Data(count: BoneFileResourceStore.maximumChunkBytes)
            while true {
                try Task.checkCancellation()
                let n = sourceBuffer.withUnsafeMutableBytes {
                    pread(input, $0.baseAddress!, $0.count, off_t(inputOffset))
                }
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw BoneFileResourceError.unavailable }
                if n == 0 { break }
                inputOffset += n
                pending.append(sourceBuffer.prefix(n))
                let decoded = try decodeCompletePrefix(pending, encoding: foundationEncoding)
                pending = decoded.remainder
                guard let staging else {
                    normalizedCount = inputOffset
                    continue
                }
                let bytes = Data(decoded.text.utf8)
                guard bytes.count <= maximumBytes - normalizedCount else { throw BoneFileResourceError.capacityExceeded }
                var written = 0
                try bytes.withUnsafeBytes { rawBytes in
                    while written < rawBytes.count {
                        let count = pwrite(staging.fd, rawBytes.baseAddress!.advanced(by: written), rawBytes.count - written,
                                           off_t(normalizedCount + written))
                        if count < 0 && errno == EINTR { try Task.checkCancellation(); continue }
                        guard count > 0 else { throw BoneFileResourceError.unavailable }
                        written += count
                    }
                }
                normalizedCount += bytes.count
            }
            guard pending.isEmpty else { throw BoneFileResourceError.invalidEncoding }
            return (encoding, normalizedCount, staging?.url)
        } catch {
            if let staging { try? FileManager.default.removeItem(at: staging.url) }
            throw error
        }
    }

    /// 严格解码一个分块的完整前缀，保留最多 8 个可能跨块的编码字节。
    /// - Parameters:
    ///   - data: 上一块尾部与当前块拼接的数据。
    ///   - encoding: 已确定的 Foundation 编码。
    /// - Returns: 可安全输出的文本及下一块继续使用的尾部。
    private static func decodeCompletePrefix(_ data: Data, encoding: String.Encoding) throws -> (text: String, remainder: Data) {
        if data.isEmpty { return ("", Data()) }
        for length in stride(from: data.count, through: max(0, data.count - 8), by: -1) {
            let prefix = data.prefix(length)
            if let text = String(data: prefix, encoding: encoding) {
                let remainder = Data(data.dropFirst(length))
                guard remainder.count <= 8 || !text.isEmpty else { throw BoneFileResourceError.invalidEncoding }
                return (text, remainder)
            }
        }
        throw BoneFileResourceError.invalidEncoding
    }

    /// 流式计算持久 blob 的 SHA-256，恢复时用于 fail-closed 完整性校验。
    /// - Parameter url: 已存在的私有 blob 路径。
    /// - Returns: 小写十六进制 SHA-256。
    private static func fileDigest(at url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw BoneFileResourceError.unavailable }
        defer { _ = close(fd) }
        var buffer = Data(count: BoneFileResourceStore.maximumChunkBytes)
        var offset = 0
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, $0.count, off_t(offset)) }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw BoneFileResourceError.unavailable }
            if n == 0 { break }
            hasher.update(data: buffer.prefix(n))
            offset += n
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func completeUTF8Prefix(_ bytes: Data) -> Int {
        guard !bytes.isEmpty, bytes[bytes.count - 1] >= 0x80 else { return bytes.count }
        var start = bytes.count - 1
        while start > max(0, bytes.count - 4), bytes[start] & 0xC0 == 0x80 { start -= 1 }
        let lead = bytes[start]
        let width = (0xC2...0xDF).contains(lead) ? 2 : (0xE0...0xEF).contains(lead) ? 3 : (0xF0...0xF4).contains(lead) ? 4 : 1
        return bytes.count - start < width ? start : bytes.count
    }
}

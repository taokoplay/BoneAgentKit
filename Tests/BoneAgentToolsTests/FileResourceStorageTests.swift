import Foundation
import XCTest
@testable import BoneAgentTools

/// 验证持久资源的逻辑容量、共享引用和显式回收；每个用例独占临时目录。
@MainActor
final class FileResourceStorageTests: XCTestCase {
    /// 统计仅包含受管文件；GC 返回释放的逻辑字节，并保留有效引用和无关文件。
    func testUsageAndGarbageCollectionCountOnlyManagedFiles() async throws {
        // 私有根目录同时容纳来源和 Store，退出时统一清理。
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.bin")
        let payload = Data([1, 2, 3, 4])
        try payload.write(to: source)
        let directory = root.appendingPathComponent("store")
        let store = BoneFileResourceStore(directory: directory)
        let resource = try await store.importFile(source: source, name: "data.bin", kind: .binary)
        // 受管孤儿名称合法，但没有 metadata 引用；无关文件不能计入容量。
        let orphanBlob = directory.appendingPathComponent("blobs/" + String(repeating: "a", count: 64) + ".blob")
        let orphanView = directory.appendingPathComponent("views/" + String(repeating: "b", count: 64) + "-utf8.utf8")
        let unrelated = directory.appendingPathComponent("blobs/notes.txt")
        try Data(repeating: 7, count: 5).write(to: orphanBlob)
        try Data(repeating: 8, count: 9).write(to: orphanView)
        try Data(repeating: 9, count: 100).write(to: unrelated)
        // 从实际 JSON 字节计算期望值，避免把编码器排版固定进测试。
        let snapshot = try Self.snapshot(directory)
        let expectedMetadataBytes = snapshot.filter { $0.key.hasPrefix("metadata/") }.values.reduce(0) { $0 + $1.count }
        let usage: BoneFileResourceStorageUsage = try await store.storageUsage()
        XCTAssertEqual(usage.blobBytes, payload.count + 5)
        XCTAssertEqual(usage.viewBytes, 9)
        XCTAssertGreaterThan(expectedMetadataBytes, 0)
        XCTAssertEqual(usage.metadataBytes, expectedMetadataBytes)
        XCTAssertEqual(usage.totalBytes, usage.blobBytes + usage.viewBytes + usage.metadataBytes)
        XCTAssertEqual(usage.reclaimableBytes, 14)
        let reclaimed = try await store.collectGarbage()
        let after = try await store.storageUsage()
        let restored = try await store.restore(resource.reference)
        let repeated = try await store.collectGarbage()
        XCTAssertEqual(reclaimed, 14)
        XCTAssertEqual(usage.totalBytes - after.totalBytes, reclaimed)
        XCTAssertEqual(after.reclaimableBytes, 0)
        XCTAssertEqual(repeated, 0)
        XCTAssertEqual(restored.reference, resource.reference)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanBlob.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanView.path))
    }

    /// 恰好等于上限允许提交，重复导入不重复计量，超限不能破坏已有引用。
    func testExactQuotaDeduplicationAndRejectedImportAreAtomic() async throws {
        // 用无配额 Store 校准一份资源的完整占用，包含 metadata。
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.bin")
        try Data(repeating: 1, count: 32).write(to: source)
        let calibration = BoneFileResourceStore(directory: root.appendingPathComponent("calibration"))
        _ = try await calibration.importFile(source: source, name: "data.bin", kind: .binary)
        let required = try await calibration.storageUsage().totalBytes
        let directory = root.appendingPathComponent("exact")
        let store = BoneFileResourceStore(directory: directory, maximumStorageBytes: required)
        let resource = try await store.importFile(source: source, name: "data.bin", kind: .binary)
        let duplicate = try await store.importFile(source: source, name: "data.bin", kind: .binary)
        let usage = try await store.storageUsage()
        XCTAssertEqual(duplicate.reference, resource.reference)
        XCTAssertEqual(usage.totalBytes, required)
        // 不同内容必须新增资源；失败前后逐字节比较所有资源文件。
        let before = try Self.snapshot(directory)
        try Data(repeating: 2, count: 32).write(to: source)
        let admitted = try await Self.importIfCapacityAllows(store, source: source)
        let restored = try await store.restore(resource.reference)
        XCTAssertFalse(admitted)
        XCTAssertEqual(try Self.snapshot(directory), before)
        XCTAssertEqual(restored.reference, resource.reference)
        // 少一个字节也应拒绝，确保配额没有遗漏 metadata。
        let insufficient = BoneFileResourceStore(directory: root.appendingPathComponent("insufficient"), maximumStorageBytes: required - 1)
        try Data(repeating: 1, count: 32).write(to: source)
        let rejected = try await Self.importIfCapacityAllows(insufficient, source: source)
        let rejectedUsage = try await insufficient.storageUsage()
        XCTAssertFalse(rejected)
        XCTAssertEqual(rejectedUsage.totalBytes, 0)
    }

    /// UTF-16 派生视图和孤儿都占用配额；显式 GC 后才释放孤儿容量。
    func testQuotaIncludesDerivedViewsAndOrphansUntilCollection() async throws {
        // 非 UTF-8 原文必需独立派生视图，不依赖 UTF-8 单份存储策略。
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        let payload = try XCTUnwrap("容量测试".data(using: .utf16LittleEndian))
        try payload.write(to: source)
        let calibration = BoneFileResourceStore(directory: root.appendingPathComponent("calibration"))
        _ = try await calibration.importFile(source: source, name: "data.txt", kind: .text, encoding: .utf16LittleEndian)
        let required = try await calibration.storageUsage()
        XCTAssertEqual(required.blobBytes, payload.count)
        XCTAssertEqual(required.viewBytes, "容量测试".utf8.count)
        let directory = root.appendingPathComponent("limited")
        // 模拟提交原文后、元数据发布前退出，保留空的 metadata 目录。
        _ = try await BoneFileResourceStore(directory: directory).storageUsage()
        let orphan = directory.appendingPathComponent("blobs/" + String(repeating: "c", count: 64) + ".blob")
        try Data(repeating: 3, count: 11).write(to: orphan)
        let store = BoneFileResourceStore(directory: directory, maximumStorageBytes: required.totalBytes)
        let before = try Self.snapshot(directory)
        do {
            _ = try await store.importFile(source: source, name: "data.txt", kind: .text, encoding: .utf16LittleEndian)
            XCTFail("孤儿占用配额时应拒绝导入")
        } catch {
            XCTAssertEqual(error as? BoneFileResourceError, .capacityExceeded)
        }
        XCTAssertEqual(try Self.snapshot(directory), before)
        let reclaimed = try await store.collectGarbage()
        XCTAssertEqual(reclaimed, 11)
        _ = try await store.importFile(source: source, name: "data.txt", kind: .text, encoding: .utf16LittleEndian)
        let usage = try await store.storageUsage()
        XCTAssertEqual(usage.totalBytes, required.totalBytes)
        XCTAssertEqual(usage.viewBytes, required.viewBytes)
    }

    /// 不同解析版本共享同一 blob；删除其中一个版本后另一版本仍能读取。
    func testRemovingOneReferencePreservesSharedBlobAndTextView() async throws {
        // 同一 UTF-16 文件分别作为二进制和文本导入，产生两份 metadata 和一个 blob。
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        let payload = try XCTUnwrap("共享正文".data(using: .utf16LittleEndian))
        try payload.write(to: source)
        let store = BoneFileResourceStore(directory: root.appendingPathComponent("store"))
        let binary = try await store.importFile(source: source, name: "data.bin", kind: .binary)
        let text = try await store.importFile(source: source, name: "data.txt", kind: .text, encoding: .utf16LittleEndian)
        let before = try await store.storageUsage()
        XCTAssertEqual(binary.reference.sha256, text.reference.sha256)
        XCTAssertNotEqual(binary.reference.version, text.reference.version)
        XCTAssertEqual(before.blobBytes, payload.count)
        try await store.remove(binary.reference)
        let page = try await store.readText(reference: text.reference)
        let remaining = try await store.storageUsage()
        let reclaimed = try await store.collectGarbage()
        XCTAssertEqual(page.text, "共享正文")
        XCTAssertEqual(remaining.blobBytes, payload.count)
        XCTAssertEqual(remaining.viewBytes, "共享正文".utf8.count)
        XCTAssertLessThan(remaining.metadataBytes, before.metadataBytes)
        XCTAssertEqual(reclaimed, 0)
        try await store.remove(text.reference)
        let empty = try await store.storageUsage()
        XCTAssertEqual(empty.totalBytes, 0)
    }

    /// 任意 metadata JSON 解码失败时，GC 和删除都必须先失败，不能部分删除。
    func testMalformedMetadataPreventsCollectionAndRemovalWithoutMutation() async throws {
        // 使用非摘要文件名，验证保护范围是所有 metadata/*.json。
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.bin")
        try Data([1, 2, 3]).write(to: source)
        let directory = root.appendingPathComponent("store")
        let store = BoneFileResourceStore(directory: directory)
        let resource = try await store.importFile(source: source, name: "data.bin", kind: .binary)
        let orphan = directory.appendingPathComponent("blobs/" + String(repeating: "d", count: 64) + ".blob")
        try Data([4, 5]).write(to: orphan)
        try Data("{invalid".utf8).write(to: directory.appendingPathComponent("metadata/notes.json"))
        let before = try Self.snapshot(directory)
        do {
            _ = try await store.collectGarbage()
            XCTFail("损坏的 metadata 必须阻止回收")
        } catch {}
        XCTAssertEqual(try Self.snapshot(directory), before)
        do {
            try await store.remove(resource.reference)
            XCTFail("损坏的 metadata 必须阻止删除")
        } catch {}
        XCTAssertEqual(try Self.snapshot(directory), before)
        let restored = try await store.restore(resource.reference)
        XCTAssertEqual(restored.reference, resource.reference)
    }

    /// 受管目录和受管文件均拒绝符号链接，防止统计或回收越过 Store 边界。
    func testManagedSymlinksAreRejectedWithoutTouchingTargets() async throws {
        // 链接目标与 Store 同属测试根目录，但位于 Store 外部。
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let sentinel = outside.appendingPathComponent("sentinel")
        let payload = Data("不得改动".utf8)
        try payload.write(to: sentinel)
        // 依次覆盖目录链接和三类标准受管文件链接。
        for (index, path) in ["blobs", "views", "metadata",
                              "blobs/" + String(repeating: "e", count: 64) + ".blob",
                              "views/" + String(repeating: "e", count: 64) + "-utf8.utf8",
                              "metadata/entry.json"].enumerated() {
            // 每种链接单独建 Store，避免前一处错误掩盖后一处错误。
            let directory = root.appendingPathComponent("store-\(index)")
            let link = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: index < 3 ? outside : sentinel)
            let store = BoneFileResourceStore(directory: directory)
            do {
                _ = try await store.storageUsage()
                XCTFail("容量统计必须拒绝符号链接：\(path)")
            } catch {}
            do {
                _ = try await store.collectGarbage()
                XCTFail("回收必须拒绝符号链接：\(path)")
            } catch {}
            XCTAssertEqual(try Data(contentsOf: sentinel), payload)
            XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        }
    }

    /// 即使 JSON 可以解码，也不能根据错指其他文件的标记删除原有视图。
    func testMismatchedViewTokenPreventsCleanup() async throws {
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data([0xEF, 0xBB, 0xBF, 65]).write(to: source)
        let directory = root.appendingPathComponent("store")
        let store = BoneFileResourceStore(directory: directory)
        let value = try await store.importFile(source: source, encoding: .utf8)
        // 名称和长度都合法，但标记与当前摘要、编码不一致。
        let other = try BoneFileResourceMetadata(name: value.name, reference: value.reference, originalEncoding: .utf8,
                                                 normalizedUTF8ByteCount: 1, normalizedTextPathToken: "unrelated")
        let records = try FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("metadata"),
                                                                  includingPropertiesForKeys: nil)
        try JSONEncoder().encode(other).write(to: XCTUnwrap(records.first))
        try Data([66]).write(to: directory.appendingPathComponent("views/unrelated.utf8"))
        let before = try Self.snapshot(directory)
        do {
            _ = try await store.collectGarbage()
            XCTFail("不一致的索引不能作为回收依据")
        } catch {}
        do {
            try await store.remove(value.reference)
            XCTFail("错误标记不能授权删除无关文件")
        } catch {}
        XCTAssertEqual(try Self.snapshot(directory), before)
    }

    /// 元数据目录整体丢失不代表所有快照已撤销，不能补建空目录后直接回收。
    func testLostMetadataDirectoryDoesNotTurnEveryBlobIntoGarbage() async throws {
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("仍被引用".utf8).write(to: source)
        let directory = root.appendingPathComponent("store")
        let store = BoneFileResourceStore(directory: directory)
        let value = try await store.importFile(source: source, kind: .text)
        // 仅在本用例的目录中暂时移开完整索引，随后恢复以验证原文仍可用。
        let metadata = directory.appendingPathComponent("metadata")
        let backup = root.appendingPathComponent("backup")
        try FileManager.default.moveItem(at: metadata, to: backup)
        do {
            _ = try await store.collectGarbage()
            XCTFail("缺少索引目录不得回收")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: metadata.path))
        try FileManager.default.moveItem(at: backup, to: metadata)
        let text = try await BoneFileResourceStore(directory: directory).readText(reference: value.reference)
        XCTAssertEqual(text.text, "仍被引用")
    }

    /// 历史 UTF-8 双份布局的三种文件名都应保留独立视图，不允许重复导入时隐式迁移。
    func testLegacyUTF8MetadataRetainsItsViewUntilExplicitRemoval() async throws {
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        let bytes = Data("旧的正文".utf8)
        try bytes.write(to: source)
        let directory = root.appendingPathComponent("store")
        let store = BoneFileResourceStore(directory: directory)
        let value = try await store.importFile(source: source, kind: .text)
        let ref = value.reference
        let token = ref.sha256 + "-utf8"
        // 重建旧 Store 实际使用的分离视图与元数据，引用身份保持不变。
        let legacy = try BoneFileResourceMetadata(name: value.name, reference: ref, originalEncoding: .utf8,
                                                  normalizedUTF8ByteCount: bytes.count, normalizedTextPathToken: token)
        try bytes.write(to: directory.appendingPathComponent("views/\(token).utf8"))
        let names = ["\(ref.sha256)-text-\(ref.version).json", "\(ref.sha256)-text.json", "\(ref.sha256).json"]
        for (index, name) in names.enumerated() {
            if index > 0 { try FileManager.default.removeItem(at: directory.appendingPathComponent("metadata/\(names[index - 1])")) }
            try JSONEncoder().encode(legacy).write(to: directory.appendingPathComponent("metadata/\(name)"))
            let reopened = BoneFileResourceStore(directory: directory)
            let imported = try await reopened.importFile(source: source, encoding: .utf8)
            let reclaimed = try await reopened.collectGarbage()
            let page = try await reopened.readText(reference: ref)
            XCTAssertEqual(imported, legacy)
            XCTAssertEqual(reclaimed, 0)
            XCTAssertEqual(page.text, "旧的正文")
        }
        try await store.remove(ref)
        let remaining = try await store.storageUsage()
        XCTAssertEqual(remaining.totalBytes, 0)
    }

    /// 同目录不同 Store 并发导入时，只有一份资源的预算只能成功提交一次。
    func testConcurrentStoresEnforceOneSharedQuota() async throws {
        // 相同长度的内容和名称使两种资源独立导入时占用一致。
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let firstSource = root.appendingPathComponent("first.bin")
        let secondSource = root.appendingPathComponent("second.bin")
        try Data(repeating: 1, count: 1_024).write(to: firstSource)
        try Data(repeating: 2, count: 1_024).write(to: secondSource)
        let calibration = BoneFileResourceStore(directory: root.appendingPathComponent("calibration"))
        _ = try await calibration.importFile(source: firstSource, name: "data.bin", kind: .binary)
        let required = try await calibration.storageUsage().totalBytes
        let directory = root.appendingPathComponent("shared")
        let first = BoneFileResourceStore(directory: directory, maximumStorageBytes: required)
        let second = BoneFileResourceStore(directory: directory, maximumStorageBytes: required)
        // 非隔离帮助方法只捕获 Sendable 的 actor 和 URL，不跨任务传递 XCTestCase。
        async let firstResult = Self.importIfCapacityAllows(first, source: firstSource)
        async let secondResult = Self.importIfCapacityAllows(second, source: secondSource)
        let results = try await [firstResult, secondResult]
        let usage = try await first.storageUsage()
        let reclaimed = try await second.collectGarbage()
        XCTAssertEqual(results.filter { $0 }.count, 1)
        XCTAssertEqual(usage.totalBytes, required)
        XCTAssertEqual(usage.blobBytes, 1_024)
        XCTAssertEqual(usage.reclaimableBytes, 0)
        XCTAssertEqual(reclaimed, 0)
    }

    /// 创建独立测试目录；无入参，返回需由调用方 defer 清理的目录 URL。
    private static func makeDirectory() throws -> URL {
        // UUID 防止并行用例共享文件，统一前缀便于失败时定位。
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FileResourceStorageTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// 读取资源子目录的逐字节快照；入参为 Store 根目录，返回相对路径到内容的映射。
    private static func snapshot(_ directory: URL) throws -> [String: Data] {
        // 只记录资源文件，排除实现可能创建的目录锁文件。
        var result: [String: Data] = [:]
        for name in ["blobs", "views", "metadata"] {
            // 尚未创建的子目录没有可持久化资源。
            let child = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: child.path) else { continue }
            for file in try FileManager.default.contentsOfDirectory(at: child, includingPropertiesForKeys: nil) {
                result[name + "/" + file.lastPathComponent] = try Data(contentsOf: file)
            }
        }
        return result
    }

    /// 尝试二进制导入；入参是 Store 和来源 URL，成功返回 true，仅容量不足返回 false。
    nonisolated private static func importIfCapacityAllows(_ store: BoneFileResourceStore, source: URL) async throws -> Bool {
        do {
            _ = try await store.importFile(source: source, name: "data.bin", kind: .binary)
            return true
        } catch BoneFileResourceError.capacityExceeded {
            return false
        }
    }
}

import Foundation
import XCTest
import BoneAgentTools

/// 公开持久 Store 的离线基线；常规测试跳过，由脚本在独立进程中显式开启。
final class FileResourceBaselineTests: XCTestCase {
    /// 写出 100 MiB 非稀疏 ASCII 文件，验证真实导入及首、中、尾分页并输出分阶段指标。
    func testSynthetic100MiBImportAndPaging() async throws {
        guard ProcessInfo.processInfo.environment["BONE_RESOURCE_BASELINE"] == "1" else {
            throw XCTSkip("Run bash Scripts/check-resource-baseline.sh")
        }
        // 独立目录只保存本用例数据；正常或断言失败返回后均清理。
        let root = try XCTUnwrap(ProcessInfo.processInfo.environment["BONE_BASELINE_WORKDIR"])
        let directory = URL(fileURLWithPath: root).appendingPathComponent("file-resource-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        // 来源文件与持久 Store 分开计量，防止把来源副本误算作 SDK 存储。
        let source = directory.appendingPathComponent("synthetic.txt")
        let storeDirectory = directory.appendingPathComponent("store")
        let totalBytes = 100 * 1_048_576
        let pageBytes = 4_096
        let markers = [0: "BONE-HEAD", totalBytes / 2: "BONE-MIDDLE", totalBytes - pageBytes: "BONE-TAIL"]
        let fixtureStart = ProcessInfo.processInfo.systemUptime
        XCTAssertTrue(FileManager.default.createFile(atPath: source.path, contents: nil))
        let writer = try FileHandle(forWritingTo: source)
        do {
            // 固定小缓冲区顺序写出全部字节，不使用 truncate 或整文件 Data。
            let block = Data(repeating: 0x78, count: pageBytes)
            for offset in stride(from: 0, to: totalBytes, by: pageBytes) {
                var page = block
                if let marker = markers[offset] { page.replaceSubrange(0..<marker.utf8.count, with: marker.utf8) }
                try writer.write(contentsOf: page)
            }
            try writer.synchronize()
            try writer.close()
        } catch {
            try? writer.close()
            throw error
        }
        let fixtureSeconds = ProcessInfo.processInfo.systemUptime - fixtureStart
        let store = BoneFileResourceStore(directory: storeDirectory)
        let importStart = ProcessInfo.processInfo.systemUptime
        let metadata = try await store.importFile(source: source, kind: .text, encoding: .utf8)
        let importSeconds = ProcessInfo.processInfo.systemUptime - importStart
        XCTAssertEqual(metadata.reference.byteCount, totalBytes)
        XCTAssertEqual(metadata.normalizedUTF8ByteCount, totalBytes)

        // 新实例首次尾读包含完整性校验，但不宣称 OS 缓存冷启动或跨进程恢复。
        let reopened = BoneFileResourceStore(directory: storeDirectory)
        let firstReadStart = ProcessInfo.processInfo.systemUptime
        let tail = try await reopened.readText(reference: metadata.reference, offset: totalBytes - pageBytes, maximumBytes: pageBytes)
        let firstReadSeconds = ProcessInfo.processInfo.systemUptime - firstReadStart
        XCTAssertTrue(tail.text.hasPrefix("BONE-TAIL"))
        XCTAssertEqual(tail.text.utf8.count, pageBytes)
        XCTAssertNil(tail.nextOffset)
        for offset in [0, totalBytes / 2] {
            let page = try await reopened.readText(reference: metadata.reference, offset: offset, maximumBytes: pageBytes)
            XCTAssertTrue(page.text.hasPrefix(try XCTUnwrap(markers[offset])))
            XCTAssertEqual(page.offset, offset)
            XCTAssertEqual(page.text.utf8.count, pageBytes)
            XCTAssertEqual(page.nextOffset, offset + pageBytes)
        }
        // 在计时前生成预期页，避免把循环构造 256 份文本的开销算进分页。
        let ordinaryPage = String(repeating: "x", count: pageBytes)
        let markerPage = "BONE-MIDDLE" + ordinaryPage.dropFirst("BONE-MIDDLE".utf8.count)
        let pagingStart = ProcessInfo.processInfo.systemUptime
        var returnedBytes = 0
        for index in 0..<256 {
            let offset = totalBytes / 2 + index * pageBytes
            let page = try await reopened.readText(reference: metadata.reference, offset: offset, maximumBytes: pageBytes)
            XCTAssertEqual(page.offset, offset)
            XCTAssertEqual(page.text.utf8.count, pageBytes)
            XCTAssertEqual(page.nextOffset, offset + pageBytes)
            XCTAssertEqual(page.text, index == 0 ? markerPage : ordinaryPage)
            returnedBytes += page.text.utf8.count
        }
        let pagingSeconds = ProcessInfo.processInfo.systemUptime - pagingStart
        XCTAssertEqual(returnedBytes, 256 * pageBytes)
        // 删除来源后仍能读取，证明读取来自持久快照；不把它称为生产跨进程验收。
        let sourceUsage = try Self.fileUsage(source)
        XCTAssertEqual(sourceUsage.logical, totalBytes)
        try FileManager.default.removeItem(at: source)
        let restoredHead = try await reopened.readText(reference: metadata.reference, maximumBytes: pageBytes)
        XCTAssertTrue(restoredHead.text.hasPrefix("BONE-HEAD"))
        let (logicalBytes, allocatedBytes, fileCount) = try Self.storeUsage(storeDirectory)
        // 独立遍历与公开用量交叉验证，允许少量元数据增长，但不能恢复为双份正文。
        let usage = try await reopened.storageUsage()
        XCTAssertGreaterThan(fileCount, 0)
        XCTAssertEqual(usage.totalBytes, logicalBytes)
        XCTAssertEqual(usage.blobBytes, totalBytes)
        XCTAssertEqual(usage.viewBytes, 0)
        XCTAssertEqual(usage.reclaimableBytes, 0)
        XCTAssertLessThan(logicalBytes, totalBytes + 64 * 1_024)
        print("BASELINE_METRIC {\"case\":\"file-resource\",\"source_bytes\":\(totalBytes),\"source_allocated_bytes\":\(sourceUsage.allocated),\"store_logical_bytes\":\(logicalBytes),\"store_allocated_bytes\":\(allocatedBytes),\"store_files\":\(fileCount),\"fixture_seconds\":\(fixtureSeconds),\"import_seconds\":\(importSeconds),\"new_instance_first_tail_seconds\":\(firstReadSeconds),\"warm_pages\":256,\"returned_page_bytes\":\(returnedBytes),\"warm_paging_seconds\":\(pagingSeconds)}")
    }

    /// 在同步作用域内遍历指定 Store，返回逻辑字节数、已分配字节数和普通文件数。
    private static func storeUsage(_ directory: URL) throws -> (Int, Int, Int) {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]))
        var logicalBytes = 0
        var allocatedBytes = 0
        var fileCount = 0
        for case let file as URL in files {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let usage = try Self.fileUsage(file)
            logicalBytes += usage.logical
            allocatedBytes += usage.allocated
            fileCount += 1
        }
        return (logicalBytes, allocatedBytes, fileCount)
    }

    /// 根据文件 URL 返回逻辑大小和文件系统报告的分配大小；不包含目录块或 APFS 共享块归属。
    private static func fileUsage(_ url: URL) throws -> (logical: Int, allocated: Int) {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
        return (try XCTUnwrap(values.fileSize), try XCTUnwrap(values.totalFileAllocatedSize))
    }
}

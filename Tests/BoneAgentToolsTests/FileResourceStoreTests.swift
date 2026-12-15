import Foundation
import XCTest
import BoneAgentKit
@testable import BoneAgentTools
import zlib

final class FileResourceStoreTests: XCTestCase {
    /// 在测试结束后删除私有资源目录，避免跨用例复用快照。
    private func withStore(_ body: (URL, BoneFileResourceStore) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root, BoneFileResourceStore(directory: root))
    }

    /// 写入临时来源文件并在回调结束后清理，返回 URL 供导入测试使用。
    private func withSource(_ data: Data, _ body: (URL) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url)
    }

    /// 生成一个无压缩 ZIP，测试只依赖标准库，不依赖宿主 zip 命令。
    private func makeStoredZIP(name: String, data: Data) -> Data {
        makeStoredZIP(entries: [(name, data)])
    }

    /// 生成包含多个无压缩条目的 ZIP，供 Office 结构化解析测试使用。
    private func makeStoredZIP(entries: [(String, Data)]) -> Data {
        func append16(_ value: UInt16, to output: inout Data) {
            output.append(UInt8(value & 0xff)); output.append(UInt8(value >> 8))
        }
        func append32(_ value: UInt32, to output: inout Data) {
            append16(UInt16(value & 0xffff), to: &output); append16(UInt16(value >> 16), to: &output)
        }
        var output = Data()
        var centralDirectory = Data()
        for (name, data) in entries {
            let nameData = Data(name.utf8)
            let checksum = data.withUnsafeBytes { raw in
                UInt32(zlib.crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)))
            }
            let localOffset = UInt32(output.count)
            append32(0x04034b50, to: &output)
            append16(20, to: &output); append16(0, to: &output); append16(0, to: &output)
            append16(0, to: &output); append16(0, to: &output)
            append32(checksum, to: &output); append32(UInt32(data.count), to: &output); append32(UInt32(data.count), to: &output)
            append16(UInt16(nameData.count), to: &output); append16(0, to: &output)
            output.append(nameData); output.append(data)

            append32(0x02014b50, to: &centralDirectory)
            append16(20, to: &centralDirectory); append16(20, to: &centralDirectory)
            append16(0, to: &centralDirectory); append16(0, to: &centralDirectory)
            append16(0, to: &centralDirectory); append16(0, to: &centralDirectory)
            append32(checksum, to: &centralDirectory)
            append32(UInt32(data.count), to: &centralDirectory); append32(UInt32(data.count), to: &centralDirectory)
            append16(UInt16(nameData.count), to: &centralDirectory); append16(0, to: &centralDirectory); append16(0, to: &centralDirectory)
            append16(0, to: &centralDirectory); append16(0, to: &centralDirectory)
            append32(0, to: &centralDirectory); append32(localOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }
        let centralOffset = UInt32(output.count)
        output.append(centralDirectory)
        let centralSize = UInt32(output.count) - centralOffset
        append32(0x06054b50, to: &output)
        append16(0, to: &output); append16(0, to: &output)
        append16(UInt16(entries.count), to: &output); append16(UInt16(entries.count), to: &output)
        append32(centralSize, to: &output); append32(centralOffset, to: &output); append16(0, to: &output)
        return output
    }

    /// 生成一个包含单个 raw deflate 条目的 ZIP，验证流式展开读取路径。
    /// - Parameters:
    ///   - name: ZIP 条目名。
    ///   - data: 用于大小和 CRC 声明的原始字节。
    ///   - compressedData: 可选 raw deflate 字节；省略时复用 archive body 夹具。
    /// - Returns: 包含一个 deflate 条目的完整 ZIP 字节。
    private func makeDeflatedZIP(name: String, data: Data, compressedData: Data? = nil) -> Data {
        func append16(_ value: UInt16, to output: inout Data) {
            output.append(UInt8(value & 0xff)); output.append(UInt8(value >> 8))
        }
        func append32(_ value: UInt32, to output: inout Data) {
            append16(UInt16(value & 0xffff), to: &output); append16(UInt16(value >> 16), to: &output)
        }
        let nameData = Data(name.utf8)
        // 可注入跨页夹具，同时保留已有固定解压样本的默认行为。
        let compressed = compressedData ?? Data(base64Encoded: "SyxKzsgsS1VIyk+pBAA=")!
        let checksum = data.withUnsafeBytes { raw in
            UInt32(zlib.crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)))
        }
        var output = Data()
        append32(0x04034b50, to: &output)
        append16(20, to: &output); append16(0, to: &output); append16(8, to: &output)
        append16(0, to: &output); append16(0, to: &output)
        append32(checksum, to: &output); append32(UInt32(compressed.count), to: &output); append32(UInt32(data.count), to: &output)
        append16(UInt16(nameData.count), to: &output); append16(0, to: &output)
        output.append(nameData); output.append(compressed)
        let centralOffset = UInt32(output.count)
        append32(0x02014b50, to: &output)
        append16(20, to: &output); append16(20, to: &output); append16(0, to: &output); append16(8, to: &output)
        append16(0, to: &output); append16(0, to: &output); append32(checksum, to: &output)
        append32(UInt32(compressed.count), to: &output); append32(UInt32(data.count), to: &output)
        append16(UInt16(nameData.count), to: &output); append16(0, to: &output); append16(0, to: &output)
        append16(0, to: &output); append16(0, to: &output); append32(0, to: &output); append32(0, to: &output)
        output.append(nameData)
        let centralSize = UInt32(output.count) - centralOffset
        append32(0x06054b50, to: &output)
        append16(0, to: &output); append16(0, to: &output); append16(1, to: &output); append16(1, to: &output)
        append32(centralSize, to: &output); append32(centralOffset, to: &output); append16(0, to: &output)
        return output
    }

    /// 生成带 data descriptor 的无压缩 ZIP，覆盖常见流式打包器输出。
    private func makeDataDescriptorZIP(name: String, data: Data, corruptDescriptor: Bool = false) -> Data {
        func append16(_ value: UInt16, to output: inout Data) {
            output.append(UInt8(value & 0xff)); output.append(UInt8(value >> 8))
        }
        func append32(_ value: UInt32, to output: inout Data) {
            append16(UInt16(value & 0xffff), to: &output); append16(UInt16(value >> 16), to: &output)
        }
        let nameData = Data(name.utf8)
        let checksum = data.withUnsafeBytes { raw in
            UInt32(zlib.crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)))
        }
        var output = Data()
        append32(0x04034b50, to: &output)
        append16(20, to: &output); append16(0x0008, to: &output); append16(0, to: &output)
        append16(0, to: &output); append16(0, to: &output)
        append32(0, to: &output); append32(0, to: &output); append32(0, to: &output)
        append16(UInt16(nameData.count), to: &output); append16(0, to: &output)
        output.append(nameData); output.append(data)
        append32(0x08074b50, to: &output)
        append32(corruptDescriptor ? checksum ^ 1 : checksum, to: &output)
        append32(UInt32(data.count), to: &output); append32(UInt32(data.count), to: &output)
        let centralOffset = UInt32(output.count)
        append32(0x02014b50, to: &output)
        append16(20, to: &output); append16(20, to: &output); append16(0x0008, to: &output); append16(0, to: &output)
        append16(0, to: &output); append16(0, to: &output); append32(checksum, to: &output)
        append32(UInt32(data.count), to: &output); append32(UInt32(data.count), to: &output)
        append16(UInt16(nameData.count), to: &output); append16(0, to: &output); append16(0, to: &output)
        append16(0, to: &output); append16(0, to: &output); append32(0, to: &output); append32(0, to: &output)
        output.append(nameData)
        let centralSize = UInt32(output.count) - centralOffset
        append32(0x06054b50, to: &output)
        append16(0, to: &output); append16(0, to: &output); append16(1, to: &output); append16(1, to: &output)
        append32(centralSize, to: &output); append32(centralOffset, to: &output); append16(0, to: &output)
        return output
    }

    /// 生成最小可读 PDF，供 PDFKit 页级读取回归使用。
    private func makeMinimalPDF() -> Data {
        let objects = [
            "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
            "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n",
            "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>\nendobj\n",
            "4 0 obj\n<< /Length 44 >>\nstream\nBT /F1 24 Tf 72 720 Td (Hello PDF) Tj ET\nendstream\nendobj\n",
            "5 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n",
        ]
        var data = Data("%PDF-1.4\n".utf8)
        var offsets = [0]
        for object in objects {
            offsets.append(data.count)
            data.append(contentsOf: object.utf8)
        }
        let xrefOffset = data.count
        data.append(contentsOf: "xref\n0 6\n0000000000 65535 f \n".utf8)
        for offset in offsets.dropFirst() {
            data.append(contentsOf: String(format: "%010d 00000 n \n", offset).utf8)
        }
        data.append(contentsOf: "trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8)
        return data
    }

    /// GB18030 导入后只保留 UTF-8 视图，分页结果不要求调用方理解原始编码。
    func testGB18030NormalizesToUTF8AndRestoresAcrossStoreInstances() async throws {
        try await withStore { root, store in
            let source = Data([0xD6, 0xD0, 0xB9, 0xFA]) // 中国
            try await withSource(source) { url in
                let metadata = try await store.importFile(source: url, name: "legacy.txt", encoding: .gb18030)
                XCTAssertEqual(metadata.originalEncoding, .gb18030)
                XCTAssertEqual(metadata.normalizedUTF8ByteCount, "中国".utf8.count)
                let page = try await store.readText(reference: metadata.reference, maximumBytes: 64)
                XCTAssertEqual(page.text, "中国")

                let restored = try await BoneFileResourceStore(directory: root).restore(metadata.reference)
                XCTAssertEqual(restored, metadata)
            }
        }
    }

    /// 同一原始字节按不同资源类型导入时，两个引用必须拥有独立 metadata 并可分别恢复。
    func testSameBytesDifferentKindsKeepIndependentMetadata() async throws {
        try await withStore { root, store in
            let sourceData = Data("same bytes".utf8)
            try await withSource(sourceData) { url in
                let text = try await store.importFile(source: url, name: "same.txt", kind: .text,
                                                       encoding: .automatic)
                let binary = try await store.importFile(source: url, name: "same.bin", kind: .binary)

                XCTAssertEqual(text.reference.sha256, binary.reference.sha256)
                XCTAssertEqual(text.reference.kind, .text)
                XCTAssertEqual(binary.reference.kind, .binary)

                let restoredText = try await BoneFileResourceStore(directory: root).restore(text.reference)
                let restoredBinary = try await BoneFileResourceStore(directory: root).restore(binary.reference)
                XCTAssertEqual(restoredText.name, "same.txt")
                XCTAssertEqual(restoredBinary.name, "same.bin")

                let page = try await BoneFileResourceStore(directory: root).readText(reference: text.reference,
                                                                                       maximumBytes: 64)
                XCTAssertEqual(page.text, "same bytes")
            }
        }
    }

    /// UTF-16 BOM 会被识别并转换，原始 BOM 不进入规范化正文。
    func testUTF16BOMNormalizesWithoutBOMInOutput() async throws {
        try await withStore { _, store in
            try await withSource(Data([0xFF, 0xFE, 0x0D, 0x54, 0x0A, 0x00])) { url in
                let metadata = try await store.importFile(source: url, encoding: .automatic)
                XCTAssertEqual(metadata.originalEncoding, .utf16LittleEndian)
                let page = try await store.readText(reference: metadata.reference, maximumBytes: 64)
                XCTAssertEqual(page.text, "名\n")
            }
        }
    }

    /// 非文本文件保留原始字节，并支持从中间偏移直接读取。
    func testBinaryResourceReadsBoundedRange() async throws {
        try await withStore { _, store in
            let bytes = Data((0..<100).map(UInt8.init))
            try await withSource(bytes) { url in
                let metadata = try await store.importFile(source: url, kind: .binary)
                let request = try BoneFileResourceByteReadRequest(reference: metadata.reference, offset: 40, maximumBytes: 12)
                let page = try await store.readBytes(request)
                XCTAssertEqual(page.offset, 40)
                XCTAssertEqual(page.data, Data((40..<52).map(UInt8.init)))
                XCTAssertEqual(page.nextOffset, 52)
            }
        }
    }

    /// 持久 blob 被篡改后，新进程模拟实例必须拒绝恢复。
    func testRestoreRejectsTamperedBlob() async throws {
        try await withStore { root, store in
            try await withSource(Data("stable".utf8)) { url in
                let metadata = try await store.importFile(source: url)
                let blob = root.appendingPathComponent("blobs/")
                    .appendingPathComponent(metadata.reference.sha256 + ".blob")
                try Data("changed".utf8).write(to: blob)
                do {
                    _ = try await BoneFileResourceStore(directory: root).restore(metadata.reference)
                    XCTFail("篡改后的 blob 不应恢复")
                } catch let error as BoneFileResourceError {
                    XCTAssertEqual(error, .expired)
                }
            }
        }
    }

    /// 等长替换已校验快照后，同一实例也不能从原文复用路径返回错误正文。
    func testWarmUTF8ReadRejectsSameSizeReplacement() async throws {
        try await withStore { root, store in
            try await withSource(Data("stable".utf8)) { url in
                let value = try await store.importFile(source: url, encoding: .utf8)
                let first = try await store.readText(reference: value.reference)
                XCTAssertEqual(first.text, "stable")
                // 长度不变但文件身份已替换，不允许沿用之前的摘要缓存。
                let blob = root.appendingPathComponent("blobs/\(value.reference.sha256).blob")
                try Data("broken".utf8).write(to: blob, options: .atomic)
                do {
                    _ = try await store.readText(reference: value.reference)
                    XCTFail("被替换的原文不能进入文本页")
                } catch let error as BoneFileResourceError { XCTAssertEqual(error, .expired) }
            }
        }
    }

    /// 父进程删除原始文件后，独立子进程仍能恢复文本派生视图和二进制原始快照。
    func testResourceSnapshotSurvivesIndependentProcessRestart() async throws {
        // 创建跨进程测试专用目录，父进程和子进程共享同一份持久化快照。
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 写入超过一个固定 I/O 块的文本来源，覆盖长文件分页恢复路径。
        let text = String(repeating: "跨进程长文件读取\n", count: 8_000) + "文件末尾"
        let textSource = root.appendingPathComponent("source.txt")
        try Data(text.utf8).write(to: textSource)
        let binary = Data((0..<131_072).map { UInt8($0 % 251) })
        let binarySource = root.appendingPathComponent("source.bin")
        try binary.write(to: binarySource)

        // 在父进程导入并提交 metadata，随后删除原始文件以证明恢复不依赖原路径。
        let metadataStore = BoneFileResourceStore(directory: root)
        let textMetadata = try await metadataStore.importFile(source: textSource, name: "long.txt", kind: .text)
        let binaryMetadata = try await metadataStore.importFile(source: binarySource, name: "payload.bin", kind: .binary)
        try FileManager.default.removeItem(at: textSource)
        try FileManager.default.removeItem(at: binarySource)

        // 通过私有测试文件传递引用和期望字节，避免把正文放进子进程参数或环境变量。
        let referencesURL = root.appendingPathComponent("child-references.json")
        let expectedTextURL = root.appendingPathComponent("child-expected.txt")
        let expectedBinaryURL = root.appendingPathComponent("child-expected.bin")
        let references = [textMetadata.reference, binaryMetadata.reference]
        try JSONEncoder().encode(references).write(to: referencesURL)
        try Data(text.utf8).write(to: expectedTextURL)
        try binary.write(to: expectedBinaryURL)

        // 使用 XCTest 工具重新加载测试 bundle，避免直接执行 bundle 内的测试二进制造成递归等待。
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xctest", "-XCTest", "FileResourceStoreTests/testChildRestoresResourceSnapshot",
                             Bundle(for: FileResourceStoreTests.self).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment
        environment["BONE_FILE_RESOURCE_CHILD_ROOT"] = root.path
        environment["BONE_FILE_RESOURCE_CHILD_REFERENCES"] = referencesURL.path
        environment["BONE_FILE_RESOURCE_CHILD_EXPECTED_TEXT"] = expectedTextURL.path
        environment["BONE_FILE_RESOURCE_CHILD_EXPECTED_BINARY"] = expectedBinaryURL.path
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        // 启动独立进程并等待恢复测试完成。
        try process.run()
        process.waitUntilExit()
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let outputText = String(decoding: outputData, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, outputText)
        XCTAssertTrue(outputText.contains("BONE_RESOURCE_CHILD_OK"), outputText)
    }

    /// 子进程测试入口只在父进程通过环境变量传入恢复上下文时执行。
    func testChildRestoresResourceSnapshot() async throws {
        // 普通测试运行不应执行子进程专用断言。
        guard let rootPath = ProcessInfo.processInfo.environment["BONE_FILE_RESOURCE_CHILD_ROOT"],
              let referencesPath = ProcessInfo.processInfo.environment["BONE_FILE_RESOURCE_CHILD_REFERENCES"],
              let expectedTextPath = ProcessInfo.processInfo.environment["BONE_FILE_RESOURCE_CHILD_EXPECTED_TEXT"],
              let expectedBinaryPath = ProcessInfo.processInfo.environment["BONE_FILE_RESOURCE_CHILD_EXPECTED_BINARY"] else {
            throw XCTSkip("仅由独立恢复子进程执行")
        }

        // 子进程重新创建 Store，模拟应用重启后首次恢复时的完整性校验。
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let referencesData = try Data(contentsOf: URL(fileURLWithPath: referencesPath))
        let expectedText = String(decoding: try Data(contentsOf: URL(fileURLWithPath: expectedTextPath)), as: UTF8.self)
        let expectedBinary = try Data(contentsOf: URL(fileURLWithPath: expectedBinaryPath))
        let references = try JSONDecoder().decode([BoneFileResourceReference].self, from: referencesData)
        XCTAssertEqual(references.count, 2)
        let store = BoneFileResourceStore(directory: root)
        let textReference = try XCTUnwrap(references.first(where: { $0.kind == .text }))
        let binaryReference = try XCTUnwrap(references.first(where: { $0.kind == .binary }))

        // 分页读取完整规范化文本，证明派生视图也能跨进程恢复。
        let textMetadata = try await store.restore(textReference)
        XCTAssertEqual(textMetadata.originalEncoding, .utf8)
        var recoveredText = Data()
        var textOffset = 0
        while true {
            let page = try await store.readText(reference: textReference, offset: textOffset, maximumBytes: 4_096)
            recoveredText.append(contentsOf: page.text.utf8)
            guard let nextOffset = page.nextOffset else { break }
            textOffset = nextOffset
        }
        XCTAssertEqual(String(decoding: recoveredText, as: UTF8.self), expectedText)

        // 从原始 blob 读取有界窗口并计算摘要，证明恢复使用的是内容寻址快照。
        let binaryMetadata = try await store.restore(binaryReference)
        XCTAssertEqual(binaryMetadata.reference.byteCount, expectedBinary.count)
        let binaryOffset = 65_000
        let binaryPage = try await store.readBytes(try BoneFileResourceByteReadRequest(
            reference: binaryReference, offset: binaryOffset, maximumBytes: 65_536))
        XCTAssertEqual(binaryPage.data, expectedBinary.subdata(in: binaryOffset..<(binaryOffset + binaryPage.data.count)))
        print("BONE_RESOURCE_CHILD_OK")
    }

    /// 独立恢复进程发现 blob 内容与引用摘要不一致时必须 fail closed。
    func testIndependentProcessRejectsTamperedSnapshot() async throws {
        // 创建跨进程测试专用目录并提交一份最小二进制快照。
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.bin")
        try Data("original snapshot".utf8).write(to: source)
        let store = BoneFileResourceStore(directory: root)
        let metadata = try await store.importFile(source: source, name: "payload.bin", kind: .binary)
        let referencesURL = root.appendingPathComponent("child-references.json")
        try JSONEncoder().encode([metadata.reference]).write(to: referencesURL)

        // 篡改内容寻址 blob，模拟进程重启期间的磁盘损坏或非预期写入。
        let blobURL = root.appendingPathComponent("blobs", isDirectory: true)
            .appendingPathComponent(metadata.reference.sha256 + ".blob")
        try Data("tampered snapshot".utf8).write(to: blobURL)

        // 通过独立 XCTest 进程重新执行恢复入口，验证首次校验不会信任旧进程缓存。
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xctest", "-XCTest", "FileResourceStoreTests/testChildRejectsTamperedSnapshot",
                             Bundle(for: FileResourceStoreTests.self).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment
        environment["BONE_FILE_RESOURCE_CHILD_ROOT"] = root.path
        environment["BONE_FILE_RESOURCE_CHILD_REFERENCES"] = referencesURL.path
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        // 启动独立进程并验证固定错误分类。
        try process.run()
        process.waitUntilExit()
        let outputText = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, outputText)
        XCTAssertTrue(outputText.contains("BONE_RESOURCE_TAMPERED_OK"), outputText)
    }

    /// 子进程验证损坏快照被恢复入口拒绝。
    func testChildRejectsTamperedSnapshot() async throws {
        // 普通测试运行不应执行子进程专用断言。
        guard let rootPath = ProcessInfo.processInfo.environment["BONE_FILE_RESOURCE_CHILD_ROOT"],
              let referencesPath = ProcessInfo.processInfo.environment["BONE_FILE_RESOURCE_CHILD_REFERENCES"] else {
            throw XCTSkip("仅由独立恢复子进程执行")
        }

        // 子进程重新创建 Store，并要求摘要校验失败时返回 expired。
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let references = try JSONDecoder().decode([BoneFileResourceReference].self,
                                                    from: Data(contentsOf: URL(fileURLWithPath: referencesPath)))
        let reference = try XCTUnwrap(references.first)
        do {
            _ = try await BoneFileResourceStore(directory: root).restore(reference)
            XCTFail("损坏快照不能被恢复")
        } catch let error as BoneFileResourceError {
            XCTAssertEqual(error, .expired)
            print("BONE_RESOURCE_TAMPERED_OK")
        }
    }

    /// 自动与显式 UTF-8 导入只保存原文，移除来源后新实例仍可按原始字节分页。
    func testUTF8UsesOneSnapshotAfterReopen() async throws {
        try await withStore { root, store in
            // 四字节标量跨块，块内的 U+FEFF 是正文，不是文件头。
            let prefix = String(repeating: "a", count: BoneFileResourceStore.maximumChunkBytes - 2)
            let suffix = "😀\u{FEFF}中文\r\n"
            let bytes = Data((prefix + suffix).utf8)
            try await withSource(bytes) { url in
                let imported = try await store.importFile(source: url)
                let repeated = try await store.importFile(source: url, encoding: .utf8)
                XCTAssertEqual(imported.reference, repeated.reference)
                XCTAssertEqual(imported.normalizedUTF8ByteCount, bytes.count)
                try FileManager.default.removeItem(at: url)
                // 独立枚举，避免计量 API 自己漏算副本导致误通过。
                let views = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("views").path)
                XCTAssertTrue(views.isEmpty)
                let reopened = BoneFileResourceStore(directory: root)
                let text = try await reopened.readText(reference: imported.reference, offset: prefix.utf8.count)
                XCTAssertEqual(text.text, suffix)
                let raw = try await reopened.readBytes(.init(reference: imported.reference, offset: prefix.utf8.count, maximumBytes: 64))
                XCTAssertEqual(raw.data, Data(suffix.utf8))
            }
        }
    }

    /// 文件前缀合法不代表全文合法，截断尾部与错误续字节均不得发布。
    func testUTF8RejectsInvalidSuffixAfterValidChunk() async throws {
        try await withStore { root, store in
            // 首块完整合法，错误只能在下一块被发现。
            let prefix = Data(repeating: 65, count: BoneFileResourceStore.maximumChunkBytes)
            for tail in [Data([0xF0, 0x9F]), Data([0xE4, 0x20, 0xAD])] {
                try await withSource(prefix + tail) { url in
                    do {
                        _ = try await store.importFile(source: url, kind: .text)
                        XCTFail("非法 UTF-8 尾部不应通过导入")
                    } catch let error as BoneFileResourceError { XCTAssertEqual(error, .invalidEncoding) }
                }
            }
            for directory in ["metadata", "blobs", "views"] {
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(directory).path).isEmpty)
            }
        }
    }

    /// UTF-8 BOM 只从文本页剥离；派生视图缺失时不能退回包含 BOM 的原文。
    func testUTF8BOMKeepsSeparateViewAndOriginalBytes() async throws {
        try await withStore { root, store in
            // 原始文件头多出三字节，页偏移以剥离后的中文正文为准。
            let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("中文".utf8)
            try await withSource(bytes) { url in
                let value = try await store.importFile(source: url, encoding: .utf8)
                let raw = try await store.readBytes(.init(reference: value.reference, offset: 0, maximumBytes: 64))
                XCTAssertEqual(raw.data, bytes)
                let page = try await store.readText(reference: value.reference, maximumBytes: 4)
                XCTAssertEqual(page.text, "中")
                XCTAssertEqual(page.nextOffset, 3)
                let token = try XCTUnwrap(value.normalizedTextPathToken)
                try FileManager.default.removeItem(at: root.appendingPathComponent("views/\(token).utf8"))
                do {
                    _ = try await store.restore(value.reference)
                    XCTFail("缺失派生视图应拒绝恢复")
                } catch let error as BoneFileResourceError { XCTAssertEqual(error, .expired) }
            }
        }
    }

    /// 多字节 UTF-8 字符跨固定分块边界时，规范化内容仍必须与原文一致。
    func testUTF8CharactersCrossChunkBoundaryWithoutLoss() async throws {
        try await withStore { _, store in
            let prefix = String(repeating: "a", count: BoneFileResourceStore.maximumChunkBytes - 1)
            try await withSource(Data((prefix + "中\n").utf8)) { url in
                let metadata = try await store.importFile(source: url, encoding: .automatic)
                let page = try await store.readText(reference: metadata.reference, maximumBytes: 65_536)
                XCTAssertTrue(page.text.hasPrefix(prefix))
                XCTAssertEqual(page.nextOffset, page.offset + page.text.utf8.count)
                let tail = try await store.readText(reference: metadata.reference, offset: page.nextOffset ?? 0, maximumBytes: 64)
                XCTAssertEqual(tail.text, "中\n")
            }
        }
    }

    /// UTF-16 的两个字节单元跨分块边界时，规范化视图不能产生替换字符。
    func testUTF16CharactersCrossChunkBoundaryWithoutLoss() async throws {
        try await withStore { _, store in
            let prefix = String(repeating: "a", count: BoneFileResourceStore.maximumChunkBytes / 2 - 1)
            let sourceText = prefix + "名\n"
            var data = Data([0xFF, 0xFE])
            for unit in sourceText.utf16 {
                data.append(UInt8(unit & 0xFF))
                data.append(UInt8(unit >> 8))
            }
            try await withSource(data) { url in
                let metadata = try await store.importFile(source: url, encoding: .automatic)
                let page = try await store.readText(reference: metadata.reference, maximumBytes: 65_536)
                XCTAssertEqual(page.text, sourceText)
                XCTAssertFalse(page.text.contains("�"))
            }
        }
    }

    /// GB18030 的四字节序列跨分块边界时，规范化视图仍必须完整解码。
    func testGB18030CharactersCrossChunkBoundaryWithoutLoss() async throws {
        try await withStore { _, store in
            let prefix = Data(repeating: 0x61, count: BoneFileResourceStore.maximumChunkBytes - 3)
            let source = prefix + Data([0x81, 0x30, 0x81, 0x30]) + Data([0x0A])
            try await withSource(source) { url in
                let metadata = try await store.importFile(source: url, encoding: .gb18030)
                let page = try await store.readText(reference: metadata.reference, maximumBytes: 65_536)
                XCTAssertEqual(page.text.utf8.count, metadata.normalizedUTF8ByteCount)
                XCTAssertFalse(page.text.contains("�"))
            }
        }
    }

    /// 明确选择 GB18030 时，非法字节必须拒绝导入而不能静默替换。
    func testInvalidGB18030IsRejected() async throws {
        try await withStore { _, store in
            try await withSource(Data([0x81, 0x30, 0x20])) { url in
                do {
                    _ = try await store.importFile(source: url, encoding: .gb18030)
                    XCTFail("非法 GB18030 不应被替换后导入")
                } catch let error as BoneFileResourceError {
                    XCTAssertEqual(error, .invalidEncoding)
                }
            }
        }
    }

    /// 显式选择 GBK 时，兼容的中文编码内容必须规范化为 UTF-8。
    func testGBKNormalizesToUTF8() async throws {
        try await withStore { _, store in
            try await withSource(Data([0xD6, 0xD0, 0xB9, 0xFA])) { url in
                let metadata = try await store.importFile(source: url, name: "legacy-gbk.txt", encoding: .gbk)
                XCTAssertEqual(metadata.originalEncoding, .gbk)
                let page = try await store.readText(reference: metadata.reference, maximumBytes: 64)
                XCTAssertEqual(page.text, "中国")
            }
        }
    }

    /// 文本解析失败时不发布没有 metadata 的孤儿原始 blob。
    func testFailedTextImportDoesNotLeaveOrphanBlob() async throws {
        try await withStore { root, store in
            try await withSource(Data([0xFF, 0xFF])) { url in
                do {
                    _ = try await store.importFile(source: url, name: "invalid.txt", encoding: .gb18030)
                    XCTFail("非法编码应该被拒绝")
                } catch {
                    XCTAssertEqual(error as? BoneFileResourceError, .invalidEncoding)
                }
            }
            let blobs = try FileManager.default.contentsOfDirectory(
                at: root.appendingPathComponent("blobs"), includingPropertiesForKeys: nil)
            XCTAssertTrue(blobs.isEmpty)
        }
    }

    /// 同一字节按 GBK 和 GB18030 解释时，资源版本必须区分解析选项并可分别恢复。
    func testTextEncodingIsPartOfResourceVersion() async throws {
        try await withStore { root, store in
            try await withSource(Data([0xD6, 0xD0, 0xB9, 0xFA])) { url in
                let gbk = try await store.importFile(source: url, name: "legacy-gbk.txt", encoding: .gbk)
                let gb18030 = try await store.importFile(source: url, name: "legacy-gb18030.txt", encoding: .gb18030)

                XCTAssertNotEqual(gbk.reference.version, gb18030.reference.version)
                let restoredGBK = try await BoneFileResourceStore(directory: root).restore(gbk.reference)
                let restoredGB18030 = try await BoneFileResourceStore(directory: root).restore(gb18030.reference)
                XCTAssertEqual(restoredGBK.originalEncoding, .gbk)
                XCTAssertEqual(restoredGB18030.originalEncoding, .gb18030)
            }
        }
    }

    /// ZIP 目录和条目窗口读取只返回请求范围，并拒绝路径穿越。
    func testZIPDirectoryAndBoundedEntryRead() async throws {
        try await withSource(makeStoredZIP(name: "folder/item.txt", data: Data("archive body".utf8))) { url in
            let entries = try BoneFileArchiveReader.listEntries(at: url)
            XCTAssertEqual(entries.map(\.name), ["folder/item.txt"])
            let page = try BoneFileArchiveReader.readEntry(at: url, name: "folder/item.txt", offset: 8, maximumBytes: 4)
            XCTAssertEqual(String(decoding: page.data, as: UTF8.self), "body")
            XCTAssertNil(page.nextOffset)

            let unsafe = makeStoredZIP(name: "../escape.txt", data: Data("x".utf8))
            let unsafeURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try unsafe.write(to: unsafeURL)
            defer { try? FileManager.default.removeItem(at: unsafeURL) }
            XCTAssertThrowsError(try BoneFileArchiveReader.listEntries(at: unsafeURL)) { error in
                XCTAssertEqual(error as? BoneFileResourceError, .archiveUnsafe)
            }
        }
    }

    /// ZIP data descriptor 的 CRC 和尺寸必须与中央目录一致。
    func testZIPDataDescriptorIsValidated() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try makeDataDescriptorZIP(name: "item.txt", data: Data("archive body".utf8)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let page = try BoneFileArchiveReader.readEntry(at: url, name: "item.txt", offset: 8, maximumBytes: 4)
        XCTAssertEqual(String(decoding: page.data, as: UTF8.self), "body")

        let corruptURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try makeDataDescriptorZIP(name: "item.txt", data: Data("archive body".utf8), corruptDescriptor: true).write(to: corruptURL)
        defer { try? FileManager.default.removeItem(at: corruptURL) }
        XCTAssertThrowsError(try BoneFileArchiveReader.readEntry(at: corruptURL, name: "item.txt")) { error in
            XCTAssertEqual(error as? BoneFileResourceError, .parseFailed)
        }
    }

    /// ZIP 条目数据被篡改时必须通过 CRC 校验拒绝读取。
    func testZIPRejectsCorruptCRC() throws {
        var archive = makeStoredZIP(name: "item.txt", data: Data("archive body".utf8))
        archive[30 + "item.txt".utf8.count] ^= 0x01
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try archive.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try BoneFileArchiveReader.readEntry(at: url, name: "item.txt")) { error in
            XCTAssertEqual(error as? BoneFileResourceError, .parseFailed)
        }
    }

    /// ZIP 中央目录指向文件末尾之外时必须在读取前失败。
    func testZIPRejectsEntryDataOutsideFile() throws {
        var archive = makeStoredZIP(name: "item.txt", data: Data("archive body".utf8))
        let centralOffset = archive.count - 22 - (46 + "item.txt".utf8.count)
        let localOffsetField = centralOffset + 42
        archive[localOffsetField] = 0xFF
        archive[localOffsetField + 1] = 0xFF
        archive[localOffsetField + 2] = 0xFF
        archive[localOffsetField + 3] = 0x7F
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try archive.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try BoneFileArchiveReader.readEntry(at: url, name: "item.txt")) { error in
            XCTAssertEqual(error as? BoneFileResourceError, .parseFailed)
        }
    }

    /// ZIP 条目加密标志必须暴露，读取时返回稳定的受保护错误。
    func testZIPEncryptedEntryIsDetectedAndRejected() throws {
        var archive = makeStoredZIP(name: "secret.txt", data: Data("secret".utf8))
        let centralOffset = archive.count - 22 - (46 + "secret.txt".utf8.count)
        archive[6] = 0x01
        archive[centralOffset + 8] = 0x01
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try archive.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let entries = try BoneFileArchiveReader.listEntries(at: url)
        XCTAssertEqual(entries.first?.isEncrypted, true)
        XCTAssertThrowsError(try BoneFileArchiveReader.readEntry(at: url, name: "secret.txt")) { error in
            XCTAssertEqual(error as? BoneFileResourceError, .protectedContent)
        }
    }

    /// deflate 条目通过临时文件流式展开后仍返回正确窗口。
    func testZIPDeflateEntryReadsContent() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try makeDeflatedZIP(name: "item.txt", data: Data("archive body".utf8)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let page = try BoneFileArchiveReader.readEntry(at: url, name: "item.txt", offset: 8, maximumBytes: 4)
        XCTAssertEqual(String(decoding: page.data, as: UTF8.self), "body")
    }

    /// GZIP 作为单条 content 虚拟条目读取，目录长度来自 gzip 尾部校验字段。
    func testGZIPVirtualEntryReadsContent() throws {
        let encoded = "H4sIAAAAAAAAA8tIzcnJV0gsSs7ILEvlAgB1g/EGDgAAAA=="
        let data = try XCTUnwrap(Data(base64Encoded: encoded))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let entries = try BoneFileArchiveReader.listEntries(at: url)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].name, "content")
        XCTAssertEqual(entries[0].uncompressedByteCount, 14)
        let page = try BoneFileArchiveReader.readEntry(at: url, name: "content", offset: 0, maximumBytes: 64)
        XCTAssertEqual(String(decoding: page.data, as: UTF8.self), "hello archive\n")
    }

    /// GZIP 尾部校验被篡改时必须拒绝读取，而不能只相信 ISIZE。
    func testGZIPRejectsCorruptChecksum() throws {
        var data = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAAA8tIzcnJV0gsSs7ILEvlAgB1g/EGDgAAAA=="))
        data[data.count - 5] ^= 0x01
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try BoneFileArchiveReader.readEntry(at: url, name: "content")) { error in
            XCTAssertEqual(error as? BoneFileResourceError, .parseFailed)
        }
    }

    /// OOXML 包的 XML 条目被投影为有限 UTF-8 文本，且通过持久引用恢复后仍可读取。
    func testOfficeOpenXMLTextProjection() async throws {
        try await withStore { _, store in
            let xml = Data("<document><p>Hello &amp; 世界</p></document>".utf8)
            try await withSource(makeStoredZIP(name: "word/document.xml", data: xml)) { url in
                let metadata = try await store.importFile(source: url, name: "notes.docx", kind: .officeOpenXML)
                let inspection = try await store.inspect(metadata.reference)
                XCTAssertEqual(inspection.office?.fileExtension, "docx")
                XCTAssertEqual(inspection.office?.textEntryNames, ["word/document.xml"])
                let request = try BoneFileResourceWindowRequest(reference: metadata.reference, kind: .officeText,
                                                                 maximumBytes: 64)
                let result = try await store.readWindow(request)
                XCTAssertEqual(result.text, "Hello & 世界\n")

                let structure = try await store.readOfficeStructure(
                    BoneFileResourceOfficeStructureRequest(reference: metadata.reference)
                )
                XCTAssertEqual(structure.structure.paragraphs.map(\.text), ["Hello & 世界"])
            }
        }
    }

    /// Office 窗口跨越中文与四字节字符时保持 UTF-8 边界、预算和连续偏移。
    func testOfficeTextUTF8WindowsPreserveOffsetsAndBudgets() async throws {
        // 首字节 ASCII 后接三字节、四字节字符，覆盖不同的窗口截断位置。
        let xml = Data("<document><p>A中😀B</p></document>".utf8)
        try await withSource(makeStoredZIP(name: "word/document.xml", data: xml)) { url in
            // 预算二至三字节均会落在中文内部，只能先返回 ASCII。
            for budget in [2, 3] {
                // 第一页必须保留未能完整返回的字符，供 nextOffset 继续读取。
                let page = try BoneStructuredFileReaders.readOfficeText(at: url, fileExtension: "docx", maximumBytes: budget)
                XCTAssertEqual(page.text, "A")
                XCTAssertEqual(page.offset, 0)
                XCTAssertEqual(page.nextOffset, 1)
                XCTAssertLessThanOrEqual(page.text.utf8.count, budget)
            }
            // 合法字符起点和完整预算应返回原始字符，不能生成替换字符。
            let chinese = try BoneStructuredFileReaders.readOfficeText(at: url, fileExtension: "docx", offset: 1, maximumBytes: 3)
            XCTAssertEqual(chinese.text, "中")
            XCTAssertEqual(chinese.nextOffset, 4)
            // 三字节字符自身也不能被小窗口拆开。
            for budget in 1...2 {
                XCTAssertThrowsError(try BoneStructuredFileReaders.readOfficeText(at: url, fileExtension: "docx", offset: 1, maximumBytes: budget)) { error in
                    XCTAssertEqual(error as? BoneFileResourceError, .invalidRequest)
                }
            }
            // 四字节字符的所有不完整预算均必须拒绝，不能返回零进度页面。
            for budget in 1...3 {
                XCTAssertThrowsError(try BoneStructuredFileReaders.readOfficeText(at: url, fileExtension: "docx", offset: 4, maximumBytes: budget)) { error in
                    XCTAssertEqual(error as? BoneFileResourceError, .invalidRequest)
                }
            }
            // 精确容纳表情的窗口必须按原始 UTF-8 字节推进。
            let emoji = try BoneStructuredFileReaders.readOfficeText(at: url, fileExtension: "docx", offset: 4, maximumBytes: 4)
            XCTAssertEqual(emoji.text, "😀")
            XCTAssertEqual(emoji.nextOffset, 8)
            // 从头读取并截在表情内部时，返回此前完整字符且偏移指向表情开头。
            for budget in 5...7 {
                // 预算包含 ASCII 与中文，但不足以返回后续完整表情。
                let page = try BoneStructuredFileReaders.readOfficeText(at: url, fileExtension: "docx", maximumBytes: budget)
                XCTAssertEqual(page.text, "A中")
                XCTAssertEqual(page.nextOffset, 4)
                XCTAssertLessThanOrEqual(page.text.utf8.count, budget)
            }
            // 最后一个非空页精确落到 EOF，不能遗漏末尾换行。
            let tail = try BoneStructuredFileReaders.readOfficeText(at: url, fileExtension: "docx", offset: 8, maximumBytes: 2)
            XCTAssertEqual(tail.text, "B\n")
            XCTAssertNil(tail.nextOffset)
            // EOF 返回合法空页；字符中间和超过 EOF 的偏移均非法。
            let eof = try BoneStructuredFileReaders.readOfficeText(at: url, fileExtension: "docx", offset: 10, maximumBytes: 1)
            XCTAssertEqual(eof.text, "")
            XCTAssertNil(eof.nextOffset)
            for offset in [2, 3, 5, 6, 7, 11, Int.max] {
                XCTAssertThrowsError(try BoneStructuredFileReaders.readOfficeText(at: url, fileExtension: "docx", offset: offset, maximumBytes: 4)) { error in
                    XCTAssertEqual(error as? BoneFileResourceError, .invalidRequest)
                }
            }
        }
    }

    /// Office 完整 XML 读取可跨公开分页上限，仍在收集前执行独立展开预算。
    func testOfficeEntireEntryPreservesLargeXMLAndBudget() async throws {
        // XML 大于一个公开页，确保结构化解析收到文档闭合标签。
        let text = String(repeating: "中😀", count: 12_000)
        // 只包含一个段落，避免结构元素数量干扰字节预算断言。
        let xml = Data("<w:document xmlns:w=\"urn:word\"><w:body><w:p><w:r><w:t>\(text)</w:t></w:r></w:p></w:body></w:document>".utf8)
        // 用 raw deflate 的 stored block 编码大 XML，避免额外压缩依赖和不稳定压缩比。
        var deflated = Data()
        // 每个 stored block 的长度上限为 UInt16.max。
        var position = 0
        while position < xml.count {
            // 当前块长度和反码构成 deflate 必需的 LEN/NLEN 字段。
            let count = min(65_535, xml.count - position)
            // 保存长度反码，所有转换均限制在一个字节内。
            let complement = UInt16(count) ^ UInt16.max
            deflated.append(position + count == xml.count ? 0x01 : 0x00)
            deflated.append(contentsOf: [UInt8(count & 0xFF), UInt8(count >> 8), UInt8(complement & 0xFF), UInt8(complement >> 8)])
            deflated.append(xml[position..<(position + count)])
            position += count
        }
        // 同一大 XML 同时覆盖 ZIP stored 与 deflate 两条完整读取链路。
        for archive in [makeStoredZIP(name: "word/document.xml", data: xml),
                        makeDeflatedZIP(name: "word/document.xml", data: xml, compressedData: deflated)] {
            try await withSource(archive) { url in
                XCTAssertEqual(try BoneFileArchiveReader.readEntireEntry(at: url, name: "word/document.xml", maximumBytes: xml.count), xml)
                XCTAssertThrowsError(try BoneFileArchiveReader.readEntireEntry(at: url, name: "word/document.xml", maximumBytes: xml.count - 1)) { error in
                    XCTAssertEqual(error as? BoneFileResourceError, .capacityExceeded)
                }
                // 结构化入口必须使用相同的完整读取链路。
                let structure = try BoneStructuredFileReaders.readOfficeStructure(at: url, fileExtension: "docx")
                XCTAssertEqual(structure.paragraphs.map(\.text), [text])
                XCTAssertThrowsError(try BoneFileArchiveReader.readEntry(at: url, name: "word/document.xml", maximumBytes: xml.count)) { error in
                    XCTAssertEqual(error as? BoneFileResourceError, .invalidRequest)
                }
            }
        }
    }

    /// 内部完整读取沿用 deflate 校验，并拒绝预算不足及 stored 尾部 CRC 损坏。
    func testOfficeEntireEntryRetainsArchiveValidation() async throws {
        // 复用现有固定 deflate 夹具，确认完整读取没有另建未校验的解压路径。
        let body = Data("archive body".utf8)
        try await withSource(makeDeflatedZIP(name: "word/document.xml", data: body)) { url in
            XCTAssertEqual(try BoneFileArchiveReader.readEntireEntry(at: url, name: "word/document.xml", maximumBytes: body.count), body)
            XCTAssertThrowsError(try BoneFileArchiveReader.readEntireEntry(at: url, name: "word/document.xml", maximumBytes: body.count - 1)) { error in
                XCTAssertEqual(error as? BoneFileResourceError, .capacityExceeded)
            }
        }
        // 大小相同但 CRC 不同的声明必须被真实 deflate 输出校验拒绝。
        try await withSource(makeDeflatedZIP(name: "word/document.xml", data: Data("ARCHIVE BODY".utf8))) { url in
            XCTAssertThrowsError(try BoneFileArchiveReader.readEntireEntry(at: url, name: "word/document.xml", maximumBytes: body.count)) { error in
                XCTAssertEqual(error as? BoneFileResourceError, .parseFailed)
            }
        }
        // 损坏第二个公开页中的字节，完整收集也必须校验整条 CRC。
        var archive = makeStoredZIP(name: "word/document.xml", data: Data(repeating: 65, count: 70_000))
        archive[30 + "word/document.xml".utf8.count + 69_999] ^= 0x01
        try await withSource(archive) { url in
            XCTAssertThrowsError(try BoneFileArchiveReader.readEntireEntry(at: url, name: "word/document.xml", maximumBytes: 70_000)) { error in
                XCTAssertEqual(error as? BoneFileResourceError, .parseFailed)
            }
        }
        try await withSource(makeStoredZIP(name: "../escape.xml", data: body)) { url in
            XCTAssertThrowsError(try BoneFileArchiveReader.readEntireEntry(at: url, name: "../escape.xml", maximumBytes: body.count)) { error in
                XCTAssertEqual(error as? BoneFileResourceError, .archiveUnsafe)
            }
        }
    }

    /// DOCX 结构化读取只返回段落文本，不把样式和关系 XML 混入正文。
    func testDOCXStructuredParagraphs() async throws {
        let document = """
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body><w:p><w:r><w:t>Hello</w:t></w:r><w:r><w:t> Word</w:t></w:r></w:p>
          <w:p><w:r><w:t>第二段</w:t></w:r></w:p></w:body>
        </w:document>
        """
        try await withSource(makeStoredZIP(name: "word/document.xml", data: Data(document.utf8))) { url in
            let structure = try BoneStructuredFileReaders.readOfficeStructure(at: url, fileExtension: "docx")
            XCTAssertEqual(structure.paragraphs.map(\.text), ["Hello Word", "第二段"])
        }
    }

    /// XLSX 结构化读取解析工作表名称、单元格地址和 shared strings 值。
    func testXLSXStructuredWorksheetsAndCells() async throws {
        let sharedStrings = "<sst xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><si><t>产品</t></si></sst>"
        let workbook = """
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets><sheet name="销售" sheetId="1" r:id="rId1"/></sheets>
        </workbook>
        """
        let relationships = """
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Target="worksheets/sheet1.xml" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"/>
        </Relationships>
        """
        let sheet = """
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData><row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1"><v>42</v></c></row></sheetData>
        </worksheet>
        """
        let entries: [(String, Data)] = [
            ("xl/sharedStrings.xml", Data(sharedStrings.utf8)),
            ("xl/workbook.xml", Data(workbook.utf8)),
            ("xl/_rels/workbook.xml.rels", Data(relationships.utf8)),
            ("xl/worksheets/sheet1.xml", Data(sheet.utf8)),
        ]
        try await withSource(makeStoredZIP(entries: entries)) { url in
            let structure = try BoneStructuredFileReaders.readOfficeStructure(at: url, fileExtension: "xlsx")
            XCTAssertEqual(structure.worksheets.count, 1)
            XCTAssertEqual(structure.worksheets[0].name, "销售")
            XCTAssertEqual(structure.worksheets[0].cells.map(\.value), ["产品", "42"])
            XCTAssertEqual(structure.worksheets[0].cells.map(\.address), ["A1", "B1"])
        }
    }

    /// PPTX 结构化读取按幻灯片顺序返回文本。
    func testPPTXStructuredSlides() async throws {
        let slide = """
        <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><a:t>标题</a:t><a:t>正文</a:t></p:cSld>
        </p:sld>
        """
        try await withSource(makeStoredZIP(name: "ppt/slides/slide1.xml", data: Data(slide.utf8))) { url in
            let structure = try BoneStructuredFileReaders.readOfficeStructure(at: url, fileExtension: "pptx")
            XCTAssertEqual(structure.slides.map(\.text), ["标题正文"])
        }
    }

    /// PDF 布局和 OCR 请求必须只接受 PDF 引用，并拒绝越界预算。
    func testPDFLayoutAndOCRRequestsValidatePDFAndBudgets() throws {
        let textReference = try BoneFileResourceReference(
            id: "resource",
            version: "version",
            sha256: String(repeating: "a", count: 64),
            byteCount: 10,
            kind: .text
        )
        XCTAssertThrowsError(try BoneFileResourcePDFLayoutRequest(reference: textReference))
        XCTAssertThrowsError(try BoneFileResourceOCRRequest(reference: textReference))

        let pdfReference = try BoneFileResourceReference(
            id: "pdf",
            version: "version",
            sha256: String(repeating: "b", count: 64),
            byteCount: 10,
            kind: .pdf
        )
        XCTAssertThrowsError(try BoneFileResourcePDFLayoutRequest(reference: pdfReference, pageCount: 0))
        XCTAssertThrowsError(try BoneFileResourcePDFLayoutRequest(reference: pdfReference, maximumElements: 0))
        XCTAssertThrowsError(try BoneFileResourceOCRRequest(reference: pdfReference, maximumObservations: 0))
        XCTAssertThrowsError(try BoneFileResourceOCRRequest(reference: pdfReference, languages: [String(repeating: "x", count: 33)]))
    }

    /// 布局和 OCR 结果必须保持连续页序、引用和预算，分页游标不能被伪造。
    func testPDFLayoutAndOCRResultValidationRejectsInvalidPagingAndBudget() throws {
        let reference = try BoneFileResourceReference(
            id: "pdf",
            version: "version",
            sha256: String(repeating: "c", count: 64),
            byteCount: 10,
            kind: .pdf
        )
        let layoutRequest = try BoneFileResourcePDFLayoutRequest(reference: reference, pageCount: 2,
                                                                  maximumTextBytes: 4, maximumElements: 1)
        let layoutPage = try BoneFilePDFLayoutPage(
            pageIndex: 0,
            mediaBox: try BoneFilePDFRectangle(x: 0, y: 0, width: 10, height: 10),
            cropBox: try BoneFilePDFRectangle(x: 0, y: 0, width: 10, height: 10),
            rotation: 0,
            text: [],
            annotationBounds: []
        )
        let layout = BoneFileResourcePDFLayoutResult(reference: reference, pages: [layoutPage], nextPage: 2)
        XCTAssertThrowsError(try layout.validated(for: layoutRequest))

        let ocrRequest = try BoneFileResourceOCRRequest(reference: reference, pageCount: 2, maximumBytes: 4,
                                                        maximumObservations: 1)
        let observation = try BoneFilePDFOCRObservation(
            text: "too long",
            bounds: try BoneFilePDFRectangle(x: 0, y: 0, width: 1, height: 1),
            confidence: 0.9
        )
        let ocrPage = try BoneFilePDFOCRPage(pageIndex: 0, observations: [observation], text: "too long")
        let ocr = BoneFileResourceOCRResult(reference: reference, pages: [ocrPage], nextPage: 1)
        XCTAssertThrowsError(try ocr.validated(for: ocrRequest))
    }

    /// 空白 PDF 页仍然是有效页，不能因为没有正文而被判为解析失败。
    func testPDFEmptyPageIsReadable() throws {
        let page = try BoneFilePDFPage(pageIndex: 0, text: "", isTruncated: false)
        XCTAssertEqual(page.pageIndex, 0)
        XCTAssertEqual(page.text, "")
        XCTAssertFalse(page.isTruncated)
    }

    /// PDF 快照可按页检查并读取文本，正文仍以页级预算返回。
    func testPDFInspectionAndPageRead() async throws {
        try await withStore { _, store in
            try await withSource(makeMinimalPDF()) { url in
                let metadata = try await store.importFile(source: url, name: "hello.pdf", kind: .pdf)
                let inspection = try await store.inspect(metadata.reference)
                XCTAssertEqual(inspection.pdf?.pageCount, 1)
                let request = try BoneFileResourceWindowRequest(reference: metadata.reference, kind: .pdfPage,
                                                                 maximumBytes: 64, pageIndex: 0)
                let result = try await store.readWindow(request)
                XCTAssertEqual(result.text, "Hello PDF")
                XCTAssertEqual(result.pageIndex, 0)

                let layoutRequest = try BoneFileResourcePDFLayoutRequest(
                    reference: metadata.reference,
                    maximumTextBytes: 64,
                    maximumElements: 16
                )
                let layout = try BoneStructuredFileReaders.readPDFLayout(at: url, request: layoutRequest)
                XCTAssertEqual(layout.pages.map(\.pageIndex), [0])
                XCTAssertEqual(layout.pages.first?.mediaBox.width, 612)
                XCTAssertEqual(layout.pages.first?.mediaBox.height, 792)
                XCTAssertEqual(layout.pages.first?.text.map(\.text).joined(), "Hello PDF")
                XCTAssertNil(layout.nextPage)
            }
        }
    }

    /// 持久快照格式探测应覆盖常见文本、容器和二进制类型。
    func testStoreDetectsPersistedResourceFormats() async throws {
        try await withStore { _, store in
            let fixtures: [(String, Data, BoneFileResourceKind, BoneFileResourceEncoding, String, String)] = [
                ("utf8.txt", Data("hello".utf8), .text, .automatic, "utf8", "text/plain"),
                ("legacy.txt", Data([0xD6, 0xD0]), .text, .gbk, "gbk", "text/plain"),
                ("document.pdf", makeMinimalPDF(), .pdf, .automatic, "pdf", "application/pdf"),
                ("document.docx", makeStoredZIP(name: "word/document.xml", data: Data("<w:document/>".utf8)), .officeOpenXML, .automatic, "docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
                ("archive.zip", makeStoredZIP(name: "item.txt", data: Data("item".utf8)), .archive, .automatic, "zip", "application/zip"),
                ("archive.gz", Data([0x1F, 0x8B, 0x08, 0x00]), .archive, .automatic, "gzip", "application/gzip"),
                ("data.bin", Data([0x00, 0xFF, 0x01]), .binary, .automatic, "binary", "application/octet-stream"),
            ]

            for (name, data, kind, encoding, subtype, mimeType) in fixtures {
                try await withSource(data) { url in
                    let metadata = try await store.importFile(source: url, name: name, kind: kind, encoding: encoding)
                    let format = try await store.detectFormat(metadata.reference)
                    XCTAssertEqual(format.subtype, subtype, name)
                    XCTAssertEqual(format.mimeType, mimeType, name)
                    XCTAssertEqual(format.family.matches(kind), true, name)
                    if kind == .pdf {
                        XCTAssertTrue(format.capabilities.contains(.readPDFLayout))
                        XCTAssertTrue(format.capabilities.contains(.ocr))
                    }
                }
            }
        }
    }

    /// 恶意派生 token 不能通过 Codable metadata 解码进入视图目录。
    func testMetadataRejectsUnsafeDerivedViewToken() throws {
        let reference = try BoneFileResourceReference(id: "id", version: "version",
                                                       sha256: String(repeating: "a", count: 64),
                                                       byteCount: 1, kind: .text)
        XCTAssertThrowsError(try BoneFileResourceMetadata(name: "x.txt", reference: reference,
                                                           originalEncoding: .utf8,
                                                           normalizedUTF8ByteCount: 1,
                                                           normalizedTextPathToken: "../escape"))
    }
}

final class FileResourceToolDefinitionTests: XCTestCase {
    /// 所有新增文件工具都必须有完整模型 Schema，且不改变旧工具 ID。
    func testFileResourceToolsExposeValidatedSchemas() throws {
        let definitions: [BoneAgentToolDefinition] = [
            BoneFileResourceInspectTool<BoneAgentEmptyContext>.definition,
            BoneFileResourceDetectFormatTool<BoneAgentEmptyContext>.definition,
            BoneFileResourceReadWindowTool<BoneAgentEmptyContext>.definition,
            BoneFileResourceReadOfficeTool<BoneAgentEmptyContext>.definition,
            BoneFileResourceListEntriesTool<BoneAgentEmptyContext>.definition,
            BoneFileResourceReadBytesTool<BoneAgentEmptyContext>.definition,
            BoneFileResourcePDFLayoutTool<BoneAgentEmptyContext>.definition,
            BoneFileResourceOCRTool<BoneAgentEmptyContext>.definition,
        ]
        XCTAssertEqual(definitions.map(\.id), [
            "resource.inspect", "resource.detectFormat", "resource.readWindow", "resource.readOffice", "resource.listEntries", "resource.readBytes", "resource.readPDFLayout", "resource.ocr"
        ])
        for definition in definitions {
            XCTAssertNoThrow(try definition.validatedForModelExposure())
        }
    }
}

final class FileResourceFormatAndToolContractTests: XCTestCase {
    /// 格式探测结果必须提供稳定的具体格式、MIME、置信度和读取能力。
    func testFormatInspectionExposesConcreteCapabilities() throws {
        let inspection = try BoneFileResourceFormatInspection(
            family: .text,
            subtype: "utf8",
            mimeType: "text/plain",
            confidence: .high,
            encoding: .utf8,
            capabilities: [.readWindow, .search],
            protectionStatus: .none
        )

        XCTAssertEqual(inspection.family, .text)
        XCTAssertEqual(inspection.subtype, "utf8")
        XCTAssertEqual(inspection.mimeType, "text/plain")
        XCTAssertEqual(inspection.capabilities, [.readWindow, .search])
    }

    /// 旧版 inspection JSON 缺少 format 字段时仍可恢复。
    func testInspectionDecodingRemainsCompatibleWithoutFormatField() throws {
        let reference = try BoneFileResourceReference(
            id: "resource",
            version: "version",
            sha256: String(repeating: "a", count: 64),
            byteCount: 1,
            kind: .binary
        )
        let metadata = try BoneFileResourceMetadata(name: "data.bin", reference: reference)
        let data = try JSONEncoder().encode(BoneFileResourceInspection(metadata: metadata))
        let decoded = try JSONDecoder().decode(BoneFileResourceInspection.self, from: data)

        XCTAssertNil(decoded.format)
        XCTAssertEqual(decoded.metadata.reference, reference)
    }

    /// 窗口请求必须只携带当前读取模式需要的定位字段。
    func testWindowRequestRejectsFieldsFromAnotherMode() throws {
        let reference = try BoneFileResourceReference(
            id: "resource",
            version: "version",
            sha256: String(repeating: "a", count: 64),
            byteCount: 10,
            kind: .text
        )

        XCTAssertThrowsError(try BoneFileResourceWindowRequest(
            reference: reference,
            kind: .text,
            pageIndex: 0
        ))
    }

    /// 结构化窗口结果不能携带与请求不同的资源引用或模式字段。
    func testWindowResultValidationRejectsMismatchedReferenceAndKind() throws {
        let reference = try BoneFileResourceReference(
            id: "resource",
            version: "version",
            sha256: String(repeating: "a", count: 64),
            byteCount: 10,
            kind: .text
        )
        let request = try BoneFileResourceWindowRequest(reference: reference, kind: .text, maximumBytes: 4)
        let otherReference = try BoneFileResourceReference(
            id: "other",
            version: "version",
            sha256: String(repeating: "b", count: 64),
            byteCount: 10,
            kind: .text
        )
        let result = BoneFileResourceWindowResult(reference: otherReference, kind: .archiveEntry, text: "data")

        XCTAssertThrowsError(try result.validated(for: request))
    }

    /// PDF 窗口结果的正文不得超过请求的 UTF-8 字节预算。
    func testWindowResultValidationRejectsPDFTextOverBudget() throws {
        let reference = try BoneFileResourceReference(
            id: "resource",
            version: "version",
            sha256: String(repeating: "a", count: 64),
            byteCount: 10,
            kind: .pdf
        )
        let request = try BoneFileResourceWindowRequest(
            reference: reference,
            kind: .pdfPage,
            maximumBytes: 4,
            pageIndex: 0
        )
        let result = BoneFileResourceWindowResult(
            reference: reference,
            kind: .pdfPage,
            text: "超过预算",
            pageIndex: 0,
            isTruncated: true
        )

        XCTAssertThrowsError(try result.validated(for: request))
    }

    /// 授权失败时统一工厂必须在调用 Host handler 前拒绝请求。
    func testResourceToolFactoryDeniesBeforeHandlerExecution() async throws {
        let reference = try BoneFileResourceReference(
            id: "resource",
            version: "version",
            sha256: String(repeating: "a", count: 64),
            byteCount: 10,
            kind: .text
        )
        let request = BoneFileResourceInspectRequest(reference: reference)
        let authorizer = BoneFileResourceAuthorizer<BoneAgentEmptyContext> { _, _ in
            throw BoneFileResourceError.accessDenied
        }
        let handlerCalled = ManagedHandlerCallState()
        let tool = BoneFileResourceToolFactory.makeInspectTool(
            authorizer: authorizer,
            inspect: { (_: BoneFileResourceInspectRequest, _: BoneAgentEmptyContext) in
                handlerCalled.markCalled()
                return BoneFileResourceInspection(metadata: try BoneFileResourceMetadata(name: "a.txt", reference: reference, originalEncoding: .utf8, normalizedUTF8ByteCount: 1, normalizedTextPathToken: "view"))
            }
        )

        do {
            _ = try await tool.execute(input: request, context: BoneAgentEmptyContext())
            XCTFail("expected access denial")
        } catch BoneFileResourceError.accessDenied {
            XCTAssertFalse(handlerCalled.wasCalled)
        }
    }
}

private final class ManagedHandlerCallState: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    /// 记录 Host handler 是否被调用。
    func markCalled() {
        lock.lock()
        value = true
        lock.unlock()
    }

    /// 读取 Host handler 调用状态。
    var wasCalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

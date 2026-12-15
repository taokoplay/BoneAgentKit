import Foundation
import XCTest
@testable import BoneAgentKit

final class BoneAgentKitVersionTests: XCTestCase {
    func testCurrentVersionMatchesStructuredComponentsAndSemVer() {
        let composed = "\(BoneAgentKitVersion.major).\(BoneAgentKitVersion.minor).\(BoneAgentKitVersion.patch)-\(BoneAgentKitVersion.prerelease)"

        XCTAssertEqual(BoneAgentKitVersion.current, composed)
        XCTAssertNotNil(BoneAgentKitVersion.current.range(
            of: #"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*$"#,
            options: .regularExpression
        ))
    }

    /// 候选版本允许本地接入；只有正式签发后才能按对应 Git 标签解析精确版本。
    func testIntegrationDocumentationMatchesRuntimeVersion() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
        let changelog = try String(contentsOf: root.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)

        XCTAssertTrue(readme.contains(".package(path: \"../BoneAgentKit\")"))
        XCTAssertTrue(readme.contains("exact: \"\(BoneAgentKitVersion.current)\""))
        // 变更记录可以准备候选版本，但不能伪造发布日期。
        let version = NSRegularExpression.escapedPattern(for: BoneAgentKitVersion.current)
        let headingPattern = #"(?m)^## \[\#(version)\] - (未发布|\d{4}-\d{2}-\d{2})$"#
        XCTAssertNotNil(changelog.range(of: headingPattern, options: .regularExpression))
    }
}

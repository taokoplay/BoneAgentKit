import XCTest

final class BoneBuiltInToolsUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false; executionTimeAllowance = 150 }

    @MainActor
    func testBasicPresetSingleAndMultipleChoice() throws {
        let app = launch()
        configure(in: app)
        send("tool-test:single", in: app)
        XCTAssertTrue(app.buttons["toolOption_b"].waitForExistence(timeout: 15))
        app.buttons["toolOption_b"].tap()
        capture("tools-single-choice", app: app)
        app.buttons["toolQuestionSubmit"].tap()
        assertCompleted(in: app)
        freshConversation(in: app)
        send("tool-test:multiple", in: app)
        XCTAssertTrue(app.buttons["toolOption_a"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["toolQuestionSubmit"].isEnabled)
        app.buttons["toolOption_a"].tap()
        app.buttons["toolOption_c"].tap()
        capture("tools-multiple-choice", app: app)
        app.buttons["toolQuestionSubmit"].tap()
        assertCompleted(in: app)
    }

    @MainActor
    func testTextAnswerAndCancellation() throws {
        let app = launch()
        configure(in: app)
        send("tool-test:text", in: app)
        let text = app.descendants(matching: .any).matching(identifier: "toolQuestionText").firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 15))
        text.tap()
        text.typeText("A real answer from the test user.")
        app.buttons["dismissToolQuestionKeyboard"].tap()
        capture("tools-text-answer", app: app)
        app.buttons["toolQuestionSubmit"].tap()
        assertCompleted(in: app)
        freshConversation(in: app)
        send("tool-test:single", in: app)
        XCTAssertTrue(app.buttons["toolQuestionCancel"].waitForExistence(timeout: 15))
        app.buttons["toolQuestionCancel"].tap()
        XCTAssertTrue(app.buttons["restartChat"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["sendMessage"].isEnabled)
        XCTAssertFalse(app.staticTexts["assistantMessage"].exists)
        capture("tools-question-cancelled", app: app)
    }

    @MainActor
    func testResearchToolsRequireEachAuthorization() throws {
        let app = launch()
        configure(in: app, research: true)
        send("tool-test:fetch", in: app)
        assertNetworkPrompt(in: app, target: "https://example.com/article")
        capture("tools-web-authorization", app: app)
        app.buttons["toolAuthorizationAllow"].tap()
        assertCompleted(in: app)
        freshConversation(in: app)
        send("tool-test:search", in: app)
        assertNetworkPrompt(in: app, target: "BoneAgentKit SDK")
        capture("tools-search-authorization", app: app)
        app.buttons["toolAuthorizationAllow"].tap()
        assertCompleted(in: app)
        freshConversation(in: app)
        send("tool-test:fetch", in: app)
        assertNetworkPrompt(in: app, target: "https://example.com/article")
        app.buttons["toolAuthorizationDeny"].tap()
        XCTAssertTrue(app.buttons["restartChat"].waitForExistence(timeout: 15))
        // 区分主动拒绝与其他也会要求重开对话的错误。
        XCTAssertTrue(app.staticTexts["chatToolFailureDetail"].label.contains("未获得执行许可"))
        XCTAssertFalse(app.staticTexts["assistantMessage"].exists)
        capture("tools-web-denied", app: app)
    }

    @MainActor
    func testToolSettingsInDarkLargeType() throws {
        let app = launch(extra: ["--ui-test-dark", "--ui-test-large-text"])
        openTools(in: app)
        selectPreset("resources", in: app)
        let resources = app.switches["resourcesToggle"]
        reveal(resources, in: app)
        XCTAssertEqual(resources.value as? String, "1")
        capture("tools-settings-dark-large", app: app)
    }

    @MainActor
    func testBlockedWebsiteShowsCauseAndPreservesNextDraft() throws {
        let app = launch()
        openTools(in: app)
        selectPreset("basic", in: app)
        let fetch = app.switches["webFetchToggle"]
        reveal(fetch, in: app); fetch.tap()
        let setup = app.buttons["labToolSetup_webFetch"]
        reveal(setup, in: app); setup.tap()
        saveAllowedHost(in: app)
        let result = app.buttons["labViewResult"]
        reveal(result, in: app); result.tap()
        send("tool-test:blocked-fetch", in: app)
        let detail = app.staticTexts["chatToolFailureDetail"]
        XCTAssertTrue(detail.waitForExistence(timeout: 15))
        XCTAssertTrue(detail.label.contains("不在允许读取的域名"))
        XCTAssertFalse(app.buttons["toolAuthorizationAllow"].exists)
        XCTAssertFalse(app.staticTexts["assistantMessage"].exists)
        let input = app.descendants(matching: .any).matching(identifier: "chatInput").firstMatch
        input.tap(); input.typeText("Keep my next draft.")
        app.buttons["dismissChatKeyboard"].tap()
        let recover = app.buttons["recoverFailedTask"]
        reveal(recover, in: app); recover.tap()
        XCTAssertEqual(input.value as? String, "Keep my next draft.")
        let retained = app.descendants(matching: .any).matching(identifier: "unsentTask").firstMatch
        reveal(retained, in: app); retained.tap()
        XCTAssertTrue(app.staticTexts["tool-test:blocked-fetch"].exists)
        capture("tools-blocked-site-recovery", app: app)
        let search = app.buttons["chatToolFailureSearch"]
        reveal(search, in: app, upwards: false); search.tap()
        XCTAssertTrue(app.buttons["performSearch"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["toolAuthorizationAllow"].exists)
        app.tabBars.buttons["对话"].tap()
        let restart = app.buttons["restartChat"]
        reveal(restart, in: app); restart.tap()
        XCTAssertTrue(app.staticTexts["chatError"].waitForNonExistence(timeout: 10))
        XCTAssertEqual(input.value as? String, "Keep my next draft.")
        XCTAssertTrue(retained.exists)
        XCTAssertFalse(app.staticTexts["assistantMessage"].exists)
    }

    @MainActor
    private func launch(extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--live-chat-ui-test", "--built-in-tools-ui-test"] + extra
        app.launch()
        return app
    }

    @MainActor
    private func openTools(in app: XCUIApplication) {
        XCTAssertTrue(app.buttons["modelSettings"].waitForExistence(timeout: 10))
        app.buttons["modelSettings"].tap()
        app.buttons["sharedModelSettings"].tap()
        app.selectFixtureModel()
        app.saveFixtureConnection()
        app.tabBars.buttons["实验室"].tap()
        XCTAssertTrue(app.buttons["labRunTask"].waitForExistence(timeout: 10))
        let tools = app.descendants(matching: .any).matching(identifier: "labToolChoices").firstMatch
        reveal(tools, in: app); tools.tap()
    }

    @MainActor
    private func selectPreset(_ id: String, in app: XCUIApplication) {
        let menu = app.buttons["toolPresetMenu"]
        reveal(menu, in: app)
        menu.tap()
        // 等待系统菜单展开后按唯一标识选择预设。
        let preset = app.buttons["toolPreset_\(id)"]
        XCTAssertTrue(preset.waitForExistence(timeout: 5), "工具预设未出现：\(id)")
        preset.tap()
    }

    @MainActor
    private func configure(in app: XCUIApplication, research: Bool = false) {
        openTools(in: app)
        selectPreset(research ? "research" : "basic", in: app)
        if research {
            let setup = app.buttons["labToolSetup_webFetch"]
            reveal(setup, in: app)
            setup.tap()
            // 选择研究预设时可能已准备百度通道；显式启用并选中离线 Brave 替身。
            let brave = app.switches["braveSearchChannelToggle"].firstMatch
            reveal(brave, in: app)
            if brave.value as? String != "1" {
                // SwiftUI 可能把整行暴露为 Switch，按当前边框点击尾部开关中心。
                let frame = brave.frame
                app.coordinate(withNormalizedOffset: .zero).withOffset(
                    CGVector(dx: frame.maxX - min(30, frame.width / 2), dy: frame.midY)
                ).tap()
            }
            expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: brave)
            waitForExpectations(timeout: 5)
            // 仅为测试替身提供假凭据，不读取用户的搜索账户。
            let key = app.secureTextFields["searchAPIKeyField"]
            reveal(key, in: app)
            key.tap(); key.typeText("ui-test-search-key")
            app.buttons["dismissToolSettingsKeyboard"].tap()
            // 自动搜索和手动浏览是两个不同的选择器。
            let channel = app.buttons["automaticSearchChannel"]
            reveal(channel, in: app, upwards: false)
            channel.tap()
            app.buttons["Brave Search"].tap()
            saveAllowedHost(in: app)
        }
        capture(research ? "tools-research-preset" : "tools-basic-preset", app: app)
        let result = app.buttons["labViewResult"]
        reveal(result, in: app)
        result.tap()
        XCTAssertTrue(app.buttons["sendMessage"].waitForExistence(timeout: 10))
    }

    /// 在搜索设置中展开网页读取、写入测试域名并确认保存返回。
    @MainActor
    private func saveAllowedHost(in app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars["搜索设置"].waitForExistence(timeout: 10))
        // 折叠状态不会创建域名输入框，先定位开关再查找输入框。
        let disclosure = app.descendants(matching: .any).matching(identifier: "webReadingDisclosure").firstMatch
        reveal(disclosure, in: app)
        disclosure.tap()
        // 允许列表只包含离线测试网页的域名。
        let hosts = app.descendants(matching: .any).matching(identifier: "webAllowedHostsField").firstMatch
        reveal(hosts, in: app)
        hosts.tap(); hosts.typeText("example.com")
        app.buttons["dismissToolSettingsKeyboard"].tap()
        app.buttons["saveNetworkSettings"].tap()
        XCTAssertTrue(app.navigationBars["搜索设置"].waitForNonExistence(timeout: 10))
    }

    /// 核对当前任务的首个联网目标和同意范围，避免误点上一次任务的弹窗。
    @MainActor
    private func assertNetworkPrompt(in app: XCUIApplication, target: String) {
        // 详情需同时包含首个操作和本任务选中的搜索服务。
        let detail = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", target, "Brave Search")).firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 15), "授权目标不匹配：\(target)")
        XCTAssertTrue(detail.label.contains("可读取的网站：example.com"))
        XCTAssertTrue(app.buttons["toolAuthorizationAllow"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["toolAuthorizationAllow"].label, "允许本次任务联网")
        XCTAssertEqual(app.buttons["toolAuthorizationDeny"].label, "拒绝本次任务联网")
    }

    @MainActor
    private func send(_ message: String, in app: XCUIApplication) {
        let input = app.descendants(matching: .any).matching(identifier: "chatInput").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap(); input.typeText(message)
        XCTAssertTrue(app.buttons["sendMessage"].isEnabled)
        app.buttons["sendMessage"].tap()
    }

    @MainActor
    private func assertCompleted(in app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["assistantMessage"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["stopMessage"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["2 次推理 · 1 次工具调用"].exists)
    }

    @MainActor
    private func freshConversation(in app: XCUIApplication) {
        app.buttons["newConversation"].tap()
        app.buttons["开始新对话"].tap()
        XCTAssertTrue(app.staticTexts["assistantMessage"].waitForNonExistence(timeout: 10))
    }

    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, upwards: Bool = true) {
        // 长表单上快速甩动可能跳过整屏内容，短拖动保留前后两屏重叠区域。
        let lower = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.70))
        let upper = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.30))
        // 实验室的运行按钮固定在底部，进入搜索设置后不再占用表单区域。
        let runButton = app.buttons["labRunTask"]
        for _ in 0..<10 {
            // 元素尚未加载时先沿调用方给定的方向查找。
            var scrollUp = upwards
            if element.exists {
                // 仅对已加载的元素计算实际可见区域，避免在列表末尾重复拖动。
                let top = app.navigationBars.firstMatch.exists ? app.navigationBars.firstMatch.frame.maxY + 8 : app.frame.minY + 60
                let bottom = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : app.frame.maxY
                let visibleBottom = runButton.exists ? min(bottom, runButton.frame.minY - 12) : bottom
                let rect = element.frame
                if rect.minY >= top && rect.maxY <= visibleBottom && rect.height > 0 && element.isHittable { return }
                scrollUp = rect.minY >= top
            }
            (scrollUp ? lower : upper).press(forDuration: 0.05, thenDragTo: scrollUp ? upper : lower,
                                             withVelocity: .slow, thenHoldForDuration: 0)
        }
        XCTAssertTrue(element.exists && element.isHittable, "未能滚动到目标控件：\(element)")
    }

    @MainActor
    private func capture(_ name: String, app: XCUIApplication) {
        let image = app.screenshot()
        try? image.pngRepresentation.write(to: FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-lab-\(name).png"))
        let attachment = XCTAttachment(screenshot: image)
        attachment.name = name; attachment.lifetime = .keepAlways
        add(attachment)
    }
}

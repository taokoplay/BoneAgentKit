import Foundation
import XCTest
import BoneAgentTesting
@testable import BoneAgentKit

/// 请求计量回归：锁定编码次数、日志隐私与原有预算字节口径。
final class InferenceRequestMeasurementTests: XCTestCase {
    /// 长请求只编码一次；是否开启敏感日志不应改变计费字节。
    func testLongRequestEncodesOnceAndOnlyRetainsAllowedPayload() throws {
        // 长文本覆盖多字节字符和 JSON 转义，避免只验证 ASCII 近似计数。
        let request = BoneInferenceRequest(modelID: "fixture", messages: [
            .init(role: .user, content: String(repeating: "长请求\n\"payload\"", count: 8_192))
        ])
        // 各配置覆盖 Debug 关闭、级别过滤、隐私默认关闭和显式允许。
        let cases: [(BoneAgentLoggerConfiguration, Bool, Bool)] = [
            (.init(includesSensitivePayloads: true), true, false),
            (.init(isDebugEnabled: true, minimumLevel: .error, includesSensitivePayloads: true), true, false),
            (.init(isDebugEnabled: true, minimumLevel: .debug), true, false),
            (.init(isDebugEnabled: true, minimumLevel: .debug, includesSensitivePayloads: true), false, false),
            (.init(isDebugEnabled: true, minimumLevel: .debug, includesSensitivePayloads: true), true, true)
        ]
        // 基准编码只用于断言与计量结果完全一致。
        let expected = try JSONEncoder().encode(request)
        for (logging, permitsPrivatePayload, expectsPayload) in cases {
            // 注入计数编码器，检测完整请求的二次序列化。
            var encodings = 0
            // 计量结果同时提供预算字节与可选私有日志正文。
            let measurement = try BoneInferenceRequestMeasurement(request: request, logging: logging,
                permitsPrivatePayload: permitsPrivatePayload) { value in
                    encodings += 1
                    return try JSONEncoder().encode(value)
                }
            XCTAssertEqual(encodings, 1)
            XCTAssertEqual(measurement.inputBytes, expected.count)
            if expectsPayload {
                XCTAssertEqual(try JSONDecoder().decode(BoneInferenceRequest.self,
                    from: Data(XCTUnwrap(measurement.privatePayload).utf8)), request)
            } else {
                XCTAssertNil(measurement.privatePayload)
            }
        }
    }

    /// 预计费的恢复请求不再编码；不满足任一日志许可条件时不生成正文。
    func testPrecomputedRetrySkipsEncodingWhenPayloadCannotBeLogged() throws {
        // 恢复请求的字节数须复用确认前的计量值。
        let request = BoneInferenceRequest(modelID: "fixture", messages: [.init(role: .user, content: "private")])
        // 每个分支都必须在调用编码器之前短路。
        let cases: [(BoneAgentLoggerConfiguration, Bool)] = [
            (.init(includesSensitivePayloads: true), true),
            (.init(isDebugEnabled: true, minimumLevel: .info, includesSensitivePayloads: true), true),
            (.init(isDebugEnabled: true, minimumLevel: .debug), true),
            (.init(isDebugEnabled: true, minimumLevel: .debug, includesSensitivePayloads: true), false)
        ]
        for (logging, permitsPrivatePayload) in cases {
            // 抛错编码器证明该分支确实没有执行编码。
            let measurement = try BoneInferenceRequestMeasurement(request: request, precomputedInputBytes: 321,
                logging: logging, permitsPrivatePayload: permitsPrivatePayload) { _ in
                    XCTFail("预计费且不记录正文的请求不应编码")
                    throw MeasurementFailure.unexpectedEncoding
                }
            XCTAssertEqual(measurement.inputBytes, 321)
            XCTAssertNil(measurement.privatePayload)
        }
    }

    /// 即使允许私有日志，预计费值也不能被新的 JSON 长度覆盖。
    func testPrecomputedBytesRemainAuthoritativeWithSensitiveLogging() throws {
        // 单独允许日志的请求用于验证预计费值与正文互相独立。
        let request = BoneInferenceRequest(modelID: "fixture", messages: [.init(role: .user, content: "private")])
        // 编码器调用次数应为一。
        var encodings = 0
        // 可观察结果保留预计费值，并从本次编码提取正文。
        let measurement = try BoneInferenceRequestMeasurement(request: request, precomputedInputBytes: 321,
            logging: .init(isDebugEnabled: true, minimumLevel: .debug, includesSensitivePayloads: true),
            permitsPrivatePayload: true) { value in
                encodings += 1
                return try JSONEncoder().encode(value)
            }
        XCTAssertEqual(encodings, 1)
        XCTAssertEqual(measurement.inputBytes, 321)
        XCTAssertEqual(try JSONDecoder().decode(BoneInferenceRequest.self,
            from: Data(XCTUnwrap(measurement.privatePayload).utf8)), request)
    }

    /// 图片逐次预留 Base64 字节，厂商续接数据仍包含在完整 JSON 字节里。
    func testImageOccurrencesAndProviderContinuationKeepOriginalAccounting() throws {
        // 合成图片只使用私有引用，不加载图片或调用厂商。
        let metadata = try BoneInferenceImageMetadata(format: .png, width: 10, height: 10, byteCount: 65)
        // 两次出现的同一图片仍须计费两次。
        let image = BoneInferenceImageInput(reference: try BoneInferencePreparedImage(
            data: Data(repeating: 42, count: 65), metadata: metadata).reference(id: "image", version: "v1"))
        // 不透明厂商续接字节沿用原有 Codable 口径。
        let continuation = try BoneInferenceProviderContinuation(provider: .google, data: Data("opaque-private".utf8))
        // 请求同时包含多模态与续接，以防优化遗漏任何附加字节。
        let request = BoneInferenceRequest(modelID: "fixture", messages: [
            try .user(content: [.text("inspect"), .image(image), .image(image)])
        ], providerContinuation: continuation)
        // 基准为旧规则：完整 JSON 加每次图片出现的 Base64 字节。
        let expected = try JSONEncoder().encode(request).count + image.base64ByteCount * 2
        // 默认日志不允许私有正文。
        let measurement = try BoneInferenceRequestMeasurement(request: request, logging: .init(), permitsPrivatePayload: true)
        XCTAssertEqual(measurement.inputBytes, expected)
        XCTAssertEqual(try request.accountedInputBytes, expected)
        XCTAssertNil(measurement.privatePayload)
        XCTAssertThrowsError(try request.accountedInputBytes(encodedByteCount: Int.max)) {
            XCTAssertEqual($0 as? BoneInferenceImageInputError, .tokenOverflow)
        }
    }

    /// 普通请求必需的编码失败仍向调用者传播，不能降级为零字节。
    func testRequiredEncodingFailurePropagates() {
        // 最小有效请求排除编码以外的失败因素。
        let request = BoneInferenceRequest(modelID: "fixture", messages: [.init(role: .user, content: "private")])
        XCTAssertThrowsError(try BoneInferenceRequestMeasurement(request: request, logging: .init(),
            permitsPrivatePayload: false) { _ in throw MeasurementFailure.unexpectedEncoding }) {
                XCTAssertEqual($0 as? MeasurementFailure, .unexpectedEncoding)
            }
    }

    /// 同一 Run 的原请求与恢复请求分别占用轮次、输入与费用额度。
    func testPrecomputedRetryStillConsumesRunBudget() async throws {
        // 单次请求用于建立稳定的精确字节基准。
        let request = BoneInferenceRequest(modelID: "fixture", messages: [.init(role: .user, content: "question")])
        // 两轮输入之和正好达到额度，第三轮必须被拒绝。
        let bytes = try request.accountedInputBytes
        // 轮次、调用和费用均精确允许两次请求。
        let budget = try BoneRunBudget(maximumInferenceCalls: 2, maximumToolCalls: 1,
            maximumInputBytes: bytes * 2, maximumOutputBytes: 20, maximumTurns: 2,
            maximumWallClockSeconds: 60, maximumConcurrentToolCalls: 1, maximumEstimatedCostMicrounits: 6)
        // 原请求与恢复请求共用同一个预算实例。
        let meter = BoneRunBudgetMeter(budget: budget, startedAtUptime: 0)
        for _ in 0..<2 {
            // 模拟恢复时已有预计费值，禁用私有正文。
            let measurement = try BoneInferenceRequestMeasurement(request: request, precomputedInputBytes: bytes,
                logging: .init(), permitsPrivatePayload: false)
            try await meter.reserveInferenceTurn(inputBytes: measurement.inputBytes,
                estimatedCostMicrounits: 3, nowUptime: 0)
            try await meter.commitInference(outputBytes: 10)
        }
        do {
            try await meter.reserveInferenceTurn(inputBytes: bytes, estimatedCostMicrounits: 3, nowUptime: 0)
            XCTFail("恢复请求不能绕过原 Run 的预算")
        } catch {
            XCTAssertEqual(error as? BoneRunBudgetError, .turnLimitReached(limit: 2))
        }
    }

    /// 通过真实 Agent 入口验证计量结果接入日志，默认隐私和级别过滤保持原行为。
    func testAgentRequestLoggingKeepsByteCountAndPrivacyGates() async throws {
        // 记录配置组合的 Debug 开关、最低级别、敏感许可与预期日志状态。
        let cases: [(Bool, BoneAgentLogLevel, Bool, Bool)] = [
            (false, .debug, true, false), (true, .info, true, false),
            (true, .debug, false, true), (true, .debug, true, true)
        ]
        for (debug, level, sensitive, expectsLog) in cases {
            // 每个 Agent 使用独立线程安全收集器。
            let logger = MeasurementRequestLogger()
            // 脚本引擎只生成离线完成响应。
            let engine = BoneScriptedInferenceEngine(script: [.init(text: "answer")])
            // 最小 Agent 通过原有 infer 链路发出请求。
            let agent = BoneAgent(inferenceEngine: engine, toolRegistry: try .init(tools: []),
                toolContext: BoneAgentEmptyContext(), configuration: try .init(maximumSteps: 1,
                    logging: .init(isDebugEnabled: debug, minimumLevel: level, logger: logger,
                        includesSensitivePayloads: sensitive)))
            // 包含转义与多字节文本的请求用于精确字节断言。
            let request = BoneInferenceRequest(modelID: "fixture", messages: [.init(role: .user, content: "私密\n\"question\"")])
            _ = try await agent.run(request: request)
            // 用引擎实际收到的请求断言日志，不假定 Agent 的请求装配细节。
            let requests = await engine.receivedRequests()
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(logger.requests.count, expectsLog ? 1 : 0)
            if expectsLog {
                // 日志上下文仍只暴露获准的正文，并保留旧计费口径。
                let logged = try XCTUnwrap(logger.requests.first)
                // 实际发送请求必须存在，编码长度不以字符数近似。
                let sent = try XCTUnwrap(requests.first)
                XCTAssertEqual(logged.values["requestBytes"], String(try sent.accountedInputBytes))
                if sensitive {
                    XCTAssertEqual(try JSONDecoder().decode(BoneInferenceRequest.self,
                        from: Data(XCTUnwrap(logged.values["request"]).utf8)), sent)
                } else {
                    XCTAssertEqual(logged.values["request"], "[omitted]")
                }
            }
        }
    }
}

/// 测试注入编码器使用的确定性错误。
private enum MeasurementFailure: Error, Equatable { case unexpectedEncoding }

/// 跨 Actor 调用的请求日志收集器，使用锁保护回归断言读取。
private final class MeasurementRequestLogger: BoneAgentLogger, @unchecked Sendable {
    /// 保护日志数组的同步锁。
    private let lock = NSLock()
    /// 只保存请求事件的上下文，避免无关日志干扰断言。
    private var storage: [BoneAgentLogContext] = []
    /// 返回当前请求日志的值拷贝，调用者可安全断言。
    var requests: [BoneAgentLogContext] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// 接收日志级别、惰性消息与上下文，仅记录请求事件；无返回值。
    func log(_ level: BoneAgentLogLevel, message: @autoclosure @Sendable () -> String,
             context: BoneAgentLogContext?) {
        guard message() == "inference.request", let context else { return }
        lock.lock()
        defer { lock.unlock() }
        storage.append(context)
    }
}

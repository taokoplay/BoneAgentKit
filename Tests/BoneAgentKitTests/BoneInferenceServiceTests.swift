import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import BoneAgentKit

final class BoneInferenceServiceTests: XCTestCase {
    func testBundledServiceExposesCatalog() throws {
        let service = try BoneInferenceService.bundled()

        XCTAssertEqual(service.providers().count, 21)
        XCTAssertEqual(service.provider(ident: "openai")?.ident, "OpenAI")
        XCTAssertNil(service.provider(ident: "FutureProvider"))
    }

    /// 遍历展开继承后的所有渠道，验证列表只包含本次响应，无发现地址的渠道不发送请求。
    func testEveryBundledProviderUsesOnlyItsUpstreamList() async throws {
        // 复用同一份渠道配置，逐项隔离请求，避免误用上一渠道的结果。
        let catalog = try BoneInferenceProviderCatalog.bundled()
        for entry in catalog.providers {
            // 同时覆盖通用 data 结构和 Google 的 models 结构，不接触真实账号。
            let transport = ServiceModelTransport(
                body: #"{"data":[{"id":"upstream-only"}],"models":[{"name":"models/upstream-only"}]}"#
            )
            let service = BoneInferenceService(catalog: catalog, transport: transport)
            // 兼容渠道没有默认地址，提供独立测试基址以触发正常发现。
            let configuration = BoneInferenceProviderConfiguration(
                kind: entry.providerKind, apiKey: "fixture",
                baseURL: entry.defaultBaseURL ?? URL(string: "https://gateway.example.invalid/v1")!,
                authenticationMode: entry.authenticationMode, userAgent: "BoneAgentKit-tests"
            )
            // 请求和结果都需符合该渠道的发现约束，不能只校验返回的 ID。
            let list = try await service.modelList(forProvider: entry.ident, configuration: configuration)
            let request = await transport.request
            if entry.ident == "VolcengineCodingPlan" {
                XCTAssertNil(request, entry.ident)
                XCTAssertEqual(list.discoveryOutcome, .notRequested, entry.ident)
                XCTAssertTrue(list.models.isEmpty, entry.ident)
            } else {
                XCTAssertEqual(request?.cachePolicy, .reloadIgnoringLocalCacheData, entry.ident)
                XCTAssertEqual(list.discoveryOutcome, .succeeded, entry.ident)
                XCTAssertEqual(list.models.map(\.id), ["upstream-only"], entry.ident)
            }
        }
    }

    /// 即使服务商有内置型号，也只采用本次请求的数据，禁止读取本机 HTTP 缓存。
    func testModelListUsesOnlyUncachedUpstreamResponse() async throws {
        let transport = ServiceModelTransport(
            body: #"{"data":[{"id":"gpt-future"}]}"#
        )
        let service = BoneInferenceService(
            catalog: try .bundled(),
            transport: transport
        )
        let configuration = BoneInferenceProviderConfiguration(
            kind: .openAI,
            apiKey: "fixture",
            baseURL: URL(string: "https://api.openai.com/v1")!
        )

        let list = try await service.modelList(
            forProvider: "OpenAI",
            configuration: configuration
        )

        XCTAssertEqual(list.models.map(\.id), ["gpt-future"])
        XCTAssertEqual(list.discoveryOutcome, .succeeded)
        let request = await transport.request
        XCTAssertEqual(request?.url, URL(string: "https://api.openai.com/v1/models"))
        XCTAssertEqual(request?.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testModelListIsEmptyWhenTransportFails() async throws {
        let transport = ServiceModelTransport(status: 500, body: #"{"error":"boom"}"#)
        let service = BoneInferenceService(
            catalog: try .bundled(),
            transport: transport
        )
        let configuration = BoneInferenceProviderConfiguration(
            kind: .openAI,
            apiKey: "fixture",
            baseURL: URL(string: "https://api.openai.com/v1")!
        )

        let list = try await service.modelList(
            forProvider: "OpenAI",
            configuration: configuration
        )

        XCTAssertTrue(list.models.isEmpty)
        XCTAssertEqual(list.discoveryOutcome, .transportFailure(.httpStatus(500)))
    }

    func testGatewayErrorEnvelopeMapsToInvalidCredential() async throws {
        let transport = ServiceModelTransport(
            body: #"{"code":1001,"msg":"令牌已过期或验证不正确","success":false}"#
        )
        let service = BoneInferenceService(
            catalog: try .bundled(),
            transport: transport
        )
        let configuration = BoneInferenceProviderConfiguration(
            kind: .zhipu,
            apiKey: "fixture",
            baseURL: URL(string: "https://open.bigmodel.cn/api/anthropic")!,
            userAgent: "BoneAgentKit-tests"
        )

        let list = try await service.modelList(
            forProvider: "ZhipuCodingPlan",
            configuration: configuration
        )

        XCTAssertEqual(list.discoveryOutcome, .transportFailure(.invalidCredential))
        XCTAssertTrue(list.models.isEmpty)
    }

    func testUnknownProviderThrowsTypedFailure() async throws {
        let service = try BoneInferenceService.bundled()
        let configuration = BoneInferenceProviderConfiguration(
            kind: .openAI,
            apiKey: "fixture",
            baseURL: URL(string: "https://api.openai.com/v1")!
        )

        do {
            _ = try await service.modelList(
                forProvider: "FutureProvider",
                configuration: configuration
            )
            XCTFail("Expected unknownProvider")
        } catch {
            XCTAssertEqual(
                error as? BoneInferenceService.Error,
                .unknownProvider("FutureProvider")
            )
        }
    }

    func testEndpointResolvesModelPlaceholder() throws {
        let service = try BoneInferenceService.bundled()
        let google = try XCTUnwrap(service.provider(ident: "Google"))

        XCTAssertEqual(
            try service.endpoint(for: google, operation: "chat", modelID: "gemini-2.5-flash"),
            URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
        )
    }

    func testServiceAcceptsInjectedCatalog() throws {
        let catalog = try BoneInferenceProviderCatalog.decode(data: Data(#"""
        {
          "schemaVersion": 1,
          "catalogVersion": 1,
          "verifiedAt": "2026-10-23",
          "providers": [
            {
              "ident": "TestProvider",
              "title": "Test",
              "icon": "icon_test",
              "adapter": "openAI",
              "authenticationMode": "bearer",
              "defaultBaseURL": "https://api.test.invalid/v1",
              "modelCatalogMode": "local",
              "sortOrder": 1,
              "apiPaths": { "chat": "/chat/completions" },
              "models": [
                {
                  "id": "test-model",
                  "displayName": "Test Model",
                  "capabilities": ["chat"],
                  "protocolVariant": "openAI",
                  "deprecated": false
                }
              ]
            }
          ]
        }
        """#.utf8))
        let service = BoneInferenceService(catalog: catalog)

        XCTAssertEqual(service.providers().map(\.ident), ["TestProvider"])
        XCTAssertEqual(
            try service.endpoint(for: XCTUnwrap(service.provider(ident: "testprovider")), operation: "chat"),
            URL(string: "https://api.test.invalid/v1/chat/completions")
        )
    }
}

private actor ServiceModelTransport: BoneInferenceHTTPTransport {
    /// 记录传入的发现请求，以便同时检查地址与缓存策略。
    private(set) var request: URLRequest?
    private let status: Int
    private let body: Data

    init(status: Int = 200, body: String) {
        self.status = status
        self.body = Data(body.utf8)
    }

    func send(_ request: URLRequest) async throws -> BoneInferenceHTTPResponse {
        record(request)
    }

    func sendRetryableForModels(_ request: URLRequest) async throws -> BoneInferenceHTTPResponse {
        record(request)
    }

    func sendEventStream(
        _ request: URLRequest,
        options: BoneInferenceEventStreamOptions
    ) async throws -> BoneInferenceEventStreamResponse {
        throw BoneInferenceTransportError.invalidConfiguration
    }

    private func record(_ request: URLRequest) -> BoneInferenceHTTPResponse {
        self.request = request
        return BoneInferenceHTTPResponse(statusCode: status, data: body)
    }
}

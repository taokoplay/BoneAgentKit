import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import BoneAgentKit

final class ProviderModelListTests: XCTestCase {
    private func entry(_ ident: String) throws -> BoneInferenceProviderCatalog.Entry {
        try XCTUnwrap(try BoneInferenceProviderCatalog.bundled().provider(ident: ident))
    }

    private func load(
        _ entry: BoneInferenceProviderCatalog.Entry,
        _ configuration: BoneInferenceProviderConfiguration,
        discoverer: (any BoneInferenceModelDiscovering)? = nil
    ) async throws -> BoneInferenceProviderModelList {
        try await BoneInferenceProviderModelListLoader(
            configuration: configuration,
            discoverer: discoverer
        ).load(for: entry)
    }

    // MARK: - 上游列表投影

    /// 本地声明不能补入候选项，同 ID 重复时保留上游首次出现的顺序与名称。
    func testListingKeepsOnlyUniqueDiscoveredModelsInResponseOrder() throws {
        let openAI = try entry("OpenAI")
        XCTAssertTrue(try BoneInferenceProviderModelList(entry: openAI).models.isEmpty)
        let listing = try BoneInferenceProviderModelList(entry: openAI, discovered: [
            .init(id: "gpt-future", displayName: "GPT Future"),
            .init(id: "gpt-4.1-mini", displayName: "Remote Rename"),
            .init(id: "gpt-future", displayName: "Duplicate"),
        ])

        XCTAssertEqual(listing.providerIdent, "OpenAI")
        XCTAssertEqual(listing.catalogMode, .local)
        XCTAssertEqual(listing.baseURL, URL(string: "https://api.openai.com/v1"))
        XCTAssertEqual(listing.models.map(\.id), ["gpt-future", "gpt-4.1-mini"])
        XCTAssertEqual(listing.models.first?.displayName, "GPT Future")
        XCTAssertEqual(listing.discoveryOutcome, .notRequested)
    }

    /// 即便命中同名声明，也不能用本地能力或展示名覆盖上游。
    func testDiscoveredModelIgnoresMatchingCatalogMetadata() throws {
        let openAI = try entry("OpenAI")
        let listing = try BoneInferenceProviderModelList(entry: openAI, discovered: [
            .init(id: "gpt-4.1-mini", displayName: "Remote Rename", capabilities: [.image]),
        ])

        let model = try XCTUnwrap(listing.models.first)
        XCTAssertEqual(model.origins, [.discovery])
        XCTAssertEqual(model.displayName, "Remote Rename")
        XCTAssertEqual(model.capabilities, [.image])
        XCTAssertNil(model.catalogModel)
        XCTAssertEqual(model.chatEndpoint, URL(string: "https://api.openai.com/v1/chat/completions"))
    }

    func testDiscoveredOnlyModelKeepsDescriptorCapabilitiesAndNoCatalogDeclaration() throws {
        let openAI = try entry("OpenAI")
        let listing = try BoneInferenceProviderModelList(entry: openAI, discovered: [
            .init(id: "gpt-future", displayName: "", capabilities: [.chat]),
        ])

        let model = try XCTUnwrap(listing.models.last)
        XCTAssertEqual(model.origins, [.discovery])
        XCTAssertEqual(model.displayName, "gpt-future")
        XCTAssertNil(model.catalogModel)
        XCTAssertEqual(model.capabilities, [.chat])
    }

    // MARK: - Upstream endpoints

    func testEndpointResolutionUsesConfiguredBaseURLAndDeduplicatesProviderPath() throws {
        let tokenPlan = try entry("MiMoTokenPlan")
        let override = URL(string: "https://token-plan-cn.example.invalid/anthropic")!

        XCTAssertEqual(
            try tokenPlan.resolvedEndpoint(operation: "chat"),
            URL(string: "https://token-plan-cn.xiaomimimo.com/anthropic/v1/messages")
        )
        XCTAssertEqual(
            try tokenPlan.resolvedEndpoint(operation: "chat", overrideBaseURL: override),
            URL(string: "https://token-plan-cn.example.invalid/anthropic/v1/messages")
        )
    }

    func testEndpointResolutionSubstitutesModelPlaceholder() throws {
        let google = try entry("Google")
        XCTAssertEqual(
            try google.resolvedEndpoint(operation: "chat", modelID: "gemini-2.5-flash"),
            URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
        )
    }

    func testEndpointResolutionLeavesAbsoluteOperationPathUntouched() throws {
        let miniMax = try entry("MiniMax")
        XCTAssertEqual(
            try miniMax.resolvedEndpoint(operation: "image"),
            URL(string: "https://api.minimaxi.com/v1/image_generation")
        )
    }

    func testUndeclaredOrEmptyOperationHasNoEndpoint() throws {
        let openAI = try entry("OpenAI")
        XCTAssertNil(try openAI.resolvedEndpoint(operation: "embedding"))

        let compatible = try entry("OpenAICompatible")
        XCTAssertNil(
            try compatible.resolvedEndpoint(
                operation: "chat",
                overrideBaseURL: URL(string: "https://gateway.example.invalid/v1")!
            )
        )
    }

    // MARK: - 仅上游发现，未请求或失败时返回空列表

    func testManualProviderReturnsEmptyListingWithoutRequest() async throws {
        let source = try entry("OpenAICompatible")
        let compatible = BoneInferenceProviderCatalog.Entry(
            ident: source.ident, title: source.title, iconID: source.iconID,
            providerKind: source.providerKind, providerProtocol: source.providerProtocol,
            authenticationMode: source.authenticationMode, defaultBaseURL: nil, inviteURL: nil,
            documentationURL: nil, catalogMode: .manual, sortOrder: source.sortOrder,
            apiPaths: source.apiPaths, discovery: nil, models: try entry("OpenAI").models
        )
        let configuration = BoneInferenceProviderConfiguration(
            kind: .custom,
            apiKey: "fixture",
            baseURL: URL(string: "https://gateway.example.invalid/v1")!,
            endpointSecurityPolicy: .custom
        )
        let discoverer = RecordingDiscoverer([.init(id: "should-not-be-used", displayName: "x")])

        let listing = try await load(compatible, configuration, discoverer: discoverer)

        let sent = await discoverer.lastDiscovery
        XCTAssertTrue(listing.models.isEmpty)
        XCTAssertEqual(listing.discoveryOutcome, .notRequested)
        XCTAssertNil(sent)
    }

    /// 未注入发现客户端时，不允许从目录构造模型列表。
    func testWithoutDiscovererReturnsEmptyListWithoutRequest() async throws {
        let openAI = try entry("OpenAI")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .openAI,
            apiKey: "fixture",
            baseURL: try XCTUnwrap(openAI.defaultBaseURL)
        )

        let listing = try await load(openAI, configuration)

        XCTAssertTrue(listing.models.isEmpty)
        XCTAssertEqual(listing.discoveryOutcome, .notRequested)
    }

    func testRemoteDiscoverySuccessMarksDiscoveredOrigin() async throws {
        let agnes = try entry("Agnes")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .agnes,
            apiKey: "fixture",
            baseURL: URL(string: "https://apihub.agnes-ai.com/v1")!
        )
        let discoverer = RecordingDiscoverer([.init(id: "agnes-chat", displayName: "Agnes Chat")])

        let listing = try await load(agnes, configuration, discoverer: discoverer)

        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
        XCTAssertEqual(listing.models.map(\.id), ["agnes-chat"])
        XCTAssertEqual(listing.models.first?.origins, [.discovery])
        XCTAssertEqual(
            listing.models.first?.chatEndpoint,
            URL(string: "https://apihub.agnes-ai.com/v1/chat/completions")
        )
        let sent = await discoverer.lastDiscovery
        XCTAssertEqual(sent?.endpoint, URL(string: "https://apihub.agnes-ai.com/v1/models"))
        XCTAssertEqual(sent?.protocol, .openAI)
        XCTAssertEqual(sent?.authenticationMode, .bearer)
    }

    func testRemoteDiscoveryFailureReturnsEmptyList() async throws {
        let agnes = try entry("Agnes")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .agnes,
            apiKey: "fixture",
            baseURL: URL(string: "https://apihub.agnes-ai.com/v1")!
        )

        let listing = try await load(agnes, configuration, discoverer: FailingTransportDiscoverer())

        XCTAssertTrue(listing.models.isEmpty)
        XCTAssertEqual(listing.discoveryOutcome, .transportFailure(.invalidResponse))
    }

    func testNewAPIRemoteDerivesModelsPathFromConfiguredBaseURL() async throws {
        let newAPI = try entry("NewApi")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .newAPI,
            apiKey: "fixture",
            baseURL: URL(string: "https://gateway.example.invalid/v1")!,
            endpointSecurityPolicy: .custom
        )
        let discoverer = RecordingDiscoverer([.init(id: "custom-model", displayName: "Custom")])

        let listing = try await load(newAPI, configuration, discoverer: discoverer)

        let sent = await discoverer.lastDiscovery
        XCTAssertEqual(sent?.endpoint, URL(string: "https://gateway.example.invalid/v1/models"))
        XCTAssertEqual(
            listing.models.first?.chatEndpoint,
            URL(string: "https://gateway.example.invalid/v1/chat/completions")
        )
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
    }

    func testLocalCatalogModeReturnsOnlyUpstreamModels() async throws {
        let openAI = try entry("OpenAI")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .openAI,
            apiKey: "fixture",
            baseURL: URL(string: "https://api.openai.com/v1")!
        )
        let discoverer = RecordingDiscoverer([.init(id: "gpt-future", displayName: "GPT Future")])

        let listing = try await load(openAI, configuration, discoverer: discoverer)

        let sent = await discoverer.lastDiscovery
        XCTAssertEqual(sent?.endpoint, URL(string: "https://api.openai.com/v1/models"))
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
        XCTAssertEqual(listing.models.map(\.id), ["gpt-future"])
    }

    func testDiscoveryFailureDoesNotExposeBuiltInCatalog() async throws {
        let openAI = try entry("OpenAI")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .openAI,
            apiKey: "fixture",
            baseURL: URL(string: "https://api.openai.com/v1")!
        )

        let listing = try await load(openAI, configuration, discoverer: FailingTransportDiscoverer())

        XCTAssertTrue(listing.models.isEmpty)
        XCTAssertEqual(listing.discoveryOutcome, .transportFailure(.invalidResponse))
    }

    func testMissingModelsEndpointReturnsEmptyWithoutRequest() async throws {
        let codingPlan = try entry("VolcengineCodingPlan")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .anthropic,
            apiKey: "fixture",
            baseURL: URL(string: "https://ark.cn-beijing.volces.com/api/plan")!
        )
        let discoverer = RecordingDiscoverer([.init(id: "unused", displayName: "unused")])

        let listing = try await load(codingPlan, configuration, discoverer: discoverer)

        let sent = await discoverer.lastDiscovery
        XCTAssertNil(sent)
        XCTAssertTrue(listing.models.isEmpty)
        XCTAssertEqual(listing.discoveryOutcome, .notRequested)
    }

    func testDeepSeekModelsEndpointFollowsConfiguredOrigin() async throws {
        let deepSeek = try entry("DeepSeek")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .anthropic,
            apiKey: "fixture",
            baseURL: URL(string: "https://gateway.example.invalid/proxy")!,
            endpointSecurityPolicy: .custom
        )
        let discoverer = RecordingDiscoverer([.init(id: "deepseek-v9", displayName: "DeepSeek V9")])

        let listing = try await load(deepSeek, configuration, discoverer: discoverer)

        let sent = await discoverer.lastDiscovery
        XCTAssertEqual(sent?.endpoint, URL(string: "https://gateway.example.invalid/models"))
        XCTAssertEqual(sent?.protocol, .openAI)
        XCTAssertEqual(sent?.authenticationMode, .bearer)
        XCTAssertTrue(listing.models.contains { $0.id == "deepseek-v9" })
    }

    func testAnthropicModelsPathFollowsConfiguredBasePath() async throws {
        let anthropic = try entry("Anthropic")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .anthropic,
            apiKey: "fixture",
            baseURL: URL(string: "https://gateway.example.invalid/anthropic-proxy")!,
            authenticationMode: .anthropicDual,
            endpointSecurityPolicy: .custom
        )
        let discoverer = RecordingDiscoverer([.init(id: "claude-future", displayName: "Claude Future")])

        let listing = try await load(anthropic, configuration, discoverer: discoverer)

        let sent = await discoverer.lastDiscovery
        XCTAssertEqual(
            sent?.endpoint,
            URL(string: "https://gateway.example.invalid/anthropic-proxy/v1/models")
        )
        XCTAssertEqual(sent?.protocol, .anthropic)
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
    }

    func testQwenAnthropicModelsPathUsesCompatibleModeEndpoint() async throws {
        let qwen = try entry("QwenAnthropic")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .zhipu,
            apiKey: "fixture",
            baseURL: URL(string: "https://dashscope.aliyuncs.com/apps/anthropic")!
        )
        let discoverer = RecordingDiscoverer([.init(id: "qwen3.8-max", displayName: "Qwen3.8 Max")])

        let listing = try await load(qwen, configuration, discoverer: discoverer)

        let sent = await discoverer.lastDiscovery
        XCTAssertEqual(
            sent?.endpoint,
            URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/models")
        )
        XCTAssertEqual(sent?.protocol, .openAI)
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
    }

    func testMiniMaxModelsPathUsesConfiguredOriginWithoutPrefix() async throws {
        let miniMax = try entry("MiniMax")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .miniMax,
            apiKey: "fixture",
            baseURL: URL(string: "https://gateway.example.invalid/anthropic")!,
            endpointSecurityPolicy: .custom
        )
        let discoverer = RecordingDiscoverer([.init(id: "MiniMax-M9", displayName: "MiniMax M9")])

        let listing = try await load(miniMax, configuration, discoverer: discoverer)

        let sent = await discoverer.lastDiscovery
        XCTAssertEqual(sent?.endpoint, URL(string: "https://gateway.example.invalid/v1/models"))
        XCTAssertEqual(sent?.protocol, .miniMax)
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
    }

    func testZhipuFollowsConfiguredBaseForModelDiscovery() async throws {
        let zhipu = try entry("Zhipu")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .zhipu,
            apiKey: "fixture",
            baseURL: URL(string: "https://gateway.example.invalid/proxy/v4")!,
            endpointSecurityPolicy: .custom
        )
        let transport = ModelListTransport(body: #"{"data":[{"id":"glm-5.3","name":"GLM-5.3"}]}"#)
        let client = BoneInferenceModelDiscoveryClient(configuration: configuration, transport: transport)
        let listing = try await load(zhipu, configuration, discoverer: client)
        let urls = await transport.requestURLs
        let headers = await transport.lastHeaders
        XCTAssertEqual(urls, [URL(string: "https://gateway.example.invalid/proxy/v4/models")])
        XCTAssertEqual(headers["Authorization"], "Bearer fixture")
        XCTAssertNil(headers["anthropic-version"])
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
        XCTAssertEqual(listing.models.map(\.id), ["glm-5.3"])
        XCTAssertEqual(listing.models.last?.displayName, "GLM-5.3")
        XCTAssertEqual(listing.models.last?.origins, [.discovery])
    }

    func testZhipuCodingPlanOnlyListsDiscoveredModels() async throws {
        let codingPlan = try entry("ZhipuCodingPlan")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .zhipu,
            apiKey: "fixture",
            baseURL: URL(string: "https://open.bigmodel.cn/api/anthropic")!,
            userAgent: "BoneAgentKit-tests"
        )
        let discoverer = RecordingDiscoverer([.init(id: "glm-5.3", displayName: "GLM-5.3")])

        let listing = try await load(codingPlan, configuration, discoverer: discoverer)

        let sent = await discoverer.lastDiscovery
        XCTAssertEqual(
            sent?.endpoint,
            URL(string: "https://open.bigmodel.cn/api/anthropic/v1/models")
        )
        XCTAssertEqual(sent?.protocol, .anthropic)
        XCTAssertEqual(sent?.authenticationMode, .bearerWithUserAgent)
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
        XCTAssertEqual(listing.models.map(\.id), ["glm-5.3"])
    }

    func testZhipuCodingPlanReturnsNoPresetModelsWhenUpstreamFails() async throws {
        let codingPlan = try entry("ZhipuCodingPlan")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .zhipu,
            apiKey: "fixture",
            baseURL: URL(string: "https://open.bigmodel.cn/api/anthropic")!,
            userAgent: "BoneAgentKit-tests"
        )

        let listing = try await load(
            codingPlan,
            configuration,
            discoverer: FailingTransportDiscoverer()
        )

        XCTAssertEqual(listing.discoveryOutcome, .transportFailure(.invalidResponse))
        XCTAssertTrue(listing.models.isEmpty)
    }

    func testNonTransportDiscovererErrorReturnsEmptyAndGenericFailure() async throws {
        let openAI = try entry("OpenAI")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .openAI,
            apiKey: "fixture",
            baseURL: URL(string: "https://api.openai.com/v1")!
        )

        let listing = try await load(openAI, configuration, discoverer: UnexpectedFailureDiscoverer())

        XCTAssertTrue(listing.models.isEmpty)
        XCTAssertEqual(listing.discoveryOutcome, .failed)
    }

    // MARK: - Unified path through the real discovery client

    func testZhipuCodingPlanDiscoverySendsAnthropicHeadersThroughRealClient() async throws {
        let codingPlan = try entry("ZhipuCodingPlan")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .zhipu,
            apiKey: "fixture",
            baseURL: URL(string: "https://open.bigmodel.cn/api/anthropic")!,
            userAgent: "BoneAgentKit-tests"
        )
        let transport = ModelListTransport(
            body: #"{"data":[{"id":"glm-5.3","display_name":"GLM-5.3"}]}"#
        )
        let client = BoneInferenceModelDiscoveryClient(
            configuration: configuration,
            transport: transport
        )

        let listing = try await load(codingPlan, configuration, discoverer: client)

        let urls = await transport.requestURLs
        let headers = await transport.lastHeaders
        XCTAssertEqual(urls, [URL(string: "https://open.bigmodel.cn/api/anthropic/v1/models")])
        XCTAssertEqual(headers["anthropic-version"], "2023-06-01")
        XCTAssertEqual(headers["User-Agent"], "BoneAgentKit-tests")
        XCTAssertEqual(headers["Authorization"], "Bearer fixture")
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
        XCTAssertEqual(listing.models.map(\.id), ["glm-5.3"])
        XCTAssertEqual(listing.models.first?.displayName, "GLM-5.3")
    }

    func testListingUsesDiscoveryClientAndFollowsConfiguredAgnesSite() async throws {
        let agnes = try entry("Agnes")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .agnes,
            apiKey: "fixture",
            baseURL: URL(string: "https://apihub.agnes-ai.com/v1")!
        )
        let transport = ModelListTransport(body: #"{"data":[{"id":"agnes-live"}]}"#)
        let client = BoneInferenceModelDiscoveryClient(
            configuration: configuration,
            transport: transport
        )

        let listing = try await load(agnes, configuration, discoverer: client)

        let urls = await transport.requestURLs
        XCTAssertEqual(urls, [URL(string: "https://apihub.agnes-ai.com/v1/models")])
        XCTAssertEqual(listing.models.map(\.id), ["agnes-live"])
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
    }

    func testListingUsesDiscoveryClientForNewAPIEnvelope() async throws {
        let newAPI = try entry("NewApi")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .newAPI,
            apiKey: "fixture",
            baseURL: URL(string: "https://gateway.example.invalid/v1")!,
            endpointSecurityPolicy: .custom
        )
        let transport = ModelListTransport(
            body: #"{"success":true,"data":[{"id":"relay-model"}]}"#
        )
        let client = BoneInferenceModelDiscoveryClient(
            configuration: configuration,
            transport: transport
        )

        let listing = try await load(newAPI, configuration, discoverer: client)

        let urls = await transport.requestURLs
        XCTAssertEqual(urls, [URL(string: "https://gateway.example.invalid/v1/models")])
        XCTAssertEqual(listing.models.map(\.id), ["relay-model"])
        XCTAssertEqual(listing.discoveryOutcome, .succeeded)
        XCTAssertEqual(
            listing.models.first?.chatEndpoint,
            URL(string: "https://gateway.example.invalid/v1/chat/completions")
        )
    }

    func testListingIsEmptyWhenDiscoveryClientGetsHTTPError() async throws {
        let openAI = try entry("OpenAI")
        let configuration = BoneInferenceProviderConfiguration(
            kind: .openAI,
            apiKey: "fixture",
            baseURL: URL(string: "https://api.openai.com/v1")!
        )
        let transport = ModelListTransport(status: 500, body: #"{"error":"boom"}"#)
        let client = BoneInferenceModelDiscoveryClient(
            configuration: configuration,
            transport: transport
        )

        let listing = try await load(openAI, configuration, discoverer: client)

        XCTAssertTrue(listing.models.isEmpty)
        XCTAssertEqual(listing.discoveryOutcome, .transportFailure(.httpStatus(500)))
    }
}

private actor RecordingDiscoverer: BoneInferenceModelDiscovering {
    private(set) var lastDiscovery: BoneInferenceProviderCatalog.Discovery?
    private let models: [BoneInferenceModelDescriptor]

    init(_ models: [BoneInferenceModelDescriptor]) {
        self.models = models
    }

    func discover(
        using discovery: BoneInferenceProviderCatalog.Discovery
    ) async throws -> [BoneInferenceModelDescriptor] {
        lastDiscovery = discovery
        return models
    }

}

private actor FailingTransportDiscoverer: BoneInferenceModelDiscovering {
    func discover(
        using discovery: BoneInferenceProviderCatalog.Discovery
    ) async throws -> [BoneInferenceModelDescriptor] {
        throw BoneInferenceTransportError.invalidResponse
    }

}

private struct UnexpectedFailureDiscoverer: BoneInferenceModelDiscovering {
    struct Failure: Error {}

    func discover(
        using discovery: BoneInferenceProviderCatalog.Discovery
    ) async throws -> [BoneInferenceModelDescriptor] {
        throw Failure()
    }
}

private actor ModelListTransport: BoneInferenceHTTPTransport {
    private(set) var requestURLs: [URL] = []
    private(set) var lastHeaders: [String: String] = [:]
    private let status: Int
    private let body: Data

    init(status: Int = 200, body: String) {
        self.status = status
        self.body = Data(body.utf8)
    }

    func send(_ request: URLRequest) async throws -> BoneInferenceHTTPResponse {
        response(for: request)
    }

    func sendRetryableForModels(_ request: URLRequest) async throws -> BoneInferenceHTTPResponse {
        response(for: request)
    }

    func sendEventStream(
        _ request: URLRequest,
        options: BoneInferenceEventStreamOptions
    ) async throws -> BoneInferenceEventStreamResponse {
        throw BoneInferenceTransportError.invalidConfiguration
    }

    private func response(for request: URLRequest) -> BoneInferenceHTTPResponse {
        if let url = request.url {
            requestURLs.append(url)
        }
        lastHeaders = request.allHTTPHeaderFields ?? [:]
        return BoneInferenceHTTPResponse(statusCode: status, data: body)
    }
}

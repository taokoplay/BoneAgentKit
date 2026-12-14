import Foundation

/// 单个 Provider 的只读模型列表，仅投影上游发现结果。
///
/// 通过 `BoneInferenceService.modelList(forProvider:configuration:)` 请求上游；
/// 本类型不联网、不持久化，也不使用目录中的模型声明补全结果。
public struct BoneInferenceProviderModelList: Equatable, Sendable {
    /// 保留 `catalog` 以兼容既有调用方；服务返回的模型只有 `discovery` 来源。
    public enum Origin: String, Codable, Hashable, Sendable {
        case catalog
        case discovery
    }

    /// 上游模型列表请求的实际结果。
    public enum DiscoveryOutcome: Equatable, Sendable {
        /// 没有 discoverer、没有可用模型列表端点，或 `manual` 目录不发起请求。
        case notRequested
        /// 上游返回了非空模型列表。
        case succeeded
        /// 上游请求以已知传输或解析错误失败。
        case transportFailure(BoneInferenceTransportError)
        /// 自定义 discoverer 抛出了非传输错误。
        case failed
    }

    /// 上游模型条目。
    public struct Model: Equatable, Sendable {
        public let id: String
        public let displayName: String
        public let origins: Set<Origin>
        public let capabilities: Set<BoneInferenceProviderCatalog.Capability>
        /// 目录 `chat` 操作解析出的上游地址；未声明或没有可用基址时为 `nil`。
        public let chatEndpoint: URL?
        /// 兼容旧版调用方；上游列表不查本地声明，此字段为 `nil`。
        public let catalogModel: BoneInferenceProviderCatalog.Model?

        public init(
            id: String,
            displayName: String,
            origins: Set<Origin>,
            capabilities: Set<BoneInferenceProviderCatalog.Capability>,
            chatEndpoint: URL?,
            catalogModel: BoneInferenceProviderCatalog.Model?
        ) {
            self.id = id
            self.displayName = displayName
            self.origins = origins
            self.capabilities = capabilities
            self.chatEndpoint = chatEndpoint
            self.catalogModel = catalogModel
        }
    }

    public let providerIdent: String
    public let providerTitle: String
    public let catalogMode: BoneInferenceProviderCatalog.CatalogMode
    /// Host 实际使用的基址；列表地址与模型端点都由它解析。
    public let baseURL: URL?
    public let models: [Model]
    /// 上游模型列表请求的结果；服务未请求或请求失败时列表为空。
    public let discoveryOutcome: DiscoveryOutcome

    /// 按发现顺序投影模型，同 ID 仅保留首条。目录只提供渠道信息和聊天端点。
    public init(
        entry: BoneInferenceProviderCatalog.Entry,
        discovered: [BoneInferenceModelDescriptor] = [],
        baseURL: URL? = nil,
        discoveryOutcome: DiscoveryOutcome = .notRequested
    ) throws {
        let resolvedBaseURL = baseURL ?? entry.defaultBaseURL
        var seen = Set<String>()
        var models: [Model] = []
        models.reserveCapacity(discovered.count)

        for descriptor in discovered where seen.insert(descriptor.id).inserted {
            let trimmedName = descriptor.displayName.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            models.append(Model(
                id: descriptor.id,
                displayName: trimmedName.isEmpty ? descriptor.id : trimmedName,
                origins: [.discovery],
                capabilities: descriptor.capabilities,
                chatEndpoint: try entry.resolvedEndpoint(
                    operation: "chat",
                    modelID: descriptor.id,
                    overrideBaseURL: resolvedBaseURL
                ),
                catalogModel: nil
            ))
        }

        self.providerIdent = entry.ident
        self.providerTitle = entry.title
        self.catalogMode = entry.catalogMode
        self.baseURL = resolvedBaseURL
        self.models = models
        self.discoveryOutcome = discoveryOutcome
    }
}

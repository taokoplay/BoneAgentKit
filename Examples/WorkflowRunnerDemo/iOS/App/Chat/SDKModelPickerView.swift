import SwiftUI
import BoneAgentKit

struct SDKModelPickerView: View {
    let settings: DemoLiveChatSettings
    let apiKey: String
    @Binding var modelID: String
    var isUITesting = false
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var models: [BoneInferenceProviderModelList.Model] = []
    @State private var status = "正在请求上游模型…"
    @State private var isRefreshing = false
    @State private var refreshTask: Task<Void, Never>?

    private var filteredModels: [BoneInferenceProviderModelList.Model] {
        models.filter { search.isEmpty || $0.id.localizedCaseInsensitiveContains(search)
            || $0.displayName.localizedCaseInsensitiveContains(search) }
    }

    /// 仅检查发现所需的渠道配置；有效连接即使未选型号也能请求上游。
    private var unavailableReason: String? {
        guard let entry = try? settings.provider.catalogEntry() else { return "服务商配置不可用" }
        guard entry.catalogMode != .manual, entry.apiPaths["models"]?.isEmpty == false || entry.discovery != nil else {
            return "此渠道未配置模型列表接口"
        }
        guard !settings.usesFullEndpointURL || settings.provider.isCompatibleGateway else {
            return "完整接口 URL 不支持模型发现"
        }
        guard DemoLiveChatSettings.connectionURL(settings.baseURL) != nil else { return "请先填写有效的 HTTPS 接口地址" }
        guard settings.provider.isCompatibleGateway || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "未填写 API Key"
        }
        return nil
    }

    private var canRefresh: Bool {
        !isRefreshing && unavailableReason == nil
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    SDKProviderIcon(provider: settings.provider, size: 28)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(settings.provider.title).font(.headline)
                        Text(unavailableReason ?? status).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("sdkModelSource")
                    }
                    if isRefreshing { ProgressView().accessibilityLabel("正在刷新模型") }
                }
                .padding(.vertical, 4)
                if !isRefreshing && !models.isEmpty && !modelID.isEmpty && !models.contains(where: { $0.id == modelID }) {
                    Text("当前模型 \(modelID) 未在列表中，仍可保留或返回手动填写。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                ForEach(filteredModels, id: \.id) { model in
                    Button {
                        modelID = model.id
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            SDKProviderIcon(provider: settings.provider)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(model.displayName).font(.headline).foregroundStyle(.primary)
                                if model.displayName != model.id {
                                    Text(model.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                                if model.capabilities.isEmpty {
                                    Text("能力未核验").font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 4)
                            if model.id == modelID {
                                Image(systemName: "checkmark").foregroundStyle(Color("AccentColor"))
                                    .accessibilityLabel("已选择")
                            }
                        }
                        .frame(minHeight: 52)
                        .contentShape(.rect)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(model.id == modelID ? "已选择" : "")
                    .accessibilityIdentifier("sdkModel_\(model.id)")
                }
            } header: { Text("可选模型 · \(filteredModels.count)") }
              footer: { Text("图标代表当前服务商；模型权限和工具能力以实际请求为准。") }
            if filteredModels.isEmpty && !isRefreshing {
                if !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    ContentUnavailableView {
                        Label("暂无可选模型", systemImage: "square.stack")
                    } actions: {
                        Button("手动填写 ID") { dismiss() }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
        .navigationTitle("选择模型")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索模型名称或 ID")
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await refreshModels() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新上游", systemImage: "arrow.clockwise", action: refresh)
                    .disabled(!canRefresh)
                    .accessibilityIdentifier("refreshSDKModels")
            }
        }
        .task { await refreshModels() }
        .onDisappear { refreshTask?.cancel() }
    }

    private func refresh() {
        guard canRefresh, refreshTask == nil else { return }
        refreshTask = Task {
            await refreshModels()
            refreshTask = nil
        }
    }

    private func refreshModels() async {
        guard canRefresh else { return }
        isRefreshing = true
        status = "正在请求上游模型…"
        defer { isRefreshing = false }
        do {
            let catalog = try makeCatalog()
            // 刷新期间即撤下旧候选；失败、取消均不覆盖用户手填或已选的 ID。
            models = []
            let list = try await catalog.modelList(for: settings, apiKey: apiKey)
            try Task.checkCancellation()
            switch list.discoveryOutcome {
            case .succeeded:
                models = DemoChatCatalog.chatModels(in: list)
                status = isUITesting ? "上游已更新（UI 测试替身）" : "上游模型 · \(models.count) 个模型"
            case .notRequested:
                status = "当前地址无法推导模型列表"
            case .transportFailure(let failure):
                switch failure {
                case .invalidCredential, .httpStatus(401), .httpStatus(403):
                    status = "鉴权失败"
                default: status = "上游请求失败"
                }
            case .failed: status = "上游请求失败"
            }
        } catch is CancellationError {
            // 离开选择页时结束请求，不发布取消结果。
        } catch {
            models = []
            status = (error as? DemoChatConfigurationError)?.message ?? "无法更新模型"
        }
    }

    private func makeCatalog() throws -> DemoChatCatalog {
        if isUITesting {
            let response: String
            if settings.provider.isCompatibleGateway {
                response = #"{"data":[{"id":"ui-gateway-model"}]}"#
            } else if ["Zhipu", "ZhipuCodingPlan"].contains(settings.provider.catalogIdent) {
                response = #"{"data":[{"id":"glm-5.3","display_name":"GLM-5.3","name":"GLM-5.3"},{"id":"glm-5.3-flash","display_name":"GLM-5.3-Flash","name":"GLM-5.3-Flash"}]}"#
            } else if settings.provider == .gemini {
                response = #"{"models":[{"name":"models/ui-discovered-model"}]}"#
            } else {
                response = #"{"data":[{"id":"ui-discovered-model"}]}"#
            }
            // 离线用例模拟首次成功后凭据失效，验证刷新不会保留失效的候选。
            let failRefresh = !models.isEmpty && ProcessInfo.processInfo.arguments.contains("--fail-model-refresh")
            let discoveryData = Data(response.utf8)
            let transport = BoneInferenceURLSessionTransport(loader: { _ in
                return (discoveryData, .init(statusCode: failRefresh ? 401 : 200, headers: ["content-type": "application/json"]))
            })
            return try DemoChatCatalog(catalog: DemoChatProvider.bundledCatalog(), transport: transport)
        }
        return try DemoChatCatalog()
    }
}

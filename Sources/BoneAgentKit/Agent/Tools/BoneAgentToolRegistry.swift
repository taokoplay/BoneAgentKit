import Foundation

/// Tool Registry 初始化错误。
public enum BoneAgentToolRegistryError: Error, Equatable, Sendable {
    case duplicateToolID(String)
}

/// 按稳定 ID 保存并调用类型擦除 Tool。
public struct BoneAgentToolRegistry: Sendable {
    private let toolsByID: [String: BoneAnyAgentTool]

    public init(tools: [BoneAnyAgentTool]) throws {
        var indexedTools: [String: BoneAnyAgentTool] = [:]
        for tool in tools {
            guard indexedTools[tool.definition.id] == nil else {
                throw BoneAgentToolRegistryError.duplicateToolID(tool.definition.id)
            }
            indexedTools[tool.definition.id] = tool
        }
        toolsByID = indexedTools
    }

    /// 追加 SDK 整理工具，已有稳定 ID 或 wire name 冲突时保留原目录供 Agent 拒绝装配。
    /// 返回静态目录，Conversation 与每轮执行使用同一组工具身份。
    func addingContextMaintenanceTool() -> Self {
        let definition = BoneContextMaintenance.definition
        guard toolsByID[definition.id] == nil,
              !toolsByID.values.contains(where: { $0.definition.wireName == definition.wireName }) else { return self }
        var tools = toolsByID
        tools[definition.id] = .init(contextMaintenanceDefinition: definition)
        return .init(indexedTools: tools)
    }

    /// 使用已校验的工具索引初始化，无需对同一目录重复查重。
    private init(indexedTools: [String: BoneAnyAgentTool]) {
        toolsByID = indexedTools
    }

    public var definitions: [BoneAgentToolDefinition] {
        toolsByID.values.map(\.definition).sorted { $0.id < $1.id }
    }

    public func tool(id: String) -> BoneAnyAgentTool? {
        toolsByID[id]
    }

    public func executeContent(id: String, input: Data,
                               context: any BoneAgentToolContext) async throws -> BoneToolResultContent {
        guard let tool = toolsByID[id] else { throw BoneAgentToolError.toolNotFound(id) }
        return try await tool.executeContent(input: input, context: context)
    }

    public func execute(
        id: String,
        input: Data,
        context: any BoneAgentToolContext
    ) async throws -> Data {
        guard let tool = toolsByID[id] else {
            throw BoneAgentToolError.toolNotFound(id)
        }
        return try await tool.execute(input: input, context: context)
    }
}

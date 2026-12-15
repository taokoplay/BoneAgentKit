import Foundation

/// 单次推理请求的预算与日志计量，避免为同一长请求重复编码或保留无用正文。
struct BoneInferenceRequestMeasurement {
    /// 原有 Run 预算口径：完整请求 JSON 字节加逐次图片 Base64 预留。
    let inputBytes: Int
    /// 仅在 Debug 实际输出且隐私规则允许时保留的正文；其他情况为 nil。
    let privatePayload: String?

    /// 输入请求、可选预计费字节与日志许可，生成计量结果；编码闭包供回归验证次数，错误原样传播。
    init(
        request: BoneInferenceRequest,
        precomputedInputBytes: Int? = nil,
        logging: BoneAgentLoggerConfiguration,
        permitsPrivatePayload: Bool,
        encode: (BoneInferenceRequest) throws -> Data = { try JSONEncoder().encode($0) }
    ) throws {
        // 与日志 write 的 Debug 门禁一致，避免日志被过滤时仍生成敏感正文。
        let capturesPayload = logging.isDebugEnabled && logging.minimumLevel <= .debug
            && logging.includesSensitivePayloads && permitsPrivatePayload
        if let precomputedInputBytes, !capturesPayload {
            inputBytes = precomputedInputBytes
            privatePayload = nil
            return
        }
        // 普通请求只编码一次；同一数据同时用于预算计量和获准的日志正文。
        let data = try encode(request)
        inputBytes = try precomputedInputBytes ?? request.accountedInputBytes(encodedByteCount: data.count)
        privatePayload = capturesPayload ? String(decoding: data, as: UTF8.self) : nil
    }
}

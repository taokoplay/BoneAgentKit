import Foundation
import SwiftUI

/// 在实验室展示同一资源任务的两组离线执行结果。
struct ResourceCompactionComparisonView: View {
    /// 运行身份交给 SwiftUI 管理，页面退出时会取消对应任务。
    @State private var runID: UUID?
    /// 最近一次完成的对照报告。
    @State private var report: ResourceCompactionComparison.Report?
    /// 非取消错误的页面提示。
    @State private var showsFailure = false

    /// 仅真机验收启动时自动运行，普通页面入口由用户点击开始。
    init(runOnOpen: Bool = false) {
        _runID = State(initialValue: runOnOpen ? UUID() : nil)
    }

    var body: some View {
        Form {
            Section {
                Label("离线脚本模型", systemImage: "doc.text.magnifyingglass")
                    .font(.subheadline.weight(.medium))
                Text("两组读取同一份内置长文档，核对合计和原文引用。两组都开启自动压缩，第二组额外允许模型申请整理。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    report = nil
                    showsFailure = false
                    runID = UUID()
                } label: {
                    if runID != nil {
                        ProgressView("正在运行对照")
                    } else {
                        Label("运行对照", systemImage: "play.fill")
                    }
                }
                .frame(minHeight: 44)
                .disabled(runID != nil)
                .accessibilityIdentifier("runResourceCompactionComparison")
            }
            .listRowBackground(LabStyle.surface)

            if let report {
                verificationSection(report)
                measurementSection("仅自动压缩", report.automatic, id: "automaticResourceCompaction")
                measurementSection("开启主动整理", report.proactive, id: "proactiveResourceCompaction")
            }
            if showsFailure {
                Section {
                    Label("对照没有完成，请再次运行。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("resourceCompactionComparisonError")
                }
                .listRowBackground(LabStyle.surface)
            }
        }
        .navigationTitle("上下文整理对照")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(LabStyle.canvas)
        .task(id: runID) {
            if let runID { await execute(runID) }
        }
    }

    /// 先呈现两组答案与引用的校验结果，再展示 Token 差值。
    private func verificationSection(_ report: ResourceCompactionComparison.Report) -> some View {
        Section("验收") {
            Label(report.passed ? "两组答案与引用均通过" : "对照验收未通过",
                  systemImage: report.passed ? "checkmark.circle" : "exclamationmark.circle")
                .foregroundStyle(report.passed ? Color.primary : Color.red)
                .accessibilityIdentifier("resourceCompactionComparisonOutcome")
            LabeledContent("预期合计", value: report.expectedTotal.formatted())
            LabeledContent("资源版本", value: report.sourceVersion)
            LabeledContent("原文字节", value: report.sourceUTF8Bytes.formatted())
            if report.passed {
                let difference = report.automatic.estimatedInputTokens - report.proactive.estimatedInputTokens
                LabeledContent("主动整理节省 Token（估算）", value: difference.formatted())
                    .accessibilityIdentifier("resourceCompactionComparisonSavings")
            }
        }
        .listRowBackground(LabStyle.surface)
    }

    /// 展示一次完整任务的数据，累计值包含整理和回读的开销。
    private func measurementSection(_ title: String, _ measurement: ResourceCompactionComparison.Measurement,
                                    id: String) -> some View {
        Section {
            LabeledContent("实际合计", value: measurement.actualTotal.formatted())
            LabeledContent("引用校验", value: measurement.citationVerified ? "通过" : "失败")
            Text(measurement.citation)
                .font(.system(.subheadline, design: .monospaced))
                .textSelection(.enabled)
                .accessibilityIdentifier(id + "Citation")
            LabeledContent("引用起始字节", value: measurement.citationOffset.formatted())
            LabeledContent("累计输入 Token（估算）", value: measurement.estimatedInputTokens.formatted())
            LabeledContent("推理 / 工具调用", value: "\(measurement.inferenceCalls) / \(measurement.toolCalls)")
            LabeledContent("原文读取次数", value: measurement.readCalls.formatted())
            LabeledContent("自动压缩次数", value: measurement.automaticCompactions.formatted())
            LabeledContent("主动精简结果数", value: measurement.compactedResults.formatted())
            LabeledContent("本机耗时", value: "\(measurement.elapsedMilliseconds.formatted(.number.precision(.fractionLength(1)))) ms")
        } header: {
            Text(title)
        }
        .monospacedDigit()
        .listRowBackground(LabStyle.surface)
    }

    /// 运行共享执行器，仅让属于当前请求的结果更新页面。
    private func execute(_ identity: UUID) async {
        do {
            let result = try await ResourceCompactionComparison.run()
            try Task.checkCancellation()
            if runID == identity { report = result }
        } catch is CancellationError {
            // 用户退出页面后由 SwiftUI 取消实验。
        } catch {
            if runID == identity, !Task.isCancelled { showsFailure = true }
        }
        if runID == identity { runID = nil }
    }
}

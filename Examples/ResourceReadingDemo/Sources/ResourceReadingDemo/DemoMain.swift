import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private struct Options {
    var scenario = Scenario.compressed
    var values = ResourceCompactionComparison.defaultValues
    var selfTest = false
    /// 是否运行同一长资源任务的两组上下文策略。
    var compareCompaction = false
    var json = false
    var help = false
    var reportPath: String?

    init(_ arguments: [String]) throws {
        var index = 0
        var seen = Set<String>()
        while index < arguments.count {
            let flag = arguments[index]
            guard seen.insert(flag).inserted else { throw DemoFailure.invalidArguments }
            index += 1
            switch flag {
            case "--self-test": selfTest = true
            case "--compare-compaction": compareCompaction = true
            case "--json": json = true
            case "--help", "-h": help = true
            case "--scenario", "--values", "--report":
                guard index < arguments.count else { throw DemoFailure.invalidArguments }
                let value = arguments[index]
                index += 1
                switch flag {
                case "--scenario":
                    guard let parsed = Scenario(rawValue: value) else { throw DemoFailure.invalidArguments }
                    scenario = parsed
                case "--values":
                    let pieces = value.split(separator: ",", omittingEmptySubsequences: false)
                    guard (1...32).contains(pieces.count) else { throw DemoFailure.invalidArguments }
                    values = try pieces.map {
                        guard let number = Int($0.trimmingCharacters(in: .whitespaces)), (-100_000...100_000).contains(number) else {
                            throw DemoFailure.invalidArguments
                        }
                        return number
                    }
                default:
                    guard !value.isEmpty else { throw DemoFailure.invalidArguments }
                    reportPath = value
                }
            default: throw DemoFailure.invalidArguments
            }
        }
        guard !(selfTest && seen.contains("--scenario")) else { throw DemoFailure.invalidArguments }
        guard !(compareCompaction && (selfTest || seen.contains("--scenario"))) else { throw DemoFailure.invalidArguments }
    }
}

@main
struct ResourceReadingDemo {
    static func main() async {
        do {
            let options = try Options(Array(CommandLine.arguments.dropFirst()))
            if options.help { print(usage); return }
            if options.compareCompaction {
                let comparison = try await ResourceCompactionComparison.run(values: options.values)
                try output(comparison, options: options) { show(comparison) }
                exit(comparison.passed ? 0 : 1)
            }
            var results: [ScenarioReport] = []
            for scenario in options.selfTest ? Scenario.allCases : [options.scenario] {
                results.append(try await runScenario(scenario, values: options.values))
            }
            let report = RunReport(scenarios: results)
            try output(report, options: options) {
                print("BoneAgentKit 资源回读 Demo · 离线脚本模型 · 无联网/无费用")
                for result in results { show(result) }
                print("\n行为验收：\(results.filter(\.passed).count)/\(results.count) 通过（拒绝/阻止不计为任务交付成功）")
                print("此 Demo 验证执行与校验链，不证明真实模型的自主规划能力。")
            }
            guard report.allChecksPassed else { exit(1) }
            // 批量模式按预期行为验收；单场景模式同时用退出码表达任务结局。
            if !options.selfTest {
                switch results[0].taskOutcome {
                case "rejected": exit(2)
                case "blocked": exit(3)
                default: break
                }
            }
        } catch DemoFailure.invalidArguments {
            writeError("参数无效。\n" + usage)
            exit(64)
        } catch {
            writeError("Demo 未完成：初始化、运行或报告写入失败；已有报告不会覆盖。")
            exit(1)
        }
    }

    /// 两个入口使用同样的 JSON 与报告写入规则。
    private static func output<Report: Encodable>(_ report: Report, options: Options, show: () -> Void) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        if let path = options.reportPath {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .withoutOverwriting)
        }
        if options.json {
            print(String(decoding: data, as: UTF8.self))
        } else {
            show()
            if let path = options.reportPath { print("JSON 报告：\(path)") }
        }
    }

    /// 先打印答案及原文校验，再打印两组实际计数。
    private static func show(_ report: ResourceCompactionComparison.Report) {
        print("上下文整理对照 · 离线脚本模型")
        print("资源版本 \(report.sourceVersion)，原文 \(report.sourceUTF8Bytes) B，预期合计 \(report.expectedTotal)")
        for (title, result) in [("仅自动压缩", report.automatic), ("开启主动整理", report.proactive)] {
            let verification = result.answerVerified && result.citationVerified ? "通过" : "失败"
            let elapsed = result.elapsedMilliseconds.formatted(.number.precision(.fractionLength(1)))
            print("\n\(title) · 答案与引用\(verification)")
            print("  合计 \(result.actualTotal)，引用 \(result.citation)，起始字节 \(result.citationOffset)")
            print("  累计输入估算 \(result.estimatedInputTokens) Token，推理 \(result.inferenceCalls) 次，工具 \(result.toolCalls) 次，读取 \(result.readCalls) 次")
            print("  自动压缩 \(result.automaticCompactions) 次，主动精简 \(result.compactedResults) 条，本机耗时 \(elapsed) ms")
        }
        print("\n对照验收 \(report.passed ? "PASS" : "FAIL")")
    }

    private static func show(_ result: ScenarioReport) {
        print("\n[\(result.scenario.rawValue)]")
        for (index, step) in result.trace.enumerated() { print("  \(index + 1). \(step)") }
        print("  原文 \(result.sourceUTF8Bytes) B → 预览 \(result.reads.previewBytes) B；实际回读 \(result.reads.returnedBytes) B")
        print("  业务推理 \(result.businessInferenceCalls) 次，摘要 \(result.summaryInferenceCalls) 次，回读成功 \(result.reads.successfulReads)/\(result.reads.readAttempts)")
        print("  预期合计 \(result.expectedTotal)，实际 \(result.actualTotal.map(String.init) ?? "无")；任务状态 \(result.taskOutcome)")
        print("  行为验收：\(result.passed ? "PASS" : "FAIL")")
        for check in result.checks where !check.passed { print("    未通过：\(check.name)") }
    }
    private static func writeError(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
    private static let usage = """
    用法：ResourceReadingDemo [--scenario 名称 | --self-test | --compare-compaction] [--values 整数列表] [--json] [--report 新文件路径]
      场景：preview、compressed（默认）、expired、denied、wrong-answer、lost-reference
      --values 示例：17,23,60；1～32 个整数，每个在 -100000～100000 之间
      --self-test 运行全部六个场景；按预期拒绝/停止也属于行为验收通过
      --compare-compaction 对照同一资源任务的自动压缩和主动整理
      --json 输出可自动核对的 JSON；不混入人类可读步骤
      --report 将相同报告写入新文件，已有文件不会覆盖
      退出码：0 交付成功或批量行为验收通过；1 检查/运行失败；2 单场景答案被拒绝；3 单场景被阻止；64 参数错误
    """
}

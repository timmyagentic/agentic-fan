import SwiftUI
import Charts

private func policyName(_ mode: String) -> String {
    ["automatic": "系统自动", "curve": "自定义曲线", "rules": "温度规则"][mode] ?? mode
}

private struct Connection: Decodable {
    struct Skill: Decodable { let state: String }
    let connected: Bool
    let cliLinked: Bool
    let skills: [Skill]
}

private struct Analysis: Decodable {
    struct Point: Decodable {
        let seconds: Double
        let celsius: Double?
        let rpm: [String: Double]
    }
    struct Rise: Decodable {
        let fromSeconds, toSeconds, deltaRpm: Double
    }
    struct Rotation: Decodable, Identifiable {
        let id: Int
        let peakRpm: Double?
        let fastestRise: Rise?
    }
    let samples: [Point]
    let fans: [Rotation]
    let finishedAt, sensorGroup: String
    let validCount: Int
    let peakCelsius: Double?
}

private struct Preview: Decodable {
    struct Point: Decodable {
        let seconds, observedRpm, projectedRpm: Double
    }
    let config: RulesConfiguration
    let revision, currentMode: String
    let currentFan: Int
    let currentCurve: TemperatureCurve?
    let previousTargetRpm: Int?
    let targetRpm: Int
    let observedRpm: Double?
    let celsius, minRpm, maxRpm: Double
    let replay: [Point]
}

struct PolicyHistory: Decodable {
    struct Entry: Decodable, Identifiable {
        let id, time, before, after: String
        let fan: Int
        let activeConfirmation, hookConfirmation: Bool
        let thresholds: [TemperatureRule]
        let hookProgram: String?
        let curve, newCurve: TemperatureCurve?
        let newFan: Int?
    }
    let revision: String
    let canUndo: Bool
    let entries: [Entry]
}

// One request per panel. Ignore late replies when the user changes tabs.
private final class Inspector: ObservableObject {
    @Published var pending = false
    @Published var issue: String?
    private var command: Command?

    func cancel() {
        command?.stop()
        command = nil
        pending = false
        issue = nil
    }

    func run(_ args: [String], input: String? = nil, finish: (() -> Void)? = nil, receive: @escaping ([String: Any]) throws -> Void) {
        cancel()
        pending = true
        let task = Command(args, input: input)
        command = task
        var received = false
        do {
            try task.run(event: { [weak self] message in
                guard let self, self.command === task else { return }
                if let error = message["error"] as? [String: Any] {
                    let reasons = ["NO_ANALYSIS": "没有共享的分析记录。让 Agent 在观察时加上 --share，或在这里直接开始。",
                                   "NO_PROPOSAL": "还没有待确认的草稿。让 Agent 用 rules propose 提交一份曲线。",
                                   "CONFIG_CONFLICT": "配置已变化，请让 Agent 根据最新配置重新预览。",
                                   "INSTALL_CONFLICT": "已有自定义文件，已保留原内容。请检查 CLI 或 Skill 路径。"]
                    issue = reasons[error["code"] as? String ?? ""] ?? error["message"] as? String
                } else if let data = message["data"] as? [String: Any] {
                    do { try receive(data); received = true } catch { issue = error.localizedDescription }
                }
            }, end: { [weak self] code in
                guard let self, self.command === task else { return }
                if code != 0 || !received { issue = issue ?? "未收到结果，请重新检查。" }
                pending = false
                command = nil
                finish?()
            })
        } catch { cancel(); issue = error.localizedDescription; finish?() }
    }
}

private struct PreviewPane: View {
    let preview: Preview
    var body: some View {
        if let curve = preview.config.curve {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(policyName(preview.currentMode)) → \(curve.sensorGroup.uppercased()) 曲线 · 风扇 \(preview.config.fan + 1)")
                    .font(.headline)
                HStack {
                    Text("采样 \(temperature(preview.celsius))")
                    Text("实际 \(rpmText(preview.observedRpm)) RPM")
                    if let old = preview.previousTargetRpm { Text("原目标 \(String(old))") }
                    Text("新目标 \(String(preview.targetRpm)) RPM").foregroundStyle(.tint)
                }.monospacedDigit()
                Text("可用范围 \(rpmText(preview.minRpm))–\(rpmText(preview.maxRpm)) RPM · 每秒最多变化 \(ruleNumber(curve.rampRpmPerSecond ?? 200)) RPM")
                    .foregroundStyle(.secondary)
                let points = curve.nodes + (preview.previousTargetRpm != nil ? preview.currentCurve?.nodes ?? [] : [])
                let start = points.map(\.temperatureCelsius).min() ?? 30
                let end = points.map(\.temperatureCelsius).max() ?? 100
                Chart {
                    if let old = preview.currentCurve, old.sensorGroup == curve.sensorGroup, preview.currentFan == preview.config.fan {
                        ForEach(old.nodes) { node in
                            LineMark(x: .value("温度", node.temperatureCelsius), y: .value("RPM", node.targetRpm),
                                     series: .value("方案", "旧")).foregroundStyle(.secondary).lineStyle(StrokeStyle(dash: [4,3]))
                        }
                    }
                    ForEach(curve.nodes) { node in
                        LineMark(x: .value("温度", node.temperatureCelsius), y: .value("RPM", node.targetRpm),
                                 series: .value("方案", "新")).foregroundStyle(Color.accentColor).symbol(.circle)
                    }
                }.chartXScale(domain: (start - 2)...(end + 2))
                    .chartYScale(domain: preview.minRpm...preview.maxRpm).frame(height: 112)
                if preview.previousTargetRpm != nil { Text("虚线为原曲线，实线为草稿。").font(.caption) }
                Text(curve.nodes.map { "\(ruleNumber($0.temperatureCelsius))°C → \($0.targetRpm)" }.joined(separator: "     "))
                    .font(.caption.monospacedDigit()).textSelection(.enabled)
                if !preview.replay.isEmpty {
                    Text("同一段温度记录 · 实际转速与预计请求（RPM）").font(.headline)
                    Chart(preview.replay, id: \.seconds) { point in
                        LineMark(x: .value("秒", point.seconds), y: .value("RPM", point.observedRpm))
                            .foregroundStyle(by: .value("来源", "实际"))
                        LineMark(x: .value("秒", point.seconds), y: .value("RPM", point.projectedRpm))
                            .foregroundStyle(by: .value("来源", "预计请求"))
                    }.chartXScale(domain: 0...max(1, preview.replay.last?.seconds ?? 1)).frame(height: 110)
                }
                Text("预览不会调整风扇。预计请求不能预测实际噪声或降温幅度。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct EditorPreview: View {
    @ObservedObject var model: Monitor
    let document: String
    @StateObject private var inspector = Inspector()
    @State private var preview: Preview?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("预览变化").font(.title2.bold())
            if let preview { PreviewPane(preview: preview) }
            if inspector.pending { ProgressView().controlSize(.small) }
            if let issue = inspector.issue { Text(issue).foregroundStyle(.orange) }
            HStack { Spacer(); Button("返回编辑") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(22).frame(width: 580)
            .onAppear {
                inspector.run(model.ruleArguments("preview", ["--stdin"]), input: document) { data in
                    preview = try model.decoder.decode(Preview.self, from: JSONSerialization.data(withJSONObject: data))
                }
            }.onDisappear { inspector.cancel() }
    }
}

struct AgentCenter: View {
    @ObservedObject var model: Monitor
    @Environment(\.dismiss) private var dismiss
    @StateObject private var inspector = Inspector()
    @State private var tab = 0
    @State private var target = "codex"
    @State private var connection: Connection?
    @State private var analysis: Analysis?
    @State private var seconds = 60
    @State private var group = "cpu"
    @State private var preview: Preview?
    @State private var document = ""
    @State private var history: PolicyHistory?
    @State private var confirmation = false
    @State private var copied = false
    private var locked: Bool { model.agentInstalling || model.rulesSaving || model.busy || model.restoring || model.rulesStopping || model.rulesLoading }
    private var canWrite: Bool { !locked && model.online && !model.receipt.recoveryRequired && !model.hookSaving && !inspector.pending }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Agent 与温控").font(.title2.weight(.semibold))
                Spacer()
                if model.demo { Text("演示数据").foregroundStyle(.orange) }
                Text(model.rulesStatus).foregroundStyle(.secondary)
            }
            Picker("工具", selection: $tab) {
                Text("连接 Agent").tag(0); Text("负载分析").tag(1)
                Text("曲线草稿").tag(2); Text("调整记录").tag(3)
            }.pickerStyle(.segmented).labelsHidden().disabled(locked)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch tab {
                    case 0: integration
                    case 1: loadAnalysis
                    case 2: proposal
                    default: changes
                    }
                    if let issue = inspector.issue { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(3)
            }
            if tab == 2, let preview {
                Text("应用后持续调速，停用原阈值与脚本。首次调速需授权，菜单栏可恢复系统自动。").font(.callout)
                if model.needsServiceApproval { Text("请在系统设置中允许后台服务，再次确认应用。").foregroundStyle(.orange) }
                if preview.revision != model.snapshot?.rules?.loadedRevision {
                    Text("当前策略与草稿不匹配，请刷新。").foregroundStyle(.orange)
                }
            }
            if tab >= 2 {
                if let message = model.rulesEditorError ?? model.error { Text(message).foregroundStyle(.orange).lineLimit(3) }
                else if let notice = model.rulesNotice { Text(notice); PolicyFeedback(model: model) }
            }
            Divider()
            HStack {
                if inspector.pending || model.rulesSaving { ProgressView().controlSize(.small) }
                if tab != 1 { Button("刷新") { refresh() }.disabled(locked || inspector.pending) }
                Spacer()
                if tab == 2, let preview {
                    Button("确认应用这条曲线") {
                        model.rulesDraft = document
                        model.rulesDraftRevision = preview.revision
                        model.saveRules(checked: true)
                    }.buttonStyle(.borderedProminent)
                        .disabled(!canWrite || preview.revision != model.snapshot?.rules?.loadedRevision)
                }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(locked)
            }
        }.padding(22).frame(width: 626, height: 594)
        .interactiveDismissDisabled(locked)
        .onAppear { model.rulesNotice = nil; model.rulesEditorError = nil; refresh() }
        .onChange(of: tab) { refresh() }
        .onChange(of: target) { refresh() }
        .onChange(of: model.rulesSaving) { _, saving in
            if !saving && model.rulesNotice != nil {
                if tab == 2 { preview = nil }
                if tab == 3 { let notice = model.rulesNotice; refresh(); model.rulesNotice = notice }
            }
        }
        .onDisappear { if !model.agentInstalling { inspector.cancel() } }
    }

    private func refresh() {
        guard !model.agentInstalling else { return }
        inspector.cancel()
        confirmation = false
        model.rulesNotice = nil; model.rulesEditorError = nil
        if tab == 0 {
            connection = nil
            if !model.demo {
                inspector.run(["agent","status","--target",target]) { data in
                    connection = try model.decoder.decode(Connection.self, from: JSONSerialization.data(withJSONObject: data))
                }
            }
        } else if tab == 2 {
            preview = nil
            inspector.run(model.ruleArguments("proposal")) { data in
                let decoded = try model.decoder.decode(Preview.self, from: JSONSerialization.data(withJSONObject: data))
                document = try ruleDocument(data["config"] ?? [:])
                preview = decoded
            }
        } else if tab == 3 {
            history = nil
            inspector.run(model.ruleArguments("history")) { data in
                history = try model.decoder.decode(PolicyHistory.self, from: JSONSerialization.data(withJSONObject: data))
            }
        }
    }

    private var integration: some View {
        Group {
            Text("让 Agent 看懂一次编译").font(.headline)
            Text("选择你正在用的客户端。连接只安装命令行入口和 Skill，不启动 Agent，也不申请控扇权限。")
            Picker("客户端", selection: $target) {
                Text("Codex").tag("codex"); Text("Claude Code").tag("claude"); Text("两者").tag("both")
            }.frame(width: 280).disabled(locked)
            VStack(alignment: .leading, spacing: 7) {
                Text("将写入当前用户目录").font(.subheadline.weight(.medium))
                Text("~/.local/bin/agenticfan")
                if target != "claude" { Text("~/.agents/skills/agenticfan") }
                if target != "codex" { Text("~/.claude/skills/agenticfan") }
                Text("在 .zprofile 和 .bash_profile 添加 PATH，保留原配置。").font(.caption)
            }.monospaced().padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.background, in: RoundedRectangle(cornerRadius: 9))
            if model.demo { Text("演示模式不会写入客户端文件。").foregroundStyle(.secondary) }
            else if connection?.connected == true {
                Label("文件已就绪，当前会话可直接用 ~/.local/bin/agenticfan。请在新会话核对技能。", systemImage: "checkmark.circle")
            } else if connection?.skills.contains(where: { $0.state == "conflict" }) == true {
                Text("发现自定义 Skill，保留原文件。请先核对目录。").foregroundStyle(.orange)
            } else if let connection {
                Text(connection.cliLinked ? "命令行已连接，需安装或更新所选客户端的 Skill。" : "尚未连接当前 App 的命令行入口。").foregroundStyle(.secondary)
            }
            HStack {
                Button(model.agentInstalling ? "正在连接…" : "安装 CLI 和 Skill") { connect() }
                    .buttonStyle(.borderedProminent).disabled(model.demo || locked || inspector.pending || connection?.connected == true)
                Button(copied ? "已复制" : "复制第一句话") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString("请用 ~/.local/bin/agenticfan agent analyze --seconds 60 --share 观察接下来的编译，把这次温度和风扇记录留在本机供 App 查看。指出最大升速发生在什么时候，看看它与温度的关系。不改配置、不授权、不调速。", forType: .string)
                }
            }
            Text("复制后发给客户端，开始编译即可。只读观察 60 秒，并在本机保留最近一次分析，供“负载分析”查看。").foregroundStyle(.secondary)
        }
    }

    private func connect() {
        guard !model.demo, !locked else { return }
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        guard !path.hasPrefix("/Volumes/"), !path.contains("/AppTranslocation/") else {
            inspector.issue = "请先将 AgenticFan 拖入“应用程序”，从那里打开再连接。"; return
        }
        model.agentInstalling = true
        inspector.run(["agent","install","--target",target], finish: {
            model.agentInstalling = false
            if inspector.issue == nil { refresh() }
        }) { _ in }
    }

    private func readAnalysis(_ args: [String]) {
        analysis = nil
        inspector.run(args) { data in
            analysis = try model.decoder.decode(Analysis.self, from: JSONSerialization.data(withJSONObject: data))
        }
    }

    private var loadAnalysis: some View {
        Group {
            Text("照常运行你的任务，观察温度和转速是否一起变化。").font(.headline)
            HStack {
                Picker("测点", selection: $group) {
                    Text("CPU").tag("cpu"); Text("GPU").tag("gpu")
                }.frame(width: 143).disabled(inspector.pending)
                Picker("时长", selection: $seconds) {
                    Text("10 秒").tag(10); Text("60 秒").tag(60); Text("3 分钟").tag(180)
                }.frame(width: 160).disabled(inspector.pending)
                Spacer()
                Button("读取 Agent 记录") {
                    readAnalysis(model.analysisArguments("report"))
                }.disabled(inspector.pending)
                Button(inspector.pending ? "取消观察" : "开始只读观察") {
                    if inspector.pending { inspector.cancel(); return }
                    readAnalysis(model.analysisArguments("analyze") + ["--seconds",String(seconds),"--sensor-group",group])
                }.buttonStyle(.borderedProminent)
            }
            if inspector.pending { Text("正在采样，约 \(seconds) 秒后显示结果。关闭面板将停止本次观察。") }
            if let analysis {
                Text(analysis.sensorGroup.uppercased() + " · " + analysis.finishedAt.prefix(19).replacingOccurrences(of: "T", with: " ") + " UTC").foregroundStyle(.secondary)
                Text("最高温度 \(temperature(analysis.peakCelsius)) · 有效采样 \(analysis.validCount)/\(analysis.samples.count)")
                Chart(analysis.samples, id: \.seconds) { point in
                    if let value = point.celsius {
                        PointMark(x: .value("秒", point.seconds), y: .value("°C", value)).foregroundStyle(.orange)
                    }
                }.chartXScale(domain: 0...max(1, analysis.samples.last?.seconds ?? 1)).frame(height: 73)
                ForEach(analysis.fans) { fan in
                    HStack {
                        Text("风扇 \(fan.id + 1) · 最高 \(rpmText(fan.peakRpm)) RPM")
                        Spacer()
                        if let rise = fan.fastestRise {
                            Text("最快上升 \(rpmText(rise.deltaRpm)) RPM · 第 \(ruleNumber(rise.fromSeconds))–\(ruleNumber(rise.toSeconds)) 秒")
                        } else { Text("未观察到连续采样升速") }
                    }.font(.callout)
                    Chart(analysis.samples, id: \.seconds) { point in
                        if let value = point.rpm[String(fan.id)] {
                            PointMark(x: .value("秒", point.seconds), y: .value("RPM", value))
                        }
                    }.chartXScale(domain: 0...max(1, analysis.samples.last?.seconds ?? 1)).frame(height: 68)
                }
                if analysis.fans.isEmpty { Text("未检测到风扇。") }
            }
            Text("只观察温度与 RPM，不读取进程、不录音、不更改当前策略。").font(.caption).foregroundStyle(.secondary)
        }.onChange(of: group) { analysis = nil }.onChange(of: seconds) { analysis = nil }
    }

    private var proposal: some View {
        Group {
            if let preview {
                PreviewPane(preview: preview)
            } else if model.rulesNotice != nil {
                Label("已提交曲线，请核对当前状态与转速反馈。", systemImage: "waveform.path.ecg")
                Text("要撤销这次调整，请打开“调整记录”。").foregroundStyle(.secondary)
            } else if model.rulesNotice == nil {
                Text("让 Agent 根据负载记录生成曲线，在这里核对变化后再决定是否应用。")
                Button("复制生成草稿的提示词") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("请用 AgenticFan 核对当前设备、策略和最近一次负载记录。用 rules preview 预览更早平缓提速的方案，通过 rules propose --recording latest 提交草稿，保留阈值与脚本。不要应用或调速。", forType: .string)
                }
            }
        }
    }

    private var changes: some View {
        Group {
            Text("最近十次策略调整").font(.headline)
            Text("仅能撤销最新一次。外部编辑后会停止撤销，避免覆盖新配置。脚本内容不在记录内。").foregroundStyle(.secondary)
            if let history, let first = history.entries.first {
                if confirmation {
                    if let program = first.hookProgram {
                        Text(program).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    Text(first.hookConfirmation ? "将重新启用原阈值规则，可能执行现在的脚本。请先核对脚本。" :
                         first.activeConfirmation ? "会重新启用上一次的风扇控制，请核对下面的参数。" : "将恢复调整前的配置并停止本策略。")
                    HStack {
                        Button("取消") { confirmation = false }
                        Button(first.hookConfirmation ? "确认恢复规则并允许脚本" : "确认恢复到\(policyName(first.before))") {
                            confirmation = false
                            model.undo(history, entry: first)
                        }.buttonStyle(.borderedProminent).disabled(!canWrite)
                    }
                } else {
                    Button("撤销上一次调整…") { confirmation = true }
                        .disabled(!canWrite || !history.canUndo)
                }
                if !history.canUndo { Text("配置已更改，无法直接撤销。").foregroundStyle(.orange) }
                ForEach(history.entries) { row in
                    Divider()
                    HStack {
                        Text("\(policyName(row.before)) → \(policyName(row.after))").fontWeight(.medium)
                        Spacer()
                        Text(row.time.prefix(19).replacingOccurrences(of: "T", with: " ") + " UTC").foregroundStyle(.secondary)
                    }
                    if let curve = row.curve {
                        Text("调整前 · 风扇 \(row.fan + 1) · \(curve.summary) · 每秒 \(ruleNumber(curve.rampRpmPerSecond ?? 200)) RPM")
                        Text(curve.nodes.map { "\(ruleNumber($0.temperatureCelsius))°C → \($0.targetRpm)" }.joined(separator: "    ")).font(.caption)
                    }
                    if row.before == "rules" {
                        Text("调整前 · 风扇 \(row.fan + 1) · " + row.thresholds.map(\.summary).joined(separator: "，"))
                        if let program = row.hookProgram {
                            Text("恢复将启用 " + program).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                        }
                    }
                    if let curve = row.newCurve, let fan = row.newFan {
                        Text("调整后 · 风扇 \(fan + 1) · \(curve.summary) · 每秒 \(ruleNumber(curve.rampRpmPerSecond ?? 200)) RPM")
                        Text(curve.nodes.map { "\(ruleNumber($0.temperatureCelsius))°C → \($0.targetRpm)" }.joined(separator: "    ")).font(.caption)
                    }
                }
            } else if !inspector.pending { Text("暂无调整记录。") }
        }
    }
}

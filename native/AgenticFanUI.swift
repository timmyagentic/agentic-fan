import AppKit
import SwiftUI
import Combine
import Darwin

final class Monitor: ObservableObject {
    static let shared = Monitor()
    @Published var snapshot: Snapshot?
    @Published var error: String?
    @Published var status = "正在连接…"
    @Published var helperReady = false
    @Published var helperStatus = "正在检查后台服务…"
    @Published var busy = false
    @Published var restoring = false
    @Published var receipt = ControlReceipt()
    @Published var activeFanID: Int?
    @Published var selectedFan: Fan?
    @Published var showSettings = false
    @Published var showAgent = false
    @Published var agentInstalling = false
    @Published var mainWindowRequest: UInt = 0
    @Published var showDetails = false
    @Published var showRules = false
    @Published var showCurve = false
    @Published var showHooks = false
    @Published var hookSaving = false
    @Published var rulesDraft = ""
    @Published var rulesPath = ""
    @Published var rulesEditorError: String?
    @Published var rulesNotice: String?
    @Published private var automaticRevision: String?
    @Published var rulesDraftRevision: String?
    @Published var rulesLoading = false
    @Published var rulesSaving = false
    @Published var rulesStopping = false
    @Published var rulesRecoveryRequired = false
    @Published var search = ""
    let demo = CommandLine.arguments.contains("--demo")
    let smoke = CommandLine.arguments.contains("--smoke")
    let decoder: JSONDecoder = { let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; return d }()
    private var watch: Command?
    private var control: Command?
    private var utility: Command?
    private var rulesCommand: Command?
    private var runnerFinished: Bool?
    private var runnerError: String?
    private var runnerStartedAt = Date()
    private var runnerRestarts = 0
    private var lastRulesError: String?
    private var stopRulesCompletion: ((Bool) -> Void)?
    private var smokeStarted = false
    private var quitting = false
    private var checkedService = false
    private var serviceCommand: Command?
    @Published var needsServiceApproval = false
    private lazy var rulesConfigPath: String? = {
        if let configured = ProcessInfo.processInfo.environment["AGENTICFAN_RULES_PATH"], !configured.isEmpty { return configured }
        return demo ? FileManager.default.temporaryDirectory.appendingPathComponent("agenticfan-demo-\(UUID().uuidString)/rules.json").path : nil
    }()
    var online: Bool { snapshot != nil }
    var components: [Component] { snapshot?.temperatureOverview ?? [] }
    var fans: [Fan] { snapshot?.fans ?? [] }
    var prefix: [String] { demo ? ["--demo"] : [] }
    var rulesEnabled: Bool { snapshot?.rules?.enabled == true }
    var rulesStatus: String {
        if restoring { return "正在恢复…" }
        if activeFanID != nil { return receipt.recoveryRequired && !busy ? "尚未确认恢复" : "限时调速" }
        guard let rules = snapshot?.rules else { return "正在读取状态…" }
        guard rules.status == "disabled" else { return rules.statusText }
        guard rules.isAutomatic(fans: fans) else {
            return automaticRevision != nil && automaticRevision == rules.loadedRevision ? "尚未确认恢复" : "温控策略已关闭"
        }
        return automaticRevision != nil && automaticRevision == rules.loadedRevision ? "已恢复系统自动" : "系统自动"
    }
    var curveUnavailable: String? {
        guard online else { return "正在读取风扇和温度…" }
        guard !fans.isEmpty else { return "未检测到风扇，可继续查看温度。" }
        guard fans.contains(where: { $0.canControl }) else { return "未检测到可用的调速接口或转速范围。" }
        guard components.contains(where: { $0.isCurveSource }) else { return "暂时没有可用的温度读数。" }
        return nil
    }
    var canOpenCurve: Bool {
        online && !busy && !restoring && !rulesLoading && !rulesSaving && !rulesStopping &&
            !receipt.recoveryRequired && (rulesEnabled || curveUnavailable == nil)
    }
    var rulesSummary: String {
        if snapshot?.rules?.config?.mode == "curve", let curve = snapshot?.rules?.config?.curve { return curve.summary }
        let enabled = snapshot?.rules?.config?.rules.filter(\.enabled) ?? []
        guard let first = enabled.first else { return "可在 JSON 中添加温度条件与转速" }
        return first.summary + (enabled.count > 1 ? "，另有 \(enabled.count - 1) 条" : "")
    }
    var draftEnabled: Bool { ruleDocumentEnabled(rulesDraft) == true }
    var rulesChangedExternally: Bool {
        guard let draft = rulesDraftRevision, let live = snapshot?.rules?.loadedRevision else { return false }
        return draft != live
    }
    var hasRunner: Bool { watch != nil }
    func ruleArguments(_ action: String, _ rest: [String] = []) -> [String] {
        prefix + ["rules", action] + (rulesConfigPath.map { ["--config", $0] } ?? []) + rest
    }
    func analysisArguments(_ action: String) -> [String] {
        prefix + ["agent", action] + (rulesConfigPath.map { ["--config", $0] } ?? [])
    }
    func hookArguments(_ action: String, _ rest: [String] = []) -> [String] {
        prefix + ["hook", action] + (rulesConfigPath.map { ["--config", $0] } ?? []) + rest
    }
    var machine: String {
        if demo { return "演示设备 · 模拟数据" }
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(size, 1))
        if sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 { return "Mac · " + String(cString: bytes) }
        return "当前 Mac"
    }
    func start() {
        guard watch == nil, !quitting else { return }
        if !demo && !checkedService {
            checkedService = true
            checkService("reconcile") { [weak self] in self?.start() }
            return
        }
        error = nil
        runnerFinished = nil; runnerError = nil
        runnerStartedAt = Date()
        let task = Command(ruleArguments("run", ["--parent-watch"]), keepInputOpen: true)
        watch = task
        do {
            try task.run(event: { [weak self] message in
                guard let self, self.watch === task else { return }
                if let failure = message["error"] as? [String: Any] {
                    runnerError = failure["message"] as? String ?? "规则运行失败。"
                    error = runnerError
                    if (failure["code"] as? String ?? "").hasPrefix("RESTORE_") { rulesRecoveryRequired = true }
                }
                if message["event"] as? String == "rules_finished" {
                    let data = message["data"] as? [String: Any] ?? [:]
                    runnerFinished = data["automatic_mode_verified"] as? Bool == true
                    if runnerFinished == true { rulesRecoveryRequired = false }
                    return
                }
                guard message["event"] as? String == "sample" else { return }
                guard message["ok"] as? Bool == true, let data = message["data"],
                      let bytes = try? JSONSerialization.data(withJSONObject: data),
                      let sample = try? decoder.decode(Snapshot.self, from: bytes) else {
                    snapshot = nil
                    error = (message["error"] as? [String: Any])?["message"] as? String ?? "监测数据无法读取。"
                    status = "连接中断"
                    return
                }
                snapshot = sample
                if let rules = sample.rules {
                    rulesPath = rules.configPath
                    if rules.automaticModeVerified == true { rulesRecoveryRequired = false }
                    else if rules.mayOwnControl { rulesRecoveryRequired = true }
                    if let detail = rules.error { error = detail; lastRulesError = detail }
                    else if error == lastRulesError { error = nil; lastRulesError = nil }
                }
                status = demo ? "演示模式" : "已连接"
                if smoke && !smokeStarted, let fan = sample.fans.first {
                    smokeStarted = true
                    set(fan, rpm: 3000, duration: 1)
                }
            }, end: { [weak self] code in
                guard let self, self.watch === task else { return }
                watch = nil; snapshot = nil; status = "连接中断"
                let restored = code == 0 && runnerFinished == true
                if let completion = stopRulesCompletion {
                    stopRulesCompletion = nil; rulesStopping = false
                    if !restored { rulesRecoveryRequired = true; error = runnerError ?? "规则运行器未确认恢复自动模式，应用保持运行。" }
                    completion(restored)
                    return
                }
                if Date().timeIntervalSince(runnerStartedAt) >= 30 { runnerRestarts = 0 }
                switch runnerEndDecision(quitting: quitting, userStopped: false, exitCode: code,
                                         automaticModeVerified: runnerFinished == true, restarts: runnerRestarts) {
                case .stopped:
                    break
                case .needsRecovery:
                    rulesRecoveryRequired = true
                    error = runnerError ?? "监测已停止（\(code)）。请重试连接。"
                case .restart:
                    let attempt = runnerRestarts
                    runnerRestarts += 1
                    let delay = min(8.0, pow(2.0, Double(attempt)))
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.watch == nil, !self.quitting, self.stopRulesCompletion == nil else { return }
                        self.start()
                    }
                }
            })
        } catch { watch = nil; self.error = error.localizedDescription; status = "连接失败" }
        if demo { refreshHelper() }
        if smoke {
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                if let self, !quitting { finishSmoke(false) }
            }
        }
    }
    private func checkService(_ action: String, completion: (() -> Void)? = nil) {
        guard serviceCommand == nil else { return }
        let task = Command(["helper", action])
        serviceCommand = task
        do {
            try task.run(event: { [weak self] message in
                guard let self else { return }
                let data = message["data"] as? [String: Any] ?? [:]
                helperReady = data["ready"] as? Bool == true
                needsServiceApproval = data["state"] as? String == "requires_approval"
                if let failure = message["error"] as? [String: Any] {
                    helperStatus = failure["message"] as? String ?? "控扇服务暂不可用"
                } else if helperReady {
                    helperStatus = "控扇服务已就绪"
                } else if data["state"] as? String == "development_build" {
                    helperStatus = "开发构建可监测温度；真实控扇需使用已公证的 App"
                } else if data["state"] as? String == "multiple_installations" {
                    helperStatus = "发现两个 AgenticFan，请保留一个应用程序目录中的安装"
                } else if needsServiceApproval {
                    helperStatus = "请在系统设置中允许 AgenticFan 后台运行"
                } else {
                    helperStatus = "温度监测可用；调速需要授权"
                }
            }, end: { [weak self] _ in
                self?.serviceCommand = nil
                completion?()
            })
        } catch { serviceCommand = nil; helperReady = false; helperStatus = error.localizedDescription; completion?() }
    }
    func refreshHelper() {
        if demo { helperReady = true; helperStatus = "演示模式，不访问系统服务"; return }
        checkService("reconcile") { [weak self] in self?.resumeAfterServiceAuthorization() }
    }
    private func resumeAfterServiceAuthorization() {
        // A newly approved service can unblock a saved configuration. Never
        // clear a hardware, external-auto or failed-restoration pause this way.
        if helperReady, let rules = snapshot?.rules, rules.automaticModeVerified == true,
           rules.status == "paused", ["HELPER_NOT_INSTALLED", "SERVICE_NOT_READY", "HELPER_ACCESS_DENIED"].contains(rules.pauseCode ?? "") { retry() }
    }
    func installHelper(then: (() -> Void)? = nil) {
        guard !busy, !demo, serviceCommand == nil else { return }
        busy = true; error = nil; helperStatus = "正在检查控扇授权…"
        checkService("install") { [weak self] in
            guard let self else { return }
            busy = false
            if helperReady {
                if let then { then() } else { resumeAfterServiceAuthorization() }
            } else if needsServiceApproval { LoginItemSettings.shared.openSystemSettings() }
            else { error = helperStatus }
        }
    }
    func reloadRules() {
        guard !rulesLoading, !rulesSaving else { return }
        rulesLoading = true; rulesEditorError = nil; rulesNotice = nil
        let task = Command(ruleArguments("show"))
        rulesCommand = task
        var loaded = false
        do {
            try task.run(event: { [weak self] message in
                guard let self else { return }
                if let failure = message["error"] as? [String: Any] {
                    rulesEditorError = failure["message"] as? String
                    return
                }
                guard message["ok"] as? Bool == true,
                      let data = message["data"] as? [String: Any], let config = data["config"],
                      let document = try? ruleDocument(config) else { return }
                loaded = true
                rulesDraft = document
                rulesDraftRevision = data["revision"] as? String
                rulesPath = data["path"] as? String ?? rulesPath
            }, end: { [weak self] code in
                guard let self else { return }
                rulesLoading = false; rulesCommand = nil
                if code != 0 || !loaded { rulesEditorError = rulesEditorError ?? "无法读取规则文件。" }
            })
        } catch { rulesLoading = false; rulesEditorError = error.localizedDescription }
    }
    func setDraftEnabled(_ enabled: Bool) {
        do { rulesDraft = try ruleDocument(rulesDraft, enabled: enabled); rulesEditorError = nil; rulesNotice = nil }
        catch { rulesEditorError = error.localizedDescription }
    }
    func saveRules(checked: Bool = false) {
        guard !busy, !restoring, !rulesSaving, !rulesLoading, !rulesStopping, !rulesChangedExternally, online else { return }
        guard !receipt.recoveryRequired, control == nil else {
            rulesEditorError = "请先结束定时调速并确认恢复系统自动。"; return
        }
        guard let enabled = ruleDocumentEnabled(rulesDraft) else {
            rulesEditorError = "规则必须是有效的 JSON 对象，enabled 必须为 true 或 false。"; return
        }
        error = nil; rulesEditorError = nil; rulesNotice = nil
        let document = rulesDraft
        let revision = rulesDraftRevision
        let apply = { [weak self] in
            self?.applyRules(document, revision: revision, checked: checked)
        }
        if enabled && !helperReady && !demo {
            installHelper { apply() }
        } else { apply() }
    }
    // Never write a stale editor draft or force another controller's fans to auto.
    func stopPolicy() {
        guard !busy, !restoring, !rulesSaving, !rulesLoading, !rulesStopping, !hookSaving, !receipt.recoveryRequired,
              let args = snapshot?.rules?.disableArguments else { return }
        error = nil; rulesNotice = nil
        submitRules(Command(ruleArguments("disable", args)), automatic: true, quickStop: true)
    }
    func undo(_ history: PolicyHistory, entry: PolicyHistory.Entry) {
        guard !busy, !restoring, !rulesSaving, !rulesLoading, !rulesStopping, !hookSaving,
              !receipt.recoveryRequired, history.canUndo, history.entries.first?.id == entry.id else { return }
        rulesNotice = nil; rulesEditorError = nil; error = nil
        var args = ["--entry", entry.id, "--if-revision", history.revision, "--wait", "8"]
        if entry.activeConfirmation { args.append("--confirm-active") }
        if entry.hookConfirmation { args.append("--confirm-hook") }
        submitRules(Command(ruleArguments("undo", args)), automatic: !entry.activeConfirmation)
    }
    private func applyRules(_ document: String, revision: String?, checked: Bool) {
        var args = ["--stdin", "--wait", "8"]
        if let revision { args += ["--if-revision", revision] }
        if checked { args.append("--checked") }
        let task = Command(ruleArguments("apply", args), input: document)
        submitRules(task, automatic: ruleDocumentEnabled(document) == false)
    }
    private func submitRules(_ task: Command, automatic: Bool, quickStop: Bool = false) {
        rulesSaving = true
        rulesCommand = task
        automaticRevision = nil
        var saved = false
        do {
            try task.run(event: { [weak self] message in
                guard let self else { return }
                if let failure = message["error"] as? [String: Any] {
                    let messages = ["CONFIG_CONFLICT": "配置已更改，请核对当前状态后重试。",
                                    "RUNNER_NOT_READY": "监测尚未载入当前配置，请检查连接后重试。",
                                    "SERVICE_NOT_READY": "控扇服务尚未就绪，请在设置中检查授权。",
                                    "CONTROL_BUSY": "当前有其他控制操作，请先检查风扇状态。"]
                    let reason = messages[failure["code"] as? String ?? ""] ?? failure["message"] as? String ?? "规则未能保存。"
                    if quickStop { error = reason } else { rulesEditorError = reason }
                    return
                }
                guard message["ok"] as? Bool == true, let data = message["data"] as? [String: Any],
                      data["saved"] as? Bool == true else { return }
                saved = true
                if automatic { automaticRevision = data["revision"] as? String }
                if quickStop {
                    if data["loaded"] as? Bool != true { error = "已保存，尚未确认恢复。请检查风扇模式。" }
                    return
                }
                rulesPath = data["path"] as? String ?? rulesPath
                rulesDraftRevision = data["revision"] as? String
                if let config = data["config"], let normalized = try? ruleDocument(config) { rulesDraft = normalized }
                rulesNotice = data["loaded"] as? Bool == true ? "已保存并载入" : "已保存，尚未确认载入。请检查风扇状态。"
            }, end: { [weak self] code in
                guard let self else { return }
                rulesSaving = false; rulesCommand = nil
                if code != 0 || !saved {
                    if quickStop { error = error ?? "未能关闭策略，请核对风扇状态。" }
                    else { rulesEditorError = rulesEditorError ?? "规则未能保存（\(code)）。" }
                }
            })
        } catch {
            rulesSaving = false; rulesCommand = nil
            if quickStop { self.error = error.localizedDescription } else { rulesEditorError = error.localizedDescription }
        }
    }
    func set(_ fan: Fan, rpm: Int, duration: Int) {
        guard !busy, !rulesSaving, !rulesEnabled, !rulesRecoveryRequired, !receipt.recoveryRequired, online else { return }
        guard helperReady || demo else {
            installHelper { [weak self] in self?.set(fan, rpm: rpm, duration: duration) }; return
        }
        do {
            let arguments = try controlArguments(fan: fan, rpm: rpm, duration: duration)
            busy = true; error = nil; receipt = ControlReceipt(); selectedFan = nil; activeFanID = fan.id
            let task = Command(prefix + arguments)
            control = task
            try task.run(event: { [weak self] message in self?.receipt.receive(message) }, end: { [weak self] code in
                guard let self else { return }
                control = nil; busy = false
                error = receipt.completionError(exitCode: code)
                if code == 7 { receipt.recoveryRequired = true }
                if !receipt.recoveryRequired { activeFanID = nil }
                if smoke { finishSmoke(error == nil && receipt.confirmed) }
            })
        } catch { busy = false; self.error = error.localizedDescription }
    }
    func restore(fanID: Int? = nil, completion: ((Bool) -> Void)? = nil) {
        guard !restoring else { return }
        restoring = true; error = nil
        let task = Command(prefix + ["fans", "auto", "--fan", fanID.map(String.init) ?? "all"])
        utility = task
        var response = ControlReceipt()
        do {
            try task.run(event: { response.receive($0) }, end: { [weak self] code in
                guard let self else { return }
                restoring = false
                error = response.completionError(exitCode: code)
                if error == nil && (fanID == nil || fanID == activeFanID) {
                    receipt.restored = true; receipt.recoveryRequired = false; activeFanID = nil
                    if watch == nil { rulesRecoveryRequired = false }
                }
                completion?(error == nil)
            })
        } catch { restoring = false; self.error = error.localizedDescription; completion?(false) }
    }
    func retry() {
        guard !rulesStopping, !rulesSaving else { return }
        if watch != nil {
            stopRules { [weak self] ok in if ok { self?.start() } }
        } else { start() }
    }
    private func stopRules(completion: @escaping (Bool) -> Void) {
        guard let watch else {
            completion(!rulesRecoveryRequired); return
        }
        guard !rulesStopping else { completion(false); return }
        rulesStopping = true; stopRulesCompletion = completion
        watch.closeInput()
    }
    func prepareToQuit(completion: @escaping (Bool) -> Void) {
        if receipt.recoveryRequired || control != nil {
            restore(fanID: activeFanID) { [weak self] ok in
                guard let self, ok else { completion(false); return }
                stopRules(completion: completion)
            }
        } else { stopRules(completion: completion) }
    }
    func shutdown() { quitting = true; serviceCommand?.stop(); watch?.stop(); control?.stop(); utility?.stop(); rulesCommand?.stop() }
    private func finishSmoke(_ ok: Bool) {
        shutdown()
        print(ok ? "AGENTICFAN_NATIVE_SMOKE_OK" : "AGENTICFAN_NATIVE_SMOKE_FAILED")
        fflush(stdout)
        exit(ok ? 0 : 1)
    }
}

struct SummaryStrip: View {
    @ObservedObject var model: Monitor
    var body: some View {
        HStack(spacing: 20) {
            ForEach(["cpu", "gpu", "storage"], id: \.self) { group in
                let row = model.components.first { $0.group == group }
                HStack(spacing: 7) {
                    Image(systemName: row?.symbol ?? "thermometer.medium").foregroundStyle(.secondary)
                    Text(["cpu": "CPU 最高", "gpu": "GPU 最高", "storage": "SSD"][group]!).foregroundStyle(.secondary)
                    Text(temperature(row?.value, precise: false)).fontWeight(.semibold).monospacedDigit()
                }
                if group != "storage" { Divider().frame(height: 16) }
            }
            Spacer(minLength: 0)
        }.font(.system(size: 12)).padding(.horizontal, 18).frame(height: 44)
    }
}

struct FanPanel: View {
    @ObservedObject var model: Monitor
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 14) {
            if !compact { controls; Divider(); Text("风扇").font(.headline) }
            if model.fans.isEmpty && model.rulesEnabled {
                Text(model.online ? "未检测到风扇" : "正在读取风扇…").foregroundStyle(.secondary)
            }
            ForEach(model.fans) { fan in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "fanblades.fill").font(.system(size: compact ? 26 : 32)).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(fan.title).font(.system(size: 12, weight: .medium))
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(rpmText(fan.actualRpm)).font(.system(size: compact ? 20 : 25, weight: .semibold)).monospacedDigit()
                                Text("RPM").font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                            if !compact { Text("\(rpmText(fan.minRpm))–\(rpmText(fan.maxRpm)) RPM").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer(minLength: 0)
                        if compact { Text(mode(fan)).font(.caption).foregroundStyle(fan.mode == "manual" ? Color.accentColor : .secondary) }
                    }
                    if !compact {
                        if !model.rulesEnabled {
                            Picker("风扇模式", selection: Binding<String>(
                                get: { fan.mode },
                                set: { mode in
                                    if mode == "auto" { model.restore(fanID: fan.id) }
                                    else if !model.busy && !model.receipt.recoveryRequired { model.selectedFan = fan }
                                })) {
                                Text("自动").tag("auto")
                                Text("限时调速…").tag("manual")
                            }.pickerStyle(.segmented).labelsHidden().disabled(model.restoring || model.rulesSaving || model.rulesRecoveryRequired || !fan.canControl)
                        }
                        if model.busy && model.activeFanID == fan.id && model.receipt.started && !model.receipt.restored {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                let remaining = max(0, Int((model.receipt.deadline ?? context.date).timeIntervalSince(context.date)))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("目标 \(model.receipt.target ?? 0) RPM · 剩余 \(remaining / 60):\(String(format: "%02d", remaining % 60))").monospacedDigit()
                                    Text(model.receipt.confirmed ? "已达到目标转速" : "正在达到目标转速…").foregroundStyle(.secondary)
                                }.font(.caption)
                            }
                        } else {
                            Text(mode(fan)).font(.caption).foregroundStyle(.secondary)
                            if !model.rulesEnabled { Text("限时调速结束后恢复自动").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }.padding(compact ? 0 : 14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(compact ? Color.clear : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }
            if compact { controls }
        }
    }
    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(model.rulesStatus, systemImage: "thermometer.medium").font(.subheadline.weight(.medium))
                Spacer(minLength: 0)
                if model.receipt.recoveryRequired || (model.rulesRecoveryRequired && !model.hasRunner) {
                    Button("恢复系统自动") { model.restore(fanID: model.activeFanID) }.disabled(model.restoring)
                } else if model.rulesEnabled {
                    Button("恢复系统自动") { model.stopPolicy() }
                        .disabled(model.rulesSaving || model.rulesLoading || model.rulesStopping || model.restoring ||
                                  model.busy || model.hookSaving || model.snapshot?.rules?.disableArguments == nil)
                }
            }
            if model.rulesEnabled {
                Text(model.rulesSummary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                PolicyFeedback(model: model)
            } else if let reason = model.curveUnavailable {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button {
                    if compact { AppDelegate.instance?.showMain() }
                    model.showCurve = true
                } label: {
                    Text(model.rulesEnabled ? (model.snapshot?.rules?.config?.mode == "curve" ? "编辑温控曲线…" : "编辑温度规则…") : "自定义曲线…").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(!model.canOpenCurve)
                if compact {
                    let fan = model.fans.first { $0.canControl }
                    Button("限时调速…") { AppDelegate.instance?.showMain(); model.selectedFan = fan }
                        .disabled(model.busy || model.rulesEnabled || model.rulesSaving || model.rulesRecoveryRequired ||
                                  model.restoring || model.receipt.recoveryRequired || fan == nil)
                }
            }
        }
    }
    func mode(_ fan: Fan) -> String {
        if fan.mode == "manual" {
            if model.activeFanID == fan.id { return "限时调速" }
            if let rules = model.snapshot?.rules, rules.controlActive == true, rules.config?.fan == fan.id {
                return rules.config?.mode == "curve" ? "曲线控制" : "温度规则控制"
            }
            return "手动模式"
        }
        return fan.mode == "auto" ? "由系统自动调节" : "模式未知"
    }
}

struct SensorsPanel: View {
    @ObservedObject var model: Monitor
    @State private var expanded = Set<String>()
    @State private var selected: Sensor?
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("温度").font(.headline)
                Spacer()
                TextField("搜索传感器", text: $model.search).textFieldStyle(.roundedBorder).frame(width: 165).accessibilityLabel("搜索传感器")
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.components.filter(matches)) { component in
                        let members = (model.snapshot?.sensors ?? []).filter { $0.group == component.group && (model.search.isEmpty || $0.title.localizedCaseInsensitiveContains(model.search) || component.title.localizedCaseInsensitiveContains(model.search)) }
                        Button {
                            if expanded.contains(component.id) { expanded.remove(component.id) } else { expanded.insert(component.id) }
                        } label: {
                            HStack(spacing: 9) {
                                Image(systemName: expanded.contains(component.id) ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold)).frame(width: 9)
                                Image(systemName: component.symbol).foregroundStyle(.secondary).frame(width: 18)
                                Text(component.title)
                                Spacer(minLength: 6)
                                Text(temperature(component.value)).monospacedDigit()
                            }.padding(.horizontal, 10).frame(height: 32).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("\(component.title)，\(temperature(component.value))，\(expanded.contains(component.id) ? "收起" : "展开")")
                        Divider()
                        if expanded.contains(component.id) || !model.search.isEmpty {
                            ForEach(members.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }) { sensor in
                                Button { selected = sensor } label: {
                                    HStack {
                                        Text(sensor.title).lineLimit(1)
                                        Spacer()
                                        Text(temperature(sensor.usableValue)).monospacedDigit()
                                    }.font(.caption).padding(.leading, 40).padding(.trailing, 10).frame(height: 27).contentShape(Rectangle())
                                }.buttonStyle(.plain).foregroundStyle(sensor.usableValue == nil ? .secondary : .primary)
                            }
                        }
                    }
                    if !model.search.isEmpty && model.components.filter(matches).isEmpty { Text("没有匹配的部件或测点").foregroundStyle(.secondary).padding(20) }
                }
            }.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        }.sheet(item: $selected) { sensor in SensorInfo(model: model, sensor: sensor) }
    }
    func matches(_ c: Component) -> Bool {
        model.search.isEmpty || c.title.localizedCaseInsensitiveContains(model.search) ||
        (model.snapshot?.sensors ?? []).contains { $0.group == c.group && $0.title.localizedCaseInsensitiveContains(model.search) }
    }
}

struct SensorInfo: View {
    @ObservedObject var model: Monitor
    let sensor: Sensor
    var current: Sensor? { model.snapshot?.sensors.first { $0.id == sensor.id } }
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(sensor.title).font(.headline)
            Text(temperature(current?.usableValue)).font(.title2).monospacedDigit()
            LabeledContent("读数状态", value: current?.statusText ?? "连接中断")
            LabeledContent("原始标识", value: sensor.name)
            LabeledContent("来源", value: sensor.source.uppercased())
            Text(sensor.labelNote ?? "物理位置尚未确认。").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(22).frame(width: 370)
    }
}

struct SpeedSheet: View {
    @ObservedObject var model: Monitor
    let fan: Fan
    @State private var rpm: Double
    @State private var seconds = 300
    @Environment(\.dismiss) private var dismiss
    init(model: Monitor, fan: Fan) {
        self.model = model; self.fan = fan
        _rpm = State(initialValue: min(max(fan.targetRpm ?? fan.actualRpm ?? 1000, fan.minRpm ?? 1000), fan.maxRpm ?? 4900))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("限时调速 · \(fan.title)").font(.headline)
            HStack {
                Text("目标转速")
                Spacer()
                TextField("RPM", value: $rpm, format: .number.precision(.fractionLength(0))).textFieldStyle(.roundedBorder).frame(width: 88).accessibilityLabel("目标转速 RPM")
                Text("RPM").foregroundStyle(.secondary)
            }
            Slider(value: $rpm, in: (fan.minRpm ?? 1000)...(fan.maxRpm ?? 4900), step: 50).accessibilityLabel("目标转速")
            HStack { Text(rpmText(fan.minRpm)); Spacer(); Text(rpmText(fan.maxRpm)) }.font(.caption).foregroundStyle(.secondary)
            Picker("持续时间", selection: $seconds) {
                Text("15 秒（短时测试）").tag(15)
                Text("1 分钟").tag(60)
                Text("5 分钟").tag(300)
                Text("15 分钟").tag(900)
                Text("30 分钟").tag(1800)
                Text("60 分钟").tag(3600)
            }
            if !model.helperReady {
                Text("首次调速需允许后台服务控制风扇。只查看温度无需授权。").font(.caption)
            }
            Text("到期后恢复系统自动。关闭主窗口后，本次调速仍会在菜单栏中继续。").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("开始限时调速") { model.set(fan, rpm: Int(rpm), duration: seconds); dismiss() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.busy || model.rulesEnabled || model.rulesSaving || model.rulesRecoveryRequired || !model.online || !rpm.isFinite || rpm < (fan.minRpm ?? 1000) || rpm > (fan.maxRpm ?? 4900))
            }
        }.padding(22).frame(width: 350)
    }
}

struct RulesSheet: View {
    @ObservedObject var model: Monitor
    @Environment(\.dismiss) private var dismiss
    private var editingLocked: Bool { model.rulesLoading || model.rulesSaving || model.busy || model.rulesStopping }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("温度规则").font(.headline)
                Spacer()
                Text(model.rulesStatus).font(.caption).foregroundStyle(.secondary)
            }
            Text(model.rulesSummary).font(.callout).fixedSize(horizontal: false, vertical: true)
            Toggle("启用温度规则", isOn: Binding(get: { model.draftEnabled }, set: { model.setDraftEnabled($0) }))
                .disabled(editingLocked || ruleDocumentEnabled(model.rulesDraft) == nil)
            Text("修改后点击“保存并应用”。规则启用时暂停手动调速；所有触发条件解除后恢复系统自动。").font(.caption).foregroundStyle(.secondary)
            Text("trigger_seconds 设置持续高温秒数；hook.program 可指定触发后运行的本机程序，失败不影响控扇。")
                .font(.caption).foregroundStyle(.secondary)
            if let hookStatus = model.snapshot?.rules?.hook?.summary {
                Text(hookStatus).font(.caption).foregroundStyle(.secondary).accessibilityLabel(hookStatus)
            }
            TextEditor(text: $model.rulesDraft)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8).frame(height: 270)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                .disabled(editingLocked).accessibilityLabel("温度规则 JSON")
            HStack(alignment: .top, spacing: 8) {
                Text("配置文件").font(.caption).foregroundStyle(.secondary)
                Text(model.rulesPath.isEmpty ? "正在读取…" : model.rulesPath)
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Button("复制路径") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.rulesPath, forType: .string)
                }.font(.caption).disabled(model.rulesPath.isEmpty)
            }
            Text(model.demo ? "演示模式使用独立配置，不会调整真实风扇。" : "Agent 可直接编辑此 JSON 文件，运行器会自动重新载入。退出 AgenticFan 前会确认已释放本应用的调速。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.rulesChangedExternally {
                Label("配置已从外部更新，请重新读取后再保存。", systemImage: "arrow.clockwise").font(.caption).foregroundStyle(.orange)
            }
            if let issue = model.rulesEditorError ?? model.error {
                Text(issue).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if let notice = model.rulesNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("重新读取") { model.reloadRules() }.disabled(editingLocked)
                if model.rulesLoading || model.rulesSaving { ProgressView().controlSize(.small) }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.rulesSaving)
                Button(model.rulesSaving ? "正在保存…" : "保存并应用") { model.saveRules() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(editingLocked || model.restoring || model.rulesChangedExternally || !model.online)
            }
        }.padding(22).frame(width: 620).onAppear { model.reloadRules() }
    }
}

struct DetailsView: View {
    @ObservedObject var model: Monitor
    @State private var query = ""
    @State private var unknown = false
    @State private var selection: String?
    @Environment(\.dismiss) private var dismiss
    var rows: [Sensor] {
        (model.snapshot?.sensors ?? []).filter {
            (unknown || $0.group != "unknown") && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query))
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("传感器详情").font(.headline); Spacer(); TextField("名称或原始编号", text: $query).textFieldStyle(.roundedBorder).frame(width: 220) }
            Toggle("显示未识别测点", isOn: $unknown).font(.caption)
            Table(rows, selection: $selection) {
                TableColumn("测点", value: \.title).width(min: 190)
                TableColumn("温度") { Text(temperature($0.usableValue)).monospacedDigit() }.width(80)
                TableColumn("状态", value: \.statusText).width(85)
                TableColumn("原始编号", value: \.name).width(125)
            }.frame(height: 275)
            if let item = rows.first(where: { $0.id == selection }) {
                Text("\(item.source.uppercased()) · 原始读数 \(temperature(item.rawValue))\n\(item.labelNote ?? "物理位置尚未确认。")")
                    .font(.caption).foregroundStyle(.secondary).frame(height: 48, alignment: .topLeading)
            } else { Text("选择测点查看命名依据与原始读数。概览为最高有效已识别测点，不是芯片平均温度。")
                    .font(.caption).foregroundStyle(.secondary).frame(height: 48, alignment: .topLeading) }
            HStack { Text("\(rows.count) 个测点").font(.caption).foregroundStyle(.secondary); Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(width: 620)
    }
}

struct ServiceSettings: View {
    @ObservedObject var model: Monitor
    @ObservedObject private var login = LoginItemSettings.shared
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("AgenticFan 设置").font(.headline)
            Toggle("登录时自动启动", isOn: Binding(get: { login.enabled }, set: { login.setEnabled($0) }))
                .disabled(model.demo)
            Text(login.statusText).font(.caption).foregroundStyle(.secondary)
            if let error = login.error { Text(error).font(.caption).foregroundStyle(.orange) }
            if login.state == .requiresApproval {
                Button("打开登录项设置") { login.openSystemSettings() }
            }
            Divider()
            Label(model.helperStatus, systemImage: model.helperReady ? "checkmark.circle" : "exclamationmark.circle")
            Text("控扇服务随 App 一起更新。仅监测温度无需授权；首次调速时按 macOS 提示允许后台服务。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("检查状态") { model.refreshHelper() }.disabled(model.busy)
                Button(model.needsServiceApproval ? "打开系统设置" : "授权控扇") { model.installHelper() }.disabled(model.busy || model.demo || model.helperReady)
            }
            Divider()
            Text("关闭窗口后继续在菜单栏运行。退出应用时如有本应用发起的调速，会先确认恢复自动模式。").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(22).frame(width: 390).onAppear { login.refresh() }
    }
}

struct SurfaceSheets: ViewModifier {
    @ObservedObject var model: Monitor
    func body(content: Content) -> some View {
        content.sheet(item: $model.selectedFan) { SpeedSheet(model: model, fan: $0) }
            .sheet(isPresented: $model.showDetails) { DetailsView(model: model) }
            .sheet(isPresented: $model.showAgent) { AgentCenter(model: model) }
            .sheet(isPresented: $model.showSettings) { ServiceSettings(model: model) }
            .sheet(isPresented: $model.showRules) { RulesSheet(model: model) }
            .sheet(isPresented: $model.showCurve) { CurveSheet(model: model) }
            .sheet(isPresented: $model.showHooks) { HookSheet(model: model) }
    }
}

struct MainView: View {
    @ObservedObject var model: Monitor
    var body: some View {
        VStack(spacing: 0) {
            SummaryStrip(model: model)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    ScrollView { FanPanel(model: model).padding(16) }
                    Divider()
                    HookEntry(model: model).padding(14)
                }.frame(width: 285)
                Divider()
                SensorsPanel(model: model).padding(16)
            }
            if let error = model.error {
                HStack { Image(systemName: "exclamationmark.triangle"); Text(error).lineLimit(2); Spacer(); if !model.online { Button("重试连接") { model.retry() } } }
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal, 16).padding(.vertical, 6)
            }
            Divider()
            HStack {
                Circle().fill(model.online ? (model.demo ? Color.orange : Color.green) : Color.gray).frame(width: 6, height: 6)
                Text(model.status).font(.caption)
                Spacer()
                if model.restoring || model.rulesStopping { ProgressView().controlSize(.mini); Text("正在恢复自动…").font(.caption) }
                else if model.rulesSaving { ProgressView().controlSize(.mini); Text("正在应用规则…").font(.caption) }
                else if model.busy && !model.receipt.started { ProgressView().controlSize(.mini); Text(model.helperReady ? "正在准备调速…" : "等待系统认证…").font(.caption) }
                Button("传感器详情", systemImage: "info.circle") { model.showDetails = true }.buttonStyle(.plain).foregroundStyle(.blue)
            }.padding(.horizontal, 16).frame(height: 30)
        }.frame(width: 780, height: 440).background(Color(nsColor: .windowBackgroundColor))
            .toolbar {
                ToolbarItem(placement: .principal) { HStack { Text("AgenticFan").fontWeight(.semibold); Text(model.machine).foregroundStyle(.secondary) }.font(.system(size: 12)) }
                ToolbarItem { Button("Agent 与温控", systemImage: "waveform.path.ecg") { model.showAgent = true } }
                ToolbarItem { Button("设置", systemImage: "gearshape") { model.showSettings = true } }
            }.modifier(SurfaceSheets(model: model))
    }
}

struct MenuPanel: View {
    @ObservedObject var model: Monitor
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) { Text("AgenticFan").font(.headline); Text(model.machine).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Agent 与温控") { showMain(); model.showAgent = true }.controlSize(.small)
                Button("设置", systemImage: "gearshape") { showMain(); model.showSettings = true }.labelStyle(.iconOnly).buttonStyle(.plain)
            }
            Divider()
            FanPanel(model: model, compact: true)
            HookEntry(model: model)
            if model.busy && model.receipt.started && !model.receipt.restored {
                TimelineView(.periodic(from: .now, by: 1)) { time in
                    let remaining = max(0, Int((model.receipt.deadline ?? time.date).timeIntervalSince(time.date)))
                    Text("目标 \(model.receipt.target ?? 0) RPM · 剩余 \(remaining / 60):\(String(format: "%02d", remaining % 60))").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack { Text("温度").font(.subheadline.weight(.semibold)); Spacer(); Button("更多…") { showMain(); model.showDetails = true }.buttonStyle(.plain).foregroundStyle(.secondary).font(.caption) }
            ForEach(model.components.filter { ["cpu", "gpu", "memory", "storage"].contains($0.group) }) { component in
                HStack(spacing: 8) {
                    Image(systemName: component.symbol).foregroundStyle(.secondary).frame(width: 18)
                    Text(component.title)
                    Spacer()
                    Text(temperature(component.value, precise: false)).monospacedDigit()
                }.font(.system(size: 12)).frame(height: 18)
            }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2) }
            Divider()
            HStack {
                Button("打开主窗口", systemImage: "macwindow") { showMain() }.buttonStyle(.plain)
                Spacer()
                Text(model.status).font(.caption).foregroundStyle(.secondary)
                Button("退出", systemImage: "power") { NSApp.terminate(nil) }.labelStyle(.iconOnly).buttonStyle(.plain)
            }.font(.caption)
        }.padding(16).frame(width: 310).background(Color(nsColor: .windowBackgroundColor))
    }
    func showMain() { AppDelegate.instance?.showMain() }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static weak var instance: AppDelegate?
    private var statusItem: NSStatusItem?
    private let popover = MenuPopover()
    private var welcomeWindow: NSWindow?
    private var subscription: AnyCancellable?
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Keep the same menu-bar-only behavior for direct native launches too.
        NSApp.setActivationPolicy(.accessory)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.instance = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        item.button?.image = NSImage(systemSymbolName: "fanblades", accessibilityDescription: "AgenticFan")
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        item.button?.setAccessibilityLabel("AgenticFan 菜单栏")
        let host = NSHostingController(rootView: MenuPanel(model: Monitor.shared))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        subscription = Monitor.shared.$snapshot.sink { [weak self] sample in
            self?.statusItem?.button?.title = " \(rpmText(sample?.fans.first?.actualRpm)) RPM · \(temperature(sample?.temperatureOverview.first { $0.group == "cpu" }?.value, precise: false))"
        }
        let welcome = LoginItemSettings.shared.configureDefault()
        Monitor.shared.start()
        if welcome { showWelcome() }
        if CommandLine.arguments.contains("--demo") && CommandLine.arguments.contains("--show-main-window") {
            DispatchQueue.main.async { self.showMain() }
        }
        if CommandLine.arguments.contains("--startup-smoke") { verifyStartup() }
    }
    private func showWelcome() {
        let content = WelcomeView(model: Monitor.shared) { [weak self] setup in
            if setup {
                self?.showMain()
                Monitor.shared.showCurve = true
            } else { self?.welcomeWindow?.close() }
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.delegate = self
        window.title = "AgenticFan"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.center()
        welcomeWindow = window
        window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === welcomeWindow { welcomeWindow = nil }
    }
    @objc func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else { popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
    }
    func showMain() {
        welcomeWindow?.close()
        popover.performClose(nil)
        Monitor.shared.mainWindowRequest &+= 1
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        LoginItemSettings.shared.refresh()
        if Monitor.shared.needsServiceApproval { Monitor.shared.refreshHelper() }
    }
    private func verifyStartup() {
        func finish(_ ok: Bool) {
            Monitor.shared.shutdown()
            print(ok ? "AGENTICFAN_STARTUP_SMOKE_OK" : "AGENTICFAN_STARTUP_SMOKE_FAILED")
            fflush(stdout)
            exit(ok ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, NSApp.activationPolicy() == .accessory,
                  !NSApp.windows.contains(where: { $0.isVisible && $0.identifier?.rawValue == "main" })
            else { finish(false); return }
            self.showMain()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }), window.isVisible
                else { finish(false); return }
                window.performClose(nil)
                guard !window.isVisible else { finish(false); return }
                self.showMain()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    finish(NSApp.windows.contains { $0.identifier?.rawValue == "main" && $0.isVisible }
                           && NSApp.activationPolicy() == .accessory)
                }
            }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = Monitor.shared
        if model.restoring || model.rulesStopping || model.rulesSaving || model.hookSaving || model.agentInstalling { return .terminateCancel }
        if model.busy && model.activeFanID == nil {
            let pending = NSAlert()
            pending.messageText = "后台服务操作尚未结束"
            pending.informativeText = "请完成或取消系统认证后再退出。"
            pending.runModal()
            return .terminateCancel
        }
        if model.busy || model.receipt.recoveryRequired {
            let alert = NSAlert()
            alert.messageText = "风扇调速尚未结束"
            alert.informativeText = "退出前需要确认恢复系统自动模式。"
            alert.addButton(withTitle: "恢复自动后退出")
            alert.addButton(withTitle: "取消")
            if alert.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        guard model.hasRunner || model.rulesRecoveryRequired || model.receipt.recoveryRequired else { return .terminateNow }
        model.prepareToQuit { [weak self] ok in
            DispatchQueue.main.async {
                if !ok { self?.showMain() }
                NSApp.reply(toApplicationShouldTerminate: ok)
            }
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) { Monitor.shared.shutdown() }
}

@main
struct AgenticFanApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Monitor.shared
    @Environment(\.openWindow) private var openWindow
    init() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.count == 2 && args[0] == "--control-service" { exit(ControlService.command(args[1])) }
        if args.count == 2 && args[0] == "--check-update" { exit(ControlService.canReplace(args[1]) ? 0 : 6) }
        if (CommandLine.arguments.contains("--smoke") || CommandLine.arguments.contains("--startup-smoke"))
            && !CommandLine.arguments.contains("--demo") {
            fputs("Native smoke testing requires --demo.\n", stderr)
            exit(2)
        }
        if CommandLine.arguments.contains("--login-item") {
            guard let operation = loginItemOperation(Array(CommandLine.arguments.dropFirst())),
                  LoginItemSettings.shared.command(operation) else {
                fputs("Usage: AgenticFanUI [--demo] --login-item status|enable|disable\n", stderr)
                exit(2)
            }
            exit(LoginItemSettings.shared.error == nil ? 0 : 1)
        }
    }
    var body: some Scene {
        Window("AgenticFan", id: "main") { MainView(model: model) }
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
            .onChange(of: model.mainWindowRequest) {
                openWindow(id: "main")
                // Keep the automated window lifecycle check in the background.
                if !CommandLine.arguments.contains("--startup-smoke") { NSApp.activate(ignoringOtherApps: true) }
            }
            .windowResizability(.contentSize)
            .windowToolbarStyle(.unifiedCompact)
            .windowStyle(.hiddenTitleBar)
            .commands { CommandGroup(replacing: .appSettings) {
                Button("设置…") { AppDelegate.instance?.showMain(); model.showSettings = true }.keyboardShortcut(",")
            } }
            .commands {
                CommandGroup(after: .windowArrangement) {
                    Button("显示主窗口") { AppDelegate.instance?.showMain() }.keyboardShortcut("0")
                    Button("显示菜单栏弹窗") { AppDelegate.instance?.togglePopover(nil) }.keyboardShortcut("m", modifiers: [.command, .shift])
                }
            }
    }
}

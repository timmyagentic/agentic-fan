import SwiftUI
import AppKit

struct PolicyFeedback: View {
    @ObservedObject var model: Monitor

    var body: some View {
        if let rules = model.snapshot?.rules, let rpm = rules.desiredRpm {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(rules.curveTargetRpm.map { "曲线目标 \($0) · 平滑目标" } ?? "目标") \(String(rpm)) RPM")
                if rules.controlActive == true {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(rules.controlFeedback?.summary(at: context.date) ?? "等待转速反馈")
                    }
                }
            }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CurveSheet: View {
    @ObservedObject var model: Monitor
    @Environment(\.dismiss) private var dismiss
    @State private var draft = CurveDraft()
    @State private var selected: UUID?
    @State private var savedDraft: CurveDraft?
    @State private var previewDocument = ""
    @State private var showPreview = false
    @State private var loadError: String?
    private var locked: Bool { model.rulesLoading || model.rulesSaving || model.busy || model.rulesStopping }
    private var fan: Fan? { model.fans.first { $0.id == draft.fan } }
    private var issue: String? {
        guard !draft.source.isEmpty else { return loadError }
        if draft.mode == .curve && !model.components.contains(where: {
            $0.group == draft.sensorGroup && $0.isCurveSource
        }) { return "当前温度来源没有有效读数，请切换来源。" }
        do { _ = try draft.document(fans: model.fans); return nil }
        catch { return error.localizedDescription }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("温控曲线").font(.title2.weight(.semibold))
                    Text("当前 · " + model.rulesStatus).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if draft == savedDraft, let notice = model.rulesNotice, !model.rulesChangedExternally {
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                        PolicyFeedback(model: model)
                    }
                }
                if model.demo { Text("演示数据").font(.caption).foregroundStyle(.orange) }
            }
            Picker("控制方式", selection: $draft.mode) {
                ForEach(CurveMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented).disabled(locked || draft.source.isEmpty)
            if draft.mode == .curve {
                HStack(spacing: 18) {
                    Picker("温度来源", selection: $draft.sensorGroup) {
                        ForEach([("cpu", "CPU"), ("gpu", "GPU"), ("memory", "内存"), ("storage", "SSD"),
                                 ("wireless", "无线网络"), ("power", "电源管理"), ("battery", "电池"),
                                 ("neural", "神经网络"), ("system", "系统")], id: \.0) { Text($0.1).tag($0.0) }
                    }.frame(width: 210)
                    if model.fans.count > 1 {
                        Picker("风扇", selection: $draft.fan) {
                            ForEach(model.fans) { Text($0.title).tag($0.id) }
                        }
                    }
                    Spacer(minLength: 0)
                    Text("\(rpmText(fan?.minRpm))–\(rpmText(fan?.maxRpm)) RPM").font(.caption).foregroundStyle(.secondary)
                }.disabled(locked)
                CurvePlot(nodes: $draft.nodes, selected: $selected, minimum: fan?.minRpm ?? 1000, maximum: fan?.maxRpm ?? 4900)
                    .disabled(locked)
                HStack {
                    Text("节点").font(.headline)
                    Text("向左拖动节点，让风扇更早开始加速。也可以直接填写数值。").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { selected = draft.addNode() } label: { Label("添加节点", systemImage: "plus") }
                        .disabled(locked || draft.nodes.count >= 16)
                }
                HStack {
                    Text("温度（°C）").frame(width: 155, alignment: .leading)
                    Text("转速（RPM）")
                    Spacer()
                }.font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(spacing: 7) {
                        ForEach($draft.nodes) { $node in
                            HStack(spacing: 12) {
                                Circle().fill(selected == node.id ? Color.accentColor : Color.secondary.opacity(0.35)).frame(width: 7, height: 7)
                                TextField("温度", value: $node.temperatureCelsius, format: .number.precision(.fractionLength(0...1)))
                                    .frame(width: 118).accessibilityLabel("节点温度 \(ruleNumber(node.temperatureCelsius))")
                                TextField("转速", value: $node.targetRpm, format: .number.grouping(.never))
                                    .frame(width: 155).accessibilityLabel("\(ruleNumber(node.temperatureCelsius)) 度节点转速")
                                Text("RPM").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button { draft.removeNode(node.id) } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary).disabled(draft.nodes.count <= 2)
                                    .accessibilityLabel("删除 \(ruleNumber(node.temperatureCelsius)) 度节点")
                            }.textFieldStyle(.roundedBorder).padding(.horizontal, 2)
                        }
                    }.padding(.vertical, 2)
                }.frame(maxHeight: 148).disabled(locked)
                HStack {
                    Text("平滑速度").font(.callout)
                    TextField("每秒 RPM", value: $draft.ramp, format: .number.grouping(.never)).textFieldStyle(.roundedBorder)
                        .frame(width: 75).accessibilityLabel("每秒最大转速变化")
                    Text("RPM / 秒").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("数值越小，转速变化越缓，到达目标也越慢。").font(.caption).foregroundStyle(.secondary)
                }.disabled(locked)
                VStack(alignment: .leading, spacing: 4) {
                    Text("超出曲线范围时保持端点转速。应用后持续运行，关闭窗口不会停止，菜单栏可恢复系统自动。")
                    if !model.helperReady {
                        Text(model.needsServiceApproval ? "请在系统设置中允许后台服务，返回后再次保存并应用。" :
                                "首次应用需授权后台服务调节风扇。只查看温度无需授权。")
                    }
                    if model.rulesEnabled && model.snapshot?.rules?.config?.mode != "curve" {
                        Text("应用曲线会停用温度规则及其触发代码，原配置保留。")
                    }
                }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if draft.mode == .automatic {
                VStack(spacing: 12) {
                    Image(systemName: "fanblades").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("由系统自动调节转速").font(.headline)
                    Text("应用后结束本应用的曲线或规则控制，已保存的节点会保留。")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text(model.rulesSummary).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Text("应用温度规则会停用曲线，并可能运行已配置的触发代码。")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("编辑温度规则 JSON…") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { model.showRules = true }
                    }.disabled(locked)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(.top, 10)
            }
            if draft.mode == .curve { Spacer(minLength: 0) }
            if model.rulesChangedExternally {
                Text("配置已由其他窗口或 Agent 修改，请重新读取后再保存。").font(.caption).foregroundStyle(.orange)
            }
            if let text = issue ?? model.rulesEditorError ?? loadError {
                Text(text).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if let error = model.error {
                Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            HStack {
                Button("重新读取") { model.reloadRules() }.disabled(locked)
                if locked { ProgressView().controlSize(.small) }
                Spacer()
                if draft.mode == .curve {
                    Button("预览变化…") {
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        DispatchQueue.main.async {
                            do { previewDocument = try draft.document(fans: model.fans); showPreview = true }
                            catch { loadError = error.localizedDescription }
                        }
                    }.disabled(locked || draft.source.isEmpty || issue != nil || model.rulesChangedExternally || !model.online)
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.rulesSaving || model.busy)
                Button(model.rulesSaving ? "正在应用…" : "保存并应用") {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    DispatchQueue.main.async {
                        do { model.rulesDraft = try draft.document(fans: model.fans); model.saveRules(checked: draft.mode == .curve) }
                        catch { loadError = error.localizedDescription }
                    }
                }.buttonStyle(.borderedProminent)
                    .disabled(locked || draft.source.isEmpty || issue != nil || model.rulesChangedExternally || model.restoring || !model.online)
            }
        }.padding(22).frame(width: 660, height: 690)
            .sheet(isPresented: $showPreview) { EditorPreview(model: model, document: previewDocument) }
            .onAppear { model.reloadRules() }
            .onChange(of: model.rulesLoading) { _, loading in
                if !loading && model.rulesEditorError == nil {
                    loadDocument(model.rulesDraft, startCurve: draft.source.isEmpty)
                }
            }
            .onChange(of: model.rulesSaving) { _, saving in
                if !saving && model.rulesNotice != nil {
                    loadDocument(model.rulesDraft)
                    savedDraft = draft
                }
            }
    }
    private func loadDocument(_ document: String, startCurve: Bool = false) {
        guard !document.isEmpty else { return }
        do { draft = try CurveDraft(document: document, fans: model.fans, startCurve: startCurve); selected = nil; loadError = nil }
        catch { loadError = error.localizedDescription }
    }
}

private struct CurvePlot: View {
    @Binding var nodes: [CurveNode]
    @Binding var selected: UUID?
    let minimum: Double
    let maximum: Double
    @State private var dragDomain: ClosedRange<Double>?
    @State private var dragOrigin: CurveNode?
    private var domain: ClosedRange<Double> {
        let valid = nodes.map(\.temperatureCelsius).filter(\.isFinite)
        return dragDomain ?? (min(30, (valid.min() ?? 60) - 10)...max(110, (valid.max() ?? 100) + 10))
    }
    var body: some View {
        GeometryReader { geometry in
            let area = CGRect(x: 48, y: 16, width: geometry.size.width - 66, height: geometry.size.height - 48)
            let range = domain
            let span = max(1, maximum - minimum)
            let point: (CurveNode) -> CGPoint = { node in
                CGPoint(x: area.minX + CGFloat((node.temperatureCelsius - range.lowerBound) / (range.upperBound - range.lowerBound)) * area.width,
                        y: area.maxY - CGFloat((Double(node.targetRpm) - minimum) / span) * area.height)
            }
            ZStack(alignment: .topLeading) {
                Path { path in
                    for step in 0...4 {
                        let y = area.minY + CGFloat(step) / 4 * area.height
                        path.move(to: CGPoint(x: area.minX, y: y)); path.addLine(to: CGPoint(x: area.maxX, y: y))
                    }
                }.stroke(Color.secondary.opacity(0.13), lineWidth: 1)
                ForEach(0...2, id: \.self) { step in
                    Text(String(Int(maximum - Double(step) / 2 * span))).font(.system(size: 10)).foregroundStyle(.secondary)
                        .position(x: 23, y: area.minY + CGFloat(step) / 2 * area.height)
                }
                ForEach(0...4, id: \.self) { step in
                    Text("\(Int(range.lowerBound + Double(step) / 4 * (range.upperBound - range.lowerBound)))°")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .position(x: area.minX + CGFloat(step) / 4 * area.width, y: area.maxY + 17)
                }
                Path { path in
                    let sorted = nodes.filter { $0.temperatureCelsius.isFinite }.sorted { $0.temperatureCelsius < $1.temperatureCelsius }
                    if let first = sorted.first {
                        path.move(to: CGPoint(x: area.minX, y: point(first).y))
                        for node in sorted { path.addLine(to: point(node)) }
                        if let last = sorted.last { path.addLine(to: CGPoint(x: area.maxX, y: point(last).y)) }
                    }
                }.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                    .clipShape(Rectangle().path(in: area))
                ForEach(nodes.filter { $0.temperatureCelsius.isFinite }) { node in
                    Circle().fill(Color.accentColor).frame(width: selected == node.id ? 12 : 10, height: selected == node.id ? 12 : 10)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                        .frame(width: 26, height: 26).contentShape(Circle()).position(point(node))
                        .accessibilityLabel("曲线节点 \(ruleNumber(node.temperatureCelsius)) 度，\(node.targetRpm) RPM")
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("curve-plot"))
                            .onChanged { value in
                                if dragDomain == nil { dragDomain = range; dragOrigin = node }
                                guard let origin = dragOrigin, origin.id == node.id else { return }
                                selected = node.id
                                guard let index = nodes.firstIndex(where: { $0.id == node.id }) else { return }
                                let sorted = nodes.sorted { $0.temperatureCelsius < $1.temperatureCelsius }
                                let order = sorted.firstIndex(where: { $0.id == node.id })!
                                let lowTemperature = order > 0 ? sorted[order - 1].temperatureCelsius + 0.1 : -40
                                let highTemperature = order + 1 < sorted.count ? sorted[order + 1].temperatureCelsius - 0.1 : 150
                                let temperature = origin.temperatureCelsius + Double(value.translation.width / area.width) * (range.upperBound - range.lowerBound)
                                let lowRpm = max(minimum, order > 0 ? Double(sorted[order - 1].targetRpm) : minimum)
                                let highRpm = min(maximum, order + 1 < sorted.count ? Double(sorted[order + 1].targetRpm) : maximum)
                                let rpm = Double(origin.targetRpm) - Double(value.translation.height / area.height) * span
                                // A click or horizontal drag must not snap an untouched RPM to the pointer.
                                nodes[index].temperatureCelsius = abs(value.translation.width) < 2 ? origin.temperatureCelsius :
                                    (min(highTemperature, max(lowTemperature, temperature)) * 10).rounded() / 10
                                nodes[index].targetRpm = abs(value.translation.height) < 2 ? origin.targetRpm :
                                    Int(min(highRpm, max(lowRpm, (rpm / 10).rounded() * 10)))
                            }.onEnded { _ in dragDomain = nil; dragOrigin = nil })
                }
            }.coordinateSpace(name: "curve-plot")
        }.frame(height: 175).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }
}

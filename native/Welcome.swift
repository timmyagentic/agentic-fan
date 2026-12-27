import SwiftUI

struct WelcomeView: View {
    @ObservedObject var model: Monitor
    @ObservedObject private var login = LoginItemSettings.shared
    let finish: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Label("在屏幕顶部找到风扇图标", systemImage: "menubar.arrow.up.rectangle")
                    .font(.title2.weight(.semibold))
                Text("点击菜单栏里的风扇，随时看温度、改曲线或恢复系统自动。")
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(model.machine).fontWeight(.semibold)
                    Spacer()
                    if model.online { Text(model.rulesStatus) }
                }
                Divider()
                if model.online {
                    LabeledContent("有效温度测点", value: "\(model.components.reduce(0) { $0 + $1.validCount }) 个")
                    ForEach(model.fans) { fan in
                        HStack {
                            Label(fan.title, systemImage: "fanblades").lineLimit(1)
                            Spacer()
                            Text(fan.canControl ? "\(rpmText(fan.minRpm))–\(rpmText(fan.maxRpm)) RPM" : "调速接口不可用")
                        }
                    }
                }
                if let error = model.error {
                    Text(error).font(.callout).foregroundStyle(.orange).lineLimit(3)
                    if !model.online { Button("重试连接") { model.retry() } }
                } else {
                    Text(model.curveUnavailable ?? model.helperStatus).foregroundStyle(.secondary)
                }
            }.monospacedDigit().padding(14).background(.background, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 5) {
                Toggle("登录时自动启动", isOn: Binding(get: { login.enabled }, set: { login.setEnabled($0) }))
                    .disabled(model.demo)
                Text(login.error ?? login.statusText).font(.caption).foregroundStyle(.secondary)
                if login.state == .requiresApproval { Button("打开登录项设置") { login.openSystemSettings() } }
            }
            Divider()
            HStack {
                Button("留在菜单栏") { finish(false) }.keyboardShortcut(.cancelAction)
                Button("连接 Agent…") {
                    AppDelegate.instance?.showMain()
                    model.showAgent = true
                }
                Spacer()
                if model.curveUnavailable == nil || model.rulesEnabled {
                    Button(model.rulesEnabled ? "查看温控策略" : "设置温控曲线") { finish(true) }
                        .buttonStyle(.borderedProminent).disabled(!model.canOpenCurve)
                }
            }
        }.padding(24).frame(width: 452).fixedSize(horizontal: false, vertical: true)
    }
}

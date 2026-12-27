# Mac 应用与 DMG 构建

交付物为 `AgenticFan.app`，放在真正的 UDZO/HFS+ DMG 中，附带指向 `/Applications` 的拖放安装链接。应用携带原生 SwiftUI 入口 `Contents/MacOS/AgenticFanUI`、Python 和全部 Python 模块；原生界面通过 `Contents/MacOS/agenticfan` 与终端、Agent 共用核心。不要求用户安装 Python 或 pip。

AgenticFan 常驻菜单栏，打开主窗口、关闭窗口和收起菜单栏弹窗时都不显示 Dock 图标，也不占用 Command-Tab 应用切换器。菜单栏保留“打开主窗口”和“退出”入口；主窗口关闭后继续监测。打包声明 `LSUIElement=true`，原生入口也使用 accessory 激活策略，菜单栏弹窗不会再将应用切回普通 Dock 应用。

已安装的 App 首次正常启动时，默认通过 `SMAppService.mainApp` 注册当前用户的登录项。以后登录时自动启动，只在菜单栏显示，不自动打开或恢复上次的主窗口；需要时由菜单栏按需打开。应用设置可关闭“登录时自动启动”，系统设置中关闭的选择也会保留，后续启动不会重新开启。首次注册失败会在应用设置显示错误，且不会提前消耗首次默认设置；后续启动会重试一次，不在同次运行内循环注册。系统要求允许时，提供登录项设置入口。

自启启动原生 App，并使用同一监测核心，不修改规则配置或 Helper 权限。若用户已经启用温度规则且 Helper 就绪，规则会随 App 启动并按配置控扇；默认规则关闭。构建中的 `--demo` / smoke 启动完全跳过登录项与首次配置标记，并强制使用临时演示规则路径，不继承构建用户的 `AGENTICFAN_RULES_PATH`。隔离安装也不会注册构建机用户的登录项。

## 在 Apple Silicon Mac 构建

需要 macOS 15+、支持 macOS 15.0 的 arm64 Python 3.12、Xcode Command Line Tools 和可用的桌面会话。构建器检查实际嵌入的 Python 动态库的最低系统版本；在较新的 Mac 上仅设置环境变量不会让旧系统能加载它。不要使用 Rosetta 下的 x86_64 Python。

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r packaging/macos/requirements.txt
.venv/bin/python -m unittest discover -v
.venv/bin/python packaging/macos/build.py --output dist/macos
```

默认产物：

- `AgenticFan-<version>-arm64-dev.dmg`：ad-hoc 签名、未经公证的开发包。
- 同名 `.dmg.sha256`：完整 DMG 的 SHA-256。
- 同名前缀 `.build.json`：工具版本、架构、签名、公证状态与完成的打包检查。
- `install-macos.sh` 和 `INSTALL.md`：Agent 安装脚本和安装说明；可用本地 DMG 离线安装。

构建器拒绝 Linux、Intel 和已存在的目标 DMG。重新构建请指定新的输出目录。构建产物受 `.gitignore` 排除，不应提交到源码仓库。

## 内置控扇服务

0.4.6 构建同时生成独立硬件 worker 和原生服务入口；先签 worker，固定其 SHA-256 后编译签名入口，加入包内 LaunchDaemon plist，最后签主 App。挂载前后校验入口与 worker 是否配对。隔离安装跳过服务注册；一次性 GitHub-hosted macOS VM 还会启动成品 root 服务、执行无硬件写入的旧 launchd 作业迁移。它不代替公证 App 经 macOS 系统设置批准的验收。

0.4.5 正式包的 Python 依赖 macOS 27，不能在 macOS 15 上启动。迁移测试在 macOS 15 上分别验证：替换并完整保留原正式包的可执行文件；使用原版 v0.4.5 提交和打包定义重建可运行的旧服务，再实际迁移。可运行正式包的系统可直接用 `test_install.py --dmg 新包 --previous-dmg 旧包` 验证完整升级。

## 构建检查

构建器会检查应用签名，并从源码目录之外运行内置 CLI 的 `schema`、模拟快照和有限控扇会话；后者必须返回自动模式恢复确认。随后启动窗口演示，检查传感器与风扇表格加载成功。生成 DMG 后，再验证、只读挂载磁盘镜像，核对应用与安装链接，并在挂载卷中重跑 CLI 和窗口检查。

原生启动 smoke 另外检查：冷启动没有主窗口、显式请求后出现主窗口、关闭后可以再次打开、全过程保持 accessory 策略。模拟检查不验证真实登录项注册；真实登录后启动仍需在目标用户会话中验收。

人工检查原生界面时，可在构建包中运行 `Contents/MacOS/AgenticFanUI --demo --show-main-window`；该显式演示入口打开主窗口，仍使用独立模拟规则并跳过登录项，不改变正常登录启动时只显示菜单栏的行为。

所有这些功能检查只操作显式模拟器，不改写构建机器的风扇。真实硬件读写仍需 [独立验收](hardware-validation.md)。直接启动内置可执行文件的检查也不能替代从 Finder 双击、管理员授权对话框、拖放安装和 Gatekeeper 的人工验收。

## GitHub Actions

`.github/workflows/macos-dmg.yml` 使用 GitHub 的 `macos-15` arm64 runner。相关代码推送或 PR 可触发构建，也支持手动运行。成功后在该次 Actions 的 **Artifacts** 中下载 `AgenticFan-Apple-Silicon-development-DMG`，解压得到 DMG 和校验信息。

工作流只上传构建产物，不创建 Release、不自动发布软件，也不需要签名凭证。首个版本已通过 [macOS 构建与镜像检查](https://github.com/timmyagentic/agentic-fan/actions/runs/38715565877)；后续版本以对应提交的 Actions 日志为准。

构建还会在临时用户目录中运行 `scripts/install-macos.sh`，检查 App 安装、CLI 软链接、Codex/Claude Code skill、shell 配置保留、重复安装及校验失败时的行为。独立的 `install-smoke.yml` 工作流可固定一个成功的构建 ID，验证从 GitHub 下载再安装的完整流程。这些检查不安装到 CI 用户的真实目录，也不调整真实风扇。

## 正式签名与公证

在受信任的 Mac 构建机钥匙串中安装自己的 **Developer ID Application** 证书，并通过 Apple `notarytool store-credentials` 保存公证凭证。不要把证书私钥或口令写入仓库。

```sh
.venv/bin/python packaging/macos/build.py \
  --identity 'Developer ID Application: Your Name (TEAMID)' \
  --notary-profile 'agenticfan-notary' \
  --output dist/release
```

此模式启用 hardened runtime，签名应用内部二进制和外层 bundle，分别提交应用与 DMG 公证并装订票据；成功后输出不含 `-dev` 的 DMG。只传 `--identity` 而没有公证配置时，产物名带 `-signed-unnotarized`。正式发布须同时提供签名、公证和装订验证证据，不能用开发构建替代。

开发包可能被 Gatekeeper 拦截，不应被描述为已经具备正式分发体验。应在一台未参与构建的 Mac 上验收下载、安装、授权、Agent 调用和卸载流程。

## 公开正式 Release

正式安装使用公开 GitHub Release，不要求 GitHub 登录。`scripts/install-macos.sh` 默认通过公开 API 解析一次最新稳定 tag，再从该 tag 下载 `AgenticFan-<version>-arm64.dmg` 及同名 `.sha256`；验证失败即停止，不自动回退到 Actions。

通过受保护 PR 与当前提交的测试、DMG 构建/隔离安装门禁后，在核验过的合并提交构建正式签名公证包。为相同提交创建 `v<version>` tag，再以非 prerelease 的 Latest Release 发布 DMG、校验文件、`.build.json`、安装脚本与指南。不要重写历史 tag 或 Release。

发布后独立下载所有资产，核对 SHA-256、版本、签名、装订票据与 Gatekeeper；执行 `python3 packaging/macos/test_install.py --release` 验证匿名下载、临时用户目录安装、CLI/双 Agent skill、重复安装与模拟自动恢复。真实风扇写入和实际登录启动仍需独立授权与验收。


## 独立签名服务

在 main 手动运行 Sign AgenticFan 做不发布的实签验收。版本标签触发同样的校验并保存 DMG、校验和与安装说明。原 macOS DMG 工作流继续验证开发构建。

先将单文件 worker 需要的原生库交给签名中心，再把返回的库封入 worker。worker 本身完成签名后才计算摘要和编译服务入口。中心验证已签名的 worker 并保持字节不变，最后签名和公证整个 App、磁盘镜像。回传后校验服务入口、原始 worker 和挂载镜像，并在隔离目录中测试安装。该流程不访问用户的风扇。

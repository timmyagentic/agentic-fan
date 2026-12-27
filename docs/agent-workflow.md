# 观察一次负载，再决定是否调整

适用于 0.4.8 起的 App 和同版本 CLI。0.4.7 用户可以先用限时的 watch 观察。需要带风扇的 Apple Silicon Mac 才能调速。

## 连接后先问一句

打开菜单栏的“Agent 与温控”，选择 Codex、Claude Code 或两者。核对 CLI、技能和 shell 配置路径后点击安装。只写入本地文件，不发送消息、不打开客户端、不注册控扇服务。命令行和脚本安装见 [INSTALL.md](../INSTALL.md)。

> 我马上开始编译。用 AgenticFan 只读观察一分钟，告诉我哪把风扇提速最快、当时温度怎么变。不要改设置。

当前会话的 PATH 和已加载技能可能没有刷新。可直接用以下命令。文件已就绪不代表客户端已加载。

~~~sh
~/.local/bin/agenticfan agent status --target codex
~/.local/bin/agenticfan agent analyze --sensor-group cpu --seconds 60
~~~

观察只读温度和 RPM，不查询进程、不录音，不改变现有控制。分析采用有效测点最高值，按实际间隔比较每把风扇相邻采样的上升速率，跳过缺失读数和超过三秒的间隔。时间上的关联不能证明原因。没有可用风扇或测点时，报告相应缺口，不猜测。

需要在 App 看图时，明确让 Agent 加上 --share。它会替换本机最近一份分析。打开“负载分析”点“读取 Agent 记录”。这里也能直接开始一次观察，结果只在当前面板显示。

## 查看 Agent 的方案

> 用刚才的记录预览一条更早、平缓提速的曲线。给我看代价，把草稿送到 App，先不要应用。

Agent 先读 rules show 和设备状态，从 data.config 复制一份完整配置。保留阈值规则与 Hook，只设置 fan、mode=curve、enabled=true 以及 curve。草稿内的 enabled 只描述应用后的状态。将候选 JSON 通过 stdin 传给 rules preview，也可用 --file 指定临时文件。示意命令中的 REV 指读取时的 data.revision。

~~~sh
agenticfan rules preview --stdin --recording latest
agenticfan rules propose --stdin --recording latest --if-revision REV
agenticfan rules proposal
~~~

未分享记录就省略 --recording，或传同一环境、相同温度来源的 agent analyze JSON 文件。预览检查所选风扇和所有节点的范围、当前测点可用性。重放以观测转速起步，按同一段温度和时间计算预计请求，不预测苹果的自动策略、实际噪声和降温效果。

propose 仅写一份待审草稿。打开“曲线草稿”，必要时点“刷新”。确认前核对风扇、来源、节点、每秒变化和当前策略。确认后原阈值规则与脚本在曲线模式下停用，关闭窗口仍持续调速。首次控扇可能需要允许后台服务。App 未运行、配置已变化或权限未就绪时先解决提示，再确认，勿降级成无检查写入。

只有明确授权具体方案时，Agent 才可代为执行 rules apply --checked --stdin --if-revision REV --wait 8。用户已在界面应用就不要重复写。核对 saved、loaded、rules status 的修订与新鲜反馈，区分曲线目标、平滑请求和同次采样的已下发与实际转速。已保存不等于生效。

## 撤销和交还系统

“调整记录”保留最近十次通过策略命令或 App 保存的配置变化。只允许撤销当前仍匹配的最后一次，不覆盖其他编辑。恢复先前已启用的控制会重新调速。恢复带 Hook 的阈值规则可能执行当前脚本，应先核实脚本并另行确认；历史不保存脚本内容。

Agent 先读 rules history 并核对 can_undo、最新条目的 id 和当前 revision。获得授权后执行 rules undo --entry ID --if-revision REV --wait 8。恢复已启用的策略另需 --confirm-active，重新启用阈值脚本还需 --confirm-hook。不要自动添加这两个确认选项。若只想停止当前策略，在菜单栏点“恢复系统自动”，核实自动状态和风扇模式，保留已保存节点。

记录存放在本机规则文件旁。后缀 .analysis.json 为手动分享的最近一份负载，.proposal.json 为最近提交的草稿与选中风扇的可选回放，.history.json 为最近十次调整前的策略配置。退出 App 后可移除这些附属文件；移除历史后不能撤销。不会上传到 AgenticFan 服务器；外部客户端如何处理对话和工具结果取决于用户所选客户端与服务。

## 界面示例

以下是开发版的模拟数据。负载分析显示温度和每把风扇的读数，草稿将同一段记录与预计请求对照，撤销后可在调整记录中复核。

![负载分析](images/agent-analysis.png)
![曲线草稿](images/agent-draft.png)
![撤销后的调整记录](images/agent-undo.png)

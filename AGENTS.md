# 协作约定

- 只用 Windows PowerShell 5.1 和 .NET Framework 自带的东西，不引入外部依赖。
- `.ps1` 文件保存为带 BOM 的 UTF-8，否则 PowerShell 5.1 会把中文读乱。
- hook 只写 spool，不调用 Slack；Slack、状态文件、打字都只在 `listener.ps1` 一个进程里做。
- JSON 用 `ConvertFrom-JsonDict` / `ConvertTo-JsonText`（JavaScriptSerializer），不用 `ConvertFrom-Json`；字典取值用 `Get-Dict`。
- 不要用 `$input`、`$host`、`$args` 这类 PowerShell 自动变量名。
- 要存进字典或列表的值不要用 `$( )` 包：它会把单元素数组拆成标量。序列化统一走 `ConvertTo-JsonText`，它会拆掉 PowerShell 的 PSObject 包装（`-is [psobject]` 对任何对象都为真，不能用来判断）。
- Slack 的读取类方法（`chat.getPermalink`、`conversations.*`）不接受 JSON 请求体，加进 `lib\slack.ps1` 的 `$FormMethods`。
- 提交前跑 `tools\check.ps1`（解析所有 `.ps1`、检查 BOM），CI 跑的是同一个脚本。
- 测试打字时用临时测试会话，不用正在干活的会话。token、`.env`、运行数据不进仓库。
- PowerShell 变量名不分大小写：$json 会覆盖公共库的 $Json，别用和库里变量同名的名字。
- 读磁盘上的事件、待答文件时要校验必需字段，坏文件跳过，不能让主循环每轮出错。
- 往会话打字前必须确认它没有开着的弹窗（Test-CannotType），否则文字会打进弹窗。
- 空的 `List[object]` 和数组用 `+` 拼接会报“参数类型不匹配”，主循环里每轮都会出错。要合并就分开遍历。
- 桌面应用的会话元数据（`Get-DesktopSessions`）是未公开格式，字段缺失要跳过，整体读不到时要有退路（用 state 里 hook 记下的会话）。
- 改了主循环里会跑的函数，先用只加载函数、把 Slack 调用换成打印的脚本干跑一遍（AST 取 `FunctionDefinitionAst` 再 dot-source），不要直接重启 listener 试错。
- 监听程序只通过计划任务 `claude-slack-bridge` 运行（`conhost.exe --headless` 托管，没有窗口）。默认终端是 Windows Terminal 时直接起 powershell 会变成可见窗口，`-WindowStyle Hidden` 无效，关窗口就停了。改完代码重启：结束 `run-listener.ps1` 和 `listener.ps1` 两个进程，再 `Start-ScheduledTask claude-slack-bridge`，最后看 `listener.log` 有没有“Socket Mode 已连接”。

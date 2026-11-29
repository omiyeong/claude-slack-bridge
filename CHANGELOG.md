# 更新记录

格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [0.2.0] - 2026-11-29

改为从 Slack 端主动连接会话。

### 新增

- Slack 斜杠命令 `/claude`：按项目分组列出桌面应用里所有没归档的会话，选一个就连接，新开 thread 并带上最近 5 条消息。会话列表读桌面应用自己的元数据，读不到时退回到触发过 hook 的会话。
- 连接的会话跑完后静默 1 小时自动断开（`CONNECT_IDLE_SECONDS`），thread 里提示；在断开的 thread 里回复会重新连上。

### 变更

- 只有连接着的会话才往 Slack 发停下、选择题和授权；去掉“离开电脑自动推送”和 `AWAY_AFTER_SECONDS`。
- 桌面端 `/slack` 改为连接这个会话，同样会自动断开，不再永久跟随。
- 私信里发 `列表` 改为弹出和 `/claude` 一样的会话选择菜单。

### 升级

Slack 应用要换成新的 `manifest.yml` 并重新安装（新增 `commands` 权限），`/claude` 才能用。

## [0.1.0] - 2026-11-27

第一个公开版本。

### 新增

- 离开电脑一段时间后，会话停下、选择题、授权请求发到 Slack 私信，每个会话一个 thread。
- 在 thread 里回复，文字打回电脑上同一个会话；会话在跑时排队，送达后标 ✅。
- 选择题（单选、多选、自己填）和工具授权在 Slack 里用按钮作答，9 分钟没答交回桌面弹窗。
- `/slack` 命令：新开 thread，发最近 5 条消息，之后这个会话停下都发到 Slack。
- 私信里发 `列表` 查看所有在等你的会话。
- thread 标题为 `项目.会话名`，worktree 归到所在仓库。
- 计划任务用无头 `conhost` 后台运行，退出后自动重启。
- 打字前确认没有在用键鼠、会话没有开着的弹窗。

[0.2.0]: https://github.com/omiyeong/claude-slack-bridge/releases/tag/v0.2.0
[0.1.0]: https://github.com/omiyeong/claude-slack-bridge/releases/tag/v0.1.0

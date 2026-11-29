# 常驻监听程序：唯一持有 Slack 连接的进程。
# 你在 Slack 里用 /claude 选一个桌面会话“连接”，之后它的停下、选择题、授权发到私信 thread；
# 你在 thread 里的回复打回会话。会话跑完后静默超过 CONNECT_IDLE_SECONDS 自动断开。
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
. (Join-Path $PSScriptRoot 'lib\slack.ps1')

$script:Cfg = Read-BridgeEnv
$Owner = $Cfg.OWNER_USER_ID
$InjectIdle = [int]$Cfg.INJECT_IDLE_SECONDS
$ConnectIdle = [int]$Cfg.CONNECT_IDLE_SECONDS
$VerifySeconds = 15            # 超过它还没看到，多半是会话在跑、消息在桌面应用里排队
$QueuedGiveUpSeconds = 1800    # 排队的消息要到这一轮结束才写进会话记录

$StatusEmoji = @{ connected = 'link'; running = 'arrow_forward'; stop = 'large_green_circle'; ask = 'large_blue_circle'; perm = 'large_orange_circle'; notify = 'large_yellow_circle'; handled = 'white_circle'; timeout = 'red_circle' }
$StatusText = @{ connected = '已连接'; running = '已收到回复，进行中'; stop = '已停下'; ask = '等你选择'; perm = '等你授权'; notify = '等你输入'; handled = '已在电脑上处理'; timeout = '超时，请到电脑上处理' }

# ---------- 状态 ----------

function Read-State {
    if (Test-Path $script:StateFile) { $s = ConvertFrom-JsonDict (Read-TextFile $script:StateFile) }
    else { $s = New-Object 'System.Collections.Generic.Dictionary[string,object]' }
    if (-not $s.ContainsKey('sessions')) { $s['sessions'] = New-Object 'System.Collections.Generic.Dictionary[string,object]' }
    return $s
}
function Save-State { Write-TextFileAtomic $script:StateFile (ConvertTo-JsonText $script:State) }

$script:State = Read-State
$script:Pending = @{}          # request_id -> @{ req; ts; sel; host }
$script:InjectQueue = New-Object 'System.Collections.Generic.List[object]'
$script:InjectJob = $null      # 正在打字的子进程
$script:Verifying = @()        # 打完字等 transcript 确认的回复
$script:SeenEvents = New-Object System.Collections.Generic.List[string]
$script:NextConnectionCheck = Get-Date

# 只有连接着的会话才往 Slack 发
function Test-Connected($S) { return [bool](Get-Dict $S 'connected' $false) }

# 你在 Slack 里的每次操作都算动静，断开计时从最后一次动静重新算
function Set-Touched($S) { $S['touched_at'] = Get-UnixNow }

function Get-Project([string]$Cwd) {
    # 没选文件夹的会话在临时工作区里，不算项目；worktree 算它所在的仓库
    if (-not $Cwd -or $Cwd -match '[\\/]scratch-workspaces[\\/]') { return '' }
    $m = [regex]::Match($Cwd, '^(.+?)[\\/](?:\.claude[\\/]worktrees|\.worktrees)[\\/]')
    if ($m.Success) { $Cwd = $m.Groups[1].Value }
    return Split-Path $Cwd -Leaf
}

function Get-SessionName($S) {
    $name = Get-Project (Get-Dict $S 'cwd')
    $title = Get-Dict $S 'title' ''
    if ($name -and $title) { return "$name.$title" }
    if ($title) { return $title }
    if ($name) { return $name }
    return '未命名会话'
}

function Get-SessionByThread([string]$ThreadTs) {
    foreach ($kv in $script:State.sessions.GetEnumerator()) {
        if ((Get-Dict $kv.Value 'thread_ts') -eq $ThreadTs -or @(Get-Dict $kv.Value 'old_threads' @()) -contains $ThreadTs) { return @{ host = $kv.Key; s = $kv.Value } }
    }
    return $null
}

function Update-SessionInfo($Ev) {
    $host_ = $Ev.host_id
    if (-not $script:State.sessions.ContainsKey($host_)) {
        $script:State.sessions[$host_] = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    }
    $s = $script:State.sessions[$host_]
    foreach ($k in @('cli_id', 'cwd', 'transcript')) { if (Get-Dict $Ev $k) { $s[$k] = $Ev[$k] } }
    if (Get-Dict $Ev 'title') { $s['title'] = $Ev.title }
    return $s
}

function Get-ParentText($S, [string]$Status) {
    return "*$(Get-SessionName $S)*`n$($StatusText[$Status]) · $(Get-Date -Format 'HH:mm')"
}

function Get-LatestTopTs {
    $h = Invoke-SlackApi 'conversations.history' @{ channel = $script:State.dm; limit = '1' }
    $m = @(Get-Dict $h 'messages' @())
    if ($m.Count) { return [string](Get-Dict $m[0] 'ts') } else { return '' }
}

function Confirm-Thread($S, [switch]$New) {
    # 要往会话 thread 里发东西前调用：保证这个会话的 thread 在私信最下面。
    # Slack 的 thread 不会因为有新回复而下移，所以不在最下面时就新开一个 thread，旧的标成“已移到下方”。
    # -New：不管在不在最下面都新开
    $old = [string](Get-Dict $S 'thread_ts' '')
    if ($old) {
        if (-not $New) { try { if ((Get-LatestTopTs) -eq $old) { return } } catch { return } }
        $st = Get-Dict $S 'status'
        try {
            Invoke-SlackApi 'chat.update' @{ channel = $script:State.dm; ts = $old; text = "$((Get-ParentText $S $st).Split("`n")[0])`n已移到下方" } | Out-Null
            if ($st -and $StatusEmoji.ContainsKey($st)) { Set-SlackReaction $script:State.dm $old $StatusEmoji[$st] -Remove }
        } catch { Write-Log 'listener' "标记旧 thread 失败：$($_.Exception.Message)" }
        # 旧 thread 里回复仍然送到这个会话
        $S['old_threads'] = @(@(Get-Dict $S 'old_threads' @()) + $old | Select-Object -Last 20)
    }
    $r = Invoke-SlackApi 'chat.postMessage' @{ channel = $script:State.dm; text = (Get-ParentText $S 'stop') }
    $S['thread_ts'] = Get-Dict $r 'ts'
    # 状态表情要重新加到新开头消息上
    $S['status'] = $null
    Save-State
}

function Set-SessionStatus($S, [string]$Status) {
    $old = Get-Dict $S 'status'
    $S['status'] = $Status
    Save-State
    if (-not (Get-Dict $S 'thread_ts')) { return }
    try { Invoke-SlackApi 'chat.update' @{ channel = $script:State.dm; ts = $S.thread_ts; text = (Get-ParentText $S $Status) } | Out-Null }
    catch { Write-Log 'listener' "更新开头消息失败：$($_.Exception.Message)" }
    if ($old -and $old -ne $Status -and $StatusEmoji.ContainsKey($old)) { Set-SlackReaction $script:State.dm $S.thread_ts $StatusEmoji[$old] -Remove }
    Set-SlackReaction $script:State.dm $S.thread_ts $StatusEmoji[$Status]
}

function Send-Thread($S, [string]$Text) { Send-SlackMarkdown $script:State.dm $S.thread_ts $Text | Out-Null }

# ---------- hook 事件 ----------

function Test-OpenQuestion([string]$HostId) {
    foreach ($f in @(Get-ChildItem $script:PendingDir -Filter '*.json' | Where-Object { $_.Name -notlike 'inject-*' })) {
        if (Test-Path (Join-Path $script:PendingDir "$($f.BaseName).closed")) { continue }
        try { $req = ConvertFrom-JsonDict (Read-TextFile $f.FullName) } catch { continue }
        if ((Get-Dict $req 'host_id') -eq $HostId -and (Test-ProcessAlive ([int](Get-Dict $req 'pid' 0)))) { return $true }
    }
    return $false
}

function Invoke-SpoolEvents {
    foreach ($f in @(Get-ChildItem $script:SpoolDir -Filter '*.json' | Sort-Object Name)) {
        try { $ev = ConvertFrom-JsonDict (Read-TextFile $f.FullName) } catch { Write-Log 'listener' "坏事件文件 $($f.Name)"; Remove-Item $f.FullName -Force; continue }
        Remove-Item $f.FullName -Force
        $s = Update-SessionInfo $ev
        switch ($ev.kind) {
            { $_ -in 'stop', 'notify' } {
                # Notification 只是兜底：已经在等选择/授权，或刚推过“已停下”时不再重复
                if ($ev.kind -eq 'notify' -and ((Test-OpenQuestion $ev.host_id) -or (Get-Dict $s 'status') -eq 'stop')) { Save-State; break }
                if (Test-Connected $s) {
                    Confirm-Thread $s
                    $body = Get-Dict $ev 'body' ''
                    if ($ev.kind -eq 'notify' -and -not $body) { $body = '会话在等你输入' }
                    Send-Thread $s $body
                    Set-SessionStatus $s $ev.kind
                } else {
                    Set-SessionStatus $s $ev.kind
                }
            }
            'connect' { Connect-Session $ev.host_id }   # 桌面端输入了 /slack
            # ask / perm 由 Update-Pending 从 pending 目录接手，这里只更新会话信息
        }
    }
}

# ---------- 连接和断开 ----------

function Connect-Session([string]$HostId) {
    # 新开 thread，发最近 5 条消息；之后这个会话的停下、选择题、授权都发到这里
    if (-not $script:State.sessions.ContainsKey($HostId)) {
        $script:State.sessions[$HostId] = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    }
    $s = $script:State.sessions[$HostId]
    # 没触发过 hook 的会话，用桌面应用的元数据补齐
    $info = $null
    foreach ($x in @(Get-DesktopSessions)) { if ($x.host -eq $HostId) { $info = $x; break } }
    if ($info) {
        if ($info.title) { $s['title'] = $info.title }
        if (-not (Get-Dict $s 'cwd') -and $info.cwd) { $s['cwd'] = $info.cwd }
        if (-not (Get-Dict $s 'cli_id') -and $info.cli_id) { $s['cli_id'] = $info.cli_id }
        $tr = [string](Get-Dict $s 'transcript' '')
        if ((-not $tr -or -not (Test-Path -LiteralPath $tr)) -and $info.cli_id) { $s['transcript'] = Find-Transcript $info.cli_id }
    }
    $s['connected'] = $true
    Set-Touched $s
    Confirm-Thread $s -New
    $recent = @(Get-RecentMessages (Get-Dict $s 'transcript' '') 5)
    if (-not $recent.Count) { Send-Thread $s '（还没有消息）' }
    foreach ($m in $recent) {
        $who = if ($m.role -eq 'user') { '你' } else { 'Claude' }
        Send-Thread $s "**$who**`n`n$($m.text)"
    }
    Set-SessionStatus $s 'connected'
    Write-Log 'listener' "连接会话 $(Get-SessionName $s)"
}

function Test-ReplyInFlight([string]$HostId) {
    # 分开遍历：空 List 和数组用 + 拼接会报“参数类型不匹配”
    foreach ($i in $script:InjectQueue) { if ($i.host -eq $HostId) { return $true } }
    foreach ($i in @($script:Verifying)) { if ($i.host -eq $HostId) { return $true } }
    return [bool]($script:InjectJob -and $script:InjectJob.item.host -eq $HostId)
}

function Update-Connections {
    # 会话跑完、开始静默后才计时：transcript 还在写就说明还在跑
    if ((Get-Date) -lt $script:NextConnectionCheck) { return }
    $script:NextConnectionCheck = (Get-Date).AddSeconds(15)
    $now = Get-UnixNow
    foreach ($kv in @($script:State.sessions.GetEnumerator())) {
        $s = $kv.Value
        if (-not (Test-Connected $s)) { continue }
        $last = [long](Get-Dict $s 'touched_at' 0)
        $tr = [string](Get-Dict $s 'transcript' '')
        if ($tr -and (Test-Path -LiteralPath $tr)) {
            $last = [Math]::Max($last, ([DateTimeOffset](Get-Item -LiteralPath $tr).LastWriteTimeUtc).ToUnixTimeSeconds())
        }
        if ($now - $last -lt $ConnectIdle -or (Test-OpenQuestion $kv.Key) -or (Test-ReplyInFlight $kv.Key)) { continue }
        $s['connected'] = $false
        Save-State
        Write-Log 'listener' "断开会话 $(Get-SessionName $s)"
        if (Get-Dict $s 'thread_ts') {
            try { Send-Thread $s "已断开：$([int]($ConnectIdle / 60)) 分钟没有动静。在这里回复会重新连上。" }
            catch { Write-Log 'listener' "发断开提示失败：$($_.Exception.Message)" }
        }
    }
}

function Format-Ago([long]$Ms) {
    if ($Ms -le 0) { return '' }
    $sec = (Get-UnixNow) - [long][Math]::Floor($Ms / 1000)
    if ($sec -lt 3600) { return "$([Math]::Max(1, [Math]::Floor($sec / 60))) 分钟前" }
    if ($sec -lt 86400) { return "$([Math]::Floor($sec / 3600)) 小时前" }
    return "$([Math]::Floor($sec / 86400)) 天前"
}

function Get-Cut([string]$Text, [int]$Max) {
    if ($Text.Length -le $Max) { return $Text } else { return $Text.Substring(0, $Max - 1) + '…' }
}

function Send-SessionPicker {
    # /claude：按项目分组列出桌面会话，选一个就连接
    $all = @(Get-DesktopSessions)
    if (-not $all.Count) {
        # 读不到桌面应用的元数据（比如应用升级改了格式），退回到 hook 记下的会话
        $all = @(foreach ($kv in $script:State.sessions.GetEnumerator()) {
                $tr = [string](Get-Dict $kv.Value 'transcript' '')
                if (-not $tr -or -not (Test-Path -LiteralPath $tr)) { continue }
                @{ host = $kv.Key; cwd = [string](Get-Dict $kv.Value 'cwd' ''); title = [string](Get-Dict $kv.Value 'title' '')
                    active = ([DateTimeOffset](Get-Item -LiteralPath $tr).LastWriteTimeUtc).ToUnixTimeMilliseconds() }
            })
    }
    # Slack 下拉菜单最多 100 项
    $all = @($all | Sort-Object { $_.active } -Descending | Select-Object -First 100)
    if (-not $all.Count) {
        Invoke-SlackApi 'chat.postMessage' @{ channel = $script:State.dm; text = '没有找到桌面会话' } | Out-Null
        return
    }
    # 组按最近活跃的会话排序：插入顺序就是活跃顺序
    $groups = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($x in $all) {
        $project = Get-Project $x.cwd
        if (-not $project) { $project = '未选文件夹' }
        if (-not $groups.Contains($project)) { $groups[$project] = New-Object 'System.Collections.Generic.List[object]' }
        $title = if ($x.title) { $x.title } else { '未命名会话' }
        $tail = @(Format-Ago $x.active)
        if (Test-Connected (Get-Dict $script:State.sessions $x.host)) { $tail += '已连接' }
        $tail = @($tail | Where-Object { $_ })
        $suffix = if ($tail.Count) { ' · ' + ($tail -join ' · ') } else { '' }
        # 选项文字上限 75 字符，截标题，保留后缀
        $label = (Get-Cut $title ([Math]::Max(10, 75 - $suffix.Length))) + $suffix
        $groups[$project].Add(@{ text = @{ type = 'plain_text'; text = $label }; value = $x.host })
    }
    $optionGroups = @(foreach ($k in $groups.Keys) { @{ label = @{ type = 'plain_text'; text = (Get-Cut $k 75) }; options = $groups[$k].ToArray() } })
    $select = @{ type = 'static_select'; action_id = 'pick'; placeholder = @{ type = 'plain_text'; text = '选择会话' }; option_groups = $optionGroups }
    Invoke-SlackApi 'chat.postMessage' @{ channel = $script:State.dm; text = '选择会话'; blocks = @(@{ type = 'actions'; elements = @($select) }) } | Out-Null
}

# ---------- 选择题和授权 ----------

function Get-AskBlocks($P) {
    $req = $P.req; $id = $req.id
    $blocks = @()
    $qs = @($req.questions)
    for ($i = 0; $i -lt $qs.Count; $i++) {
        $q = $qs[$i]
        $multi = [bool](Get-Dict $q 'multiSelect' $false)
        $lines = @("*问题$($i + 1)：$($q.question)*$(if ($multi) { ' （可多选）' })")
        $opts = @($q.options)
        foreach ($o in $opts) { $d = Get-Dict $o 'description' ''; $lines += "• $($o.label)$(if ($d) { " —— $d" })" }
        $blocks += @{ type = 'section'; text = @{ type = 'mrkdwn'; text = ($lines -join "`n") } }
        if ($multi) {
            $boxes = @(); for ($j = 0; $j -lt $opts.Count; $j++) { $boxes += @{ text = @{ type = 'plain_text'; text = [string]$opts[$j].label }; value = [string]$j } }
            $el = @{ type = 'checkboxes'; action_id = "chk|$id|$i"; options = $boxes }
            # 重画消息时带回已勾选的项；block_id 固定，Slack 才不会当成新控件
            if ($P.checks.ContainsKey($i) -and @($P.checks[$i]).Count) { $el.initial_options = @(foreach ($j in @($P.checks[$i])) { $boxes[$j] }) }
            $blocks += @{ type = 'actions'; block_id = "chkb|$id|$i"; elements = @($el) }
        } else {
            $btns = @()
            for ($j = 0; $j -lt $opts.Count; $j++) {
                $label = [string]$opts[$j].label; if ($label.Length -gt 70) { $label = $label.Substring(0, 70) + '…' }
                $b = @{ type = 'button'; action_id = "sel|$id|$i|$j"; value = [string]$j; text = @{ type = 'plain_text'; text = $label } }
                if ($P.sel.ContainsKey($i) -and $P.sel[$i] -eq $j) { $b.style = 'primary' }
                $btns += $b
            }
            $blocks += @{ type = 'actions'; elements = $btns }
        }
        # 对应电脑弹窗里的 Other：自己写答案，回车即发送
        $field = @{ type = 'plain_text_input'; action_id = "txt|$id|$i"; placeholder = @{ type = 'plain_text'; text = '都不合适就直接写，回车发送' } }
        if ($P.custom.ContainsKey($i)) { $field.initial_value = [string]$P.custom[$i] }
        # 改点按钮后要清掉输入框：换一个 block_id 让 Slack 丢弃旧内容
        $rev = if ($P.rev.ContainsKey($i)) { $P.rev[$i] } else { 0 }
        $blocks += @{ type = 'input'; dispatch_action = $true; optional = $true; block_id = "txtb|$id|$i|$rev"
            label = @{ type = 'plain_text'; text = '其他' }; element = $field }
    }
    $single = ($qs.Count -eq 1 -and -not [bool](Get-Dict $qs[0] 'multiSelect' $false))
    if (-not $single) {
        $blocks += @{ type = 'actions'; elements = @(@{ type = 'button'; action_id = "sub|$id"; style = 'primary'; text = @{ type = 'plain_text'; text = '提交' } }) }
    }
    return $blocks
}

function Get-PermBlocks($P) {
    $req = $P.req
    return @(
        @{ type = 'section'; text = @{ type = 'mrkdwn'; text = "*工具* $($req.tool)`n``````$($req.detail)``````" } },
        @{ type = 'actions'; elements = @(
                @{ type = 'button'; action_id = "perm|$($req.id)|allow"; style = 'primary'; text = @{ type = 'plain_text'; text = '允许' } },
                @{ type = 'button'; action_id = "perm|$($req.id)|deny"; style = 'danger'; text = @{ type = 'plain_text'; text = '拒绝' } }) }
    )
}

function Close-PendingMessage($P, [string]$Text) {
    if (-not $P.ts) { return }
    try { Invoke-SlackApi 'chat.update' @{ channel = $script:State.dm; ts = $P.ts; text = $Text; blocks = @(@{ type = 'section'; text = @{ type = 'mrkdwn'; text = $Text } }) } | Out-Null }
    catch { Write-Log 'listener' "关闭选择消息失败：$($_.Exception.Message)" }
}

function Test-ProcessAlive([int]$ProcessId) { return [bool](Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) }

function Sync-PendingFiles {
    # 以 pending 目录为准：监听重启后，正在等的问题也能重新接上
    foreach ($f in @(Get-ChildItem $script:PendingDir -Filter '*.json' | Where-Object { $_.Name -notlike 'inject-*' })) {
        $id = $f.BaseName
        if ($script:Pending.ContainsKey($id) -or (Test-Path (Join-Path $script:PendingDir "$id.closed"))) { continue }
        try { $req = ConvertFrom-JsonDict (Read-TextFile $f.FullName) } catch { continue }
        # 空文件或缺字段的待答文件不能进队列，否则主循环每一轮都出错
        if (-not (Get-Dict $req 'host_id') -or -not (Get-Dict $req 'kind')) { continue }
        $posted = Join-Path $script:PendingDir "$id.posted"
        $ts = if (Test-Path $posted) { (Read-TextFile $posted).Trim() } else { $null }
        $script:Pending[$id] = @{ req = $req; ts = $ts; sel = @{}; custom = @{}; checks = @{}; rev = @{}; host = (Get-Dict $req 'host_id') }
        Write-Log 'listener' "待答问题 $id（$(Get-Dict $req 'kind')）"
    }
}

function Test-StaleDialog($S) {
    # 超时后桌面弹窗还开着；会话记录在那之后出现用户侧记录（作答结果或新消息）就说明已处理
    $at = Get-Dict $S 'blocked_at'
    if ($null -eq $at -or [long]$at -lt 0) { return $false }
    $tr = [string](Get-Dict $S 'transcript' '')
    if (-not $tr -or -not (Test-Path -LiteralPath $tr)) { return $false }
    $len = (Get-Item -LiteralPath $tr).Length
    if ($len -gt [long]$at) {
        foreach ($line in (Get-TranscriptLines $tr ($len - [long]$at + 1))) {
            if ($line.Contains('"type":"user"')) { $S.Remove('blocked_at') | Out-Null; Save-State; return $false }
        }
    }
    return $true
}

function Test-CannotType([string]$HostId) {
    return (Test-OpenQuestion $HostId) -or (Test-StaleDialog $script:State.sessions[$HostId])
}

function Update-Pending {
    Sync-PendingFiles
    foreach ($id in @($script:Pending.Keys)) {
        $p = $script:Pending[$id]
        $base = Join-Path $script:PendingDir $id
        $s = $script:State.sessions[$p.host]
        $closed = if (Test-Path "$base.closed") { Read-TextFile "$base.closed" } elseif (-not (Test-ProcessAlive ([int]$p.req.pid))) { 'gone' } else { $null }
        if ($closed) {
            switch ($closed) {
                'answered' { }   # 点击时已经写好“已选择 / 已拒绝”，不要覆盖
                'terminal' { Close-PendingMessage $p '已在电脑上处理'; if ($p.ts) { Set-SessionStatus $s 'handled' } }
                default {
                    Close-PendingMessage $p '已超时，回到电脑上的弹窗处理'
                    # 弹窗还开着：处理完之前不能往这个会话打字
                    if ($s) {
                        $s['blocked_at'] = [long](Get-Dict $p.req 'offset' -1); Save-State
                        if ($p.ts) { Set-SessionStatus $s 'timeout' }
                    }
                }
            }
            foreach ($suffix in @('json', 'answer', 'closed', 'posted')) { Remove-Item "$base.$suffix" -Force -ErrorAction SilentlyContinue }
            $script:Pending.Remove($id)
            continue
        }
        if (-not $p.ts -and (Test-Connected $s)) {
            # 连接着的会话才发到 Slack；没连接的就在电脑上答
            Confirm-Thread $s
            $blocks = if ($p.req.kind -eq 'ask') { Get-AskBlocks $p } else { Get-PermBlocks $p }
            $r = Invoke-SlackApi 'chat.postMessage' @{ channel = $script:State.dm; thread_ts = $s.thread_ts; text = $StatusText[$p.req.kind]; blocks = $blocks }
            $p.ts = Get-Dict $r 'ts'
            Write-TextFileAtomic "$base.posted" $p.ts
            Write-Log 'listener' "已发选择消息 $id"
            Set-SessionStatus $s $p.req.kind
        }
    }
}

function Write-Answer([string]$Id, $Answer) {
    Write-TextFileAtomic (Join-Path $script:PendingDir "$Id.answer") (ConvertTo-JsonText $Answer)
}

function Invoke-BlockAction($Payload) {
    if ((Get-Dict (Get-Dict $Payload 'user') 'id') -ne $Owner) { return }
    $action = @(Get-Dict $Payload 'actions' @())[0]
    if ((Get-Dict $action 'action_id') -eq 'pick') {
        $picked = [string](Get-Dict (Get-Dict $action 'selected_option') 'value' '')
        if ($picked) { Connect-Session $picked }
        return
    }
    $parts = ([string](Get-Dict $action 'action_id' '')).Split('|')
    $id = $parts[1]
    if (-not $script:Pending.ContainsKey($id)) {
        $msg = Get-Dict $Payload 'message'
        Close-PendingMessage @{ ts = (Get-Dict $msg 'ts') } '该请求已结束，操作不再生效'
        return
    }
    $p = $script:Pending[$id]
    $s = $script:State.sessions[$p.host]
    if ($s) { Set-Touched $s }
    Save-FormState $p $Payload
    switch ($parts[0]) {
        'perm' {
            Write-Answer $id @{ behavior = $parts[2] }
            Close-PendingMessage $p "已$(if ($parts[2] -eq 'allow') { '允许' } else { '拒绝' })"
            Set-SessionStatus $s 'running'
        }
        'chk' { }   # 勾选状态已由 Save-FormState 记下
        'txt' {
            $i = [int]$parts[2]
            $val = ([string](Get-Dict $action 'value' '')).Trim()
            if ($val) { $p.custom[$i] = $val; $p.sel.Remove($i) } else { $p.custom.Remove($i) }
            if (@($p.req.questions).Count -eq 1) { Submit-Ask $p $Payload }
            else { Invoke-SlackApi 'chat.update' @{ channel = $script:State.dm; ts = $p.ts; text = '等你选择'; blocks = (Get-AskBlocks $p) } | Out-Null }
        }
        'sel' {
            $i = [int]$parts[2]
            $p.sel[$i] = [int]$parts[3]
            $p.custom.Remove($i)
            $p.rev[$i] = 1 + $(if ($p.rev.ContainsKey($i)) { $p.rev[$i] } else { 0 })
            if (@($p.req.questions).Count -eq 1) { Submit-Ask $p $Payload }
            else { Invoke-SlackApi 'chat.update' @{ channel = $script:State.dm; ts = $p.ts; text = '等你选择'; blocks = (Get-AskBlocks $p) } | Out-Null }
        }
        'sub' { Submit-Ask $p $Payload }
    }
}

function Save-FormState($P, $Payload) {
    # 把当前勾选和输入框内容记下来：重画消息和提交都用它
    $values = Get-Dict (Get-Dict $Payload 'state') 'values'
    if ($null -eq $values) { return }
    foreach ($blk in @($values.Values)) {
        foreach ($key in @($blk.Keys)) {
            $k = $key.Split('|')
            if ($k.Count -lt 3 -or $k[1] -ne $P.req.id) { continue }
            $el = $blk[$key]; $i = [int]$k[2]
            if ($k[0] -eq 'chk') {
                $P.checks[$i] = @(foreach ($o in @(Get-Dict $el 'selected_options' @())) { [int]$o.value })
            } elseif ($k[0] -eq 'txt') {
                $typed = ([string](Get-Dict $el 'value' '')).Trim()
                if ($typed) { $P.custom[$i] = $typed; $P.sel.Remove($i) } else { $P.custom.Remove($i) }
            }
        }
    }
}

function Submit-Ask($P, $Payload) {
    $qs = @($P.req.questions)
    $answers = @{}; $missing = @(); $summary = @()
    for ($i = 0; $i -lt $qs.Count; $i++) {
        $q = $qs[$i]; $opts = @($q.options)
        $answer = ''
        if ([bool](Get-Dict $q 'multiSelect' $false)) {
            $picked = @()
            if ($P.checks.ContainsKey($i)) { foreach ($j in @($P.checks[$i])) { $picked += [string]$opts[$j].label } }
            if ($P.custom.ContainsKey($i)) { $picked += $P.custom[$i] }
            $answer = $picked -join ', '
        } elseif ($P.custom.ContainsKey($i)) {
            $answer = $P.custom[$i]
        } elseif ($P.sel.ContainsKey($i)) {
            $answer = [string]$opts[$P.sel[$i]].label
        }
        if ($answer) { $answers[[string]$q.question] = $answer; $summary += "• $($q.question) → *$answer*" } else { $missing += $i + 1 }
    }

    if ($missing.Count) {
        Invoke-SlackApi 'chat.postMessage' @{ channel = $script:State.dm; thread_ts = $script:State.sessions[$P.host].thread_ts; text = "问题 $($missing -join '、') 还没选" } | Out-Null
        return
    }
    Write-Answer $P.req.id @{ answers = $answers }
    Close-PendingMessage $P "已选择`n$($summary -join "`n")"
    Set-SessionStatus $script:State.sessions[$P.host] 'running'
}

# ---------- 回复打回会话 ----------

function ConvertFrom-SlackText([string]$Text) {
    # Slack 把链接包成 <url> 或 <url|显示文字>；正文里真正的尖括号是 &lt; &gt;，不会被误伤
    $Text = [regex]::Replace($Text, '<((?:https?|mailto|tel):[^|>]+)(?:\|([^>]*))?>', {
            param($m)
            $url = $m.Groups[1].Value -replace '^(mailto|tel):', ''
            $label = $m.Groups[2].Value
            if (-not $label -or $url.Contains($label)) { $url } else { "$label ($url)" }
        })
    return $Text.Replace('&lt;', '<').Replace('&gt;', '>').Replace('&amp;', '&')
}

function Invoke-MessageEvent($Ev) {
    if ((Get-Dict $Ev 'type') -ne 'message' -or (Get-Dict $Ev 'subtype') -or (Get-Dict $Ev 'bot_id')) { return }
    if ((Get-Dict $Ev 'user') -ne $Owner -or (Get-Dict $Ev 'channel') -ne $script:State.dm) { return }
    $text = ConvertFrom-SlackText ([string](Get-Dict $Ev 'text' '')).Trim()
    $threadTs = Get-Dict $Ev 'thread_ts'
    if (-not $threadTs) {
        if ($text -eq '列表') { Send-SessionPicker } else {
            Invoke-SlackApi 'chat.postMessage' @{ channel = $script:State.dm; text = '发 /claude 选一个会话接过来；回复请发在会话的 thread 里。' } | Out-Null
        }
        return
    }
    $found = Get-SessionByThread $threadTs
    if (-not $found -or -not $text) { return }
    if (Test-CannotType $found.host) {
        $hint = if (Test-OpenQuestion $found.host) { '请先点上面的按钮，或到电脑上处理。' } else { '按钮已超时，请到电脑上处理。' }
        Invoke-SlackApi 'chat.postMessage' @{ channel = $script:State.dm; thread_ts = $threadTs; text = "没发送：这个会话有没处理的弹窗，现在打字会打进弹窗。$hint" } | Out-Null
        return
    }
    # 在 thread 里回复就是连接着的：断开过的也重新连上
    $found.s['connected'] = $true
    Set-Touched $found.s
    Save-State
    Set-SlackReaction $script:State.dm $Ev.ts 'eyes'
    $script:InjectQueue.Add(@{ host = $found.host; text = $text; ts = $Ev.ts; thread = $threadTs })
}

function Complete-Reply($Item, [bool]$Ok, [string]$Reason) {
    Set-SlackReaction $script:State.dm $Item.ts 'eyes' -Remove
    if ($Item.ContainsKey('waiting') -and $Item.waiting) { Set-SlackReaction $script:State.dm $Item.ts 'hourglass_flowing_sand' -Remove }
    if ($Ok) {
        Set-SlackReaction $script:State.dm $Item.ts 'white_check_mark'
        Set-SessionStatus $script:State.sessions[$Item.host] 'running'
    } else {
        Set-SlackReaction $script:State.dm $Item.ts 'warning'
        Invoke-SlackApi 'chat.postMessage' @{ channel = $script:State.dm; thread_ts = $Item.thread; text = "没送达：$Reason" } | Out-Null
    }
    Write-Log 'listener' "回复 $($Item.host) $(if ($Ok) { 'ok' } else { $Reason })：$($Item.text.Substring(0, [Math]::Min(60, $Item.text.Length)))"
}

function Update-Injection {
    # 打完字后等 transcript 出现这条消息
    foreach ($v in @($script:Verifying)) {
        $s = $script:State.sessions[$v.host]
        if (Test-UserMessageArrived (Get-Dict $s 'transcript') $v.text $v.since) {
            Complete-Reply $v $true ''
            $script:Verifying = @($script:Verifying | Where-Object { $_ -ne $v })
        } elseif ((Get-Date) -gt $v.giveUp) {
            Complete-Reply $v $false "已打进输入框，但 $([int]($QueuedGiveUpSeconds / 60)) 分钟内会话记录里一直没有这条消息。请到电脑上看一下，不要直接重发"
            $script:Verifying = @($script:Verifying | Where-Object { $_ -ne $v })
        } elseif (-not $v.waiting -and (Get-Date) -gt $v.deadline) {
            $v.waiting = $true
            Set-SlackReaction $script:State.dm $v.ts 'hourglass_flowing_sand'
            Write-Log 'listener' "回复 $($v.host) 已打字，等会话处理"
        }
    }
    # 正在打字的子进程
    if ($script:InjectJob) {
        $j = $script:InjectJob
        if (-not $j.proc.HasExited) { return }
        $result = if (Test-Path $j.result) { Read-TextFile $j.result } else { 'error:打字进程没有返回结果' }
        Remove-Item $j.textFile, $j.result -Force -ErrorAction SilentlyContinue
        $script:InjectJob = $null
        if ($result -eq 'ok') {
            $j.item.deadline = (Get-Date).AddSeconds($VerifySeconds)
            $j.item.giveUp = (Get-Date).AddSeconds($QueuedGiveUpSeconds)
            $j.item.waiting = $false
            $script:Verifying += $j.item
        } else { Complete-Reply $j.item $false ($result -replace '^error:', '') }
        return
    }
    if ($script:InjectQueue.Count -eq 0) { return }
    # 有人在用电脑就先等，不和人抢键盘
    if ((Get-IdleSeconds) -lt $InjectIdle) { return }
    $item = $null
    foreach ($candidate in $script:InjectQueue) { if (-not (Test-CannotType $candidate.host)) { $item = $candidate; break } }
    if (-not $item) { return }
    $script:InjectQueue.Remove($item) | Out-Null
    $s = $script:State.sessions[$item.host]
    $tr = Get-Dict $s 'transcript'
    $item.since = if ($tr -and (Test-Path -LiteralPath $tr)) { (Get-Item -LiteralPath $tr).Length } else { 0 }
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $textFile = Join-Path $script:PendingDir "inject-$tag.txt"
    $resultFile = Join-Path $script:PendingDir "inject-$tag.result"
    [System.IO.File]::WriteAllText($textFile, $item.text, $script:Utf8)
    # Start-Process 只按空格拼参数，路径要自己加引号
    $args_ = '-NoProfile -STA -ExecutionPolicy Bypass -File "{0}" -SessionId "{1}" -TextFile "{2}" -ResultFile "{3}"' -f `
        (Join-Path $PSScriptRoot 'lib\inject.ps1'), $item.host, $textFile, $resultFile
    $proc = Start-Process powershell -ArgumentList $args_ -WindowStyle Hidden -PassThru
    $script:InjectJob = @{ proc = $proc; item = $item; textFile = $textFile; result = $resultFile }
}

# ---------- Socket Mode 消息 ----------

function Invoke-SocketMessage([string]$Raw) {
    $m = ConvertFrom-JsonDict $Raw
    $type = Get-Dict $m 'type'
    $envId = Get-Dict $m 'envelope_id'
    if ($envId) { Send-SlackSocket @{ envelope_id = $envId } }   # 3 秒内必须确认
    switch ($type) {
        'hello' { Write-Log 'listener' 'Socket Mode 已连接' }
        'disconnect' { throw 'Slack 要求重连' }
        'events_api' {
            $payload = Get-Dict $m 'payload'
            $eid = Get-Dict $payload 'event_id'
            if ($eid) {
                if ($script:SeenEvents.Contains($eid)) { return }
                $script:SeenEvents.Add($eid); if ($script:SeenEvents.Count -gt 300) { $script:SeenEvents.RemoveAt(0) }
            }
            Invoke-MessageEvent (Get-Dict $payload 'event')
        }
        'interactive' {
            $payload = Get-Dict $m 'payload'
            if ((Get-Dict $payload 'type') -eq 'block_actions') { Invoke-BlockAction $payload }
        }
        'slash_commands' {
            # /claude：不管在哪里输入，选择器都发到私信
            if ((Get-Dict (Get-Dict $m 'payload') 'user_id') -eq $Owner) { Send-SessionPicker }
        }
    }
}

# ---------- 主循环 ----------

$dm = Invoke-SlackApi 'conversations.open' @{ users = $Owner }
$script:State['dm'] = Get-Dict (Get-Dict $dm 'channel') 'id'
Save-State
Write-Log 'listener' '启动'

$backoff = 2
while ($true) {
    try {
        if (-not (Test-SlackSocketOpen)) { Connect-SlackSocket; $backoff = 2 }
        $raw = Receive-SlackSocket 500
        if ($raw) { Invoke-SocketMessage $raw }
        Invoke-SpoolEvents
        Update-Pending
        Update-Injection
        Update-Connections
    } catch {
        Write-Log 'listener' "出错：$($_.Exception.Message)"
        if (-not (Test-SlackSocketOpen) -or $_.Exception.Message -match '重连|关闭') {
            try { if ($script:Ws) { $script:Ws.Dispose() } } catch {}
            $script:Ws = $null
            Start-Sleep -Seconds $backoff
            $backoff = [Math]::Min($backoff * 2, 60)
        }
    }
}

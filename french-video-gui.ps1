param(
    [string]$Root = (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "data"),
    [string]$DefaultOutputDir = (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "data\output"),
    [switch]$SampleMode
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class ConsoleWindowHelper {
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
}
"@
[System.Windows.Forms.Application]::EnableVisualStyles()
$ErrorActionPreference = "Stop"
$script:BaseUrl = "http://127.0.0.1:3900"
$script:uiErrorLog = Join-Path $Root "ui-errors.log"

function Write-UiError([string]$Context, $ErrorObject) {
    try {
        $detail = if ($ErrorObject -is [Exception]) {
            $ErrorObject.ToString()
        } elseif ($ErrorObject -and $ErrorObject.Exception) {
            $ErrorObject.Exception.ToString()
        } else {
            [string]$ErrorObject
        }
        $entry = "[{0}] {1}`r`n{2}`r`n`r`n" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Context, $detail
        [IO.File]::AppendAllText($script:uiErrorLog, $entry, [Text.UTF8Encoding]::new($true))
    } catch { }
}

[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
$script:threadExceptionHandler = [System.Threading.ThreadExceptionEventHandler]{
    param($sender, $eventArgs)
    Write-UiError "界面组件异常" $eventArgs.Exception
    [void][System.Windows.Forms.MessageBox]::Show(
        "界面操作发生错误，但已打开的任务和视频文件不会因此被删除。`n`n$($eventArgs.Exception.Message)`n`n详细记录：$($script:uiErrorLog)",
        "界面错误", "OK", "Error")
}
[System.Windows.Forms.Application]::add_ThreadException($script:threadExceptionHandler)
$script:domainExceptionHandler = [System.UnhandledExceptionEventHandler]{
    param($sender, $eventArgs)
    Write-UiError "未处理异常" $eventArgs.ExceptionObject
}
[AppDomain]::CurrentDomain.add_UnhandledException($script:domainExceptionHandler)

$stateDir = Join-Path $Root "state"
$outputRoot = Join-Path $Root "output"
$lockPath = Join-Path $Root "worker.lock"
$workerPath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "french-video-worker.ps1"
New-Item -ItemType Directory -Force -Path $stateDir, $outputRoot | Out-Null

function Start-WorkerIfNeeded {
    $running = $true
    try {
        $fs = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $fs.Dispose()
        $running = $false
        Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
    } catch {
        $running = $true
    }
    if ($running) { return }
    $queued = @(Get-ChildItem -LiteralPath $stateDir -File -Filter "*.json" -ErrorAction SilentlyContinue | Where-Object {
        try { $s = Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json; $s.status -eq "queued" } catch { $false }
    })
    if ($queued.Count -gt 0) {
        Start-Process -FilePath "powershell.exe" -ArgumentList @(
            "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$workerPath`""
        ) -WindowStyle Hidden
    }
}

function Save-State($state) {
    $state.updated_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $path = Join-Path $stateDir ($state.id + ".json")
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, ($state | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Get-States {
    $items = @()
    foreach ($file in Get-ChildItem -LiteralPath $stateDir -File -Filter "*.json" -ErrorAction SilentlyContinue) {
        try {
            $state = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            Add-Member -InputObject $state -MemberType NoteProperty -Name _state_path -Value $file.FullName -Force
            $items += $state
        } catch { }
    }
    return $items
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "VoiceStudio 法语视频与字幕工具"
$form.Size = New-Object System.Drawing.Size(1100, 760)
$form.MinimumSize = New-Object System.Drawing.Size(900, 650)
$form.StartPosition = "CenterScreen"
$form.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)
$form.Font = New-Object System.Drawing.Font("Segoe UI", 10)

$header = New-Object System.Windows.Forms.Panel
$header.Dock = "Top"
$header.Height = 72
$header.BackColor = [System.Drawing.Color]::FromArgb(24, 32, 45)
$form.Controls.Add($header)

$title = New-Object System.Windows.Forms.Label
$title.Text = "法语视频与字幕"
$title.ForeColor = [System.Drawing.Color]::White
$title.Font = New-Object System.Drawing.Font("Segoe UI Semibold", 18)
$title.AutoSize = $true
$title.Location = New-Object System.Drawing.Point(24, 11)
$header.Controls.Add($title)

$subtitle = New-Object System.Windows.Forms.Label
$subtitle.Text = "自动复用源说话人音色 · 去除英语人声 · 保留 BGM · 同时输出法语 MP4 和 SRT · 可直接拖放视频"
if ($SampleMode) {
    $form.Text = "VoiceStudio 法语配音样片"
    $title.Text = "法语配音样片"
    $subtitle.Text = "拖入一条视频开始转写 · 确定法语口播稿后生成 MP4"
}
$subtitle.ForeColor = [System.Drawing.Color]::FromArgb(186, 197, 213)
$subtitle.AutoSize = $true
$subtitle.Location = New-Object System.Drawing.Point(27, 44)
$header.Controls.Add($subtitle)

$panel = New-Object System.Windows.Forms.Panel
$panel.Dock = "Fill"
$panel.Padding = New-Object System.Windows.Forms.Padding(18)
$form.Controls.Add($panel)

$outputLabel = New-Object System.Windows.Forms.Label
$outputLabel.Text = "默认导出目录"
$outputLabel.AutoSize = $true
$outputLabel.Location = New-Object System.Drawing.Point(20, 16)
$panel.Controls.Add($outputLabel)

$outputBox = New-Object System.Windows.Forms.TextBox
$outputBox.Text = $DefaultOutputDir
$outputBox.Location = New-Object System.Drawing.Point(20, 40)
$outputBox.Size = New-Object System.Drawing.Size(690, 28)
$outputBox.Anchor = "Top,Left,Right"
$panel.Controls.Add($outputBox)

$browseButton = New-Object System.Windows.Forms.Button
$browseButton.Text = "选择目录"
$browseButton.Location = New-Object System.Drawing.Point(720, 38)
$browseButton.Size = New-Object System.Drawing.Size(95, 30)
$browseButton.Anchor = "Top,Right"
$panel.Controls.Add($browseButton)

$addButton = New-Object System.Windows.Forms.Button
$addButton.Text = "添加视频"
$addButton.Location = New-Object System.Drawing.Point(825, 38)
$addButton.Size = New-Object System.Drawing.Size(105, 30)
$addButton.Anchor = "Top,Right"
$addButton.BackColor = [System.Drawing.Color]::FromArgb(44, 112, 230)
$addButton.ForeColor = [System.Drawing.Color]::White
$addButton.FlatStyle = "Flat"
$addButton.FlatAppearance.BorderSize = 0
$panel.Controls.Add($addButton)

$openButton = New-Object System.Windows.Forms.Button
$openButton.Text = "打开目录"
$openButton.Location = New-Object System.Drawing.Point(940, 38)
$openButton.Size = New-Object System.Drawing.Size(95, 30)
$openButton.Anchor = "Top,Right"
$panel.Controls.Add($openButton)

$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Location = New-Object System.Drawing.Point(20, 126)
$tabs.Size = New-Object System.Drawing.Size(1040, 458)
$tabs.Anchor = "Top,Bottom,Left,Right"

$modeLabel = New-Object System.Windows.Forms.Label
$modeLabel.Text = "任务模式"
$modeLabel.AutoSize = $true
$modeLabel.Location = New-Object System.Drawing.Point(20, 92)
$panel.Controls.Add($modeLabel)

$modeCombo = New-Object System.Windows.Forms.ComboBox
$modeCombo.DropDownStyle = "DropDownList"
[void]$modeCombo.Items.Add("单人视频")
[void]$modeCombo.Items.Add("多人视频（自动人数）")
$modeCombo.SelectedIndex = 0
$modeCombo.Location = New-Object System.Drawing.Point(90, 88)
$modeCombo.Size = New-Object System.Drawing.Size(175, 28)
$panel.Controls.Add($modeCombo)

$speakerCountLabel = New-Object System.Windows.Forms.Label
$speakerCountLabel.Text = "人数（可留空自动）"
$speakerCountLabel.AutoSize = $true
$speakerCountLabel.Location = New-Object System.Drawing.Point(285, 92)
$panel.Controls.Add($speakerCountLabel)

$speakerCountBox = New-Object System.Windows.Forms.TextBox
$speakerCountBox.Location = New-Object System.Drawing.Point(420, 88)
$speakerCountBox.Size = New-Object System.Drawing.Size(55, 28)
$panel.Controls.Add($speakerCountBox)

$startTaskButton = New-Object System.Windows.Forms.Button
$startTaskButton.Text = "开始处理"
$startTaskButton.Location = New-Object System.Drawing.Point(490, 86)
$startTaskButton.Size = New-Object System.Drawing.Size(105, 32)
$startTaskButton.BackColor = [System.Drawing.Color]::FromArgb(44, 112, 230)
$startTaskButton.ForeColor = [System.Drawing.Color]::White
$startTaskButton.FlatStyle = "Flat"
$startTaskButton.FlatAppearance.BorderSize = 0
$panel.Controls.Add($startTaskButton)

$selectAllWaitingBox = New-Object System.Windows.Forms.CheckBox
$selectAllWaitingBox.Text = "全选等待"
$selectAllWaitingBox.Location = New-Object System.Drawing.Point(615, 91)
$selectAllWaitingBox.Size = New-Object System.Drawing.Size(115, 28)
$selectAllWaitingBox.Enabled = $false
$panel.Controls.Add($selectAllWaitingBox)

$clearDoneButton = New-Object System.Windows.Forms.Button
$clearDoneButton.Text = "清除已完成"
$clearDoneButton.Location = New-Object System.Drawing.Point(385, 596)
$clearDoneButton.Size = New-Object System.Drawing.Size(120, 36)
$clearDoneButton.Anchor = "Bottom,Left"
$panel.Controls.Add($clearDoneButton)
$panel.Controls.Add($tabs)

function New-JobList {
    $page = New-Object System.Windows.Forms.TabPage
    $page.BackColor = [System.Drawing.Color]::White
    $list = New-Object System.Windows.Forms.ListView
    $list.Dock = "Fill"
    $list.View = "Details"
    $list.FullRowSelect = $true
    $list.GridLines = $false
    $list.HideSelection = $false
    [void]$list.Columns.Add("文件", 300)
    [void]$list.Columns.Add("阶段 / 错误", 360)
    [void]$list.Columns.Add("进度", 90)
    [void]$list.Columns.Add("输出", 300)
    $page.Controls.Add($list)
    [void]$tabs.TabPages.Add($page)
    return [pscustomobject]@{ Page = $page; List = $list }
}

$runningTab = New-JobList
$runningTab.Page.Text = "进行中 (0)"
$runningTab.List.CheckBoxes = $true
$script:runningChecks = @{}
$script:suppressJobChecks = $false
$script:suppressSelectAll = $false
$doneTab = New-JobList
$doneTab.Page.Text = "已完成 (0)"
$doneTab.List.CheckBoxes = $true
$script:doneChecks = @{}
$failedTab = New-JobList
$failedTab.Page.Text = "失败 (0)"


$exportButton = New-Object System.Windows.Forms.Button
$exportButton.Text = "导出已勾选 FR MP4"
$exportButton.Location = New-Object System.Drawing.Point(20, 596)
$exportButton.Size = New-Object System.Drawing.Size(145, 36)
$exportButton.Anchor = "Bottom,Left"
$exportButton.BackColor = [System.Drawing.Color]::FromArgb(44, 112, 230)
$exportButton.ForeColor = [System.Drawing.Color]::White
$exportButton.FlatStyle = "Flat"
$exportButton.FlatAppearance.BorderSize = 0
$panel.Controls.Add($exportButton)

$retryButton = New-Object System.Windows.Forms.Button
$retryButton.Text = "重试"
$retryButton.Location = New-Object System.Drawing.Point(175, 596)
$retryButton.Size = New-Object System.Drawing.Size(90, 36)
$retryButton.Anchor = "Bottom,Left"
$panel.Controls.Add($retryButton)

$deleteButton = New-Object System.Windows.Forms.Button
$deleteButton.Text = "删除"
$deleteButton.Location = New-Object System.Drawing.Point(275, 596)
$deleteButton.Size = New-Object System.Drawing.Size(90, 36)
$deleteButton.Anchor = "Bottom,Left"
$panel.Controls.Add($deleteButton)

$statusLabel = New-Object System.Windows.Forms.Label
$statusLabel.Text = "就绪"
$statusLabel.AutoSize = $true
$statusLabel.ForeColor = [System.Drawing.Color]::FromArgb(80, 95, 115)
$statusLabel.Location = New-Object System.Drawing.Point(520, 606)
$statusLabel.Anchor = "Bottom,Left"
$panel.Controls.Add($statusLabel)

function Add-ListItems($list, $states, [switch]$Failed) {
    $list.BeginUpdate()
    try {
        $incoming = @{}
        foreach ($state in $states) { $incoming[[string]$state.id] = $state }

        foreach ($item in @($list.Items)) {
            $key = if ($item.Tag) { [string]$item.Tag.id } else { "" }
            if (-not $incoming.ContainsKey($key)) { $list.Items.Remove($item) }
        }

        foreach ($state in ($states | Sort-Object created_at -Descending)) {
            $key = [string]$state.id
            $item = $null
            foreach ($candidate in $list.Items) {
                if ($candidate.Tag -and [string]$candidate.Tag.id -eq $key) { $item = $candidate; break }
            }

            $modeText = if ($state.mode -eq "single") { "单人" } elseif ($state.mode -eq "multi") { if ([int]$state.expected_speakers -gt 0) { "多人/" + $state.expected_speakers } else { "多人/自动" } } else { "未选" }
            $detail = if ($Failed) {
                $failureTime = if ($state.failed_at) { [long]$state.failed_at } else { [long]$state.updated_at }
                $timeText = if ($failureTime -gt 0) { [DateTimeOffset]::FromUnixTimeSeconds($failureTime).ToOffset([TimeSpan]::FromHours(8)).ToString("yyyy-MM-dd HH:mm:ss") } else { "时间未知" }
                "$timeText · $([string]$state.error)"
            } else { "$modeText · $($state.stage)" }
            $progressText = ([int]$state.progress).ToString() + "%"
            $outputText = [string]$state.output_video

            if (-not $item) {
                $item = New-Object System.Windows.Forms.ListViewItem([string]$state.file_name)
                [void]$item.SubItems.Add($detail)
                [void]$item.SubItems.Add($progressText)
                [void]$item.SubItems.Add($outputText)
                [void]$list.Items.Add($item)
            } else {
                $item.Text = [string]$state.file_name
                if ($item.SubItems.Count -ge 4) {
                    $item.SubItems[1].Text = $detail
                    $item.SubItems[2].Text = $progressText
                    $item.SubItems[3].Text = $outputText
                }
            }
            $item.Tag = $state

            if ($list -eq $runningTab.List) {
                if (-not $script:runningChecks.ContainsKey($key)) { $script:runningChecks[$key] = ($state.status -eq "waiting") }
                $item.Checked = ($state.status -eq "waiting" -and [bool]$script:runningChecks[$key])
                $item.ForeColor = if ($state.status -ne "waiting") { [System.Drawing.Color]::FromArgb(125, 135, 150) } else { [System.Drawing.Color]::FromArgb(32, 40, 52) }
            } elseif ($list -eq $doneTab.List) {
                if (-not $script:doneChecks.ContainsKey($key)) { $script:doneChecks[$key] = $true }
                $item.Checked = [bool]$script:doneChecks[$key]
                $item.ForeColor = [System.Drawing.Color]::FromArgb(32, 40, 52)
            } else {
                $item.ForeColor = if ($Failed) { [System.Drawing.Color]::FromArgb(190, 45, 45) } else { [System.Drawing.Color]::FromArgb(32, 40, 52) }
            }
        }
    } finally { $list.EndUpdate() }
}

function Refresh-Jobs {
    $states = @(Get-States)
    $running = @($states | Where-Object { $_.status -in @("waiting", "queued", "running", "awaiting_script") })
    $waiting = @($running | Where-Object { $_.status -eq "waiting" })
    $done = @($states | Where-Object { $_.status -eq "done" })
    $failed = @($states | Where-Object { $_.status -eq "failed" })
    foreach ($item in @($runningTab.List.Items)) {
        if ($item.Tag -and $item.Tag.status -eq "waiting") { $script:runningChecks[[string]$item.Tag.id] = [bool]$item.Checked }
    }
    foreach ($item in @($doneTab.List.Items)) {
        if ($item.Tag -and $item.Tag.status -eq "done") { $script:doneChecks[[string]$item.Tag.id] = [bool]$item.Checked }
    }

    $runningSelection = @($runningTab.List.SelectedItems | ForEach-Object { if ($_.Tag) { [string]$_.Tag.id } })
    $script:suppressJobChecks = $true
    try {
        Add-ListItems $runningTab.List $running
        Add-ListItems $doneTab.List $done
        Add-ListItems $failedTab.List $failed -Failed
    } finally {
        $script:suppressJobChecks = $false
    }
    foreach ($item in @($runningTab.List.Items)) {
        if ($item.Tag -and $runningSelection -contains [string]$item.Tag.id) { $item.Selected = $true }
    }

    $checkedWaiting = @($waiting | Where-Object { [bool]$script:runningChecks[[string]$_.id] }).Count
    $selectAllWaitingBox.Text = "全选等待 ($($waiting.Count))"
    $selectAllWaitingBox.Enabled = $waiting.Count -gt 0
    $script:suppressSelectAll = $true
    try {
        $selectAllWaitingBox.Checked = $waiting.Count -gt 0 -and $checkedWaiting -eq $waiting.Count
    } finally {
        $script:suppressSelectAll = $false
    }
    $runningTab.Page.Text = "进行中 ($($running.Count))"
    $doneTab.Page.Text = "已完成 ($($done.Count))"
    $failedTab.Page.Text = "失败 ($($failed.Count))"
    $statusLabel.Text = "等待中 $($waiting.Count) · 已勾选 $checkedWaiting · 已完成 $($done.Count) · 失败 $($failed.Count)"
    $selectedRunning = if ($runningTab.List.SelectedItems.Count -gt 0) { $runningTab.List.SelectedItems[0].Tag } else { $null }
    $retryButton.Text = if ($selectedRunning -and $selectedRunning.status -eq "awaiting_script") { "编辑法语稿" } else { "重试" }
    Start-WorkerIfNeeded
}

function Get-SelectedState {
    $page = $tabs.SelectedTab
    $list = if ($page -eq $runningTab.Page) { $runningTab.List } elseif ($page -eq $doneTab.Page) { $doneTab.List } else { $failedTab.List }
    if ($list.SelectedItems.Count -eq 0) { return $null }
    return $list.SelectedItems[0].Tag
}

function Add-JobsFromFiles([string[]]$files) {
    $outputDir = $outputBox.Text.Trim()
    $extensions = @(".mp4", ".mov", ".mkv", ".webm")
    $validFiles = @()
    foreach ($file in $files) {
        if (Test-Path -LiteralPath $file -PathType Container) {
            $validFiles += @(Get-ChildItem -LiteralPath $file -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension.ToLowerInvariant() -in $extensions })
        } elseif (Test-Path -LiteralPath $file -PathType Leaf) {
            $item = Get-Item -LiteralPath $file
            if ($item.Extension.ToLowerInvariant() -in $extensions) { $validFiles += $item }
        }
    }
    $validFiles = @($validFiles | Sort-Object FullName -Unique)
    if ($validFiles.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show("没有找到支持的视频文件。支持 MP4、MOV、MKV、WEBM。", "没有导入文件", "OK", "Warning")
        return
    }
    if ($SampleMode -and ($validFiles.Count -ne 1 -or @(Get-States | Where-Object { $_.sample_mode -and $_.status -in @("queued", "running", "awaiting_script") }).Count -gt 0)) {
        [void][System.Windows.Forms.MessageBox]::Show("请一次放入一条样片，并等待当前样片完成。", "法语配音样片", "OK", "Information")
        return
    }
    foreach ($item in $validFiles) {
        $id = [guid]::NewGuid().ToString("N")
        $jobOutputDir = Join-Path $outputRoot $id
        New-Item -ItemType Directory -Force -Path $jobOutputDir | Out-Null
        $state = [pscustomobject]@{
            id = $id
            file_name = $item.Name
            source_path = $item.FullName
            output_dir = $jobOutputDir
            status = "waiting"
            stage = "待选择模式"
            mode = ""
            expected_speakers = 0
            progress = 0
            error = ""
            dub_job_id = ""
            output_video = ""
            output_srt = ""
            translation_mode = "manual"
            created_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            updated_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        }
        if ($SampleMode) {
            $state.status = "queued"
            $state.stage = "等待转写样片"
            $state.mode = "single"
            $state.expected_speakers = 1
            $state | Add-Member -NotePropertyName sample_mode -NotePropertyValue $true
        }
        Save-State $state
        $script:runningChecks[[string]$state.id] = $true
    }
    Refresh-Jobs
}

function Enable-DropImport($control) {
    $control.AllowDrop = $true
    $control.Add_DragEnter({
        param($sender, $eventArgs)
        if ($eventArgs.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
            $eventArgs.Effect = [System.Windows.Forms.DragDropEffects]::Copy
        } else {
            $eventArgs.Effect = [System.Windows.Forms.DragDropEffects]::None
        }
    })
    $control.Add_DragDrop({
        param($sender, $eventArgs)
        $files = [string[]]$eventArgs.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
        Add-JobsFromFiles $files
    })
}

$browseButton.Add_Click({
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    if (Test-Path -LiteralPath $outputBox.Text) { $dialog.SelectedPath = $outputBox.Text }
    if ($dialog.ShowDialog() -eq "OK") { $outputBox.Text = $dialog.SelectedPath }
})

$addButton.Add_Click({
    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    $dialog.Title = "选择要生成法语视频的原视频"
    $dialog.Filter = "视频文件|*.mp4;*.mov;*.mkv;*.webm|所有文件|*.*"
    $dialog.Multiselect = $true
    if ($dialog.ShowDialog() -ne "OK") { return }
    Add-JobsFromFiles $dialog.FileNames
})

$startTaskButton.Add_Click({
    $chosen = @($runningTab.List.CheckedItems | Where-Object { $_.Tag -and $_.Tag.status -eq "waiting" })
    if ($chosen.Count -eq 0) {
        $chosen = @($runningTab.List.SelectedItems | Where-Object { $_.Tag -and $_.Tag.status -eq "waiting" })
    }
    if ($chosen.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show("请先勾选一个或多个等待中的视频。", "没有选择", "OK", "Information")
        return
    }

    $mode = if ($modeCombo.SelectedIndex -eq 0) { "single" } else { "multi" }
    $expected = 1
    if ($mode -eq "multi") {
        $expected = 0
        if (-not [string]::IsNullOrWhiteSpace($speakerCountBox.Text)) {
            $parsed = 0
            if (-not [int]::TryParse($speakerCountBox.Text.Trim(), [ref]$parsed) -or $parsed -lt 2) {
                [void][System.Windows.Forms.MessageBox]::Show("人物数量请填写 2 以上，或留空自动分析。", "人数无效", "OK", "Warning")
                return
            }
            $expected = $parsed
        }
        try {
            $diarization = Invoke-RestMethod -Uri "$script:BaseUrl/engines/diarisation" -Method Get -TimeoutSec 15
            if (-not $diarization.installed) {
                [void][System.Windows.Forms.MessageBox]::Show("多人模式需要先安装 Pyannote 说话人分离模型。`n请前往：设置 → 模型 → 说话人分离。", "多人模式不可用", "OK", "Warning")
                return
            }
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show("无法检查说话人分离模型：$($_.Exception.Message)", "检查失败", "OK", "Warning")
            return
        }
    }

    foreach ($item in $chosen) {
        $state = $item.Tag
        $state.mode = $mode
        $state.expected_speakers = $expected
        $state.status = "queued"
        $state.stage = "等待开始处理"
        $state.error = ""
        Save-State $state
        $script:runningChecks[[string]$state.id] = $false
    }
    Refresh-Jobs
    $statusLabel.Text = "已提交 $($chosen.Count) 个任务，等待后台处理"
})

$clearDoneButton.Add_Click({
    if ([System.Windows.Forms.MessageBox]::Show("只清除已完成列表记录，保留 MP4 和 SRT 文件。继续吗？", "清除已完成", "YesNo", "Question") -ne "Yes") { return }
    foreach ($item in @($doneTab.List.Items)) {
        $state = $item.Tag
        if ($state -and $state.status -eq "done") {
            $statePath = Join-Path $stateDir ($state.id + ".json")
            if (Test-Path -LiteralPath $statePath) { Remove-Item -LiteralPath $statePath -Force }
        }
    }
    Refresh-Jobs
})

$openButton.Add_Click({ Start-Process explorer.exe -ArgumentList "`"$($outputBox.Text)`"" })

$exportButton.Add_Click({
    $chosen = @($doneTab.List.CheckedItems)
    if ($chosen.Count -eq 0) { $chosen = @($doneTab.List.SelectedItems) }
    if ($chosen.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show("请先在已完成列表中勾选视频。", "没有选择", "OK", "Information")
        return
    }
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = "选择 FR MP4 导出目录"
    if (Test-Path -LiteralPath $outputBox.Text) { $dialog.SelectedPath = $outputBox.Text }
    if ($dialog.ShowDialog() -ne "OK") { return }
    $videoCount = 0
    $srtCount = 0
    foreach ($item in $chosen) {
        $state = $item.Tag
        if ($state.output_video -and (Test-Path -LiteralPath $state.output_video)) {
            $dst = Join-Path $dialog.SelectedPath ([IO.Path]::GetFileName($state.output_video))
            Copy-Item -LiteralPath $state.output_video -Destination $dst -Force
            $videoCount++
        }
        if ($state.output_srt -and (Test-Path -LiteralPath $state.output_srt)) {
            $dstSrt = Join-Path $dialog.SelectedPath ([IO.Path]::GetFileName($state.output_srt))
            Copy-Item -LiteralPath $state.output_srt -Destination $dstSrt -Force
            $srtCount++
        }
    }
    [void][System.Windows.Forms.MessageBox]::Show("已导出 $videoCount 个 FR MP4，$srtCount 个 SRT。`n$($dialog.SelectedPath)", "导出完成", "OK", "Information")
})

$retryButton.Add_Click({
    $state = Get-SelectedState
    if (-not $state) { return }
    if ($state.status -eq "awaiting_script") {
        $approvedPath = Join-Path ([string]$state.output_dir) "approved-french.json"
        if (-not (Test-Path -LiteralPath $approvedPath -PathType Leaf)) {
            $templatePath = Join-Path ([string]$state.output_dir) "french-review-template.json"
            if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) { [void][System.Windows.Forms.MessageBox]::Show("找不到转写稿，请重试任务。", "无法编辑", "OK", "Warning"); return }
            $draft = Get-Content -LiteralPath $templatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            $editor = New-Object System.Windows.Forms.Form
            $editor.Text = "填写并确认法语文案 · $($state.file_name)"
            $editor.Size = New-Object System.Drawing.Size(1000, 650)
            $editor.StartPosition = "CenterParent"
            $draftSrtPath = Join-Path ([string]$state.output_dir) "french-draft.srt"
            if (-not (Test-Path -LiteralPath $draftSrtPath -PathType Leaf)) { [void][System.Windows.Forms.MessageBox]::Show("找不到法语 SRT 初稿，请重试任务。", "无法编辑", "OK", "Warning"); return }
            $srtBox = New-Object System.Windows.Forms.TextBox
            $srtBox.Dock = "Fill"
            $srtBox.Multiline = $true
            $srtBox.ScrollBars = "Both"
            $srtBox.WordWrap = $false
            $srtBox.Font = New-Object System.Drawing.Font("Consolas", 11)
            $srtBox.Text = Get-Content -LiteralPath $draftSrtPath -Raw -Encoding UTF8
            $bar = New-Object System.Windows.Forms.FlowLayoutPanel
            $bar.Dock = "Bottom"
            $bar.Height = 48
            $bar.FlowDirection = "RightToLeft"
            $confirm = New-Object System.Windows.Forms.Button
            $confirm.Text = "确认文案并开始配音"
            $confirm.Width = 180
            $confirm.Height = 34
            $cancel = New-Object System.Windows.Forms.Button
            $cancel.Text = "稍后填写"
            $cancel.Width = 100
            $cancel.Height = 34
            $bar.Controls.Add($confirm)
            $bar.Controls.Add($cancel)
            $editor.Controls.Add($srtBox)
            $editor.Controls.Add($bar)
            $cancel.Add_Click({ $editor.DialogResult = [System.Windows.Forms.DialogResult]::Cancel; $editor.Close() })
            $confirm.Add_Click({
                $blocks = @([regex]::Split($srtBox.Text.Trim(), '\r?\n\s*\r?\n') | Where-Object { $_.Trim() })
                if ($blocks.Count -ne @($draft.segments).Count) { [void][System.Windows.Forms.MessageBox]::Show("SRT 条数必须与初稿一致。", "格式错误", "OK", "Warning"); return }
                $approvedRows = @()
                for ($i = 0; $i -lt $blocks.Count; $i++) {
                    $lines = @($blocks[$i] -split '\r?\n')
                    if ($lines.Count -lt 3 -or $lines[0].Trim() -ne [string]($i + 1) -or $lines[1] -notmatch '^\d\d:\d\d:\d\d,\d{3} --> \d\d:\d\d:\d\d,\d{3}$') { [void][System.Windows.Forms.MessageBox]::Show("请保留 SRT 编号和时间轴，只替换法语正文。", "格式错误", "OK", "Warning"); return }
                    $french = ($lines[2..($lines.Count - 1)] -join " ").Trim()
                    if ([string]::IsNullOrWhiteSpace($french)) { [void][System.Windows.Forms.MessageBox]::Show("每条 SRT 都需要法语正文。", "文案未完成", "OK", "Warning"); return }
                    $approvedRows += [pscustomobject]@{ id = [string]$draft.segments[$i].id; text = $french }
                }
                $approved = [pscustomobject]@{ dub_job_id = [string]$draft.dub_job_id; segments = $approvedRows }
                [IO.File]::WriteAllText((Join-Path ([string]$state.output_dir) "approved-french.srt"), $srtBox.Text, [Text.UTF8Encoding]::new($false))
                [IO.File]::WriteAllText($approvedPath, (ConvertTo-Json -InputObject $approved -Depth 8), [Text.UTF8Encoding]::new($false))
                $editor.DialogResult = [System.Windows.Forms.DialogResult]::OK
                $editor.Close()
            })
            $result = $editor.ShowDialog($form)
            $editor.Dispose()
            if ($result -ne [System.Windows.Forms.DialogResult]::OK) { return }
        }
    }
    $path = Join-Path $stateDir ($state.id + ".json")
    $state.status = "queued"
    $state.stage = "等待"
    $state.progress = 0
    $state.error = ""
    if ($state.PSObject.Properties.Name -contains "failed_at") { $state.failed_at = 0 }
    $state.output_srt = ""
    Save-State $state
    Refresh-Jobs
})

$runningTab.List.Add_SelectedIndexChanged({
    $selected = if ($runningTab.List.SelectedItems.Count -gt 0) { $runningTab.List.SelectedItems[0].Tag } else { $null }
    $retryButton.Text = if ($selected -and $selected.status -eq "awaiting_script") { "编辑法语稿" } else { "重试" }
})

$runningTab.List.Add_DoubleClick({
    $state = Get-SelectedState
    if ($state -and $state.status -eq "awaiting_script" -and (Test-Path -LiteralPath $state.output_dir -PathType Container)) {
        Start-Process explorer.exe -ArgumentList "`"$($state.output_dir)`""
    }
})

$deleteButton.Add_Click({
    $state = Get-SelectedState
    if (-not $state) { return }
    if ([System.Windows.Forms.MessageBox]::Show("确定删除任务 $($state.file_name)？`n输出文件也会删除。", "确认删除", "YesNo", "Warning") -ne "Yes") { return }
    if ($state.dub_job_id) {
        try { Invoke-RestMethod -Uri "http://127.0.0.1:3900/dub/abort/$($state.dub_job_id)" -Method Post -TimeoutSec 20 | Out-Null } catch { }
    }
    $statePath = Join-Path $stateDir ($state.id + ".json")
    if (Test-Path -LiteralPath $statePath) { Remove-Item -LiteralPath $statePath -Force }
    if ($state.output_video -and (Test-Path -LiteralPath $state.output_video)) { Remove-Item -LiteralPath $state.output_video -Force }
    if ($state.output_srt -and (Test-Path -LiteralPath $state.output_srt)) { Remove-Item -LiteralPath $state.output_srt -Force }
    Refresh-Jobs
})

$runningTab.List.Add_ItemCheck({
    param($sender, $eventArgs)
    if ($script:suppressJobChecks) { return }
    $item = $sender.Items[$eventArgs.Index]
    if (-not $item.Tag) { return }
    $allowed = [string]$item.Tag.status -eq "waiting"
    if (-not $allowed) { $eventArgs.NewValue = [System.Windows.Forms.CheckState]::Unchecked }
    $script:runningChecks[[string]$item.Tag.id] = $allowed -and ($eventArgs.NewValue -eq [System.Windows.Forms.CheckState]::Checked)
})

function Save-CurrentCheckStates {
    foreach ($item in @($runningTab.List.Items)) {
        if ($item.Tag -and $item.Tag.status -eq "waiting") { $script:runningChecks[[string]$item.Tag.id] = [bool]$item.Checked }
    }
    foreach ($item in @($doneTab.List.Items)) {
        if ($item.Tag -and $item.Tag.status -eq "done") { $script:doneChecks[[string]$item.Tag.id] = [bool]$item.Checked }
    }
}

$runningTab.List.Add_MouseUp({ Save-CurrentCheckStates })
$runningTab.List.Add_KeyUp({ Save-CurrentCheckStates })
$doneTab.List.Add_MouseUp({ Save-CurrentCheckStates })
$doneTab.List.Add_KeyUp({ Save-CurrentCheckStates })
$selectAllWaitingBox.Add_CheckedChanged({
    if ($script:suppressSelectAll) { return }
    $script:suppressJobChecks = $true
    try {
        foreach ($item in @($runningTab.List.Items | Where-Object { $_.Tag -and $_.Tag.status -eq "waiting" })) {
            $item.Checked = [bool]$selectAllWaitingBox.Checked
            $script:runningChecks[[string]$item.Tag.id] = [bool]$selectAllWaitingBox.Checked
        }
    } finally {
        $script:suppressJobChecks = $false
    }
    Refresh-Jobs
})

$doneTab.List.Add_ItemCheck({
    param($sender, $eventArgs)
    $item = $sender.Items[$eventArgs.Index]
    if ($item.Tag) { $script:doneChecks[[string]$item.Tag.id] = ($eventArgs.NewValue -eq [System.Windows.Forms.CheckState]::Checked) }
})

Enable-DropImport $form
Enable-DropImport $panel
Enable-DropImport $tabs
Enable-DropImport $runningTab.Page
Enable-DropImport $runningTab.List
Enable-DropImport $doneTab.Page
Enable-DropImport $doneTab.List
Enable-DropImport $failedTab.Page
Enable-DropImport $failedTab.List

$script:isClosing = $false
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2000
$timer.Add_Tick({
    if ($script:isClosing) { return }
    try { Refresh-Jobs } catch { Write-UiError "刷新任务列表" $_ }
})
$timer.Start()

$form.Add_FormClosing({
    $script:isClosing = $true
    $timer.Stop()
})

$form.Add_Shown({
    $consoleHandle = [ConsoleWindowHelper]::GetConsoleWindow()
    if ($consoleHandle -ne [IntPtr]::Zero) { [void][ConsoleWindowHelper]::ShowWindow($consoleHandle, 0) }
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $targetWidth = [Math]::Min($form.Width, $wa.Width - 20)
    $targetHeight = [Math]::Min($form.Height, $wa.Height - 20)
    if ($form.Width -gt $targetWidth -or $form.Height -gt $targetHeight) {
        $form.Size = New-Object System.Drawing.Size($targetWidth, $targetHeight)
        $form.Location = New-Object System.Drawing.Point($wa.Left + 10, $wa.Top + 10)
    }
    Refresh-Jobs
})
try {
    [void]$form.ShowDialog()
}
catch {
    Write-UiError "主窗口运行" $_
    [void][System.Windows.Forms.MessageBox]::Show(
        "工具窗口异常退出。任务数据没有被删除。`n`n$($_.Exception.Message)`n`n详细记录：$($script:uiErrorLog)",
        "工具异常", "OK", "Error")
}
finally {
    $script:isClosing = $true
    if ($timer) { $timer.Stop(); $timer.Dispose() }
    $form.Dispose()
}

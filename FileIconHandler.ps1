#requires -Version 5.1
<#
.SYNOPSIS
    FileIconHandler 图形界面入口。

.DESCRIPTION
    仅管理文件图标（不修改默认打开程序 / ProgID / UserChoice / 打开命令）。
    双击 启动 FileIconHandler.cmd 即可运行。
#>

$ErrorActionPreference = 'Stop'

# 提前确定日志路径，确保早期错误也能记录到 Data\log.txt
$script:LogPath = Join-Path $PSScriptRoot 'Data\log.txt'

# 全局错误兜底：尽可能前置，覆盖程序集加载、引擎加载、初始化等阶段的异常，绝不静默退出
trap {
    $msg = "FileIconHandler 发生错误：$($_.Exception.Message)"
    try {
        $dir = Split-Path -Parent $script:LogPath
        if (-not [IO.Directory]::Exists($dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
        $line = ('[{0}] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $msg)
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    } catch { }
    try {
        [System.Windows.Forms.MessageBox]::Show($msg, 'FileIconHandler 错误', 'OK', 'Error') | Out-Null
    } catch { }
    Write-Output $msg
    exit 1
}

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName Microsoft.VisualBasic

. (Join-Path $PSScriptRoot 'Engine.ps1')

$script:AppVersion = $script:AppVersion

# ============================================================
# 初始化引擎（返回被恢复的未完成操作数）
# ============================================================
$recovered = @()
try {
    $recovered = @(Initialize-Engine -RootPath $PSScriptRoot)
}
catch {
    $msg = "初始化失败：$($_.Exception.Message)"
    try { [System.Windows.Forms.MessageBox]::Show($msg, 'FileIconHandler', 'OK', 'Error') | Out-Null } catch { }
    Write-Output $msg
    exit 1
}

# ============================================================
# 共享状态
# ============================================================
$script:CurrentExt = $null
$script:CurrentDiag = $null
$script:CurrentRec  = $null

# ============================================================
# UI 辅助
# ============================================================
function Show-Error {
    param([string]$Message)
    [System.Windows.Forms.MessageBox]::Show($Message, 'FileIconHandler', 'OK', 'Error') | Out-Null
}

function Show-Info {
    param([string]$Message)
    [System.Windows.Forms.MessageBox]::Show($Message, 'FileIconHandler', 'OK', 'Information') | Out-Null
}

function Show-Confirm {
    param([string]$Message, [string]$Title = '确认')
    return [System.Windows.Forms.MessageBox]::Show($Message, $Title, 'YesNo', 'Warning')
}

function Show-Confirm3 {
    param([string]$Message, [string]$Title = '确认')
    return [System.Windows.Forms.MessageBox]::Show($Message, $Title, 'YesNoCancel', 'Warning')
}

function Format-StateText {
    param($State, [string]$Indent = '')
    if ($null -eq $State) { return "${Indent}(无)" }
    if (-not $State.ValueExisted) { return "${Indent}(值不存在)" }
    return "${Indent}[$($State.Kind)] $($State.Data)"
}

function Format-DiagnosisText {
    param($Diag)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("扩展名：$($Diag.Extension)")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("--- 扩展名注册 ---")
    [void]$sb.AppendLine("HKCU\.ext 默认值(ProgID)：$(if ($Diag.ExtHkcuDefault) { $Diag.ExtHkcuDefault } else { '(无)' })")
    [void]$sb.AppendLine("HKLM\.ext 默认值(ProgID)：$(if ($Diag.ExtHklmDefault) { $Diag.ExtHklmDefault } else { '(无)' })")
    [void]$sb.AppendLine("扩展名级 DefaultIcon (HKCU)：$(Format-StateText $Diag.ExtHkcuDefaultIcon '  ')")
    [void]$sb.AppendLine("扩展名级 DefaultIcon (HKLM)：$(Format-StateText $Diag.ExtHklmDefaultIcon '  ')")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("--- 有效 ProgID ---")
    [void]$sb.AppendLine("UserChoice ProgId：$(if ($Diag.UserChoiceProgId) { $Diag.UserChoiceProgId } else { '(无)' })")
    [void]$sb.AppendLine("当前有效 ProgID（Windows 接口）：$(if ($Diag.EffectiveProgId) { $Diag.EffectiveProgId } else { '(无)' })")
    [void]$sb.AppendLine("ProgID 来源：$($Diag.ProgIdSource)")
    if ($Diag.EffectiveProgId) {
        [void]$sb.AppendLine("ProgID 级 DefaultIcon (HKCU)：$(Format-StateText $Diag.ProgIdHkcuDefaultIcon '  ')")
        [void]$sb.AppendLine("ProgID 级 DefaultIcon (HKLM)：$(Format-StateText $Diag.ProgIdHklmDefaultIcon '  ')")
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("--- 当前实际图标（Windows 接口） ---")
    if ($Diag.EffectiveIcon) {
        [void]$sb.AppendLine("路径：$($Diag.EffectiveIcon.Path)")
        [void]$sb.AppendLine("索引：$($Diag.EffectiveIcon.Index)")
        [void]$sb.AppendLine("文件有效：$(Test-IconFile $Diag.EffectiveIcon.Path)")
    } else {
        [void]$sb.AppendLine("(无法获取)")
    }
    [void]$sb.AppendLine("")
    if ($Diag.SharedExtensions.Count -gt 0) {
        [void]$sb.AppendLine("警告：ProgID $($Diag.EffectiveProgId) 被以下扩展名共用：$($Diag.SharedExtensions -join ', ')")
    }
    return $sb.ToString()
}

# ============================================================
# 构建主窗体
# ============================================================
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

$form = New-Object System.Windows.Forms.Form
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
try { $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10) } catch { }
$form.Text = "FileIconHandler $script:AppVersion - 文件图标管理"
$form.Size = New-Object System.Drawing.Size(1200, 800)
$form.MinimumSize = New-Object System.Drawing.Size(1000, 700)
$form.StartPosition = 'CenterScreen'

$statusStrip = New-Object System.Windows.Forms.StatusStrip
$statusLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
$statusLabel.Text = '就绪'
[void]$statusStrip.Items.Add($statusLabel)
$form.Controls.Add($statusStrip)

$tab = New-Object System.Windows.Forms.TabControl
$tab.Dock = 'Fill'
$form.Controls.Add($tab)

function Set-Status {
    param([string]$Text)
    $statusLabel.Text = $Text
    [System.Windows.Forms.Application]::DoEvents()
}

# ============================================================
# Tab 1：图标管理
# ============================================================
$tab1 = New-Object System.Windows.Forms.TabPage
$tab1.Text = '图标管理'
[void]$tab.TabPages.Add($tab1)

$split = New-Object System.Windows.Forms.SplitContainer
$split.Size = New-Object System.Drawing.Size(1180, 760)
$split.Panel1MinSize = 220
$split.Panel2MinSize = 650
$split.SplitterDistance = 280
$split.Dock = 'Fill'
$split.Panel2.AutoScroll = $true
$tab1.Controls.Add($split)

# --- 左：扩展名列表（Dock 布局，避免重叠） ---
$extList = New-Object System.Windows.Forms.ListBox
$extList.Dock = 'Fill'
$extList.IntegralHeight = $false
$split.Panel1.Controls.Add($extList)

$btnPanel = New-Object System.Windows.Forms.Panel
$btnPanel.Dock = 'Bottom'
$btnPanel.Height = 72
$split.Panel1.Controls.Add($btnPanel)

$btnAdd = New-Object System.Windows.Forms.Button
$btnAdd.Text = '添加扩展名'
$btnAdd.Location = New-Object System.Drawing.Point(12, 14)
$btnAdd.Size = New-Object System.Drawing.Size(130, 46)
$btnPanel.Controls.Add($btnAdd)

$btnRemove = New-Object System.Windows.Forms.Button
$btnRemove.Text = '删除扩展名'
$btnRemove.Location = New-Object System.Drawing.Point(150, 14)
$btnRemove.Size = New-Object System.Drawing.Size(130, 46)
$btnPanel.Controls.Add($btnRemove)

$lblExtList = New-Object System.Windows.Forms.Label
$lblExtList.Text = '已管理的扩展名：'
$lblExtList.Dock = 'Top'
$lblExtList.Height = 34
$lblExtList.TextAlign = 'MiddleLeft'
$lblExtList.Padding = New-Object System.Windows.Forms.Padding(12, 0, 0, 0)
$split.Panel1.Controls.Add($lblExtList)

# --- 右：图标设置 ---
$p = $split.Panel2
$y = 10

function Add-LabelRow {
    param([string]$Text, [int]$Top, [int]$Width = 720)
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $Text
    $lbl.Location = New-Object System.Drawing.Point(8, $Top)
    $lbl.Size = New-Object System.Drawing.Size($Width, 26)
    $lbl.AutoEllipsis = $true
    $p.Controls.Add($lbl)
    return $lbl
}

# 扩展名
$lblExt = Add-LabelRow '当前扩展名：' $y
$txtExt = New-Object System.Windows.Forms.TextBox
$txtExt.Location = New-Object System.Drawing.Point(8, ($y + 28))
$txtExt.Size = New-Object System.Drawing.Size(180, 30)
$p.Controls.Add($txtExt)
$btnDiagnose = New-Object System.Windows.Forms.Button
$btnDiagnose.Text = '诊断'
$btnDiagnose.Location = New-Object System.Drawing.Point(200, ($y + 27))
$btnDiagnose.Size = New-Object System.Drawing.Size(110, 34)
$p.Controls.Add($btnDiagnose)

$y += 72

# 图标文件
$lblIcon = Add-LabelRow '图标文件（ICO / EXE / DLL）：' $y
$txtIcon = New-Object System.Windows.Forms.TextBox
$txtIcon.Location = New-Object System.Drawing.Point(8, ($y + 28))
$txtIcon.Size = New-Object System.Drawing.Size(520, 30)
$p.Controls.Add($txtIcon)
$btnAssets = New-Object System.Windows.Forms.Button
$btnAssets.Text = '浏览 Assets...'
$btnAssets.Location = New-Object System.Drawing.Point(540, ($y + 27))
$btnAssets.Size = New-Object System.Drawing.Size(130, 34)
$p.Controls.Add($btnAssets)
$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = '浏览外部...'
$btnBrowse.Location = New-Object System.Drawing.Point(680, ($y + 27))
$btnBrowse.Size = New-Object System.Drawing.Size(130, 34)
$p.Controls.Add($btnBrowse)

$y += 72

# 索引 + 预览
$lblIndex = Add-LabelRow '图标索引：' $y 120
$numIndex = New-Object System.Windows.Forms.NumericUpDown
$numIndex.Location = New-Object System.Drawing.Point(8, ($y + 28))
$numIndex.Size = New-Object System.Drawing.Size(90, 30)
$numIndex.Minimum = 0
$numIndex.Maximum = 0
$p.Controls.Add($numIndex)

$lblIconCount = New-Object System.Windows.Forms.Label
$lblIconCount.Text = '共 0 个图标'
$lblIconCount.Location = New-Object System.Drawing.Point(110, ($y + 33))
$lblIconCount.Size = New-Object System.Drawing.Size(200, 24)
$p.Controls.Add($lblIconCount)

$picPreview = New-Object System.Windows.Forms.PictureBox
$picPreview.Location = New-Object System.Drawing.Point(340, ($y + 2))
$picPreview.Size = New-Object System.Drawing.Size(96, 96)
$picPreview.SizeMode = 'Zoom'
$picPreview.BorderStyle = 'FixedSingle'
$p.Controls.Add($picPreview)

$y += 122

# 诊断结果
$lblDiagRes = Add-LabelRow '诊断结果（只读）：' $y
$txtDiag = New-Object System.Windows.Forms.TextBox
$txtDiag.Multiline = $true
$txtDiag.ReadOnly = $true
$txtDiag.ScrollBars = 'Vertical'
$txtDiag.Location = New-Object System.Drawing.Point(8, ($y + 28))
$txtDiag.Size = New-Object System.Drawing.Size(720, 168)
$p.Controls.Add($txtDiag)

$y += 206

# 推荐位置
$lblRec = Add-LabelRow '推荐位置与原因：' $y
$lblRecVal = New-Object System.Windows.Forms.Label
$lblRecVal.Text = '(请先点击诊断)'
$lblRecVal.Location = New-Object System.Drawing.Point(8, ($y + 28))
$lblRecVal.Size = New-Object System.Drawing.Size(720, 44)
$lblRecVal.AutoEllipsis = $false
$p.Controls.Add($lblRecVal)

$y += 78

# 设置位置选择
$lblTarget = Add-LabelRow '设置位置（可切换）：' $y
$cmbTarget = New-Object System.Windows.Forms.ComboBox
$cmbTarget.DropDownStyle = 'DropDownList'
$cmbTarget.Location = New-Object System.Drawing.Point(8, ($y + 28))
$cmbTarget.Size = New-Object System.Drawing.Size(520, 30)
$p.Controls.Add($cmbTarget)

$y += 58

# 按钮
$btnSet = New-Object System.Windows.Forms.Button
$btnSet.Text = '设置图标'
$btnSet.Location = New-Object System.Drawing.Point(8, $y)
$btnSet.Size = New-Object System.Drawing.Size(150, 42)
$p.Controls.Add($btnSet)

$btnVerify = New-Object System.Windows.Forms.Button
$btnVerify.Text = '验证效果'
$btnVerify.Location = New-Object System.Drawing.Point(170, $y)
$btnVerify.Size = New-Object System.Drawing.Size(150, 42)
$p.Controls.Add($btnVerify)

# 保证滚动范围包含底部按钮并留出余量，避免窗口变矮时按钮滚不到/被裁
$split.Panel2.AutoScrollMinSize = New-Object System.Drawing.Size(0, ($y + 60))

# ============================================================
# Tab 2：历史与回滚
# ============================================================
$tab2 = New-Object System.Windows.Forms.TabPage
$tab2.Text = '历史与回滚'
[void]$tab.TabPages.Add($tab2)

$histList = New-Object System.Windows.Forms.ListView
$histList.Dock = 'Fill'
$histList.View = 'Details'
$histList.FullRowSelect = $true
$histList.GridLines = $true
$histList.MultiSelect = $false
[void]$histList.Columns.Add('时间', 190)
[void]$histList.Columns.Add('类型', 130)
[void]$histList.Columns.Add('扩展名', 100)
[void]$histList.Columns.Add('描述', 480)
[void]$histList.Columns.Add('状态', 100)
$tab2.Controls.Add($histList)

$histBar = New-Object System.Windows.Forms.Panel
$histBar.Dock = 'Bottom'
$histBar.Height = 80
$tab2.Controls.Add($histBar)

$btnRollbackSingle = New-Object System.Windows.Forms.Button
$btnRollbackSingle.Text = '单项回滚'
$btnRollbackSingle.Location = New-Object System.Drawing.Point(12, 20)
$btnRollbackSingle.Size = New-Object System.Drawing.Size(120, 44)
$histBar.Controls.Add($btnRollbackSingle)

$lblDate = New-Object System.Windows.Forms.Label
$lblDate.Text = '按日期回滚（撤销该日及之后）：'
$lblDate.Location = New-Object System.Drawing.Point(144, 32)
$lblDate.AutoSize = $true
$histBar.Controls.Add($lblDate)

$datePicker = New-Object System.Windows.Forms.DateTimePicker
$datePicker.Format = 'Short'
$datePicker.Location = New-Object System.Drawing.Point(375, 27)
$datePicker.Size = New-Object System.Drawing.Size(130, 30)
$histBar.Controls.Add($datePicker)

$btnRollbackDate = New-Object System.Windows.Forms.Button
$btnRollbackDate.Text = '按日期回滚'
$btnRollbackDate.Location = New-Object System.Drawing.Point(520, 20)
$btnRollbackDate.Size = New-Object System.Drawing.Size(120, 44)
$histBar.Controls.Add($btnRollbackDate)

$btnRestoreAll = New-Object System.Windows.Forms.Button
$btnRestoreAll.Text = '全部恢复'
$btnRestoreAll.Location = New-Object System.Drawing.Point(650, 20)
$btnRestoreAll.Size = New-Object System.Drawing.Size(120, 44)
$histBar.Controls.Add($btnRestoreAll)

# ============================================================
# Tab 3：移动
# ============================================================
$tab3 = New-Object System.Windows.Forms.TabPage
$tab3.Text = '移动与迁移'
[void]$tab.TabPages.Add($tab3)

$txtMoveInfo = New-Object System.Windows.Forms.TextBox
$txtMoveInfo.Multiline = $true
$txtMoveInfo.ReadOnly = $true
$txtMoveInfo.ScrollBars = 'Vertical'
$txtMoveInfo.Location = New-Object System.Drawing.Point(16, 16)
$txtMoveInfo.Size = New-Object System.Drawing.Size(760, 420)
$txtMoveInfo.Text = @"
【移动前】使用「移动准备」
- 将撤销本工具当前设置的图标关联，使注册表恢复到首次使用前状态。
- Windows 将暂时恢复原有图标。
- 移动准备不会删除：图标配置、图标资源路径、首次使用前快照、操作历史、回滚备份。

【移动后】
- 将整个版本文件夹移动到新位置。
- 启动本软件，使用「重新应用图标设置」。
- 软件会根据新位置重新计算内部图标的绝对路径，并重新诊断与设置。
- 软件目录外图标仍使用原绝对路径；若外部图标也移动了，请重新选择。

注意：重新应用仍会执行完整诊断、影响范围分析与确认。
"@
$tab3.Controls.Add($txtMoveInfo)

$btnMovePrepare = New-Object System.Windows.Forms.Button
$btnMovePrepare.Text = '移动准备'
$btnMovePrepare.Location = New-Object System.Drawing.Point(16, 452)
$btnMovePrepare.Size = New-Object System.Drawing.Size(160, 44)
$tab3.Controls.Add($btnMovePrepare)

$btnReapply = New-Object System.Windows.Forms.Button
$btnReapply.Text = '重新应用图标设置'
$btnReapply.Location = New-Object System.Drawing.Point(190, 452)
$btnReapply.Size = New-Object System.Drawing.Size(200, 44)
$tab3.Controls.Add($btnReapply)

# ============================================================
# 刷新函数
# ============================================================
function Refresh-ExtensionList {
    $extList.Items.Clear()
    foreach ($e in @(Get-ConfigExtensions)) {
        $mark = if ($e.Applied) { '  [已应用]' } else { '  [未应用]' }
        [void]$extList.Items.Add($e.Extension + $mark)
    }
}

function Refresh-HistoryList {
    $histList.Items.Clear()
    $history = Read-History
    if ($null -eq $history) { return }
    $ops = @($history.Operations)
    for ($i = 0; $i -lt $ops.Count; $i++) {
        $o = $ops[$i]
        $item = New-Object System.Windows.Forms.ListViewItem
        $item.Text = $o.Timestamp
        [void]$item.SubItems.Add($o.Type)
        [void]$item.SubItems.Add($o.Extension)
        [void]$item.SubItems.Add($o.Description)
        [void]$item.SubItems.Add($o.Status)
        $item.Tag = $o.Id
        [void]$histList.Items.Add($item)
    }
    if ($histList.Items.Count -gt 0) {
        $histList.Items[$histList.Items.Count - 1].Selected = $true
        $histList.EnsureVisible($histList.Items.Count - 1)
    }
}

function Update-IconControls {
    param([string]$Path)
    $numIndex.Maximum = 0
    $lblIconCount.Text = '共 0 个图标'
    $picPreview.Image = $null
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        $lblIconCount.Text = '文件不存在'
        return
    }
    $count = Get-IconCount $Path
    if ($count -le 0) {
        $lblIconCount.Text = '无法提取图标（无效文件）'
        return
    }
    $lblIconCount.Text = "共 $count 个图标"
    $numIndex.Maximum = ($count - 1)
    if ([int]$numIndex.Value -gt ($count - 1)) { $numIndex.Value = 0 }
    $bmp = Get-IconBitmap $Path ([int]$numIndex.Value)
    if ($null -ne $bmp) {
        $old = $picPreview.Image
        $picPreview.Image = $bmp
        if ($null -ne $old) { $old.Dispose() }
    }
}

function Load-IconToControls {
    param([string]$Path)
    $txtIcon.Text = $Path
    Update-IconControls $Path
}

function Run-Diagnose {
    $ext = $txtExt.Text.Trim()
    if (-not (Test-ValidExtension $ext)) {
        Show-Error '扩展名格式不正确。示例：.md、.txt'
        return
    }
    $script:CurrentExt = (Normalize-Extension $ext)
    try {
        Set-Status "正在诊断 $script:CurrentExt ..."
        $diag = Get-ExtensionDiagnosis $script:CurrentExt
        $script:CurrentDiag = $diag
        $rec = Select-TargetLocation $diag
        $script:CurrentRec = $rec

        $txtDiag.Text = Format-DiagnosisText $diag
        $lblRecVal.Text = "推荐：$($rec.Location)  ->  $($rec.SubKey)`n原因：$($rec.Reason)`n影响：$($rec.Impact)"

        # 填充位置下拉
        $cmbTarget.Items.Clear()
        foreach ($alt in @($rec.Alternatives)) {
            [void]$cmbTarget.Items.Add($alt)
        }
        $cmbTarget.DisplayMember = 'Label'
        if ($cmbTarget.Items.Count -gt 0) {
            $selIdx = 0
            for ($i = 0; $i -lt $cmbTarget.Items.Count; $i++) {
                if ($cmbTarget.Items[$i].Location -eq $rec.Location -and $cmbTarget.Items[$i].ProgId -eq $rec.ProgId) { $selIdx = $i }
            }
            $cmbTarget.SelectedIndex = $selIdx
        }
        Set-Status '诊断完成'
    }
    catch {
        Set-Status '诊断失败'
        Show-Error $_.Exception.Message
    }
}

function Select-Extension {
    param([string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return }
    $ext = $Raw.Trim()
    if ($ext -match '^(\.[a-z0-9][a-z0-9._-]*)\s+\[.*\]$') {
        $ext = $Matches[1]
    }
    $txtExt.Text = $ext
    $entry = Get-ConfigEntry $ext
    if ($null -ne $entry) {
        $abs = Resolve-StoredIconPath $entry.IconPath ([bool]$entry.IsExternal)
        Load-IconToControls $abs
        $numIndex.Value = [int]$entry.IconIndex
    }
    else {
        $txtIcon.Text = ''
        $picPreview.Image = $null
    }
    Run-Diagnose
}

# ============================================================
# 事件
# ============================================================
$btnAdd.Add_Click({
    $answer = [Microsoft.VisualBasic.Interaction]::InputBox('请输入扩展名，例如 .md', '添加扩展名', '.')
    if ([string]::IsNullOrWhiteSpace($answer)) { return }
    if (-not (Test-ValidExtension $answer)) {
        Show-Error '扩展名格式不正确。示例：.md、.txt'
        return
    }
    $ext = Normalize-Extension $answer
    $txtExt.Text = $ext
    Run-Diagnose
})

$btnRemove.Add_Click({
    if ($null -eq $script:CurrentExt) { Show-Error '请先选择要删除的扩展名。'; return }
    $entry = Get-ConfigEntry $script:CurrentExt
    $warn = ''
    if ($null -ne $entry -and $entry.TargetLocation -eq 'ProgId' -and $entry.TargetProgId) {
        $diag = Get-ExtensionDiagnosis $script:CurrentExt
        $shared = @($diag.SharedExtensions)
        if ($shared.Count -gt 0) {
            $warn = "`n`n警告：该扩展名以 ProgID（$($entry.TargetProgId)）级方式管理，删除将恢复该 ProgID 的图标，可能影响共用它的扩展名：$($shared -join ', ')"
        }
    }
    $r = Show-Confirm "删除扩展名 $($script:CurrentExt) 并恢复其图标到原始状态？$warn"
    if ($r -ne 'Yes') { return }
    try {
        $plan = Get-ExtensionRestorePlan $script:CurrentExt
        $done = Run-Plan -Plan $plan -Type 'RemoveExtension' -Description "删除扩展名 $($script:CurrentExt) 并恢复其图标"
        if ($done) {
            # 关键：回滚成功后必须同步删除配置记录，否则重新应用时已删除的扩展名会被再次设置
            Remove-ConfigExtension $script:CurrentExt
            Set-Status '已删除扩展名'
        }
        Refresh-ExtensionList
        Refresh-HistoryList
    }
    catch { Show-Error $_.Exception.Message }
})

$extList.Add_SelectedIndexChanged({
    if ($extList.SelectedItem -ne $null) {
        Select-Extension $extList.SelectedItem.ToString()
    }
})

$btnDiagnose.Add_Click({ Run-Diagnose })

$btnAssets.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = '选择图标文件'
    $dlg.Filter = '图标文件 (*.ico;*.exe;*.dll)|*.ico;*.exe;*.dll|所有文件 (*.*)|*.*'
    if ([IO.Directory]::Exists($script:AssetsDir)) { $dlg.InitialDirectory = $script:AssetsDir }
    if ($dlg.ShowDialog() -eq 'OK') { Load-IconToControls $dlg.FileName }
})

$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = '选择图标文件（软件目录外）'
    $dlg.Filter = '图标文件 (*.ico;*.exe;*.dll)|*.ico;*.exe;*.dll|所有文件 (*.*)|*.*'
    if ($dlg.ShowDialog() -eq 'OK') { Load-IconToControls $dlg.FileName }
})

$txtIcon.Add_Leave({ Update-IconControls $txtIcon.Text.Trim() })

$numIndex.Add_ValueChanged({
    if (-not [string]::IsNullOrWhiteSpace($txtIcon.Text)) {
        $bmp = Get-IconBitmap $txtIcon.Text.Trim() ([int]$numIndex.Value)
        if ($null -ne $bmp) {
            $old = $picPreview.Image
            $picPreview.Image = $bmp
            if ($null -ne $old) { $old.Dispose() }
        }
    }
})

# 回滚计划统一执行（处理「被外部修改」确认）
function Run-Plan {
    param($Plan, [string]$Type, [string]$Description)
    if ($Plan.HasConflict) {
        $msg = if ($Plan.Conflicts) { ($Plan.Conflicts -join "`n") } else { '存在冲突，无法执行。' }
        Show-Error $msg
        return $false
    }
    $skip = @()
    if ($Plan.NeedsConfirmation) {
        $details = @()
        foreach ($c in @($Plan.Changes)) {
            if ($c.NeedsConfirm) {
                $details += ("  值 [$($c.SubKey)] 当前已被其他程序修改")
            }
        }
        $q = "检测到以下注册表值已被其他程序修改：`n" + ($details -join "`n") + "`n`n是否恢复为本工具的原始值？`n选「否」则保留当前值（跳过这些项）。"
        $r = Show-Confirm3 $q '外部修改检测'
        if ($r -eq 'Cancel') { return $false }
        if ($r -eq 'No') {
            foreach ($c in @($Plan.Changes)) {
                if ($c.NeedsConfirm) { $skip += (Get-StateKey $c.SubKey $c.ValueName) }
            }
        }
    }
    Invoke-Plan $Plan $Type $Description $skip | Out-Null
    if ($Type -eq 'RestoreAll') {
        # 全部恢复后注册表已还原，同步将配置中的 Applied 置为 false，避免状态不一致
        Set-AllConfigApplied $false
    }
    Refresh-ExtensionList
    Refresh-HistoryList
    return $true
}

$btnSet.Add_Click({
    $ext = $txtExt.Text.Trim()
    if (-not (Test-ValidExtension $ext)) { Show-Error '请先输入有效扩展名。'; return }
    $ext = Normalize-Extension $ext
    $iconPath = $txtIcon.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($iconPath)) { Show-Error '请选择图标文件。'; return }
    if (-not (Test-IconFile $iconPath)) { Show-Error "图标文件不存在或无效：$iconPath"; return }

    if ($null -eq $script:CurrentDiag -or $script:CurrentExt -ne $ext) {
        $script:CurrentExt = $ext
        $script:CurrentDiag = Get-ExtensionDiagnosis $ext
        $script:CurrentRec = Select-TargetLocation $script:CurrentDiag
    }

    $loc = 'Extension'
    $progId = ''
    if ($cmbTarget.SelectedItem -ne $null) {
        $loc = $cmbTarget.SelectedItem.Location
        $progId = $cmbTarget.SelectedItem.ProgId
    }
    else {
        $loc = $script:CurrentRec.Location
        $progId = $script:CurrentRec.ProgId
    }

    $warnText = ''
    $rec = Select-TargetLocation $script:CurrentDiag
    if ($loc -eq $rec.Location -and $progId -eq $rec.ProgId -and $rec.Warnings.Count -gt 0) {
        $warnText = "`n`n注意：$($rec.Warnings -join ' ')"
    }
    elseif ($loc -eq 'ProgId') {
        $diag = $script:CurrentDiag
        if ($diag.SharedExtensions.Count -gt 0) {
            $warnText = "`n`n警告：ProgID $($diag.EffectiveProgId) 被以下扩展名共用，修改将影响它们：$($diag.SharedExtensions -join ', ')"
        }
    }

    $msg = "即将为 $ext 设置图标：`n文件：$iconPath`n索引：$([int]$numIndex.Value)`n位置：$loc $(if ($progId) { "($progId)" })`n影响：$($script:CurrentRec.Impact)$warnText`n`n确认执行？"
    $r = Show-Confirm $msg
    if ($r -ne 'Yes') { return }

    try {
        Set-Status "正在设置 $ext 图标..."
        $null = Set-ExtensionIcon -Extension $ext -IconAbsolutePath $iconPath -IconIndex ([int]$numIndex.Value) -TargetLocation $loc -TargetProgId $progId
        Refresh-ExtensionList
        Refresh-HistoryList
        Set-Status '设置完成'
        Show-Info "已设置 $ext 的图标。`n如果资源管理器未立即刷新，请稍后或重新打开资源管理器窗口。"
    }
    catch {
        Set-Status '设置失败'
        Show-Error $_.Exception.Message
    }
})

$btnVerify.Add_Click({
    $ext = $txtExt.Text.Trim()
    if (-not (Test-ValidExtension $ext)) { Show-Error '请先输入有效扩展名。'; return }
    $ext = Normalize-Extension $ext
    $eff = Get-EffectiveDefaultIcon $ext
    $prog = Get-EffectiveProgId $ext
    $msg = "扩展名：$ext`n有效 ProgID：$(if ($prog) { $prog } else { '(无)' })`n"
    if ($eff) {
        $msg += "当前实际图标：$($eff.Path)`n索引：$($eff.Index)`n文件有效：$(Test-IconFile $eff.Path)`n"
    } else {
        $msg += "当前实际图标：(无法获取)`n"
    }
    $msg += "`n提示：若图标未立即变化，请重新打开资源管理器窗口后再次查看。"
    Show-Info $msg
})

$btnRollbackSingle.Add_Click({
    if ($histList.SelectedItems.Count -eq 0) { Show-Error '请先在历史列表中选择一条操作。'; return }
    $opId = $histList.SelectedItems[0].Tag
    $r = Show-Confirm "确定回滚该条操作？"
    if ($r -ne 'Yes') { return }
    try {
        $plan = Get-SingleRollbackPlan $opId
        if ($plan.HasConflict) {
            Show-Error ($plan.Conflicts -join "`n")
            return
        }
        Run-Plan -Plan $plan -Type 'RollbackSingle' -Description "单项回滚：$opId"
        Set-Status '单项回滚完成'
    }
    catch { Show-Error $_.Exception.Message }
})

$btnRollbackDate.Add_Click({
    $d = $datePicker.Value
    $r = Show-Confirm "将恢复到 $($d.ToString('yyyy-MM-dd')) 开始之前的状态（撤销该日及之后的所有操作）。确定？"
    if ($r -ne 'Yes') { return }
    try {
        $plan = Get-DateRollbackPlan $d
        Run-Plan -Plan $plan -Type 'RollbackDate' -Description "按日期回滚：恢复到 $($d.ToString('yyyy-MM-dd')) 之前"
        Set-Status '按日期回滚完成'
    }
    catch { Show-Error $_.Exception.Message }
})

$btnRestoreAll.Add_Click({
    $r = Show-Confirm '将恢复到首次使用本工具之前的原始注册表状态。确定？'
    if ($r -ne 'Yes') { return }
    try {
        $plan = Get-FullRestorePlan
        Run-Plan -Plan $plan -Type 'RestoreAll' -Description '全部恢复：恢复到首次使用前状态'
        Set-Status '全部恢复完成'
    }
    catch { Show-Error $_.Exception.Message }
})

$btnMovePrepare.Add_Click({
    $exts = @(Get-ConfigExtensions)
    $names = if ($exts.Count -gt 0) { ($exts | ForEach-Object { $_.Extension }) -join ', ' } else { '(无)' }
    $msg = "当前由本工具管理的扩展名：$names`n`n移动准备将撤销本工具当前设置的图标关联，Windows 将暂时恢复原有图标。`n移动后需重新启动软件并「重新应用图标设置」。`n`n不会删除：配置、图标路径、首次快照、历史、备份。`n`n确定执行？"
    $r = Show-Confirm $msg
    if ($r -ne 'Yes') { return }
    try {
        Set-Status '正在执行移动准备...'
        $null = Invoke-MovePrepare
        Refresh-ExtensionList
        Refresh-HistoryList
        Set-Status '移动准备完成'
        Show-Info '移动准备完成。现在可以整体移动本版本文件夹。移动后请启动软件并「重新应用图标设置」。'
    }
    catch { Set-Status '移动准备失败'; Show-Error $_.Exception.Message }
})

$btnReapply.Add_Click({
    $summary = @(Get-ReapplySummary)
    if ($summary.Count -eq 0) { Show-Error '当前没有已管理的扩展名。'; return }
    $lines = @()
    foreach ($s in $summary) {
        $valid = if ($s.IconValid) { '有效' } else { '无效/缺失' }
        $lines += ("- $($s.Extension)：图标[$valid] $($s.IconPath)")
        $lines += ("    推荐位置：$($s.RecommendedLocation)；影响：$($s.Impact)")
        if ($s.Warnings.Count -gt 0) { $lines += ("    注意：$($s.Warnings -join ' ')") }
    }
    $msg = "将根据新位置重新诊断并应用以下扩展名的图标：`n" + ($lines -join "`n") + "`n`n确定执行？"
    $r = Show-Confirm $msg
    if ($r -ne 'Yes') { return }
    try {
        Set-Status '正在重新应用图标设置...'
        $results = @(Invoke-Reapply)
        $okCount = (@($results | Where-Object { $_.Ok })).Count
        $failCount = (@($results | Where-Object { -not $_.Ok })).Count
        Refresh-ExtensionList
        Refresh-HistoryList
        Set-Status "重新应用完成：成功 $okCount，失败 $failCount"
        $failLines = ($results | Where-Object { -not $_.Ok } | ForEach-Object { "- $($_.Extension)：$($_.Message)" }) -join "`n"
        if ($failCount -gt 0) {
            Show-Error "部分扩展名重新应用失败：`n$failLines"
        } else {
            Show-Info '已重新应用全部扩展名的图标设置。'
        }
    }
    catch { Set-Status '重新应用失败'; Show-Error $_.Exception.Message }
})

$form.Add_Shown({
    Refresh-ExtensionList
    Refresh-HistoryList
    $datePicker.Value = (Get-Date)
    if ($recovered.Count -gt 0) {
        Show-Info "检测到 $($recovered.Count) 条上次未完成的操作记录，已自动核对注册表实际状态并纳入历史。"
    }
    Set-Status '就绪'
})

# ============================================================
# 运行
# ============================================================
try {
    [void]$form.ShowDialog()
}
catch {
    $msg = "运行出错：$($_.Exception.Message)"
    try { [System.Windows.Forms.MessageBox]::Show($msg, 'FileIconHandler', 'OK', 'Error') | Out-Null } catch { }
    Write-Output $msg
}

#requires -Version 5.1
<#
    FileIconHandler 扩展测试（深度回滚 / 异常 / 边界）。
    隔离环境：临时数据目录 + 假扩展名（.zzfihA..H），不触碰真实文件关联。
    用法：powershell.exe -NoProfile -ExecutionPolicy Bypass -File Tests\Run-Tests-Extended.ps1
#>

$ErrorActionPreference = 'Stop'

$script:EnginePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Engine.ps1'
if (-not (Test-Path -LiteralPath $script:EnginePath)) { $script:EnginePath = Join-Path $PSScriptRoot '..\Engine.ps1' }
. $script:EnginePath

$script:Results = New-Object System.Collections.ArrayList
$script:Pass = 0
$script:Fail = 0

function Assert-True {
    param([bool]$Condition, [string]$Name)
    if ($Condition) { $script:Pass++; [void]$script:Results.Add("PASS  $Name") }
    else { $script:Fail++; [void]$script:Results.Add("FAIL  $Name") }
}
function Assert-Equal {
    param($Expected, $Actual, [string]$Name)
    if ($Expected -eq $Actual) { $script:Pass++; [void]$script:Results.Add("PASS  $Name") }
    else { $script:Fail++; [void]$script:Results.Add("FAIL  $Name  (expected='$Expected' actual='$Actual')") }
}
function Assert-Throws {
    param([scriptblock]$Script, [string]$Name)
    try { & $Script; $script:Fail++; [void]$script:Results.Add("FAIL  $Name  (未抛出异常)") }
    catch { $script:Pass++; [void]$script:Results.Add("PASS  $Name") }
}

Add-Type -AssemblyName System.Drawing

function New-TestIcon {
    param([string]$Path)
    $bmp = New-Object System.Drawing.Bitmap 32,32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.Clear([System.Drawing.Color]::Blue); $g.Dispose()
    $h = $bmp.GetHicon(); $ic = [System.Drawing.Icon]::FromHandle($h)
    $fs = [IO.File]::Create($Path); $ic.Save($fs); $fs.Close(); $ic.Dispose()
    [FileIconHandler.NativeMethods]::DestroyIcon($h) | Out-Null
    $bmp.Dispose()
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("FIH_Ext_" + [guid]::NewGuid().ToString('N'))
$tempAssets = Join-Path $tempRoot 'Assets'
[IO.Directory]::CreateDirectory($tempAssets) | Out-Null
$ico1 = Join-Path $tempAssets 'a.ico'; New-TestIcon $ico1
$ico2 = Join-Path $tempAssets 'b.ico'; New-TestIcon $ico2
$externalIco = Join-Path ([IO.Path]::GetTempPath()) ("FIH_ext_" + [guid]::NewGuid().ToString('N') + '.ico'); New-TestIcon $externalIco

Initialize-Engine -RootPath $tempRoot | Out-Null

function Remove-TestKey([string]$SubKey) {
    if ([string]::IsNullOrWhiteSpace($SubKey)) { return }
    if (Test-RegKeyExists $SubKey) { (Get-RegBaseKey 'HKCU').DeleteSubKeyTree($SubKey, $false) }
}

function Remove-TestExtKey([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return }
    Remove-TestKey "Software\Classes\$Name"
}

# 每轮运行使用唯一假扩展名，进一步避免与真实文件关联冲突
$rid = [guid]::NewGuid().ToString('N').Substring(0, 12)

# 预声明测试扩展名/ProgID/临时目录变量，避免 finally 清理时变量未初始化导致二次报错
$eA=$eB=$eC=$eD=$eE=$eF=$eF2=$eF3=$eG=$eH=$eI=$eP1=$eP2=$prog=$null
$eJ1=$eJ2=$progJ=$eK1=$eK2=$eK3=$progK=$null
$tempRoot2 = $null

try {

# ============================================================
# A. 重复修改同一扩展名 + 回滚顺序 + 依赖冲突
# ============================================================
$eA = ".zzfihA$rid"; $kA = "Software\Classes\$eA\DefaultIcon"
Remove-TestKey "Software\Classes\$eA"
$null = Set-ExtensionIcon -Extension $eA -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''
$null = Set-ExtensionIcon -Extension $eA -IconAbsolutePath $ico2 -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''

Assert-Equal ('"' + $ico2 + '",0') (Get-RegDefaultValue $kA) 'A: 二次设置后值为 icon2'

$h = Read-History
Assert-Equal 2 @($h.Operations).Count 'A: 历史有 2 条操作'
$op1 = @($h.Operations)[0]; $op2 = @($h.Operations)[1]

$plan1 = Get-SingleRollbackPlan $op1.Id
Assert-True ($plan1.HasConflict) 'A: 单项回滚 op1 检测到后续依赖冲突'

$plan2 = Get-SingleRollbackPlan $op2.Id
Assert-True (-not $plan2.HasConflict) 'A: 单项回滚 op2 无冲突'
Assert-Equal ('"' + $ico1 + '",0') $plan2.Changes[0].Target.Data 'A: op2 回滚目标为 icon1'

$null = Invoke-RollbackSingle $op2.Id
Assert-Equal ('"' + $ico1 + '",0') (Get-RegDefaultValue $kA) 'A: 单项回滚 op2 后值为 icon1'

$null = Invoke-RestoreAll
Assert-True (-not (Test-RegKeyExists "Software\Classes\$eA")) 'A: 全部恢复后扩展名键被删除'

# ============================================================
# B. 不同扩展名相互独立
# ============================================================
$eB = ".zzfihB$rid"; $eC = ".zzfihC$rid"
Remove-TestKey "Software\Classes\$eB"; Remove-TestKey "Software\Classes\$eC"
$null = Set-ExtensionIcon -Extension $eB -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''
$null = Set-ExtensionIcon -Extension $eC -IconAbsolutePath $ico2 -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''
Assert-Equal ('"' + $ico1 + '",0') (Get-RegDefaultValue "Software\Classes\$eB\DefaultIcon") 'B: B 图标正确'
Assert-Equal ('"' + $ico2 + '",0') (Get-RegDefaultValue "Software\Classes\$eC\DefaultIcon") 'B: C 图标正确'

$null = Invoke-RemoveExtension $eB
Assert-True (-not (Test-RegKeyExists "Software\Classes\$eB")) 'B: 删除 B 后 B 键被移除'
Assert-Equal ('"' + $ico2 + '",0') (Get-RegDefaultValue "Software\Classes\$eC\DefaultIcon") 'B: 删除 B 不影响 C'
$null = Invoke-RestoreAll
Assert-True (-not (Test-RegKeyExists "Software\Classes\$eC")) 'B: 全部恢复后 C 键被移除'

# ============================================================
# C. 外部软件修改注册表值 -> NeedsConfirm 检测
# ============================================================
$eD = ".zzfihD$rid"; $kD = "Software\Classes\$eD\DefaultIcon"
Remove-TestKey "Software\Classes\$eD"
$null = Set-ExtensionIcon -Extension $eD -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''
Set-RegValue -SubKey $kD -ValueName '' -Data '"C:\windows\system32\shell32.dll,0"' -Kind 'String'
$planD = Get-FullRestorePlan
$chgD = @($planD.Changes | Where-Object { $_.SubKey -eq $kD })[0]
Assert-True ($planD.NeedsConfirmation) 'C: 外部修改被检测到（NeedsConfirmation）'
Assert-True ($chgD.NeedsConfirm) 'C: 对应变更 NeedsConfirm=true'
$null = Invoke-Plan $planD 'RestoreAll' 'test'
Assert-True (-not (Test-RegKeyExists "Software\Classes\$eD")) 'C: 恢复后键被删除（覆盖外部修改）'

# ============================================================
# D. 外部删除值/键后恢复
# ============================================================
$eE = ".zzfihE$rid"; $kE = "Software\Classes\$eE\DefaultIcon"
Remove-TestKey "Software\Classes\$eE"
$null = Set-ExtensionIcon -Extension $eE -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''
Remove-RegValue $kE '' 'HKCU'
Remove-RegKeyIfEmpty $kE | Out-Null
Remove-RegKeyIfEmpty "Software\Classes\$eE" | Out-Null
$planE = Get-FullRestorePlan
Assert-True ($planE.NeedsConfirmation) 'D: 外部删除被检测到'
$null = Invoke-Plan $planE 'RestoreAll' 'test'
Assert-True (-not (Test-RegKeyExists "Software\Classes\$eE")) 'D: 恢复后无残留'

# ============================================================
# E. 中断恢复（Pending 操作）
# ============================================================
$eF = ".zzfihF$rid"; $kF = "Software\Classes\$eF\DefaultIcon"
Remove-TestKey "Software\Classes\$eF"
$null = New-RegKey $kF
Set-RegValue -SubKey $kF -ValueName '' -Data '"C:\fake\f.ico",0' -Kind 'String'
$pendingOp = [pscustomobject]@{
    Id = 'opPending'; Timestamp = (Get-Timestamp); Type = 'SetIcon'; Extension = $eF
    Description = 'test pending'; Status = 'Pending'
    Changes = @([pscustomobject]@{ SubKey = $kF; ValueName = ''; Hive = 'HKCU'; Before = (New-State $true $false '' ''); After = (New-State $true $true 'String' '"C:\fake\f.ico",0'); CreatedKeys = @($kF) })
}
Write-History ([pscustomobject]@{ SchemaVersion = 1; Operations = @($pendingOp) })
$rec = @(Recover-PendingOperations)
Assert-Equal 1 $rec.Count 'E: 发现 1 条 Pending'
$hF = Read-History
$opF = @($hF.Operations)[0]
Assert-Equal 'Completed' $opF.Status 'E: 恢复后状态 Completed'
Assert-True ([bool]$opF.Recovered) 'E: Recovered 标记为 true'
Assert-Equal '"C:\fake\f.ico",0' $opF.Changes[0].After.Data 'E: After 反映实际注册表状态'
Remove-TestKey "Software\Classes\$eF"

# E2. 完全未执行（Pending 但注册表无任何改动）
$eF2 = ".zzfihF2$rid"; $kF2 = "Software\Classes\$eF2\DefaultIcon"
Remove-TestKey "Software\Classes\$eF2"
$pendingOp2 = [pscustomobject]@{
    Id = 'opPending2'; Timestamp = (Get-Timestamp); Type = 'SetIcon'; Extension = $eF2
    Description = 'test pending not executed'; Status = 'Pending'
    Changes = @([pscustomobject]@{ SubKey = $kF2; ValueName = ''; Hive = 'HKCU'; Before = (New-State $true $false '' ''); After = (New-State $true $true 'String' '"C:\fake\f2.ico",0'); CreatedKeys = @($kF2) })
}
Write-History ([pscustomobject]@{ SchemaVersion = 1; Operations = @($pendingOp2) })
$null = @(Recover-PendingOperations)
$opF2 = @((Read-History).Operations)[0]
Assert-Equal 'NotExecuted' $opF2.Status 'E2: 完全未执行 -> NotExecuted'
Assert-Equal 0 ([int]$opF2.AppliedCount) 'E2: AppliedCount = 0'
Remove-TestKey "Software\Classes\$eF2"

# E3. 部分执行（多个改动只落地了一部分）
$eF3 = ".zzfihF3$rid"; $kF3 = "Software\Classes\$eF3\DefaultIcon"; $kF3b = "Software\Classes\$eF3\Other"
Remove-TestKey "Software\Classes\$eF3"
$null = New-RegKey $kF3
Set-RegValue -SubKey $kF3 -ValueName '' -Data '"C:\fake\f3.ico",0' -Kind 'String'
$pendingOp3 = [pscustomobject]@{
    Id = 'opPending3'; Timestamp = (Get-Timestamp); Type = 'SetIcon'; Extension = $eF3
    Description = 'test pending partial'; Status = 'Pending'
    Changes = @(
        [pscustomobject]@{ SubKey = $kF3; ValueName = ''; Hive = 'HKCU'; Before = (New-State $true $false '' ''); After = (New-State $true $true 'String' '"C:\fake\f3.ico",0'); CreatedKeys = @($kF3) },
        [pscustomobject]@{ SubKey = $kF3b; ValueName = ''; Hive = 'HKCU'; Before = (New-State $true $false '' ''); After = (New-State $true $true 'String' '"C:\fake\f3b.ico",0'); CreatedKeys = @($kF3b) }
    )
}
Write-History ([pscustomobject]@{ SchemaVersion = 1; Operations = @($pendingOp3) })
$null = @(Recover-PendingOperations)
$opF3 = @((Read-History).Operations)[0]
Assert-Equal 'Partial' $opF3.Status 'E3: 部分执行 -> Partial'
Assert-Equal 1 ([int]$opF3.AppliedCount) 'E3: AppliedCount = 1'
Remove-TestKey "Software\Classes\$eF3"

# ============================================================
# F. 备份缺失 / 损坏
# ============================================================
$eG = ".zzfihG$rid"
Remove-TestKey "Software\Classes\$eG"
$null = Set-ExtensionIcon -Extension $eG -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''
# 损坏 store.json
[IO.File]::WriteAllText($script:StorePath, 'this is not valid json {', (New-Object System.Text.UTF8Encoding($true)))
Assert-Throws { $null = Read-Store } 'F: 损坏 store.json 读取抛错'
# 缺失 store.json（但历史/配置仍在）
[IO.File]::Delete($script:StorePath)
Assert-Throws { $null = Get-FullRestorePlan } 'F: 缺失 store.json 时全部恢复抛错（不假装成功）'

# ============================================================
# G. 移动流程（准备 -> 移动 -> 重新应用 -> 全部恢复）
# ============================================================
$tempRoot2 = Join-Path ([IO.Path]::GetTempPath()) ("FIH_Moved_" + [guid]::NewGuid().ToString('N'))
try {
    $eH = ".zzfihH$rid"
    # 重新初始化到 root（清掉 F 段损坏的状态）
    # 直接重建干净环境
    $cfg = Read-Config
    # 手动设置一个内部图标扩展
    Remove-TestKey "Software\Classes\$eH"
    # 清空 F 段影响：重建 store/history/config
    Write-Store (Get-EmptyStore)
    Write-History (Get-EmptyHistory)
    Write-Config (Get-EmptyConfig)

    $null = Set-ExtensionIcon -Extension $eH -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''
    Assert-Equal ('"' + [IO.Path]::GetFullPath($ico1) + '",0') (Get-RegDefaultValue "Software\Classes\$eH\DefaultIcon") 'G: 设置后指向 root 内部图标'

    # 移动准备
    $null = Invoke-MovePrepare
    Assert-True (-not (Test-RegKeyExists "Software\Classes\$eH")) 'G: 移动准备后注册表恢复'
    Assert-True (@(Get-ConfigExtensions).Count -gt 0) 'G: 移动准备保留配置'
    Assert-True (@(Read-History).Operations.Count -gt 0) 'G: 移动准备保留历史'

    # 模拟移动：复制整个目录到 root2
    [IO.Directory]::CreateDirectory($tempRoot2) | Out-Null
    foreach ($name in @('Assets', 'Data')) {
        $src = Join-Path $tempRoot $name
        if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination $tempRoot2 -Recurse -Force }
    }
    # 切到新根
    Initialize-Engine -RootPath $tempRoot2 | Out-Null

    $summary = @(Get-ReapplySummary)
    Assert-True ($summary.Count -eq 1) 'G: 重新应用前摘要 1 条'
    Assert-True ($summary[0].IconValid) 'G: 移动后内部图标仍有效'

    $resG = @(Invoke-Reapply)
    $expectedNew = '"' + (Resolve-StoredIconPath 'Assets\a.ico' $false) + '",0'
    Assert-Equal $expectedNew (Get-RegDefaultValue "Software\Classes\$eH\DefaultIcon") 'G: 重新应用后指向新位置图标'

    $null = Invoke-RestoreAll
    Assert-True (-not (Test-RegKeyExists "Software\Classes\$eH")) 'G: 移动后仍可全部恢复'
}
finally {
    Remove-TestKey "Software\Classes\$eH"
}

# ============================================================
# H. 外部图标文件丢失
# ============================================================
$eI = ".zzfihI$rid"
Remove-TestKey "Software\Classes\$eI"
Write-Store (Get-EmptyStore)
Write-History (Get-EmptyHistory)
Write-Config (Get-EmptyConfig)
$null = Set-ExtensionIcon -Extension $eI -IconAbsolutePath $externalIco -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''
# 删除外部图标
[IO.File]::Delete($externalIco)
$sumH = @(Get-ReapplySummary)
Assert-True (-not $sumH[0].IconValid) 'H: 外部图标丢失被识别为无效'
$resH = @(Invoke-Reapply)
Assert-True (-not $resH[0].Ok) 'H: 重新应用失败并给出提示'
Assert-True ($resH[0].Message -like '*不存在*' -or $resH[0].Message -like '*无效*') 'H: 失败信息包含原因'
Remove-TestKey "Software\Classes\$eI"

# ============================================================
# I. 共享 ProgID：删除其中一个扩展名不影响另一个
# ============================================================
$eP1 = ".zzfihP1$rid"; $eP2 = ".zzfihP2$rid"
$prog = "FileIconHandlerTestProg$rid"
Remove-TestKey "Software\Classes\$eP1"
Remove-TestKey "Software\Classes\$eP2"
Remove-TestKey "Software\Classes\$prog"
$null = Set-ExtensionIcon -Extension $eP1 -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'ProgId' -TargetProgId $prog
$null = Set-ExtensionIcon -Extension $eP2 -IconAbsolutePath $ico2 -IconIndex 0 -TargetLocation 'ProgId' -TargetProgId $prog
Assert-Equal ('"' + $ico2 + '",0') (Get-RegDefaultValue "Software\Classes\$prog\DefaultIcon") 'I: 共享 ProgID 键为最后设置值'

$null = Invoke-RemoveExtension $eP1
Assert-Equal ('"' + $ico2 + '",0') (Get-RegDefaultValue "Software\Classes\$prog\DefaultIcon") 'I: 删除 eP1 后共享键仍为 eP2 图标'
Assert-True ($null -eq (Get-ConfigEntry $eP1)) 'I: 删除 eP1 后配置移除'
Assert-True ($null -ne (Get-ConfigEntry $eP2)) 'I: eP2 配置仍在'

$null = Invoke-RemoveExtension $eP2
$stAfter = Get-RegValueState "Software\Classes\$prog\DefaultIcon" '' 'HKCU'
Assert-True (-not $stAfter.ValueExisted) 'I: 删除 eP2 后共享键值被移除'
Assert-True (-not (Test-RegKeyExists "Software\Classes\$prog")) 'I: 删除最后共享扩展名后 ProgID 键被清理'

# ============================================================
# J. 全部恢复 → 删除扩展名 → 再次应用（共享 ProgID 连续操作）
# ============================================================
$eJ1 = ".zzfihJ1$rid"; $eJ2 = ".zzfihJ2$rid"; $progJ = "FileIconHandlerTestProgJ$rid"
Remove-TestExtKey $eJ1
Remove-TestExtKey $eJ2
Remove-TestExtKey $progJ
Write-Store (Get-EmptyStore)
Write-History (Get-EmptyHistory)
Write-Config (Get-EmptyConfig)

$null = Set-ExtensionIcon -Extension $eJ1 -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'ProgId' -TargetProgId $progJ
$null = Set-ExtensionIcon -Extension $eJ2 -IconAbsolutePath $ico2 -IconIndex 0 -TargetLocation 'ProgId' -TargetProgId $progJ
Assert-Equal ('"' + $ico2 + '",0') (Get-RegDefaultValue "Software\Classes\$progJ\DefaultIcon") 'J: 共享 ProgID 为最后设置值'

$j1Entry = Get-ConfigEntry $eJ1
$j2Entry = Get-ConfigEntry $eJ2
Assert-True ($null -ne $j1Entry -and $j1Entry.Applied) 'J: 设置后 J1 Applied=true'
Assert-True ($null -ne $j2Entry -and $j2Entry.Applied) 'J: 设置后 J2 Applied=true'

# 全部恢复：注册表还原，且 Applied 必须同步置为 false
$null = Invoke-RestoreAll
Assert-True (-not (Test-RegKeyExists "Software\Classes\$progJ")) 'J: 全部恢复后 ProgID 键被移除'
$j1Entry = Get-ConfigEntry $eJ1
$j2Entry = Get-ConfigEntry $eJ2
Assert-True ($null -ne $j1Entry -and -not $j1Entry.Applied) 'J: 全部恢复后 J1 Applied=false'
Assert-True ($null -ne $j2Entry -and -not $j2Entry.Applied) 'J: 全部恢复后 J2 Applied=false'

# 删除 J1：此时所有扩展名均未应用，删除不应误写 J2 的图标
$null = Invoke-RemoveExtension $eJ1
Assert-True (-not (Test-RegKeyExists "Software\Classes\$progJ")) 'J: 删除 J1 后 ProgID 键仍未出现（未误写 J2 图标）'
Assert-True ($null -eq (Get-ConfigEntry $eJ1)) 'J: J1 配置已移除'
Assert-True ($null -ne (Get-ConfigEntry $eJ2)) 'J: J2 配置仍在'

# 再次应用：仅 J2 被重新应用，指向 icon2
$null = @(Invoke-Reapply)
Assert-Equal ('"' + $ico2 + '",0') (Get-RegDefaultValue "Software\Classes\$progJ\DefaultIcon") 'J: 重新应用后仅 J2 图标生效'
Assert-Equal 1 @(Get-ConfigExtensions).Count 'J: 重新应用后仅剩 1 个扩展名'

$null = Invoke-RestoreAll

# ============================================================
# K. 三个扩展名共用 ProgID，删除中间/其余项不影响仍在管理的扩展名
# ============================================================
$eK1 = ".zzfihK1$rid"; $eK2 = ".zzfihK2$rid"; $eK3 = ".zzfihK3$rid"; $progK = "FileIconHandlerTestProgK$rid"
Remove-TestExtKey $eK1
Remove-TestExtKey $eK2
Remove-TestExtKey $eK3
Remove-TestExtKey $progK
Write-Store (Get-EmptyStore)
Write-History (Get-EmptyHistory)
Write-Config (Get-EmptyConfig)

$null = Set-ExtensionIcon -Extension $eK1 -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'ProgId' -TargetProgId $progK
$null = Set-ExtensionIcon -Extension $eK2 -IconAbsolutePath $ico2 -IconIndex 0 -TargetLocation 'ProgId' -TargetProgId $progK
$null = Set-ExtensionIcon -Extension $eK3 -IconAbsolutePath $ico1 -IconIndex 0 -TargetLocation 'ProgId' -TargetProgId $progK
Assert-Equal ('"' + $ico1 + '",0') (Get-RegDefaultValue "Software\Classes\$progK\DefaultIcon") 'K: 三个共享 ProgID 为最后设置值（K3=ico1）'

# 删除中间的 K2：应保持 K3 的图标（K3 仍在管理）
$null = Invoke-RemoveExtension $eK2
Assert-Equal ('"' + $ico1 + '",0') (Get-RegDefaultValue "Software\Classes\$progK\DefaultIcon") 'K: 删除 K2 后 ProgID 仍为 K3 图标'
Assert-True ($null -eq (Get-ConfigEntry $eK2)) 'K: K2 配置已移除'
Assert-True ($null -ne (Get-ConfigEntry $eK1)) 'K: K1 配置仍在'
Assert-True ($null -ne (Get-ConfigEntry $eK3)) 'K: K3 配置仍在'

# 删除 K1：仍保持 K3 的图标
$null = Invoke-RemoveExtension $eK1
Assert-Equal ('"' + $ico1 + '",0') (Get-RegDefaultValue "Software\Classes\$progK\DefaultIcon") 'K: 删除 K1 后 ProgID 仍为 K3 图标'

# 删除最后的 K3：整体清理 ProgID 键
$null = Invoke-RemoveExtension $eK3
Assert-True (-not (Test-RegKeyExists "Software\Classes\$progK")) 'K: 删除最后一个共享扩展名后 ProgID 键被清理'

# ============================================================
# 清理（finally 保证即使测试失败也执行，避免残留）
# ============================================================
}
finally {
    Remove-TestExtKey $eA
    Remove-TestExtKey $eB
    Remove-TestExtKey $eC
    Remove-TestExtKey $eD
    Remove-TestExtKey $eE
    Remove-TestExtKey $eF
    Remove-TestExtKey $eF2
    Remove-TestExtKey $eF3
    Remove-TestExtKey $eG
    Remove-TestExtKey $eH
    Remove-TestExtKey $eI
    Remove-TestExtKey $eP1
    Remove-TestExtKey $eP2
    Remove-TestExtKey $prog
    Remove-TestExtKey $eJ1
    Remove-TestExtKey $eJ2
    Remove-TestExtKey $progJ
    Remove-TestExtKey $eK1
    Remove-TestExtKey $eK2
    Remove-TestExtKey $eK3
    Remove-TestExtKey $progK
    try { [IO.Directory]::Delete($tempRoot, $true) } catch { }
    if (-not [string]::IsNullOrWhiteSpace($tempRoot2)) { try { [IO.Directory]::Delete($tempRoot2, $true) } catch { } }
    try { if (Test-Path -LiteralPath $externalIco) { [IO.File]::Delete($externalIco) } } catch { }
}

Write-Host ''
Write-Host '================ FileIconHandler 扩展测试结果 ================'
foreach ($r in $script:Results) { Write-Host $r }
Write-Host '=============================================================='
Write-Host ("通过: $script:Pass  失败: $script:Fail")
Write-Host ''

if ($script:Fail -gt 0) { exit 1 }
exit 0

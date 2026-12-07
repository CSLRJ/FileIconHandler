#requires -Version 5.1
<#
    FileIconHandler 隔离环境测试脚本。
    在临时数据目录 + 假扩展名（.zzfihtest）下测试，不触碰真实文件关联。
    用法：powershell.exe -NoProfile -ExecutionPolicy Bypass -File Tests\Run-Tests.ps1
#>

$ErrorActionPreference = 'Stop'

$script:EnginePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Engine.ps1'
if (-not (Test-Path -LiteralPath $script:EnginePath)) {
    $script:EnginePath = Join-Path $PSScriptRoot '..\Engine.ps1'
}
. $script:EnginePath

$script:Results = New-Object System.Collections.ArrayList
$script:Pass = 0
$script:Fail = 0

function Assert-True {
    param([bool]$Condition, [string]$Name)
    if ($Condition) {
        $script:Pass++
        [void]$script:Results.Add("PASS  $Name")
    } else {
        $script:Fail++
        [void]$script:Results.Add("FAIL  $Name")
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Name)
    if ($Expected -eq $Actual) {
        $script:Pass++
        [void]$script:Results.Add("PASS  $Name")
    } else {
        $script:Fail++
        [void]$script:Results.Add("FAIL  $Name  (expected='$Expected' actual='$Actual')")
    }
}

# 临时根目录（数据 + 图标）
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("FileIconHandlerTest_" + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($tempRoot) | Out-Null
$tempAssets = Join-Path $tempRoot 'Assets'
[IO.Directory]::CreateDirectory($tempAssets) | Out-Null

# 生成一个 32x32 红色 ICO
Add-Type -AssemblyName System.Drawing
$icoPath = Join-Path $tempAssets 'test.ico'
$bmp = New-Object System.Drawing.Bitmap 32, 32
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.Clear([System.Drawing.Color]::Red)
$g.Dispose()
$h = $bmp.GetHicon()
$icon = [System.Drawing.Icon]::FromHandle($h)
$fs = [IO.File]::Create($icoPath)
$icon.Save($fs)
$fs.Close()
$icon.Dispose()
[FileIconHandler.NativeMethods]::DestroyIcon($h) | Out-Null
$bmp.Dispose()

# 初始化引擎到临时根目录
Initialize-Engine -RootPath $tempRoot | Out-Null

# 隔离：所有注册表写入均使用唯一假扩展名命名空间，测试结束后统一清理
$script:RunId = [guid]::NewGuid().ToString('N').Substring(0, 12)
function Remove-TestKey([string]$SubKey) {
    if ([string]::IsNullOrWhiteSpace($SubKey)) { return }
    if (Test-RegKeyExists $SubKey) { (Get-RegBaseKey 'HKCU').DeleteSubKeyTree($SubKey, $false) }
}

# 预声明测试键变量，避免 finally 清理时变量未初始化导致二次报错
$testKey = $null
$fakeKey = $null

try {

# ============================================================
# 1. 纯逻辑测试
# ============================================================
Assert-True (Test-ValidExtension '.md') 'Test-ValidExtension(.md) = true'
Assert-True (Test-ValidExtension '.abc.def') 'Test-ValidExtension(.abc.def) = true'
Assert-True (-not (Test-ValidExtension 'md')) 'Test-ValidExtension(md) = false'
Assert-True (-not (Test-ValidExtension '..')) 'Test-ValidExtension(..) = false'
Assert-Equal '.md' (Normalize-Extension ' .MD ') 'Normalize-Extension trims/lowercases'

# 图标路径存储（内部相对 / 外部绝对）
$internal = ConvertTo-StoredIconPath $icoPath
Assert-Equal $false $internal.IsExternal 'internal icon IsExternal=false'
$resolvedInternal = Resolve-StoredIconPath $internal.StoredPath $internal.IsExternal
Assert-Equal ([IO.Path]::GetFullPath($icoPath)) ([IO.Path]::GetFullPath($resolvedInternal)) 'internal icon round-trip'

$externalPath = Join-Path ([IO.Path]::GetTempPath()) 'external_icon.ico'
$external = ConvertTo-StoredIconPath $externalPath
Assert-Equal $true $external.IsExternal 'external icon IsExternal=true'
Assert-Equal ([IO.Path]::GetFullPath($externalPath)) ($external.StoredPath) 'external icon keeps absolute'

# Parse-IconString
$ps = Parse-IconString '"C:\a\b.ico",0'
Assert-Equal 'C:\a\b.ico' $ps.Path 'Parse-IconString path'
Assert-Equal 0 $ps.Index 'Parse-IconString index'

# State 比较
$s1 = New-State $true $true 'String' 'abc'
$s2 = New-State $true $true 'String' 'abc'
$s3 = New-State $true $true 'String' 'xyz'
Assert-True (Test-ValueEqual $s1 $s2) 'Test-ValueEqual equal'
Assert-True (-not (Test-ValueEqual $s1 $s3)) 'Test-ValueEqual different'

# ============================================================
# 2. 动态选位（Select-TargetLocation 合成诊断）
# ============================================================
function New-Diag {
    param(
        [bool]$ExtHkcu, [bool]$ExtHklm, [bool]$ProgHkcu, [bool]$ProgHklm,
        [string]$ProgId, [string[]]$Shared = @()
    )
    $mk = { param([bool]$e) if ($e) { New-State $true $true 'String' '"C:\i.ico",0' } else { New-State $true $false '' '' } }
    return [pscustomobject]@{
        Extension = '.md'
        ExtHkcuDefault = $null; ExtHklmDefault = $null
        ExtHkcuDefaultIcon = (& $mk $ExtHkcu)
        ExtHklmDefaultIcon = (& $mk $ExtHklm)
        UserChoiceProgId = $null
        EffectiveProgId = $ProgId
        ProgIdSource = 'None'
        ProgIdHkcuDefaultIcon = (& $mk $ProgHkcu)
        ProgIdHklmDefaultIcon = (& $mk $ProgHklm)
        EffectiveIcon = $null
        OpenWithProgids = @()
        SharedExtensions = $Shared
    }
}

$d1 = New-Diag -ExtHkcu $true -ProgId 'p'
Assert-Equal 'Extension' (Select-TargetLocation $d1).Location 'select: ext-HKCU present -> Extension'

$d2 = New-Diag -ProgHkcu $true -ProgId 'p'
Assert-Equal 'ProgId' (Select-TargetLocation $d2).Location 'select: progid-HKCU present -> ProgId'

$d3 = New-Diag -ProgId 'p'
Assert-Equal 'Extension' (Select-TargetLocation $d3).Location 'select: none present + progid -> Extension'

$d4 = New-Diag -ExtHklm $true -ProgId 'p'
Assert-Equal 'Extension' (Select-TargetLocation $d4).Location 'select: ext-HKLM -> Extension (shadow)'

$d5 = New-Diag -ProgId $null
Assert-Equal 'Extension' (Select-TargetLocation $d5).Location 'select: no progid -> Extension'

$d6 = New-Diag -ProgHkcu $true -ProgId 'p' -Shared @('.x','.y')
$rec6 = Select-TargetLocation $d6
Assert-True ($rec6.Warnings.Count -gt 0) 'select: shared progid warns'

# ============================================================
# 3. 变更索引与回滚状态计算（合成历史）
# ============================================================
$store = [pscustomobject]@{ OriginalValues = @([pscustomobject]@{ SubKey='S'; ValueName='V'; KeyExisted=$true; ValueExisted=$true; Kind='String'; Data='orig' }) }
$op1 = [pscustomobject]@{ Id='op1'; Timestamp='2026-01-01T10:00:00+08:00'; Changes = @([pscustomobject]@{ SubKey='S'; ValueName='V'; Before=(New-State $true $true 'String' 'orig'); After=(New-State $true $true 'String' 'a'); CreatedKeys=@() }) }
$op2 = [pscustomobject]@{ Id='op2'; Timestamp='2026-01-02T10:00:00+08:00'; Changes = @([pscustomobject]@{ SubKey='S'; ValueName='V'; Before=(New-State $true $true 'String' 'a'); After=(New-State $true $true 'String' 'b'); CreatedKeys=@() }) }
$history = [pscustomobject]@{ Operations = @($op1, $op2) }
$index = Build-ChangeIndex $history

$exp = Get-ExpectedState $index $store 'S' 'V'
Assert-Equal 'b' $exp.Data 'Get-ExpectedState = last after'

$atBefore = Get-StateAt $index $store 'S' 'V' ([datetime]'2026-01-01')
Assert-Equal 'orig' $atBefore.Data 'Get-StateAt(cutoff before op1) = orig'

$atMid = Get-StateAt $index $store 'S' 'V' ([datetime]'2026-01-02')
Assert-Equal 'a' $atMid.Data 'Get-StateAt(cutoff before op2) = a'

# ============================================================
# 4. 注册表原语（临时键）
# ============================================================
$testKey = "Software\Classes\__FIHTest_$script:RunId"
$null = New-RegKey "$testKey\DefaultIcon"
Set-RegValue -SubKey "$testKey\DefaultIcon" -ValueName '' -Data '"C:\x.ico",0' -Kind 'String' | Out-Null
$st = Get-RegValueState "$testKey\DefaultIcon" '' 'HKCU'
Assert-True $st.ValueExisted 'registry: set default value'
Assert-Equal '"C:\x.ico",0' $st.Data 'registry: value data'
Remove-RegValue "$testKey\DefaultIcon" '' 'HKCU'
$st2 = Get-RegValueState "$testKey\DefaultIcon" '' 'HKCU'
Assert-True (-not $st2.ValueExisted) 'registry: remove value'
$null = Remove-RegKeyIfEmpty "$testKey\DefaultIcon"
$null = Remove-RegKeyIfEmpty "$testKey"
Assert-True (-not (Test-RegKeyExists $testKey)) 'registry: empty key cleanup'

# HKCU 写守卫：删除原语传入 HKLM 必须抛错（防止误删系统键）
$guardHit = $false
try { Remove-RegValue 'Software\Classes\__FIHTest__' '' 'HKLM' } catch { $guardHit = $true }
Assert-True $guardHit 'guard: Remove-RegValue rejects HKLM'

$guardHit = $false
try { Remove-RegKeyIfEmpty 'Software\Classes\__FIHTest__' 'HKLM' } catch { $guardHit = $true }
Assert-True $guardHit 'guard: Remove-RegKeyIfEmpty rejects HKLM'

# 类型保留：ExpandString 写入/读取往返（原始类型不丢，值为未展开原串）
$null = New-RegKey "$testKey\DefaultIcon"
Set-RegValue -SubKey "$testKey\DefaultIcon" -ValueName '' -Data '%SystemRoot%\system32\shell32.dll,0' -Kind 'ExpandString'
$stExp = Get-RegValueState "$testKey\DefaultIcon" '' 'HKCU'
Assert-Equal 'ExpandString' $stExp.Kind 'registry: ExpandString kind preserved'
Assert-Equal '%SystemRoot%\system32\shell32.dll,0' $stExp.Data 'registry: ExpandString data kept unexpanded'
Remove-RegValue "$testKey\DefaultIcon" '' 'HKCU'

# ============================================================
# 5. 端到端（假扩展名 .zzfih<runid>，隔离命名空间）
# ============================================================
$fakeExt = ".zzfih$script:RunId"
$fakeKey = "Software\Classes\$fakeExt"
# 清理可能残留
Remove-TestKey $fakeKey

# 设置图标（扩展名级）
$null = Set-ExtensionIcon -Extension $fakeExt -IconAbsolutePath $icoPath -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''

$stSet = Get-RegValueState "$fakeKey\DefaultIcon" '' 'HKCU'
Assert-True $stSet.ValueExisted 'e2e: DefaultIcon value created'
Assert-Equal ('"' + [IO.Path]::GetFullPath($icoPath) + '",0') $stSet.Data 'e2e: DefaultIcon data correct'

# 配置写入
$entry = Get-ConfigEntry $fakeExt
Assert-True ($null -ne $entry) 'e2e: config entry exists'
Assert-True ($entry.IsExternal -eq $false) 'e2e: config icon stored as internal (relative)'
Assert-Equal 0 ([int]$entry.IconIndex) 'e2e: config icon index'

# 历史写入
$h = Read-History
Assert-Equal 1 @($h.Operations).Count 'e2e: history has 1 operation'
Assert-Equal 'Completed' @($h.Operations)[0].Status 'e2e: op status Completed'

# 首快照写入
$storeNow = Read-Store
$hasOrig = $false
foreach ($v in @($storeNow.OriginalValues)) {
    if ($v.SubKey -eq "$fakeKey\DefaultIcon" -and $v.ValueName -eq '') { $hasOrig = $true }
}
Assert-True $hasOrig 'e2e: original snapshot captured'

# 单项回滚
$opId = @($h.Operations)[0].Id
$null = Invoke-RollbackSingle $opId
$stRollback = Get-RegValueState "$fakeKey\DefaultIcon" '' 'HKCU'
Assert-True (-not $stRollback.ValueExisted) 'e2e: single rollback removes value'
Assert-True (-not (Test-RegKeyExists $fakeKey)) 'e2e: single rollback removes created key'

# 再次设置 -> 全部恢复
$null = Set-ExtensionIcon -Extension $fakeExt -IconAbsolutePath $icoPath -IconIndex 0 -TargetLocation 'Extension' -TargetProgId ''
$null = Invoke-RestoreAll
Assert-True (-not (Test-RegKeyExists $fakeKey)) 'e2e: full restore removes everything'

# ============================================================
# 6. 数据文件用户 SID 校验
# ============================================================
$foreignSid = 'S-1-5-21-9999999999-9999999999-9999999999-9999'
Write-Store ([pscustomobject]@{ SchemaVersion = 1; UserSid = $foreignSid; CreatedAt = (Get-Timestamp); OriginalValues = @() })
$sidHit = $false
try { Assert-DataUserMatch } catch { $sidHit = $true }
Assert-True $sidHit 'sid: 检测到其他用户的 store.json 并抛错'
Write-Store (Get-EmptyStore)

Write-Config ([pscustomobject]@{ SchemaVersion = 1; UserSid = $foreignSid; Extensions = @() })
$sidHit2 = $false
try { Assert-DataUserMatch } catch { $sidHit2 = $true }
Assert-True $sidHit2 'sid: 检测到其他用户的 config.json 并抛错'
Write-Config (Get-EmptyConfig)

# 缺失 UserSid（含快照/配置）也应拒绝，避免误用来源不明的数据
Write-Store ([pscustomobject]@{ SchemaVersion = 1; CreatedAt = (Get-Timestamp); OriginalValues = @([pscustomobject]@{ SubKey='S'; ValueName='V'; KeyExisted=$true; ValueExisted=$true; Kind='String'; Data='orig' }) })
$sidHit3 = $false
try { Assert-DataUserMatch } catch { $sidHit3 = $true }
Assert-True $sidHit3 'sid: 缺失 UserSid 的 store.json 被拒绝'
Write-Store (Get-EmptyStore)

Write-Config ([pscustomobject]@{ SchemaVersion = 1; Extensions = @([pscustomobject]@{ Extension = '.md'; Applied = $true }) })
$sidHit4 = $false
try { Assert-DataUserMatch } catch { $sidHit4 = $true }
Assert-True $sidHit4 'sid: 缺失 UserSid 的 config.json 被拒绝'
Write-Config (Get-EmptyConfig)

# ============================================================
# 结束：统一清理
# ============================================================
}
finally {
    Remove-TestKey $fakeKey
    Remove-TestKey $testKey
    try { [IO.Directory]::Delete($tempRoot, $true) } catch { }
}

# ============================================================
# 结果汇总
# ============================================================
Write-Host ''
Write-Host '================ FileIconHandler 测试结果 ================'
foreach ($r in $script:Results) { Write-Host $r }
Write-Host '=========================================================='
Write-Host ("通过: $script:Pass  失败: $script:Fail")
Write-Host ''

if ($script:Fail -gt 0) {
    exit 1
}
exit 0

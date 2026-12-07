#requires -Version 5.1
<#
.SYNOPSIS
    FileIconHandler 核心引擎（仅管理文件图标，不修改默认打开程序 / ProgID / UserChoice / 打开命令）。

.DESCRIPTION
    本引擎只读写当前用户 HKCU\Software\Classes 下的 DefaultIcon 相关配置，
    用于为指定扩展名设置 / 恢复 / 回滚文件图标。

    设计约束（务必遵守）：
      - 仅修改 HKCU，绝不写 HKLM。
      - 绝不修改扩展名默认 ProgID、UserChoice、UserChoiceLatest、Hash、shell 打开命令。
      - 绝不新建独立 ProgID。
      - 回滚采用外部 JSON 日志 + 首次使用快照，不依赖注册表标记。
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Drawing

$script:AppVersion = '1.0.3'

# ============================================================
# 本地 P/Invoke
# ============================================================
if (-not ('FileIconHandler.NativeMethods' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace FileIconHandler
{
    public static class NativeMethods
    {
        [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
        public static extern int AssocQueryString(
            int flags, int str, string pszAssoc, string pszExtra,
            StringBuilder pszOut, ref int pcchOut);

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        public static extern void SHChangeNotify(int wEventId, int uFlags, IntPtr dwItem1, IntPtr dwItem2);

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        public static extern uint ExtractIconEx(string lpszFile, int nIconIndex, IntPtr[] phiconLarge, IntPtr[] phiconSmall, uint nIcons);

        [DllImport("user32.dll")]
        public static extern bool DestroyIcon(IntPtr hIcon);
    }
}
"@
}

# ============================================================
# 常量
# ============================================================
$script:ASSOCSTR_DEFAULTICON = 15
$script:ASSOCSTR_PROGID        = 20
$script:SHCNE_ASSOCCHANGED    = 0x08000000
$script:SHCNF_FLUSH           = 0x1000

# ============================================================
# 初始化
# ============================================================
function Initialize-Engine {
    param([string]$RootPath)

    $script:AppRoot    = [IO.Path]::GetFullPath($RootPath)
    $script:DataDir    = Join-Path $script:AppRoot 'Data'
    $script:AssetsDir  = Join-Path $script:AppRoot 'Assets'
    $script:ConfigPath = Join-Path $script:DataDir 'config.json'
    $script:StorePath  = Join-Path $script:DataDir 'store.json'
    $script:HistoryPath = Join-Path $script:DataDir 'history.json'
    $script:LogPath    = Join-Path $script:DataDir 'log.txt'

    foreach ($d in @($script:DataDir, $script:AssetsDir)) {
        if (-not [IO.Directory]::Exists($d)) {
            [IO.Directory]::CreateDirectory($d) | Out-Null
        }
    }

    Assert-DataUserMatch

    if ($null -eq (Read-Store))   { Write-Store   (Get-EmptyStore) }
    if ($null -eq (Read-History)) { Write-History (Get-EmptyHistory) }
    if ($null -eq (Read-Config))  { Write-Config  (Get-EmptyConfig) }

    return @(Recover-PendingOperations)
}

# 安全读取数据中的 UserSid（旧数据/损坏数据可能缺失该字段，StrictMode 下直接访问会抛错）
function Get-DataUserSid {
    param($Data)
    if ($null -eq $Data) { return $null }
    $prop = $Data.PSObject.Properties['UserSid']
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

# 校验 Data 目录中的数据是否属于当前 Windows 用户，避免跨用户共用便携文件夹时
# 错误使用他人快照执行恢复。
function Assert-DataUserMatch {
    $sid = Get-CurrentSid
    foreach ($spec in @(
        @{ Name = 'store.json';  Value = (Read-Store) },
        @{ Name = 'config.json'; Value = (Read-Config) }
    )) {
        $data = $spec.Value
        if ($null -eq $data) { continue }
        $storedSid = Get-DataUserSid $data
        if ([string]::IsNullOrWhiteSpace([string]$storedSid)) {
            # 自 1.0.0 起所有数据文件均写入 UserSid；缺失意味着数据损坏或来源不明，
            # 无法确认归属，为安全起见拒绝加载，避免误用他人快照/配置。
            throw "Data\$($spec.Name) 缺少用户归属信息（UserSid）。为避免错误使用他人快照，请删除 Data 目录后重新初始化。"
        }
        if ([string]$storedSid -ne $sid) {
            throw "Data\$($spec.Name) 属于其他 Windows 用户（SID 不匹配）。为避免错误恢复，请使用属于当前用户的便携文件夹。"
        }
    }
}

function Write-Log {
    param([string]$Message)
    try {
        $line = ('[{0}] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message)
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    } catch { }
}

# ============================================================
# 基础工具
# ============================================================
function Get-CurrentSid {
    return [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

function Get-Timestamp {
    return (Get-Date).ToString('o')
}

function New-Guid {
    return [guid]::NewGuid().ToString('N')
}

function Normalize-Extension {
    param([string]$Extension)
    $ext = $Extension.Trim().ToLowerInvariant()
    if ($ext -notmatch '^\.[a-z0-9][a-z0-9._-]*$') {
        throw '扩展名格式不正确。示例：.md、.txt、.abc'
    }
    if ($ext.Length -gt 64) {
        throw '扩展名过长，最多允许 64 个字符。'
    }
    return $ext
}

function Test-ValidExtension {
    param([string]$Extension)
    try {
        $null = Normalize-Extension $Extension
        return $true
    } catch {
        return $false
    }
}

function Test-PathUnderRoot {
    param([string]$AbsolutePath, [string]$Root)
    $p = [IO.Path]::GetFullPath($AbsolutePath).TrimEnd('\')
    $r = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    if ($p -ieq $r) { return $true }
    return $p.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-StoredIconPath {
    param([string]$AbsolutePath)
    $full = [IO.Path]::GetFullPath($AbsolutePath)
    if (Test-PathUnderRoot $full $script:AppRoot) {
        $root = [IO.Path]::GetFullPath($script:AppRoot).TrimEnd('\')
        $rel = $full.Substring($root.Length + 1)
        return [pscustomobject]@{ StoredPath = $rel; IsExternal = $false }
    }
    return [pscustomobject]@{ StoredPath = $full; IsExternal = $true }
}

function Resolve-StoredIconPath {
    param([string]$StoredPath, [bool]$IsExternal)
    if ($IsExternal) { return $StoredPath }
    return [IO.Path]::GetFullPath((Join-Path $script:AppRoot $StoredPath))
}

function Parse-IconString {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $idx = $Value.LastIndexOf(',')
    if ($idx -le 0) {
        return [pscustomobject]@{ Path = $Value.Trim().Trim('"'); Index = 0 }
    }
    $path = $Value.Substring(0, $idx).Trim().Trim('"')
    $indexStr = $Value.Substring($idx + 1).Trim()
    $index = 0
    [int]::TryParse($indexStr, [ref]$index) | Out-Null
    return [pscustomobject]@{ Path = $path; Index = $index }
}

function New-State {
    param([bool]$KeyExisted = $false, [bool]$ValueExisted = $false, [string]$Kind = '', [string]$Data = '')
    return [pscustomobject]@{
        KeyExisted   = $KeyExisted
        ValueExisted = $ValueExisted
        Kind         = $Kind
        Data         = $Data
    }
}

function Test-StateEqual {
    param($A, $B)
    if ($null -eq $A -and $null -eq $B) { return $true }
    if ($null -eq $A -or $null -eq $B) { return $false }
    return (
        $A.KeyExisted -eq $B.KeyExisted -and
        $A.ValueExisted -eq $B.ValueExisted -and
        $A.Kind -ceq $B.Kind -and
        $A.Data -ceq $B.Data
    )
}

function Test-ValueEqual {
    param($A, $B)
    if ($null -eq $A -and $null -eq $B) { return $true }
    if ($null -eq $A -or $null -eq $B) { return $false }
    return (
        $A.ValueExisted -eq $B.ValueExisted -and
        $A.Kind -ceq $B.Kind -and
        $A.Data -ceq $B.Data
    )
}

function Get-StateKey {
    param([string]$SubKey, [string]$ValueName)
    return "$SubKey$([char]31)$ValueName"
}

# ============================================================
# JSON 文件读写
# ============================================================
function Read-JsonFile {
    param([string]$Path)
    if (-not [IO.File]::Exists($Path)) { return $null }
    $len = (Get-Item -LiteralPath $Path).Length
    if ($len -eq 0) { return $null }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    }
    catch {
        throw "无法读取 JSON 文件 $Path ：$($_.Exception.Message)"
    }
}

function Write-JsonFile {
    param([string]$Path, $Object)
    $dir = Split-Path -Parent $Path
    if (-not [IO.Directory]::Exists($dir)) {
        [IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    $json = $Object | ConvertTo-Json -Depth 100
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($tmp, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($tmp, $Path)
        }
    }
    finally {
        # 无论成败都清理临时文件，避免中断后留下 .tmp 残留
        if ([IO.File]::Exists($tmp)) {
            try { [IO.File]::Delete($tmp) } catch { }
        }
    }
}

# ============================================================
# 存储结构
# ============================================================
function Get-EmptyStore {
    return [pscustomobject]@{
        SchemaVersion  = 1
        UserSid        = (Get-CurrentSid)
        CreatedAt      = (Get-Timestamp)
        OriginalValues = @()
    }
}

function Get-EmptyHistory {
    return [pscustomobject]@{ SchemaVersion = 1; Operations = @() }
}

function Get-EmptyConfig {
    return [pscustomobject]@{ SchemaVersion = 1; UserSid = (Get-CurrentSid); Extensions = @() }
}

function Read-Store   { return (Read-JsonFile $script:StorePath) }
function Write-Store($o)   { Write-JsonFile $script:StorePath $o }
function Read-History { return (Read-JsonFile $script:HistoryPath) }
function Write-History($o) { Write-JsonFile $script:HistoryPath $o }
function Read-Config  { return (Read-JsonFile $script:ConfigPath) }
function Write-Config($o)  { Write-JsonFile $script:ConfigPath $o }

function Get-OriginalState {
    param($Store, [string]$SubKey, [string]$ValueName)
    foreach ($v in @($Store.OriginalValues)) {
        if ($v.SubKey -eq $SubKey -and $v.ValueName -eq $ValueName) {
            return $v
        }
    }
    return $null
}

# ============================================================
# 注册表原语（HKCU 写入，HKLM 只读）
# ============================================================
function Get-RegBaseKey {
    param([string]$Hive)
    switch ($Hive) {
        'HKCU' { return [Microsoft.Win32.Registry]::CurrentUser }
        'HKLM' { return [Microsoft.Win32.Registry]::LocalMachine }
        default { throw "不支持的注册表根：$Hive" }
    }
}

function Test-RegKeyExists {
    param([string]$SubKey, [string]$Hive = 'HKCU')
    $key = (Get-RegBaseKey $Hive).OpenSubKey($SubKey, $false)
    if ($null -eq $key) { return $false }
    $key.Dispose()
    return $true
}

function Get-RegValueState {
    param([string]$SubKey, [string]$ValueName, [string]$Hive = 'HKCU')
    $key = (Get-RegBaseKey $Hive).OpenSubKey($SubKey, $false)
    if ($null -eq $key) {
        return (New-State -KeyExisted $false -ValueExisted $false)
    }
    try {
        $names = $key.GetValueNames()
        if ($names -notcontains $ValueName) {
            return (New-State -KeyExisted $true -ValueExisted $false)
        }
        $kind = $key.GetValueKind($ValueName).ToString()
        $dataObj = $key.GetValue($ValueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $data = ''
        if ($dataObj -is [string]) {
            $data = [string]$dataObj
        } elseif ($dataObj -is [byte[]]) {
            $data = [Convert]::ToBase64String($dataObj)
        } elseif ($null -ne $dataObj) {
            $data = [string]$dataObj
        }
        return (New-State -KeyExisted $true -ValueExisted $true -Kind $kind -Data $data)
    }
    finally {
        $key.Dispose()
    }
}

function Get-RegDefaultValue {
    param([string]$SubKey, [string]$Hive = 'HKCU')
    $st = Get-RegValueState $SubKey '' $Hive
    if ($st.ValueExisted) { return $st.Data }
    return $null
}

function Get-RegValueNames {
    param([string]$SubKey, [string]$Hive = 'HKCU')
    $key = (Get-RegBaseKey $Hive).OpenSubKey($SubKey, $false)
    if ($null -eq $key) { return @() }
    try { return @($key.GetValueNames()) } finally { $key.Dispose() }
}

function Get-RegSubKeyNames {
    param([string]$SubKey, [string]$Hive = 'HKCU')
    $key = (Get-RegBaseKey $Hive).OpenSubKey($SubKey, $false)
    if ($null -eq $key) { return @() }
    try { return @($key.GetSubKeyNames()) } finally { $key.Dispose() }
}

function New-RegKey {
    param([string]$SubKey, [string]$Hive = 'HKCU')
    if ($Hive -ne 'HKCU') { throw '本工具仅允许在 HKCU 中创建键。' }
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($SubKey)
    if ($null -ne $key) { $key.Dispose() }
}

function Set-RegValue {
    param([string]$SubKey, [string]$ValueName, [string]$Data, [string]$Hive = 'HKCU', [string]$Kind = 'String')
    if ($Hive -ne 'HKCU') { throw '本工具仅允许写入 HKCU。' }
    $kindEnum = switch ($Kind) {
        'String'       { [Microsoft.Win32.RegistryValueKind]::String }
        'ExpandString' { [Microsoft.Win32.RegistryValueKind]::ExpandString }
        default { throw "不支持的写入类型：$Kind" }
    }
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($SubKey)
    if ($null -eq $key) { throw "无法创建注册表键：$SubKey" }
    try {
        $key.SetValue($ValueName, $Data, $kindEnum)
    }
    finally {
        $key.Dispose()
    }
}

function Remove-RegValue {
    param([string]$SubKey, [string]$ValueName, [string]$Hive = 'HKCU')
    if ($Hive -ne 'HKCU') { throw '本工具仅允许写入 HKCU。' }
    $key = (Get-RegBaseKey $Hive).OpenSubKey($SubKey, $true)
    if ($null -eq $key) { return }
    try {
        if ($key.GetValueNames() -contains $ValueName) {
            $key.DeleteValue($ValueName, $false)
        }
    }
    finally {
        $key.Dispose()
    }
}

function Test-RegKeyEmpty {
    param([string]$SubKey, [string]$Hive = 'HKCU')
    $key = (Get-RegBaseKey $Hive).OpenSubKey($SubKey, $false)
    if ($null -eq $key) { return $true }
    try {
        return ($key.GetValueNames().Count -eq 0 -and $key.GetSubKeyNames().Count -eq 0)
    }
    finally {
        $key.Dispose()
    }
}

function Remove-RegKeyIfEmpty {
    param([string]$SubKey, [string]$Hive = 'HKCU')
    if ($Hive -ne 'HKCU') { throw '本工具仅允许写入 HKCU。' }
    if (-not (Test-RegKeyExists $SubKey $Hive)) { return $false }
    if (-not (Test-RegKeyEmpty $SubKey $Hive)) { return $false }
    $idx = $SubKey.LastIndexOf('\')
    if ($idx -le 0) { return $false }
    $parent = $SubKey.Substring(0, $idx)
    $child = $SubKey.Substring($idx + 1)
    $pkey = (Get-RegBaseKey $Hive).OpenSubKey($parent, $true)
    if ($null -eq $pkey) { return $false }
    try {
        if ($pkey.GetSubKeyNames() -contains $child) {
            $pkey.DeleteSubKey($child, $false)
            return $true
        }
    }
    finally {
        $pkey.Dispose()
    }
    return $false
}

# 返回 Software\Classes 之下尚不存在的键（浅到深），用于记录「本工具创建的键」。
function Get-MissingKeysBelow {
    param([string]$SubKey, [string]$Hive = 'HKCU')
    $parts = $SubKey -split '\\'
    $missing = @()
    $path = ''
    for ($i = 0; $i -lt $parts.Count; $i++) {
        $path = if ($i -eq 0) { $parts[0] } else { "$path\$($parts[$i])" }
        if ($path -eq 'Software' -or $path -eq 'Software\Classes') { continue }
        if (-not (Test-RegKeyExists $path $Hive)) {
            $missing += $path
        }
    }
    return @($missing)
}

# ============================================================
# Windows 关联查询（AssocQueryString）
# ============================================================
function Get-EffectiveProgId {
    param([string]$Extension)
    $sb = New-Object System.Text.StringBuilder 1024
    $len = 1024
    $hr = [FileIconHandler.NativeMethods]::AssocQueryString(0, $script:ASSOCSTR_PROGID, $Extension, $null, $sb, [ref]$len)
    if ($hr -eq 0) {
        $s = $sb.ToString()
        if (-not [string]::IsNullOrWhiteSpace($s) -and $s -ine 'Unknown') { return $s }
    }
    return $null
}

function Get-EffectiveDefaultIcon {
    param([string]$Extension)
    $sb = New-Object System.Text.StringBuilder 1024
    $len = 1024
    $hr = [FileIconHandler.NativeMethods]::AssocQueryString(0, $script:ASSOCSTR_DEFAULTICON, $Extension, $null, $sb, [ref]$len)
    if ($hr -ne 0) { return $null }
    return (Parse-IconString $sb.ToString())
}

# ============================================================
# 图标资源
# ============================================================
function Get-IconCount {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 0 }
    try {
        return [int][FileIconHandler.NativeMethods]::ExtractIconEx($Path, -1, $null, $null, 0)
    } catch {
        return 0
    }
}

function Get-IconBitmap {
    param([string]$Path, [int]$Index = 0)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $large = New-Object 'System.IntPtr[]' 1
    $small = New-Object 'System.IntPtr[]' 1
    try {
        $r = [FileIconHandler.NativeMethods]::ExtractIconEx($Path, $Index, $large, $small, 1)
        if ($r -le 0 -or $large[0] -eq [IntPtr]::Zero) {
            return $null
        }
        $icon = [System.Drawing.Icon]::FromHandle($large[0])
        try {
            return $icon.ToBitmap()
        }
        finally {
            $icon.Dispose()
        }
    }
    finally {
        if ($large[0] -ne [IntPtr]::Zero) { [FileIconHandler.NativeMethods]::DestroyIcon($large[0]) | Out-Null }
        if ($small[0] -ne [IntPtr]::Zero) { [FileIconHandler.NativeMethods]::DestroyIcon($small[0]) | Out-Null }
    }
}

function Test-IconFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    return ((Get-IconCount $Path) -gt 0)
}

function Invoke-ShellNotify {
    try {
        [FileIconHandler.NativeMethods]::SHChangeNotify($script:SHCNE_ASSOCCHANGED, $script:SHCNF_FLUSH, [IntPtr]::Zero, [IntPtr]::Zero)
    } catch { }
}

# ============================================================
# 诊断
# ============================================================
function Find-SharedExtensions {
    param([string]$ProgId, [string]$ExcludeExtension)
    $result = @()
    foreach ($hive in @('HKCU', 'HKLM')) {
        $names = Get-RegSubKeyNames 'Software\Classes' $hive
        foreach ($n in $names) {
            if ($n -notmatch '^\..') { continue }
            if ($n -ieq $ExcludeExtension) { continue }
            $d = Get-RegDefaultValue "Software\Classes\$n" $hive
            if ($d -and ($d -ieq $ProgId)) {
                if ($result -notcontains $n) { $result += $n }
            }
        }
    }
    return @($result)
}

function Get-ExtensionDiagnosis {
    param([string]$Extension)
    $ext = Normalize-Extension $Extension
    $extKey = "Software\Classes\$ext"

    $diag = [pscustomobject]@{
        Extension              = $ext
        ExtHkcuDefault         = (Get-RegDefaultValue $extKey 'HKCU')
        ExtHklmDefault         = (Get-RegDefaultValue $extKey 'HKLM')
        ExtHkcuDefaultIcon     = (Get-RegValueState "$extKey\DefaultIcon" '' 'HKCU')
        ExtHklmDefaultIcon     = (Get-RegValueState "$extKey\DefaultIcon" '' 'HKLM')
        UserChoiceProgId       = $null
        EffectiveProgId        = $null
        ProgIdSource           = 'None'
        ProgIdHkcuDefaultIcon  = $null
        ProgIdHklmDefaultIcon  = $null
        EffectiveIcon          = $null
        OpenWithProgids        = @()
        SharedExtensions       = @()
    }

    $uc = "Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\$ext\UserChoice"
    $ucState = Get-RegValueState $uc 'ProgId' 'HKCU'
    if ($ucState.ValueExisted) {
        $diag.UserChoiceProgId = $ucState.Data
    }

    $diag.EffectiveProgId = Get-EffectiveProgId $ext

    if ($diag.UserChoiceProgId) {
        $diag.ProgIdSource = 'UserChoice'
    } elseif ($diag.ExtHkcuDefault) {
        $diag.ProgIdSource = 'HKCU'
    } elseif ($diag.ExtHklmDefault) {
        $diag.ProgIdSource = 'HKLM'
    }

    $progId = $diag.EffectiveProgId
    if ($progId) {
        $diag.ProgIdHkcuDefaultIcon = Get-RegValueState "Software\Classes\$progId\DefaultIcon" '' 'HKCU'
        $diag.ProgIdHklmDefaultIcon = Get-RegValueState "Software\Classes\$progId\DefaultIcon" '' 'HKLM'
        $diag.SharedExtensions = @(Find-SharedExtensions $progId $ext)
    }

    $diag.EffectiveIcon = Get-EffectiveDefaultIcon $ext
    $diag.OpenWithProgids = @(Get-RegValueNames "$extKey\OpenWithProgids" 'HKCU')

    return $diag
}

# ============================================================
# 动态选择设置位置
# ============================================================
function Select-TargetLocation {
    param($Diagnosis)
    $ext = $Diagnosis.Extension
    $progId = $Diagnosis.EffectiveProgId

    $hasExtHkcu  = ($Diagnosis.ExtHkcuDefaultIcon -and $Diagnosis.ExtHkcuDefaultIcon.ValueExisted)
    $hasExtHklm  = ($Diagnosis.ExtHklmDefaultIcon -and $Diagnosis.ExtHklmDefaultIcon.ValueExisted)
    $hasProgHkcu = ($Diagnosis.ProgIdHkcuDefaultIcon -and $Diagnosis.ProgIdHkcuDefaultIcon.ValueExisted)
    $hasProgHklm = ($Diagnosis.ProgIdHklmDefaultIcon -and $Diagnosis.ProgIdHklmDefaultIcon.ValueExisted)

    $rec = [pscustomobject]@{
        Location     = 'Extension'
        ProgId       = ''
        SubKey       = "Software\Classes\$ext\DefaultIcon"
        Reason       = ''
        Impact       = ''
        Warnings     = @()
        Alternatives = @()
    }

    if ($hasExtHkcu) {
        $rec.Location = 'Extension'
        $rec.SubKey   = "Software\Classes\$ext\DefaultIcon"
        $rec.Reason   = '已存在扩展名级 DefaultIcon（HKCU），优先修改已有配置。'
        $rec.Impact   = "仅影响扩展名 $ext 的图标。"
    }
    elseif ($hasProgHkcu) {
        $rec.Location = 'ProgId'
        $rec.ProgId   = $progId
        $rec.SubKey   = "Software\Classes\$progId\DefaultIcon"
        $rec.Reason   = "扩展名级无配置，但 ProgID（$progId）级已有 DefaultIcon（HKCU），优先修改已有配置。"
        $rec.Impact   = "影响使用 ProgID $progId 的所有扩展名。"
        if ($Diagnosis.SharedExtensions.Count -gt 0) {
            $rec.Warnings += "ProgID $progId 被以下扩展名共用：$($Diagnosis.SharedExtensions -join ', ')"
        }
    }
    elseif ($hasExtHklm) {
        $rec.Location = 'Extension'
        $rec.SubKey   = "Software\Classes\$ext\DefaultIcon"
        $rec.Reason   = '扩展名级 DefaultIcon 位于 HKLM（不可直接修改），将在 HKCU 创建同位置配置以覆盖（遮蔽）。'
        $rec.Impact   = "仅在当前用户下覆盖 $ext 的图标，不影响其他用户。"
        $rec.Warnings += '将在 HKCU 创建 DefaultIcon 以遮蔽 HKLM 中的现有配置。'
    }
    elseif ($progId) {
        if ($hasProgHklm) {
            $rec.Location = 'ProgId'
            $rec.ProgId   = $progId
            $rec.SubKey   = "Software\Classes\$progId\DefaultIcon"
            $rec.Reason   = "ProgID（$progId）的 DefaultIcon 位于 HKLM，将在 HKCU 创建同位置配置以覆盖。"
            $rec.Impact   = "影响使用 ProgID $progId 的所有扩展名。"
            $rec.Warnings += '将在 HKCU 创建 DefaultIcon 以遮蔽 HKLM 中的现有配置。'
        }
        else {
            $rec.Location = 'Extension'
            $rec.SubKey   = "Software\Classes\$ext\DefaultIcon"
            $rec.Reason   = "当前无任何 DefaultIcon，但存在 ProgID $progId。为最小影响，创建扩展名级 DefaultIcon。"
            $rec.Impact   = "仅影响扩展名 $ext 的图标，不影响其他共用 ProgID 的扩展名。"
        }
        if ($Diagnosis.SharedExtensions.Count -gt 0) {
            $rec.Warnings += "ProgID $progId 被以下扩展名共用：$($Diagnosis.SharedExtensions -join ', ')"
        }
    }
    else {
        $rec.Location = 'Extension'
        $rec.SubKey   = "Software\Classes\$ext\DefaultIcon"
        $rec.Reason   = '该扩展名无 ProgID 且无 DefaultIcon，创建扩展名级 DefaultIcon。'
        $rec.Impact   = "仅影响扩展名 $ext 的图标。"
    }

    $rec.Alternatives = @(
        [pscustomobject]@{ Location = 'Extension'; ProgId = ''; SubKey = "Software\Classes\$ext\DefaultIcon"; Label = "扩展名级（仅影响 $ext）" }
    )
    if ($progId) {
        $rec.Alternatives += [pscustomobject]@{ Location = 'ProgId'; ProgId = $progId; SubKey = "Software\Classes\$progId\DefaultIcon"; Label = "ProgID 级（$progId）" }
    }

    return $rec
}

# ============================================================
# 操作执行（写前日志）
# ============================================================
function Invoke-Operation {
    param(
        [string]$Type,
        [string]$Extension,
        [string]$Description,
        $Changes,
        [string[]]$CleanupKeys = @()
    )

    $opId = New-Guid
    $ts = Get-Timestamp

    $store = Read-Store
    if ($null -eq $store) { $store = Get-EmptyStore }
    $history = Read-History
    if ($null -eq $history) { $history = Get-EmptyHistory }

    # 阶段 1：读取 before，记录首次使用快照
    $prepared = @()
    foreach ($c in @($Changes)) {
        $before = Get-RegValueState $c.SubKey $c.ValueName $c.Hive
        $missing = @()
        if ($c.Target.ValueExisted) {
            $missing = @(Get-MissingKeysBelow $c.SubKey $c.Hive)
        }
        if ($null -eq (Get-OriginalState $store $c.SubKey $c.ValueName)) {
            $store.OriginalValues = @($store.OriginalValues) + @([pscustomobject]@{
                SubKey = $c.SubKey; ValueName = $c.ValueName
                KeyExisted = $before.KeyExisted; ValueExisted = $before.ValueExisted
                Kind = $before.Kind; Data = $before.Data
            })
        }
        $prepared += [pscustomobject]@{
            SubKey = $c.SubKey; ValueName = $c.ValueName; Hive = $c.Hive
            Target = $c.Target; Before = $before; MissingKeys = $missing
        }
    }

    # 阶段 2：先持久化快照
    Write-Store $store

    # 阶段 3：写前日志（pending）
    $pendingChanges = @($prepared | ForEach-Object {
        [pscustomobject]@{
            SubKey = $_.SubKey; ValueName = $_.ValueName; Hive = $_.Hive
            Before = $_.Before; After = $_.Target; CreatedKeys = @($_.MissingKeys)
        }
    })
    $op = [pscustomobject]@{
        Id = $opId; Timestamp = $ts; Type = $Type; Extension = $Extension
        Description = $Description; Status = 'Pending'; Changes = $pendingChanges
        DeletedKeys = @()
    }
    $history.Operations = @($history.Operations) + @($op)
    Write-History $history

    # 阶段 4：执行
    $actualChanges = @()
    $errorOccurred = $false
    foreach ($p in $prepared) {
        try {
            if ($p.Target.ValueExisted) {
                $null = New-RegKey $p.SubKey $p.Hive
                Set-RegValue -SubKey $p.SubKey -ValueName $p.ValueName -Kind $p.Target.Kind -Data $p.Target.Data -Hive $p.Hive
            }
            else {
                Remove-RegValue -SubKey $p.SubKey -ValueName $p.ValueName -Hive $p.Hive
            }
            $after = Get-RegValueState $p.SubKey $p.ValueName $p.Hive
            $actualChanges += [pscustomobject]@{
                SubKey = $p.SubKey; ValueName = $p.ValueName; Hive = $p.Hive
                Before = $p.Before; After = $after; CreatedKeys = @($p.MissingKeys)
            }
        }
        catch {
            $errorOccurred = $true
            $after = Get-RegValueState $p.SubKey $p.ValueName $p.Hive
            $actualChanges += [pscustomobject]@{
                SubKey = $p.SubKey; ValueName = $p.ValueName; Hive = $p.Hive
                Before = $p.Before; After = $after; CreatedKeys = @($p.MissingKeys)
            }
            Write-Log ("操作失败: $Description -> $($_.Exception.Message)")
            break
        }
    }

    # 阶段 5：清理本工具创建的空键（最深优先）
    $deletedKeys = @()
    if (-not $errorOccurred) {
        foreach ($k in (@($CleanupKeys) | Sort-Object { $_.Length } -Descending)) {
            if (Remove-RegKeyIfEmpty $k 'HKCU') { $deletedKeys += $k }
        }
    }

    # 阶段 6：完成
    $op.Changes = @($actualChanges)
    $op.Status = if ($errorOccurred) { 'Failed' } else { 'Completed' }
    $op.DeletedKeys = @($deletedKeys)
    Write-History $history

    Invoke-ShellNotify

    if ($errorOccurred) {
        throw '操作执行失败，部分注册表更改可能已应用。请查看操作历史。'
    }
    return $op
}

function Recover-PendingOperations {
    $history = Read-History
    if ($null -eq $history) { return @() }
    $recovered = @()
    foreach ($op in @($history.Operations)) {
        if ($op.Status -ne 'Pending') { continue }
        # 保存写入前的意图（After = 目标值），用于判断实际执行程度
        $intended = @($op.Changes)
        $total = $intended.Count
        $applied = 0
        $newChanges = @()
        foreach ($ch in $intended) {
            $actual = Get-RegValueState $ch.SubKey $ch.ValueName $ch.Hive
            if (Test-ValueEqual $actual $ch.After) { $applied++ }
            $newChanges += [pscustomobject]@{
                SubKey = $ch.SubKey; ValueName = $ch.ValueName; Hive = $ch.Hive
                Before = $ch.Before; After = $actual; CreatedKeys = @($ch.CreatedKeys)
            }
        }
        $op.Changes = @($newChanges)
        if ($total -eq 0) {
            $op.Status = 'Completed'
        } elseif ($applied -eq $total) {
            $op.Status = 'Completed'      # 全部改动已落地
        } elseif ($applied -eq 0) {
            $op.Status = 'NotExecuted'    # 完全未执行
        } else {
            $op.Status = 'Partial'        # 部分执行
        }
        $op | Add-Member -NotePropertyName Recovered -NotePropertyValue $true -Force
        $op | Add-Member -NotePropertyName AppliedCount -NotePropertyValue $applied -Force
        $recovered += $op
    }
    if ($recovered.Count -gt 0) {
        Write-History $history
        Write-Log ("已恢复 $($recovered.Count) 条未完成操作记录。")
    }
    return @($recovered)
}

# ============================================================
# 设置图标
# ============================================================
function Set-ExtensionIcon {
    param(
        [string]$Extension,
        [string]$IconAbsolutePath,
        [int]$IconIndex,
        [string]$TargetLocation,
        [string]$TargetProgId
    )
    $ext = Normalize-Extension $Extension
    if (-not (Test-IconFile $IconAbsolutePath)) {
        throw "图标文件不存在或无效：$IconAbsolutePath"
    }

    $data = '"' + $IconAbsolutePath + '",' + [int]$IconIndex

    if ($TargetLocation -eq 'ProgId') {
        if ([string]::IsNullOrWhiteSpace($TargetProgId)) { throw 'ProgID 目标不能为空。' }
        $subKey = "Software\Classes\$TargetProgId\DefaultIcon"
    }
    else {
        $subKey = "Software\Classes\$ext\DefaultIcon"
    }

    $target = New-State -KeyExisted $true -ValueExisted $true -Kind 'String' -Data $data
    $change = [pscustomobject]@{ SubKey = $subKey; ValueName = ''; Hive = 'HKCU'; Target = $target }

    $op = Invoke-Operation -Type 'SetIcon' -Extension $ext `
        -Description "设置 $ext 图标为 $IconAbsolutePath , $IconIndex （位置：$TargetLocation）" `
        -Changes @($change)

    $stored = ConvertTo-StoredIconPath $IconAbsolutePath
    $entry = [pscustomobject]@{
        Extension = $ext
        IconPath = $stored.StoredPath
        IsExternal = $stored.IsExternal
        IconIndex = [int]$IconIndex
        TargetLocation = $TargetLocation
        TargetProgId = $TargetProgId
        Applied = $true
        UpdatedAt = (Get-Timestamp)
    }
    Upsert-ConfigExtension $entry
    return $op
}

# ============================================================
# 配置管理
# ============================================================
function Get-ConfigExtensions {
    $config = Read-Config
    if ($null -eq $config) { return @() }
    return @($config.Extensions)
}

function Get-ConfigEntry {
    param([string]$Extension)
    foreach ($e in @(Get-ConfigExtensions)) {
        if ($e.Extension -ieq $Extension) { return $e }
    }
    return $null
}

function Upsert-ConfigExtension {
    param($Entry)
    $config = Read-Config
    if ($null -eq $config) { $config = Get-EmptyConfig }
    $newList = @()
    $found = $false
    foreach ($e in @($config.Extensions)) {
        if ($e.Extension -ieq $Entry.Extension) { $newList += $Entry; $found = $true }
        else { $newList += $e }
    }
    if (-not $found) { $newList += $Entry }
    $config.Extensions = @($newList)
    Write-Config $config
}

function Remove-ConfigExtension {
    param([string]$Extension)
    $config = Read-Config
    if ($null -eq $config) { return }
    $newList = @($config.Extensions | Where-Object { $_.Extension -ine $Extension })
    $config.Extensions = @($newList)
    Write-Config $config
}

function Set-AllConfigApplied {
    param([bool]$Applied)
    $config = Read-Config
    if ($null -eq $config) { return }
    foreach ($e in @($config.Extensions)) {
        $e.Applied = $Applied
        $e.UpdatedAt = (Get-Timestamp)
    }
    Write-Config $config
}

# ============================================================
# 回滚规划
# ============================================================
function Build-ChangeIndex {
    param($History)
    $index = @{}
    foreach ($op in @($History.Operations)) {
        foreach ($ch in @($op.Changes)) {
            $k = Get-StateKey $ch.SubKey $ch.ValueName
            if (-not $index.ContainsKey($k)) {
                $index[$k] = New-Object System.Collections.ArrayList
            }
            [void]$index[$k].Add([pscustomobject]@{
                OpId = $op.Id; Timestamp = $op.Timestamp
                Before = $ch.Before; After = $ch.After; CreatedKeys = @($ch.CreatedKeys)
            })
        }
    }
    return $index
}

function Get-ExpectedState {
    param($Index, $Store, [string]$SubKey, [string]$ValueName)
    $k = Get-StateKey $SubKey $ValueName
    if (-not $Index.ContainsKey($k)) {
        $o = Get-OriginalState $Store $SubKey $ValueName
        if ($null -ne $o) { return (New-State $o.KeyExisted $o.ValueExisted $o.Kind $o.Data) }
        return (New-State -KeyExisted $false -ValueExisted $false)
    }
    $list = $Index[$k]
    $last = $list[$list.Count - 1]
    return $last.After
}

function Get-StateAt {
    param($Index, $Store, [string]$SubKey, [string]$ValueName, $Cutoff)
    $k = Get-StateKey $SubKey $ValueName
    if (-not $Index.ContainsKey($k)) {
        $o = Get-OriginalState $Store $SubKey $ValueName
        if ($null -ne $o) { return (New-State $o.KeyExisted $o.ValueExisted $o.Kind $o.Data) }
        return $null
    }
    $last = $null
    foreach ($ch in $Index[$k]) {
        if ($null -ne $Cutoff -and ([datetime]$ch.Timestamp -ge [datetime]$Cutoff)) { break }
        $last = $ch
    }
    if ($null -eq $last) {
        $o = Get-OriginalState $Store $SubKey $ValueName
        if ($null -ne $o) { return (New-State $o.KeyExisted $o.ValueExisted $o.Kind $o.Data) }
        return $null
    }
    return $last.After
}

function New-PlanChange {
    param([string]$SubKey, [string]$ValueName, $Target, $Index, $Store)
    $cur = Get-RegValueState $SubKey $ValueName 'HKCU'
    $expected = Get-ExpectedState $Index $Store $SubKey $ValueName
    return [pscustomobject]@{
        SubKey = $SubKey; ValueName = $ValueName; Hive = 'HKCU'
        Target = $Target; Current = $cur; Expected = $expected
        NeedsConfirm = (-not (Test-ValueEqual $cur $expected))
        Conflict = $false
    }
}

# 备份完整性检查：首次使用快照缺失/为空但存在“曾经使用”证据时，拒绝并明确提示，
# 绝不假装恢复成功。
function Assert-BackupAvailable {
    param($Store, $History)
    $hasOriginal = ($null -ne $Store -and @($Store.OriginalValues).Count -gt 0)
    if ($hasOriginal) { return }
    $hasHistory = ($null -ne $History -and @($History.Operations).Count -gt 0)
    $hasConfig = (@(Get-ConfigExtensions).Count -gt 0)
    if ($hasHistory -or $hasConfig) {
        throw '首次使用快照（store.json）缺失或为空，无法保证完整恢复。请勿删除 Data 目录下的备份文件。'
    }
}

function Get-FullRestorePlan {
    $history = Read-History; $store = Read-Store
    if ($null -eq $history) { $history = Get-EmptyHistory }
    if ($null -eq $store) { $store = Get-EmptyStore }
    Assert-BackupAvailable $store $history
    $index = Build-ChangeIndex $history

    $keys = @()
    foreach ($v in @($store.OriginalValues)) { $k = Get-StateKey $v.SubKey $v.ValueName; if ($keys -notcontains $k) { $keys += $k } }
    foreach ($op in @($history.Operations)) { foreach ($ch in @($op.Changes)) { $k = Get-StateKey $ch.SubKey $ch.ValueName; if ($keys -notcontains $k) { $keys += $k } } }

    $changes = @()
    foreach ($k in $keys) {
        $parts = $k -split [char]31
        $sub = $parts[0]; $vn = $parts[1]
        $orig = Get-OriginalState $store $sub $vn
        $target = if ($null -ne $orig) { New-State $orig.KeyExisted $orig.ValueExisted $orig.Kind $orig.Data } else { New-State -KeyExisted $false -ValueExisted $false }
        $changes += (New-PlanChange $sub $vn $target $index $store)
    }

    $cleanup = @()
    foreach ($op in @($history.Operations)) { foreach ($ch in @($op.Changes)) { foreach ($ck in @($ch.CreatedKeys)) { if ($cleanup -notcontains $ck) { $cleanup += $ck } } } }

    return [pscustomobject]@{
        Mode = 'RestoreAll'; OperationId = $null; Date = $null
        Changes = $changes; CleanupKeys = $cleanup
        HasConflict = $false
        NeedsConfirmation = (@($changes | Where-Object { $_.NeedsConfirm }).Count -gt 0)
    }
}

function Get-DateRollbackPlan {
    param([datetime]$Date)
    $cutoff = $Date.Date
    $history = Read-History; $store = Read-Store
    if ($null -eq $history) { $history = Get-EmptyHistory }
    if ($null -eq $store) { $store = Get-EmptyStore }
    Assert-BackupAvailable $store $history
    $index = Build-ChangeIndex $history

    $opsIn = @($history.Operations | Where-Object { ([datetime]$_.Timestamp) -ge $cutoff })

    $keys = @(); $cleanup = @()
    foreach ($op in $opsIn) {
        foreach ($ch in @($op.Changes)) {
            $k = Get-StateKey $ch.SubKey $ch.ValueName; if ($keys -notcontains $k) { $keys += $k }
            foreach ($ck in @($ch.CreatedKeys)) { if ($cleanup -notcontains $ck) { $cleanup += $ck } }
        }
    }

    $changes = @()
    foreach ($k in $keys) {
        $parts = $k -split [char]31
        $sub = $parts[0]; $vn = $parts[1]
        $target = Get-StateAt $index $store $sub $vn $cutoff
        if ($null -eq $target) { $target = New-State -KeyExisted $false -ValueExisted $false }
        $changes += (New-PlanChange $sub $vn $target $index $store)
    }

    return [pscustomobject]@{
        Mode = 'RollbackDate'; OperationId = $null; Date = $Date
        Changes = $changes; CleanupKeys = $cleanup
        HasConflict = $false
        NeedsConfirmation = (@($changes | Where-Object { $_.NeedsConfirm }).Count -gt 0)
    }
}

function Get-SingleRollbackPlan {
    param([string]$OperationId)
    $history = Read-History; $store = Read-Store
    if ($null -eq $history) { $history = Get-EmptyHistory }
    if ($null -eq $store) { $store = Get-EmptyStore }
    $index = Build-ChangeIndex $history

    $op = $null
    foreach ($o in @($history.Operations)) { if ($o.Id -eq $OperationId) { $op = $o; break } }
    if ($null -eq $op) { throw '找不到指定的操作。' }

    $changes = @(); $cleanup = @(); $conflicts = @()
    foreach ($ch in @($op.Changes)) {
        $k = Get-StateKey $ch.SubKey $ch.ValueName
        $target = New-State $ch.Before.KeyExisted $ch.Before.ValueExisted $ch.Before.Kind $ch.Before.Data

        $later = $false
        if ($index.ContainsKey($k)) {
            foreach ($ch2 in $index[$k]) {
                if ($ch2.OpId -ne $OperationId -and ([datetime]$ch2.Timestamp -gt [datetime]$op.Timestamp)) {
                    $later = $true
                }
            }
        }
        if ($later) { $conflicts += "值 [$($ch.SubKey)] 存在后续操作依赖，无法安全单项回滚，请改用按日期回滚。" }

        $cur = Get-RegValueState $ch.SubKey $ch.ValueName 'HKCU'
        $expected = Get-ExpectedState $index $store $ch.SubKey $ch.ValueName
        $changes += [pscustomobject]@{
            SubKey = $ch.SubKey; ValueName = $ch.ValueName; Hive = 'HKCU'
            Target = $target; Current = $cur; Expected = $expected
            NeedsConfirm = (-not (Test-ValueEqual $cur $expected))
            Conflict = $later
        }
        foreach ($ck in @($ch.CreatedKeys)) { if ($cleanup -notcontains $ck) { $cleanup += $ck } }
    }

    return [pscustomobject]@{
        Mode = 'RollbackSingle'; OperationId = $OperationId; Date = $null
        Changes = $changes; CleanupKeys = $cleanup
        HasConflict = ($conflicts.Count -gt 0); Conflicts = $conflicts
        NeedsConfirmation = (@($changes | Where-Object { $_.NeedsConfirm }).Count -gt 0)
    }
}

function Get-ExtensionRestorePlan {
    param([string]$Extension)
    $ext = Normalize-Extension $Extension
    $history = Read-History; $store = Read-Store
    if ($null -eq $history) { $history = Get-EmptyHistory }
    if ($null -eq $store) { $store = Get-EmptyStore }
    Assert-BackupAvailable $store $history
    $index = Build-ChangeIndex $history

    # 当前仍在管理（config 中且已应用）的扩展名，用于判断共享 ProgID
    $managed = @{}
    foreach ($e in @(Get-ConfigExtensions)) {
        if ($e.Applied) { $managed[$e.Extension.ToLowerInvariant()] = $true }
    }
    # 操作 ID -> 扩展名映射
    $opExt = @{}
    foreach ($op in @($history.Operations)) {
        if ($op.Extension) { $opExt[$op.Id] = $op.Extension.ToLowerInvariant() }
    }

    $keys = @()
    foreach ($op in @($history.Operations)) {
        if ($op.Extension -ine $ext) { continue }
        foreach ($ch in @($op.Changes)) {
            $k = Get-StateKey $ch.SubKey $ch.ValueName; if ($keys -notcontains $k) { $keys += $k }
        }
    }
    # 收集所有涉及这些键的操作的 CreatedKeys（含首次创建该键的其他扩展名操作），
    # 确保删除最后一个共享扩展名时也能一并清理本工具创建的键。
    $cleanup = @()
    foreach ($op in @($history.Operations)) {
        foreach ($ch in @($op.Changes)) {
            $k = Get-StateKey $ch.SubKey $ch.ValueName
            if ($keys -contains $k) {
                foreach ($ck in @($ch.CreatedKeys)) { if ($cleanup -notcontains $ck) { $cleanup += $ck } }
            }
        }
    }

    $changes = @()
    foreach ($k in $keys) {
        $parts = $k -split [char]31
        $sub = $parts[0]; $vn = $parts[1]
        # 若该键仍被其他扩展名共享（共用 ProgID），则恢复到「其余仍在管理的扩展名」的最终值，
        # 而非首次快照，避免误恢复共享键值影响其他扩展名。
        $target = Get-StateWithoutExtension $index $store $opExt $managed $sub $vn $ext
        $changes += (New-PlanChange $sub $vn $target $index $store)
    }

    # 仅清理「不再被任何仍在管理的扩展名使用」的键
    $cleanup = @($cleanup | Where-Object {
        $ck = $_
        $usedByOther = $false
        foreach ($e in @(Get-ConfigExtensions)) {
            if ($e.Extension -ieq $ext) { continue }
            if ((Get-ConfigEntrySubKey $e) -ieq $ck) { $usedByOther = $true; break }
        }
        (-not $usedByOther)
    })

    return [pscustomobject]@{
        Mode = 'RemoveExtension'; OperationId = $null; Date = $null
        Changes = $changes; CleanupKeys = $cleanup
        HasConflict = $false
        NeedsConfirmation = (@($changes | Where-Object { $_.NeedsConfirm }).Count -gt 0)
    }
}

# 计算某键值在「排除指定扩展名、且只考虑仍在管理的扩展名」情况下的最终状态。
function Get-StateWithoutExtension {
    param($Index, $Store, $OpExt, $Managed, [string]$SubKey, [string]$ValueName, [string]$ExcludeExtension)
    $k = Get-StateKey $SubKey $ValueName
    $orig = Get-OriginalState $Store $SubKey $ValueName
    $origState = if ($null -ne $orig) { New-State $orig.KeyExisted $orig.ValueExisted $orig.Kind $orig.Data } else { New-State -KeyExisted $false -ValueExisted $false }
    if (-not $Index.ContainsKey($k)) { return $origState }
    $last = $null
    foreach ($ch in $Index[$k]) {
        $ext = if ($OpExt.ContainsKey($ch.OpId)) { $OpExt[$ch.OpId] } else { '' }
        if ($ext -ieq $ExcludeExtension) { continue }
        if ($ext -eq '') { continue }
        if (-not $Managed.ContainsKey($ext)) { continue }
        $last = $ch
    }
    if ($null -eq $last) { return $origState }
    return $last.After
}

# 计算某配置条目对应的 DefaultIcon 子键路径。
function Get-ConfigEntrySubKey {
    param($Entry)
    if ($Entry.TargetLocation -eq 'ProgId' -and $Entry.TargetProgId) {
        return "Software\Classes\$($Entry.TargetProgId)\DefaultIcon"
    }
    return "Software\Classes\$($Entry.Extension)\DefaultIcon"
}

# ============================================================
# 执行回滚计划
# ============================================================
function Invoke-Plan {
    param($Plan, [string]$Type, [string]$Description, $SkipChanges = @())
    $skipSet = @{}
    foreach ($s in @($SkipChanges)) { $skipSet[$s] = $true }

    $intents = @()
    foreach ($c in @($Plan.Changes)) {
        if ($c.Conflict) { continue }
        $k = Get-StateKey $c.SubKey $c.ValueName
        if ($skipSet.ContainsKey($k)) { continue }
        $intents += [pscustomobject]@{ SubKey = $c.SubKey; ValueName = $c.ValueName; Hive = $c.Hive; Target = $c.Target }
    }

    return (Invoke-Operation -Type $Type -Extension '' -Description $Description -Changes $intents -CleanupKeys $Plan.CleanupKeys)
}

function Invoke-RestoreAll {
    $plan = Get-FullRestorePlan
    $op = Invoke-Plan $plan 'RestoreAll' '全部恢复：恢复到首次使用前状态'
    Set-AllConfigApplied $false
    return $op
}

function Invoke-RollbackDate {
    param([datetime]$Date)
    $plan = Get-DateRollbackPlan $Date
    return (Invoke-Plan $plan 'RollbackDate' "按日期回滚：恢复到 $($Date.ToString('yyyy-MM-dd')) 之前")
}

function Invoke-RollbackSingle {
    param([string]$OperationId)
    $plan = Get-SingleRollbackPlan $OperationId
    if ($plan.HasConflict) {
        throw ($plan.Conflicts -join "`n")
    }
    return (Invoke-Plan $plan 'RollbackSingle' "单项回滚：$OperationId")
}

# ============================================================
# 移动准备 / 重新应用 / 删除扩展名
# ============================================================
function Invoke-MovePrepare {
    $plan = Get-FullRestorePlan
    $op = Invoke-Plan $plan 'MovePrepare' '移动准备：撤销当前图标关联（保留配置与备份）'
    Set-AllConfigApplied $false
    return $op
}

function Get-ReapplySummary {
    $summary = @()
    foreach ($e in @(Get-ConfigExtensions)) {
        $abs = Resolve-StoredIconPath $e.IconPath ([bool]$e.IsExternal)
        $valid = Test-IconFile $abs
        $diag = Get-ExtensionDiagnosis $e.Extension
        $rec = Select-TargetLocation $diag
        $summary += [pscustomobject]@{
            Extension = $e.Extension
            IconPath = $abs
            IconValid = $valid
            TargetLocation = $e.TargetLocation
            TargetProgId = $e.TargetProgId
            RecommendedLocation = $rec.Location
            Reason = $rec.Reason
            Impact = $rec.Impact
            Warnings = @($rec.Warnings)
        }
    }
    return @($summary)
}

function Invoke-Reapply {
    $results = @()
    foreach ($e in @(Get-ConfigExtensions)) {
        try {
            $abs = Resolve-StoredIconPath $e.IconPath ([bool]$e.IsExternal)
            if (-not (Test-IconFile $abs)) {
                $results += [pscustomobject]@{ Extension = $e.Extension; Ok = $false; Message = "图标文件不存在或无效：$abs" }
                continue
            }
            $diag = Get-ExtensionDiagnosis $e.Extension
            $rec = Select-TargetLocation $diag

            $loc = $e.TargetLocation
            $progId = $e.TargetProgId
            if ($loc -eq 'ProgId' -and $progId -and $diag.EffectiveProgId -and ($diag.EffectiveProgId -ine $progId)) {
                $loc = $rec.Location
                $progId = $rec.ProgId
            }

            $null = Set-ExtensionIcon -Extension $e.Extension -IconAbsolutePath $abs -IconIndex ([int]$e.IconIndex) -TargetLocation $loc -TargetProgId $progId
            $results += [pscustomobject]@{ Extension = $e.Extension; Ok = $true; Message = '已重新应用' }
        }
        catch {
            $results += [pscustomobject]@{ Extension = $e.Extension; Ok = $false; Message = $_.Exception.Message }
        }
    }
    return @($results)
}

function Invoke-RemoveExtension {
    param([string]$Extension)
    $ext = Normalize-Extension $Extension
    $plan = Get-ExtensionRestorePlan $ext
    $op = Invoke-Plan $plan 'RemoveExtension' "删除扩展名 $ext 并恢复其图标"
    Remove-ConfigExtension $ext
    return $op
}

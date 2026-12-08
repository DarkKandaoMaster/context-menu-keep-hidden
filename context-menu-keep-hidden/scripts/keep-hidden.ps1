<#
.SYNOPSIS
  让"重启后又回来"的经典右键菜单项保持隐藏：给 shell 动词键加 LegacyDisable，
  并建一个登录后自动重新加上的计划任务。不删除任何注册表键，可随时 -Undo 撤销。

.EXAMPLE
  # 1. 按显示文字或程序名查找菜单项在注册表里的位置（只读）
  powershell -ExecutionPolicy Bypass -File keep-hidden.ps1 -Find Tailscale

  # 2. 预览（只读）
  powershell -ExecutionPolicy Bypass -File keep-hidden.ps1 -Key 'HKLM\SOFTWARE\Classes\*\shell\tailscale'

  # 3. 执行：建计划任务并立即运行一次（HKLM 的键会弹 UAC）
  powershell -ExecutionPolicy Bypass -File keep-hidden.ps1 -Key 'HKLM\SOFTWARE\Classes\*\shell\tailscale' -Apply

  # 4. 检查状态（只读）
  powershell -ExecutionPolicy Bypass -File keep-hidden.ps1 -Key 'HKLM\SOFTWARE\Classes\*\shell\tailscale' -Check

  # 撤销：删除计划任务，去掉 LegacyDisable（HKLM 的键会弹 UAC）
  powershell -ExecutionPolicy Bypass -File keep-hidden.ps1 -Key 'HKLM\SOFTWARE\Classes\*\shell\tailscale' -Undo
#>
param(
    [string]$Find,
    [string]$Key,
    [string]$TaskName,
    [int]$DelaySeconds = 60,
    [switch]$Apply,
    [switch]$Check,
    [switch]$Undo,
    [string]$LogFile   # 内部用：提权子进程把输出写到这里
)

$ErrorActionPreference = 'Stop'

function Say([string]$m) {
    Write-Host $m
    if ($LogFile) { Add-Content -LiteralPath $LogFile -Value $m -Encoding UTF8 }
}

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------- -Find：在常见的右键菜单位置里搜索 ----------
if ($Find) {
    $roots = 'HKLM\SOFTWARE\Classes', 'HKCU\Software\Classes'
    $locs = '*\shell', '*\shellex\ContextMenuHandlers',
            'AllFilesystemObjects\shell', 'AllFilesystemObjects\shellex\ContextMenuHandlers',
            'Directory\shell', 'Directory\shellex\ContextMenuHandlers',
            'Directory\Background\shell', 'Directory\Background\shellex\ContextMenuHandlers',
            'Folder\shell', 'Folder\shellex\ContextMenuHandlers',
            'Drive\shell', 'Drive\shellex\ContextMenuHandlers',
            'DesktopBackground\Shell', 'DesktopBackground\shellex\ContextMenuHandlers',
            'SystemFileAssociations'
    $hit = $false
    foreach ($r in $roots) {
        foreach ($l in $locs) {
            $out = cmd /c "reg query `"$r\$l`" /s /f `"$Find`" 2>nul"
            $lines = $out | Where-Object { $_ -match '^HKEY_' -or $_ -match '^\s{4}\S' }
            if ($lines) { $hit = $true; $lines; '' }
        }
    }
    if (-not $hit) {
        Write-Host "没找到包含 '$Find' 的项。shellex 处理程序的显示文字在 DLL 里，注册表里搜不到，换成程序名/厂商名再试。"
    }
    exit 0
}

if (-not $Key) { throw '请用 -Find <文字> 查找，或用 -Key <注册表路径> 指定菜单项。' }

# ---------- 规范化键路径 ----------
$k = $Key.Trim().TrimEnd('\')
$k = $k -replace '^HKEY_LOCAL_MACHINE\\', 'HKLM\' -replace '^HKEY_CURRENT_USER\\', 'HKCU\' -replace '^HKEY_CLASSES_ROOT\\', 'HKCR\'
if ($k -match '^HKCR\\(.+)$') {
    $rest = $Matches[1]
    if ([Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Software\Classes\$rest")) { $k = "HKCU\Software\Classes\$rest" }
    else { $k = "HKLM\SOFTWARE\Classes\$rest" }
    Write-Host "HKCR 是合并视图，实际位置：$k"
}
if ($k -notmatch '^(HKLM|HKCU)\\(.+)$') { throw "只支持 HKLM\ 或 HKCU\ 开头的路径：$Key" }
$hive = $Matches[1]; $sub = $Matches[2]
if ($sub -match '\\shellex\\') {
    throw '这是 shellex（COM 外壳扩展），LegacyDisable 对它无效。见 SKILL.md 里"shellex 处理程序"一节。'
}
if ($sub -notmatch '\\shell\\[^\\]+$') { throw "路径应指向某个 shell 动词键（...\shell\<动词>）：$k" }

$base = if ($hive -eq 'HKLM') { [Microsoft.Win32.Registry]::LocalMachine } else { [Microsoft.Win32.Registry]::CurrentUser }
$leaf = Split-Path $sub -Leaf
if (-not $TaskName) { $TaskName = 'KeepHidden-ContextMenu-' + ($leaf -replace '[^\w\-]', '_') }
$needAdmin = ($hive -eq 'HKLM')
$userId = "$env:USERDOMAIN\$env:USERNAME"

function Show-KeyState {
    $rk = $base.OpenSubKey($sub)
    if (-not $rk) { Say "键不存在：$k"; return }
    Say "键：$k"
    foreach ($n in $rk.GetValueNames()) {
        $label = if ($n -eq '') { '(默认)' } else { $n }
        Say ("    {0} = {1}" -f $label, $rk.GetValue($n))
    }
    $cmd = $base.OpenSubKey("$sub\command")
    if ($cmd) { Say ("    command = {0}" -f $cmd.GetValue('')) }
    $has = $rk.GetValueNames() -contains 'LegacyDisable'
    Say ("LegacyDisable：{0}" -f $(if ($has) { '有（菜单项已隐藏）' } else { '无（菜单项会显示）' }))
}

function Invoke-Elevated([string]$mode) {
    $log = Join-Path $env:TEMP ('keep-hidden-{0}.log' -f (Get-Date -Format 'yyyyMMddHHmmss'))
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"",
           '-Key', "`"$k`"", '-TaskName', "`"$TaskName`"", '-DelaySeconds', $DelaySeconds, $mode,
           '-LogFile', "`"$log`"")
    Write-Host '需要管理员权限，即将弹出 UAC 窗口，请点"是"……'
    try { Start-Process powershell -Verb RunAs -Wait -ArgumentList $a }
    catch { throw '提权失败或 UAC 被取消。' }
    if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Encoding UTF8 }
    else { Write-Warning '没有拿到提权进程的输出。' }
}

# ---------- -Apply ----------
if ($Apply) {
    if (-not $base.OpenSubKey($sub)) { throw "键不存在：$k" }
    if ($needAdmin -and -not (Test-Admin)) { Invoke-Elevated '-Apply'; exit 0 }
    try {
        $act = New-ScheduledTaskAction -Execute 'reg.exe' -Argument "add `"$k`" /v LegacyDisable /t REG_SZ /f"
        if ($hive -eq 'HKLM') {
            $trg = New-ScheduledTaskTrigger -AtLogOn
            $pri = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        } else {
            # HKCU 必须以当前用户身份写，用 SYSTEM 会写到 SYSTEM 自己的配置单元里
            $trg = New-ScheduledTaskTrigger -AtLogOn -User $userId
            $pri = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
        }
        $trg.Delay = "PT${DelaySeconds}S"
        $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger $trg -Principal $pri -Settings $set -Force | Out-Null
        Say "已创建计划任务：$TaskName（登录后 $DelaySeconds 秒运行）"
        Start-ScheduledTask -TaskName $TaskName
        Start-Sleep -Seconds 3
        $info = Get-ScheduledTaskInfo -TaskName $TaskName
        Say ("立即运行一次，LastTaskResult = {0}（0 表示成功）" -f $info.LastTaskResult)
        Show-KeyState
    } catch { Say "ERROR: $_" }
    exit 0
}

# ---------- -Undo ----------
if ($Undo) {
    if ($needAdmin -and -not (Test-Admin)) { Invoke-Elevated '-Undo'; exit 0 }
    try {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
            Say "已删除计划任务：$TaskName"
        } else { Say "计划任务不存在：$TaskName" }
        $rk = $base.OpenSubKey($sub, $true)
        if ($rk -and ($rk.GetValueNames() -contains 'LegacyDisable')) {
            $rk.DeleteValue('LegacyDisable'); Say '已去掉 LegacyDisable，菜单项恢复显示。'
        }
        Show-KeyState
    } catch { Say "ERROR: $_" }
    exit 0
}

# ---------- 预览 / -Check ----------
Show-KeyState
Write-Host ''
Write-Host "计划任务名：$TaskName"
$t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($t) {
    $i = Get-ScheduledTaskInfo -TaskName $TaskName
    Write-Host ("    状态 {0}，上次运行 {1}，结果 {2}" -f $t.State, $i.LastRunTime, $i.LastTaskResult)
} elseif ($needAdmin -and -not (Test-Admin)) {
    $q = cmd /c "schtasks /query /tn `"$TaskName`" 2>&1"
    Write-Host '    以 SYSTEM 运行的任务，非管理员看不到详情。schtasks 返回：'
    $q | ForEach-Object { Write-Host "    $_" }
    Write-Host '    （"拒绝访问/Access is denied" = 任务存在；"找不到/cannot find" = 不存在）'
} else {
    Write-Host '    不存在'
}
if (-not $Check) {
    Write-Host ''
    Write-Host '预览：-Apply 会创建上面这个计划任务，执行：'
    Write-Host "    reg.exe add `"$k`" /v LegacyDisable /t REG_SZ /f"
    Write-Host ("    运行身份：{0}；{1}" -f $(if ($needAdmin) { 'SYSTEM' } else { $userId }),
        $(if ($needAdmin) { '需要管理员，会弹 UAC' } else { '不需要管理员' }))
}

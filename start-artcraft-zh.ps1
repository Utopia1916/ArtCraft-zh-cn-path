param(
    [switch]$PrepareOnly,
    [string]$ArtCraftPath,
    [switch]$ShowErrorDialog
)

$ErrorActionPreference = 'Stop'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$settingsDirectory = Join-Path $scriptRoot 'settings'
$sourcePathFile = Join-Path $settingsDirectory 'artcraft-path.txt'
$translatorScript = Join-Path $scriptRoot 'translator.mjs'
$logDirectory = Join-Path $scriptRoot 'logs'
$launcherLog = $null
$translator = $null
$app = $null
$mutex = $null
$lockTaken = $false
$readyFile = $null

function Write-LauncherLog([string]$message) {
    if ($launcherLog) {
        Add-Content -LiteralPath $launcherLog -Value "[$([DateTime]::Now.ToString('s'))] $message" -Encoding UTF8
    }
}

function Find-NodeExecutable {
    $candidates = @((Join-Path $scriptRoot 'runtime\node.exe'))
    foreach ($directory in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($directory) { $candidates += Join-Path $directory 'nodejs\node.exe' }
    }
    if ($env:LOCALAPPDATA) { $candidates += Join-Path $env:LOCALAPPDATA 'Programs\nodejs\node.exe' }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    $command = Get-Command 'node.exe' -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    throw '未找到 Node.js。请重新解压完整补丁包，或安装 Node.js 22 以上版本。'
}

function Find-ArtCraftExecutable {
    if ($ArtCraftPath) {
        if (-not (Test-Path -LiteralPath $ArtCraftPath -PathType Leaf)) {
            throw "指定的 ArtCraft 程序不存在：$ArtCraftPath"
        }
        return (Resolve-Path -LiteralPath $ArtCraftPath).ProviderPath
    }
    $candidates = @()
    if (Test-Path -LiteralPath $sourcePathFile -PathType Leaf) {
        $candidates += [IO.File]::ReadAllText($sourcePathFile).Trim()
    }
    $parentDirectory = Split-Path -Parent $scriptRoot
    $candidates += Join-Path $parentDirectory 'artcraft.exe'
    $candidates += Join-Path $parentDirectory 'ArtCraft\artcraft.exe'
    foreach ($directory in @($env:LOCALAPPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($directory) { $candidates += Join-Path $directory 'ArtCraft\artcraft.exe' }
    }
    if ($env:LOCALAPPDATA) { $candidates += Join-Path $env:LOCALAPPDATA 'Programs\ArtCraft\artcraft.exe' }
    foreach ($candidate in $candidates | Select-Object -Unique) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $candidate).ProviderPath
        }
    }
    foreach ($registryRoot in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
        foreach ($entry in Get-ItemProperty -Path $registryRoot -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match '^ArtCraft' }) {
            if ($entry.InstallLocation) { $candidates += Join-Path ([string]$entry.InstallLocation).Trim('"') 'artcraft.exe' }
            if ($entry.DisplayIcon) {
                $displayIcon = ([string]$entry.DisplayIcon -replace ',\s*-?\d+\s*$', '').Trim().Trim('"')
                if ([IO.Path]::GetExtension($displayIcon) -ieq '.exe') { $candidates += $displayIcon }
            }
        }
    }
    foreach ($candidate in $candidates | Select-Object -Unique) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $candidate).ProviderPath
        }
    }
    if ($PrepareOnly) { throw '未找到 ArtCraft。请通过 -ArtCraftPath 指定 artcraft.exe。' }
    Add-Type -AssemblyName System.Windows.Forms
    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    try {
        $dialog.Title = '请选择已安装的 ArtCraft 程序'
        $dialog.Filter = 'ArtCraft (artcraft.exe)|artcraft.exe'
        $dialog.CheckFileExists = $true
        if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { throw '未选择 ArtCraft 程序。' }
        return $dialog.FileName
    } finally { $dialog.Dispose() }
}

function Test-DebugListener([int]$port, [int]$appId) {
    $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
    if (-not $listeners.Count) { return $false }
    foreach ($listener in $listeners) {
        if ($listener.LocalAddress -ne '127.0.0.1' -and $listener.LocalAddress -ne '::1') {
            throw "调试端口 $port 未绑定到本机回环地址。"
        }
        $owner = Get-CimInstance Win32_Process -Filter "ProcessId=$($listener.OwningProcess)"
        if (-not $owner -or $owner.Name -ine 'msedgewebview2.exe') {
            throw "端口 $port 被其他程序占用，请重新运行启动器。"
        }
        $ancestor = $owner
        $owned = $false
        for ($depth = 0; $depth -lt 16 -and $ancestor; $depth++) {
            if ($ancestor.ParentProcessId -eq $appId) { $owned = $true; break }
            $ancestor = Get-CimInstance Win32_Process -Filter "ProcessId=$($ancestor.ParentProcessId)"
        }
        if (-not $owned) { throw "调试端口 $port 不属于本次启动的 ArtCraft。" }
    }
    return $true
}

try {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\ArtCraftChineseLauncher')
    try { $lockTaken = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $lockTaken = $true }
    if (-not $lockTaken) { throw '中文版启动器已经在运行。' }
    [IO.Directory]::CreateDirectory($logDirectory) | Out-Null
    $previousLogs = @([IO.Directory]::EnumerateFiles($logDirectory) | Where-Object {
        [IO.Path]::GetFileName($_) -cmatch '^(launcher|translator)-\d{8}-\d{6}-\d{3}-\d+(-error)?\.log$'
    })
    $oldRuns = @($previousLogs | ForEach-Object {
        [IO.Path]::GetFileName($_) -replace '^(launcher|translator)-', '' -replace '(-error)?\.log$', ''
    } | Sort-Object -Unique -Descending | Select-Object -Skip 19)
    foreach ($oldLog in $previousLogs) {
        $oldRun = [IO.Path]::GetFileName($oldLog) -replace '^(launcher|translator)-', '' -replace '(-error)?\.log$', ''
        if ($oldRun -in $oldRuns) {
            try { [IO.File]::Delete($oldLog) } catch { }
        }
    }
    $runId = '{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'), $PID
    $launcherLog = Join-Path $logDirectory "launcher-$runId.log"
    $translatorLog = Join-Path $logDirectory "translator-$runId.log"
    $translatorErrorLog = Join-Path $logDirectory "translator-$runId-error.log"
    $readyFile = Join-Path $logDirectory "ready-$runId.json"
    $sourceExe = Find-ArtCraftExecutable
    if ([IO.Path]::GetFileName($sourceExe) -ine 'artcraft.exe') { throw '请选择官方 artcraft.exe。' }
    $nodeExe = Find-NodeExecutable
    $nodeVersion = & $nodeExe --version
    if ($LASTEXITCODE -ne 0 -or $nodeVersion -notmatch '^v(\d+)\.' -or [int]$Matches[1] -lt 22) {
        throw "需要 Node.js 22 以上版本，当前运行时返回：$nodeVersion"
    }
    foreach ($requiredFile in @($translatorScript, (Join-Path $scriptRoot 'zh-cn.js'))) {
        if (-not (Test-Path -LiteralPath $requiredFile -PathType Leaf)) { throw "补丁文件缺失：$requiredFile" }
    }
    [IO.Directory]::CreateDirectory($settingsDirectory) | Out-Null
    [IO.File]::WriteAllText($sourcePathFile, $sourceExe, [Text.UTF8Encoding]::new($false))
    Write-LauncherLog "ArtCraft=$sourceExe; Version=$((Get-Item -LiteralPath $sourceExe).VersionInfo.ProductVersion); Node=$nodeVersion"
    if ($PrepareOnly) {
        Write-Output $sourceExe
    } else {
        if (Get-Process -Name 'artcraft', 'ArtCraft-zh' -ErrorAction SilentlyContinue) {
            throw '请先在应用中退出正在运行的 ArtCraft，再运行中文版启动器。'
        }
        $reservation = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        try {
            $reservation.Start()
            $port = $reservation.LocalEndpoint.Port
        } finally { $reservation.Stop() }
        $startInfo = New-Object Diagnostics.ProcessStartInfo
        $startInfo.FileName = $sourceExe
        $startInfo.WorkingDirectory = Split-Path -Parent $sourceExe
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.EnvironmentVariables['WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'] = "--remote-debugging-address=127.0.0.1 --remote-debugging-port=$port"
        $app = [Diagnostics.Process]::Start($startInfo)
        Write-LauncherLog "Started ArtCraft PID=$($app.Id); DebugPort=$port"
        $deadline = [DateTime]::UtcNow.AddSeconds(60)
        $debugReady = $false
        while ([DateTime]::UtcNow -lt $deadline) {
            if ($app.HasExited) { throw "ArtCraft 已退出，退出代码 $($app.ExitCode)。" }
            if (Test-DebugListener $port $app.Id) { $debugReady = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if (-not $debugReady) { throw '60 秒内未发现属于 ArtCraft 的本机调试端口。' }
        Write-LauncherLog 'Verified WebView2 listener ownership and loopback binding.'
        $nodeArguments = '"{0}" --port {1} --parent-pid {2} --ready-file "{3}" --startup-timeout 60' -f $translatorScript, $port, $PID, $readyFile
        $translator = Start-Process -FilePath $nodeExe -ArgumentList $nodeArguments -WorkingDirectory $scriptRoot -WindowStyle Hidden -RedirectStandardOutput $translatorLog -RedirectStandardError $translatorErrorLog -PassThru
        $deadline = [DateTime]::UtcNow.AddSeconds(65)
        while (-not (Test-Path -LiteralPath $readyFile -PathType Leaf)) {
            if ($app.HasExited) { throw 'ArtCraft 在翻译完成前已退出。' }
            if ($translator.HasExited) { throw "翻译进程已退出，退出代码 $($translator.ExitCode)。详情见 $translatorErrorLog" }
            if ([DateTime]::UtcNow -ge $deadline) { throw "翻译器启动超时。详情见 $translatorLog 和 $translatorErrorLog" }
            Start-Sleep -Milliseconds 300
        }
        Write-LauncherLog 'ARTCRAFT_ZH_READY'
        while (-not $app.WaitForExit(1000)) {
            if ($translator.HasExited) { throw "翻译进程意外退出，退出代码 $($translator.ExitCode)。详情见 $translatorErrorLog" }
        }
        Write-LauncherLog "ArtCraft exited with code $($app.ExitCode)."
    }
} catch {
    $message = $_.Exception.Message
    try { Write-LauncherLog "ERROR: $message" } catch { }
    if ($launcherLog) { $message += "`n启动日志：$launcherLog" }
    if ($ShowErrorDialog) {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show($message, 'ArtCraft 中文版启动器', 'OK', 'Error') | Out-Null
    }
    [Console]::Error.WriteLine($message)
    exit 1
} finally {
    if ($translator) {
        if (-not $translator.HasExited) { $translator.Kill(); $translator.WaitForExit() }
        $translator.Dispose()
    }
    if ($app) { $app.Dispose() }
    if ($readyFile) {
        try { [IO.File]::Delete($readyFile) } catch { }
    }
    if ($lockTaken) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}

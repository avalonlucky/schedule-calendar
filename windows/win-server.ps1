param(
    [string]$BaseDir = "",
    [int]$PreferredPort = 17823
)

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http

# 隐藏控制台黑框（若由 .bat 启动）
try {
    Add-Type -Name WinConsoleHelper -Namespace ScheduleManager -MemberDefinition @"
[DllImport("kernel32.dll")]
public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")]
public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
"@ -ErrorAction SilentlyContinue | Out-Null
    $hwnd = [ScheduleManager.WinConsoleHelper]::GetConsoleWindow()
    if ($hwnd -ne [IntPtr]::Zero) {
        [void][ScheduleManager.WinConsoleHelper]::ShowWindow($hwnd, 0)
    }
} catch {}

try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072 } catch {}

$APP_ID = "project-calendar-local"
$DATA_FILENAME = "日程数据.json"
$HTML_FILENAME = "项目日历.html"
$UTF8_NO_BOM = New-Object System.Text.UTF8Encoding($false)
$UPDATE_SOURCES = @(
    "https://raw.githubusercontent.com/avalonlucky/schedule-calendar/main",
    "https://cdn.jsdelivr.net/gh/avalonlucky/schedule-calendar@main"
)

if ([string]::IsNullOrWhiteSpace($BaseDir)) {
    $BaseDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$BaseDir = $BaseDir.TrimEnd('\', '/')

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$HtmlCandidates = @(
    (Join-Path $BaseDir $HTML_FILENAME),
    (Join-Path $ScriptDir $HTML_FILENAME)
)

$ConfigDir = Join-Path $env:APPDATA "日程管理"
if (-not (Test-Path -LiteralPath $ConfigDir)) {
    New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
}
$ConfigPath = Join-Path $ConfigDir "config.json"
$CachedHtmlPath = Join-Path (Join-Path $ConfigDir "web") $HTML_FILENAME

function Get-HtmlVersion([string]$HtmlText) {
    if ([string]::IsNullOrEmpty($HtmlText)) { return "0.0.0" }
    $head = if ($HtmlText.Length -gt 2048) { $HtmlText.Substring(0, 2048) } else { $HtmlText }
    if ($head -match 'name="app-version"\s+content="([^"]+)"') {
        return $Matches[1]
    }
    return "0.0.0"
}

function Compare-SemVer([string]$A, [string]$B) {
    $pa = (($A -replace '^[vV]', '') -split '\.') | ForEach-Object { $n = 0; [void][int]::TryParse($_, [ref]$n); $n }
    $pb = (($B -replace '^[vV]', '') -split '\.') | ForEach-Object { $n = 0; [void][int]::TryParse($_, [ref]$n); $n }
    $len = [Math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $len; $i++) {
        $va = if ($i -lt $pa.Count) { $pa[$i] } else { 0 }
        $vb = if ($i -lt $pb.Count) { $pb[$i] } else { 0 }
        if ($va -gt $vb) { return 1 }
        if ($va -lt $vb) { return -1 }
    }
    return 0
}

function Resolve-HtmlPath {
    $ext = $HtmlCandidates[0]
    if ($ext -and (Test-Path -LiteralPath $ext -PathType Leaf)) { return $ext }
    $bundled = $HtmlCandidates[1]
    $hasBundled = $bundled -and (Test-Path -LiteralPath $bundled -PathType Leaf)
    $hasCached = Test-Path -LiteralPath $CachedHtmlPath -PathType Leaf
    if ($hasCached -and $hasBundled) {
        $cVer = Get-HtmlVersion ([System.IO.File]::ReadAllText($CachedHtmlPath, $UTF8_NO_BOM))
        $bVer = Get-HtmlVersion ([System.IO.File]::ReadAllText($bundled, $UTF8_NO_BOM))
        if ((Compare-SemVer $cVer $bVer) -ge 0) { return $CachedHtmlPath }
        return $bundled
    }
    if ($hasCached) { return $CachedHtmlPath }
    if ($hasBundled) { return $bundled }
    return $null
}

function Get-Sha256Hex([byte[]]$Bytes) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Bytes)
        return (-join ($hash | ForEach-Object { $_.ToString("x2") }))
    } finally {
        $sha.Dispose()
    }
}

function Fetch-UpdateBytes([string]$RelPath, [int]$TimeoutMs = 6000) {
    $encoded = [System.Uri]::EscapeUriString($RelPath)
    $ts = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $lastErr = "无法连接更新服务器"
    foreach ($base in $UPDATE_SOURCES) {
        $url = "$base/$encoded?t=$ts"
        try {
            $req = [System.Net.WebRequest]::Create($url)
            $req.Timeout = $TimeoutMs
            $req.Method = "GET"
            $req.Headers["User-Agent"] = "ScheduleManager/2.1"
            $resp = $req.GetResponse()
            try {
                $ms = New-Object System.IO.MemoryStream
                $resp.GetResponseStream().CopyTo($ms)
                $bytes = $ms.ToArray()
                $ms.Dispose()
                if ($bytes.Length -gt 0) { return $bytes }
            } finally {
                $resp.Close()
            }
        } catch {
            $lastErr = $_.Exception.Message
        }
    }
    throw $lastErr
}

function Write-AtomicUtf8([string]$FilePath, [string]$Text) {
    $dir = Split-Path -Parent $FilePath
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $tmp = Join-Path $dir (".tmp." + [Guid]::NewGuid().ToString("N") + ".json")
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, $UTF8_NO_BOM)
        if (Test-Path -LiteralPath $FilePath) {
            try {
                [System.IO.File]::Replace($tmp, $FilePath, $null)
            } catch {
                [System.IO.File]::Copy($tmp, $FilePath, $true)
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            }
        } else {
            [System.IO.File]::Move($tmp, $FilePath)
        }
    } catch {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Load-Config {
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return @{}
    }
    try {
        $raw = [System.IO.File]::ReadAllText($ConfigPath, $UTF8_NO_BOM)
        $obj = $raw | ConvertFrom-Json
        $res = @{}
        if ($obj -and $obj.PSObject.Properties.Match("storageDir").Count -gt 0) {
            $res["storageDir"] = [string]$obj.storageDir
        }
        return $res
    } catch {
        return @{}
    }
}

function Save-Config([hashtable]$Cfg) {
    $json = $Cfg | ConvertTo-Json -Depth 4
    Write-AtomicUtf8 -FilePath $ConfigPath -Text $json
}

function Read-StorageData([string]$DirPath) {
    $filePath = Join-Path $DirPath $DATA_FILENAME
    if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
        return @{ exists = $false; data = $null }
    }
    $text = [System.IO.File]::ReadAllText($filePath, $UTF8_NO_BOM)
    return @{ exists = $true; data = $text }
}

function Get-DirDisplayName([string]$DirPath) {
    if ([string]::IsNullOrWhiteSpace($DirPath)) { return "" }
    $trimmed = $DirPath.TrimEnd('\', '/')
    $leaf = Split-Path -Leaf $trimmed
    if ([string]::IsNullOrWhiteSpace($leaf)) { return $DirPath }
    return $leaf
}

function Find-RunningPort([int]$StartPort, [int]$MaxAttempts = 11) {
    for ($i = 0; $i -lt $MaxAttempts; $i++) {
        $p = $StartPort + $i
        try {
            $req = [System.Net.WebRequest]::Create("http://127.0.0.1:$p/api/health")
            $req.Timeout = 300
            $req.Method = "GET"
            $resp = $req.GetResponse()
            try {
                $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), $UTF8_NO_BOM)
                $body = $reader.ReadToEnd()
                $reader.Close()
                $obj = $body | ConvertFrom-Json
                if ($obj -and $obj.ok -eq $true -and $obj.app -eq $APP_ID) {
                    return $p
                }
            } finally {
                $resp.Close()
            }
        } catch {}
    }
    return 0
}

function Open-BrowserUrl([int]$Port) {
    try {
        Start-Process "http://127.0.0.1:$Port/"
    } catch {}
}

function Show-FolderPicker([string]$InitialDir) {
    $owner = New-Object System.Windows.Forms.Form
    $owner.TopMost = $true
    $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $owner.ShowInTaskbar = $false
    $owner.Opacity = 0
    $owner.Size = New-Object System.Drawing.Size(1, 1)

    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = "请选择日程数据的存储位置（将自动保存 $DATA_FILENAME，刷新或关机重启后仍默认使用此位置）"
    $dlg.ShowNewFolderButton = $true
    if (-not [string]::IsNullOrWhiteSpace($InitialDir) -and (Test-Path -LiteralPath $InitialDir -PathType Container)) {
        $dlg.SelectedPath = $InitialDir
    } else {
        $dlg.SelectedPath = [Environment]::GetFolderPath("Desktop")
    }

    try {
        $owner.Show()
        $owner.Activate()
        $res = $dlg.ShowDialog($owner)
        if ($res -eq [System.Windows.Forms.DialogResult]::OK -and -not [string]::IsNullOrWhiteSpace($dlg.SelectedPath)) {
            return $dlg.SelectedPath
        }
        return $null
    } finally {
        $dlg.Dispose()
        $owner.Close()
        $owner.Dispose()
    }
}

function New-CalendarTrayIcon {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::Transparent)
        $whiteBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
        $redBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(223, 64, 68))
        $blueBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(52, 120, 237))
        $orangeBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(242, 138, 36))
        $greenBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(49, 174, 114))
        $borderPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(200, 205, 215), 1)

        $g.FillRectangle($whiteBrush, 2, 2, 28, 28)
        $g.FillRectangle($redBrush, 2, 2, 28, 9)
        $g.DrawRectangle($borderPen, 2, 2, 27, 27)
        $g.FillRectangle($blueBrush, 6, 14, 13, 3)
        $g.FillRectangle($orangeBrush, 12, 19, 14, 3)
        $g.FillRectangle($greenBrush, 6, 24, 17, 3)

        $hIcon = $bmp.GetHicon()
        return [System.Drawing.Icon]::FromHandle($hIcon)
    } finally {
        $g.Dispose()
    }
}

function Send-ResponseBytes([System.Net.HttpListenerResponse]$Resp, [int]$StatusCode, [string]$ContentType, [byte[]]$Bytes) {
    $Resp.StatusCode = $StatusCode
    $Resp.ContentType = $ContentType
    $Resp.Headers["Cache-Control"] = "no-store"
    $Resp.ContentLength64 = $Bytes.Length
    if ($Bytes.Length -gt 0) {
        $Resp.OutputStream.Write($Bytes, 0, $Bytes.Length)
    }
    $Resp.OutputStream.Close()
}

function Send-Json([System.Net.HttpListenerResponse]$Resp, [int]$StatusCode, [hashtable]$Payload) {
    $json = $Payload | ConvertTo-Json -Depth 6 -Compress
    $bytes = $UTF8_NO_BOM.GetBytes($json)
    Send-ResponseBytes -Resp $Resp -StatusCode $StatusCode -ContentType "application/json; charset=utf-8" -Bytes $bytes
}

function Test-LocalRequest([System.Net.HttpListenerRequest]$Req) {
    $hostHeader = $Req.Headers["Host"]
    if ([string]::IsNullOrWhiteSpace($hostHeader)) { return $false }
    $hostName = ($hostHeader -split ":")[0].ToLowerInvariant()
    if ($hostName -ne "127.0.0.1" -and $hostName -ne "localhost") { return $false }

    $origin = $Req.Headers["Origin"]
    if (-not [string]::IsNullOrWhiteSpace($origin)) {
        try {
            $u = New-Object System.Uri($origin)
            $oh = $u.Host.ToLowerInvariant()
            if ($oh -ne "127.0.0.1" -and $oh -ne "localhost") { return $false }
        } catch {
            return $false
        }
    }
    return $true
}

# 1. 尝试直接绑定首选端口，若被占用先检查是否已有本服务实例（单实例秒开）
$listener = $null
$boundPort = 0

function Try-StartListener([int]$Port) {
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://127.0.0.1:$Port/")
    try {
        $l.Start()
        return $l
    } catch {
        try { $l.Close() } catch {}
        return $null
    }
}

$listener = Try-StartListener -Port $PreferredPort
if ($null -ne $listener) {
    $boundPort = $PreferredPort
} else {
    $existingPort = Find-RunningPort -StartPort $PreferredPort
    if ($existingPort -gt 0) {
        Open-BrowserUrl -Port $existingPort
        exit 0
    }
    for ($offset = 1; $offset -le 10; $offset++) {
        $candidate = $PreferredPort + $offset
        $listener = Try-StartListener -Port $candidate
        if ($null -ne $listener) {
            $boundPort = $candidate
            break
        }
    }
}

if ($null -eq $listener -or $boundPort -eq 0) {
    [void][System.Windows.Forms.MessageBox]::Show(
        "无法启动日程管理本地服务（端口 17823~17833 均被占用）。请关闭冲突程序后重试。",
        "日程管理",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    )
    exit 1
}

# 2. 托盘菜单
$script:shuttingDown = $false
$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Icon = New-CalendarTrayIcon
$notify.Text = "日程管理本地服务（运行中）"
$notify.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$openItem = $menu.Items.Add("打开日程管理")
$pathItem = $menu.Items.Add("尚未选择存储位置")
[void]$menu.Items.Add("-")
$quitItem = $menu.Items.Add("退出日程管理服务")
$notify.ContextMenuStrip = $menu

function Update-TrayPath {
    $cfg = Load-Config
    $d = $cfg["storageDir"]
    if (-not [string]::IsNullOrWhiteSpace($d)) {
        $pathItem.Text = "打开存储文件夹：" + (Get-DirDisplayName $d)
        $pathItem.Enabled = $true
    } else {
        $pathItem.Text = "尚未选择存储位置"
        $pathItem.Enabled = $false
    }
}
Update-TrayPath

$openItem.Add_Click({ Open-BrowserUrl -Port $boundPort })
$notify.Add_DoubleClick({ Open-BrowserUrl -Port $boundPort })
$pathItem.Add_Click({
    $cfg = Load-Config
    $d = $cfg["storageDir"]
    if (-not [string]::IsNullOrWhiteSpace($d) -and (Test-Path -LiteralPath $d -PathType Container)) {
        Start-Process "explorer.exe" -ArgumentList ('"' + $d + '"')
    }
})

function Stop-ServiceAndExit {
    if ($script:shuttingDown) { return }
    $script:shuttingDown = $true
    try { $timer.Stop() } catch {}
    try { $listener.Stop(); $listener.Close() } catch {}
    try { $notify.Visible = $false; $notify.Dispose() } catch {}
    [System.Windows.Forms.Application]::Exit()
}

$quitItem.Add_Click({ Stop-ServiceAndExit })

# 3. 异步请求调度（运行在 STA 主线程上，原生支持置顶文件夹选择弹窗）
$script:listenTask = $listener.GetContextAsync()

function Handle-Context([System.Net.HttpListenerContext]$Ctx) {
    $req = $Ctx.Request
    $resp = $Ctx.Response
    try {
        if (-not (Test-LocalRequest $req)) {
            Send-Json -Resp $resp -StatusCode 403 -Payload @{ error = "Forbidden host or origin" }
            return
        }

        $method = $req.HttpMethod.ToUpperInvariant()
        $path = $req.Url.AbsolutePath

        if ($method -eq "GET") {
            if ($path -eq "/" -or $path -eq "/index.html") {
                $htmlPath = Resolve-HtmlPath
                if (-not $htmlPath) {
                    Send-Json -Resp $resp -StatusCode 404 -Payload @{ error = "找不到 $HTML_FILENAME" }
                    return
                }
                $bytes = [System.IO.File]::ReadAllBytes($htmlPath)
                Send-ResponseBytes -Resp $resp -StatusCode 200 -ContentType "text/html; charset=utf-8" -Bytes $bytes
                return
            }

            if ($path -eq "/favicon.ico") {
                Send-ResponseBytes -Resp $resp -StatusCode 204 -ContentType "image/x-icon" -Bytes ([byte[]]@())
                return
            }

            if ($path -eq "/api/health") {
                Send-Json -Resp $resp -StatusCode 200 -Payload @{
                    ok = $true
                    app = $APP_ID
                    native = $true
                    platform = "windows"
                    configPath = $ConfigPath
                }
                return
            }

            if ($path -eq "/api/storage") {
                $cfg = Load-Config
                $dir = $cfg["storageDir"]
                if ([string]::IsNullOrWhiteSpace($dir)) {
                    Send-Json -Resp $resp -StatusCode 200 -Payload @{
                        configured = $false
                        missingDir = $false
                        dir = $null
                        dirName = $null
                        exists = $false
                        data = $null
                    }
                    return
                }
                if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
                    Send-Json -Resp $resp -StatusCode 200 -Payload @{
                        configured = $true
                        missingDir = $true
                        dir = $dir
                        dirName = (Get-DirDisplayName $dir)
                        exists = $false
                        data = $null
                    }
                    return
                }
                $r = Read-StorageData -DirPath $dir
                Send-Json -Resp $resp -StatusCode 200 -Payload @{
                    configured = $true
                    missingDir = $false
                    dir = $dir
                    dirName = (Get-DirDisplayName $dir)
                    exists = $r.exists
                    data = $r.data
                }
                return
            }

            if ($path -eq "/api/check-update") {
                try {
                    $curPath = Resolve-HtmlPath
                    $curVer = if ($curPath) { Get-HtmlVersion ([System.IO.File]::ReadAllText($curPath, $UTF8_NO_BOM)) } else { "0.0.0" }
                    $metaBytes = Fetch-UpdateBytes -RelPath "version.json" -TimeoutMs 5000
                    $meta = $UTF8_NO_BOM.GetString($metaBytes) | ConvertFrom-Json
                    $remoteVer = [string]$meta.version
                    if ([string]::IsNullOrWhiteSpace($remoteVer)) { throw "远端版本信息格式无效" }
                    $notes = if ($meta.notes) { [string]$meta.notes } else { "" }
                    $updatedAt = if ($meta.updatedAt) { [string]$meta.updatedAt } else { "" }
                    Send-Json -Resp $resp -StatusCode 200 -Payload @{
                        ok = $true
                        currentVersion = $curVer
                        version = $remoteVer
                        notes = $notes
                        updatedAt = $updatedAt
                        hasUpdate = ((Compare-SemVer $remoteVer $curVer) -gt 0)
                    }
                } catch {
                    Send-Json -Resp $resp -StatusCode 502 -Payload @{ error = $_.Exception.Message }
                }
                return
            }

            Send-Json -Resp $resp -StatusCode 404 -Payload @{ error = "Not found" }
            return
        }

        if ($method -eq "POST") {
            $bodyText = ""
            if ($req.HasEntityBody) {
                $reader = New-Object System.IO.StreamReader($req.InputStream, $UTF8_NO_BOM)
                $bodyText = $reader.ReadToEnd()
                $reader.Close()
            }
            $bodyObj = $null
            if (-not [string]::IsNullOrWhiteSpace($bodyText)) {
                $bodyObj = $bodyText | ConvertFrom-Json
            }

            if ($path -eq "/api/choose-folder") {
                $cfg = Load-Config
                $startDir = $cfg["storageDir"]
                if ([string]::IsNullOrWhiteSpace($startDir)) { $startDir = $BaseDir }
                $selected = Show-FolderPicker -InitialDir $startDir
                if ([string]::IsNullOrWhiteSpace($selected)) {
                    Send-Json -Resp $resp -StatusCode 200 -Payload @{ cancelled = $true }
                    return
                }
                $r = Read-StorageData -DirPath $selected
                Send-Json -Resp $resp -StatusCode 200 -Payload @{
                    cancelled = $false
                    dir = $selected
                    dirName = (Get-DirDisplayName $selected)
                    exists = $r.exists
                    data = $r.data
                }
                return
            }

            if ($path -eq "/api/set-folder") {
                $dir = if ($bodyObj) { [string]$bodyObj.dir } else { "" }
                if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
                    Send-Json -Resp $resp -StatusCode 400 -Payload @{ error = "所选文件夹不存在或无权访问" }
                    return
                }
                $hasWrite = $bodyObj -and ($bodyObj.PSObject.Properties.Match("writeData").Count -gt 0) -and ($null -ne $bodyObj.writeData)
                $filePath = Join-Path $dir $DATA_FILENAME
                if ($hasWrite) {
                    $writeData = [string]$bodyObj.writeData
                    Write-AtomicUtf8 -FilePath $filePath -Text $writeData
                    $verify = Read-StorageData -DirPath $dir
                    if (-not $verify.exists -or $verify.data -ne $writeData) {
                        Send-Json -Resp $resp -StatusCode 500 -Payload @{ error = "写入后核对失败" }
                        return
                    }
                } else {
                    $verify = Read-StorageData -DirPath $dir
                }
                Save-Config -Cfg @{ storageDir = $dir }
                Update-TrayPath
                Send-Json -Resp $resp -StatusCode 200 -Payload @{
                    ok = $true
                    dir = $dir
                    dirName = (Get-DirDisplayName $dir)
                    exists = $verify.exists
                    data = $verify.data
                }
                return
            }

            if ($path -eq "/api/data") {
                if (-not $bodyObj -or $bodyObj.PSObject.Properties.Match("data").Count -eq 0 -or $null -eq $bodyObj.data) {
                    Send-Json -Resp $resp -StatusCode 400 -Payload @{ error = "数据内容无效" }
                    return
                }
                $text = [string]$bodyObj.data
                $hasExp = ($bodyObj.PSObject.Properties.Match("expectedPrevious").Count -gt 0) -and ($null -ne $bodyObj.expectedPrevious)
                $expectedPrevious = if ($hasExp) { [string]$bodyObj.expectedPrevious } else { $null }
                $force = ($bodyObj.PSObject.Properties.Match("force").Count -gt 0) -and ([bool]$bodyObj.force)

                $cfg = Load-Config
                $dir = $cfg["storageDir"]
                if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
                    Send-Json -Resp $resp -StatusCode 428 -Payload @{ error = "尚未设置或无法访问存储位置" }
                    return
                }
                $current = Read-StorageData -DirPath $dir
                if (-not $force -and $current.exists -and $null -ne $expectedPrevious -and $current.data -ne $expectedPrevious) {
                    Send-Json -Resp $resp -StatusCode 409 -Payload @{
                        error = "文件夹数据已变化，请刷新页面或重新核对版本"
                        current = $current.data
                    }
                    return
                }
                if (-not $current.exists -or $current.data -ne $text) {
                    $filePath = Join-Path $dir $DATA_FILENAME
                    Write-AtomicUtf8 -FilePath $filePath -Text $text
                    $verify = Read-StorageData -DirPath $dir
                    if ($verify.data -ne $text) {
                        Send-Json -Resp $resp -StatusCode 500 -Payload @{ error = "写入后核对失败" }
                        return
                    }
                }
                Send-Json -Resp $resp -StatusCode 200 -Payload @{
                    ok = $true
                    dir = $dir
                    dirName = (Get-DirDisplayName $dir)
                }
                return
            }

            if ($path -eq "/api/reveal-folder") {
                $cfg = Load-Config
                $dir = $cfg["storageDir"]
                if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
                    Send-Json -Resp $resp -StatusCode 400 -Payload @{ error = "存储文件夹不存在" }
                    return
                }
                Start-Process "explorer.exe" -ArgumentList ('"' + $dir + '"')
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true }
                return
            }

            if ($path -eq "/api/apply-update") {
                try {
                    $metaBytes = Fetch-UpdateBytes -RelPath "version.json" -TimeoutMs 6000
                    $meta = $UTF8_NO_BOM.GetString($metaBytes) | ConvertFrom-Json
                    $remoteVer = [string]$meta.version
                    $htmlFile = if ($meta.htmlFile) { [string]$meta.htmlFile } else { $HTML_FILENAME }
                    $expectedSha = if ($meta.sha256) { ([string]$meta.sha256).ToLowerInvariant() } else { "" }
                    $htmlBytes = Fetch-UpdateBytes -RelPath $htmlFile -TimeoutMs 15000
                    $htmlText = $UTF8_NO_BOM.GetString($htmlBytes)
                    if (-not ($htmlText.Contains("<!doctype html>") -and $htmlText.Contains("日程管理"))) {
                        throw "下载的更新文件不完整"
                    }
                    if (-not [string]::IsNullOrWhiteSpace($expectedSha)) {
                        $actualSha = Get-Sha256Hex $htmlBytes
                        if ($actualSha -ne $expectedSha) {
                            throw "更新文件校验失败（SHA-256 不匹配），已取消更新"
                        }
                    }
                    Write-AtomicUtf8 -FilePath $CachedHtmlPath -Text $htmlText
                    Send-Json -Resp $resp -StatusCode 200 -Payload @{
                        ok = $true
                        version = $remoteVer
                    }
                } catch {
                    Send-Json -Resp $resp -StatusCode 502 -Payload @{ error = $_.Exception.Message }
                }
                return
            }

            if ($path -eq "/api/shutdown") {
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true }
                Stop-ServiceAndExit
                return
            }
        }

        Send-Json -Resp $resp -StatusCode 404 -Payload @{ error = "Not found" }
    } catch {
        try {
            Send-Json -Resp $resp -StatusCode 500 -Payload @{ error = $_.Exception.Message }
        } catch {}
    }
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 20
$timer.Add_Tick({
    if ($script:shuttingDown) { return }
    if ($null -ne $script:listenTask -and $script:listenTask.IsCompleted) {
        $task = $script:listenTask
        try {
            $ctx = $task.GetAwaiter().GetResult()
            if (-not $script:shuttingDown -and $listener.IsListening) {
                $script:listenTask = $listener.GetContextAsync()
            } else {
                $script:listenTask = $null
            }
            Handle-Context -Ctx $ctx
        } catch {
            if (-not $script:shuttingDown -and $listener.IsListening) {
                try { $script:listenTask = $listener.GetContextAsync() } catch { $script:listenTask = $null }
            }
        }
    }
})
$timer.Start()

Open-BrowserUrl -Port $boundPort
[System.Windows.Forms.Application]::Run()

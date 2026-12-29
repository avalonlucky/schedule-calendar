param(
    [string]$BaseDir = "",
    [int]$PreferredPort = 17823,
    [string]$OpenFile = ""
)

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http

try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072 } catch {}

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

$APP_ID = "project-calendar-local"
$DATA_FILENAME = "日程数据.json"
$DEFAULT_NEW_FILENAME = "日程数据.schedule"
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
    if ($head -match 'name="app-version"\s+content="([^"]+)"') { return $Matches[1] }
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
            $req.Headers["User-Agent"] = "ScheduleManager/2.3"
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
        return @{ currentFile = $null; storageDir = $null; recentFiles = @() }
    }
    try {
        $raw = [System.IO.File]::ReadAllText($ConfigPath, $UTF8_NO_BOM)
        $obj = $raw | ConvertFrom-Json
        $res = @{ currentFile = $null; storageDir = $null; recentFiles = @() }
        if ($obj -and $obj.PSObject.Properties.Match("currentFile").Count -gt 0 -and $obj.currentFile) {
            $res["currentFile"] = [string]$obj.currentFile
        }
        if ($obj -and $obj.PSObject.Properties.Match("storageDir").Count -gt 0 -and $obj.storageDir) {
            $res["storageDir"] = [string]$obj.storageDir
        }
        if ($obj -and $obj.PSObject.Properties.Match("recentFiles").Count -gt 0 -and $obj.recentFiles) {
            $list = @()
            foreach ($r in $obj.recentFiles) {
                if ($r -and $r.path) {
                    $list += @{ path = [string]$r.path; name = [string]$r.name; updatedAt = [double]$r.updatedAt }
                }
            }
            $res["recentFiles"] = $list
        }
        return $res
    } catch {
        return @{ currentFile = $null; storageDir = $null; recentFiles = @() }
    }
}

function Save-Config([hashtable]$Cfg) {
    $json = $Cfg | ConvertTo-Json -Depth 6
    Write-AtomicUtf8 -FilePath $ConfigPath -Text $json
}

function Resolve-CurrentFilePath {
    $cfg = Load-Config
    if (-not [string]::IsNullOrWhiteSpace($cfg["currentFile"])) { return $cfg["currentFile"] }
    if (-not [string]::IsNullOrWhiteSpace($cfg["storageDir"])) {
        return (Join-Path $cfg["storageDir"] $DATA_FILENAME)
    }
    return $null
}

function Persist-ActiveFile([string]$FilePath) {
    $norm = [System.IO.Path]::GetFullPath($FilePath)
    $dir = Split-Path -Parent $norm
    $name = Split-Path -Leaf $norm
    $cfg = Load-Config
    $cfg["currentFile"] = $norm
    $cfg["storageDir"] = $dir
    $recent = @()
    $recent += @{ path = $norm; name = $name; updatedAt = [double]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) }
    foreach ($r in $cfg["recentFiles"]) {
        if ($r.path -and ($r.path -ne $norm)) { $recent += $r }
        if ($recent.Count -ge 8) { break }
    }
    $cfg["recentFiles"] = $recent
    Save-Config -Cfg $cfg
    Update-TrayPath
}

function Get-RecentFilesList {
    $cfg = Load-Config
    $out = @()
    foreach ($r in $cfg["recentFiles"]) {
        if ($r.path -and (Test-Path -LiteralPath $r.path -PathType Leaf)) {
            $out += @{
                path = $r.path
                name = (Split-Path -Leaf $r.path)
                dir = (Split-Path -Parent $r.path)
                updatedAt = $r.updatedAt
            }
        }
    }
    return $out
}

function Get-DirDisplayName([string]$DirPath) {
    if ([string]::IsNullOrWhiteSpace($DirPath)) { return "" }
    $trimmed = $DirPath.TrimEnd('\', '/')
    $leaf = Split-Path -Leaf $trimmed
    if ([string]::IsNullOrWhiteSpace($leaf)) { return $DirPath }
    return $leaf
}

function Ensure-FileExt([string]$FilePath) {
    $ext = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()
    if ($ext -eq ".schedule" -or $ext -eq ".json") { return $FilePath }
    return ($FilePath + ".schedule")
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
                if ($obj -and $obj.ok -eq $true -and $obj.app -eq $APP_ID) { return $p }
            } finally { $resp.Close() }
        } catch {}
    }
    return 0
}

function Forward-FileToRunning([int]$Port, [string]$FilePath) {
    try {
        $req = [System.Net.WebRequest]::Create("http://127.0.0.1:$Port/api/switch-file")
        $req.Timeout = 1500
        $req.Method = "POST"
        $req.ContentType = "application/json; charset=utf-8"
        $payload = (@{ path = $FilePath } | ConvertTo-Json -Compress)
        $bytes = $UTF8_NO_BOM.GetBytes($payload)
        $req.ContentLength = $bytes.Length
        $s = $req.GetRequestStream()
        $s.Write($bytes, 0, $bytes.Length)
        $s.Close()
        $resp = $req.GetResponse()
        $resp.Close()
    } catch {}
}

function Open-BrowserUrl([int]$Port) {
    try { Start-Process "http://127.0.0.1:$Port/" } catch {}
}

function New-TopMostOwner {
    $owner = New-Object System.Windows.Forms.Form
    $owner.TopMost = $true
    $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $owner.ShowInTaskbar = $false
    $owner.Opacity = 0
    $owner.Size = New-Object System.Drawing.Size(1, 1)
    $owner.Show()
    $owner.Activate()
    return $owner
}

function Get-DefaultBrowseDir {
    $cur = Resolve-CurrentFilePath
    if (-not [string]::IsNullOrWhiteSpace($cur)) {
        $d = Split-Path -Parent $cur
        if (Test-Path -LiteralPath $d -PathType Container) { return $d }
    }
    if (-not [string]::IsNullOrWhiteSpace($BaseDir) -and (Test-Path -LiteralPath $BaseDir -PathType Container)) { return $BaseDir }
    return [Environment]::GetFolderPath("Desktop")
}

function Show-SaveFileDialog([string]$Title, [string]$SuggestedName) {
    $owner = New-TopMostOwner
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Title = $Title
    $dlg.Filter = "日程数据文件 (*.schedule;*.json)|*.schedule;*.json|所有文件 (*.*)|*.*"
    $dlg.FileName = $SuggestedName
    $dlg.InitialDirectory = Get-DefaultBrowseDir
    $dlg.OverwritePrompt = $true
    try {
        $res = $dlg.ShowDialog($owner)
        if ($res -eq [System.Windows.Forms.DialogResult]::OK -and -not [string]::IsNullOrWhiteSpace($dlg.FileName)) {
            return (Ensure-FileExt $dlg.FileName)
        }
        return $null
    } finally {
        $dlg.Dispose(); $owner.Close(); $owner.Dispose()
    }
}

function Show-OpenFileDialog {
    $owner = New-TopMostOwner
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = "打开日程数据文件"
    $dlg.Filter = "日程数据文件 (*.schedule;*.json)|*.schedule;*.json|所有文件 (*.*)|*.*"
    $dlg.InitialDirectory = Get-DefaultBrowseDir
    $dlg.Multiselect = $false
    try {
        $res = $dlg.ShowDialog($owner)
        if ($res -eq [System.Windows.Forms.DialogResult]::OK -and -not [string]::IsNullOrWhiteSpace($dlg.FileName)) {
            return $dlg.FileName
        }
        return $null
    } finally {
        $dlg.Dispose(); $owner.Close(); $owner.Dispose()
    }
}

function Show-FolderPicker([string]$InitialDir) {
    $owner = New-TopMostOwner
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = "请选择日程数据的存储位置"
    $dlg.ShowNewFolderButton = $true
    $dlg.SelectedPath = if (-not [string]::IsNullOrWhiteSpace($InitialDir) -and (Test-Path -LiteralPath $InitialDir -PathType Container)) { $InitialDir } else { Get-DefaultBrowseDir }
    try {
        $res = $dlg.ShowDialog($owner)
        if ($res -eq [System.Windows.Forms.DialogResult]::OK -and -not [string]::IsNullOrWhiteSpace($dlg.SelectedPath)) { return $dlg.SelectedPath }
        return $null
    } finally {
        $dlg.Dispose(); $owner.Close(); $owner.Dispose()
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
    } finally { $g.Dispose() }
}

function Send-ResponseBytes([System.Net.HttpListenerResponse]$Resp, [int]$StatusCode, [string]$ContentType, [byte[]]$Bytes) {
    $Resp.StatusCode = $StatusCode
    $Resp.ContentType = $ContentType
    $Resp.Headers["Cache-Control"] = "no-store"
    $Resp.ContentLength64 = $Bytes.Length
    if ($Bytes.Length -gt 0) { $Resp.OutputStream.Write($Bytes, 0, $Bytes.Length) }
    $Resp.OutputStream.Close()
}

function Send-Json([System.Net.HttpListenerResponse]$Resp, [int]$StatusCode, [hashtable]$Payload) {
    $json = $Payload | ConvertTo-Json -Depth 8 -Compress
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
        } catch { return $false }
    }
    return $true
}

$listener = $null
$boundPort = 0

function Try-StartListener([int]$Port) {
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://127.0.0.1:$Port/")
    try { $l.Start(); return $l } catch { try { $l.Close() } catch {}; return $null }
}

$listener = Try-StartListener -Port $PreferredPort
if ($null -ne $listener) {
    $boundPort = $PreferredPort
} else {
    $existingPort = Find-RunningPort -StartPort $PreferredPort
    if ($existingPort -gt 0) {
        if (-not [string]::IsNullOrWhiteSpace($OpenFile) -and (Test-Path -LiteralPath $OpenFile -PathType Leaf)) {
            Forward-FileToRunning -Port $existingPort -FilePath $OpenFile
        }
        Open-BrowserUrl -Port $existingPort
        exit 0
    }
    for ($offset = 1; $offset -le 10; $offset++) {
        $candidate = $PreferredPort + $offset
        $listener = Try-StartListener -Port $candidate
        if ($null -ne $listener) { $boundPort = $candidate; break }
    }
}

if ($null -eq $listener -or $boundPort -eq 0) {
    [void][System.Windows.Forms.MessageBox]::Show("无法启动日程管理本地服务（端口 17823~17833 均被占用）。", "日程管理", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    exit 1
}

$script:shuttingDown = $false
$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Icon = New-CalendarTrayIcon
$notify.Text = "日程管理本地服务（运行中）"
$notify.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$openItem = $menu.Items.Add("打开日程管理")
$pathItem = $menu.Items.Add("尚未选择数据文件")
[void]$menu.Items.Add("-")
$quitItem = $menu.Items.Add("退出日程管理服务")
$notify.ContextMenuStrip = $menu

function Update-TrayPath {
    $f = Resolve-CurrentFilePath
    if (-not [string]::IsNullOrWhiteSpace($f)) {
        $pathItem.Text = "定位数据文件：" + (Split-Path -Leaf $f)
        $pathItem.Enabled = $true
    } else {
        $pathItem.Text = "尚未选择数据文件"
        $pathItem.Enabled = $false
    }
}

if (-not [string]::IsNullOrWhiteSpace($OpenFile) -and (Test-Path -LiteralPath $OpenFile -PathType Leaf)) {
    try { Persist-ActiveFile -FilePath $OpenFile } catch {}
}
Update-TrayPath

$openItem.Add_Click({ Open-BrowserUrl -Port $boundPort })
$notify.Add_DoubleClick({ Open-BrowserUrl -Port $boundPort })
$pathItem.Add_Click({
    $f = Resolve-CurrentFilePath
    if (-not [string]::IsNullOrWhiteSpace($f)) {
        if (Test-Path -LiteralPath $f -PathType Leaf) {
            Start-Process "explorer.exe" -ArgumentList ('/select,"' + $f + '"')
        } else {
            $d = Split-Path -Parent $f
            if (Test-Path -LiteralPath $d -PathType Container) { Start-Process "explorer.exe" -ArgumentList ('"' + $d + '"') }
        }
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
                if (-not $htmlPath) { Send-Json -Resp $resp -StatusCode 404 -Payload @{ error = "找不到 $HTML_FILENAME" }; return }
                $bytes = [System.IO.File]::ReadAllBytes($htmlPath)
                Send-ResponseBytes -Resp $resp -StatusCode 200 -ContentType "text/html; charset=utf-8" -Bytes $bytes
                return
            }
            if ($path -eq "/favicon.ico") { Send-ResponseBytes -Resp $resp -StatusCode 204 -ContentType "image/x-icon" -Bytes ([byte[]]@()); return }
            if ($path -eq "/api/health") {
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true; app = $APP_ID; native = $true; platform = "windows"; configPath = $ConfigPath }
                return
            }
            if ($path -eq "/api/storage") {
                $f = Resolve-CurrentFilePath
                $recent = Get-RecentFilesList
                if ([string]::IsNullOrWhiteSpace($f)) {
                    Send-Json -Resp $resp -StatusCode 200 -Payload @{ configured = $false; missingDir = $false; filePath = $null; fileName = $null; dir = $null; dirName = $null; exists = $false; data = $null; recentFiles = $recent }
                    return
                }
                $d = Split-Path -Parent $f
                $fn = Split-Path -Leaf $f
                if (-not (Test-Path -LiteralPath $d -PathType Container)) {
                    Send-Json -Resp $resp -StatusCode 200 -Payload @{ configured = $true; missingDir = $true; filePath = $f; fileName = $fn; dir = $d; dirName = (Get-DirDisplayName $d); exists = $false; data = $null; recentFiles = $recent }
                    return
                }
                $exists = Test-Path -LiteralPath $f -PathType Leaf
                $data = if ($exists) { [System.IO.File]::ReadAllText($f, $UTF8_NO_BOM) } else { $null }
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ configured = $true; missingDir = $false; filePath = $f; fileName = $fn; dir = $d; dirName = (Get-DirDisplayName $d); exists = $exists; data = $data; recentFiles = $recent }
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
                    Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true; currentVersion = $curVer; version = $remoteVer; notes = $notes; updatedAt = $updatedAt; hasUpdate = ((Compare-SemVer $remoteVer $curVer) -gt 0) }
                } catch { Send-Json -Resp $resp -StatusCode 502 -Payload @{ error = $_.Exception.Message } }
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
            $bodyObj = if (-not [string]::IsNullOrWhiteSpace($bodyText)) { $bodyText | ConvertFrom-Json } else { $null }

            if ($path -eq "/api/new-file") {
                $initial = if ($bodyObj -and $bodyObj.data) { [string]$bodyObj.data } else { '{"p":[],"t":[],"q":[]}' }
                $suggested = if ($bodyObj -and $bodyObj.suggestedName) { [string]$bodyObj.suggestedName } else { $DEFAULT_NEW_FILENAME }
                $chosen = Show-SaveFileDialog -Title "新建日程数据文件" -SuggestedName $suggested
                if ([string]::IsNullOrWhiteSpace($chosen)) { Send-Json -Resp $resp -StatusCode 200 -Payload @{ cancelled = $true }; return }
                Write-AtomicUtf8 -FilePath $chosen -Text $initial
                Persist-ActiveFile -FilePath $chosen
                $d = Split-Path -Parent $chosen
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true; cancelled = $false; filePath = $chosen; fileName = (Split-Path -Leaf $chosen); dir = $d; dirName = (Get-DirDisplayName $d); exists = $true; data = $initial; recentFiles = (Get-RecentFilesList) }
                return
            }

            if ($path -eq "/api/save-as") {
                if (-not $bodyObj -or $null -eq $bodyObj.data) { Send-Json -Resp $resp -StatusCode 400 -Payload @{ error = "缺少数据内容" }; return }
                $cur = Resolve-CurrentFilePath
                $curName = if ($cur) { Split-Path -Leaf $cur } else { $DEFAULT_NEW_FILENAME }
                if ($curName.EndsWith(".json")) { $curName = $curName.Substring(0, $curName.Length - 5) + ".schedule" }
                $chosen = Show-SaveFileDialog -Title "另存为日程数据文件" -SuggestedName $curName
                if ([string]::IsNullOrWhiteSpace($chosen)) { Send-Json -Resp $resp -StatusCode 200 -Payload @{ cancelled = $true }; return }
                $text = [string]$bodyObj.data
                Write-AtomicUtf8 -FilePath $chosen -Text $text
                Persist-ActiveFile -FilePath $chosen
                $d = Split-Path -Parent $chosen
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true; cancelled = $false; filePath = $chosen; fileName = (Split-Path -Leaf $chosen); dir = $d; dirName = (Get-DirDisplayName $d); exists = $true; data = $text; recentFiles = (Get-RecentFilesList) }
                return
            }

            if ($path -eq "/api/open-file") {
                $chosen = Show-OpenFileDialog
                if ([string]::IsNullOrWhiteSpace($chosen)) { Send-Json -Resp $resp -StatusCode 200 -Payload @{ cancelled = $true }; return }
                $data = [System.IO.File]::ReadAllText($chosen, $UTF8_NO_BOM)
                Persist-ActiveFile -FilePath $chosen
                $d = Split-Path -Parent $chosen
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true; cancelled = $false; filePath = $chosen; fileName = (Split-Path -Leaf $chosen); dir = $d; dirName = (Get-DirDisplayName $d); exists = $true; data = $data; recentFiles = (Get-RecentFilesList) }
                return
            }

            if ($path -eq "/api/switch-file") {
                $target = if ($bodyObj -and $bodyObj.path) { [string]$bodyObj.path } else { "" }
                if ([string]::IsNullOrWhiteSpace($target) -or -not (Test-Path -LiteralPath $target -PathType Leaf)) {
                    Send-Json -Resp $resp -StatusCode 404 -Payload @{ error = "找不到该数据文件，可能已被移动或删除" }
                    return
                }
                $data = [System.IO.File]::ReadAllText($target, $UTF8_NO_BOM)
                Persist-ActiveFile -FilePath $target
                $d = Split-Path -Parent $target
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true; filePath = $target; fileName = (Split-Path -Leaf $target); dir = $d; dirName = (Get-DirDisplayName $d); exists = $true; data = $data; recentFiles = (Get-RecentFilesList) }
                return
            }

            if ($path -eq "/api/choose-folder") {
                $selected = Show-FolderPicker -InitialDir (Get-DefaultBrowseDir)
                if ([string]::IsNullOrWhiteSpace($selected)) { Send-Json -Resp $resp -StatusCode 200 -Payload @{ cancelled = $true }; return }
                $fp = Join-Path $selected $DATA_FILENAME
                $exists = Test-Path -LiteralPath $fp -PathType Leaf
                $data = if ($exists) { [System.IO.File]::ReadAllText($fp, $UTF8_NO_BOM) } else { $null }
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ cancelled = $false; filePath = $fp; fileName = $DATA_FILENAME; dir = $selected; dirName = (Get-DirDisplayName $selected); exists = $exists; data = $data }
                return
            }

            if ($path -eq "/api/set-folder") {
                $dir = if ($bodyObj) { [string]$bodyObj.dir } else { "" }
                if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
                    Send-Json -Resp $resp -StatusCode 400 -Payload @{ error = "所选文件夹不存在或无权访问" }; return
                }
                $fp = Join-Path $dir $DATA_FILENAME
                $hasWrite = $bodyObj -and ($bodyObj.PSObject.Properties.Match("writeData").Count -gt 0) -and ($null -ne $bodyObj.writeData)
                if ($hasWrite) {
                    $writeData = [string]$bodyObj.writeData
                    Write-AtomicUtf8 -FilePath $fp -Text $writeData
                    $exists = $true; $verify = $writeData
                } else {
                    $exists = Test-Path -LiteralPath $fp -PathType Leaf
                    $verify = if ($exists) { [System.IO.File]::ReadAllText($fp, $UTF8_NO_BOM) } else { $null }
                }
                Persist-ActiveFile -FilePath $fp
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true; filePath = $fp; fileName = $DATA_FILENAME; dir = $dir; dirName = (Get-DirDisplayName $dir); exists = $exists; data = $verify; recentFiles = (Get-RecentFilesList) }
                return
            }

            if ($path -eq "/api/data") {
                if (-not $bodyObj -or $bodyObj.PSObject.Properties.Match("data").Count -eq 0 -or $null -eq $bodyObj.data) {
                    Send-Json -Resp $resp -StatusCode 400 -Payload @{ error = "数据内容无效" }; return
                }
                $text = [string]$bodyObj.data
                $hasExp = ($bodyObj.PSObject.Properties.Match("expectedPrevious").Count -gt 0) -and ($null -ne $bodyObj.expectedPrevious)
                $expectedPrevious = if ($hasExp) { [string]$bodyObj.expectedPrevious } else { $null }
                $force = ($bodyObj.PSObject.Properties.Match("force").Count -gt 0) -and ([bool]$bodyObj.force)
                $fp = Resolve-CurrentFilePath
                if ([string]::IsNullOrWhiteSpace($fp)) { Send-Json -Resp $resp -StatusCode 428 -Payload @{ error = "尚未设置数据文件" }; return }
                $d = Split-Path -Parent $fp
                if (-not (Test-Path -LiteralPath $d -PathType Container)) { Send-Json -Resp $resp -StatusCode 428 -Payload @{ error = "数据文件所在文件夹不可访问" }; return }
                $exists = Test-Path -LiteralPath $fp -PathType Leaf
                $current = if ($exists) { [System.IO.File]::ReadAllText($fp, $UTF8_NO_BOM) } else { $null }
                if (-not $force -and $exists -and $null -ne $expectedPrevious -and $current -ne $expectedPrevious) {
                    Send-Json -Resp $resp -StatusCode 409 -Payload @{ error = "数据文件已变化，请刷新页面或重新核对版本"; current = $current }; return
                }
                if (-not $exists -or $current -ne $text) {
                    Write-AtomicUtf8 -FilePath $fp -Text $text
                    $verify = [System.IO.File]::ReadAllText($fp, $UTF8_NO_BOM)
                    if ($verify -ne $text) { Send-Json -Resp $resp -StatusCode 500 -Payload @{ error = "写入后核对失败" }; return }
                }
                try { Persist-ActiveFile -FilePath $fp } catch {}
                Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true; filePath = $fp; fileName = (Split-Path -Leaf $fp); dir = $d; dirName = (Get-DirDisplayName $d) }
                return
            }

            if ($path -eq "/api/reveal-folder") {
                $fp = Resolve-CurrentFilePath
                if ([string]::IsNullOrWhiteSpace($fp)) { Send-Json -Resp $resp -StatusCode 400 -Payload @{ error = "尚未设置数据文件" }; return }
                if (Test-Path -LiteralPath $fp -PathType Leaf) {
                    Start-Process "explorer.exe" -ArgumentList ('/select,"' + $fp + '"')
                } else {
                    $d = Split-Path -Parent $fp
                    if (Test-Path -LiteralPath $d -PathType Container) { Start-Process "explorer.exe" -ArgumentList ('"' + $d + '"') }
                }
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
                    if (-not ($htmlText.Contains("<!doctype html>") -and $htmlText.Contains("日程管理"))) { throw "下载的更新文件不完整" }
                    if (-not [string]::IsNullOrWhiteSpace($expectedSha)) {
                        $actualSha = Get-Sha256Hex $htmlBytes
                        if ($actualSha -ne $expectedSha) { throw "更新文件校验失败（SHA-256 不匹配），已取消更新" }
                    }
                    Write-AtomicUtf8 -FilePath $CachedHtmlPath -Text $htmlText
                    Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true; version = $remoteVer }
                } catch { Send-Json -Resp $resp -StatusCode 502 -Payload @{ error = $_.Exception.Message } }
                return
            }

            if ($path -eq "/api/shutdown") { Send-Json -Resp $resp -StatusCode 200 -Payload @{ ok = $true }; Stop-ServiceAndExit; return }
        }

        Send-Json -Resp $resp -StatusCode 404 -Payload @{ error = "Not found" }
    } catch {
        try { Send-Json -Resp $resp -StatusCode 500 -Payload @{ error = $_.Exception.Message } } catch {}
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
            if (-not $script:shuttingDown -and $listener.IsListening) { $script:listenTask = $listener.GetContextAsync() } else { $script:listenTask = $null }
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

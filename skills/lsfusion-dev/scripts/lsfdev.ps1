<#
  lsfdev.ps1 - environment & runtime CLI for lsFusion development.
  Part of the "lsfusion-dev" skill. See ../SKILL.md for the workflow.

  Usage:
    powershell -ExecutionPolicy Bypass -File lsfdev.ps1 <command> [options]

  Commands: check setup start-server start-web start restart stop status
            log verify open api precheck dryrun keep-running help
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = "help",
    [string]$ProjectDir = "",
    [string]$AppId = "",
    [string]$Version = "7",
    [string]$TomcatVersion = "",
    [string]$DbServer = "localhost",
    [string]$DbName = "lsfusion",
    [string]$DbUser = "postgres",
    [string]$DbPassword = "",
    [Alias("User")][string]$AdminUser = "admin",
    [Alias("Password")][string]$AdminPassword = "",
    [string]$TopModule = "",
    [string]$Url = "",
    [string]$OpenScript = "",
    [string]$OpenScriptFile = "",
    [string]$OpenExpect = "",
    [string]$Click = "",
    [string]$DoubleClick = "",
    [string]$DoubleClickExpect = "",
    [string[]]$Do = @(),
    [string]$DoFile = "",
    [string]$OutPrefix = "",
    [switch]$AllowWarnings,
    [switch]$Session,
    [switch]$EndSession,
    [switch]$Reload,
    [int]$CdpPort = 0,
    [int]$ViewportWidth = 1920,
    [int]$ViewportHeight = 1080,
    [string]$Locale = "",
    [string]$JvmArgs = "",
    [string]$TomcatOpts = "",
    [string]$Script = "",
    [string]$ScriptFile = "",
    [string[]]$Files = @(),
    [int]$RmiPort = 7652,
    [int]$HttpPort = 7651,
    [int]$WebSocketPort = 8887,
    [int]$WebPort = 8080,
    [int]$ShutdownPort = 8005,
    [int]$Lines = 80,
    [int]$Timeout = 180,
    [string]$GitUrl = "",
    [string]$Target = "",
    [string]$Branch = "",
    [switch]$Force,
    [switch]$NoWeb,
    [switch]$Web,
    [switch]$FullStart,
    [switch]$RefreshWar,
    # Run the server WITHOUT devmode: real login form in the web UI,
    # credentialed Action API - the switch for acceptance-testing auth and
    # role-based UI. On 'setup' it is persisted (undo: -NoDevMode:$false);
    # on start/start-server/restart it applies to that run only.
    [switch]$NoDevMode,
    # start / start-server / restart: start even though the database was last
    # started by another project (or another lsFusion server is connected to
    # it) - the database becomes this project's. See Test-DatabaseNeighbours.
    [switch]$TakeOverDb,
    # 'keep-running -Off': re-enable the session-end auto-stop for the project.
    [switch]$Off
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls

# Emit UTF-8 on stdout so non-ASCII output (Action API responses, log tails with
# Cyrillic, etc.) survives. Without this, Write-Host re-encodes strings to the
# console's OEM code page and turns every non-ASCII character into '?' — even
# when the underlying data and the .NET string are perfectly correct.
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# Parameters the caller actually passed (captured at script scope for nested use).
$ScriptBound = $PSBoundParameters

if (-not $ProjectDir) { $ProjectDir = (Get-Location).Path }
$ProjectDir = (Resolve-Path $ProjectDir).Path
$StateDir   = Join-Path $ProjectDir ".lsfusion-dev"
$ConfigPath = Join-Path $StateDir "config.json"
$ServerOut  = Join-Path $StateDir "server.out.log"
$ServerErr  = Join-Path $StateDir "server.err.log"
$ServerPid  = Join-Path $StateDir "server.pid"
$TomcatOut  = Join-Path $StateDir "tomcat.out.log"
$TomcatPid  = Join-Path $StateDir "tomcat.pid"
$PwSessionPid = Join-Path $StateDir "pw-session.pid"   # persistent verify-session browser
$DownloadBase = "https://download.lsfusion.org/java"

# ---------------------------------------------------------------- helpers ---

function Head($text) {
    Write-Host ""
    Write-Host "=== $text ===" -ForegroundColor Cyan
}
function Ok($text)   { Write-Host "  [OK]   $text" -ForegroundColor Green }
function Warn($text) { Write-Host "  [WARN] $text" -ForegroundColor Yellow }
function Bad($text)  { Write-Host "  [FAIL] $text" -ForegroundColor Red }
function Skip($text) { Write-Host "  [SKIP] $text" -ForegroundColor Cyan }
function NeedsDryrun($text) { Write-Host "  [NEEDS DRYRUN] $text" -ForegroundColor Magenta }
function Info($text) { Write-Host "  $text" }

# $null when the file is missing OR cannot be read (locked without share,
# access denied) - for callers that must tell "empty" from "unreadable".
function Read-FileTextOrNull([string]$path) {
    if (-not (Test-Path $path)) { return $null }
    try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $sr = New-Object IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        $t = $sr.ReadToEnd()
        $sr.Dispose(); $fs.Dispose()
        return $t
    } catch { return $null }
}

# "" for a missing or unreadable file - the forgiving reader for log tails.
function Read-FileText([string]$path) {
    $t = Read-FileTextOrNull $path
    if ($null -eq $t) { return "" }
    return $t
}

function Tail-Text([string]$text, [int]$n) {
    if (-not $text) { return @() }
    $arr = $text -split "`r?`n"
    if ($arr.Count -le $n) { return $arr }
    return $arr[($arr.Count - $n)..($arr.Count - 1)]
}

# Problem-lines-only tail over several log texts: ERROR/WARNING/exception
# lines, deduplicated across the sources (tomcat.out and catalina.log overlap
# almost entirely), capped, with monster lines truncated (a single
# java.library.path INFO line is ~1.5 KB). Used where a log excerpt is a
# COURTESY (Tomcat alive, just not confirmed ready) - full dumps stay for
# real failures.
function Get-ProblemTail([string[]]$texts, [int]$cap = 15) {
    $seen = @{}
    $out = @()
    foreach ($t in $texts) {
        if (-not $t) { continue }
        foreach ($l in ($t -split "`r?`n")) {
            if ($l -notmatch 'ERROR|SEVERE|FATAL|WARN|Exception|^\s+at\s') { continue }
            # An INFO-level line whose free text merely contains 'warning'
            # (TLD scanner and friends) is not a problem line.
            if ($l -match '\bINFO\b' -and $l -notmatch 'Exception') { continue }
            $k = $l.Trim()
            if (-not $k -or $seen.ContainsKey($k)) { continue }
            $seen[$k] = $true
            if ($k.Length -gt 240) { $k = $k.Substring(0, 240) + " ... [+$($k.Length - 240) chars]" }
            $out += $k
        }
    }
    if ($out.Count -gt $cap) { $out = $out[($out.Count - $cap)..($out.Count - 1)] }
    # Plain return, NO unary comma: the callers wrap the call in @(...), and a
    # comma-wrapped array survives that as ONE element - measured: an empty
    # result then counts as 1 "problem" and multi-line results print joined.
    return $out
}

# Read an integer key (e.g. rmi.port) from the project's settings.properties.
# Checks conf/settings.properties first (the file the server actually reads at
# runtime, and where Maven-mode overrides land) then the project-root file.
# Returns $null if the file or key is absent.
function Read-SettingsPort($key) {
    foreach ($sf in @((Join-Path $ProjectDir "conf\settings.properties"), (Join-Path $ProjectDir "settings.properties"))) {
        if (Test-Path $sf) {
            foreach ($line in (Get-Content $sf -Encoding UTF8)) {
                if ($line -match "^\s*$([regex]::Escape($key))\s*=\s*(\d+)\s*$") { return [int]$Matches[1] }
            }
        }
    }
    return $null
}

# Read a string-valued key from a .properties file ($null if file/key absent).
function Get-SettingsValue([string]$file, [string]$key) {
    if (-not (Test-Path $file)) { return $null }
    foreach ($line in (Get-Content $file -Encoding UTF8)) {
        if ($line -match "^\s*$([regex]::Escape($key))\s*=\s*(.*?)\s*$") { return $Matches[1] }
    }
    return $null
}

# Read a string-valued key from the project's settings.properties, checking
# conf/settings.properties first (the file the server actually reads at runtime —
# Spring `file:conf/settings.properties` in lsfusion.xml) then the project-root
# mirror. Returns $null if absent or blank. String sibling of Read-SettingsPort:
# it is what makes settings.properties the source of truth and config.json a mere
# cache for db.* (a hand-edit there wins, and survives a wiped .lsfusion-dev/).
function Read-SettingsString($key) {
    foreach ($sf in @((Join-Path $ProjectDir "conf\settings.properties"), (Join-Path $ProjectDir "settings.properties"))) {
        $v = Get-SettingsValue $sf $key
        if ($null -ne $v -and "$v".Trim() -ne "") { return $v }
    }
    return $null
}

# Write a .properties file as UTF-8 WITHOUT a BOM. PowerShell 5.1's
# Set-Content -Encoding UTF8 always emits a BOM, and Java's Properties loader
# does NOT strip it - the first key in the file silently becomes
# "﻿db.name", the server never sees db.name, and it falls back to the
# shared default database ("lsfusion"). Insidious because lsfdev's own
# readers (Get-Content) DO strip the BOM, so setup/status keep reporting the
# right name while the JVM disagrees. Re-writing through this helper also
# heals files damaged by BOM-adding editors.
function Write-PropertiesFile([string]$file, [string[]]$lines) {
    [IO.File]::WriteAllText($file, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
}

# Update an existing key in a .properties file, or append it if absent.
# Preserves every other line (and creates the file if missing).
function Set-SettingsProperty([string]$file, [string]$key, [string]$value) {
    $lines = @()
    if (Test-Path $file) { $lines = @(Get-Content $file -Encoding UTF8) }
    $pattern = "^\s*$([regex]::Escape($key))\s*="
    $replaced = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match $pattern) { $lines[$i] = "$key = $value"; $replaced = $true; break }
    }
    if (-not $replaced) { $lines += "$key = $value" }
    Write-PropertiesFile $file $lines
}

# Apply an install override into a settings file. An explicitly-passed flag
# always wins (warning if it clobbers a committed value); a non-explicit value
# is only filled in when the key is missing, so a repo's committed settings are
# never silently changed. Returns $true if the file was written.
function Apply-SettingsOverride([string]$file, [string]$key, [string]$value, [bool]$explicit) {
    $current = Get-SettingsValue $file $key
    if ($explicit) {
        if (($null -ne $current) -and ($current -ne "$value")) {
            Warn "conf/settings.properties: overriding committed $key ('$current' -> '$value')."
        }
        Set-SettingsProperty $file $key $value
        return $true
    }
    if ($null -eq $current) { Set-SettingsProperty $file $key $value; return $true }
    return $false
}

function Load-Config {
    if (Test-Path $ConfigPath) {
        $c = (Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json)
        # settings.properties is the source of truth for the lsFusion-side ports
        # (rmi.port / http.port / webSocket.port), exactly like db.*. Reading them
        # back here means they survive a wiped .lsfusion-dev/ or a hand-edit of
        # settings.properties — config.json is only a cache/fallback. (webPort /
        # shutdownPort stay in config.json: those are Tomcat's, not lsFusion settings.)
        $sRmi  = Read-SettingsPort "rmi.port"
        $sHttp = Read-SettingsPort "http.port"
        $sWs   = Read-SettingsPort "webSocket.port"
        if ($sRmi)  { $c.rmiPort  = $sRmi }  elseif (-not $c.rmiPort)  { $c.rmiPort  = 7652 }
        if ($sHttp) { $c.httpPort = $sHttp } elseif (-not $c.httpPort) { $c.httpPort = 7651 }
        if ($sWs)   { $c | Add-Member -NotePropertyName webSocketPort -NotePropertyValue $sWs -Force }
        elseif (-not $c.webSocketPort) { $c | Add-Member -NotePropertyName webSocketPort -NotePropertyValue 8887 -Force }
        # db.* get the SAME treatment: settings.properties (conf/ first, then the
        # root mirror) is the source of truth; config.json is only the cache. This
        # is why a hand-edit of db.name in conf/settings.properties is honored by
        # start/restart/stop/api/status and is never reverted from config.json
        # (the bug this read-back closes), and why it survives a wiped .lsfusion-dev/.
        foreach ($pair in @(@('db.name','dbName'), @('db.server','dbServer'), @('db.user','dbUser'), @('db.password','dbPassword'))) {
            $sv = Read-SettingsString $pair[0]
            if ($null -ne $sv) { $c | Add-Member -NotePropertyName $pair[1] -NotePropertyValue $sv -Force }
        }
        return $c
    }
    return $null
}

function Get-ConfigOrFail {
    $c = Load-Config
    if (-not $c) {
        # Name the directory that was actually inspected: in practice this
        # error is almost never a missing setup - it is a missing -ProjectDir
        # (the shell's cwd resets between tool calls, so a bare call from the
        # wrong directory looks at the wrong .lsfusion-dev). Blaming setup
        # here sent agents down false trails (once even blamed on a live
        # verify -Session, which cannot cause this).
        $cwdNote = if ($ScriptBound.ContainsKey('ProjectDir')) { "" }
                   else { " (-ProjectDir not passed, so the current directory was used - it resets between tool calls; always pass -ProjectDir explicitly)" }
        throw ("Project is not set up: no .lsfusion-dev\config.json under '$ProjectDir'$cwdNote. " +
               "If this project IS set up, the path is simply wrong - re-run with -ProjectDir <project root>. " +
               "Only a genuinely new project needs:  lsfdev.ps1 setup -DbPassword <password>")
    }
    return $c
}

function Save-Config($cfg) {
    $cfg | ConvertTo-Json -Depth 6 | Set-Content -Path $ConfigPath -Encoding UTF8
}

function Find-Java {
    $exe = $null
    $cmd = Get-Command java -ErrorAction SilentlyContinue
    if ($cmd) { $exe = $cmd.Source }
    elseif ($env:JAVA_HOME -and (Test-Path (Join-Path $env:JAVA_HOME "bin\java.exe"))) {
        $exe = Join-Path $env:JAVA_HOME "bin\java.exe"
    }
    if (-not $exe) { return $null }
    # java prints -version to stderr; let cmd.exe merge the streams so the
    # lines are plain stdout text and not terminating PowerShell errors.
    $raw = cmd /c "`"$exe`" -version 2>&1"
    $out = ($raw -join "`n")
    $major = 0; $ver = "unknown"
    if ($out -match 'version "([^"]+)"') {
        $ver = $matches[1]
        if ($ver -match '^1\.(\d+)') { $major = [int]$matches[1] }
        elseif ($ver -match '^(\d+)') { $major = [int]$matches[1] }
    }
    return [pscustomobject]@{ Path = $exe; Version = $ver; Major = $major }
}

function Find-Git {
    $c = Get-Command git -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

function Find-Maven {
    foreach ($n in @("mvn.cmd", "mvn")) {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c) { return $c.Source }
    }
    foreach ($envName in @("MAVEN_HOME", "M2_HOME")) {
        $v = [Environment]::GetEnvironmentVariable($envName)
        if ($v -and (Test-Path (Join-Path $v "bin\mvn.cmd"))) {
            return (Join-Path $v "bin\mvn.cmd")
        }
    }
    return $null
}

function Test-MavenProject([string]$projectDir) {
    return (Test-Path (Join-Path $projectDir "pom.xml"))
}

# In a Maven project the lsFusion platform version is dictated by pom.xml (the
# server jar is resolved by Maven). The web-client war is NOT resolved by Maven
# — the skill downloads it — so it must follow the same version, or we'd ship a
# client that mismatches the server. Returns the platform version from pom.xml:
# the parent (lsfusion.platform.build) version, falling back to the project's
# own <version>. $null if pom.xml is absent or unparseable.
function Get-PomPlatformVersion([string]$projectDir) {
    $pom = Join-Path $projectDir "pom.xml"
    if (-not (Test-Path $pom)) { return $null }
    try {
        $xml = [xml](Get-Content $pom -Raw -Encoding UTF8)
        # PowerShell's XML adapter exposes child elements by local name even
        # under pom's default namespace, so dotted access works directly.
        $v = $null
        if ($xml.project.parent -and $xml.project.parent.version) { $v = "$($xml.project.parent.version)".Trim() }
        if (-not $v -and $xml.project.version) { $v = "$($xml.project.version)".Trim() }
        if ($v) { return $v }
    } catch { }
    return $null
}

function Test-ExistingProject([string]$projectDir) {
    # Markers that say "this directory already has its own lsFusion code and
    # config" - we should not scaffold settings.properties or a top module
    # over what the project ships.
    if (Test-Path (Join-Path $projectDir "pom.xml")) { return $true }
    if (Test-Path (Join-Path $projectDir "src\main\lsfusion")) { return $true }
    $found = Get-ChildItem $projectDir -Filter "lsfusion.properties" -File -Recurse -Depth 4 -ErrorAction SilentlyContinue | Select-Object -First 1
    return [bool]$found
}

function Find-Python {
    # Returns a VALIDATED CPython 3 executable path, or $null. The trap this
    # guards against (reported from the field): the Windows Store
    # app-execution alias (...\Microsoft\WindowsApps\python.exe) that merely
    # prints a Store hint (exit 9009) shadowing a real install later on
    # PATH. The alias path CANNOT be skipped by name - a Store-INSTALLED
    # Python legitimately lives at the same path - so every candidate is
    # actually RUN and the first one that answers '--version' with Python 3
    # wins (cmd /c swallows the stub's stderr without tripping
    # $ErrorActionPreference=Stop).
    foreach ($n in @("python", "python3")) {
        foreach ($c in @(Get-Command $n -All -ErrorAction SilentlyContinue)) {
            $src = $c.Source
            if (-not $src) { continue }
            $v = cmd /c "`"$src`" --version 2>nul"
            if ($LASTEXITCODE -eq 0 -and "$v" -match '^Python 3') { return $src }
        }
    }
    # The py launcher knows the real installs even when PATH carries only
    # dead aliases - ask it where the newest CPython 3 actually lives.
    $py = Get-Command py -ErrorAction SilentlyContinue
    if ($py) {
        $exe = cmd /c "`"$($py.Source)`" -3 -c `"import sys; print(sys.executable)`" 2>nul"
        $exe = "$exe".Trim()
        if ($LASTEXITCODE -eq 0 -and $exe -and (Test-Path $exe)) { return $exe }
    }
    return $null
}

function Test-PlaywrightInstalled([string]$pyExe) {
    # cmd /c suppresses python's ModuleNotFoundError stderr without tripping
    # PowerShell's stop-on-stderr handling.
    $null = cmd /c "`"$pyExe`" -c `"import playwright`" 2>nul"
    return ($LASTEXITCODE -eq 0)
}

function Ensure-Playwright([string]$pyExe) {
    if (Test-PlaywrightInstalled $pyExe) { return }
    Info "Installing Playwright (one-time; pip + Chromium ~120 MB)..."
    & $pyExe -m pip install --quiet --disable-pip-version-check playwright
    if ($LASTEXITCODE -ne 0) { throw "pip install playwright failed (exit $LASTEXITCODE)." }
    & $pyExe -m playwright install chromium
    if ($LASTEXITCODE -ne 0) { throw "playwright install chromium failed (exit $LASTEXITCODE)." }
    Ok "Playwright installed."
}

function Get-PortPids([int]$port) {
    try {
        $conns = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
        return @($conns | Select-Object -ExpandProperty OwningProcess -Unique)
    } catch { return @() }
}

# HTTP status of a GET with redirects NOT followed: 2xx/3xx = the app
# answers; 404/500 = a BOUND port serving a broken deployment (e.g. the war
# failed to deploy) - NOT readiness; -1 = TCP reached the port but no HTTP
# response arrived (timeout / connection dropped mid-response); 0 = the TCP
# connect itself failed (nothing bound / refused). -1 vs 0 matters for the
# final diagnosis: "TCP OK, HTTP pending" is a slow-but-alive app (classic
# cause: stale PostgreSQL planner statistics - analyzeDBAction()), while
# "TCP never connects" is a connector that never bound - collapsing both
# into one message sent a real session hunting wedged connectors for a
# 104 s landing page that ANALYZE fixed to 0.7 s. Implemented
# on HttpWebRequest with AllowAutoRedirect=$false: PS 5.1's own
# `Invoke-WebRequest -MaximumRedirection 0` throws on a 3xx with
# Exception.Response = NULL (measured), which would misread a healthy
# redirect-answering app (e.g. an auth-mode / -> /login 302) as "nothing
# answered". At the .NET layer a 3xx is a normal response; 4xx/5xx arrive
# as a WebException CARRYING the response.
function Get-HttpProbeStatus([string]$url) {
    try {
        $req = [Net.WebRequest]::Create($url)
        $req.Method = "GET"
        $req.Timeout = 5000
        $req.AllowAutoRedirect = $false
        $resp = $req.GetResponse()
        try { return [int]$resp.StatusCode } finally { $resp.Close() }
    } catch [Net.WebException] {
        $resp = $_.Exception.Response
        if ($resp) { try { return [int]$resp.StatusCode } finally { $resp.Close() } }
        # No response object: split by HOW it failed. ConnectFailure (and
        # name resolution) = the port was never reached -> 0. Everything
        # else (Timeout, ReceiveFailure, ConnectionClosed, ...) means the
        # TCP connection was made and HTTP never answered -> -1. On
        # localhost a bound socket accepts the handshake into the backlog
        # even while Tomcat is still deploying, so Timeout reliably means
        # "reached but silent", not "unreachable".
        $st = $_.Exception.Status
        if ($st -eq [Net.WebExceptionStatus]::ConnectFailure -or
            $st -eq [Net.WebExceptionStatus]::NameResolutionFailure) { return 0 }
        return -1
    } catch { return 0 }
}

function Test-PortOpen([int]$port) {
    $c = New-Object Net.Sockets.TcpClient
    try { $c.Connect("127.0.0.1", $port); return $true }
    catch { return $false }
    finally { $c.Close() }
}

function Process-Alive([int]$procId) {
    if (-not $procId) { return $false }
    return [bool](Get-Process -Id $procId -ErrorAction SilentlyContinue)
}

# PIDs of the server / Tomcat instances this project itself launched, read from
# the tracked pid files. Used so a port-preflight doesn't flag our own running
# instance as a foreign conflict.
function Get-OwnPids {
    $own = @()
    foreach ($pf in @($ServerPid, $TomcatPid)) {
        if (Test-Path $pf) {
            $v = 0
            if (([int]::TryParse((Get-Content $pf -Raw -Encoding UTF8).Trim(), [ref]$v)) -and $v) { $own += $v }
        }
    }
    return $own
}

# True if $port is held by a LISTENING process that is not one of this project's
# own tracked instances. This catches a stray third-party service on the port
# (another Tomcat on 8080, something squatting the shutdown port, etc.).
function Test-PortBusyForeign([int]$port, [int[]]$ownPids) {
    $pids = @(Get-PortPids $port)
    if ($pids.Count -eq 0) { return $false }
    foreach ($p in $pids) { if ($ownPids -notcontains $p) { return $true } }
    return $false
}

# Warn about every port in $specs that a foreign process is already holding.
# $specs: array of @{ Name=...; Port=...; Flag=... }. Returns $true if any busy.
function Test-PortPreflight($specs) {
    $own = Get-OwnPids
    $any = $false
    foreach ($s in $specs) {
        if (Test-PortBusyForeign $s.Port $own) {
            $any = $true
            $hint = ""
            if ($s.Flag) { $hint = " - free it, or pick another with: setup $($s.Flag) <free port>" }
            Warn "Port $($s.Port) ($($s.Name)) is already in use by another process$hint."
        }
    }
    return $any
}

function Invoke-Download([string]$url, [string]$dest) {
    Info "Downloading $url"
    Info "        -> $dest"
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        & curl.exe -L --fail --retry 3 --retry-delay 2 -C - --no-progress-meter -o $dest $url
        if ($LASTEXITCODE -eq 0 -and (Test-Path $dest)) { return }
        Warn "curl failed (exit $LASTEXITCODE); falling back to Invoke-WebRequest."
    }
    $oldProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"
    try {
        Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
    } finally {
        $ProgressPreference = $oldProgress
    }
    if (-not (Test-Path $dest)) { throw "Download failed: $url" }
}

function Resolve-TomcatVersion {
    if ($TomcatVersion) { return $TomcatVersion }
    $cfg = Load-Config
    if ($cfg -and $cfg.tomcatVersion) { return $cfg.tomcatVersion }
    try {
        $html = (Invoke-WebRequest "https://dlcdn.apache.org/tomcat/tomcat-9/" -UseBasicParsing).Content
        $vs = [regex]::Matches($html, 'v(9\.0\.\d+)/') | ForEach-Object { $_.Groups[1].Value }
        if ($vs.Count -gt 0) {
            return ($vs | Sort-Object { [version]$_ } -Descending | Select-Object -First 1)
        }
    } catch { Warn "Could not query Apache mirror for the latest Tomcat 9; using pinned version." }
    return "9.0.107"
}

function Get-AvailableVersions {
    # Scrape the download server for every lsfusion-server-*.jar filename and
    # split into stable / snapshot / beta tracks. The skill targets platform 7
    # only, so anything outside the 7.x line is dropped. Returns fallback
    # values on network failure so the caller can still proceed.
    try {
        $html = (Invoke-WebRequest "$DownloadBase/" -UseBasicParsing -TimeoutSec 15).Content
        $raw = [regex]::Matches($html, 'lsfusion-server-([0-9][\w.-]*?)\.jar') |
            ForEach-Object { $_.Groups[1].Value } |
            Where-Object { $_ -notmatch '-(sources|javadoc)$' } |
            Where-Object { $_ -like "7.*" } |
            Sort-Object -Unique
    } catch {
        return [pscustomobject]@{
            stable   = @(); snapshot = @("7.0-SNAPSHOT"); beta = @()
            error    = $_.Exception.Message
        }
    }
    return [pscustomobject]@{
        stable   = @($raw | Where-Object { $_ -notmatch 'SNAPSHOT|beta' })
        snapshot = @($raw | Where-Object { $_ -match 'SNAPSHOT' })
        beta     = @($raw | Where-Object { $_ -match 'beta' })
        error    = $null
    }
}

function Resolve-Version([string]$requested) {
    # Concrete tags (e.g. "7.0-SNAPSHOT") pass through; the words below are
    # aliases for "the latest build in track Y" within the 7.x line - the
    # skill targets platform 7 only. Defaults to the latest 7.x.
    if (-not $requested) { $requested = "7" }
    $lc = $requested.ToLowerInvariant()
    if ($lc -notin @("stable", "latest", "dev", "snapshot", "7")) {
        return $requested
    }
    $av = Get-AvailableVersions
    $cmpStable = { try { [version]$_ } catch { [version]"0.0" } }
    $cmpSnap   = { try { [version]($_ -replace '-SNAPSHOT', '') } catch { [version]"0.0" } }
    switch ($lc) {
        { $_ -in "stable", "latest" } {
            $b = $av.stable | Sort-Object $cmpStable -Descending | Select-Object -First 1
            if ($b) { return $b }
            # No stable 7.x release published yet - fall back to the latest
            # 7.x build of any kind.
            $b = $av.snapshot | Sort-Object $cmpSnap -Descending | Select-Object -First 1
            if ($b) { return $b } else { return "7.0-SNAPSHOT" }
        }
        { $_ -in "dev", "snapshot" } {
            $b = $av.snapshot | Sort-Object $cmpSnap -Descending | Select-Object -First 1
            if ($b) { return $b } else { return "7.0-SNAPSHOT" }
        }
        "7" {
            $b = (@($av.snapshot) + @($av.stable)) | Sort-Object $cmpSnap -Descending | Select-Object -First 1
            if ($b) { return $b } else { return "7.0-SNAPSHOT" }
        }
    }
}

function Get-ProjectPathHash([string]$projectDir, [int]$hexChars) {
    # Deterministic per-path hex tail: same path -> same value. Seeds the
    # derived app id (and the New-DbName fallback shape, and the derived
    # port set).
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $hashBytes = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($projectDir.ToLower()))
    $md5.Dispose()
    return ([BitConverter]::ToString($hashBytes) -replace '-', '').ToLower().Substring(0, $hexChars)
}

function New-AppId([string]$projectDir) {
    # Fallback app id when none was chosen at setup: sanitized folder leaf plus
    # a 4-hex path-hash tail, so two checkouts with the same folder name still
    # get distinct ids (and therefore distinct databases). Deterministic per
    # path. An explicit -AppId (a short, meaningful identifier chosen when the
    # application is created) is the intended path - this is only the safety net.
    $leaf = ((Split-Path $projectDir -Leaf).ToLower() -replace '[^a-z0-9]', '')
    if ($leaf.Length -gt 12) { $leaf = $leaf.Substring(0, 12) }
    if ($leaf -notmatch '^[a-z]') { $leaf = "app$leaf" }
    return "${leaf}_$(Get-ProjectPathHash $projectDir 4)"
}

function New-DbName([string]$projectDir) {
    # Alternative auto-generated database-name shape that existing installs
    # may carry. Kept only so setup can recognize such names (the
    # repo-committed db.name check). New setups name the database after the
    # app id instead - see New-AppId and the resolution in Cmd-Setup.
    $leaf = ((Split-Path $projectDir -Leaf).ToLower() -replace '[^a-z0-9]', '_')
    if ($leaf.Length -gt 20) { $leaf = $leaf.Substring(0, 20) }
    return "lsfusion_${leaf}_$(Get-ProjectPathHash $projectDir 8)"
}

# True if $name can serve as a Tomcat war/context name: URL-path-safe chars
# only (lowercase - -cmatch, because PowerShell -match would wave through an
# expert -DbName like 'Foo' that the docs promise falls back to ROOT), and
# not one of the stock Tomcat webapps (deploying manager.war over the stock
# manager/ dir is undefined behavior).
function Test-ContextSafe([string]$name) {
    return ($name -cmatch '^[a-z][a-z0-9_]{0,29}$') -and ($name -notin @('root', 'docs', 'examples', 'manager'))
}

# The Tomcat context name for this project. db.name IS the app id, so the war
# is deployed as <db.name>.war and the UI lives at /<db.name>/ - no separate
# key to keep in sync. ROOT (context /) in two cases: db.name is not a safe
# context name (expert -DbName choices stay unrestricted), or the install
# still has a ROOT.war deployment that the next setup will migrate.
function Get-AppContext($cfg) {
    $name = "$($cfg.dbName)"
    if (-not (Test-ContextSafe $name)) { return "ROOT" }
    $webapps = Join-Path $StateDir "tomcat\webapps"
    if ((Test-Path (Join-Path $webapps "ROOT.war")) -and -not (Test-Path (Join-Path $webapps "$name.war"))) { return "ROOT" }
    return $name
}

# The web UI base URL, context path included.
function Get-WebUrl($cfg) {
    $ctx = Get-AppContext $cfg
    if ($ctx -eq "ROOT") { return "http://localhost:$($cfg.webPort)/" }
    return "http://localhost:$($cfg.webPort)/$ctx/"
}

# --- war <-> server build drift (SNAPSHOT versions) --------------------------
# Neither artifact carries a version stamp in its manifest, but the zip entry
# timestamps preserve the BUILD time - comparable across the two delivery
# channels (the war downloaded from download.lsfusion.org, the server jar
# resolved by Maven into the local repository or downloaded by setup).
# Returns the newest entry's timestamp, or $null when absent/unreadable.
function Get-ZipBuildDate([string]$path) {
    if (-not ($path -and (Test-Path $path))) { return $null }
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        $zip = [System.IO.Compression.ZipFile]::OpenRead($path)
        try {
            $max = $null
            foreach ($e in $zip.Entries) {
                $t = $e.LastWriteTime.DateTime
                if ((-not $max) -or ($t -gt $max)) { $max = $t }
            }
            return $max
        } finally { $zip.Dispose() }
    } catch { return $null }
}

# The server jar actually in use: the Maven-resolved platform server artifact
# (from the cached dependency classpath) in a Maven project, else the
# lsfusion-server-<ver>.jar that setup downloaded. $null when not resolvable
# yet (e.g. Maven mode before the first start-server). The Maven branch is
# gated on the SAME condition Cmd-StartServer uses to pick the launch mode
# (pom.xml present AND Find-Maven finds mvn) - a leftover maven-classpath.txt from a
# past Maven-mode run must not shadow the jar the fallback mode actually
# launches.
function Get-ResolvedServerJar($cfg) {
    $cpFile = Join-Path $StateDir "maven-classpath.txt"
    if ((Test-Path $cpFile) -and (Test-MavenProject $ProjectDir) -and (Find-Maven)) {
        try {
            foreach ($e in ((Get-Content $cpFile -Raw -Encoding UTF8).Trim() -split ';')) {
                $e = $e.Trim()
                if ($e -match '[\\/]lsfusion[\\/]platform[\\/]server[\\/].*\.jar$' -and (Test-Path $e)) { return $e }
            }
        } catch { }
    }
    $jar = Join-Path $StateDir "lsfusion-server-$($cfg.version).jar"
    if (Test-Path $jar) { return $jar }
    return $null
}

# Warn when the deployed client war and the server jar come from different
# platform builds. The web client talks RMI to the app server with plain Java
# serialization, so mismatched builds of the same -SNAPSHOT version can fail
# on EVERY form open with "invalid stream header" (StreamCorruptedException /
# InvalidClassException). This drifts naturally in Maven projects: Maven
# re-resolves the -SNAPSHOT server over time (pom change, -U, snapshot update
# policy, a local platform build), while the war - downloaded by the skill,
# not Maven - stays whatever setup fetched. Same-build war+jar carry entry
# stamps minutes apart; >24 h apart means different builds. Serialization
# does not break on every build, hence warn, not fail.
function Test-WarServerBuildDrift($cfg) {
    $warPath = Join-Path $StateDir "tomcat\webapps\$(Get-AppContext $cfg).war"
    $jarPath = Get-ResolvedServerJar $cfg
    $warDate = Get-ZipBuildDate $warPath
    $jarDate = Get-ZipBuildDate $jarPath
    if (-not ($warDate -and $jarDate)) { return }
    if ([Math]::Abs(($jarDate - $warDate).TotalHours) -le 24) { return }
    Warn "Client war and server jar are from different platform builds: war built $($warDate.ToString('yyyy-MM-dd HH:mm')), server jar built $($jarDate.ToString('yyyy-MM-dd HH:mm'))."
    Warn "Mismatched $($cfg.version) builds can break RMI serialization - every form open then fails with 'invalid stream header'."
    if ($jarDate -gt $warDate) {
        Warn "The server is newer: refresh the war with 'setup -RefreshWar' (re-downloads lsfusion-client-$($cfg.version).war at the current build)."
    } elseif ($jarPath -eq (Join-Path $StateDir "lsfusion-server-$($cfg.version).jar")) {
        # The stale server jar is the skill's own download (non-Maven mode) -
        # a mvn command would be useless here.
        Warn "The war is newer: refresh the downloaded server jar - delete '$jarPath' and re-run setup (it refetches missing artifacts)."
    } else {
        Warn "The war is newer: update the Maven-resolved server to the current snapshot (mvn -U -DskipTests compile, then restart)."
    }
}

# psql is the skill's window into "which database is REALLY in use". It is
# often not on PATH on Windows, so after PATH we derive it from the installed
# PostgreSQL service's own binary path (works for any install location and
# naturally picks the running version), then fall back to the standard
# %ProgramFiles% locations. Resolved once per run (memoized).
$script:PsqlResolved = $false
$script:PsqlPath = $null
function Find-Psql {
    if ($script:PsqlResolved) { return $script:PsqlPath }
    $script:PsqlResolved = $true
    $c = Get-Command psql -ErrorAction SilentlyContinue
    if ($c) { $script:PsqlPath = $c.Source; return $script:PsqlPath }
    # The service's PathName is like:
    #   "C:\Program Files\PostgreSQL\18\bin\pg_ctl.exe" runservice -N "postgresql-x64-18" ...
    # - psql.exe sits in the same bin dir. Running services first.
    try {
        $svcs = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "postgres*" -or $_.DisplayName -like "*postgreSQL*" } |
            Sort-Object { if ($_.State -eq 'Running') { 0 } else { 1 } })
        foreach ($s in $svcs) {
            $exe = if ("$($s.PathName)" -match '^\s*"([^"]+)"') { $Matches[1] } else { ("$($s.PathName)" -split '\s+')[0] }
            if (-not $exe) { continue }
            $cand = Join-Path (Split-Path $exe -Parent) "psql.exe"
            if (Test-Path $cand) { $script:PsqlPath = $cand; return $script:PsqlPath }
        }
    } catch { }
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not $root) { continue }
        $cand = @(Get-ChildItem (Join-Path $root "PostgreSQL\*\bin\psql.exe") -ErrorAction SilentlyContinue |
            Sort-Object { try { [int](Split-Path (Split-Path (Split-Path $_.FullName -Parent) -Parent) -Leaf) } catch { 0 } } -Descending)
        if ($cand.Count) { $script:PsqlPath = $cand[0].FullName; return $script:PsqlPath }
    }
    return $null
}

# db.server may carry a non-default port as "host:port".
function Get-PgHostPort($cfg) {
    $h = "$($cfg.dbServer)"; $p = 5432
    if ($h -match '^(.+):(\d+)$') { $h = $Matches[1]; $p = [int]$Matches[2] }
    if (-not $h) { $h = "localhost" }
    return @{ Host = $h; Port = $p }
}

# Run one psql query (against $db, default the postgres maintenance DB) and
# return its -tAc output. $null means "could not inspect" (psql missing or the
# call failed); an EMPTY STRING means the query succeeded with zero rows - the
# distinction matters (e.g. "database not in pg_database" is a finding, not a
# failure). Never throws.
function Invoke-PgQuery($cfg, [string]$sql, [string]$db = "postgres") {
    $ErrorActionPreference = 'SilentlyContinue'
    $psql = Find-Psql
    if (-not $psql) { return $null }
    $hp = Get-PgHostPort $cfg
    $old = $env:PGPASSWORD
    $env:PGPASSWORD = $cfg.dbPassword
    try {
        $out = & $psql -U $cfg.dbUser -h $hp.Host -p $hp.Port -d $db -tAc $sql 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        if ($null -eq $out) { return "" }
        return $out
    } catch { return $null } finally { $env:PGPASSWORD = $old }
}

# After a successful start, verify which database the server is ACTUALLY on.
# This is the check that would have caught the real-world incident where a
# mis-parsed settings file (BOM'd first key) silently sent the server to the
# shared default DB "lsfusion" while every lsfdev report showed the right name.
# Exact method: the JVM's established TCP connections to PostgreSQL are paired
# with pg_stat_activity rows via client_port, so the answer is per-process, not
# per-name. Fallback: name-based connection count / pg_database existence.
# Returns @{ state = ok | ok-weak | mismatch | unverified; detail = <text> }.
function Test-DbBinding($cfg, [int]$serverPid) {
    $ErrorActionPreference = 'SilentlyContinue'
    if (-not (Find-Psql)) { return @{ state = 'unverified'; detail = 'psql not found (PATH and standard install dirs)' } }
    $hp = Get-PgHostPort $cfg
    $ports = @(Get-NetTCPConnection -OwningProcess $serverPid -State Established -ErrorAction SilentlyContinue |
        Where-Object { $_.RemotePort -eq $hp.Port } | ForEach-Object { "$($_.LocalPort)" })
    if ($ports.Count) {
        $rows = Invoke-PgQuery $cfg "SELECT datname || '|' || client_port FROM pg_stat_activity WHERE client_port IS NOT NULL AND datname IS NOT NULL"
        if ($null -ne $rows) {
            $actual = @($rows | ForEach-Object {
                $parts = "$_".Trim().Split('|')
                if ($parts.Count -eq 2 -and ($ports -contains $parts[1])) { $parts[0] }
            } | Where-Object { $_ } | Sort-Object -Unique)
            if ($actual.Count) {
                if ($actual.Count -eq 1 -and $actual[0] -eq $cfg.dbName) { return @{ state = 'ok'; detail = $actual[0] } }
                return @{ state = 'mismatch'; detail = ($actual -join ', ') }
            }
        }
    }
    $dbq = ($cfg.dbName -replace "'", "''")
    $exists = Invoke-PgQuery $cfg "SELECT 1 FROM pg_database WHERE datname='$dbq'"
    if ($null -eq $exists) { return @{ state = 'unverified'; detail = 'pg_database query failed' } }
    if ("$exists".Trim() -ne "1") { return @{ state = 'mismatch'; detail = "database '$($cfg.dbName)' does not exist on $($hp.Host):$($hp.Port)" } }
    $cnt = "$(Invoke-PgQuery $cfg "SELECT count(*) FROM pg_stat_activity WHERE datname='$dbq'")".Trim()
    if ($cnt -match '^\d+$' -and [int]$cnt -gt 0) { return @{ state = 'ok-weak'; detail = "'$($cfg.dbName)' exists and has $cnt connection(s) (attribution by name only)" } }
    return @{ state = 'unverified'; detail = "database exists but no connections visible" }
}

# The db.name the init marker certifies: $null = no marker (this install never
# completed a start), "" = a marker without a name (older installs; adopted as
# matching) or an unreadable one. ReadAllText, not Get-Content: PS 5.1 would
# decode the BOM-less file as ANSI and mangle a non-ASCII db.name.
function Get-InitMarkerDb {
    $marker = Join-Path $StateDir "server-initialized.flag"
    if (-not (Test-Path $marker)) { return $null }
    try { return ("" + [IO.File]::ReadAllText($marker)).Trim().TrimStart([char]0xFEFF) } catch { return "" }
}

# The project folder a JVM was launched for by lsfdev: every server, dryrun
# and Tomcat JVM gets -Dlsfdev.project=<dir> on its command line (quoted as a
# whole when the path has spaces). $null when absent. Compare the result
# whole (-ieq), never as a substring: C:\x\app would also match C:\x\app2.
function Get-LsfdevProjectOf([string]$cmdline) {
    if (-not $cmdline) { return $null }
    $m = [regex]::Match($cmdline, '(?i)"-Dlsfdev\.project=([^"]*)"|-Dlsfdev\.project=([^\s"]+)')
    if (-not $m.Success) { return $null }
    $v = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
    return $v.TrimEnd('\')
}

# Client connections to the project database that are NOT this project's own
# application server. Each pg_stat_activity row is tied to a local process
# through the client's end of the TCP connection on this machine: LocalAddress
# = the client_addr the server sees, LocalPort = client_port (matching the
# address too keeps a remote client that happens to use the same port number
# off a local process). This project's server is recognized by its PID file
# or by the lsfdev marker on its command line (also an orphan the PID file
# lost).
# Rows that tie to no live local process:
#  - loopback: the client is already gone - typically a JVM just stopped,
#    whose backends outlive it for a moment - so it is dropped (unless the
#    socket lookup returned nothing at all: then it is kept as unknown);
#  - another address: a client on another machine, or one behind a proxy /
#    NAT (a dockerized PostgreSQL sees the gateway's address and port, not
#    the client's). Nothing to inspect; as many of them as this project's own
#    server holds unmatched sockets to the database port are taken for its
#    own connections and dropped.
# Returns a list of @{ procId; proc; app; addr; server; project } - empty
# when there are none - or $null when it could not be inspected (psql
# missing / query failed). server = $true only on local evidence: the
# command line shows an lsFusion server (BusinessLogicsBootstrap, the server
# jar, lsfdev's project marker), or - when it cannot be read - a Java
# process with the JDBC driver's default application_name. project = the
# lsfdev project folder of that server, if any.
function Get-ForeignDbConnections($cfg) {
    $ErrorActionPreference = 'SilentlyContinue'
    $dbq = ("$($cfg.dbName)" -replace "'", "''")
    $rows = Invoke-PgQuery $cfg "SELECT coalesce(client_port::text, '') || '|' || coalesce(host(client_addr), 'socket') || '|' || coalesce(application_name, '') FROM pg_stat_activity WHERE datname = '$dbq' AND backend_type = 'client backend' AND pid <> pg_backend_pid()"
    if ($null -eq $rows) { return $null }
    $rows = @(@($rows) | Where-Object { "$_".Trim() })
    if (-not $rows.Count) { return ,@() }
    $hp = Get-PgHostPort $cfg
    $self = "$ProjectDir".TrimEnd('\')
    $ownPid = 0
    if (Test-Path $ServerPid) { [int]::TryParse((Get-Content $ServerPid -Raw -Encoding UTF8).Trim(), [ref]$ownPid) | Out-Null }
    $sockets = @{}
    foreach ($c in @(Get-NetTCPConnection -RemotePort $hp.Port -State Established -ErrorAction SilentlyContinue)) {
        $sockets["$($c.LocalAddress)|$($c.LocalPort)"] = [int]$c.OwningProcess
    }
    $procs = @{}
    $procOf = {
        param([int]$procId)
        if (-not $procs.ContainsKey($procId)) {
            $procs[$procId] = if (Process-Alive $procId) {
                $cmd = "$((Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction SilentlyContinue).CommandLine)"
                $proj = Get-LsfdevProjectOf $cmd
                @{ name = "$((Get-Process -Id $procId -ErrorAction SilentlyContinue).ProcessName)"; cmd = $cmd; project = $proj
                   own = [bool](($proj -and $proj -ieq $self) -or ($procId -eq $ownPid -and -not $proj)) }
            } else { $null }
        }
        return $procs[$procId]
    }
    $result = @(); $remote = @(); $matched = @{}
    foreach ($r in $rows) {
        $p = "$r".Trim().Split([char[]]@('|'), 3)
        if ($p.Count -lt 3) { continue }
        $addr = $p[1]; $app = $p[2]; $key = "$addr|$($p[0])"
        $info = $null
        if ($sockets.ContainsKey($key)) { $matched[$key] = $true; $info = & $procOf $sockets[$key] }
        if (-not $info) {
            # An empty socket list means the lookup itself failed (a live local
            # client always has a socket): keep such rows as unknown instead.
            if ($sockets.Count -and $addr -match '^(127\.|::1$|::ffff:127\.)') { continue }
            $remote += [pscustomobject]@{ procId = 0; proc = ""; app = $app; addr = $addr; server = $false; project = $null }
            continue
        }
        if ($info.own) { continue }
        $server = if ($info.cmd) { $info.cmd -match '(?i)BusinessLogicsBootstrap|-Dlsfdev\.project=|-jar\s+("[^"]*lsfusion-server[^"]*\.jar"|\S*lsfusion-server\S*\.jar)' }
                  else { ($info.name -match '^javaw?$') -and ($app -eq 'PostgreSQL JDBC Driver') }
        $result += [pscustomobject]@{ procId = $sockets[$key]; proc = $info.name; app = $app; addr = $addr; server = [bool]$server; project = $info.project }
    }
    if ($remote.Count) {
        $ownUnmatched = @($sockets.Keys | Where-Object { -not $matched.ContainsKey($_) } |
            Where-Object { $i = & $procOf $sockets[$_]; $i -and $i.own }).Count
        $result += @($remote | Select-Object -Skip $ownUnmatched)
    }
    return ,$result
}

# Owner record: a PostgreSQL comment on the project database naming the
# lsfusion-dev project that last started a server on it, one line:
#   lsfusion-dev project <path hash>/<install id> on <COMPUTERNAME>: <path>
# Hash, install id and computer are what gets compared (ASCII, so no
# console-encoding games); the path is for people (pgAdmin shows it too). A
# comment is not a table - the lsFusion schema sync never sees or drops it -
# and it lives with the database itself, so it survives a platform upgrade
# (which clears the init marker) and a failed start, and it is NOT copied
# along with a copied project folder (the path hash differs).
# The install id (.lsfusion-dev/install-id, made when the owner record is
# first written: setup creating the database, or the first start) tells
# this install from an EARLIER one in the same folder: a folder reused for a
# new app (its .lsfusion-dev/ recreated) gets the derived app id - and so
# the database - of the old one, with its tables and data.
function Get-InstallId([switch]$Create) {
    $f = Join-Path $StateDir "install-id"
    try {
        if (Test-Path $f) {
            $v = ("" + [IO.File]::ReadAllText($f)).Trim()
            if ($v -match '^[0-9a-f]{8}$') { return $v }
        }
    } catch {}
    if (-not $Create) { return $null }
    $v = [guid]::NewGuid().ToString('N').Substring(0, 8)
    try { [IO.File]::WriteAllText($f, $v) } catch {}
    return $v
}

function ConvertFrom-HexUtf8([string]$hex) {
    $hex = "$hex".Trim()
    if (-not $hex -or ($hex.Length % 2) -or $hex -notmatch '^[0-9a-fA-F]+$') { return "" }
    $bytes = New-Object byte[] ([int]($hex.Length / 2))
    for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($hex.Substring(2 * $i, 2), 16) }
    return [Text.Encoding]::UTF8.GetString($bytes)
}

# $null = could not read (psql missing / query failed); @{ none = $true;
# foreign } = no record - foreign when the database carries a comment that
# is not ours (start then leaves it alone and writes no record); else
# @{ host; path; samePath; self }: samePath = this folder on this computer,
# self = and this very install. The comment travels as hex: psql output
# through a PS 5.1 pipe would mangle a non-ASCII path.
function Get-DbOwner($cfg) {
    $dbq = ("$($cfg.dbName)" -replace "'", "''")
    $hex = Invoke-PgQuery $cfg "SELECT coalesce(encode(convert_to(shobj_description(oid, 'pg_database'), 'UTF8'), 'hex'), '') FROM pg_database WHERE datname = '$dbq'"
    if ($null -eq $hex) { return $null }
    $text = ConvertFrom-HexUtf8 "$(@($hex) -join '')"
    $m = [regex]::Match($text, '^lsfusion-dev project ([0-9a-f]{8})/([0-9a-f]{8}) on (\S+): (.+)$', 'Singleline')
    if (-not $m.Success) { return @{ none = $true; foreign = [bool]$text.Trim() } }
    $samePath = ($m.Groups[1].Value -eq (Get-ProjectPathHash $ProjectDir 8)) -and ($m.Groups[3].Value -ieq $env:COMPUTERNAME)
    $self = $samePath -and ($m.Groups[2].Value -eq (Get-InstallId))
    return @{ none = $false; host = $m.Groups[3].Value; path = $m.Groups[4].Value; samePath = $samePath; self = $self }
}

# "<n> tables, <how many are this project's>" for a warning, or $null when
# the database holds no tables. pg_stat_user_tables is per database; lsfpool
# holds the server's temporary-table pool, not schema; n_live_tup is an
# estimate. Every lsFusion database carries a few hundred platform tables -
# the telling part is this project's own, named <ns>_<table> or
# _auto_<ns>_<class>. Only a hint for the reader: no decision rests on it.
function Get-TablesSummary($cfg) {
    $rows = Invoke-PgQuery $cfg "SELECT relname || '|' || n_live_tup FROM pg_stat_user_tables WHERE schemaname = 'public'" "$($cfg.dbName)"
    $tables = @(@($rows) | Where-Object { "$_".Trim() } | ForEach-Object {
        $t = "$_".Trim().Split('|'); [pscustomobject]@{ name = $t[0]; rows = [long]("0$($t[1])" -replace '\D', '') } })
    if (-not $tables.Count) { return $null }
    $prefixes = @(Get-ProjectNamespaces | ForEach-Object { "${_}_"; "_auto_${_}_" })
    $own = @($tables | Where-Object { $n = $_.name; @($prefixes | Where-Object { $n.StartsWith($_) }).Count })
    if ($own.Count) { return "$($tables.Count) tables, $($own.Count) of them of this project's modules (~$([long](($own | Measure-Object -Property rows -Sum).Sum)) rows)" }
    return "$($tables.Count) tables, none of them of this project's modules"
}

# Record this project as the database's owner. The text goes in as a U&''
# literal with every non-ASCII char escaped, and through format(%I, %L) in
# a DO block: no double quotes on the psql command line (PS 5.1 eats them
# from native arguments) and no dependency on the client encoding.
# COMMENT ON DATABASE needs the database owner (or a superuser); $false
# when it could not be written - the checks then treat the database as
# unrecorded.
function Set-DbOwner($cfg) {
    $sb = New-Object Text.StringBuilder
    $tag = "$(Get-ProjectPathHash $ProjectDir 8)/$(Get-InstallId -Create) on $env:COMPUTERNAME"
    foreach ($ch in ("lsfusion-dev project ${tag}: $ProjectDir").ToCharArray()) {
        $code = [int]$ch
        if ($ch -eq [char]'\') { [void]$sb.Append('\\') }
        elseif ($ch -eq [char]"'") { [void]$sb.Append("''") }
        elseif ($code -lt 32 -or $code -gt 126) { [void]$sb.Append('\' + $code.ToString('X4')) }
        else { [void]$sb.Append($ch) }
    }
    $dbLit = "'" + ("$($cfg.dbName)" -replace "'", "''") + "'"
    $sql = 'DO $lsfdev$ BEGIN EXECUTE format(''COMMENT ON DATABASE %I IS %L'', ' + $dbLit + ", U&'" + $sb.ToString() + "'); END `$lsfdev`$"
    return ($null -ne (Invoke-PgQuery $cfg $sql))
}

# Is the project database really this project's own? Run BEFORE the server
# syncs its logic into the database (setup and every start call this via
# Ensure-Database, status directly), because that sync - with the dev drop
# settings - is what destroys a neighbour's tables:
#  1. other clients are connected to it right now (typical: another project
#     with the same app id, or a server started outside lsfdev);
#  2. the owner record names another project (same app id, or a copied
#     project folder that carried db.name along) - unless that record is
#     provably stale: on this computer, the folder is gone or its settings
#     point at another database now;
#  3. the owner record names an earlier install in this same folder (its
#     .lsfusion-dev/ recreated - typically a reused folder with a new app)
#     while the database holds tables;
#  4. no owner record at all (a restored dump, a database made by hand or by
#     an IDE run, or one used by an older lsfdev) while it already holds
#     tables. The init marker of THIS install adopts a database it started
#     on before owner records existed, so a plugin update raises nothing.
# 1 (when a client is another lsFusion server on this machine) and 2 block a start
# (-Enforce: $script:DbStartBlocked + reasons); setup / status only warn and
# say that the next start will refuse. 3 and 4 never block: the same app
# after a wiped state dir, or a restored dump, is legitimate.
function Test-DatabaseNeighbours($cfg, [switch]$Enforce) {
    $db = "$($cfg.dbName)"
    $blockers = @()
    $foreign = Get-ForeignDbConnections $cfg
    if ($null -ne $foreign -and @($foreign).Count) {
        $describe = {
            param($list)
            @($list | Group-Object { "$($_.procId)|$($_.proc)|$($_.app)|$($_.addr)|$($_.project)" } | ForEach-Object {
                $f = $_.Group[0]
                $who = if ($f.procId) { "PID $($f.procId) $($f.proc)" } else { "client $($f.addr)" }
                if ($f.project) { $who += " (lsfdev server of $($f.project))" }
                elseif ($f.server) { $who += " (lsFusion server)" }
                elseif ($f.app) { $who += " '$($f.app)'" }
                if ($_.Count -gt 1) { $who += " x$($_.Count)" }
                $who
            }) -join '; '
        }
        Warn "Database '$db' is in use right now by $(@($foreign).Count) other connection(s): $(& $describe $foreign)."
        $servers = @($foreign | Where-Object { $_.server })
        $unknown = @($foreign | Where-Object { -not $_.procId -and $_.app -eq 'PostgreSQL JDBC Driver' })
        if ($servers.Count) {
            Info "Another lsFusion server on this database: both servers sync their own logic into it and drop each other's tables on every start. Stop it, or give this project its own database: setup -AppId <new id>."
            $blockers += "another lsFusion server is connected to it right now: $(& $describe $servers)"
        } elseif ($unknown.Count) {
            Info "A JDBC client from $(@($unknown | ForEach-Object { $_.addr } | Sort-Object -Unique) -join ', ') cannot be tied to a process here (another machine, a proxy such as a dockerized PostgreSQL, or a client that just exited). If it is another lsFusion server, it and this project drop each other's tables; another lsfdev project would also have left its owner record, checked below."
        } else {
            Info "None of them is an lsFusion server (database tools, scripts) - harmless."
        }
    }
    $owner = Get-DbOwner $cfg
    if ($null -ne $owner -and -not $owner.none) {
        $script:DbOwnerIsSelf = [bool]$owner.self
        if ($owner.samePath -and -not $owner.self) {
            # This folder, but not this install: .lsfusion-dev/ was recreated
            # since - most often the folder now holds a new app, which got
            # the old one's derived app id and so its database.
            $summary = Get-TablesSummary $cfg
            if ($summary) {
                Warn "Database '$db' was last started by an earlier setup of this same folder (.lsfusion-dev/ has been recreated since), so it may hold that earlier app's tables and data: $summary."
                Info "If it is the same app, carry on - the next start makes this install the owner. If this folder now holds a different app that should start on an empty database: setup -AppId <new id>."
            }
        } elseif (-not $owner.self) {
            $here = ($owner.host -ieq $env:COMPUTERNAME)
            $where = if ($here) { $owner.path } else { "$($owner.path) on computer $($owner.host)" }
            # A stale record (checkable on this computer only) stands in the
            # way of nothing: the other project is gone or has its own
            # database now - this one simply takes the database over.
            $stale = $null
            if ($here) {
                if (-not (Test-Path -LiteralPath $owner.path -PathType Container)) { $stale = "that folder no longer exists" }
                else {
                    $theirs = $null
                    foreach ($sf in @("conf\settings.properties", "settings.properties")) {
                        $v = Get-SettingsValue (Join-Path $owner.path $sf) "db.name"
                        if ($null -ne $v -and "$v".Trim()) { $theirs = "$v".Trim(); break }
                    }
                    if ($null -ne $theirs -and $theirs -cne $db) { $stale = "that project is on database '$theirs' now" }
                }
            }
            if ($stale) {
                Info "Database '$db' was last started by the project in $where, but $stale - this project takes it over on its next start."
            } else {
                Warn "Database '$db' was last started by another project: $where. Each project's start syncs its own logic into the database and, with the dev drop settings, drops the other's tables and data."
                $blockers += "it was last started by the project in $where"
            }
        }
    } elseif ($null -ne $owner) {
        $script:DbForeignComment = [bool]$owner.foreign
        $certified = Get-InitMarkerDb
        if (-not ($null -ne $certified -and ($certified -eq "" -or $certified -ceq $db))) {
            $summary = Get-TablesSummary $cfg
            if ($summary) {
                Warn "Database '$db' already holds tables, but no lsfusion-dev project has recorded a start on it (a restored dump, a database made by hand or by an IDE run, or one used by an older version of this skill): $summary."
                Info "If that is expected, carry on: the next start makes it this project's database (its logic is synced in and, with the dev drop settings, tables of any other logic are dropped). If this app should start on an empty database: setup -AppId <new id>."
            }
        }
    }
    if ($blockers.Count) {
        if ($Enforce) {
            $script:DbStartBlocked = $true
            $script:DbBlockReasons = $blockers
        } else {
            Info "start / start-server / restart will refuse to run on '$db' until this is resolved: give this project its own database (setup -AppId <new id>), or start with -TakeOverDb if the other project is meant to give it up."
        }
    }
}

# Lowercased namespaces of the project's own modules (NAMESPACE, else the
# MODULE name), from the same .lsf roots Report-ProjectLsfFiles loads.
function Get-ProjectNamespaces {
    $srcRoots = @(@("src\main\lsfusion", "src\main\resources") |
        ForEach-Object { Join-Path $ProjectDir $_ } | Where-Object { Test-Path $_ })
    $lsf = if ($srcRoots.Count) { @($srcRoots | ForEach-Object { Get-ChildItem $_ -Recurse -Filter *.lsf -ErrorAction SilentlyContinue }) }
           else { @(Get-ChildItem $ProjectDir -File -Filter *.lsf -ErrorAction SilentlyContinue) }
    $ns = foreach ($f in $lsf) {
        $text = ""
        try { $text = [IO.File]::ReadAllText($f.FullName) } catch { continue }
        $m = [regex]::Match($text, '(?m)^\s*NAMESPACE\s+(\w+)\s*;')
        if (-not $m.Success) { $m = [regex]::Match($text, '(?m)^\s*MODULE\s+(\w+)\s*;') }
        if ($m.Success) { $m.Groups[1].Value.ToLowerInvariant() }
    }
    return @($ns | Sort-Object -Unique)
}

# -ForStart: called right before a server launch - the neighbour checks may
# then block it ($script:DbStartBlocked, see Test-DatabaseNeighbours).
function Ensure-Database($cfg, [switch]$ForStart) {
    # native psql/createdb may write to stderr; keep redirects non-terminating.
    $ErrorActionPreference = 'SilentlyContinue'
    $script:DbStartBlocked = $false
    $script:DbBlockReasons = @()
    $script:DbOwnerIsSelf = $false
    $script:DbForeignComment = $false
    # Freshness signal for Sync-InitMarker: $true when the database was NOT
    # there and had to be (re)created - lightstart must not run against it
    # (no Reflection rows, no stats). Stays $false when psql is unavailable
    # or the pre-check failed (unknown is not evidence of freshness).
    $script:DbKnownFresh = $false
    $psql = Find-Psql
    if (-not $psql) {
        Info "psql not found - lsFusion will attempt to create the database itself."
        return
    }
    $hp = Get-PgHostPort $cfg
    # Probe THROUGH Invoke-PgQuery: it targets the maintenance DB (-d
    # postgres - a bare psql would try a database named after db.user) and
    # returns $null when psql itself failed (bad exit code / no connection).
    # A broken probe must NOT look like a missing database: claiming
    # freshness on it would clear the init marker and force a full start on
    # every restart for as long as psql is unreachable.
    $exists = Invoke-PgQuery $cfg "SELECT 1 FROM pg_database WHERE datname='$($cfg.dbName -replace "'", "''")'"
    if ($null -eq $exists) {
        Warn "Database pre-check skipped (psql probe failed) - lsFusion will attempt creation on startup."
        return
    }
    if ("$exists".Trim() -eq "1") {
        Info "Database '$($cfg.dbName)' already exists."
        Test-DatabaseNeighbours $cfg -Enforce:$ForStart
        return
    }
    # A successful probe found no row: the DB is missing, so whatever ends up
    # under this name is fresh either way - created here, or by lsFusion at
    # startup after a failed createdb.
    $script:DbKnownFresh = $true
    $old = $env:PGPASSWORD
    $env:PGPASSWORD = $cfg.dbPassword
    try {
        $createdb = Join-Path (Split-Path $psql -Parent) "createdb.exe"
        if (-not (Test-Path $createdb)) { $createdb = "createdb" }
        & $createdb -U $cfg.dbUser -h $hp.Host -p $hp.Port $cfg.dbName 2>$null
        if ($LASTEXITCODE -eq 0) {
            Ok "Created database '$($cfg.dbName)'."
            # Born here, so it is this project's from the first second.
            $script:DbOwnerIsSelf = [bool](Set-DbOwner $cfg)
        }
        else { Warn "Could not create database (lsFusion will try on startup)." }
    } catch {
        Warn "Database creation attempt failed: $_"
    } finally {
        $env:PGPASSWORD = $old
    }
}

# Lightstart must never run against a database the init marker does not
# actually certify. The marker's CONTENT is the db.name it was written for
# (may be empty on existing installs). Clear it - forcing the next start to be a full
# one - when the database was just found missing and (re)created (external
# drop, wiped cluster), or when db.name now points at a different database
# than the marker certifies. Call right after Ensure-Database. Residual gap:
# a database dropped AND re-created externally between runs (never observed
# missing by us) keeps the marker - the flag cannot see that; use
# 'restart -FullStart' after restoring a database by hand.
function Sync-InitMarker($cfg) {
    $marker = Join-Path $StateDir "server-initialized.flag"
    if (-not (Test-Path $marker)) { return }
    $reason = $null
    if ($script:DbKnownFresh) {
        $reason = "database '$($cfg.dbName)' had to be created"
    } else {
        # Get-InitMarkerDb reads it BOM-tolerant (see there). -cne because
        # PostgreSQL database names are case-sensitive. An EMPTY marker (or
        # an unreadable one) is adopted as matching on purpose: failing it
        # would surprise an existing install with a full start.
        $initializedFor = "$(Get-InitMarkerDb)"
        if ($initializedFor -and ($initializedFor -cne "$($cfg.dbName)")) {
            $reason = "db.name repointed ('$initializedFor' -> '$($cfg.dbName)')"
        }
    }
    if ($reason) {
        Remove-Item $marker -Force -ErrorAction SilentlyContinue
        Info "Init marker cleared ($reason) - next start will be a full one (initial schema, stats and Reflection sync)."
    }
}

function Add-Opens([int]$major) {
    # On Java 11+ frameworks need reflective access to JDK internals.
    # Every package below is real, so no "unknown package" warnings appear.
    if ($major -ge 11) {
        return @(
            "--add-opens=java.base/java.lang=ALL-UNNAMED",
            "--add-opens=java.base/java.lang.reflect=ALL-UNNAMED",
            "--add-opens=java.base/java.util=ALL-UNNAMED",
            "--add-opens=java.base/java.util.concurrent=ALL-UNNAMED",
            "--add-opens=java.base/java.text=ALL-UNNAMED",
            "--add-opens=java.base/java.io=ALL-UNNAMED",
            "--add-opens=java.base/java.nio=ALL-UNNAMED",
            "--add-opens=java.base/java.time=ALL-UNNAMED",
            "--add-opens=java.base/java.math=ALL-UNNAMED",
            "--add-opens=java.desktop/java.awt.font=ALL-UNNAMED"
        )
    }
    return @()
}

function Stop-Tracked([string]$pidFile, [int[]]$ports, [string]$label) {
    $killed = $false
    if (Test-Path $pidFile) {
        $procId = 0; [int]::TryParse((Get-Content $pidFile -Raw -Encoding UTF8).Trim(), [ref]$procId) | Out-Null
        if (Process-Alive $procId) {
            Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
            $killed = $true
        }
        Remove-Item $pidFile -ErrorAction SilentlyContinue
    }
    foreach ($p in $ports) {
        foreach ($procId in (Get-PortPids $p)) {
            if (-not (Process-Alive $procId)) { continue }
            # Kill by port ONLY when the process provably belongs to THIS
            # project. Two parallel sessions on one box can drift onto the
            # same ports, and an unconditional port-kill shoots the other
            # session's server mid-schema-sync (empty stderr, log cut off
            # mid-line). Ownership signals on the command line: the
            # -Dlsfdev.project=<dir> marker every server JVM gets at launch,
            # or this project's .lsfusion-dev path (Tomcat carries it in
            # -Dcatalina.home). Anything else is reported, not killed.
            $cmdline = (Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction SilentlyContinue).CommandLine
            $isOurs = $cmdline -and (
                $cmdline.IndexOf("-Dlsfdev.project=$ProjectDir", [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                $cmdline.IndexOf($StateDir, [StringComparison]::OrdinalIgnoreCase) -ge 0)
            if ($isOurs) {
                Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
                $killed = $true
            } else {
                Warn "Port $p is held by PID $procId, which does not look like this project's process - NOT killing it. Stop it from its own project, or move this project to other ports (setup -RmiPort/-HttpPort/...)."
            }
        }
    }
    # Load-bearing wording: hooks/lsfdev-session-track.ps1 matches
    # "Previous application server|Tomcat stopped|was not running" in the tool
    # output as proof that a start/restart really touched this project's processes.
    if ($killed) { Ok "$label stopped." } else { Info "$label was not running." }
}

# Whether this project's Tomcat is up: its tracked PID alive, the web port
# open and attributable to it (or ownership not verifiable) - the same
# positive-ownership rule 'status' applies.
function Test-TomcatUp($cfg) {
    $tPid = 0
    if (Test-Path $TomcatPid) { [int]::TryParse((Get-Content $TomcatPid -Raw -Encoding UTF8).Trim(), [ref]$tPid) | Out-Null }
    if (-not (Process-Alive $tPid)) { return $false }
    if (-not (Test-PortOpen $cfg.webPort)) { return $false }
    $owners = @(Get-PortPids $cfg.webPort)
    return (($owners -contains $tPid) -or -not $owners.Count)
}

# After an application-server-only restart: Tomcat was left running and the
# web client reconnects to the new server by itself - confirm it still
# answers, and say what an open browser tab needs (a reload: the previous
# server's sessions are gone).
function Confirm-WebAfterRestart($cfg) {
    Head "Web client (Tomcat) left running"
    $webUrl = Get-WebUrl $cfg
    $code = 0
    foreach ($try in 1..3) {
        $code = Get-HttpProbeStatus $webUrl
        if ($code -ge 200 -and $code -lt 400) { break }
        Start-Sleep -Seconds 2
    }
    if ($code -ge 200 -and $code -lt 400) {
        Ok "Web client still up: $webUrl - it reconnects to the restarted application server; reload any open browser tab (the previous server's sessions are gone)."
        Info "Tomcat itself is restarted only by 'restart -Web' (after setup -RefreshWar or a changed -TomcatOpts / -WebPort) - never needed for .lsf edits."
    } else {
        Warn "Web client at $webUrl did not answer the probe (HTTP $code) - advisory only (the application server did restart, exit code unaffected): 'status' re-checks in a moment; 'restart -Web' restarts Tomcat as well."
    }
}

# Start a JVM DETACHED from this shell's process tree, via the short-lived
# hidden trampoline scripts\launch-jvm.ps1: the JVM's parent exits at once, so
# a tree kill of the tool shell (a background task ended with TaskStop, an
# aborted command, a torn-down session - the agent's shell tool kills the whole
# tree, measured) no longer takes the server down with it. Redirection, working
# directory and pid-file semantics are unchanged; the trampoline inherits this
# shell's environment. Falls back to a direct (in-tree) launch when the
# trampoline is missing or does not report back within 20 s. Returns an object
# with .Id / .HasExited (a real Process when the JVM is alive; a stub with
# HasExited=$true when it died before it could be observed - callers then read
# the log tail as for any failed start).
function Start-DetachedJvm([string]$exe, [string[]]$jvmArgs, [string]$workDir, [string]$outFile, [string]$errFile, [string]$pidFile, [string]$label) {
    $tramp = Join-Path $PSScriptRoot "launch-jvm.ps1"
    $spec = Join-Path $StateDir "launch-$label.json"
    $result = Join-Path $StateDir "launch-$label.result"
    Remove-Item $result, $pidFile -Force -ErrorAction SilentlyContinue
    if (Test-Path $tramp) {
        $why = ""
        try {
            @{ exe = $exe; args = @($jvmArgs); workDir = $workDir; out = $outFile; err = $errFile; pidFile = $pidFile; resultFile = $result } |
                ConvertTo-Json -Depth 4 | Set-Content -Path $spec -Encoding UTF8
            Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                '-File', ('"' + $tramp + '"'), '-Spec', ('"' + $spec + '"')) | Out-Null
            $deadline = (Get-Date).AddSeconds(20)
            while ((Get-Date) -lt $deadline -and -not (Test-Path $result)) { Start-Sleep -Milliseconds 100 }
            $res = if (Test-Path $result) { (Get-Content $result -Raw -Encoding UTF8).Trim() } else { "no answer from the launcher within 20 s" }
            if ($res -eq "ok") {
                $procId = 0
                if (Test-Path $pidFile) { [int]::TryParse((Get-Content $pidFile -Raw -Encoding UTF8).Trim(), [ref]$procId) | Out-Null }
                if ($procId) {
                    $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
                    if ($p) { return $p }
                    # Launched but already gone (died within the first moments):
                    # a stub the callers' HasExited checks read as a failed start.
                    return [pscustomobject]@{ Id = $procId; HasExited = $true }
                }
                $why = "launcher reported ok but wrote no pid"
            } else { $why = $res }
        } catch { $why = $_.Exception.Message }
        Warn "Detached launch unavailable ($why) - launching in this shell's process tree instead (a tree kill of the shell would then take the JVM down)."
    }
    $sp = @{ FilePath = $exe; WorkingDirectory = $workDir; RedirectStandardOutput = $outFile; RedirectStandardError = $errFile; NoNewWindow = $true; PassThru = $true }
    if ($jvmArgs.Count) { $sp.ArgumentList = $jvmArgs }
    $p = Start-Process @sp
    $p.Id | Set-Content $pidFile
    return $p
}

function Patch-TomcatPorts($tomcatHome, $webPort, $shutdownPort) {
    # Tomcat reads its HTTP and shutdown ports from conf/server.xml, so the
    # config value alone is not enough - rewrite the file. Matching is anchored
    # on the shutdown="SHUTDOWN" / protocol="HTTP/1.1" attributes, so it works
    # regardless of the port currently in the file (idempotent re-runs).
    $serverXml = Join-Path $tomcatHome "conf\server.xml"
    if (-not (Test-Path $serverXml)) { Warn "server.xml not found - Tomcat ports left at defaults."; return }
    $xml = Get-Content $serverXml -Raw -Encoding UTF8
    $xml = [regex]::Replace($xml, '(<Server\s+port=")\d+("\s+shutdown="SHUTDOWN")', ('${1}' + $shutdownPort + '${2}'))
    $xml = [regex]::Replace($xml, '(<Connector\s+port=")\d+("\s+protocol="HTTP/1\.1")', ('${1}' + $webPort + '${2}'))
    Set-Content -Path $serverXml -Value $xml -Encoding UTF8
    Ok "Tomcat ports set: HTTP $webPort, shutdown $shutdownPort."
}

# One-line heads-up when the host locale would silently pick the server's
# system-caption/message language. The JVM inherits the OS user locale, and
# nothing pins it unless setup persisted -Duser.language via -JvmArgs /
# -TomcatOpts. Both JVMs matter: the app server builds system captions (and
# they additionally get persisted into Reflection tables during the
# instance's first real use - switching the locale later does NOT rewrite
# those), the Tomcat JVM renders the web client's own pages. Verified on a
# pl-PL host: Polish web UI, Polish log dates and Polish system captions,
# with no hint anywhere.
function Show-LocaleAdvice($cfg, [switch]$Brief) {
    $tag = [System.Globalization.CultureInfo]::CurrentCulture.Name
    if (-not $tag) { $tag = [System.Globalization.CultureInfo]::CurrentUICulture.Name }
    $lang = "$(($tag -split '-')[0])".ToLowerInvariant()
    if ($lang -in @('', 'en')) { return }
    # Token-anchored and case-sensitive: JVM flags are case-sensitive, and a
    # -Duser.language.format=... alone would not set the base locale.
    $jvmPinned = "$($cfg.jvmArgs)" -cmatch '(^|\s)-Duser\.language='
    $tcPinned  = "$($cfg.tomcatOpts)" -cmatch '(^|\s)-Duser\.language='
    if ($jvmPinned -and $tcPinned) { return }
    # Name only the side(s) actually unpinned, and suggest only the missing
    # flag(s) - the two JVMs are configured independently. The suggested
    # value APPENDS to what is already stored: setup -JvmArgs replaces the
    # whole string, so a bare suggestion would silently drop an existing
    # -Xmx4g or similar.
    $sides = @(); $flags = @()
    if (-not $jvmPinned) { $sides += "app-server";          $flags += "-JvmArgs `"$(("$($cfg.jvmArgs) -Duser.language=en -Duser.country=US").Trim())`"" }
    if (-not $tcPinned)  { $sides += "web-client (Tomcat)"; $flags += "-TomcatOpts `"$(("$($cfg.tomcatOpts) -Duser.language=en -Duser.country=US").Trim())`"" }
    $jvmNoun = if ($sides.Count -gt 1) { "JVMs inherit" } else { "JVM inherits" }
    Warn "Host locale is $tag - the $($sides -join ' and ') $jvmNoun it silently: system captions, messages and logs will come out in '$lang'."
    if ($Brief) {
        Info "Pin it with: setup $($flags -join ' ') (any language tag works; details in 'check')."
        return
    }
    Info "If that is not what you want, pin the language once (en shown; any tag works):"
    Info "  setup $($flags -join ' ')   then restart."
    Info "System captions also get persisted into the database (Reflection tables) during the instance's first real use, and changing the locale later does NOT rewrite them - pin the locale before the first start if those matter."
}

# --------------------------------------------------------------- commands ---

function Cmd-Check {
    Head "Environment check"
    $java = Find-Java
    if ($java) {
        if ($java.Major -ge 11) { Ok "Java $($java.Version) (major $($java.Major)) - $($java.Path)" }
        elseif ($java.Major -eq 8) { Warn "Java $($java.Version) found. lsFusion runs on 8, but Java 11+ is recommended." }
        else { Warn "Java $($java.Version) found - version could not be confirmed as 8+." }
    } else {
        Bad "Java not found. Install a JDK 11+ (e.g. Temurin/OpenJDK) and re-run check."
    }

    Write-Host ""
    $psqlPath = Find-Psql
    if ($psqlPath) {
        $onPath = [bool](Get-Command psql -ErrorAction SilentlyContinue)
        $how = if ($onPath) { "" } else { " (not on PATH - located next to the PostgreSQL service/install; used automatically)" }
        Ok "psql found - $psqlPath$how"
        Info "Used to pre-create the database and to verify the server's actual DB binding after start."
    } else {
        Warn "psql not found (PATH, PostgreSQL service dir, standard install dirs) - the DB is still created by lsFusion itself, but the post-start database-binding verification will be skipped."
    }
    $svc = Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "postgres*" -or $_.DisplayName -like "*postgreSQL*" }
    if ($svc) {
        foreach ($s in $svc) {
            if ($s.Status -eq "Running") { Ok "PostgreSQL service '$($s.Name)' is running." }
            else { Warn "PostgreSQL service '$($s.Name)' exists but is '$($s.Status)'. Start it before running the server." }
        }
    }
    if (Test-PortOpen 5432) { Ok "A server is listening on PostgreSQL port 5432." }
    else { Bad "Nothing is listening on port 5432. PostgreSQL must be installed and running." }

    Write-Host ""
    $py = Find-Python
    if ($py) {
        Ok "Python for Playwright verification - $py"
        if (Test-PlaywrightInstalled $py) { Ok "Playwright is installed (Chromium bundled by Playwright)." }
        else { Info "Playwright will be installed on the first 'verify' run (~120 MB)." }
    } else {
        Warn "Python 3 not found - install Python to use the 'verify' command (it drives Playwright)."
    }

    Write-Host ""
    $git = Find-Git
    if ($git) { Ok "git found - $git (used by 'clone' to fetch existing projects)." }
    else { Info "git not on PATH - only needed for the 'clone' command. Install Git to clone an existing lsFusion repo." }

    Write-Host ""
    $mvn = Find-Maven
    if ($mvn) { Ok "Maven found - $mvn (used for projects with pom.xml; skips server jar download)." }
    else { Info "Maven not found (PATH, MAVEN_HOME, M2_HOME) - only needed for Maven-based existing projects (pom.xml). The skill falls back to the downloaded server jar without it." }

    Write-Host ""
    $cfg = Load-Config
    if ($cfg) {
        Ok "Project is set up (lsFusion $($cfg.version), config in .lsfusion-dev/)."
        Show-LocaleAdvice $cfg
        if ((Test-MavenProject $ProjectDir) -and (Find-Maven)) {
            Ok "Maven project: lsfusion-server comes from Maven dependencies (no local jar needed)."
        } else {
            $jar = Join-Path $StateDir "lsfusion-server-$($cfg.version).jar"
            if (Test-Path $jar) { Ok "Server jar present." } else { Warn "Server jar missing - run setup again." }
        }
    } else {
        Info "Project not set up yet. Next step: lsfdev.ps1 setup -AppId <short id> -DbPassword <password>"
    }
    if ($script:StableShimPath) {
        Write-Host ""
        Ok "Stable CLI path (survives plugin updates - remember THIS one, never the versioned plugin-cache path): $script:StableShimPath"
    }
}

function Cmd-Setup {
    Head "Setup"
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

    $isExistingProject = Test-ExistingProject $ProjectDir
    if ($isExistingProject) {
        Info "Detected an existing lsFusion project (pom.xml / src/main/lsfusion / lsfusion.properties)."
        Info "The project's own lsfusion.properties stays in charge; settings.properties will only carry install-specific overrides."
    }

    $existing = Load-Config
    function Pick($key, $param, $fallback) {
        if ($ScriptBound.ContainsKey($param)) { return (Get-Variable $param -ValueOnly) }
        if ($existing -and ($existing.PSObject.Properties.Name -contains $key)) { return $existing.$key }
        return $fallback
    }
    $tomcatVer = Resolve-TomcatVersion
    $requestedVersion = (Pick "version" "Version" "7")
    # Maven projects pin the platform version in pom.xml, and Maven resolves the
    # server jar from it. The web-client war (which the skill downloads, not
    # Maven) MUST match, or a -Version default of '7' would ship a
    # mismatched client against the pom's server. So unless the user explicitly
    # passed -Version, follow the pom.
    $pomVersion = $null
    if (Test-MavenProject $ProjectDir) { $pomVersion = Get-PomPlatformVersion $ProjectDir }
    if ($pomVersion) {
        if ($ScriptBound.ContainsKey("Version")) {
            $resolvedReq = Resolve-Version $requestedVersion
            if ($resolvedReq -ne $pomVersion) {
                Warn "pom.xml pins platform $pomVersion, but -Version '$requestedVersion' resolves to $resolvedReq."
                Warn "Using $resolvedReq for the web client; the server still comes from pom.xml ($pomVersion). They should match - pass -Version $pomVersion."
            }
        } else {
            if ($requestedVersion -ne $pomVersion) {
                Info "Maven project: taking platform version $pomVersion from pom.xml (web client will match the server)."
            }
            $requestedVersion = $pomVersion
        }
    }
    $resolvedVersion = Resolve-Version $requestedVersion
    if ($resolvedVersion -ne $requestedVersion) {
        Info "Version: $resolvedVersion (resolved from '$requestedVersion')."
    }
    $cfg = [pscustomobject]@{
        version       = $resolvedVersion
        tomcatVersion = $tomcatVer
        dbServer      = (Pick "dbServer" "DbServer" "localhost")
        dbName        = (Pick "dbName" "DbName" "")
        dbUser        = (Pick "dbUser" "DbUser" "postgres")
        dbPassword    = (Pick "dbPassword" "DbPassword" "")
        adminUser     = (Pick "adminUser" "AdminUser" "admin")
        adminPassword = (Pick "adminPassword" "AdminPassword" "")
        # Persisted devmode state (default ON). -NoDevMode is a switch with
        # inverted sense, so Pick cannot map it directly.
        devMode       = $(if ($ScriptBound.ContainsKey("NoDevMode")) { -not [bool]$NoDevMode }
                          elseif ($existing -and ($existing.PSObject.Properties.Name -contains "devMode")) { [bool]$existing.devMode }
                          else { $true })
        topModule     = (Pick "topModule" "TopModule" "")
        jvmArgs       = (Pick "jvmArgs" "JvmArgs" "")
        tomcatOpts    = (Pick "tomcatOpts" "TomcatOpts" "")
        rmiPort       = (Pick "rmiPort" "RmiPort" 7652)
        httpPort      = (Pick "httpPort" "HttpPort" 7651)
        webSocketPort = (Pick "webSocketPort" "WebSocketPort" 8887)
        webPort       = (Pick "webPort" "WebPort" 8080)
        shutdownPort  = (Pick "shutdownPort" "ShutdownPort" 8005)
    }
    if (-not $cfg.devMode) {
        $devNote = if ($ScriptBound.ContainsKey("NoDevMode")) { "persisted" } else { "kept from config" }
        Info "Dev mode OFF ($devNote): the server will enforce real authentication - login form in the web UI, credentialed Action API (default account: admin, empty password). Re-enable with: setup -NoDevMode:`$false"
    } elseif ($ScriptBound.ContainsKey("NoDevMode")) {
        Info "Dev mode ON (persisted)."
    }
    # --- App id resolution: db.name IS the app id -------------------------------
    # One short identifier, chosen when the application is created, covers both:
    # it is the PostgreSQL database name (db.name) AND the web context path (the
    # client war is deployed as <db.name>.war, so the UI lives at
    # http://localhost:<webPort>/<db.name>/). There is no separate key to keep in
    # sync: the context is derived from db.name wherever it is needed.
    # -AppId is the validated way to pick it; -DbName is the unrestricted expert
    # override (any name PostgreSQL accepts - if it is not context-safe, the war
    # simply deploys at the context root instead, see Test-ContextSafe).
    $dbExplicit = $ScriptBound.ContainsKey("DbName")
    if ($ScriptBound.ContainsKey("AppId")) {
        $aid = "$AppId".Trim().ToLowerInvariant()
        if ($aid -notmatch '^[a-z][a-z0-9_]{0,29}$') {
            throw "Invalid app id '$aid': 1-30 chars, a lowercase letter first, then only [a-z0-9_] - it names the PostgreSQL database and the web context path."
        }
        if ($aid -in @('postgres', 'template0', 'template1', 'root', 'docs', 'examples', 'manager')) {
            throw "App id '$aid' is reserved (PostgreSQL system database or stock Tomcat webapp) - pick another."
        }
        if ($dbExplicit -and ($cfg.dbName -ne $aid)) {
            throw "-AppId '$aid' and -DbName '$($cfg.dbName)' differ - the app id IS the database name; pass just one of them."
        }
        $persisted = Read-SettingsString "db.name"
        if ($persisted -and ($persisted -ne $aid)) {
            Info "App id changed: '$persisted' -> '$aid'. This repoints BOTH the database and the web context; data in '$persisted' is kept but no longer used - pass -DbName '$persisted' instead if you only meant to keep the old database."
        }
        $cfg.dbName = $aid
        $dbExplicit = $true
    }
    # Derived fallback for a genuinely fresh project (nothing persisted, nothing
    # passed): short folder-leaf + path-hash id - see New-AppId. A name already
    # persisted in settings.properties still wins (resolved just below).
    if (-not $cfg.dbName) {
        $cfg.dbName = New-AppId $ProjectDir
        Info "App id (database + web context): '$($cfg.dbName)' - derived from the folder name; pass -AppId <short id> to choose your own."
    }
    # --- Authoritative db.name resolution (before the first Save-Config) -------
    # db.name has NO safe implicit default: a missing db.name sends the server to
    # the shared platform-default database ("lsfusion"), silently orphaning this
    # project's data. The file the server actually reads is conf/settings.properties
    # (Spring `file:conf/settings.properties` in lsfusion.xml) in BOTH Maven and
    # non-Maven modes, with the project-root settings.properties as a
    # human-readable mirror. So settings.properties — NOT config.json, NOT the per-project
    # auto-name — is the source of truth. Resolve strongest-first: an explicit
    # -DbName, else the name already persisted in settings.properties (preserved
    # VERBATIM), else whatever Pick produced (config.json cache, or the
    # deterministic per-path default for a genuinely fresh project). Doing this
    # BEFORE Save-Config means config.json is never even briefly written with the
    # auto-name when a real name exists — including when .lsfusion-dev/ was wiped
    # (then Load-Config returned $null and Pick fell through to the auto-name).
    if (-not $dbExplicit) {
        $confDbName = Get-SettingsValue (Join-Path $ProjectDir "conf\settings.properties") "db.name"
        $rootDbName = Get-SettingsValue (Join-Path $ProjectDir "settings.properties") "db.name"
        $persistedDbName = if ("$confDbName".Trim()) { $confDbName } elseif ("$rootDbName".Trim()) { $rootDbName } else { $null }
        if ($persistedDbName -and ($persistedDbName -ne $cfg.dbName)) {
            Info "Preserving app id / db.name '$persistedDbName' from settings.properties (pass -AppId or -DbName to change it)."
            $cfg.dbName = $persistedDbName
        }
        # A repo-committed db.name (conf/settings.properties shipped in the clone,
        # before this checkout ever had its own .lsfusion-dev/config.json) makes
        # every clone share one database. Flag it once, the first time we see it -
        # but only when it really looks committed: no config.json yet, a
        # non-default name, and no matching project-root mirror (lsfdev keeps root
        # and conf in sync, so a corroborating root file means we manage it and
        # the config cache was merely wiped, not a fresh clone).
        $rootCorroborates = ("$rootDbName".Trim() -ne "") -and ("$rootDbName".Trim() -eq "$confDbName".Trim())
        if ("$confDbName".Trim() -and (-not $existing) -and ($confDbName -ne (New-DbName $ProjectDir)) -and
            ($confDbName -ne (New-AppId $ProjectDir)) -and (-not $rootCorroborates)) {
            Warn "Project ships conf/settings.properties with db.name '$confDbName' - every clone of this repo shares that database. Pass 'setup -AppId <unique> -Force' if this instance needs its own DB."
        }
    }
    # When every port is still at its default, none was passed explicitly, and
    # a default is already taken by a foreign process (typical: a second agent
    # session on the same box), derive a deterministic per-project port set
    # from the same path hash that seeds the derived app id. Hash-derived ports land
    # parallel sessions on disjoint values instead of having every agent walk
    # the same "default+10" ladder and collide again.
    $portFlagsPassed = @("RmiPort", "HttpPort", "WebSocketPort", "WebPort", "ShutdownPort") |
        Where-Object { $ScriptBound.ContainsKey($_) }
    $portsAtDefault = ($cfg.rmiPort -eq 7652 -and $cfg.httpPort -eq 7651 -and $cfg.webSocketPort -eq 8887 -and
                       $cfg.webPort -eq 8080 -and $cfg.shutdownPort -eq 8005)
    if (-not $portFlagsPassed -and $portsAtDefault) {
        $ownPids = Get-OwnPids
        $defaultPorts = if ($NoWeb) { @(7652, 7651, 8887) } else { @(7652, 7651, 8887, 8080, 8005) }
        $busyDefaults = @($defaultPorts | Where-Object { Test-PortBusyForeign $_ $ownPids })
        if ($busyDefaults.Count) {
            $md5 = [System.Security.Cryptography.MD5]::Create()
            $hashBytes = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($ProjectDir.ToLower()))
            $md5.Dispose()
            $seed = [Math]::Abs([BitConverter]::ToInt32($hashBytes, 0))
            $derived = $false
            for ($i = 0; $i -lt 100 -and -not $derived; $i++) {
                # base in 20000..39990, step 10 - far from the well-known defaults
                $base = 20000 + (((($seed % 2000) + $i) * 10) % 20000)
                # NB: parentheses are load-bearing - PS's comma binds tighter
                # than '+', so @($base + 2, ...) would parse as int + array.
                $cand = @(($base + 2), ($base + 1), ($base + 7), $base, ($base + 5))   # rmi, http, ws, web, shutdown
                if (-not @($cand | Where-Object { Test-PortBusyForeign $_ $ownPids })) {
                    $cfg.rmiPort = $base + 2; $cfg.httpPort = $base + 1; $cfg.webSocketPort = $base + 7
                    $cfg.webPort = $base; $cfg.shutdownPort = $base + 5
                    $derived = $true
                }
            }
            if ($derived) {
                Info "Default port(s) $($busyDefaults -join ', ') are taken by another process - derived this project's ports from its path hash:"
                Info "  RMI $($cfg.rmiPort), Action API $($cfg.httpPort), WebSocket $($cfg.webSocketPort), web $($cfg.webPort), Tomcat shutdown $($cfg.shutdownPort)."
                Info "  (Deterministic for this path; pass -RmiPort/-HttpPort/... to choose your own.)"
            } else {
                Warn "Default port(s) busy and no free derived set found - pass explicit ports via setup flags."
            }
        }
    }
    Save-Config $cfg
    Ok "Config written (lsFusion $($cfg.version), Tomcat $($cfg.tomcatVersion))."
    Show-LocaleAdvice $cfg

    # Port preflight up front - BEFORE the ~400 MB of downloads - so a conflict
    # is reported immediately instead of after a long fetch. Covers every port
    # this install will bind, not just the web port; our own running instances
    # are excluded so a re-setup over a live server isn't a false positive.
    $preflight = @(
        @{ Name = "RMI (app server)";   Port = $cfg.rmiPort;       Flag = "-RmiPort" },
        @{ Name = "Action API";         Port = $cfg.httpPort;      Flag = "-HttpPort" },
        # The platform unconditionally binds a WebSocket server too (webSocket.port,
        # default 8887). A second instance on the same box hits BindException there
        # unless this port is shifted as well - it is the easy one to forget.
        @{ Name = "WebSocket (app server)"; Port = $cfg.webSocketPort; Flag = "-WebSocketPort" }
    )
    if (-not $NoWeb) {
        $preflight += @{ Name = "Tomcat HTTP (web)"; Port = $cfg.webPort;      Flag = "-WebPort" }
        $preflight += @{ Name = "Tomcat shutdown";   Port = $cfg.shutdownPort; Flag = "-ShutdownPort" }
    }
    Test-PortPreflight $preflight | Out-Null

    # When the platform version changes, drop the init marker so the next
    # start is a full one (fresh stats recalculation and Reflection sync for
    # the new platform's module set), and clear stale server jars to save disk.
    $platformVersionChanged = ($existing -and $existing.version -and ($existing.version -ne $cfg.version))
    if ($platformVersionChanged) {
        $marker = Join-Path $StateDir "server-initialized.flag"
        if (Test-Path $marker) {
            Remove-Item $marker -Force -ErrorAction SilentlyContinue
            Info "Version changed ($($existing.version) -> $($cfg.version)) - next start will be a full one (fresh stats + Reflection sync)."
        }
    }
    Get-ChildItem $StateDir -Filter "lsfusion-server-*.jar" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne "lsfusion-server-$($cfg.version).jar" } |
        ForEach-Object {
            Remove-Item $_.FullName -Force
            Info "Removed stale jar: $($_.Name)"
        }

    # --- server jar (skipped for Maven projects: Maven resolves it itself) ---
    $mavenAvailable = (Test-MavenProject $ProjectDir) -and (Find-Maven)
    if ($mavenAvailable) {
        Info "Maven project + Maven found: skipping server jar download. 'start-server' will use the Maven-resolved classpath (lsfusion-server comes from pom.xml)."
        # Clean up any leftover jar from earlier non-Maven setups - saves ~150 MB.
        Remove-Item (Join-Path $StateDir "lsfusion-server-*.jar") -Force -ErrorAction SilentlyContinue
    } else {
        # Version-driven only. The jar filename carries the version and the
        # stale-jar cleanup above removes other versions, so a missing jar means
        # "this version isn't fetched yet" — a fresh setup or a version bump.
        # -Force regenerates config/settings but does NOT re-download a jar that
        # is already the right version (delete the file to force a refetch).
        $jar = Join-Path $StateDir "lsfusion-server-$($cfg.version).jar"
        if (Test-Path $jar) { Ok "Server jar already present (lsFusion $($cfg.version))." }
        else { Invoke-Download "$DownloadBase/lsfusion-server-$($cfg.version).jar" $jar; Ok "Server jar downloaded." }
    }

    # --- Tomcat + client war ---
    if (-not $NoWeb) {
        # Drop any leftover war download - the war only needs to exist as
        # Tomcat's deployed <app id>.war; a second ~250 MB copy is pure
        # waste.
        Remove-Item (Join-Path $StateDir "lsfusion-client-*.war") -Force -ErrorAction SilentlyContinue

        $tomcatHome = Join-Path $StateDir "tomcat"
        $webapps    = Join-Path $tomcatHome "webapps"
        # The war is deployed under the app id (= db.name), so Tomcat serves
        # the UI at the /<db.name> context path. A db.name that is not a valid
        # context name (expert -DbName choices are unrestricted) falls back to
        # the context root (deployed as ROOT.war).
        $ctxName = $cfg.dbName
        if (-not (Test-ContextSafe $ctxName)) {
            Warn "db.name '$ctxName' is not usable as a Tomcat context/war name - deploying the web client at the context root (/) instead."
            $ctxName = "ROOT"
        }
        $ctxDisplay = if ($ctxName -eq "ROOT") { "/" } else { "/$ctxName" }
        $warName    = "$ctxName.war"
        $warPath    = Join-Path $webapps $warName

        # Re-download is version-driven, NOT -Force-driven:
        #  - Tomcat (the servlet container) is independent of the lsFusion
        #    version — a new client war runs fine on the already-installed
        #    Tomcat — so we fetch it ONLY when it is missing. To move to a
        #    different Tomcat build, delete .lsfusion-dev/tomcat and re-run setup.
        #  - the client war IS versioned with the platform, so we refetch it only
        #    when the platform version changed or the war is absent (a rename
        #    from a previous deployment name counts as present - see below), or
        #    when -RefreshWar explicitly asks for the current build of the SAME
        #    version: the escape hatch for -SNAPSHOT war<->server build drift
        #    (Maven updates the server, the war stays - see
        #    Test-WarServerBuildDrift).
        $needTomcat = -not (Test-Path (Join-Path $tomcatHome "bin\bootstrap.jar"))
        # Any *.war in webapps under another name is a previous lsfdev
        # deployment (stock Tomcat ships only exploded dirs, never wars): an
        # old ROOT.war, or a deployment under a previous app id.
        $staleWarsPre = @()
        if (Test-Path $webapps) {
            $staleWarsPre = @(Get-ChildItem $webapps -Filter *.war -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne $warName })
        }

        # Replacing Tomcat's files, the war, or the exploded app while Tomcat
        # is running fails ("bootstrap.jar is used by another process", or the
        # locked exploded directory). Stop a running Tomcat first whenever we
        # are about to touch any of them.
        if ($needTomcat -or $staleWarsPre -or (-not (Test-Path $warPath)) -or $platformVersionChanged -or $RefreshWar) {
            Stop-Tracked $TomcatPid @($cfg.webPort) "Running Tomcat (stopping before update)"
        }

        if ($needTomcat) {
            $zip = Join-Path $StateDir "tomcat.zip"
            $tv = $cfg.tomcatVersion
            try {
                Invoke-Download "https://dlcdn.apache.org/tomcat/tomcat-9/v$tv/bin/apache-tomcat-$tv.zip" $zip
            } catch {
                Warn "Primary mirror failed; trying the Apache archive."
                Invoke-Download "https://archive.apache.org/dist/tomcat/tomcat-9/v$tv/bin/apache-tomcat-$tv.zip" $zip
            }
            $tmp = Join-Path $StateDir "_tomcat_tmp"
            if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
            if (Test-Path $tomcatHome) { Remove-Item $tomcatHome -Recurse -Force }
            Expand-Archive -Path $zip -DestinationPath $tmp -Force
            $inner = Get-ChildItem $tmp -Directory | Select-Object -First 1
            Move-Item $inner.FullName $tomcatHome
            Remove-Item $tmp -Recurse -Force
            Remove-Item $zip -Force
            Ok "Tomcat $tv installed."
        } else {
            Ok "Tomcat already installed (kept - independent of the lsFusion version)."
        }

        # Migrate deployments under any other name: it is the same ~250 MB
        # client war, so rename it to <db.name>.war instead of re-downloading,
        # and drop the old exploded dir + per-context descriptor. Recomputed
        # after the Tomcat install (a reinstall wipes webapps/).
        $staleWars = @()
        if (Test-Path $webapps) {
            $staleWars = @(Get-ChildItem $webapps -Filter *.war -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne $warName })
        }
        $deferredStaleWars = @()
        foreach ($sw in $staleWars) {
            $oldCtx = [IO.Path]::GetFileNameWithoutExtension($sw.Name)
            # Under a pure -RefreshWar the old-name war is the only deployable
            # copy until the refresh download has SUCCEEDED - a rename/AppId
            # switch combined with -RefreshWar must not consume it up front
            # (a failed download would leave the old context's settings
            # pointing at a war that no longer exists under that name). Defer
            # the cleanup to just after the successful deploy below.
            if ($RefreshWar -and (-not $platformVersionChanged)) {
                $deferredStaleWars += $sw
                continue
            }
            if ((-not $platformVersionChanged) -and (-not (Test-Path $warPath))) {
                Move-Item $sw.FullName $warPath -Force
                Info "Redeployed $($sw.Name) as $warName (same war, new web context $ctxDisplay)."
            } else {
                Remove-Item $sw.FullName -Force
            }
            Remove-Item (Join-Path $webapps $oldCtx) -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item (Join-Path $tomcatHome "conf\Catalina\localhost\$oldCtx.xml") -Force -ErrorAction SilentlyContinue
        }
        $needWar = (-not (Test-Path $warPath)) -or $platformVersionChanged -or $RefreshWar

        # Deploy the client war as <db.name>.war. The ~250 MB war is downloaded
        # to a temp file and *moved* into place, so a separate copy is never kept.
        if ($needWar) {
            $warTmp = Join-Path $StateDir "lsfusion-client-download.war"
            Invoke-Download "$DownloadBase/lsfusion-client-$($cfg.version).war" $warTmp
            Remove-Item (Join-Path $webapps $ctxName) -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item $warPath -Force -ErrorAction SilentlyContinue
            Move-Item $warTmp $warPath -Force
            Ok "Web client war deployed as $warName - web context $ctxDisplay (lsFusion $($cfg.version))."
            # The refresh succeeded - now the deferred stale deployments are
            # safe to drop (see the -RefreshWar deferral above).
            foreach ($sw in $deferredStaleWars) {
                $oldCtx = [IO.Path]::GetFileNameWithoutExtension($sw.Name)
                Remove-Item $sw.FullName -Force -ErrorAction SilentlyContinue
                Remove-Item (Join-Path $webapps $oldCtx) -Recurse -Force -ErrorAction SilentlyContinue
                Remove-Item (Join-Path $tomcatHome "conf\Catalina\localhost\$oldCtx.xml") -Force -ErrorAction SilentlyContinue
            }
            # Immediate verdict on -SNAPSHOT build drift (silent when aligned or
            # when the server jar is not resolvable yet - Maven mode before the
            # first start-server). A -RefreshWar that still warns here means the
            # SERVER side is the stale one; the warning names the remedy for
            # the jar's actual source (mvn -U vs delete + re-setup).
            Test-WarServerBuildDrift $cfg
        } else {
            Ok "Web client war up to date ($warName, web context $ctxDisplay, lsFusion $($cfg.version)) - not re-downloading."
            Test-WarServerBuildDrift $cfg
        }

        $rootDir = Join-Path $webapps "ROOT"
        if ($ctxName -eq "ROOT") {
            # The app itself owns the context root. A leftover redirect stub
            # from an earlier /<id> deployment (index.html, no WEB-INF) would
            # stop Tomcat from expanding ROOT.war - clear it.
            if ((Test-Path (Join-Path $rootDir "index.html")) -and -not (Test-Path (Join-Path $rootDir "WEB-INF"))) {
                Remove-Item $rootDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        } else {
            # Keep the context root useful: replace Tomcat's stock welcome app
            # (or a leftover exploded ROOT) with a one-line redirect to the app
            # context, so http://localhost:<webPort>/ still lands in the app.
            if (Test-Path (Join-Path $rootDir "index.jsp")) {   # stock Tomcat welcome app
                Remove-Item $rootDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            New-Item -ItemType Directory -Force -Path $rootDir | Out-Null
            $redirect = '<!DOCTYPE html><html><head><meta charset="utf-8"><meta http-equiv="refresh" content="0;url=/' + $ctxName + '/"><title>lsFusion</title></head>' +
                        '<body><a href="/' + $ctxName + '/">/' + $ctxName + '/</a></body></html>'
            Set-Content -Path (Join-Path $rootDir "index.html") -Value $redirect -Encoding UTF8
        }

        Patch-TomcatPorts $tomcatHome $cfg.webPort $cfg.shutdownPort
    }

    # --- settings.properties ---
    if ($mavenAvailable) {
        # In Maven mode start-server launches the JVM with cwd = project root,
        # which reads conf/settings.properties. The project-root settings.properties
        # is NOT on the Maven classpath and would be silently ignored - so install
        # overrides (db.password etc.) MUST land in conf/, not the root file.
        # Merge into whatever the repo already commits there, preserving its keys.
        $confDir = Join-Path $ProjectDir "conf"
        New-Item -ItemType Directory -Force -Path $confDir | Out-Null
        $confSettings = Join-Path $confDir "settings.properties"
        Apply-SettingsOverride $confSettings "db.password" $cfg.dbPassword ($ScriptBound.ContainsKey("DbPassword")) | Out-Null
        Apply-SettingsOverride $confSettings "db.user"     $cfg.dbUser     ($ScriptBound.ContainsKey("DbUser"))     | Out-Null
        Apply-SettingsOverride $confSettings "db.server"   $cfg.dbServer   ($ScriptBound.ContainsKey("DbServer"))   | Out-Null
        # db.name is resolved authoritatively (settings.properties first) before
        # the config was saved, so $cfg.dbName already holds the value to persist;
        # Apply-SettingsOverride leaves an existing conf/ db.name untouched and
        # fills it in only when absent (a fresh project / migration from the root
        # mirror). An explicit -DbName overwrites it.
        Apply-SettingsOverride $confSettings "db.name"     $cfg.dbName     $dbExplicit                              | Out-Null
        # Ports: written when explicitly passed OR when non-default (the
        # hash-derived set from the busy-defaults fallback must persist here
        # too - the server reads ports from this file). Defaults stay implicit.
        if ($ScriptBound.ContainsKey("RmiPort")       -or $cfg.rmiPort       -ne 7652) { Apply-SettingsOverride $confSettings "rmi.port"       $cfg.rmiPort       $true | Out-Null }
        if ($ScriptBound.ContainsKey("HttpPort")      -or $cfg.httpPort      -ne 7651) { Apply-SettingsOverride $confSettings "http.port"      $cfg.httpPort      $true | Out-Null }
        if ($ScriptBound.ContainsKey("WebSocketPort") -or $cfg.webSocketPort -ne 8887) { Apply-SettingsOverride $confSettings "webSocket.port" $cfg.webSocketPort $true | Out-Null }
        # A stale project-root settings.properties is dead weight in Maven
        # mode (never read) and only confuses - drop it, but only if we
        # generated it (carries our marker); never touch a hand-written root file.
        $rootSettings = Join-Path $ProjectDir "settings.properties"
        if ((Test-Path $rootSettings) -and ((Get-Content $rootSettings -Raw -Encoding UTF8) -match 'generated by lsfdev\.ps1')) {
            Remove-Item $rootSettings -Force -ErrorAction SilentlyContinue
            Info "Removed stale project-root settings.properties (ignored in Maven mode)."
        }
        Ok "conf/settings.properties updated (Maven project - this is the file the server reads)."
    } else {
    # Non-Maven layout. The file the server reads at RUNTIME is still
    # conf/settings.properties (Spring `file:conf/settings.properties`, relative
    # to the JVM cwd = project root); the project-root settings.properties is a
    # human-readable MIRROR. We keep the mirror
    # in sync here and assert the authoritative conf/ copy further below. db.name
    # was already resolved authoritatively (settings.properties first) before the
    # config was saved, so $cfg.dbName is the value to persist - written
    # UNCONDITIONALLY (it has no safe default).
    $settings = Join-Path $ProjectDir "settings.properties"
    if ((Test-Path $settings) -and -not $Force) {
        # Keep the mirror's comments / extra keys, but surgically apply the
        # resolved db.name plus any db.* the caller passed explicitly. This is
        # what stops a plain re-setup from dropping db.name AND makes
        # `setup -DbName <x>` (without -Force) update the file too, instead of
        # silently changing only config.json (the two must never drift apart).
        Set-SettingsProperty $settings "db.name" $cfg.dbName
        if ($ScriptBound.ContainsKey("DbServer"))      { Set-SettingsProperty $settings "db.server"      $cfg.dbServer }
        if ($ScriptBound.ContainsKey("DbUser"))        { Set-SettingsProperty $settings "db.user"        $cfg.dbUser }
        if ($ScriptBound.ContainsKey("DbPassword"))    { Set-SettingsProperty $settings "db.password"    $cfg.dbPassword }
        if ($ScriptBound.ContainsKey("RmiPort"))       { Set-SettingsProperty $settings "rmi.port"       $cfg.rmiPort }
        if ($ScriptBound.ContainsKey("HttpPort"))      { Set-SettingsProperty $settings "http.port"      $cfg.httpPort }
        if ($ScriptBound.ContainsKey("WebSocketPort")) { Set-SettingsProperty $settings "webSocket.port" $cfg.webSocketPort }
        Ok "settings.properties present - db.name (and any explicitly passed db.* / ports) updated; use -Force to regenerate the whole file."
    } elseif ($isExistingProject) {
        # Minimal overrides only: the project's own lsfusion.properties drives
        # topModule, namespaces, etc. We inject install-specific database
        # credentials - including db.name UNCONDITIONALLY (see the resolver
        # above): omitting it is what repointed the server at the default DB.
        $lines = @(
            "# lsFusion install-specific overrides - generated by lsfdev.ps1.",
            "# The project's own lsfusion.properties is loaded first; only put",
            "# install-specific settings (DB credentials, port overrides) here.",
            "db.password = $($cfg.dbPassword)",
            "db.name = $($cfg.dbName)"
        )
        if ($ScriptBound.ContainsKey("DbUser")   -or $cfg.dbUser   -ne "postgres")  { $lines += "db.user = $($cfg.dbUser)" }
        if ($ScriptBound.ContainsKey("DbServer") -or $cfg.dbServer -ne "localhost") { $lines += "db.server = $($cfg.dbServer)" }
        # Ports live here too (same scheme as db.*): only emitted when non-default.
        if ($ScriptBound.ContainsKey("RmiPort")  -or $cfg.rmiPort  -ne 7652) { $lines += "rmi.port = $($cfg.rmiPort)" }
        if ($ScriptBound.ContainsKey("HttpPort") -or $cfg.httpPort -ne 7651) { $lines += "http.port = $($cfg.httpPort)" }
        if ($ScriptBound.ContainsKey("WebSocketPort") -or $cfg.webSocketPort -ne 8887) { $lines += "webSocket.port = $($cfg.webSocketPort)" }
        if ($ScriptBound.ContainsKey("TopModule") -and $cfg.topModule) { $lines += "logics.topModule = $($cfg.topModule)" }
        Write-PropertiesFile $settings $lines
        Ok "settings.properties written (minimal - existing project)."
    } else {
        $topLine = ""
        if ($cfg.topModule) { $topLine = "logics.topModule = $($cfg.topModule)`r`n" }
        # Non-default ports go in settings.properties (server reads them natively,
        # independent of how it is launched) — see the rmi.port / http.port /
        # webSocket.port note in SKILL.md. Default ports (7652 / 7651 / 8887)
        # are left implicit.
        $portLines = ""
        if ($cfg.rmiPort  -ne 7652) { $portLines += "rmi.port = $($cfg.rmiPort)`r`n" }
        if ($cfg.httpPort -ne 7651) { $portLines += "http.port = $($cfg.httpPort)`r`n" }
        if ($cfg.webSocketPort -ne 8887) { $portLines += "webSocket.port = $($cfg.webSocketPort)`r`n" }
        $content = @"
# lsFusion application server settings - generated by lsfdev.ps1
# This is a mirror; the server reads conf/settings.properties at runtime. Edit
# either (setup and start keep conf/ authoritative and in sync with this file).
db.server = $($cfg.dbServer)
db.name = $($cfg.dbName)
db.user = $($cfg.dbUser)
db.password = $($cfg.dbPassword)
$portLines$topLine
"@
        Write-PropertiesFile $settings @($content -split "`r?`n")
        Ok "settings.properties written."
    }

    # conf/settings.properties is the file the server actually reads at runtime,
    # so make it authoritative here regardless of -Force: surgically assert the
    # resolved db.name (unconditional - no safe default) plus the db.* / ports in
    # effect, preserving any other keys the user added. This is the other half of
    # the `setup -DbName <x>` fix - without it, only config.json and the root
    # mirror changed while the server kept reading the old conf/ db.name.
    $confDir = Join-Path $ProjectDir "conf"
    New-Item -ItemType Directory -Force -Path $confDir | Out-Null
    $confSettings = Join-Path $confDir "settings.properties"
    Set-SettingsProperty $confSettings "db.name" $cfg.dbName
    Apply-SettingsOverride $confSettings "db.password" $cfg.dbPassword ($ScriptBound.ContainsKey("DbPassword")) | Out-Null
    Apply-SettingsOverride $confSettings "db.user"     $cfg.dbUser     ($ScriptBound.ContainsKey("DbUser"))     | Out-Null
    Apply-SettingsOverride $confSettings "db.server"   $cfg.dbServer   ($ScriptBound.ContainsKey("DbServer"))   | Out-Null
    if ($ScriptBound.ContainsKey("RmiPort")       -or $cfg.rmiPort       -ne 7652) { Set-SettingsProperty $confSettings "rmi.port"       $cfg.rmiPort }
    if ($ScriptBound.ContainsKey("HttpPort")      -or $cfg.httpPort      -ne 7651) { Set-SettingsProperty $confSettings "http.port"      $cfg.httpPort }
    if ($ScriptBound.ContainsKey("WebSocketPort") -or $cfg.webSocketPort -ne 8887) { Set-SettingsProperty $confSettings "webSocket.port" $cfg.webSocketPort }
    Ok "conf/settings.properties updated (the file the server reads at runtime)."
    }

    # --- .gitignore ---
    $gi = Join-Path $ProjectDir ".gitignore"
    $giText = ""
    if (Test-Path $gi) { $giText = Get-Content $gi -Raw -Encoding UTF8 }
    if ($giText -notmatch '(?m)^\.lsfusion-dev/?\s*$') {
        Add-Content -Path $gi -Value ".lsfusion-dev/"
        Ok "Added .lsfusion-dev/ to .gitignore."
    }

    Ensure-Database $cfg
    Sync-InitMarker $cfg
    Write-Host ""
    if ($NoWeb) {
        Ok "App id / database '$($cfg.dbName)' (no web client: -NoWeb)."
    } else {
        Ok "App id '$($cfg.dbName)' - database '$($cfg.dbName)', web context $(Get-WebUrl $cfg)"
    }
    Ok "Setup complete. Put your .lsf modules in $ProjectDir, then run: lsfdev.ps1 start"
    if ($script:StableShimPath) {
        Ok "Stable CLI path (survives plugin updates - remember THIS one, never the versioned plugin-cache path): $script:StableShimPath"
    }
}

# --- shared launch plumbing (start-server + dryrun) -------------------------
# Detect HOW the server will be launched: Maven-resolved classpath (pom.xml +
# mvn on PATH) or the downloaded server jar. Fails fast when the jar is
# needed but missing, BEFORE any runtime state is touched.
function Resolve-LaunchMode($cfg) {
    $useMaven = $false
    $mvn = $null
    if (Test-MavenProject $ProjectDir) {
        $mvn = Find-Maven
        if ($mvn) {
            $useMaven = $true
            Info "Maven project detected; using Maven for dependencies and classpath."
        } else {
            Warn "pom.xml present but Maven not found (PATH, MAVEN_HOME, M2_HOME) - falling back to the downloaded server jar."
        }
    }
    $jar = $null
    if (-not $useMaven) {
        $jar = Join-Path $StateDir "lsfusion-server-$($cfg.version).jar"
        if (-not (Test-Path $jar)) { throw "Server jar missing. Run setup again." }
    }
    return [pscustomobject]@{ UseMaven = $useMaven; Mvn = $mvn; Jar = $jar }
}

# Make conf/settings.properties - the file the JVM actually reads (Spring
# `file:conf/settings.properties`, relative to the working dir) - exist and
# carry the resolved db.name before EVERY launch, not only at setup: db.name
# has no safe default (a missing key silently sends the server to the shared
# 'lsfusion' database), and the name may otherwise live only in
# config.json. Bootstrap the file from the root mirror
# first so its other keys (db.password etc.) survive. Idempotent when the
# file is already right (Load-Config read the file's own value back into
# $cfg), and the rewrite also re-encodes a BOM-damaged file that the JVM
# would otherwise mis-parse (see Write-PropertiesFile). Shared by
# start-server AND dryrun, so both launches read identical settings.
function Sync-ConfSettings($cfg) {
    # settings.properties can live at the project root (scaffolded / non-Maven
    # projects) OR in conf/ (Maven projects). Only warn when neither exists.
    if (-not (Test-Path (Join-Path $ProjectDir "settings.properties")) -and
        -not (Test-Path (Join-Path $ProjectDir "conf\settings.properties"))) {
        Warn "settings.properties not found (looked in project root and conf/) - re-run setup."
    }
    $confBootDir  = Join-Path $ProjectDir "conf"
    $confBoot     = Join-Path $confBootDir "settings.properties"
    $rootBoot     = Join-Path $ProjectDir "settings.properties"
    New-Item -ItemType Directory -Force -Path $confBootDir | Out-Null
    if (-not (Test-Path $confBoot) -and (Test-Path $rootBoot)) {
        Copy-Item -Path $rootBoot -Destination $confBoot -Force
    }
    Set-SettingsProperty $confBoot "db.name" $cfg.dbName
}

# Count only modules that will actually be on the classpath, mirroring the
# staging/classpath logic in Build-ServerClasspath: the Maven source roots
# when they exist, else loose top-level .lsf (flat-project fallback). A
# recursive scan over the whole project would also count Maven-staged copies
# in target/, scratch/seed scripts in .lsfusion-dev/, and stray files in
# unrelated subfolders - none of which load, making the number a misleading
# signal.
function Report-ProjectLsfFiles {
    $srcRoots = @(@("src\main\lsfusion", "src\main\resources") |
        ForEach-Object { Join-Path $ProjectDir $_ } | Where-Object { Test-Path $_ })
    if ($srcRoots.Count) {
        $lsf = @($srcRoots | ForEach-Object { Get-ChildItem $_ -Recurse -Filter *.lsf -ErrorAction SilentlyContinue })
        $lsfWhere = "under src/main"
    } else {
        $lsf = @(Get-ChildItem $ProjectDir -File -Filter *.lsf -ErrorAction SilentlyContinue)
        $lsfWhere = "at the project root"
    }
    if ($lsf.Count -eq 0) { Warn "No .lsf files found $lsfWhere - the server will start with system modules only." }
    else { Info "Found $($lsf.Count) .lsf file(s) to load ($lsfWhere)." }
    # Stray modules outside the loaded roots deserve a heads-up - a .lsf parked
    # in docs/, scripts/ or next to the sources will silently NOT load.
    $allLsf = @(Get-ChildItem $ProjectDir -Recurse -Filter *.lsf -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '\\(target|\.lsfusion-dev|\.git)\\' })
    $strayCount = $allLsf.Count - $lsf.Count
    if ($strayCount -gt 0) {
        $verb = if ($strayCount -eq 1) { "is" } else { "are" }
        Info "($strayCount more .lsf elsewhere in the project $verb NOT on the classpath and will not load.)"
    }
}

# Build the launch classpath for the mode picked by Resolve-LaunchMode.
# $stageRel is the staging directory (relative to the project root) used in
# the non-Maven mode: start-server stages into target\classes; dryrun stages
# into .lsfusion-dev\dryrun-classes so a validation run never wipes class
# files from under a RUNNING server (the wipe+restage window would break
# lazy classloading of INTERNAL Java action classes). In Maven mode both
# callers share 'mvn compile' - incremental, no wipe: the same thing an IDE
# build does under a running server.
function Build-ServerClasspath($cfg, $mode, $java, [string]$stageRel = "target\classes") {
    if ($mode.UseMaven) {
        # 'mvn compile' refreshes target/classes (Maven incremental, fast after
        # the first run). The dependency classpath is cached and only refreshed
        # when pom.xml changes - resolving deps is the slow part of Maven.
        $mvn = $mode.Mvn
        $pomFile = Join-Path $ProjectDir "pom.xml"
        $cpFile  = Join-Path $StateDir "maven-classpath.txt"
        Info "mvn -B -q -DskipTests compile (first run pulls deps; later runs are incremental)..."
        # Native stdout goes to the console explicitly (Out-Host): this
        # function's RETURN VALUE is the classpath string, and any uncaptured
        # pipeline output (a Maven warning, an annotation-processor note)
        # would silently prepend itself to it and corrupt the -cp argument.
        # Pre-refactor this code ran inside Cmd-StartServer, whose output
        # stream nobody consumed, so the leak was harmless there.
        & $mvn -B -q -DskipTests -f $pomFile compile | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "mvn compile failed (exit $LASTEXITCODE)." }
        $needResolve = (-not (Test-Path $cpFile)) -or ((Get-Item $pomFile).LastWriteTimeUtc -gt (Get-Item $cpFile).LastWriteTimeUtc)
        if ($needResolve) {
            Info "Resolving Maven dependency classpath..."
            & $mvn -B -q -f $pomFile dependency:build-classpath "-Dmdep.outputFile=$cpFile" "-Dmdep.includeScope=runtime" | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "mvn dependency:build-classpath failed (exit $LASTEXITCODE)." }
        } else {
            Info "Reusing cached Maven classpath (pom.xml unchanged)."
        }
        $mavenCp = (Get-Content $cpFile -Raw -Encoding UTF8).Trim()
        $depCount = (@($mavenCp -split ';' | Where-Object { $_.Trim() })).Count
        $cpParts = @("target\classes")
        foreach ($extra in @("src\main\resources", "src\main\lsfusion")) {
            if (Test-Path (Join-Path $ProjectDir $extra)) { $cpParts += $extra }
        }
        $cpParts += $mavenCp
        $cp = $cpParts -join ";"
        Info "Classpath: target\classes + sources + $depCount Maven dependencies."
        return $cp
    }

    # Build a Maven-style staging directory at $stageRel and put ONLY that
    # (plus the server jar) on the classpath. Mixing the project root with
    # src/main/lsfusion as classpath roots makes lsFusion discover the same
    # .lsf file via two different relative paths and reject the second
    # registration with "module 'X' has already been added".
    $jar = $mode.Jar
    $stageDir = Join-Path $ProjectDir $stageRel
    Remove-Item $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

    # The server reads conf/settings.properties at runtime (Spring
    # `file:conf/settings.properties` in lsfusion.xml, relative to the JVM
    # working directory = project root). That file is AUTHORITATIVE: a copy
    # is staged onto the classpath too, always sourced from conf/ - never
    # the reverse - so a stale root-mirror value can never resurrect over a
    # conf/ edit.
    $confSettings = Join-Path $ProjectDir "conf\settings.properties"
    if (Test-Path $confSettings) { Copy-Item -Path $confSettings -Destination $stageDir -Force }

    # Copy from the canonical Maven source roots first.
    $stagedFromMaven = $false
    foreach ($extra in @("src\main\resources", "src\main\lsfusion")) {
        $srcRoot = Join-Path $ProjectDir $extra
        if (Test-Path $srcRoot) {
            Copy-Item -Path (Join-Path $srcRoot '*') -Destination $stageDir -Recurse -Force -ErrorAction SilentlyContinue
            $stagedFromMaven = $true
        }
    }
    # Flat-project fallback: pick up loose .lsf and lsfusion.properties
    # files sitting at the project root.
    if (-not $stagedFromMaven) {
        $flatLsf  = @(Get-ChildItem $ProjectDir -File -Filter *.lsf -ErrorAction SilentlyContinue)
        $flatProp = @(Get-ChildItem $ProjectDir -File -Filter *.properties -ErrorAction SilentlyContinue |
                      Where-Object { $_.Name -ne 'settings.properties' })
        foreach ($f in @($flatLsf) + @($flatProp)) {
            Copy-Item -Path $f.FullName -Destination $stageDir -Force
        }
    }

    # Compile Java sources if present (rare, but lsFusion supports INTERNAL
    # bindings to Java action classes).
    $javaSrcRoot = Join-Path $ProjectDir "src\main\java"
    if (Test-Path $javaSrcRoot) {
        $javaFiles = @(Get-ChildItem $javaSrcRoot -Recurse -Filter *.java -ErrorAction SilentlyContinue)
        if ($javaFiles.Count -gt 0) {
            $javacExe = Join-Path (Split-Path $java.Path -Parent) "javac.exe"
            if (Test-Path $javacExe) {
                Info "Compiling $($javaFiles.Count) Java source(s) to $stageRel..."
                $javacArgs = @("-d", $stageDir, "-cp", $jar) + ($javaFiles | ForEach-Object { $_.FullName })
                & $javacExe @javacArgs | Out-Host
                if ($LASTEXITCODE -ne 0) { throw "javac failed (exit $LASTEXITCODE)." }
            } else {
                Warn "src\main\java present but javac not next to java.exe - Java sources not compiled."
            }
        }
    }

    $cp = "$stageRel;$jar"
    Info "Classpath: $stageRel (staged from src\main\* or project root) + server jar."
    return $cp
}

function Cmd-StartServer {
    Head "Start application server"
    $cfg = Get-ConfigOrFail
    $java = Find-Java
    if (-not $java) { throw "Java not found. Install a JDK 11+ first." }

    $mode = Resolve-LaunchMode $cfg

    # The database checks run while this project's own server (if any) is
    # still up - its connections are recognized as its own - so a refused
    # start changes nothing: nothing is stopped, the running server stays.
    Ensure-Database $cfg -ForStart
    if ($script:DbStartBlocked) {
        if ($TakeOverDb) {
            Warn "-TakeOverDb: starting on '$($cfg.dbName)' anyway - it becomes this project's database ($($script:DbBlockReasons -join '; '))."
        } else {
            # Refused BEFORE the JVM: the schema sync is what drops the other
            # project's tables, and a warning printed seconds before it
            # cannot be acted on.
            Bad "Not starting: database '$($cfg.dbName)' is not this project's alone - $($script:DbBlockReasons -join '; ')."
            Info "Starting would sync this project's logic into it and drop the other project's tables and data. Nothing was stopped: a running server of this project keeps running. Give this project its own database: setup -AppId <new id>, then start. Only if the other project is meant to give the database up (or it is this very project in a new folder), start with -TakeOverDb."
            exit 1
        }
    }
    Stop-Tracked $ServerPid @($cfg.rmiPort, $cfg.httpPort, $cfg.webSocketPort) "Previous application server"
    Sync-InitMarker $cfg

    Sync-ConfSettings $cfg
    Report-ProjectLsfFiles

    $cp = Build-ServerClasspath $cfg $mode $java

    # Development JVM options. devmode is ON by default; setup -NoDevMode
    # persists it OFF, and -NoDevMode on start/start-server/restart forces
    # it OFF for THIS run only (config untouched) - the acceptance-testing
    # switch: with devmode off the web client shows the real login form and
    # the Action API demands credentials. lightstart makes restarts much
    # faster; schema sync and business logic still run under it. What it
    # skips is the Reflection metadata sync and the user-side prefs reload
    # (runtime.md#lightstart), so it is dropped on the first launch (fresh
    # DB gets the full initial sync in one go) and whenever -FullStart is
    # passed (the fix when actions referenced by canonical name - scheduler
    # tasks etc. - were added since the last full start).
    $initMarker = Join-Path $StateDir "server-initialized.flag"
    $firstStart = -not (Test-Path $initMarker)
    $lightStart = (-not $firstStart) -and (-not $FullStart)
    $devMode = if ($ScriptBound.ContainsKey("NoDevMode")) { -not [bool]$NoDevMode }
               elseif ($cfg.PSObject.Properties.Name -contains 'devMode') { [bool]$cfg.devMode }
               else { $true }
    $devArgs = @("-Dlsfusion.server.devmode=$(if ($devMode) { 'true' } else { 'false' })",
                 # Whatever the devmode state, it is normal for a LOCAL
                 # schema to shift between runs (platform upgrades,
                 # REQUIRE-graph changes, edited CLASS / DATA properties).
                 # Let the sync drop now-unused modules, tables, and
                 # properties instead of refusing to start; production
                 # deployments override these in their own
                 # settings.properties.
                 "-Ddb.denyDropModules=false",
                 "-Ddb.denyDropTables=false",
                 "-Ddb.denyDropProperties=false")
    $devModeLabel = if ($devMode) { "Dev mode ON" }
                    else { "Dev mode OFF (auth enforced: login form + credentialed API)" }
    if (-not $devMode -and $ScriptBound.ContainsKey("NoDevMode") -and
        -not (($cfg.PSObject.Properties.Name -contains 'devMode') -and -not $cfg.devMode)) {
        $devModeLabel += " [this run only - persist with setup -NoDevMode]"
    }
    if ($lightStart) {
        Info "$devModeLabel, light start ON (fast restart)."
        $devArgs += "-Dlsfusion.server.lightstart=true"
    } else {
        $reason = if ($firstStart) { "first launch" } else { "-FullStart requested" }
        Info "$devModeLabel, light start OFF ($reason - full start incl. Reflection/prefs sync)."
    }
    # db.* ALSO go on the command line as -D system properties, mirroring the
    # values just resolved from settings.properties. The file stays the source
    # of truth between runs (Load-Config reads it back, and the pre-launch
    # block re-asserts db.name into it), so the two layers cannot drift - the
    # -D is a same-value duplicate. -D outranks every file layer, which makes
    # the server provably run against the database reported here even when a
    # settings file layer is unreadable or mis-parsed: a BOM'd first key, a
    # staging/classpath quirk, a platform resolution regression - the
    # real-world incident was data landing in the shared default DB while
    # ports from the SAME file applied fine. Values with whitespace cannot
    # survive Start-Process argument joining and stay file-only.
    $dbArgs = @()
    foreach ($pair in @(@("db.name", $cfg.dbName), @("db.server", $cfg.dbServer), @("db.user", $cfg.dbUser), @("db.password", $cfg.dbPassword))) {
        $v = "$($pair[1])"
        if ($v -and $v -match '^\S+$') { $dbArgs += "-D$($pair[0])=$v" }
    }
    # Ports keep coming from settings.properties ONLY (rmi.port / http.port /
    # webSocket.port - the server reads them natively): they have safe
    # defaults and no silent-fallback failure mode, so a -D duplicate would
    # only re-introduce the "ports live in two places" split for no gain.
    # Extra user JVM args (setup -JvmArgs "..."), e.g. -Duser.language=ru or a
    # bigger -Xmx. Appended AFTER the defaults so a user -Xmx (or an explicit
    # user -Ddb.*) wins - for duplicated JVM flags the last occurrence takes
    # effect.
    $extraJvm = @()
    if ($cfg.PSObject.Properties.Name -contains 'jvmArgs' -and $cfg.jvmArgs) {
        $extraJvm = @("$($cfg.jvmArgs)" -split '\s+' | Where-Object { $_ })
        Info "Extra JVM args: $($extraJvm -join ' ')"
    }
    # One-shot -JvmArgs on start/start-server/restart: appended AFTER the
    # persisted set for THIS run only - config.json is untouched (setup is
    # the persisting path). Lets you flip one flag without a setup+restart
    # round-trip.
    if ($ScriptBound.ContainsKey("JvmArgs")) {
        $oneShotJvm = @("$JvmArgs" -split '\s+' | Where-Object { $_ })
        if ($oneShotJvm.Count) {
            $extraJvm += $oneShotJvm
            Info "One-shot JVM args (this run only, not persisted): $($oneShotJvm -join ' ')"
        }
    }
    # Which copy of a web resource / .jrxml the running server reads, said
    # up front so nobody guesses: the server reads them from its classpath
    # (target\classes) and drops its in-memory copy whenever a file in a
    # classpath directory changes (every mode). In devmode it ALSO mirrors
    # file edits under src\main\resources and src\main\lsfusion (files with
    # an extension other than .lsf) into the build directory - but only
    # while at least one of those roots exists next to target\classes, the
    # layout Build-ServerClasspath stages; the flat fallback stages only
    # root .lsf / .properties, so a flat project has no web resources on
    # the classpath at all. A folder created after this start is not
    # watched in any mode (restart once). Devmode is judged like the JVM
    # does - by the LAST -Dlsfusion.server.devmode on the command line, so
    # a persisted or one-shot -JvmArgs value overrides $devMode here.
    $mirrorRoots = @(@("src\main\resources", "src\main\lsfusion") | Where-Object { Test-Path (Join-Path $ProjectDir $_) })
    $effectiveDevMode = $devMode
    foreach ($a in $extraJvm) {
        # java.exe's argv parser strips double quotes ("-Dx=y" and -Dx="y"
        # both reach the JVM as -Dx=y); a property NAME is case-sensitive in
        # Java, the VALUE is lowercased before its "true" test.
        $arg = "$a" -replace '"', ''
        if ($arg -cmatch '^-Dlsfusion\.server\.devmode(?:=(.*))?$') { $effectiveDevMode = ("$($Matches[1])" -eq 'true') }
    }
    if (-not $mirrorRoots.Count) {
        if ($mode.UseMaven) {
            # A Maven project may keep its modules in dependencies and hold
            # only src\main\web (compiled bundles) locally: mvn compile still
            # fills target\classes, so this is not the flat fallback.
            Info "Source mirroring OFF (neither src\main\resources nor src\main\lsfusion exists - nothing for the server to mirror): the classpath is what mvn compile built into target\classes - edit the staged copy (web resources live on the next page load, .jrxml on the next PRINT) or restart to rebuild (compiled src\main\web bundles included)."
        } else {
            Info "Source mirroring OFF (flat project - no src\main\resources or src\main\lsfusion: only root *.lsf / *.properties are staged, no web resources / .jrxml at all): move the whole project to the Maven layout (.lsf -> src\main\lsfusion, lsfusion.properties + web assets -> src\main\resources) and restart - creating either root switches the root-file fallback off."
        }
    } elseif (-not $effectiveDevMode) {
        $why = if ($devMode) { "devmode off via -Dlsfusion.server.devmode in the JVM args" } else { "devmode off" }
        $restage = if ($mode.UseMaven) { "a restart's incremental mvn compile keeps a staged file that is newer than its source and the copies of deleted/renamed sources - stop, mvn clean, start resets it" } else { "the next restart wipes and re-stages target\classes from source" }
        Info "Source mirroring OFF ($why): web resources / .jrxml are read from target\classes - edit the staged copy (web resources live on the next page load, .jrxml on the next PRINT; $restage) or restart. IMAGE icons (navigator / action / container, cached by the server) need a restart; login-page resources (onLoginInit) are cached by the web client while devmode is off - restart -Web refreshes them."
    } else {
        Info "Source mirroring ON: the server copies file edits under $($mirrorRoots -join ' / ') into target\classes (seconds) - web resources are live on the next page load, .jrxml on the next PRINT; a NEW folder, IMAGE icons (navigator / action / container, cached by the server) and compiled src\main\web sources (Maven web-compile bundles) need a restart."
    }
    Show-LocaleAdvice $cfg -Brief
    $jvmArgs = @() + (Add-Opens $java.Major) + $devArgs + $dbArgs + @(
        "-Xmx2g", "-Dfile.encoding=UTF-8") + $extraJvm + @(
        # Ownership marker for stop/restart: lets Stop-Tracked tell this
        # project's JVM apart from another session's server on the same ports.
        "-Dlsfdev.project=$ProjectDir",
        "-cp", $cp,
        "lsfusion.server.logics.BusinessLogicsBootstrap"
    )
    # Do NOT echo the full java command line: the classpath alone can be ~30 KB,
    # which bloats agent transcripts and tempts callers into piping start/restart
    # through filters (| tail, | Select-String) - and a piped invocation is what
    # gets a foreground start reclassified as a background task. Keep stdout
    # compact; the full command line goes to a file for debugging.
    $launchCmdFile = Join-Path $StateDir "launch-cmd.txt"
    "$($java.Path) $($jvmArgs -join ' ')" | Set-Content -Path $launchCmdFile -Encoding UTF8
    Info "Launching java ($(($cp -split ';').Count) classpath entries; full command line: $launchCmdFile)"
    Remove-Item $ServerOut, $ServerErr -ErrorAction SilentlyContinue
    # Record this project as the database's owner BEFORE the JVM touches it:
    # whatever happens to this start, the database is now this project's,
    # and another project pointed at it is told so by name. $false when the
    # database does not exist yet (psql probe failed - lsFusion creates it):
    # retried after a confirmed start below. A comment someone else put on
    # the database is never replaced: no record then, and the checks treat
    # the database as unrecorded (the init marker adopts it once started).
    $ownerRecorded = $script:DbOwnerIsSelf -or $script:DbForeignComment
    if ($script:DbForeignComment) {
        Info "Database '$($cfg.dbName)' carries a comment of its own - left as it is, so no owner record is written."
    } elseif (-not $ownerRecorded) { $ownerRecorded = [bool](Set-DbOwner $cfg) }
    # Detached from this shell's process tree (see Start-DetachedJvm): the
    # server must survive the tool call, a TaskStop and the CLI process.
    $proc = Start-DetachedJvm $java.Path $jvmArgs $ProjectDir $ServerOut $ServerErr $ServerPid "server"
    Info "PID $($proc.Id). Waiting up to $Timeout s for startup..."

    $deadline = (Get-Date).AddSeconds($Timeout)
    $verdict = "inconclusive"
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $log = (Read-FileText $ServerOut) + "`n" + (Read-FileText $ServerErr)
        if ($log -match "Server has successfully started") { $verdict = "started"; break }
        if ($proc.HasExited) { $verdict = "failed"; break }
    }

    # A JVM that LOGGED the success marker and then died (late port clash,
    # OOM, a crashing plugin) is a dead server, not a started one - re-check
    # liveness before trusting the marker.
    if ($verdict -eq "started" -and $proc.HasExited) { $verdict = "failed" }

    Write-Host ""
    $tailOut = Tail-Text (Read-FileText $ServerOut) $Lines
    $tailErr = Tail-Text (Read-FileText $ServerErr) 30
    $bind = $null
    if ($verdict -eq "started") {
        Ok "Application server started (RMI $($cfg.rmiPort), Action API $($cfg.httpPort), WebSocket $($cfg.webSocketPort))."
        # Trust, but verify: confirm which database this JVM is REALLY on.
        # settings.properties and the -Ddb.* launch args should make a mismatch
        # impossible - if one is reported anyway, treat it as stop-the-line.
        $bind = Test-DbBinding $cfg $proc.Id
        switch ($bind.state) {
            'ok'      { Ok "Database binding verified: this server is connected to '$($bind.detail)'." }
            'ok-weak' { Ok "Database binding: $($bind.detail)." }
            'mismatch' {
                Bad "DATABASE MISMATCH: configured db.name is '$($cfg.dbName)' but the server is actually on: $($bind.detail)."
                Info "Anything written now lands in the wrong database. Stop the server, inspect conf/settings.properties (encoding / first line - see runtime.md, 'silently ignores db.name') and the -Ddb.name in .lsfusion-dev/launch-cmd.txt, then restart."
            }
            default   { Info "(actual DB binding not verified: $($bind.detail). The -Ddb.name launch argument still pins the name at the strongest resolution layer.)" }
        }
        # Certify initialization ONLY when the run did not provably land on a
        # wrong database: on a mismatch the configured DB got no sync at all,
        # so writing "$($cfg.dbName)" would make the NEXT (corrected) start a
        # light one against an uninitialized database. An existing marker is
        # left untouched - a mismatch run changes nothing about what an
        # earlier run initialized. Content = the db.name this install
        # initialized; Sync-InitMarker compares it (BOM-less on purpose).
        if ($bind.state -ne 'mismatch') {
            [IO.File]::WriteAllText($initMarker, "$($cfg.dbName)")
            if (-not $ownerRecorded) { Set-DbOwner $cfg | Out-Null }
        }
    } elseif ($verdict -eq "failed") {
        Bad "Application server process exited during startup. Last log lines:"
        $tailOut | ForEach-Object { Write-Host "    $_" }
        if (($tailErr -join "").Trim()) {
            Write-Host "  --- stderr ---"
            $tailErr | ForEach-Object { Write-Host "    $_" }
        }
        Write-Host ""
        Info "Diagnose with references/runtime.md, fix the cause, then: lsfdev.ps1 restart"
    } else {
        Warn "Startup not confirmed within $Timeout s. Server may still be initializing. Recent log:"
        $tailOut | ForEach-Object { Write-Host "    $_" }
        Info "Re-check with: lsfdev.ps1 log    (or start-server -Timeout 300)"
    }
    # Nonzero on anything but a confirmed healthy start, so automation (and
    # the combined start/restart, which 'exit' short-circuits before Tomcat)
    # never mistakes a dead or unconfirmed or wrong-database server for
    # success. Exit AFTER the diagnostics above. The final liveness re-check
    # catches a JVM that died while the DB binding was being verified.
    if ($verdict -ne "started") { exit 1 }
    if ($bind -and $bind.state -eq 'mismatch') { exit 1 }
    if ($proc.HasExited) {
        Bad "Application server exited right after startup (during verification). Last log lines:"
        Tail-Text (Read-FileText $ServerOut) 20 | ForEach-Object { Write-Host "    $_" }
        exit 1
    }
}

# Validate the whole project's logic without starting anything: launch the
# server JVM with -Dsettings.dryRun=true, which compiles and checks every
# module (parse, metacode expansion, name resolution, classes / properties /
# actions / forms creation - everything a restart checks at load time) and
# exits before the DB SYNC. Every manager past the logics phase is skipped
# (schema sync, RMI, Action API, WebSocket), so the run binds NO ports
# (measured: zero LISTENING sockets) and executes safely next to a live
# server - it never stops, restarts or otherwise touches the running
# instance, its schema, or the init marker. A dry run opens NO DB
# connection at all - no PostgreSQL needed (measured: zero sockets; a
# missing database is not created, an unreachable server is a non-event).
function Cmd-DryRun {
    Head "Dry run (compile + check the logic - no ports, no schema sync)"
    $cfg = Get-ConfigOrFail
    $java = Find-Java
    if (-not $java) { throw "Java not found. Install a JDK 11+ first." }
    $mode = Resolve-LaunchMode $cfg

    # Only a previous stuck DRY RUN is reaped here - never the real server.
    $dryPidFile = Join-Path $StateDir "dryrun.pid"
    if (Test-Path $dryPidFile) { Stop-Tracked $dryPidFile @() "Previous dry run" }

    # Same conf/settings.properties bootstrap as start-server, so the
    # dry-run JVM reads exactly the settings a real start would (and a
    # BOM-damaged file is healed the same way).
    Sync-ConfSettings $cfg
    Report-ProjectLsfFiles
    $cp = Build-ServerClasspath $cfg $mode $java ".lsfusion-dev\dryrun-classes"

    # Top module scope: -TopModule forces logics.topModule for THIS run only
    # (a -D outranks the project's lsfusion.properties), so only that
    # module's REQUIRE closure (+ system modules) is loaded and checked -
    # the lever that keeps a dry run fast on a many-module codebase. Without
    # it the scope is whatever the project config says.
    $topArgs = @()
    if ($TopModule) {
        $topArgs = @("-Dlogics.topModule=$TopModule")
        Info "Top module FORCED for this run: $TopModule (only its REQUIRE closure + system modules are checked)."
    } else {
        $projProps = @("src\main\resources\lsfusion.properties", "lsfusion.properties") |
            ForEach-Object { Join-Path $ProjectDir $_ } | Where-Object { Test-Path $_ } | Select-Object -First 1
        $projTop = if ($projProps) { Get-SettingsValue $projProps "logics.topModule" } else { $null }
        if ($projTop) { Info "Top module from the project config: $projTop." }
        else { Info "No topModule configured - every module on the classpath is loaded and checked." }
    }

    $extraJvm = @()
    if ($cfg.PSObject.Properties.Name -contains 'jvmArgs' -and $cfg.jvmArgs) {
        $extraJvm = @("$($cfg.jvmArgs)" -split '\s+' | Where-Object { $_ })
        Info "Extra JVM args: $($extraJvm -join ' ')"
    }
    # One-shot -JvmArgs, same contract as start/restart: this run only.
    if ($ScriptBound.ContainsKey("JvmArgs")) {
        $oneShotJvm = @("$JvmArgs" -split '\s+' | Where-Object { $_ })
        if ($oneShotJvm.Count) {
            $extraJvm += $oneShotJvm
            Info "One-shot JVM args (this run only, not persisted): $($oneShotJvm -join ' ')"
        }
    }
    # devmode mirrors the real dev launch (same compile semantics); db.* and
    # the denyDrop flags are omitted on purpose - the DB phase never runs.
    # ORDER MATTERS: for duplicated -D flags the LAST occurrence wins, so the
    # defaults (-Xmx2g) come before $extraJvm - a user -Xmx4g wins - while
    # -Dsettings.dryRun and the forced topModule come AFTER $extraJvm: a
    # persisted -Dlogics.topModule=X (a common way to pin the module set)
    # must not silently override -TopModule, and nothing may override
    # dryRun=true (that would boot a REAL server out of a validation call).
    $jvmArgs = @() + (Add-Opens $java.Major) + @(
        "-Dlsfusion.server.devmode=true",
        "-Xmx2g", "-Dfile.encoding=UTF-8") + $extraJvm + @(
        "-Dsettings.dryRun=true") + $topArgs + @(
        "-Dlsfdev.project=$ProjectDir",
        "-cp", $cp,
        "lsfusion.server.logics.BusinessLogicsBootstrap"
    )
    $dryOut = Join-Path $StateDir "dryrun.out.log"
    $dryErr = Join-Path $StateDir "dryrun.err.log"
    $launchCmdFile = Join-Path $StateDir "dryrun-cmd.txt"
    "$($java.Path) $($jvmArgs -join ' ')" | Set-Content -Path $launchCmdFile -Encoding UTF8
    Info "Launching java ($(($cp -split ';').Count) classpath entries; full command line: $launchCmdFile)"
    Remove-Item $dryOut, $dryErr -ErrorAction SilentlyContinue
    $proc = Start-Process -FilePath $java.Path -ArgumentList $jvmArgs `
        -WorkingDirectory $ProjectDir -RedirectStandardOutput $dryOut `
        -RedirectStandardError $dryErr -NoNewWindow -PassThru
    # Cache the process handle NOW: without this, PowerShell 5.1 returns an
    # empty ExitCode once the process has exited (measured - the verdict then
    # misread a successful run as FAILED (exit )).
    $null = $proc.Handle
    $proc.Id | Set-Content $dryPidFile
    Info "PID $($proc.Id). Waiting up to $Timeout s for the verdict..."

    # The dry-run JVM exits on its own (0 = OK, nonzero = failed); the loop
    # only bounds the wait.
    $deadline = (Get-Date).AddSeconds($Timeout)
    $verdict = "timeout"
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if ($proc.HasExited) { $verdict = "exited"; break }
    }
    # The 2 s poll granularity can time the loop out in the same tick the
    # JVM finished - prefer the real outcome over a spurious timeout.
    if ($verdict -eq "timeout" -and $proc.HasExited) { $verdict = "exited" }
    if ($verdict -ne "exited" -and -not $proc.HasExited) {
        try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    Remove-Item $dryPidFile -ErrorAction SilentlyContinue

    Write-Host ""
    $outText = Read-FileText $dryOut
    $tailOut = Tail-Text $outText $Lines
    $tailErr = Tail-Text (Read-FileText $dryErr) 30
    if ($verdict -eq "timeout") {
        Warn "No verdict within $Timeout s - the dry-run JVM has been killed. Recent log:"
        $tailOut | ForEach-Object { Write-Host "    $_" }
        Info "A dry run is usually well under a minute; raise -Timeout only if the log shows real compile progress."
        exit 1
    }
    # The success MARKER is authoritative (printed immediately before
    # System.exit(0) and only then); the exit code corroborates it.
    if ($outText -match "Dry run finished successfully in (\d+) ms") {
        $secs = [Math]::Round([long]$Matches[1] / 1000, 1)
        $moduleCount = ""
        if ($outText -match "module : #\d+ of (\d+)\b") { $moduleCount = "$($Matches[1]) modules, " }
        $scope = if ($TopModule) { "the REQUIRE closure of '$TopModule'" } else { "the configured module set" }
        Ok "Logic compiled and checked successfully in $secs s ($moduleCount$scope). No ports were bound, no schema was synced, nothing was started."
        Info "This validates everything a restart checks at LOAD time; the restart itself is still needed to apply the schema (and to catch DB-sync/migration issues)."
        if ($TopModule) { Info "Scoped run: dependents of the listed modules were NOT checked, and under a configured logics.topModule (the standard layout) a module must be REQUIREd (transitively) from it for a restart to load it at all - wire new modules in, then gate with an unscoped dryrun before restarting." }
    } elseif ($proc.ExitCode -eq 0) {
        Warn "JVM exited 0 but the dry-run success marker is missing - inspect the log:"
        $tailOut | ForEach-Object { Write-Host "    $_" }
        exit 1
    } else {
        # A logic (.lsf) failure always carries the compiler's '[error]:'
        # block; a nonzero exit WITHOUT it is some other startup failure
        # (a -TopModule name that does not exist, OOM, a platform bug) -
        # don't misbrand that as a code error.
        $logicFail = $outText -match '\[error\]:'
        if ($logicFail) { Bad "Dry run FAILED (exit $($proc.ExitCode)) - the logic does not compile/check. Error:" }
        else { Bad "Dry run FAILED (exit $($proc.ExitCode)) without a compiler error - read the exception below (typical: a -TopModule name that does not exist, out of memory, a platform issue). Log:" }
        # Show from just before the first ERROR line (the .lsf error text with
        # its file:line:col) and drop the startup preamble noise - the logged
        # 'Class path:' line alone is tens of KB (it is in dryrun-cmd.txt).
        $show = @($tailOut | Where-Object { $_ -notmatch 'StartLogger - (Class path|JVM arguments): ' })
        $errIdx = -1
        for ($i = 0; $i -lt $show.Count; $i++) { if ($show[$i] -match '\bERROR\b') { $errIdx = $i; break } }
        if ($errIdx -ge 0) { $show = $show[([Math]::Max(0, $errIdx - 3))..($show.Count - 1)] }
        $show | ForEach-Object { Write-Host "    $_" }
        if (($tailErr -join "").Trim()) {
            Write-Host "  --- stderr ---"
            $tailErr | ForEach-Object { Write-Host "    $_" }
        }
        Write-Host ""
        if ($logicFail) {
            # A dry run batches every semantic error (settings.dryRun implies
            # batchScriptErrors - measured: three planted name errors across
            # two modules, all in one run), unlike a restart.
            Info "Every semantic error the load hit is listed above (a dry run batches them, unlike a restart) - fix them all, then re-run. Sub-second single-file linting: precheck."
        }
        exit 1
    }
}

function Cmd-StartWeb {
    Head "Start web client (Tomcat)"
    $cfg = Get-ConfigOrFail
    Show-LocaleAdvice $cfg -Brief
    $java = Find-Java
    if (-not $java) { throw "Java not found." }
    $tomcatHome = Join-Path $StateDir "tomcat"
    if (-not (Test-Path (Join-Path $tomcatHome "bin\bootstrap.jar"))) {
        throw "Tomcat is not installed. Run setup (without -NoWeb)."
    }
    Test-WarServerBuildDrift $cfg
    Stop-Tracked $TomcatPid @($cfg.webPort) "Previous Tomcat"

    # Preflight Tomcat's ports now that our own instance is stopped. The shutdown
    # port is the silent killer: if a foreign process holds it, Catalina aborts
    # at startup with a BindException that otherwise surfaces only as a vague
    # "web UI did not respond". Fail fast with an actionable message instead.
    $ownPids = Get-OwnPids
    if (Test-PortBusyForeign $cfg.shutdownPort $ownPids) {
        throw "Tomcat shutdown port $($cfg.shutdownPort) is held by another process - Catalina cannot start. Re-run: setup -ShutdownPort <free port>, then start-web."
    }
    if (Test-PortBusyForeign $cfg.webPort $ownPids) {
        # Fail fast: Tomcat cannot bind an occupied port, and worse - the
        # FOREIGN process would answer the readiness probe below, turning a
        # broken start into a false "[OK] Web client is up".
        throw "Web port $($cfg.webPort) is held by another process - Tomcat cannot bind it (and the foreign process would answer the readiness probe). Re-run: setup -WebPort <free port>, then start-web."
    }

    # Point the web client at this instance's application server. The lsFusion
    # web client reads the app-server connection from Tomcat context parameters
    # `host` / `port` / `exportName`; `port` MUST equal the server's rmi.port.
    # We write conf/Catalina/localhost/<db.name>.xml (the per-context
    # descriptor, named after the deployed <db.name>.war; ROOT.xml on root
    # deployments - see Get-AppContext) so a non-default rmi.port is honored.
    # Without this the client always dials the built-in default 7652 and a
    # custom-port server is unreachable.
    $ctxName = Get-AppContext $cfg
    $ctxDir = Join-Path $tomcatHome "conf\Catalina\localhost"
    New-Item -ItemType Directory -Force -Path $ctxDir | Out-Null
    $ctxXml = Join-Path $ctxDir "$ctxName.xml"
    @(
        '<Context>',
        '    <Parameter name="host" value="localhost" override="false"/>',
        "    <Parameter name=`"port`" value=`"$($cfg.rmiPort)`" override=`"false`"/>",
        '</Context>'
    ) -join "`r`n" | Set-Content -Path $ctxXml -Encoding UTF8
    Info "Web client wired to application server RMI port $($cfg.rmiPort) (context /$(if ($ctxName -ne 'ROOT') { $ctxName }))."

    $tempDir = Join-Path $tomcatHome "temp"
    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    # Extra user Tomcat JVM args (setup -TomcatOpts "..."), the CATALINA_OPTS
    # analog - e.g. -Duser.language=ru for the web client.
    $extraTomcat = @()
    if ($cfg.PSObject.Properties.Name -contains 'tomcatOpts' -and $cfg.tomcatOpts) {
        $extraTomcat = @("$($cfg.tomcatOpts)" -split '\s+' | Where-Object { $_ })
        Info "Extra Tomcat JVM args: $($extraTomcat -join ' ')"
    }
    $jvmArgs = @() + (Add-Opens $java.Major) + $extraTomcat + @(
        "-Dcatalina.home=$tomcatHome",
        "-Dcatalina.base=$tomcatHome",
        "-Djava.io.tmpdir=$tempDir",
        "-Djava.util.logging.config.file=$tomcatHome\conf\logging.properties",
        "-Djava.util.logging.manager=org.apache.juli.ClassLoaderLogManager",
        "-Dlsfdev.project=$ProjectDir",
        "-classpath", "$tomcatHome\bin\bootstrap.jar;$tomcatHome\bin\tomcat-juli.jar",
        "org.apache.catalina.startup.Bootstrap", "start"
    )
    Remove-Item $TomcatOut -ErrorAction SilentlyContinue
    # Snapshot the newest catalina log BEFORE launching: it is a persistent
    # per-day file (tomcat.out and tomcat.err are recreated per start), so a
    # failure tail must only consider what THIS start appended - old runs'
    # WARN/ERROR lines otherwise resurface as current problems.
    $preCatFile = ""; $preCatChars = 0
    $preCat = Get-ChildItem (Join-Path $tomcatHome "logs") -Filter "catalina*.log" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($preCat) { $preCatFile = $preCat.FullName; $preCatChars = (Read-FileText $preCat.FullName).Length }
    # Detached from this shell's process tree, like the app server.
    $proc = Start-DetachedJvm $java.Path $jvmArgs $tomcatHome $TomcatOut (Join-Path $StateDir "tomcat.err.log") $TomcatPid "tomcat"
    $webUrl = Get-WebUrl $cfg
    Info "PID $($proc.Id). Waiting for the web UI at $webUrl ..."

    # Honor the FULL -Timeout (default 180 s). The old Min($Timeout, 120) cap
    # silently ignored bigger explicit values, while measured readiness of a
    # real app is 45-150+ s AFTER the ~15 s war deploy on a loaded machine -
    # the cap manufactured false "did not respond" WARNs + exit 1 on healthy
    # starts (12 times in one reported session, ~40 log lines each).
    $deadline = (Get-Date).AddSeconds($Timeout)
    $up = $false
    $lastCode = 0
    $tcpSeen = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        if ($proc.HasExited) { break }
        # Readiness = a 2xx/3xx answer ONLY. An error status must keep
        # polling: a Tomcat whose WAR failed to deploy serves 404s on a
        # perfectly bound port, and that must not read as "up". The last
        # error status and TCP reachability are kept as HISTORY; the final
        # diagnosis goes by the LAST probe (see below) - "still 404 at the
        # end", "TCP OK but silent", "TCP flapped" and "TCP never
        # connected" are different diagnoses and must not print the same
        # message.
        $code = Get-HttpProbeStatus $webUrl
        if ($code -ge 200 -and $code -lt 400) { $up = $true; break }
        if ($code -gt 0) { $lastCode = $code }
        if ($code -ne 0) { $tcpSeen = $true }
    }
    Write-Host ""
    if ($up) {
        # Liveness first (precise message for a Tomcat that answered once
        # and died), then POSITIVE port ownership: the HTTP answer must be
        # attributable to the Tomcat just launched. Requiring a positive
        # match (not merely "no foreign owner") closes two real gaps: a
        # foreign responder that answered and exited leaves an EMPTY owner
        # list, and a Tomcat whose HTTP connector failed to bind KEEPS
        # RUNNING (connector throwOnFailure defaults to false) - in both
        # cases nothing on the port belongs to our PID. The lookup is
        # retried briefly so a slow TCP-table refresh cannot false-fail.
        if ($proc.HasExited) {
            Bad "Tomcat answered the readiness probe but exited right after. Tomcat log tail:"
            Tail-Text (Read-FileText $TomcatOut) 40 | ForEach-Object { Write-Host "    $_" }
            exit 1
        }
        $owners = @()
        foreach ($ownTry in 1..5) {
            $owners = @(Get-PortPids $cfg.webPort)
            if ($owners.Count) { break }
            Start-Sleep -Seconds 1
        }
        if (-not ($owners -contains $proc.Id)) {
            if ($owners.Count) {
                Bad "Something responded at $webUrl, but web port $($cfg.webPort) is owned by PID(s) $($owners -join ', '), not the Tomcat just started (PID $($proc.Id)) - a foreign process is answering. Free the port or re-run: setup -WebPort <free port>."
            } else {
                Bad "Something responded at $webUrl, but no live listener on port $($cfg.webPort) is attributable to the Tomcat just started (PID $($proc.Id)) - either the responder died right after answering, or Tomcat's HTTP connector failed to bind while its JVM kept running (Tomcat does not exit on a connector bind failure). Tomcat log tail:"
                Tail-Text (Read-FileText $TomcatOut) 40 | ForEach-Object { Write-Host "    $_" }
            }
            # This Tomcat is definitively not serving the app - leaving it
            # running would make a later 'status' read "PID alive + port
            # open" as healthy. Kill OUR JVM only (never the port's foreign
            # owners) and drop the pid file.
            try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
            Remove-Item $TomcatPid -Force -ErrorAction SilentlyContinue
            exit 1
        }
        Ok "Web client is up: $webUrl"
        Info "Default login: user '$($cfg.adminUser)', empty password."
    } else {
        # Not up. Pull together the Tomcat logs and look for a bind failure - the
        # most common silent cause - before printing a generic message.
        $catalog = Get-ChildItem (Join-Path $tomcatHome "logs") -Filter "catalina*.log" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $logText = (Read-FileText $TomcatOut) + "`n" + (Read-FileText (Join-Path $StateDir "tomcat.err.log"))
        if ($catalog) { $logText += "`n" + (Read-FileText $catalog.FullName) }

        $bindDiagnosed = $false
        if ($logText -match "Failed to create server shutdown socket.*?port \[(\d+)\]") {
            Bad "Tomcat could not bind its shutdown port $($Matches[1]) (already in use). Re-run: setup -ShutdownPort <free port>, then start-web."
            $bindDiagnosed = $true
        } elseif ($logText -match "(?im)address already in use") {
            Bad "Tomcat hit 'Address already in use' - web port $($cfg.webPort) or shutdown port $($cfg.shutdownPort) is taken. Pick free ports via setup -WebPort / -ShutdownPort."
            $bindDiagnosed = $true
        }

        if ($proc.HasExited -or $bindDiagnosed) {
            # A dead Tomcat / bind failure is a REAL failure - full tails are
            # worth their bulk here.
            if ($proc.HasExited -and -not $bindDiagnosed) { Bad "Tomcat exited during startup. Tomcat log tail:" }
            else { Info "Tomcat log tail:" }
            $shownTail = @(Tail-Text (Read-FileText $TomcatOut) 40)
            $shownTail | ForEach-Object { Write-Host "    $_" }
            if ($catalog) {
                Write-Host "  --- $($catalog.Name) ---"
                $catTail = @(Tail-Text (Read-FileText $catalog.FullName) 40)
                $catTail | ForEach-Object { Write-Host "    $_" }
                $shownTail += $catTail
            }
            # Explain benign ERROR-level lines only when they are in the tails
            # the user actually SAW (a stale line deep in the full log must not
            # trigger an explanation for nothing).
            Note-BenignLogLines ($shownTail -join "`n")
        } else {
            # Tomcat is ALIVE and no bind error was found: this is "readiness
            # not confirmed in time", not "broken" - say which of the two
            # shapes it is, and keep the output compact (the old 40+40-line
            # INFO dumps were measured at 20% of a whole session's tool
            # output across 12 false WARNs).
            # Diagnose by the FINAL probe result ($code survives the loop),
            # never by sticky history: the measured shape "404 while the
            # context deploys, then silent-but-slow answers" is the
            # stale-statistics case and must not be misread as a broken
            # war. History ($lastCode / $tcpSeen) is still reported as
            # context, so a flapping probe cannot print a factually wrong
            # CURRENT state. The reached-but-silent branch names the app
            # ALIVE and slow - the old undifferentiated message sent a
            # session through connector/IPv6/browser-leak hypotheses when
            # the real cause was stale PostgreSQL statistics - and offers
            # analyzeDBAction() only while the app server's RMI port
            # actually listens ('api' goes through the app server; with it
            # down the right move is start-server, not ANALYZE).
            if ($code -gt 0) {
                Bad "Tomcat still answered HTTP $code at the end of the $Timeout s wait; the app context did not become ready (broken/missing war?). Try: setup -RefreshWar, then start-web."
            } elseif ($code -eq -1) {
                $hist = if ($lastCode) { " (earlier probes answered HTTP $lastCode - normal while the context is still deploying)" } else { "" }
                $hint = if (Test-PortOpen $cfg.rmiPort) { "If data volume grew since the last ANALYZE (bulk load, or rows created through the app's own UI - no schema change needed), stale PostgreSQL planner statistics are the classic cause: lsfdev.ps1 api -Script `"analyzeDBAction();`" (measured 104 s -> 0.7 s)." } else { "NOTE: nothing listens on app-server RMI port $($cfg.rmiPort) - the web client may be blocked waiting for a stopped app server; run start-server first, then re-check." }
                Warn "TCP connect to port $($cfg.webPort) is OK, but no HTTP response arrived in $Timeout s$hist. Tomcat (PID $($proc.Id)) is STILL RUNNING and reachable - the app is working on the answer, just very slowly (or the war is still deploying); re-check shortly with 'lsfdev.ps1 status', or raise the wait: start-web -Timeout <seconds>. $hint"
            } elseif ($tcpSeen) {
                Warn "Web port $($cfg.webPort) accepted TCP earlier in the wait, but the LAST probe could not connect at all, while Tomcat (PID $($proc.Id)) is STILL RUNNING - the connector came up and then dropped (or is flapping mid-start). Read .lsfusion-dev\tomcat\logs\ and re-check with 'lsfdev.ps1 status'."
            } else {
                Warn "TCP connect to web port $($cfg.webPort) never succeeded in $Timeout s, although Tomcat (PID $($proc.Id)) is STILL RUNNING - its HTTP connector has not bound yet (extremely slow startup), or failed to bind (Tomcat keeps running in that case). Re-check shortly with 'lsfdev.ps1 status'; if it persists, read .lsfusion-dev\tomcat\logs\ and consider setup -WebPort <free port>."
            }
            Info "Exit code 1 here means 'readiness NOT CONFIRMED in time' - Tomcat was left running; it does NOT mean the web client is broken."
            # catalina delta: only what this start appended (same file), or
            # the whole file when Tomcat rolled to a new day's log.
            $catText = ""
            if ($catalog) {
                $catText = Read-FileText $catalog.FullName
                if ($catalog.FullName -eq $preCatFile -and $catText.Length -ge $preCatChars) {
                    $catText = $catText.Substring($preCatChars)
                }
            }
            $probs = @(Get-ProblemTail @((Read-FileText $TomcatOut),
                                         (Read-FileText (Join-Path $StateDir "tomcat.err.log")),
                                         $catText))
            if ($probs.Count) {
                Info "Problem lines from the Tomcat logs (deduplicated; full logs: .lsfusion-dev\tomcat\logs\):"
                $probs | ForEach-Object { Write-Host "    $_" }
                Note-BenignLogLines ($probs -join "`n")
            } else {
                Info "No ERROR/WARNING lines in the Tomcat logs so far - startup is just slow. Full logs: .lsfusion-dev\tomcat\logs\"
            }
        }
        # Nonzero on every not-up outcome (bind failure, dead Tomcat, no HTTP
        # answer in time) - automation must not read a broken web start as
        # success.
        exit 1
    }
}

function Cmd-Status {
    Head "Status"
    $cfg = Load-Config
    if (-not $cfg) { Info "Not set up."; return }
    $rmi = $cfg.rmiPort; $http = $cfg.httpPort; $ws = $cfg.webSocketPort; $web = $cfg.webPort

    if (Test-PortOpen 5432) { Ok "PostgreSQL    : listening on 5432" }
    else { Bad "PostgreSQL    : not listening on 5432" }

    $sPid = 0
    if (Test-Path $ServerPid) { [int]::TryParse((Get-Content $ServerPid -Raw -Encoding UTF8).Trim(), [ref]$sPid) | Out-Null }
    if ((Process-Alive $sPid) -and (Test-PortOpen $rmi)) { Ok "App server    : running (PID $sPid, RMI $rmi, API $http, WebSocket $ws$(if (-not (Test-PortOpen $ws)) { ' [NOT BOUND - port clash? see runtime.md]' }))" }
    elseif (Test-PortOpen $rmi) { Warn "App server    : something is on RMI port $rmi (PID file stale)" }
    else { Info "App server    : stopped" }

    # Database line: the configured name plus what is actually observable via
    # pg_stat_activity - the count makes a silently-wrong binding visible at a
    # glance (0 connections under a running server is a red flag).
    $dbq = ("$($cfg.dbName)" -replace "'", "''")
    $cnt = "$(Invoke-PgQuery $cfg "SELECT count(*) FROM pg_stat_activity WHERE datname='$dbq'")".Trim()
    if ($cnt -match '^\d+$') {
        $exists = "$(Invoke-PgQuery $cfg "SELECT 1 FROM pg_database WHERE datname='$dbq'")".Trim()
        if ($exists -ne "1")   { Warn "Database      : $($cfg.dbName) (does not exist yet - created on first start)" }
        elseif ([int]$cnt -gt 0) { Ok "Database      : $($cfg.dbName) ($cnt connection(s))" }
        else                   { Info "Database      : $($cfg.dbName) (exists, no connections)" }
        # Neighbours / inherited data: same warnings as setup and start.
        if ($exists -eq "1") { Test-DatabaseNeighbours $cfg }
        if (Process-Alive $sPid) {
            $bind = Test-DbBinding $cfg $sPid
            if ($bind.state -eq 'mismatch') {
                Bad "DB MISMATCH   : server PID $sPid is actually on: $($bind.detail) (configured: '$($cfg.dbName)') - see runtime.md, 'silently ignores db.name'."
            }
        }
    } else {
        Info "Database      : $($cfg.dbName) (psql not available - cannot inspect connections)"
    }

    $tPid = 0
    if (Test-Path $TomcatPid) { [int]::TryParse((Get-Content $TomcatPid -Raw -Encoding UTF8).Trim(), [ref]$tPid) | Out-Null }
    # Positive ownership, not just "PID alive + port open": Tomcat keeps
    # running when its HTTP connector fails to bind, so a foreign listener
    # plus our idle JVM would otherwise read as healthy here.
    $webOwners = @(Get-PortPids $web)
    $webUrlS = Get-WebUrl $cfg
    if ((Process-Alive $tPid) -and (Test-PortOpen $web) -and (($webOwners -contains $tPid) -or -not $webOwners.Count)) {
        # Ownership alone is not health: a bound port can serve 404/500 when
        # the war failed to deploy - probe the app URL like start-web does.
        $ownNote = if (-not $webOwners.Count) { " (port ownership not verifiable on this system)" } else { "" }
        $code = Get-HttpProbeStatus $webUrlS
        if ($code -ge 200 -and $code -lt 400) { Ok "Web client    : running (PID $tPid, $webUrlS)$ownNote" }
        elseif ($code -gt 0) { Warn "Web client    : Tomcat PID $tPid serves port $web but the app answers HTTP $code - the war likely failed to deploy (check .lsfusion-dev/tomcat/logs/; setup -RefreshWar re-downloads it)$ownNote" }
        else {
            # The stale-statistics hint only makes sense while the app
            # server is reachable - 'api' goes through it, and a web client
            # blocked on a STOPPED app server needs start-server instead.
            $hint = if (Test-PortOpen $rmi) { "if data volume recently grew (bulk load or via the app UI), refresh PostgreSQL statistics: lsfdev.ps1 api -Script `"analyzeDBAction();`"; otherwise retry status shortly" } else { "the app server is not listening on RMI port $rmi (see the App server line above) - the web client may be blocked waiting for it; run start-server first" }
            Warn "Web client    : Tomcat PID $tPid accepts TCP on port $web but gave no HTTP response within the 5 s probe - still starting, or answering very slowly; $hint$ownNote"
        }
    }
    elseif ((Process-Alive $tPid) -and (Test-PortOpen $web)) { Warn "Web client    : Tomcat PID $tPid is alive but web port $web is served by PID(s) $($webOwners -join ', ') - its connector likely failed to bind (foreign process on the port). Free the port or setup -WebPort <free port>." }
    elseif (Test-PortOpen $web) { Warn "Web client    : something is on web port $web (PID file stale)" }
    else { Info "Web client    : stopped" }

    # Only surfaced when OFF - devmode ON is the unremarkable default.
    if (Test-ServerDevmodeOff $cfg) {
        Info "Dev mode      : OFF (auth enforced - login form in the web UI; verify/api send credentials automatically, override with -User/-Password)"
    }
    # Only surfaced when set - the session-end auto-stop is the default.
    if (Test-KeepRunningSet $cfg) {
        Info "Auto-stop     : OFF (keep-running is set - the servers stay up when the Claude session ends; 'keep-running -Off' re-enables the auto-stop)"
    }

    # Silent when war/server build dates agree (the healthy case).
    Test-WarServerBuildDrift $cfg
}

function Test-KeepRunningSet($cfg) {
    return [bool]($cfg -and ($cfg.PSObject.Properties.Name -contains 'keepRunning') -and $cfg.keepRunning)
}

# Session-end auto-stop opt-out. The lsfusion-dev plugin's hooks stop the
# servers a Claude session started once that session's CLI process has ended
# and was not resumed within a grace period (60 min by default,
# LSFDEV_STOP_GRACE_MIN overrides). keepRunning=true in config.json exempts
# THIS project: the hooks leave it alone (an explicit 'stop' still stops it).
function Cmd-KeepRunning {
    Head "Session-end auto-stop"
    $cfg = Get-ConfigOrFail
    if ($Off) {
        if ($cfg.PSObject.Properties.Name -contains 'keepRunning') { $cfg.PSObject.Properties.Remove('keepRunning') }
        Save-Config $cfg
        Ok "keep-running is OFF for $ProjectDir - the servers a Claude session starts here are stopped again once that session's process has ended for the grace period (default 60 min; LSFDEV_STOP_GRACE_MIN)."
    } else {
        $cfg | Add-Member -NotePropertyName keepRunning -NotePropertyValue $true -Force
        Save-Config $cfg
        Ok "keep-running is ON for $ProjectDir - the session-end auto-stop leaves this project's servers running (until an explicit 'stop'/'restart' or a reboot). Undo with: keep-running -Off"
    }
    Info "Hook decisions are logged in $(Join-Path $(if ($env:TEMP) { $env:TEMP } else { [IO.Path]::GetTempPath() }) 'claude-lsfdev-hooks.log')."
}

# Some platform log lines are ERROR-level noise, not failures - explain them
# whenever a displayed tail carries one, so they don't read as app errors.
# Known case (measured, NavigatorProviderImpl.removeNavigator): the web
# client logs NORMAL navigator-session cleanup as
# "ERROR MainDispatchServlet - Removing navigator <id>..." - fired e.g.
# whenever a verify browser/session or a user tab closes.
function Note-BenignLogLines([string]$text) {
    if ($text -match 'ERROR\s+MainDispatchServlet\s+-\s+Removing navigator') {
        Info "Note: 'ERROR MainDispatchServlet - Removing navigator ...' is the web client's NORMAL session cleanup (a browser tab or verify session closed), logged at ERROR level by the platform - not an application failure."
    }
    if ($text -match 'ERROR\s+MainDispatchServlet\s+-\s+Destroying (navigator|session) for user') {
        Info "Note: 'ERROR MainDispatchServlet - Destroying navigator/session for user ...' is the web client's NORMAL cleanup of an expired or closed web session (NavigatorProviderImpl / SessionProviderImpl), logged at ERROR level by the platform - not an application failure."
    }
    if ($text -match 'ERROR Log4j API could not find a logging provider') {
        Info "Note: 'Log4j API could not find a logging provider' is benign - the web client logs through Tomcat's JULI; Log4j's probe simply reports that no Log4j backend is present."
    }
}

# The web client's own error log - tomcat\logs\gwtlog-err.log, log4j's
# 'errorlog' appender (WARN and up), which is also where every exception the
# browser reports back lands (LogClientExceptionActionHandler logs it at
# ERROR). Shown by verify when a page load timed out: a load that never
# completes is usually explained here while the browser console stays silent
# (measured: the answer sat in this file while the report showed an empty
# console). Only what the run APPENDED is presented as current - the file is
# persistent and size-rolled, so older entries would resurface as today's
# problems otherwise; when nothing was appended, the last lines are still
# shown, labeled as older, because the cause may have been logged before the
# run (a resource that fails does so on every page load).
# Does an uncaught-exception line point at the component's defining
# resource? EXACT matches only: the location's file stem equals the name
# (web/init/Chart.jsx is served as .../Chart.js?version=...:line:col), or the
# message names it as a whole identifier ('Chart is not defined') - a plain
# substring would blame ChartUtils.js for a missing 'Chart'.
function Test-PageErrorNamesComponent([string]$firstLine, [string]$name) {
    if (-not $firstLine -or -not $name) { return $false }
    $msg = $firstLine; $loc = ""
    $at = $firstLine.LastIndexOf('  @ ')
    if ($at -ge 0) { $msg = $firstLine.Substring(0, $at); $loc = $firstLine.Substring($at + 4).Trim() }
    if ($loc) {
        $path = $loc -replace '\?.*$', ''           # the query (?version=...) and anything after it
        $path = $path -replace ':\d+(:\d+)?$', ''   # a trailing :line:col
        $file = @($path -split '[/\\]')[-1]
        $stem = $file -replace '\.[A-Za-z0-9]+$', ''
        if ($stem -ceq $name) { return $true }
    }
    return [bool]($msg -cmatch ('(?<![\w$])' + [regex]::Escape($name) + '(?![\w$])'))
}

# Is the URL's host this machine? Loopback and the computer name answer at
# once; anything else is resolved and compared with the machine's own
# interface addresses (a NIC address like 192.168.1.13 reaches the same
# Tomcat). A resolution failure means "not local".
function Test-LocalUri([Uri]$u) {
    if (-not $u) { return $false }
    if ($u.IsLoopback) { return $true }
    $h = "$($u.DnsSafeHost)"
    if (-not $h) { return $false }
    if ($h -ieq $env:COMPUTERNAME) { return $true }
    try {
        $mine = @()
        foreach ($ni in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) { $mine += ($ua.Address.ToString() -replace '%.*$', '') }
        }
        foreach ($a in @([Net.Dns]::GetHostAddresses($h))) {
            $s = $a.ToString() -replace '%.*$', ''
            if ([Net.IPAddress]::IsLoopback($a) -or ($mine -contains $s)) { return $true }
        }
    } catch { }
    return $false
}

function Get-LogSnapshot([string]$path) {
    # Length + a head fingerprint: the run's delta is what lies past the
    # length, valid only while the head still matches (a rolled/recreated
    # file that grew past the old length would otherwise pass a bare length
    # check and hide its new entries). A file that does not exist yet is a
    # legitimate empty baseline (everything Tomcat writes later is new); one
    # that exists but cannot be read is NO baseline (ok = $false) - the
    # report must not then present the whole file as this run's appendix.
    if (-not (Test-Path $path)) { return @{ ok = $true; chars = 0; head = "" } }
    $t = Read-FileTextOrNull $path
    if ($null -eq $t) { return @{ ok = $false; chars = 0; head = "" } }
    return @{ ok = $true; chars = $t.Length; head = $t.Substring(0, [Math]::Min(256, $t.Length)) }
}

function Show-WebClientErrorLog([string]$path, $pre) {
    $rel = ".lsfusion-dev\tomcat\logs\gwtlog-err.log"
    if (-not $pre) { $pre = @{ ok = $false; chars = 0; head = "" } }
    if (-not (Test-Path $path)) {
        Info "Web client error log ($rel): not present - the local Tomcat has not written one yet."
        return
    }
    $text = Read-FileTextOrNull $path
    $cap = 25
    $clip = { param($s) if ($s.Length -gt 400) { $s.Substring(0, 397) + '...' } else { $s } }
    if ($null -eq $text) {
        Info "Web client error log ($rel): present but could NOT be read (locked without sharing, or access denied) - open it directly."
        return
    }
    if (-not $pre.ok) {
        # No baseline, so which lines are new is unknown - say so, show the tail.
        $tailLines = @(Tail-Text $text 10 | Where-Object { $_.Trim() })
        if ($tailLines.Count) {
            Info "Web client error log ($rel): could not be read BEFORE the run, so which lines are new is unknown - its last lines:"
            $tailLines | ForEach-Object { Write-Host "    $(& $clip $_)" }
            Note-BenignLogLines ($tailLines -join "`n")
        } else {
            Info "Web client error log ($rel): empty."
        }
        return
    }
    # The snapshot must still be the file's prefix for the length delta to be
    # this run's appendix; otherwise the file rolled - show it whole.
    $isPrefix = ($text.Length -ge $pre.chars) -and (($pre.head -eq "") -or $text.StartsWith($pre.head, [StringComparison]::Ordinal))
    $delta = if ($isPrefix) { $text.Substring($pre.chars) } else { $text }
    $lines = @($delta -split "`r?`n" | Where-Object { $_.Trim() })
    if ($lines.Count) {
        $shown = if ($lines.Count -gt $cap) { $lines[($lines.Count - $cap)..($lines.Count - 1)] } else { $lines }
        $capNote = if ($lines.Count -gt $cap) { " (last $cap of $($lines.Count) lines)" } else { "" }
        Info "Web client error log ($rel) - appended DURING this run${capNote}:"
        $shown | ForEach-Object { Write-Host "    $(& $clip $_)" }
        Note-BenignLogLines ($shown -join "`n")
    } else {
        $older = @(Tail-Text $text 5 | Where-Object { $_.Trim() })
        if ($older.Count) {
            Info "Web client error log ($rel): nothing appended during this run - its last lines (OLDER, from before the run):"
            $older | ForEach-Object { Write-Host "    $(& $clip $_)" }
            Note-BenignLogLines ($older -join "`n")
        } else {
            Info "Web client error log ($rel): empty."
        }
    }
}

function Cmd-Log {
    $out = Read-FileText $ServerOut
    $err = Read-FileText $ServerErr
    if (-not $out -and -not $err) { Info "No server log yet. Start the server first."; return }
    Head "Server log (last $Lines lines of stdout)"
    Tail-Text $out $Lines | ForEach-Object { Write-Host $_ }
    $errTail = (Tail-Text $err 40) -join "`n"
    if ($errTail.Trim()) {
        Head "stderr (last 40 lines)"
        Write-Host $errTail
    }
    Note-BenignLogLines (((Tail-Text $out $Lines) -join "`n") + "`n" + $errTail)
    Head "Verdict"
    $all = $out + "`n" + $err
    if ($all -match "Server has successfully started") { Ok "Log shows: Server has successfully started." }
    elseif ($all -match "(?im)error parsing|syntax error|expecting|module .* not found") {
        Bad "Log contains lsFusion parse/module errors - fix the .lsf code (use lsfusion_retrieve_docs)."
    } elseif ($all -match "(?im)could not.*connect|connection refused|FATAL|password authentication failed") {
        Bad "Log shows a database/connection problem - check PostgreSQL and settings.properties."
    } elseif ($all -match "(?im)exception|caused by") {
        Warn "Log contains an exception - read the lines above for the cause."
    } else {
        Info "No explicit success or error marker found - the server may still be starting."
    }
}

function Cmd-Verify {
    Head "Visual verification (Playwright)"
    $cfg = Get-ConfigOrFail
    # Failed checks collected across the whole report; verify is STRICT by
    # default - any entry here makes it exit 2 (unless -AllowWarnings), so
    # automation can trust the exit code instead of parsing [WARN] lines.
    $checkFails = New-Object System.Collections.Generic.List[string]
    # Artifact stem: default 'verify' keeps the documented verify-*.png names;
    # -OutPrefix gives a batch loop (one verify per form) a per-form artifact
    # set - without it every run wipes and rewrites the same files and only
    # the last form's evidence survives. A plain filename fragment only: it
    # is joined into paths, so separators/'..' are rejected, not sanitized.
    $outStem = "verify"
    if ($OutPrefix) {
        # \A..\z, not ^..$: the .NET $ anchor accepts a trailing newline,
        # which would then leak into every artifact filename.
        if ($OutPrefix -notmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z') {
            throw "-OutPrefix must be a plain filename stem: letters, digits, '.', '_', '-' only (max 64 chars, starting with a letter or digit); got '$OutPrefix'."
        }
        $outStem = $OutPrefix
    }
    # The artifact names as this run will actually write them - interpolated
    # into every 'judge <file>' message below, so the guidance never points
    # at a default-named file a prefixed run did not produce.
    $loginShot = "$outStem-login.png"; $openShot = "$outStem-open.png"
    $clickShot = "$outStem-click.png"; $dblShot  = "$outStem-dblclick.png"
    $doShot    = "$outStem-do.png";    $domFile  = "$outStem-dom.html"
    if ($EndSession) {
        if (Test-Path $PwSessionPid) { Stop-Tracked $PwSessionPid @() "Persistent verify-session browser" }
        else { Info "No persistent verify session to end." }
        return
    }
    $target = $Url
    if (-not $target) { $target = Get-WebUrl $cfg }
    # Persistent session: a detached headless Chromium on a per-project CDP
    # port. The page (navigation, open form, JS state) survives between
    # verify calls, so multi-step scenarios skip the re-navigation cost.
    $sessionPort = 0
    if ($Session) {
        $sessionPort = if ($CdpPort) { $CdpPort } else { 40000 + ($cfg.webPort % 20000) }
        Info "Session: persistent browser on CDP port $sessionPort - page state survives between verify calls (end with 'verify -EndSession'; stop/restart also close it)."
        if ($Locale) { Warn "-Locale is ignored in session mode (the browser context already exists)." }
        if ($Reload) { Info "Reload : forced page reload - fresh JS/CSS, app reset to default state (open forms close; reopen via -OpenScript)." }
    } elseif ($Reload) {
        Info "-Reload has no effect without -Session (a fresh browser always loads the page anew)."
    }

    $py = Find-Python
    if (-not $py) { throw "Python 3 not found (Windows Store alias stubs are skipped on purpose). Install a real Python 3 to use Playwright verification." }
    Ensure-Playwright $py
    # Say WHICH runtime was picked - a shadowed/stubbed Python is invisible
    # otherwise and was reported costing manual PATH archaeology.
    $pyVer = "$(cmd /c "`"$py`" --version 2>nul")".Trim()
    Info "Python : $py ($pyVer, playwright module OK)"

    # Run the helper from a copy in the state dir: when the skill is installed
    # as a Claude Code plugin, scripts/ lives on a virtualized filesystem that
    # this PowerShell process can read but spawned native processes cannot —
    # python.exe gets "[Errno 2] No such file or directory" on the same path
    # even though Test-Path returns true (lsfusion/ai-skills#2).
    $scriptSrc = Join-Path $PSScriptRoot "verify_playwright.py"
    if (-not (Test-Path $scriptSrc)) { throw "verify_playwright.py not found at $scriptSrc" }
    $scriptPath = Join-Path $StateDir "verify_playwright.py"
    Copy-Item -LiteralPath $scriptSrc -Destination $scriptPath -Force

    # Clean stale artefacts from earlier Chrome-based verify runs.
    Remove-Item (Join-Path $StateDir "verify.png"), (Join-Path $StateDir "chrome.err.log"),
                (Join-Path $StateDir "chrome.shot.log") -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $StateDir "chrome-shot"), (Join-Path $StateDir "chrome-dom") `
                -Recurse -Force -ErrorAction SilentlyContinue

    Info "Browser: Playwright Chromium (headless)"
    Info "Target : $target"
    # Credentials for the login form (exercised only when devmode is off -
    # devmode auto-authenticates and renders no form). -User/-Password
    # (aliases of -AdminUser/-AdminPassword) override the config values -
    # the way to verify the UI as a specific role.
    $vUser = if ($ScriptBound.ContainsKey("AdminUser"))     { $AdminUser }     else { $cfg.adminUser }
    $vPass = if ($ScriptBound.ContainsKey("AdminPassword")) { $AdminPassword } else { $cfg.adminPassword }
    Info "Login  : user '$vUser', $(if ($vPass) { 'password given' } else { 'empty password' })$(if ((-not $ScriptBound.ContainsKey("Url")) -and (Test-ServerDevmodeOff $cfg)) { ' (devmode off - the real login form will be exercised)' })"

    # Resolve the direct-open script (mirrors api's -Script/-ScriptFile pair:
    # -OpenScriptFile is the robust channel for non-ASCII text). The text is
    # always materialized to a UTF-8 file in the state dir and handed to
    # python by path, so it never rides the argv boundary.
    $openScriptText = ""
    if ($OpenScriptFile) {
        if (-not (Test-Path $OpenScriptFile)) { throw "OpenScriptFile not found: $OpenScriptFile" }
        $openScriptText = Get-Content -Raw -Encoding UTF8 $OpenScriptFile
    } elseif ($OpenScript) {
        $openScriptText = $OpenScript
    }
    $openFileArg = ""
    if ($openScriptText.Trim()) {
        $openFileArg = Join-Path $StateDir "verify-open-script.lsf"
        [IO.File]::WriteAllText($openFileArg, $openScriptText, (New-Object Text.UTF8Encoding($false)))
        Info "Open   : $($openScriptText.Trim() -replace '\s+', ' ') (direct form open via /eval/action)"
        if ($OpenExpect) { Info "Expect : '$OpenExpect' (text to wait for on the opened form)" }
    } elseif ($OpenExpect) {
        # Silently ignoring the assertion would let a mistyped call pass
        # strict verify - bad usage, not a soft skip.
        throw "-OpenExpect requires -OpenScript/-OpenScriptFile (it asserts on the form that script opens)."
    }

    if ($Click) { Info "Click  : '$Click' (navigator click-through before the final screenshot)" }
    # Whitespace-only values count as absent on BOTH sides of the boundary:
    # python strips them, so a blank -DoubleClick next to a -DoubleClickExpect
    # would pass a bare truthiness guard here and then skip the whole
    # double-click report - assertion included - for a strict exit 0.
    $DoubleClick = "$DoubleClick".Trim()
    $DoubleClickExpect = "$DoubleClickExpect".Trim()
    if ($DoubleClick) {
        Info "DblClick: '$DoubleClick' (double-click that grid cell - a GESTURE; what it does is decided per cell by the platform, the report classifies the outcome: opened form / in-place editor / no reaction)"
        if ($DoubleClickExpect) { Info "Expect : '$DoubleClickExpect' (a form the double-click must open: its sID, its tab caption, or text inside it)" }
    } elseif ($DoubleClickExpect) {
        # Same rule as -OpenExpect: an assertion nobody evaluates must not
        # pass strict verify silently.
        throw "-DoubleClickExpect requires -DoubleClick (it asserts on the form the double-click opens)."
    }
    # -Do steps: the repeatable parameter plus -DoFile (a JSON array OR one
    # step per line with '#' comments). The file form survives every quoting
    # layer - a nested 'powershell -Command' collapses array commas into ONE
    # argument, which then executes as a single garbled selector.
    $doSteps = @()
    if ($DoFile) {
        if (-not (Test-Path -LiteralPath $DoFile)) { throw "DoFile not found: $DoFile" }
        # PS 5.1: Get-Content -Raw returns $null for a zero-byte file.
        $doText = "$(Get-Content -Raw -Encoding UTF8 -LiteralPath $DoFile)"
        if ($doText.TrimStart().StartsWith('[')) {
            # PS 5.1 hands a JSON array back as ONE Object[] item (measured:
            # the string check below then failed on every JSON DoFile) -
            # unroll it through ForEach-Object.
            foreach ($item in @(@($doText | ConvertFrom-Json) | ForEach-Object { $_ })) {
                if ($null -eq $item) { throw "DoFile JSON must be an array of step STRINGS; got a null element." }
                if ($item -isnot [string]) { throw "DoFile JSON must be an array of step STRINGS; got an element of type $($item.GetType().Name)." }
                if ($item) { $doSteps += $item }
            }
        } else {
            $doSteps += @($doText -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
        }
        Info "DoFile : $($doSteps.Count) step(s) from $DoFile"
    }
    $doSteps += @($Do | Where-Object { $_ })
    foreach ($g in @($doSteps | Where-Object { $_ -match ',\s*(wait|click|dblclick|rclick|hover|drag|dnd|mouse|fill|type|edit|press|eval|screenshot|assert-count|assert-text):' })) {
        Warn "-Do step looks like SEVERAL steps glued together by a comma: '$g'. A nested 'powershell -Command' collapses array commas into one argument - pass steps as -Do 'a','b' from a direct shell, or one per line via -DoFile. It executes as ONE step."
    }
    if ($doSteps.Count) { Info "Do     : $($doSteps.Count) generic step(s) after navigation (click/dblclick/rclick/hover/drag/dnd/mouse/fill/type/edit/press/eval/wait/screenshot/assert-count/assert-text by Playwright selector; interaction verbs use the first VISIBLE match, assert-* all visible matches)" }
    Info "View   : ${ViewportWidth}x${ViewportHeight}$(if ($Locale) { ", locale $Locale" })"
    if ($outStem -ne "verify") { Info "Output : artifact stem '$outStem' ($outStem-*.png, $domFile, $outStem-console.txt) - this run overwrites only its own set" }

    # -Do steps travel via a UTF-8 JSON file, NOT argv: PowerShell 5.1 wraps a
    # native argument in quotes only when it sees whitespace outside naively
    # paired quote characters, so JS / attribute-selector steps with certain
    # quote+space patterns (e.g. join(" | ")) get split apart no matter how
    # they are escaped. A file cannot be corrupted by argv quoting. (The
    # remaining parameters follow the same route via verify-args.json below.)
    $doJsonFile = ""
    if ($doSteps.Count) {
        # NOTE: the staging file variable must NOT be named $doFile - PS
        # variables are case-insensitive and it would clobber the -DoFile
        # parameter.
        $doJsonFile = Join-Path $StateDir "verify-do.json"
        [IO.File]::WriteAllText($doJsonFile, (ConvertTo-Json -InputObject $doSteps -Depth 3), (New-Object System.Text.UTF8Encoding($false)))
    }

    # Every parameter goes through ONE UTF-8 JSON args file. The helper now
    # runs under Start-Process (so a hung run can be tree-killed by the
    # watchdog below), whose PS 5.1 argument handling cannot safely quote
    # arbitrary selector/JS text - a file cannot be corrupted by argv
    # quoting, the same reasoning that already moved -Do steps off argv.
    $argsFile = Join-Path $StateDir "verify-args.json"
    $argSpec = @{
        url = "$target"; output_dir = "$StateDir"
        user = "$vUser"; password = "$vPass"
        click = "$Click"; double_click = "$DoubleClick"; double_click_expect = "$DoubleClickExpect"
        open_script_file = "$openFileArg"; open_expect = "$OpenExpect"
        viewport_width = [int]$ViewportWidth; viewport_height = [int]$ViewportHeight
        locale = "$Locale"; session_port = [int]$sessionPort
        reload = [bool]$Reload; do_file = "$doJsonFile"
        out_prefix = "$outStem"
        timeout = 30000
    }
    [IO.File]::WriteAllText($argsFile, (ConvertTo-Json -InputObject $argSpec -Depth 3), (New-Object System.Text.UTF8Encoding($false)))

    # Hard watchdog over the WHOLE Playwright run. Playwright's title() /
    # content() / evaluate() carry no timeout at all, and a web client wedged
    # by a broken form (blocked renderer - a real lsFusion failure mode)
    # hangs them forever: measured 150+ s with zero output until an external
    # kill, reported costing multiple background tasks + TaskStops before the
    # form was even suspected. An explicit -Timeout sets the budget.
    $verifyBudget = if ($ScriptBound.ContainsKey("Timeout")) { [Math]::Max(1, [int]$Timeout) } else { 180 }
    Info "Budget : $verifyBudget s for the whole run (watchdog; override with -Timeout <seconds>)"
    if ($verifyBudget -lt 15) { Warn "A budget under 15 s rarely lets even the browser launch finish - expect a watchdog kill." }

    # Snapshot the web client's error log BEFORE the run: on a load timeout
    # (helper-reported, or the watchdog kill) the report shows what the run
    # appended there - see Show-WebClientErrorLog. Only the LOCAL Tomcat's
    # log can explain the local web client; an explicit -Url that is not the
    # local web URL points at another server, whose logs are not here.
    $gwtErrLog = Join-Path $StateDir "tomcat\logs\gwtlog-err.log"
    $localTarget = -not $ScriptBound.ContainsKey("Url")
    if (-not $localTarget) {
        # An explicit -Url still means the local Tomcat when it points at this
        # machine's web port (localhost / 127.0.0.1 / ::1 / this host's name
        # or one of its interface addresses), whatever path or query follows
        # - host + port identify the server.
        try {
            $tu = [Uri]"$target"
            $localTarget = ($tu.Port -eq [int]$cfg.webPort) -and (Test-LocalUri $tu)
        } catch { $localTarget = $false }
    }
    $preGwtErr = if ($localTarget) { Get-LogSnapshot $gwtErrLog } else { $null }
    $runStart = Get-Date

    $pyOut = Join-Path $StateDir "verify-stdout.json"
    $pyErrFile = Join-Path $StateDir "verify-stderr.txt"
    Remove-Item $pyOut, $pyErrFile -Force -ErrorAction SilentlyContinue
    $pyProc = Start-Process -FilePath $py -WorkingDirectory $StateDir -PassThru -NoNewWindow `
        -RedirectStandardOutput $pyOut -RedirectStandardError $pyErrFile `
        -ArgumentList @(('"' + $scriptPath + '"'), ('--args-file="' + $argsFile + '"'))
    $null = $pyProc.Handle   # cache the handle now or ExitCode is unreadable after exit (PS 5.1)
    $pyDeadline = (Get-Date).AddSeconds($verifyBudget)
    while (-not $pyProc.HasExited -and (Get-Date) -lt $pyDeadline) { Start-Sleep -Milliseconds 400 }

    # The args file carries the login password (-Password rides it) - never
    # leave that on disk. The helper parses it in its first moments, so by
    # now it has been consumed on every path (kill included) and can go.
    Remove-Item $argsFile -Force -ErrorAction SilentlyContinue

    if (-not $pyProc.HasExited) {
        # taskkill /T takes the whole tree down: python -> node driver ->
        # (non-session) Chromium. A session Chromium is NOT a descendant -
        # it is stopped explicitly below, because it still holds the wedged
        # page and would hang the next verify -Session the same way. The
        # absolute path dodges PATH shadowing, and the kill is VERIFIED -
        # claiming "killed" while the tree survives (access denied etc.)
        # would be worse than the hang itself.
        & (Join-Path $env:SystemRoot "System32\taskkill.exe") /T /F /PID $pyProc.Id *> $null
        $killWait = (Get-Date).AddSeconds(5)
        while (-not $pyProc.HasExited -and (Get-Date) -lt $killWait) { Start-Sleep -Milliseconds 200 }
        Write-Host ""
        if ($pyProc.HasExited) {
            Bad "verify did not finish within $verifyBudget s - the Playwright run was KILLED by the watchdog."
        } else {
            Bad "verify did not finish within $verifyBudget s - and the watchdog could NOT kill python PID $($pyProc.Id) (still alive; kill it manually: taskkill /T /F /PID $($pyProc.Id))."
        }
        $phaseTxt = (Read-FileText (Join-Path $StateDir "$outStem-phase.txt")).Trim()
        $hungStep = ""
        if ($phaseTxt -match '^(\d+)s\t(.*)$') {
            $hungStep = $Matches[2]
            Info "Hung step  : $hungStep  (entered at t+$($Matches[1]) s, killed at t+$verifyBudget s)"
        } elseif ($phaseTxt) {
            $hungStep = $phaseTxt
            Info "Hung step  : $phaseTxt"
        }
        Info "This usually means the page WEDGED the web client (a form that blocks the browser's renderer)."
        Info "The app SERVER is typically fine - fix the form; do not chase Playwright, Chromium or machine load."
        $kept = @()
        foreach ($af in @($loginShot, "$outStem-app.png", $openShot, $clickShot,
                          $dblShot, $doShot, $domFile)) {
            $ap = Join-Path $StateDir $af
            if (Test-Path $ap) { $kept += "$af ($([math]::Round((Get-Item $ap).Length / 1KB, 1)) KB)" }
        }
        # screenshot:<name> steps write <stem>-<name>.png at their point of
        # the chain - list the ones THIS run wrote before the kill as well
        # (by write time, so another stem sharing the prefix cannot leak in).
        $known = @($loginShot, "$outStem-app.png", $openShot, $clickShot, $dblShot, $doShot)
        foreach ($f in @(Get-ChildItem -LiteralPath $StateDir -Filter "$outStem-*.png" -File -ErrorAction SilentlyContinue |
                         Where-Object { $_.LastWriteTime -ge $runStart -and ($known -notcontains $_.Name) })) {
            $kept += "$($f.Name) ($([math]::Round($f.Length / 1KB, 1)) KB)"
        }
        if ($kept.Count) { Info "Artifacts written before the hang: $($kept -join ', ') (in $StateDir)" }
        else { Info "Artifacts: none were written before the hang (it hit before the first screenshot)." }
        $consoleTail = @(Tail-Text (Read-FileText (Join-Path $StateDir "$outStem-console.txt")) 8)
        if ($consoleTail.Count -and ($consoleTail -join '').Trim()) {
            Info "Browser console tail ($outStem-console.txt):"
            $consoleTail | ForEach-Object { Write-Host "    $_" }
        } else {
            Info "Browser console: empty so far (a renderer stuck in a busy loop emits nothing)."
        }
        # An overrun is a load that never completed - the web client's server
        # side usually knows why: what it logged during the run.
        Warn "Load timeout - the whole run overran its $verifyBudget s budget$(if ($hungStep) { " while: $hungStep" })"
        if ($localTarget) { Show-WebClientErrorLog $gwtErrLog $preGwtErr }
        else { Info "(-Url targets another server: read ITS tomcat/logs/gwtlog-err.log - the web client's error log - for what happened during the run.)" }
        if ($Session -and (Test-Path $PwSessionPid)) {
            Stop-Tracked $PwSessionPid @() "Persistent verify-session browser (it kept the wedged page)"
            Info "Session browser stopped - reopen with 'verify -Session' after fixing the form."
        }
        # A hung run is a TOOL failure, not a failed check - -AllowWarnings
        # must not convert it to 0.
        exit 1
    }
    $pyExit = $pyProc.ExitCode
    $jsonText = Read-FileText $pyOut

    $r = $null
    try { $r = $jsonText | ConvertFrom-Json } catch { }
    if (-not $r) {
        Bad "verify_playwright.py did not return parseable JSON (exit $pyExit). Raw output:"
        Write-Host $jsonText
        $errTail = @(Tail-Text (Read-FileText $pyErrFile) 15)
        if ($errTail.Count -and ($errTail -join '').Trim()) {
            Info "stderr tail (verify-stderr.txt):"
            $errTail | ForEach-Object { Write-Host "    $_" }
        }
        # A tool/protocol failure, not a failed check - -AllowWarnings
        # (report-only for CHECKS) must not turn an unusable run into 0.
        exit 1
    }
    # The helper's TOOL-failure envelope: exit 2 with a minimal {"error": ...}
    # JSON (playwright module missing, unreadable staged open-script file) -
    # distinguishable from a full run by the missing 'artifacts' block (a
    # full result always carries it; a full run that hit an error exits 1).
    # Same rule as above: never let -AllowWarnings convert it to 0.
    if ($pyExit -eq 2 -or -not $r.PSObject.Properties['artifacts']) {
        Bad "verify_playwright.py reported a tool failure (exit $pyExit): $($r.error)"
        exit 1
    }

    Write-Host ""
    if ($r.session -and $r.session.requested) {
        $sessionNote = if ($r.session.navigated) { 'page (re)navigated to the target URL' }
        elseif ($r.open -and $r.open.requested) { 'continued the live page, then -OpenScript re-navigated it (fresh page, fresh JS/CSS)' }
        else { 'continued the live page - no reload, previous state (open form, JS/CSS as loaded) intact; add -Reload to pick up edited web resources' }
        Info "Session : $sessionNote"
    }
    if ($r.title) { Info "Page title : $($r.title)" }
    if (Test-Path $r.artifacts.login_screenshot) {
        $kb = [math]::Round((Get-Item $r.artifacts.login_screenshot).Length / 1KB, 1)
        Ok "Login screenshot      : $($r.artifacts.login_screenshot) ($kb KB)"
    }
    if (Test-Path $r.artifacts.app_screenshot) {
        $kb = [math]::Round((Get-Item $r.artifacts.app_screenshot).Length / 1KB, 1)
        $tag = if ($r.logged_in) { "authenticated UI" } else { "post-submit state" }
        Ok "App screenshot ($tag) : $($r.artifacts.app_screenshot) ($kb KB)"
    }
    if ($r.open -and $r.open.requested) {
        if (Test-Path $r.artifacts.open_screenshot) {
            $kb = [math]::Round((Get-Item $r.artifacts.open_screenshot).Length / 1KB, 1)
            Ok "Open screenshot       : $($r.artifacts.open_screenshot) ($kb KB)"
        }
        if ($r.open.error) {
            Bad "Direct form open failed: $($r.open.error)"
            $checkFails.Add("direct form open failed")
        } else {
            $tag = if ($r.open.reloaded) { " (after one /push-notification reload)" } else { "" }
            Ok "Open script executed - landed on $($r.open.landed_url)$tag"
            # DOM ground truth: which form is really on screen. The -OpenExpect
            # text search alone is satisfiable by the same string in any grid
            # of any form (measured: the app's own onWebClientStarted overrode
            # the direct open, and a dashboard grid's copy of the text passed
            # as [OK] while the requested card never opened) - so the verdict
            # below compares the form the script names with the active tab /
            # visible lsfusion-form sIDs, and a found expect on the WRONG form
            # is reported as a warning, not a pass.
            $vForms = @($r.open.visible_forms)
            $oTabs  = @($r.open.open_tabs)
            $frontParts = @()
            if ($r.open.active_tab) { $frontParts += "tab '$($r.open.active_tab)'" }
            if ($vForms.Count)      { $frontParts += "visible sID(s): $($vForms -join ', ')" }
            if ($frontParts.Count) {
                $tabsNote = if ($oTabs.Count -gt 1) { "; all open tabs: $($oTabs -join ' | ')" } else { "" }
                Info "Active form : $($frontParts -join '; ')$tabsNote"
            }
            $sNames = @(@($r.open.script_forms) | ForEach-Object { $_.name })
            $openVerdict = "$($r.open.form_match)"
            $wrongForm = $false
            switch ($openVerdict) {
                'match' {
                    $basisNote = if ($r.open.form_basis) { " - $($r.open.form_basis)" } else { "" }
                    Ok "Open check: the script's form is on screen ('$($r.open.form_matched)'$basisNote)."
                }
                'probable' {
                    # An auto form is on screen for a SHOW EDIT/LIST <Class> -
                    # consistent, but auto forms don't expose their class in
                    # the DOM, so an unrelated EDIT would look identical.
                    # Only a scoped -OpenExpect hit (below) upgrades this to
                    # a verified pass.
                    Info "Open check: $($r.open.form_basis) - CONSISTENT with the script's '$($r.open.form_matched)', but circumstantial. It is verified only if the -OpenExpect text is found INSIDE that form; without -OpenExpect judge $openShot."
                }
                'open-inactive' {
                    $wrongForm = $true
                    Warn "Open check: the script's form ('$($sNames -join "', '")') appears to be open but NOT on screen - another form was activated over it (typically the app's own startup action, e.g. onWebClientStarted). The screenshot and any -OpenExpect text reflect the ACTIVE form, not the script's."
                }
                'not-open' {
                    $wrongForm = $true
                    Warn "Open check: nothing matching the script's form ('$($sNames -join "', '")') is open - the direct open did not take effect (typical cause: the app's own startup action, e.g. onWebClientStarted, opened/activated another form over it). If the form is merely named/captioned differently than the script mention, ignore this and judge $openShot."
                }
                default {
                    if ($sNames.Count) { Info "Open check: could not read (or re-confirm) the form state from the DOM - judge $openShot." }
                    else { Info "Open check: the script names no form directly (no SHOW/DIALOG/ACTIVATE in it - e.g. it calls a project action), so the opened-form identity is not cross-checked." }
                }
            }
            if ($wrongForm) { $checkFails.Add("open check: the script's form is not on screen") }
            if ($r.open.expect) {
                $positiveVerdict = ($openVerdict -eq 'match' -or $openVerdict -eq 'probable')
                # Set when the text WAS found but outside / not scopeable to
                # the opened form - the states the tab-caption diagnosis below
                # applies to (a not-found miss cannot be a tab-caption hit:
                # tab captions are visible text, a page-wide probe finds them).
                $expectFoundOffForm = $false
                if ($r.open.expect_found) {
                    $whereNote = if ("$($r.open.expect_where)" -eq 'input-value') { "as the VALUE of a visible input - a form field shows it; it is not a text node" } else { "as visible text" }
                    if ($wrongForm) {
                        $expectFoundOffForm = $true
                        Warn "Expected text '$($r.open.expect)' was found ($whereNote) - but the script's form is NOT what is on screen (see the open check above), so the match comes from ANOTHER form (e.g. the same string in a grid). NOT a pass - judge $openShot."
                    } elseif ($positiveVerdict -and "$($r.open.expect_scope)" -eq 'form') {
                        $pin = if ($openVerdict -eq 'probable') { " - together with the open check above this pins that form as the script's" } else { "" }
                        Ok "Expected text '$($r.open.expect)' found ($whereNote) INSIDE the opened form's DOM subtree$pin."
                    } elseif ($openVerdict -eq 'match') {
                        # Caption-matched form = no element identity, so the
                        # hit is page-wide and COULD belong to another visible
                        # form/window. Under the strict contract an unscoped
                        # hit is unverified, not a pass.
                        $expectFoundOffForm = $true
                        Warn "Expected text '$($r.open.expect)' was found ($whereNote) on the page, but the form was matched by tab caption only, so the hit could not be scoped to it - UNVERIFIED; judge $openShot (or -AllowWarnings if that run must exit 0)."
                        $checkFails.Add("expect not scopeable (form matched by caption only)")
                    } elseif ($openVerdict -eq 'probable') {
                        $expectFoundOffForm = $true
                        Warn "Expected text '$($r.open.expect)' was found ($whereNote) on the page, but could not be scoped to the circumstantially matched form (no single form element to scope to) - it does NOT verify the open; judge $openShot."
                        $checkFails.Add("expect not verifiable against the circumstantially matched form")
                    } elseif ($sNames.Count) {
                        # The script names concrete forms but the cross-check
                        # could not run or confirm - a page-wide hit may be the
                        # very wrong-form false positive; never present it as
                        # a pass.
                        $expectFoundOffForm = $true
                        Warn "Expected text '$($r.open.expect)' was found ($whereNote) on the page, but the opened-form cross-check could not run or confirm (see above) - UNVERIFIED, the hit may come from another form; judge $openShot."
                        $checkFails.Add("expect found but UNVERIFIED (form state unreadable)")
                    } else {
                        # No form named in the script: nothing stronger than a
                        # page-wide claim exists - say exactly that.
                        Ok "Expected text '$($r.open.expect)' found ($whereNote) on the page - the opened-form identity is not cross-checkable for this script (no SHOW/DIALOG/ACTIVATE in it), confirm via $openShot."
                    }
                }
                elseif ($positiveVerdict -and $r.open.expect_found_elsewhere) {
                    $expectFoundOffForm = $true
                    Warn "Expected text '$($r.open.expect)' is on the page but NOT inside the opened form ('$($r.open.form_matched)') - it belongs to another form/window (the same string elsewhere is the very false positive this check exists for). NOT a pass - judge $openShot."
                    $checkFails.Add("expected text only OUTSIDE the opened form")
                }
                else {
                    Warn "Expected text '$($r.open.expect)' NOT found - neither as visible text nor as any visible input's value. Check $openShot (caption may differ / form may be empty)."
                    $checkFails.Add("expected text '$($r.open.expect)' not found")
                }
                # The single commonest cause of the off-form states above,
                # named explicitly (measured to cost repeated runs otherwise):
                # the expect text is the FORM'S OWN CAPTION. Captions render in
                # the docked-tab strip (and the navigator), which sit OUTSIDE
                # the form's [lsfusion-form] subtree, so a caption can never
                # verify the open - even when the right form is on screen.
                if ($expectFoundOffForm) {
                    $expNorm = ("$($r.open.expect)" -replace '\s+', ' ').Trim()
                    $tabHit = @($r.open.open_tabs) | Where-Object { $_ -and $expNorm -and (("$_" -replace '\s+', ' ').Trim()).ToLowerInvariant().Contains($expNorm.ToLowerInvariant()) } | Select-Object -First 1
                    if ($tabHit) {
                        Info "Likely cause: the expect text matches the caption of the docked tab '$tabHit' - a form's caption lives on the TAB, outside the form's subtree, so don't use it as -OpenExpect. Assert text that renders INSIDE the form instead: a container/panel caption or a known data value."
                    }
                }
            }
        }
    }
    if ($r.click -and $r.click.requested) {
        if (Test-Path $r.artifacts.click_screenshot) {
            $kb = [math]::Round((Get-Item $r.artifacts.click_screenshot).Length / 1KB, 1)
            Ok "Click screenshot      : $($r.artifacts.click_screenshot) ($kb KB)"
        }
        if ($r.click.error) {
            # First line only: the rest of the Playwright message is the
            # actionability call log, which the classification below already
            # summarizes (the full text stays in the JSON on stdout).
            Warn "Click-through failed after [$($r.click.clicked -join ' > ')]: $(@($r.click.error -split "`r?`n")[0])"
            $checkFails.Add("click-through failed")
            $seg = if ($r.click.failed_segment) { $r.click.failed_segment } else { $Click }
            switch ("$($r.click.reason)") {
                'not_found' {
                    Warn "No element with visible text '$seg' - the caption is simply different (captions are locale/data-dependent)."
                }
                'intercepted' {
                    Warn "Element '$seg' WAS found and visible, but another element intercepted every click: $($r.click.blocked_by)"
                    Warn "That is a loading overlay / sliding panel / hover popup on top - even a forced click did not land. Check $clickShot for what was covering it; retry, or reach the target with -Do 'click:<css selector>'."
                }
                'not_enabled' {
                    Warn "Element '$seg' was found and visible but stayed DISABLED - for native lsFusion controls that usually means a SERVER-side state (DISABLEIF / readonly / permissions; commonly: a value typed just before was never committed); CUSTOM/React components may also disable purely client-side."
                }
                'not_visible' {
                    Warn "Element '$seg' exists in the DOM but its text is not visible (icon-only navigator entry or a collapsed panel) - text-based -Click cannot hit it. Click it via -Do 'click:<css selector>' (e.g. by lsfusion-container attribute from $domFile)."
                }
                default {
                    # Unclassified actionability failure - the truncated first
                    # line is not enough here, so show Playwright's full log.
                    Warn "The element was found but never became clickable. Full Playwright log:"
                    @($r.click.error -split "`r?`n") | ForEach-Object { Write-Host "    $_" }
                }
            }
            if ($r.click.available) {
                if ($r.click.available.visible.Count) {
                    Info "Clickable navigator captions on this page: $($r.click.available.visible -join ' | ')"
                }
                if ($r.click.available.icon_only.Count) {
                    Info "Icon-only entries (text hidden - NOT clickable by text): $($r.click.available.icon_only -join ' | ')"
                }
                Info "(Full failure-time DOM: $domFile)"
            }
        } elseif ($r.click.clicked.Count) {
            Ok "Clicked through: $($r.click.clicked -join ' > ')"
        }
        if ($r.click.forced.Count) {
            Warn "Segment(s) [$($r.click.forced -join ', ')] needed a FORCED click (an overlay was intercepting; hit-target check bypassed) - trust $clickShot over this report for what actually opened."
        }
    }
    if ($r.double_click -and $r.double_click.requested) {
        if (Test-Path $r.artifacts.dblclick_screenshot) {
            $kb = [math]::Round((Get-Item $r.artifacts.dblclick_screenshot).Length / 1KB, 1)
            Ok "Double-click screenshot : $($r.artifacts.dblclick_screenshot) ($kb KB)"
        }
        if ($r.double_click.error) {
            Warn "Double-click failed: $(@($r.double_click.error -split "`r?`n")[0])"
            $checkFails.Add("double-click failed")
            switch ("$($r.double_click.reason)") {
                'not_found'   { Warn "No cell with visible text '$DoubleClick' - row text is locale/data-dependent; check $dblShot for the actual grid text." }
                'intercepted' { Warn "Row found, but clicks were intercepted by: $($r.double_click.blocked_by) - likely a loading overlay; check $dblShot and retry." }
                'not_enabled' { Warn "Row/cell found but stayed DISABLED (for native lsFusion controls usually a server-side DISABLEIF / readonly state) - check $dblShot." }
                'not_visible' { Warn "The matched text exists but is not visible (hidden column / virtualized row?) - check $dblShot; scroll or filter first via -Do." }
                default       { Warn "Row found but never became clickable - check $dblShot." }
            }
        } elseif ($r.double_click.target) {
            # The gesture landed. What lsFusion did with it is decided per
            # cell (web client GKeyStroke.isEditObjectEvent): an EDITABLE
            # cell starts its in-place editor (CHANGE), a read-only cell of
            # an object whose class has an edit form opens that form
            # (editObject), a CHANGEMOUSE binding runs its own action, a
            # CUSTOM renderer decides itself. Measured 2026-09-07: the same
            # call opened an editor on an editable grid and the auto EDIT
            # form on that grid shown READONLY - so the outcome is reported,
            # never assumed.
            $dc = $r.double_click
            $opened = @($dc.opened_forms | Where-Object { $_ })
            $tabNote = if ($dc.active_tab) { " (active tab '$($dc.active_tab)')" } else { "" }
            switch ("$($dc.outcome)") {
                'form' {
                    $what = if ($opened.Count) { "form $($opened -join ', ')" } else { "a form instance (sID unreadable)" }
                    Ok "Double-click on '$($dc.target)' opened $what$tabNote - $dblShot"
                }
                'editor' {
                    Warn "Double-click on '$($dc.target)' opened an IN-PLACE EDITOR ($($dc.editor)) - NO form opened. The cell is editable, so lsFusion starts cell editing there; a double-click opens the object's edit form only on a read-only cell (or through an explicit CHANGEMOUSE binding). For a deterministic card open use -OpenScript ""FOR Shop.name(Shop.Item i) = 'Coffee beans' DO SHOW EDIT Shop.Item = i WINDOW;"" with -OpenExpect."
                }
                'none' {
                    Warn "Double-click on '$($dc.target)' produced NO visible reaction (no form opened, no editor) - a CUSTOM renderer, an action without a double-click binding, or a cell the platform ignores; check $dblShot."
                }
                default {
                    Warn "Double-click on '$($dc.target)' was delivered, but the outcome could not be classified (form state unreadable) - judge $dblShot yourself."
                }
            }
            if ($dc.expect) {
                if ($dc.expect_found) {
                    Ok "Double-click expect: '$($dc.expect)' found ($($dc.expect_where)) on the form the double-click opened."
                } else {
                    $hint = if ($dc.expect_found_elsewhere) { " The text IS on the page, but not on a form this double-click opened - that does not count." } else { "" }
                    Warn "Double-click expect: '$($dc.expect)' NOT satisfied - no form opened by the double-click has that sID, tab caption, or text.$hint"
                    $checkFails.Add("double-click expect '$($dc.expect)' not satisfied")
                }
            }
        }
        if ($r.double_click.forced) {
            Warn "The double-click needed FORCE (an overlay was intercepting; hit-target check bypassed) - trust $dblShot for what actually opened."
        }
    }
    if ($r.do -and $r.do.requested) {
        foreach ($s in $r.do.steps) {
            if ($s.ok) { Ok "do: $($s.action)$(if ($s.detail) { "  ->  $($s.detail)" })" }
            else {
                Warn "do FAILED: $($s.action) - $($s.detail)"
                $act = "$($s.action)"
                if ($act.Length -gt 60) { $act = $act.Substring(0, 57) + "..." }
                $checkFails.Add("do step failed: $act")
            }
        }
        if ($r.do.error) { Warn "-Do chain stopped at the first failure; remaining steps were skipped." }
        if (Test-Path $r.artifacts.do_screenshot) {
            $kb = [math]::Round((Get-Item $r.artifacts.do_screenshot).Length / 1KB, 1)
            Ok "Do screenshot         : $($r.artifacts.do_screenshot) ($kb KB)"
        }
    }
    Info "Open the PNGs with the Read tool to see what was rendered."

    $errText = "$($r.error)"
    if ($errText -like 'navigation failed:*' -or $errText -like 'login page did not render*') {
        # Nothing landed, or a /login page never rendered its form - a
        # login/landing verdict would be fiction here (the 'no login form =
        # devmode auto-authenticated' reading below would even sound like
        # a pass); the Playwright error below carries the outcome.
        $why = if ($errText -like 'navigation failed:*') { "the navigation never completed" } else { "the login page never rendered its form" }
        Info "Landing page: not judged - $why (see below)."
    } elseif ($r.login_attempted) {
        if ($r.logged_in) { Ok "Login flow succeeded as '$vUser' - the authenticated screenshot shows the app." }
        else {
            Warn "Login was attempted but the password field is still visible - check credentials (-User/-Password) and the login screenshot."
            $checkFails.Add("login failed")
        }
    } elseif ((-not $ScriptBound.ContainsKey("Url")) -and (Test-ServerDevmodeOff $cfg)) {
        # The LOCAL server runs devmode-off, so a login form was EXPECTED -
        # not seeing one is a failure of the promised login flow, not a pass.
        # (An explicit -Url targets a foreign server whose devmode state the
        # local launch line says nothing about - no expectation there.)
        Warn "No login form appeared although the server runs with devmode OFF - the page may not have rendered; check $loginShot and the error above."
        $checkFails.Add("no login form (devmode off)")
    } else {
        Ok "No login form on the landing page - devmode auto-authenticated as '$($cfg.adminUser)', the screenshot shows the running app."
    }

    # Uncaught page exceptions, each as its own line BEFORE the custom-view
    # diagnoses: they are the cause those diagnoses usually trace back to.
    # Playwright reports them separately from console messages ('pageerror'),
    # so until the helper recorded them a web resource that died with a
    # SyntaxError left no trace in the console dump - only the later "'X' is
    # not a component" it caused. The helper writes them as [pageerror]
    # lines, with the resource and 1-based position after '@' when the CDP
    # event carried them (a compile-time error has no stack, so that
    # location is the only thing naming the file).
    $pgErrs = @(); if ($r.PSObject.Properties['page_errors']) { $pgErrs = @($r.page_errors) }
    foreach ($pe in $pgErrs) {
        $peLines = @("$($pe.message)" -split "`r?`n")
        $times = if ([int]$pe.count -gt 1) { " (x$($pe.count))" } else { "" }
        $more = if ($peLines.Count -gt 1) { " [JS stack: $($r.artifacts.console)]" } else { "" }
        Warn "Uncaught page exception$($times): $($peLines[0])$more"
    }
    if ($pgErrs.Count) {
        Info "An uncaught exception is a script that DIED at that point: a SyntaxError while a web resource loads means the WHOLE file never ran (nothing it defines exists on the page); a runtime error at a file's top level stops it at that statement (what came before it did run); one raised inside a handler aborted just that handler. The resource and position follow '@' (1-based, as DevTools shows them). These are the red lines of the browser's own console; the console.* lines counted below are the other kind."
    }

    # Custom-view failures out of the console, each as its own diagnosis line
    # BEFORE the bare counter - the typical way a CUSTOM/React view fails is
    # exactly this: the form opens fine, the container renders empty (plus a
    # short inline error), and the only real evidence is a console line.
    # Two platform-pinned shapes (extracted by the python helper):
    #   jsx-transform - a broken .jsx is served as a console.error stub
    #                   instead of its script, so the component function is
    #                   never defined (message carries the Babel error and
    #                   source position; an init resource logs it once per
    #                   page load, hence the xN);
    #   custom-view   - render-time "lsFusion custom view: ..." errors, e.g.
    #                   '<fn>' is not a component when the function is missing.
    $cvErrs = @(); if ($r.PSObject.Properties['custom_view_errors']) { $cvErrs = @($r.custom_view_errors) }
    $sawJsxFail = $false
    $sawNotComponent = $false
    $notComponentNames = @()
    foreach ($cv in $cvErrs) {
        $cvLines = @("$($cv.message)" -split "`r?`n")
        $times = if ([int]$cv.count -gt 1) { " (x$($cv.count))" } else { "" }
        if ("$($cv.kind)" -eq 'jsx-transform') {
            $sawJsxFail = $true
            # A multi-line transform message is the Babel error + its source
            # code frame; only the first line fits the report.
            $more = if ($cvLines.Count -gt 1) { " [full message with the source frame: $($r.artifacts.console)]" } else { "" }
            Warn ".jsx transform FAILED$($times): $($cvLines[0])$more"
        } else {
            if ("$($cv.message)" -match "'([^']+)' is not a component") { $sawNotComponent = $true; $notComponentNames += $Matches[1] }
            elseif ("$($cv.message)" -match 'is not a component') { $sawNotComponent = $true }
            $more = if ($cvLines.Count -gt 1) { " [full message: $($r.artifacts.console)]" } else { "" }
            Warn "Custom view error$($times): $($cvLines[0])$more"
        }
    }
    if ($sawJsxFail) {
        Info "A broken .jsx is served as that console-error stub INSTEAD of its script, so the component function never gets defined: a container's React custom using it renders EMPTY except a short inline error - that blank area on the screenshot is THIS failure, not a layout or data problem; an object group's CUSTOM using it is not registered as reactView, so the web client looks for a classic render function of that name and fails the form ('Field <fn> not found'). Fix the .jsx at the position in the message and re-run once the fix reached the server's classpath copy - devmode mirrors src\main\resources into target\classes within seconds (see the 'Source mirroring' line start-server printed; a copy that failed is logged once as 'FilesChangeWatcher processFile error' in the server log and not retried - save the file again); no restart needed."
    } elseif ($sawNotComponent) {
        Info "The named function is not a drawable component on this page: typo in the .lsf 'custom'/CUSTOM name, the defining web resource not loaded/registered, or its script died earlier (then the cause is usually a line above or in $($r.artifacts.console)). The affected container renders EMPTY except a short inline error."
        if ($pgErrs.Count) {
            # Correlate by name before blaming: a resource is conventionally
            # named after the component it defines (web/init/BrokenView.jsx
            # -> 'BrokenView'), so an exception located in a file of that
            # exact stem comes from the file that should have defined it -
            # or the message names the identifier outright ('X is not
            # defined'). Exact matches only (Test-PageErrorNamesComponent);
            # an unrelated exception is only something to check, not the cause.
            $named = @()
            foreach ($n in $notComponentNames) {
                foreach ($pe in $pgErrs) {
                    $first = @("$($pe.message)" -split "`r?`n")[0]
                    if (Test-PageErrorNamesComponent $first $n) { $named += $n; break }
                }
            }
            if ($named.Count) {
                Info "The uncaught page exception above located in a file named '$($named -join "', '")' (or naming that identifier) comes from the resource that should define that component - it died before defining it (a file that fails to compile defines nothing)."
            } else {
                Info "Check whether one of the uncaught page exceptions above comes from the resource meant to define it (the location after '@' names the file): a file that dies before defining the function is the usual cause; an unrelated exception is not."
            }
        }
    } elseif ($cvErrs.Count) {
        Info "A custom (React) view reported a render-time error - its container has likely rendered empty or wrong; the message above (full text in $($r.artifacts.console)) is the diagnosis, not the screenshot."
    }
    if ($r.console_errors -gt 0) {
        # Diagnostics, not an assertion: console errors are reported but do
        # not flip the exit code (apps routinely log noise there); the
        # uncaught-exception and custom-view lines above are included in
        # this count.
        Warn "Browser console reported $($r.console_errors) error(s) (console.error + uncaught exceptions) - see $($r.artifacts.console)."
    }
    if ($r.error) {
        Bad "Playwright reported: $($r.error)"
        $checkFails.Add("playwright error")
    }
    # Page loads that ran out of time (helper-recorded: the navigation without
    # a 'load' event, a /login page that never rendered its form, the direct
    # open that never reached /main, a 'Loading' indicator that stayed on
    # screen 60 s). Each is named, then the web client's error log follows -
    # a load that never completes is usually explained on the web client's
    # server side (a client-reported exception, a failed resource) while the
    # browser console shows nothing. Diagnostics: the timeouts that fail a
    # check (navigation, login, open) are already in $checkFails via their
    # own error; a stuck indicator alone does not flip the exit.
    $loadTimeouts = @(); if ($r.PSObject.Properties['load_timeouts']) { $loadTimeouts = @($r.load_timeouts) }
    if ($loadTimeouts.Count) {
        Write-Host ""
        foreach ($lt in $loadTimeouts) { Warn "Load timeout - $lt" }
        if ($localTarget) { Show-WebClientErrorLog $gwtErrLog $preGwtErr }
        else { Info "(-Url targets another server: read ITS tomcat/logs/gwtlog-err.log - the web client's error log - for what happened during the run.)" }
    }

    # STRICT exit contract: 0 = every requested check passed; 2 = at least
    # one check failed (or the run could not be judged). -AllowWarnings keeps
    # the old report-only behavior (always 0 unless the tool itself dies).
    if ($checkFails.Count) {
        Write-Host ""
        if ($AllowWarnings) {
            Warn "verify: $($checkFails.Count) check(s) FAILED ($($checkFails -join '; ')) - exiting 0 because -AllowWarnings."
        } else {
            Bad "verify FAILED: $($checkFails -join '; ')"
            Info "Strict exit (code 2) is the default so automation cannot mistake a failed check for a pass; pass -AllowWarnings for report-only exit 0."
            exit 2
        }
    }
}

# Whether the last-launched server runs with devmode OFF. The actual launch
# line is the authority (it survives a one-shot 'restart -NoDevMode' that
# config.json knows nothing about); the persisted config field is the
# fallback when no launch has happened yet. For duplicated -D flags the
# JVM honors the LAST occurrence, so read the last devmode= on the line -
# that also resolves a persisted -JvmArgs override correctly.
function Test-ServerDevmodeOff($cfg) {
    $launchFile = Join-Path $StateDir "launch-cmd.txt"
    if (Test-Path $launchFile) {
        $line = "$(Get-Content -Raw -Encoding UTF8 $launchFile)"
        $dm = [regex]::Matches($line, 'lsfusion\.server\.devmode=(true|false)')
        if ($dm.Count) { return ($dm[$dm.Count - 1].Groups[1].Value -eq 'false') }
    }
    return (($cfg.PSObject.Properties.Name -contains 'devMode') -and -not $cfg.devMode)
}

# Basic-auth headers for the /eval* endpoints. In devmode the header is
# attached ONLY when credentials were configured or explicitly passed:
# devmode auto-auth covers a no-header request, while any header present
# triggers a real credential check (see the fuller rationale in Cmd-Api).
# With devmode OFF the API always demands credentials, so the header is
# attached even with the default empty password (admin:).
function Get-EvalAuthHeaders($cfg) {
    $apiUser = if ($ScriptBound.ContainsKey("AdminUser"))     { $AdminUser }     else { $cfg.adminUser }
    $apiPass = if ($ScriptBound.ContainsKey("AdminPassword")) { $AdminPassword } else { $cfg.adminPassword }
    $headers = @{}
    if ($apiPass -or $ScriptBound.ContainsKey("AdminUser") -or $ScriptBound.ContainsKey("AdminPassword") -or (Test-ServerDevmodeOff $cfg)) {
        $auth = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($apiUser):$($apiPass)"))
        $headers["Authorization"] = "Basic $auth"
    }
    return $headers
}

# The error-response body of a failed Invoke-WebRequest - for a 500 it carries
# the server's actual parse/name/type error, which is the whole diagnosis.
# PS 5.1: the cmdlet usually stashes the body in ErrorDetails; the raw stream
# is a fallback (rewound first - the cmdlet may have read it already).
function Get-ErrorResponseBody($err) {
    if ($err.ErrorDetails -and $err.ErrorDetails.Message) { return $err.ErrorDetails.Message }
    $errResp = $err.Exception.Response
    if ($errResp) {
        try {
            $stream = $errResp.GetResponseStream()
            if ($stream -and $stream.CanSeek) { $stream.Position = 0 }
            if ($stream) {
                $sr = New-Object IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                return $sr.ReadToEnd()
            }
        } catch { }
    }
    return $null
}

# One lexical pass over .lsf text producing a same-length "shadow": selected
# token classes become spaces, line breaks are kept, so LINE:COL positions
# always match the original. Token classes follow the platform lexer
# (LsfLogics.g), because naive quote-scanning misparses real literals:
#   - comments: // to EOL, /* */ (a '/*' inside a line comment or a string
#     must not open a phantom block);
#   - strings: '...' with backslash escapes AND ${ ... } interpolation blocks
#     (brace-nested, backslash escapes, bare quotes are LEGAL inside - a
#     quote-scanner would cut '${f('x')}' short);
#   - raw strings: r'...' / R'...' has NO escapes (r'C:\' is a complete
#     literal - treating \ as an escape swallows the closing quote and
#     derails everything after), and the delimited form r<S>'...'<S> (S = a
#     special char) whose content may hold quotes and newlines. r/R counts
#     as a raw prefix only when it STARTS the token: the char before it in
#     the ORIGINAL text must not be [A-Za-z0-9_#] (else foor'x' / ##r'x'
#     would misparse).
function Get-LsfMaskedText([string]$text, [bool]$blankComments, [bool]$blankStrings) {
    $chars = $text.ToCharArray()
    $n = $chars.Length
    $i = 0
    while ($i -lt $n) {
        $c = $chars[$i]
        # --- comments -------------------------------------------------------
        if ($c -eq '/' -and ($i + 1) -lt $n -and $chars[$i + 1] -eq '/') {
            while ($i -lt $n -and $chars[$i] -ne "`n" -and $chars[$i] -ne "`r") {
                if ($blankComments) { $chars[$i] = ' ' }
                $i++
            }
            continue
        }
        if ($c -eq '/' -and ($i + 1) -lt $n -and $chars[$i + 1] -eq '*') {
            if ($blankComments) { $chars[$i] = ' '; $chars[$i + 1] = ' ' }
            $i += 2
            while ($i -lt $n) {
                if ($chars[$i] -eq '*' -and ($i + 1) -lt $n -and $chars[$i + 1] -eq '/') {
                    if ($blankComments) { $chars[$i] = ' '; $chars[$i + 1] = ' ' }
                    $i += 2
                    break
                }
                if ($blankComments -and $chars[$i] -ne "`r" -and $chars[$i] -ne "`n") { $chars[$i] = ' ' }
                $i++
            }
            continue
        }
        # --- inline Java code literals <{ ... }> ----------------------------
        # CODE_LITERAL is a single token ending at the FIRST '}>' (ANTLR's
        # nongreedy .*). Its content is Java and is blanked in EVERY mode,
        # not just $blankStrings: shadow consumers regex the COMMENT shadow
        # too (run()-declaration safety skip, the declaredHere name harvest),
        # and visible Java would feed them phantoms - a 'run() {}' inside a
        # Java comment would false-trigger the skip, a 'ghost() = ...' line
        # would fake a cross-file declaration and downgrade a real name
        # error to inconclusive. Positions still match (spaces).
        if ($c -eq '<' -and ($i + 1) -lt $n -and $chars[$i + 1] -eq '{') {
            $chars[$i] = ' '; $chars[$i + 1] = ' '
            $i += 2
            while ($i -lt $n) {
                if ($chars[$i] -eq '}' -and ($i + 1) -lt $n -and $chars[$i + 1] -eq '>') {
                    $chars[$i] = ' '; $chars[$i + 1] = ' '
                    $i += 2
                    break
                }
                if ($chars[$i] -ne "`r" -and $chars[$i] -ne "`n") { $chars[$i] = ' ' }
                $i++
            }
            continue
        }
        # --- raw strings ----------------------------------------------------
        if (($c -eq 'r' -or $c -eq 'R') -and (($i -eq 0) -or ("$($text[$i - 1])" -cnotmatch '[A-Za-z0-9_#]'))) {
            # simple form: r'...' - ends at the FIRST quote, no escapes
            if (($i + 1) -lt $n -and $chars[$i + 1] -eq "'") {
                if ($blankStrings) { $chars[$i] = ' '; $chars[$i + 1] = ' ' }
                $i += 2
                while ($i -lt $n -and $chars[$i] -ne "'") {
                    if ($blankStrings -and $chars[$i] -ne "`r" -and $chars[$i] -ne "`n") { $chars[$i] = ' ' }
                    $i++
                }
                if ($i -lt $n) { if ($blankStrings) { $chars[$i] = ' ' }; $i++ }
                continue
            }
            # delimited form: r<S>'...'<S>, S = RAW_STR_SPECIAL_CHAR (not a
            # letter/digit/_/space/newline/quote and not one of +*,=<>()[]{}#)
            if (($i + 2) -lt $n -and $chars[$i + 2] -eq "'") {
                $s = $chars[$i + 1]
                $specialOk = (-not [char]::IsLetterOrDigit($s)) -and ($s -ne '_') -and
                             ($s -ne ' ') -and ($s -ne "`t") -and ($s -ne "`n") -and ($s -ne "`r") -and
                             ($s -ne "'") -and ('+*,=<>()[]{}#'.IndexOf($s) -lt 0)
                if ($specialOk) {
                    if ($blankStrings) { $chars[$i] = ' '; $chars[$i + 1] = ' '; $chars[$i + 2] = ' ' }
                    $i += 3
                    while ($i -lt $n) {
                        if ($chars[$i] -eq "'" -and ($i + 1) -lt $n -and $chars[$i + 1] -eq $s) {
                            if ($blankStrings) { $chars[$i] = ' '; $chars[$i + 1] = ' ' }
                            $i += 2
                            break
                        }
                        if ($blankStrings -and $chars[$i] -ne "`r" -and $chars[$i] -ne "`n") { $chars[$i] = ' ' }
                        $i++
                    }
                    continue
                }
            }
        }
        # --- ordinary strings (escapes + ${...} interpolation) --------------
        if ($c -eq "'") {
            if ($blankStrings) { $chars[$i] = ' ' }
            $i++
            while ($i -lt $n) {
                $sc = $chars[$i]
                if ($sc -eq '\') {
                    if ($blankStrings) { $chars[$i] = ' ' }
                    $i++
                    if ($i -lt $n) {
                        if ($blankStrings -and $chars[$i] -ne "`r" -and $chars[$i] -ne "`n") { $chars[$i] = ' ' }
                        $i++
                    }
                    continue
                }
                if ($sc -eq '$' -and ($i + 1) -lt $n -and $chars[$i + 1] -eq '{') {
                    if ($blankStrings) { $chars[$i] = ' '; $chars[$i + 1] = ' ' }
                    $i += 2
                    $depth = 1
                    while ($i -lt $n -and $depth -gt 0) {
                        $bc = $chars[$i]
                        if ($bc -eq '\') {
                            if ($blankStrings) { $chars[$i] = ' ' }
                            $i++
                            if ($i -lt $n) {
                                if ($blankStrings -and $chars[$i] -ne "`r" -and $chars[$i] -ne "`n") { $chars[$i] = ' ' }
                                $i++
                            }
                            continue
                        }
                        if ($bc -eq '{') { $depth++ } elseif ($bc -eq '}') { $depth-- }
                        if ($blankStrings -and $bc -ne "`r" -and $bc -ne "`n") { $chars[$i] = ' ' }
                        $i++
                    }
                    continue
                }
                if ($sc -eq "'") {
                    if ($blankStrings) { $chars[$i] = ' ' }
                    $i++
                    break
                }
                if ($blankStrings -and $sc -ne "`r" -and $sc -ne "`n") { $chars[$i] = ' ' }
                $i++
            }
            continue
        }
        $i++
    }
    return -join $chars
}

# Comment-blanked shadow: comments become spaces; string literals stay put
# (eval error positions must match the file). CODE_LITERAL <{...}> is the
# one non-comment token also blanked - in every mode, see Get-LsfMaskedText.
function Get-CommentBlankedShadow([string]$text) {
    return Get-LsfMaskedText $text $true $false
}

# Structural shadow: comments AND every string-literal form become spaces.
# Structural scans (bracket balance, META/END counting, statement extents)
# must not see a '(' or an END living inside a caption string. Input may be
# raw text or an already comment-blanked shadow - same result.
function Get-StructuralShadow([string]$shadow) {
    return Get-LsfMaskedText $shadow $true $true
}

# Blank every statement that starts at $startPattern and ends at the first ';'
# sitting at bracket depth 0 relative to the match start. Depth-aware because
# @-instantiation arguments and EXTEND FORM event blocks legitimately carry
# ';' inside (...) / {... }. A statement with no such terminator (unbalanced
# file) is left in place - callers treat leftovers conservatively.
function Remove-DepthStatements([string]$s, [string]$startPattern) {
    $sb = New-Object System.Text.StringBuilder $s
    foreach ($m in [regex]::Matches($s, $startPattern)) {
        $depth = 0
        for ($i = $m.Index; $i -lt $s.Length; $i++) {
            $c = $s[$i]
            if ($c -eq '(' -or $c -eq '{' -or $c -eq '[') { $depth++ }
            elseif ($c -eq ')' -or $c -eq '}' -or $c -eq ']') { $depth-- }
            elseif ($c -eq ';' -and $depth -le 0) {
                for ($j = $m.Index; $j -le $i; $j++) {
                    if ($sb[$j] -ne "`r" -and $sb[$j] -ne "`n") { $sb[$j] = ' ' }
                }
                break
            }
        }
    }
    return $sb.ToString()
}

# How much of a file can /eval actually check. Works on the STRUCTURAL shadow.
# Blanks module headers, META...END definition blocks, @-instantiation
# statements and EXTEND FORM statements; whatever remains is the surface eval
# genuinely compiles. Residual=$false + any construct flag => a "restart-only"
# file (the typical main-file shape: all META + EXTEND FORM, where eval can
# catch neither ambiguity nor a constraint error).
# Deliberately conservative: nested METAs / inline @usages / DESIGN leave
# residue, and the file then just takes the normal eval path.
function Get-EvalCoverage([string]$structShadow) {
    $s = $structShadow
    # Token-level, NOT line-anchored: lsFusion newlines are ordinary token
    # separators, so 'p() = 1; END' with END mid-line is a perfectly legal
    # META closer - a line-start-only count would flag a false unclosed-META
    # FAIL on it. [regex] static calls are case-sensitive, matching the
    # case-sensitive keywords. Trade-off: END is also a DESIGN alignment
    # literal (alignment = END), which can only INFLATE MetaEnd - that can
    # mask an unclosed META (missed detection) but never produce a false
    # unclosed-META FAIL; the surplus direction is reported as a mere Warn,
    # and only for files that declare META at all.
    $metaOpen  = [regex]::Matches($s, '\bMETA\b').Count
    $metaEnd   = [regex]::Matches($s, '\bEND\b').Count
    $hasExtend = [regex]::IsMatch($s, '\bEXTEND\s+FORM\b')
    $hasUsage  = [regex]::IsMatch($s, '@[A-Za-z_]')
    # Headers out first (structural variant: every occurrence, no
    # well-formedness gate - this is coverage math, not eval input).
    $s = [regex]::Replace($s, '\b(MODULE|REQUIRE|NAMESPACE|PRIORITY)\b[^;]*;', ' ')
    # META bodies: lazy to the first END token (flat definitions; nested ones
    # or an alignment END inside the body leave residue - conservative).
    $s = [regex]::Replace($s, '(?s)\bMETA\b.*?\bEND\b[ \t]*;?', ' ')
    $s = Remove-DepthStatements $s '@[A-Za-z_]'
    $s = Remove-DepthStatements $s '\bEXTEND\s+FORM\b'
    return @{
        MetaOpen  = $metaOpen
        MetaEnd   = $metaEnd
        HasMeta   = ($metaOpen -gt 0)
        HasUsage  = $hasUsage
        HasExtend = $hasExtend
        Residual  = ($s -match '\S')
    }
}

# Blank out top-level module-header statements (MODULE / REQUIRE /
# NAMESPACE): eval compiles the text as a throwaway module that already
# depends on every loaded module, so those headers are both forbidden
# ("missing EOF at 'MODULE'") and unnecessary. PRIORITY is KEPT: the eval
# wrapper emits "MODULE <unique>; REQUIRE <every loaded module>;" and appends
# the text (EvalUtils.wrapScript), so a leading PRIORITY simply continues that
# header (grammar order: MODULE, REQUIRE, PRIORITY, NAMESPACE) and eval then
# applies the file's priority list as the module does (measured: a file
# with 'PRIORITY AmbA' using a name declared in both AmbA and AmbB passes;
# with the header stripped eval reported the ambiguity). NAMESPACE is not
# kept: it would put the throwaway module's declarations into the real
# module's namespace, next to the server's loaded copy of the same file -
# so the module's OWN-namespace precedence (it outranks the PRIORITY list
# at load time) is reproduced instead by -PriorityFirst <namespace>: the
# caller passes the module's namespace when the running server has it
# loaded, and it goes FIRST in the PRIORITY list - prepended to the kept
# statement, or as a new one right after REQUIRE; text is only ever added
# on a header line, so every line number below stays intact. Every
# replaced character becomes a space, so the LINE:COL positions in eval's
# errors still match the original file. Header extents
# come from the leading header block (Get-ModuleHeader: an anchored scan
# from the top of the comment-blanked shadow), so neither a ';' inside a
# comment nor a header-looking line inside a multi-line string literal can
# cut a REQUIRE list short, blank string content, or leave residue behind -
# and a header keyword deeper in the file is not a header: it stays in the
# posted text and fails eval's parse, as it fails the loader's.
function Strip-ModuleHeader([string]$text, [string]$PriorityFirst) {
    $chars = $text.ToCharArray()
    $blanked = @{}
    $ident = '[A-Za-z_][A-Za-z0-9_]*'
    $hdr = @(Get-ModuleHeader (Get-CommentBlankedShadow $text))
    foreach ($h in $hdr) {
        $kw = $h.Keyword
        if ($kw -eq 'PRIORITY') { continue }   # kept on purpose - see above
        # Blank only a WELL-FORMED statement, and only the FIRST of each
        # kind: a malformed one (a stray token in a REQUIRE list) or a
        # duplicate is left in place and fails the eval parse loudly (the
        # precheck FAIL branch explains that hint) - blanking it would
        # false-PASS a file the restart rejects. Order and duplicates are
        # also failed by precheck before eval, on the same parse.
        if ($blanked.ContainsKey($kw)) { continue }
        $bodyPattern = if ($kw -eq 'REQUIRE') { "^$ident(\s*,\s*$ident)*$" } else { "^$ident$" }
        if ($h.Body -notmatch $bodyPattern) { continue }
        $blanked[$kw] = $true
        for ($i = $h.Start; $i -le $h.End; $i++) {
            if ($chars[$i] -ne [char]"`r" -and $chars[$i] -ne [char]"`n") { $chars[$i] = [char]' ' }
        }
    }
    $out = -join $chars
    if ($PriorityFirst) {
        # The own namespace goes FIRST in the PRIORITY list: prepended to
        # the kept statement, else a new statement right after REQUIRE (or
        # MODULE) - where the grammar wants it, before the blanked NAMESPACE.
        $prio = @($hdr | Where-Object { $_.Keyword -eq 'PRIORITY' } | Select-Object -First 1)
        if ($prio.Count) {
            $out = $out.Insert($prio[0].Start + 8, " $PriorityFirst,")
        } else {
            $anchor = @($hdr | Where-Object { $_.Keyword -eq 'REQUIRE' -or $_.Keyword -eq 'MODULE' } | Select-Object -Last 1)
            if ($anchor.Count) { $out = $out.Insert($anchor[0].End + 1, " PRIORITY $PriorityFirst;") }
        }
    }
    return $out
}

# The leading module header block of a comment-blanked shadow: the MODULE /
# REQUIRE / PRIORITY / NAMESPACE statements in order of appearance, read
# from the top until the first other statement. Header statements precede
# every declaration and carry no string literals, so an anchored scan from
# the top can never mistake a header-looking line inside a multi-line string
# for a header, and needs no string masking. Order and duplicates are NOT
# judged here - the caller does (precheck fails them before eval). Each
# statement: Keyword; Body (the trimmed text between the keyword and ';');
# Start (index of the keyword); End (index of the ';').
function Get-ModuleHeader([string]$shadow) {
    $stmts = New-Object 'System.Collections.Generic.List[object]'
    $rx = New-Object System.Text.RegularExpressions.Regex '\G\s*(MODULE|REQUIRE|PRIORITY|NAMESPACE)\b([^;]*);'
    $pos = 0
    while ($true) {
        $m = $rx.Match($shadow, $pos)
        if (-not $m.Success) { break }
        $stmts.Add(@{ Keyword = $m.Groups[1].Value; Body = $m.Groups[2].Value.Trim(); Start = $m.Groups[1].Index; End = $m.Index + $m.Length - 1 })
        $pos = $m.Index + $m.Length
    }
    return $stmts
}

# Uri.EscapeDataString on .NET Framework (PS 5.1) throws on inputs longer
# than ~65,519 characters - escape big scripts in slices. Escaping is
# per-character, so any split point is safe except the middle of a surrogate
# pair, which the slicer steps over.
function ConvertTo-EscapedData([string]$s) {
    $chunk = 60000
    if ($s.Length -le $chunk) { return [uri]::EscapeDataString($s) }
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $s.Length) {
        $len = [Math]::Min($chunk, $s.Length - $i)
        if (($i + $len) -lt $s.Length -and [char]::IsHighSurrogate($s[$i + $len - 1])) { $len++ }
        $null = $sb.Append([uri]::EscapeDataString($s.Substring($i, $len)))
        $i += $len
    }
    return $sb.ToString()
}

function Cmd-Precheck {
    Head "Pre-check .lsf via eval (syntax + names, no restart)"
    $cfg = Get-ConfigOrFail

    # Resolve the file set: explicit -Files (absolute or project-relative),
    # else every .lsf under the same roots start-server puts on the classpath.
    $targets = @()
    if ($Files.Count) {
        # powershell.exe -File hands "-Files 'a','b'" over as ONE literal
        # string - split elements on commas so both invocation styles work
        # (an .lsf path with a comma in it is not a case worth supporting).
        foreach ($f in @($Files | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            $p = if ([IO.Path]::IsPathRooted($f)) { $f } else { Join-Path $ProjectDir $f }
            if (-not (Test-Path $p)) { throw "File not found: $p" }
            $targets += (Resolve-Path $p).Path
        }
    } else {
        $srcRoots = @(@("src\main\lsfusion", "src\main\resources") |
            ForEach-Object { Join-Path $ProjectDir $_ } | Where-Object { Test-Path $_ })
        if ($srcRoots.Count) {
            $targets = @($srcRoots | ForEach-Object {
                    Get-ChildItem $_ -Recurse -Filter *.lsf -ErrorAction SilentlyContinue
                } | ForEach-Object { $_.FullName })
        } else {
            $targets = @(Get-ChildItem $ProjectDir -File -Filter *.lsf -ErrorAction SilentlyContinue |
                ForEach-Object { $_.FullName })
        }
    }
    if (-not $targets.Count) { throw "No .lsf files to check. Pass them explicitly: precheck -Files 'src\main\lsfusion\MyModule.lsf'" }

    # The check IS a compile on the running server - without one there is
    # nothing to ask. (This also means names resolve against what that server
    # has LOADED: a REQUIRE added in this same edit session is fine - eval
    # depends on every loaded module - but a brand-new module's names exist
    # only after its first successful restart.)
    if (-not (Test-PortOpen $cfg.httpPort)) {
        Warn "No verdict: nothing is listening on the Action API port $($cfg.httpPort). precheck compiles against the RUNNING dev server - start it first: lsfdev.ps1 start-server. Exit code 3 = no verdict (not a statement about the files)."
        exit 3
    }
    # An open port only proves SOMETHING listens. If it is not this project's
    # tracked server (parallel-session port drift, a manually started
    # instance), name checks reflect whatever schema THAT server loaded -
    # worth a warning, not a refusal (a manually started server is a
    # legitimate target, exactly as it is for 'api').
    $ownerOk = $false
    if (Test-Path $ServerPid) {
        $sPid = 0
        if ([int]::TryParse((Get-Content $ServerPid -Raw -Encoding UTF8).Trim(), [ref]$sPid) -and (Process-Alive $sPid)) {
            $ownCmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$sPid" -ErrorAction SilentlyContinue).CommandLine
            if ($ownCmd -and $ownCmd.IndexOf("-Dlsfdev.project=$ProjectDir", [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                # The marked PID must also actually OWN the port - an alive
                # tracked server plus a foreign listener is still foreign.
                $ownerOk = ($sPid -in @(Get-PortPids $cfg.httpPort))
            }
        }
    }
    if (-not $ownerOk) {
        Warn "The listener on port $($cfg.httpPort) is not this project's tracked dev server (started by hand, or another session?) - name results reflect THAT server's loaded schema."
    }

    $headers = Get-EvalAuthHeaders $cfg
    # Whether a namespace is loaded on the running server - one tiny eval per
    # distinct namespace per run, cached: "PRIORITY <ns>; run() {}" compiles
    # iff the namespace exists ("namespace 'X' was not found in required
    # modules" otherwise). $null = no usable answer (transport problem).
    # Ordinal keys: namespaces are case-sensitive ('Sales' and 'sales' are
    # two namespaces), and a PowerShell hashtable literal is not.
    $nsLoadedCache = New-Object System.Collections.Hashtable ([System.StringComparer]::Ordinal)
    function Test-EvalNamespaceLoaded([string]$ns) {
        if ($nsLoadedCache.ContainsKey($ns)) { return $nsLoadedCache[$ns] }
        $verdict = $null
        try {
            $probe = ConvertTo-EscapedData "PRIORITY $ns;`r`nrun() {}"
            $null = Invoke-WebRequest -Uri "http://localhost:$($cfg.httpPort)/eval?script=$probe" -Method Post -Headers $headers -UseBasicParsing -TimeoutSec 30
            $verdict = $true
        } catch {
            $b = Get-ErrorResponseBody $_
            if ($b -and $b -cmatch "namespace '$([regex]::Escape($ns))' was not found in required modules") { $verdict = $false }
        }
        $nsLoadedCache[$ns] = $verdict
        return $verdict
    }
    Info "POST http://localhost:$($cfg.httpPort)/eval (statements mode), $($targets.Count) file(s)."
    Info "Verdicts: [OK] eval compiled it (syntax + names proven) | [FAIL] a real error in the code | [SKIP] eval cannot check it - a limitation of this pre-check, NOT an error | [WARN] an ambiguous name - eval resolves it against EVERY loaded module, the module only against its REQUIRE closure, so the full load decides - [SKIP] and [WARN] are each followed by [NEEDS DRYRUN]: the full module loader checks it (the summary prints the exact scoped 'dryrun' command)."
    Write-Host ""
    # Top-level names declared anywhere in THIS PROJECT (column-0
    # declarations and keyworded declarations, harvested off the
    # comment-blanked shadow of the selected files plus every .lsf under the
    # source roots). eval checks one file at a time against what the running
    # server has LOADED, so a name declared in a new or freshly edited module
    # legitimately comes back 'is not found' - a cross-file reference eval
    # cannot see, reported as [SKIP], never as a FAIL.
    # Ordinal dictionary, NOT a PS hashtable: hashtable keys are
    # case-insensitive, and lsFusion identifiers are not - CLASS 'NewProp'
    # must not swallow a genuine error on 'newProp'.
    # Ownership maps each identifier to the SET of full paths declaring it -
    # overloads legitimately live in several files, and a single-owner map
    # would let the last writer shadow the others (a same-name declaration in
    # the current file must not hide a cross-file overload). Full paths, not
    # leaves: two files can share a basename; the leaf is display-only.
    $harvest = New-Object 'System.Collections.Generic.List[string]'
    $harvestSeen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($t in $targets) { if ($harvestSeen.Add($t)) { $harvest.Add($t) } }
    # The same roots start-server puts on the classpath (Build-ServerClasspath
    # / the default target set above): the Maven source roots when they
    # exist, else the loose top-level .lsf files of a flat project - so a
    # targeted -Files run still sees its siblings' declarations and
    # namespaces.
    $harvestRoots = @(@("src\main\lsfusion", "src\main\resources") | ForEach-Object { Join-Path $ProjectDir $_ } | Where-Object { Test-Path $_ })
    $harvestFiles = @()
    if ($harvestRoots.Count) {
        $harvestFiles = @($harvestRoots | ForEach-Object { Get-ChildItem $_ -Recurse -Filter *.lsf -ErrorAction SilentlyContinue } | ForEach-Object { $_.FullName })
    } else {
        $harvestFiles = @(Get-ChildItem $ProjectDir -File -Filter *.lsf -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    }
    foreach ($f in $harvestFiles) {
        if ($harvestSeen.Add($f)) { $harvest.Add($f) }
    }
    $declaredHere = New-Object 'System.Collections.Generic.Dictionary[string,System.Collections.Generic.List[string]]' ([System.StringComparer]::Ordinal)
    # Namespace owners: <namespace> -> the files whose module lives in it
    # (the NAMESPACE header, else the module name). Tells whether a file's
    # namespace is SHARED with other project modules - then the module's
    # own-namespace precedence, which eval does not reproduce, can matter
    # (see the PASS caveat). Read from the leading header block, which an
    # anchored scan cannot confuse with string content (Get-ModuleHeader).
    $nsOwners = New-Object 'System.Collections.Generic.Dictionary[string,System.Collections.Generic.List[string]]' ([System.StringComparer]::Ordinal)
    foreach ($t in $harvest) {
        try {
            $sh = Get-CommentBlankedShadow ([IO.File]::ReadAllText($t))
            $fileNs = $null
            foreach ($h in @(Get-ModuleHeader $sh)) {
                if ($h.Keyword -eq 'MODULE' -and -not $fileNs -and $h.Body -cmatch '^[A-Za-z_][A-Za-z0-9_]*$') { $fileNs = $h.Body }
                if ($h.Keyword -eq 'NAMESPACE' -and $h.Body -cmatch '^[A-Za-z_][A-Za-z0-9_]*$') { $fileNs = $h.Body }
            }
            if ($fileNs) {
                if (-not $nsOwners.ContainsKey($fileNs)) {
                    $nsOwners[$fileNs] = New-Object 'System.Collections.Generic.List[string]'
                }
                if (-not $nsOwners[$fileNs].Contains($t)) { $nsOwners[$fileNs].Add($t) }
            }
            # Column-0 property/action declarations, plus keyworded top-level
            # declarations whose names travel cross-file: classes, forms,
            # groups, windows, tables, metacodes.
            $declMatches = @([regex]::Matches($sh, "(?m)^([a-z][A-Za-z0-9_]*)\s*(?:'(?:[^'\\]|\\.)*'\s*)?(?:\(|=)")) +
                           @([regex]::Matches($sh, '(?m)^(?:CLASS|FORM|GROUP|WINDOW|TABLE|META)\s+([A-Za-z_][A-Za-z0-9_]*)'))
            foreach ($dm in $declMatches) {
                $nm = $dm.Groups[1].Value
                if (-not $declaredHere.ContainsKey($nm)) {
                    $declaredHere[$nm] = New-Object 'System.Collections.Generic.List[string]'
                }
                if (-not $declaredHere[$nm].Contains($t)) { $declaredHere[$nm].Add($t) }
            }
        } catch { }
    }
    # Verdict classes - the whole point of the labels. [OK]: eval compiled
    # the file. [FAIL]: a REAL error in the code (parse error, unknown name,
    # unclosed META, missing header). [SKIP]: eval cannot check the file, or
    # the rest of it - a limitation of THIS pre-check, never a statement
    # about the code - always followed by [NEEDS DRYRUN], the loader that
    # does check it. Only [FAIL] makes the summary red / exit 1; a run whose
    # only findings are pre-check limitations ends in [NEEDS DRYRUN] with
    # exit 0. (Feedback: CLASS files and eval-crashing constructs used to
    # come back as FAIL, and agents read that as broken code.) No verdict at
    # all - the endpoint could not be used - exits 3, like 'api'.
    $okCount = 0
    $failCount = 0
    $skipCount = 0          # [SKIP] verdicts (eval limitation or policy skip)
    $needsDryCount = 0      # ... of which are modules a scoped dryrun loads
    $toolErrCount = 0       # no verdict at all: endpoint / IO problem
    # The server's "first error only" trailer, in both wordings the platform
    # has used - when it is absent the server batches semantic errors
    # (settings.batchScriptErrors) and the "ONE per call" hint would lie.
    $sawFirstOnly = $false
    $firstOnlyRx = 'Subsequent errors \(if any\) could not be found|Only the first error is reported'
    # Compiler-crash signature: an internal exception with a Java stack
    # instead of the polite '[error]:' block. The header text is localized
    # ("Wewnetrzny blad serwera" on a pl host), so match the exception class
    # and the stack frames, not the words.
    $crashRx = 'RemoteInternalException|Internal Server Error|(?m)^\s+at (lsfusion|java|org)\.'
    # Restriction messages of the eval module, both wordings the platform
    # uses ("<X> cannot be used in EVAL module" from emitEvalModuleError,
    # "... is forbidden in EVAL module" from the group / event paths).
    $restrictRx = 'cannot be used in EVAL module|is forbidden in EVAL module'
    # Ambiguity verdicts of the resolver: "ambiguous name 'x', list of
    # modules: ..." (inline list) or "ambiguous name 'x', was found in
    # modules:" + one indented "<Module> (<element>)" candidate per line.
    # Eval's throwaway module REQUIREs EVERY loaded module, so a name that
    # is unique inside this module's REQUIRE closure can still be ambiguous
    # server-wide; the file's own PRIORITY is honored (kept in the text),
    # the narrower closure is not reproducible here. Reported as a WARN,
    # never a FAIL: the full load decides (a real ambiguity fails there
    # with the same message).
    $ambigRx = "^ambiguous name '"
    # The kept PRIORITY naming a namespace the running server has not
    # loaded (a new module): a cross-file limitation, like a not-found name.
    $nsNotFoundRx = "^namespace '([A-Za-z_][A-Za-z0-9_]*)' was not found in required modules"
    # CLASS and TABLE are refused in eval's FIRST pass (initMetaAndClasses),
    # which aborts right there: parse errors before the statement still come
    # batched with it, nothing after it is parsed, names are resolved
    # nowhere (measured: a name error on line 1 goes unreported with a CLASS
    # on line 2, and a parse error on line 2 goes unreported with a CLASS on
    # line 1). Every other restriction fires in the MAIN pass, which only
    # starts after the whole file parsed clean and runs statement by
    # statement - names BEFORE it were checked, nothing after it.
    $firstPassRx = '^(CLASS|TABLE) statement '
    # Body-line classes: entries carry eval's throwaway module name and a
    # position; everything else is framing that must not be read as an
    # error. An unrecognized line is treated as an error line (fail-safe).
    $entryRx = '^\s*UNIQUE\d+NSNAME:(\d+):(\d+)\s+(.*)$'
    $noiseRx = '^\s*\[error\]:\s*$|^\s*Subsequent errors|^\s*Only the first error is reported|^\s*\d+ more error\(s\) are not shown'
    $uncheckedModules = New-Object 'System.Collections.Generic.List[string]'
    foreach ($t in $targets) {
        $leaf = Split-Path $t -Leaf
        $stem = $leaf -replace '\.lsf$', ''
        try {
            $raw = [IO.File]::ReadAllText($t)
            # /eval EXECUTES the script's run() action. Project modules never
            # declare one, but hand-written eval probes do - running their
            # body from a linter could mutate data, so such files are skipped
            # outright rather than linted. Matched against the comment-blanked
            # shadow, so a run() mentioned in a comment doesn't skip the file.
            # The pattern covers every declaration shape - run() {}, run {},
            # run 'Caption' {}, run 'Caption'() {} (all verified to execute
            # via /eval), plus property/override forms (run() = ..., += - a
            # same-name property would only produce a confusing "already
            # defined" against the appended stub) and INTERNAL bodies
            # (run() INTERNAL <{...}>; / INTERNAL 'class' - the body form
            # doesn't matter, /eval runs whatever run() is; skipping is the
            # safe direction even if eval would refuse INTERNAL). A call
            # site (run();) or a longer name (runTotals) does not match.
            $fileShadow = Get-CommentBlankedShadow $raw
            # Module name harvested early: the dryrun hint wants it even for
            # files the run()-guard below skips (a dry run only LOADS modules,
            # it executes nothing, so it is the right check for them too).
            $moduleName = $null
            if ($fileShadow -cmatch '^\s*MODULE\s+([A-Za-z_][A-Za-z0-9_]*)\s*;') { $moduleName = $Matches[1] }
            if ($fileShadow -cmatch '(?m)^[ \t]*run(?![A-Za-z0-9_])\s*(?:''(?:[^''\\]|\\.)*''\s*)?(?:\([^)]*\)\s*)?(?:\{|\+?=|INTERNAL\b)') {
                $skipCount++
                Skip "$leaf - not linted: it declares run(), and /eval EXECUTES run() - a linter must not run project actions. Rename the action (or lint the file without it). Not a verdict on the file."
                # The dryrun alternative applies only to a real module (a
                # headerless run() file is an eval probe - not loadable, and
                # deliberately not FAILed for the missing header either).
                if ($moduleName) {
                    $needsDryCount++
                    $uncheckedModules.Add($moduleName)
                    NeedsDryrun "$leaf - requires the full module loader (module '$moduleName'; a dry run loads modules without executing anything)."
                }
                continue
            }
            # Every .lsf module must open with a MODULE header - the restart
            # loader rejects a file without one, and header-stripping cannot
            # flag what is absent. Checked on the shadow (a leading license
            # comment is already blank there).
            if (-not $moduleName) {
                $failCount++
                Bad "$leaf - FAIL: no valid leading 'MODULE <Name>;' header - the restart loader requires one (precheck strips headers, it cannot invent a missing one)."
                continue
            }
            # Structural checks + coverage classification, BEFORE eval - they
            # cover exactly what eval cannot see (META bodies compile only at
            # instantiation; EXTEND FORM / '() + {}' crash eval's compiler).
            $structShadow = Get-StructuralShadow $fileShadow
            # Module header facts from the leading header block (an anchored
            # scan from the top - Get-ModuleHeader - so a header-looking line
            # inside a multi-line string literal never counts): the keywords
            # in order of appearance, the PRIORITY list, the own namespace
            # (the NAMESPACE header, else the module name).
            $hdrStmts = @(Get-ModuleHeader $fileShadow)
            $hdrSeq = @($hdrStmts | ForEach-Object { $_.Keyword })
            $prioList = @()
            $ownNs = $moduleName
            foreach ($h in $hdrStmts) {
                if ($h.Keyword -eq 'PRIORITY') { $prioList = @($h.Body -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
                if ($h.Keyword -eq 'NAMESPACE' -and $h.Body -cmatch '^[A-Za-z_][A-Za-z0-9_]*$') { $ownNs = $h.Body }
            }
            $hasPriority = [bool]($hdrSeq -ccontains 'PRIORITY')
            $hasNamespace = [bool]($hdrSeq -ccontains 'NAMESPACE')
            # Header order and uniqueness: the grammar is MODULE; [REQUIRE;]
            # [PRIORITY;] [NAMESPACE;] - each at most once, in that order.
            # The loader rejects anything else, but Strip-ModuleHeader blanks
            # each statement on its own (and keeps PRIORITY), which could
            # hide a misorder from eval - so it is a structural FAIL here.
            $hdrOrder = @('MODULE', 'REQUIRE', 'PRIORITY', 'NAMESPACE')
            $hdrPrev = -1
            $hdrBad = $false
            foreach ($k in $hdrSeq) {
                $ix = [array]::IndexOf($hdrOrder, $k)
                if ($ix -le $hdrPrev) { $hdrBad = $true }
                $hdrPrev = $ix
            }
            if ($hdrBad) {
                $failCount++
                Bad "$leaf - FAIL: module header out of order or duplicated ($($hdrSeq -join ', ')) - the loader's grammar is MODULE; [REQUIRE;] [PRIORITY;] [NAMESPACE;], each at most once and in that order."
                continue
            }
            # The module's own namespace in its PRIORITY list is rejected by
            # the loader ("namespace 'X' has maximum priority level and
            # should be deleted from the list") and invisible to eval, whose
            # throwaway module carries another namespace - so it is checked
            # here (namespaces are case-sensitive).
            if ($prioList -ccontains $ownNs) {
                $failCount++
                Bad "$leaf - FAIL: PRIORITY lists the module's own namespace '$ownNs' - the loader rejects that (namespace '$ownNs' has maximum priority level and should be deleted from the list); eval cannot see it because its throwaway module has another namespace."
                continue
            }
            $cov = Get-EvalCoverage $structShadow
            if ($cov.MetaOpen -gt $cov.MetaEnd) {
                $failCount++
                Bad "$leaf - FAIL: unclosed META ($($cov.MetaOpen) META vs $($cov.MetaEnd) END outside comments/strings) - an unclosed META swallows the rest of the file at restart."
                continue
            }
            if ($cov.MetaOpen -gt 0 -and $cov.MetaEnd -gt $cov.MetaOpen) {
                # Only a Warn, and only for META-declaring files: END is also
                # a DESIGN alignment literal (alignment = END), so a surplus
                # END is often legitimate - a false FAIL here would cost more
                # trust than the rare uncaught stray END.
                Warn "$leaf - $($cov.MetaEnd) END vs $($cov.MetaOpen) META: a genuinely stray END fails the restart parse (ignore if the extra END is a DESIGN alignment value)."
            }
            $balanceNotes = @()
            foreach ($pair in @(@('(', ')'), @('{', '}'), @('[', ']'))) {
                $opens  = [regex]::Matches($structShadow, [regex]::Escape($pair[0])).Count
                $closes = [regex]::Matches($structShadow, [regex]::Escape($pair[1])).Count
                if ($opens -ne $closes) { $balanceNotes += "$opens x '$($pair[0])' vs $closes x '$($pair[1])'" }
            }
            if ($balanceNotes.Count) {
                Warn "$leaf - brackets look unbalanced outside comments/strings ($($balanceNotes -join '; ')) - if the restart fails with a parse error, start here (META fragments can legitimately unbalance, so this alone is not a FAIL)."
            }
            if ((-not $cov.Residual) -and ($cov.HasMeta -or $cov.HasUsage -or $cov.HasExtend)) {
                # The main-file shape that would otherwise burn a precheck
                # cycle: all META definitions / @-instantiations / EXTEND
                # FORM. eval can compile NONE of that, so posting it yields
                # either a hollow PASS or a misleading compiler-crash report -
                # say the truth upfront instead.
                $skipCount++
                $needsDryCount++
                $uncheckedModules.Add($moduleName)
                Skip "$leaf - unsupported by eval precheck: the file is entirely META definitions / @-instantiations / EXTEND FORM, and eval can compile none of that (ambiguity and constraint errors included). Not an error in the file. Structure verified: MODULE header, META/END balance, brackets."
                NeedsDryrun "$leaf - requires the full module loader (module '$moduleName'): only a full load checks this file - 'dryrun' does it in seconds, live server untouched; don't re-run precheck for it."
                continue
            }
            # The module's OWN namespace outranks its PRIORITY list at load
            # time. NAMESPACE is stripped (see Strip-ModuleHeader), so that
            # precedence is reproduced by putting the namespace FIRST in the
            # kept / added PRIORITY - possible only when the running server
            # has the namespace loaded, which is also the only case where it
            # matters (a namespace nobody else has loaded has nothing to
            # outrank). Wanted when the namespace can be shared: an explicit
            # NAMESPACE header, or another project file living in this
            # module's default (module-name) namespace. One server probe per
            # namespace per run. (The PRIORITY header itself is kept in the
            # posted text, so eval honors it - $hasPriority only steers the
            # wording of an ambiguity WARN.)
            $injectNs = $null
            $nsCaveat = ""
            $nsWanted = $hasNamespace
            if (-not $nsWanted -and $nsOwners.ContainsKey($ownNs)) {
                $nsWanted = (@($nsOwners[$ownNs] | Where-Object { $_ -ne $t }).Count -gt 0)
            }
            if ($nsWanted) {
                $nsLoaded = Test-EvalNamespaceLoaded $ownNs
                if ($nsLoaded -eq $true) { $injectNs = $ownNs }
                elseif ($null -eq $nsLoaded) { $nsCaveat = " (the server did not confirm namespace '$ownNs', so the module's own-namespace precedence was not reproduced: a name it resolves that way can bind differently here)" }
            }
            $metaCaveat = ""
            if ($cov.HasMeta) {
                $metaCaveat = " (declares META: bodies compile only at @-instantiation - a definition not instantiated in THIS file stays unchecked until a load whose scope instantiates it)"
            }
            $scriptText = (Strip-ModuleHeader $raw $injectNs) + "`r`nrun() {}"
            # Transport: small scripts ride the %XX query parameter (decodes
            # as UTF-8 - same reason as Cmd-Api), but System.Uri and the
            # server's request line cap out around 64 KB, so bigger payloads
            # go as a form body with an explicit UTF-8 charset. Decided on the
            # ENCODED length - escaping expands up to 9x (Cyrillic chars
            # become %XX%XX).
            $enc = ConvertTo-EscapedData $scriptText
            $uri = "http://localhost:$($cfg.httpPort)/eval"
            if ($enc.Length -le 60000) {
                $null = Invoke-WebRequest -Uri "$uri`?script=$enc" `
                    -Method Post -Headers $headers -UseBasicParsing -TimeoutSec 30
            } else {
                $null = Invoke-WebRequest -Uri $uri -Method Post -Headers $headers `
                    -ContentType "application/x-www-form-urlencoded; charset=UTF-8" `
                    -Body ([Text.Encoding]::UTF8.GetBytes("script=$enc")) -UseBasicParsing -TimeoutSec 60
            }
            $okCount++
            Ok "$leaf - PASS (eval compiled and loaded it clean)$nsCaveat$metaCaveat"
        } catch {
            $body = Get-ErrorResponseBody $_
            if (-not $body) {
                # No HTTP error body: an IO problem, a connection drop, or a
                # non-HTTP failure - no verdict on the file, keep going.
                $toolErrCount++
                Warn "$leaf - no verdict: the request failed before the server judged the file ($($_.Exception.Message))."
                continue
            }
            # Compiler verdicts live in HTTP 500 bodies only. Anything else
            # (401 auth, 404 no Eval module / wrong path, 413 ...) is an
            # endpoint problem, not a statement about the file.
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch { }
            $firstLine = "$(@($body -split "`r?`n" | Where-Object { $_.Trim() })[0])".Trim()
            if ($firstLine.Length -gt 160) { $firstLine = $firstLine.Substring(0, 160) + " ..." }
            if ($status -ne 0 -and $status -ne 500) {
                $toolErrCount++
                Warn "$leaf - no verdict: HTTP $status from the endpoint (auth / wrong path / a build without the Eval module?) - not a statement about the file: $firstLine"
                continue
            }
            # Some real-module constructs crash eval's compiler outright with
            # an internal exception + Java stack instead of the polite
            # restriction error - measured on 7.0-SNAPSHOT: EXTEND FORM and
            # NAVIGATOR / DESIGN edits of existing elements ("NF COLLECTION
            # RESTARTED"), EXTEND CLASS (same, in the first pass), '+ { }' /
            # '+=' implementations of an existing ABSTRACT (ClassCastException
            # / NullPointerException). Says nothing about the file's validity.
            if ($body -match $crashRx) {
                $skipCount++
                $needsDryCount++
                $uncheckedModules.Add($moduleName)
                # Which pass crashed says how much was proven: the main pass
                # runs only after the whole file parsed clean (a parse error
                # anywhere preempts the crash - measured), the class pass
                # aborts wherever it was.
                $cover = if ($body -match 'initMainLogic') { "Syntax OK (whole file); names unproven." }
                         elseif ($body -match 'initMetaAndClasses') { "Nothing past the crashing statement was parsed; names unproven." }
                         else { "Coverage unknown." }
                Skip "$leaf - unsupported by eval precheck: its compiler crashed on a construct it cannot handle (EXTEND FORM / EXTEND CLASS, DESIGN or NAVIGATOR edits of existing elements, '+ { }' / '+=' implementations of an existing ABSTRACT). Not an error in the file. $cover"
                Info "    ($firstLine)"
                NeedsDryrun "$leaf - requires the full module loader (module '$moduleName')."
                continue
            }
            if ($body -match $firstOnlyRx) { $sawFirstOnly = $true }
            # Split the body into positioned entries; 'also at' / 'and N
            # more' lines (batched-errors builds) attach to their entry;
            # framing is dropped; anything else is kept as an error line.
            $entries = New-Object 'System.Collections.Generic.List[object]'
            $unknown = @()
            foreach ($line in @($body -split "`r?`n")) {
                if (-not $line.Trim()) { continue }
                if ($line -match $entryRx) {
                    $entries.Add(@{ Line = [int]$Matches[1]; Col = [int]$Matches[2]; Msg = $Matches[3].Trim(); Extra = @() })
                } elseif ($entries.Count -and $line -match '^\s*(also at .*|and \d+ more)\s*$') {
                    $entries[$entries.Count - 1].Extra += ($Matches[1] -replace 'UNIQUE\d+NSNAME', $stem)
                } elseif ($line -match $noiseRx) {
                    continue
                } elseif ($entries.Count -and $entries[$entries.Count - 1].Msg -cmatch $ambigRx) {
                    # The candidate list of an ambiguity verdict - one
                    # "<Module> (<element> '<caption>' [<Module>(line:col)])"
                    # per tab-indented line, and the caption may itself span
                    # lines (a caption is any string literal), so EVERY
                    # non-framing line up to the next positioned entry
                    # belongs to the list; positioned errors keep their own
                    # entries either way.
                    $entries[$entries.Count - 1].Extra += $line.Trim()
                } else {
                    $unknown += ($line -replace 'UNIQUE\d+NSNAME', $stem).Trim()
                }
            }
            if (-not $entries.Count -and -not $unknown.Count) {
                $toolErrCount++
                Warn "$leaf - no verdict: HTTP 500 without a recognizable compiler message: $firstLine"
                continue
            }
            # Classify: restriction (eval limitation) / cross-file reference
            # (eval limitation) / real error. A not-found on a name that
            # another file of THIS PROJECT declares is a reference eval
            # cannot see - the running server has not loaded that module (or
            # that edit) yet; a dryrun resolves it against the real REQUIRE
            # graph. Any not-found kind counts: "property or action 'x[...]'
            # is not found", "class 'X' is not found", "form 'f' ..." - the
            # bare identifier is captured.
            $restr = @($entries | Where-Object { $_.Msg -match $restrictRx })
            $ambig = @($entries | Where-Object { $_.Msg -cmatch $ambigRx })
            $real = @()
            $cross = @()
            foreach ($e in $entries) {
                if ($e.Msg -match $restrictRx) { continue }
                if ($e.Msg -cmatch $ambigRx) { continue }
                $isCross = $false
                if (($hasPriority -or $injectNs) -and $e.Msg -cmatch $nsNotFoundRx) {
                    # The kept (or injected) PRIORITY names a namespace no
                    # loaded module declares: the module behind it is not on
                    # the server yet - the full load resolves it against the
                    # real graph.
                    $cross += "namespace '$($Matches[1])' (named in PRIORITY; no loaded module declares it)"
                    $isCross = $true
                }
                if (-not $isCross -and $e.Msg -cmatch "'([A-Za-z_][A-Za-z0-9_]*)[^']*' is not found") {
                    $nm = $Matches[1]
                    if ($declaredHere.ContainsKey($nm)) {
                        $others = @($declaredHere[$nm] | Where-Object { $_ -ne $t })
                        if ($others.Count) {
                            $names = @($others | ForEach-Object { Split-Path $_ -Leaf } | Select-Object -Unique)
                            $cross += "$nm (declared in $($names -join ', '))"
                            $isCross = $true
                        }
                    }
                }
                if (-not $isCross) { $real += $e }
            }
            if ($real.Count -or $unknown.Count) {
                $failCount++
                Bad "$leaf - FAIL: real error(s) in the code, not a pre-check limitation:"
                foreach ($e in $real) {
                    Write-Host "    $stem`:$($e.Line)`:$($e.Col) $($e.Msg)"
                    foreach ($x in $e.Extra) { Write-Host "        $x" }
                }
                foreach ($u in $unknown) { Write-Host "    $u" }
                if (@($real | Where-Object { $_.Msg -cmatch "'(MODULE|REQUIRE|NAMESPACE|PRIORITY)'" }).Count) {
                    Info "    (a malformed or duplicated MODULE/REQUIRE/NAMESPACE header was deliberately left in the text - those are stripped only when well-formed and unique - and PRIORITY is always kept so that eval honors it; fix the header itself, e.g. its terminating ';')"
                }
                if ($restr.Count) {
                    # A first-pass restriction batched behind parse errors:
                    # the errors above are real, AND the file needs the full
                    # loader once they are fixed.
                    $uncheckedModules.Add($moduleName)
                    Info "    (eval also stopped at line $($restr[0].Line) - $($restr[0].Msg) - so nothing after that line was checked; once the errors above are fixed the file still needs 'dryrun', see the summary)"
                }
                if ($cross.Count) {
                    Info "    (not counted as errors: $($cross -join ', ') - declared in this project, unresolved by eval; the full load tells why)"
                }
                if ($ambig.Count) {
                    Info "    (not counted as errors: $(@($ambig | ForEach-Object { $_.Msg -replace ',.*$', '' }) -join ', ') - ambiguity is judged by the full load, see the [WARN] rule)"
                }
                continue
            }
            if ($ambig.Count) {
                # Never a FAIL (see $ambigRx). Eval stops at the first
                # semantic error, so nothing after the ambiguous statement
                # was name-checked; the scoped dryrun checks the module
                # against its real REQUIRE closure and fails there, with the
                # same message, when the ambiguity is real.
                $skipCount++
                $needsDryCount++
                $uncheckedModules.Add($moduleName)
                $a0 = $ambig[0]
                $applied = @()
                if ($injectNs) { $applied += "own namespace '$injectNs' (first)" }
                if ($hasPriority) { $applied += "PRIORITY list" }
                $prioNote = if ($applied.Count) { "the file's $($applied -join ' and ') were applied in this check and do not settle it" } else { "the file declares no PRIORITY - if the full load reports the same, add 'PRIORITY <namespace>;' to the header or qualify the name" }
                # Headline without the trailing "was found in modules:" -
                # the candidates follow on their own lines.
                $aHead = $a0.Msg -replace ',\s*was found in modules:\s*$', ''
                Warn "$leaf - WARN: $aHead (line $($a0.Line)) - ambiguous in eval's view, which REQUIREs EVERY loaded module; this module sees only its REQUIRE closure, where the name may be unique ($prioNote). Not counted as an error - the full load decides. Names after line $($a0.Line) were not checked."
                foreach ($x in $a0.Extra) { Write-Host "        $x" }
                if ($restr.Count) { Info "    (eval also refused a construct at line $($restr[0].Line) - $($restr[0].Msg) - the same dryrun covers it)" }
                NeedsDryrun "$leaf - requires the full module loader (module '$moduleName')."
                continue
            }
            if ($restr.Count) {
                $skipCount++
                $needsDryCount++
                $uncheckedModules.Add($moduleName)
                $r0 = $restr[0]
                $cover = if ($r0.Msg -match $firstPassRx) {
                    "eval's first pass stops there: syntax checked for lines 1-$($r0.Line) only, names checked nowhere"
                } else {
                    "syntax OK (whole file); names checked only in the statements before line $($r0.Line), nothing after it"
                }
                Skip "$leaf - unsupported by eval precheck: $($r0.Msg) (line $($r0.Line)) - $cover. Not an error in the file: the construct is legal in a module, eval just refuses to load it.$metaCaveat"
                NeedsDryrun "$leaf - requires the full module loader (module '$moduleName')."
                continue
            }
            # Only cross-file references left.
            $skipCount++
            $needsDryCount++
            $uncheckedModules.Add($moduleName)
            Skip "$leaf - not checkable by eval precheck: uses $($cross -join ', ') - eval lints one file at a time against the LOADED schema and could not resolve them: that module is not loaded on the running server yet (a new / freshly edited module), or the declaration there does not match this use (signature; a '+' implementation of a non-ABSTRACT). Not a verdict on the file - the full load tells which."
            NeedsDryrun "$leaf - requires the full module loader (module '$moduleName')."
        }
    }
    Write-Host ""
    # Everything eval could not fully check - names behind load-only
    # constructs, restart-only files, crashed lints, cross-file references,
    # run() files - is exactly what a dryrun scoped to those modules (their
    # REQUIRE closures come along automatically) validates in seconds without
    # touching the running server. Name that command instead of pointing at
    # the restart, which costs several times more per attempt. Always the
    # SCOPED list, never a bare 'dryrun': the unscoped run follows the
    # CONFIGURED top module's closure, and a new module not yet REQUIREd from
    # it would silently stay outside that check - the scoped list checks the
    # named modules regardless of wiring.
    $dryHint = $null
    $unchecked = @($uncheckedModules | Select-Object -Unique)
    if ($unchecked.Count) {
        $dryHint = "dryrun -TopModule `"$($unchecked -join ',')`""
    }
    $dryTail = "Then, before the restart that applies the schema: REQUIRE each new module from the top module (under a configured logics.topModule - the standard layout - an unwired module is invisible to the restart and the unscoped dryrun alike), gate with an unscoped 'dryrun' (a scoped pass does not check dependents) and restart."
    if ($failCount) {
        Bad "$failCount of $($targets.Count) file(s) FAILED: real errors eval found in the code (parse errors / unknown names / structure), not pre-check limitations. Fix them and re-run precheck."
        if ($sawFirstOnly) { Info "This server reports ONE semantic error per file per call (parse errors come batched) - re-run precheck after each fix until clean." }
        if ($skipCount) { NeedsDryrun "$skipCount file(s) are beyond eval precheck ([SKIP] / [WARN] above - limitations, not errors)." }
        if ($dryHint) { Info "Once precheck is clean, run '$dryHint' to load-check what eval could not (seconds, live server untouched), then the usual tail: unscoped 'dryrun' gate, restart to apply." }
        else { Info "Then gate with 'dryrun' (REQUIRE completeness is beyond eval's reach - it sees every loaded module) and restart to apply." }
        if ($toolErrCount) { Warn "$toolErrCount file(s) got no verdict at all (endpoint / request problem above)." }
        exit 1
    }
    if ($toolErrCount) {
        Warn "No verdict for $toolErrCount of $($targets.Count) file(s): the endpoint could not be used (see above) - fix that and re-run. Exit code 3 = no verdict (deliberately distinct from 1 = real errors)."
        if ($okCount) { Ok "$okCount file(s) did pass before that." }
        if ($needsDryCount -and $dryHint) { NeedsDryrun "$needsDryCount file(s) need the full module loader either way: '$dryHint'." }
        exit 3
    }
    if ($skipCount) {
        if ($okCount) { Ok "$okCount of $($targets.Count) file(s) fully checked by eval - no errors." }
        if ($needsDryCount -and $dryHint) {
            NeedsDryrun "$needsDryCount of $($targets.Count) file(s) need the full module loader - a limitation of this pre-check, NOT an error in the code (nothing eval could check was wrong). Run: '$dryHint' - real load fidelity (names, REQUIRE closure, META / EXTEND FORM) in seconds, the running server untouched."
            Info $dryTail
        }
        if ($skipCount -gt $needsDryCount) {
            Skip "$($skipCount - $needsDryCount) file(s) skipped as eval probes (headerless, declare run()) - not modules, nothing to dry-run."
        }
        return
    }
    Ok "All $($targets.Count) file(s) pass. This proves syntax (+ names where eval reached them) - REQUIRE completeness is beyond eval either way, so gate with 'dryrun' (seconds), then restart to apply the schema."
}

function Cmd-Api {
    Head "Action API call"
    $cfg = Get-ConfigOrFail

    # Resolve the script text. -ScriptFile is the robust channel for any script
    # containing non-ASCII characters (Cyrillic, etc.): it is read straight from
    # disk as UTF-8, so the text never crosses the bash -> PowerShell argv
    # boundary where the Windows ANSI code page would mangle it into '?'.
    if ($ScriptFile) {
        if (-not (Test-Path $ScriptFile)) { throw "ScriptFile not found: $ScriptFile" }
        $scriptText = Get-Content -Raw -Encoding UTF8 $ScriptFile
    } elseif ($Script) {
        $scriptText = $Script
    } else {
        throw "Provide lsFusion action code via -Script `"<code>`" or -ScriptFile `"<path>`" (uses the EVAL ACTION endpoint). For any non-ASCII text prefer -ScriptFile, which is read as UTF-8 from disk."
    }

    # Authentication. In devmode (the default) a request with NO Authorization
    # header is auto-authenticated, and a header present triggers a real
    # credential check - so the header is attached only when credentials are
    # configured or explicitly passed. With devmode OFF (setup -NoDevMode /
    # restart -NoDevMode) the API always requires credentials, so the Basic
    # header is attached even with the default empty password (admin:).
    # An explicitly-passed -User/-Password (aliases of -AdminUser/
    # -AdminPassword) on the 'api' call overrides whatever setup stored in
    # config.json - the way to call as a specific account.
    $headers = Get-EvalAuthHeaders $cfg
    if ($headers.Count) {
        $hdrUser = if ($ScriptBound.ContainsKey("AdminUser")) { $AdminUser } else { $cfg.adminUser }
        Info "Authenticating with Basic auth as '$hdrUser'$(if (Test-ServerDevmodeOff $cfg) { ' (devmode off - credentials required)' })."
    } else {
        Info "Calling anonymously (devmode auto-auth) - no admin password set, so no Basic header is sent."
    }
    # The script travels as a percent-encoded query parameter for small
    # payloads: EscapeDataString emits the UTF-8 bytes as %XX, which the
    # server decodes as UTF-8 reliably (a POST form body with an explicit
    # UTF-8 charset decodes identically - verified on 7.0-SNAPSHOT).
    # System.Uri and the server's request line cap out around 64 KB, so an
    # oversized ENCODED script falls back to that UTF-8 form body.
    $enc = ConvertTo-EscapedData $scriptText
    $useBody = ($enc.Length -gt 60000)
    $uri = if ($useBody) { "http://localhost:$($cfg.httpPort)/eval/action" }
           else { "http://localhost:$($cfg.httpPort)/eval/action?script=$enc" }
    # HTTP wait: an explicitly passed -Timeout bounds the HTTP call too -
    # long-running actions (migrations, recalculations) legitimately hold
    # the line open for minutes. Without it the defaults stay short so a
    # wedged server fails fast: 30 s (query form) / 60 s (body form).
    $httpTimeout = if ($ScriptBound.ContainsKey("Timeout")) { [int]$Timeout } elseif ($useBody) { 60 } else { 30 }
    # Do NOT echo the encoded URI: EscapeDataString turns every non-ASCII char
    # into %XX%XX (a Cyrillic seed script inflates ~9x into kilobytes of %D0..
    # noise in the transcript). Print the endpoint, the source, and a short
    # plain-text preview instead.
    $src = if ($ScriptFile) { "file $ScriptFile" } else { "inline -Script" }
    Info "POST http://localhost:$($cfg.httpPort)/eval/action ($src, $($scriptText.Length) chars)"
    $preview = ($scriptText -replace '\s+', ' ').Trim()
    if ($preview.Length -gt 200) { $preview = $preview.Substring(0, 200) + " ..." }
    Info "Script : $preview"

    # Snapshot the server log length so MESSAGE output can be surfaced after
    # the call. Over HTTP a plain MESSAGE is swallowed entirely (empty 200, no
    # log line), but MESSAGE ... NOWAIT IS written to the server log as
    # "Server message: ..." - reading the log delta makes that visible here
    # instead of forcing a second round-trip through 'lsfdev.ps1 log'.
    $logLenBefore = 0
    if (Test-Path $ServerOut) { $logLenBefore = (Get-Item $ServerOut).Length }

    # Exit code of this command: 0 = HTTP success received; 1 = the request
    # FAILED (HTTP error status, connection refused, ...); 3 = CLIENT-side
    # timeout - outcome UNKNOWN (the action may still be running). Before
    # 0.1.35 every failure path fell through to the dispatcher's exit 0, and
    # probe automation was reported classifying '[FAIL] ... (HTTP 500)' runs
    # as OK twice in one session.
    $apiFail = 0
    try {
        if ($useBody) {
            $resp = Invoke-WebRequest -Uri $uri -Method Post -Headers $headers `
                -ContentType "application/x-www-form-urlencoded; charset=UTF-8" `
                -Body ([Text.Encoding]::UTF8.GetBytes("script=$enc")) -UseBasicParsing -TimeoutSec $httpTimeout
        } else {
            $resp = Invoke-WebRequest -Uri $uri -Method Post -Headers $headers `
                -UseBasicParsing -TimeoutSec $httpTimeout
        }
        Ok "HTTP $($resp.StatusCode)"
        # Decode the response body explicitly as UTF-8 so non-ASCII output
        # (e.g. RETURN JSON FROM with Cyrillic values) prints correctly.
        $bytes = $resp.RawContentStream.ToArray()
        if ($bytes.Length) { Write-Host ([System.Text.Encoding]::UTF8.GetString($bytes)) }
        else {
            $recipe = "APPLY; IF canceled() THEN RETURN 'CANCELED: ' + (OVERRIDE applyMessage(), 'no message');"
            # The full explanation is identical on every call - a seeding
            # loop of a dozen api calls would print all 9 lines a dozen
            # times. Print it once per session - marker file, refreshed on
            # every empty-body call, so "session" = a cluster of api activity
            # with no 6-hour gap - then compress to the actionable core.
            $hintMarker = Join-Path $StateDir "api-empty-hint.stamp"
            $explained = (Test-Path $hintMarker) -and
                (((Get-Date) - (Get-Item $hintMarker).LastWriteTime).TotalHours -lt 6)
            if ($explained) {
                Info "(empty response body - carries no proof; a plain MESSAGE is invisible over HTTP; a concatenated"
                Info " RETURN blanks when ANY operand is NULL - prefer RETURN JSON FROM columns or OVERRIDE each operand."
                Info " For mutations, end the script with: $recipe)"
            } else {
                Info "(empty response body - normal for actions without a RETURN value, but carries no proof either:"
                Info " a plain MESSAGE (no NOWAIT) is visible NOWHERE over HTTP - not here and not in the server"
                Info " log, so the log tail below cannot surface it either; only MESSAGE ... NOWAIT leaves a log"
                Info " line. A constraint-canceled APPLY still answers 200."
                Info " If the script DID have a RETURN: a concatenated RETURN goes empty when ANY operand is NULL"
                Info " (string + propagates NULL) - give each value its own RETURN JSON FROM column (a NULL column just"
                Info " drops out of the JSON while the rest survive), or wrap every operand in OVERRIDE ..., 0/''."
                Info " A RETURN JSON FROM with no matching rows (or only NULL values) is NULL too - an empty JSON is"
                Info " NULL; use OVERRIDE (JSON FROM ...), JSON('[]') when an empty list must come back as []."
                Info " A bare EXPORT (no TO) is not a way to answer: it reaches the body only when the action has no"
                Info " RETURN with a value, and inside NEWSESSION{} or before an APPLY it is dropped - return the"
                Info " value with RETURN (EXPORT ... TO f; RETURN f(); for CSV/XML/... files)."
                Info " For mutations, end the script with: $recipe)"
            }
            New-Item -ItemType File -Force -Path $hintMarker | Out-Null
        }
    } catch {
        # Classify a CLIENT-side timeout first, via WebExceptionStatus (the
        # exception MESSAGE is localized - never match its text). A timeout
        # here is NOT a server verdict: /eval/action does not cancel the
        # action when the client goes away, so it keeps running server-side
        # and may yet finish and APPLY - the nastiest misread is a "failed"
        # call that actually committed and then gets blindly re-run.
        $webEx = $_.Exception
        while ($webEx -and -not ($webEx -is [System.Net.WebException])) { $webEx = $webEx.InnerException }
        if ($webEx -and $webEx.Status -eq [System.Net.WebExceptionStatus]::Timeout) {
            Bad "No HTTP response within $httpTimeout s - the CLIENT gave up waiting; this says nothing about the server."
            Warn "The action is likely STILL RUNNING and may yet finish and APPLY its changes. Do not treat this as failure, do not restart the server, and do NOT re-run a mutation script unchecked - it could apply twice."
            Info "Check first: 'lsfdev.ps1 log' until the action finishes, then re-read state with a read-only api call (RETURN). For long actions pass -Timeout <seconds> (bounds this HTTP wait); raise the outer tool-call timeout to match."
            Info "Exit code will be 3: NO VERDICT (client timeout) - distinct from 1 (request failed) exactly so automation cannot misread it either way."
            $apiFail = 3
        } else {
            $errResp = $_.Exception.Response
            $statusTag = ""
            if ($errResp) { try { $statusTag = " (HTTP $([int]$errResp.StatusCode))" } catch { } }
            Bad "API call failed$($statusTag): $($_.Exception.Message)"
            # The 500 body carries the actual parse/type error from the server -
            # the whole diagnosis.
            $errBody = Get-ErrorResponseBody $_
            if ($errBody) { Write-Host $errBody }
            else { Info "(the server sent no error body)" }
            $apiFail = 1
        }
    }

    # Surface MESSAGE ... NOWAIT output ("Server message: ..." log lines)
    # produced by this call. Plain MESSAGE never reaches the log - nothing to
    # show for it (see the hint above).
    try {
        Start-Sleep -Milliseconds 300
        if (Test-Path $ServerOut) {
            $fs = [IO.File]::Open($ServerOut, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try {
                if ($fs.Length -gt $logLenBefore) {
                    $fs.Seek($logLenBefore, [IO.SeekOrigin]::Begin) | Out-Null
                    $srLog = New-Object IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                    $delta = $srLog.ReadToEnd()
                    $msgs = @($delta -split "`r?`n" | Where-Object { $_ -match 'Server message:' })
                    if ($msgs.Count) {
                        # Covers MESSAGE ... NOWAIT *and* the constraint text a
                        # canceled APPLY logs - both arrive as "Server message:".
                        Info "Server messages (from the log):"
                        $msgs | ForEach-Object { Write-Host ("    " + ($_ -replace '^.*Server message:\s*', '')) }
                    }
                }
            } finally { $fs.Close() }
        }
    } catch { }

    # After the log tail, so a failed call still surfaces its Server messages
    # (constraint text of a canceled APPLY arrives that way).
    if ($apiFail) { exit $apiFail }
}

function Cmd-Open {
    $cfg = Get-ConfigOrFail
    $u = Get-WebUrl $cfg
    Start-Process $u
    Ok "Opened $u in the default browser."
}

function Cmd-Versions {
    Head "lsFusion versions available on download.lsfusion.org (7.x line only)"
    $av = Get-AvailableVersions
    if ($av.error) { Bad "Could not reach the download server: $($av.error)" }
    Info "Stable     : $(if ($av.stable) { $av.stable -join ', ' } else { '(no stable 7.x release yet)' })"
    Info "Snapshot   : $($av.snapshot -join ', ')"
    if ($av.beta) { Info "Beta       : $($av.beta -join ', ')" }
    Write-Host ""
    $cmpStable = { try { [version]$_ } catch { [version]"0.0" } }
    $cmpSnap   = { try { [version]($_ -replace '-SNAPSHOT', '') } catch { [version]"0.0" } }
    $latestStable = $av.stable | Sort-Object $cmpStable -Descending | Select-Object -First 1
    $latestSnap   = $av.snapshot | Sort-Object $cmpSnap -Descending | Select-Object -First 1
    $latest7      = (@($av.snapshot) + @($av.stable)) | Sort-Object $cmpSnap -Descending | Select-Object -First 1
    # Mirror Resolve-Version: with no stable 7.x published, 'stable' falls
    # back to the latest 7.x build, so print what it will actually resolve to.
    if (-not $latestStable) { $latestStable = $latest7 }
    Head "Aliases for: setup -Version <X>"
    Info "stable / latest -> $latestStable"
    Info "dev / snapshot  -> $latestSnap"
    Info "7               -> $latest7"
    Info "<exact tag>     -> used as-is (e.g. 7.0-SNAPSHOT)"
}

function Cmd-Clone {
    Head "Clone lsFusion project"
    if (-not $GitUrl) { throw "Provide -GitUrl <repository URL>." }
    $git = Find-Git
    if (-not $git) { throw "git not found on PATH. Install Git to use 'clone'." }

    # Resolve target: explicit -Target wins; otherwise derive from the URL.
    if ($Target) {
        if ([IO.Path]::IsPathRooted($Target)) { $resolved = $Target }
        else { $resolved = Join-Path (Get-Location) $Target }
    } else {
        $name = $GitUrl.TrimEnd('/').Split('/')[-1]
        if ($name.EndsWith(".git")) { $name = $name.Substring(0, $name.Length - 4) }
        $resolved = Join-Path (Get-Location) $name
    }

    if (Test-Path $resolved) {
        $items = @(Get-ChildItem $resolved -Force -ErrorAction SilentlyContinue)
        if ($items.Count -gt 0 -and -not $Force) {
            throw "Target '$resolved' is not empty. Pick a different -Target or pass -Force."
        }
    }

    $gitArgs = @("clone")
    if ($Branch) { $gitArgs += @("--branch", $Branch, "--single-branch") }
    $gitArgs += @($GitUrl, $resolved)

    Info "Cloning $GitUrl"
    Info "      to $resolved"
    & $git $gitArgs
    if ($LASTEXITCODE -ne 0) { throw "git clone failed (exit $LASTEXITCODE)." }
    Ok "Cloned to $resolved"

    if (Test-ExistingProject $resolved) {
        Ok "Layout looks like an lsFusion project."
        Info "Next step (pick a short -AppId: it names the database and the web context path):"
        Info "  powershell -ExecutionPolicy Bypass -File `"$PSCommandPath`" setup -ProjectDir `"$resolved`" -AppId <short id> -DbPassword <pwd>"
    } else {
        Warn "Repository does not look like an lsFusion project (no pom.xml, src/main/lsfusion, or lsfusion.properties found)."
        Info "You can still try setup against it, but verify the project layout first."
    }
}

function Cmd-Help {
    Write-Host @"
lsfdev.ps1 - lsFusion development CLI

Stable path - call THIS one, and put only it in notes and permission rules:
  %LOCALAPPDATA%\lsfusion-dev\lsfdev.ps1
  (cmd notation - PowerShell: `$env:LOCALAPPDATA, bash: `$LOCALAPPDATA;
  'check' prints it spelled out, use that form in permission rules)
The plugin's session-start hook installs it before the first call and every
run refreshes it; it forwards to the newest installed skill copy. The
plugin-cache path embeds the plugin version and dies on every update.

  clone          Clone an existing lsFusion project from a Git repository.
  check          Detect Java, PostgreSQL, Python, git and Maven.
  setup          Download server jar, client war, Tomcat; write settings.properties.
                 -NoDevMode persists devmode OFF (real login form +
                 credentialed API - the auth/role acceptance switch;
                 undo: -NoDevMode:`$false).
  start-server   Start the application server and report a startup verdict.
  start-web      Start Tomcat with the web client.
  start          start-server then start-web.
  restart        Restart the APPLICATION SERVER only (stop + start-server)
                 and leave a running Tomcat alone - the web client reconnects
                 to the new server by itself; Tomcat is started only when it
                 is not running. The command after editing .lsf files. -Web
                 restarts Tomcat as well (after setup -RefreshWar or a changed
                 -TomcatOpts / -WebPort - never needed for .lsf edits).
                 -NoDevMode and -JvmArgs "<flags>" apply to THIS run only
                 (config untouched) - flip a flag without re-running setup.
  stop           Stop the application server and Tomcat.
  keep-running   Exempt this project from the session-end auto-stop. The
                 plugin's hooks stop the servers a Claude session started
                 once that session's CLI process has ended and was NOT
                 resumed within a grace period (60 min; env
                 LSFDEV_STOP_GRACE_MIN overrides, 0 = immediate) - a
                 recycled/idle-suspended session that comes back keeps them.
                 With keep-running set they stay up until an explicit
                 stop/restart. -Off re-enables the auto-stop. Every hook
                 decision is logged in %TEMP%\claude-lsfdev-hooks.log.
  status         Show running processes and ports.
  log            Print the server log tail and a verdict.
  verify         Playwright (headless Chromium) screenshot + DOM dump of the web UI.
                 -OpenScript "SHOW <form> WINDOW;" opens a form directly (no
                 navigator clicking, parameterizable); -Click clicks through
                 the navigator like a user would; -DoubleClick double-clicks
                 a grid cell and classifies what the platform did with it
                 (opened form / in-place editor / no reaction) - assert a
                 card with -DoubleClickExpect. With devmode
                 off it logs in through the real form - -User/-Password picks
                 the account (default: admin, empty password).
                 The WHOLE run is bounded by a watchdog (default 180 s;
                 -Timeout <s> overrides): a page that wedges the web client
                 (blocked renderer) is killed with the hung step named and
                 the browser-console tail printed - exit 1, artifacts kept.
                 <stem>-console.txt holds console.* messages AND uncaught
                 page exceptions ([pageerror] lines with resource:line:col
                 - e.g. a web resource that died while loading); both are
                 reported. On a load timeout (navigation, login page, direct
                 open, a 'Loading' indicator stuck 60 s, the watchdog kill)
                 the report adds what tomcat\logs\gwtlog-err.log - the web
                 client's error log - received during the run.
  open           Open the web UI in the default browser.
  api            Call the Action API (-Script "<code>" or -ScriptFile "<path>").
                 Use -ScriptFile for any script with non-ASCII text (UTF-8 safe).
                 ACTION code only - to lint declarations use precheck.
                 With devmode off, credentials are sent automatically
                 (admin/empty by default; -User/-Password to call as a
                 specific account).
                 Long-running action? Pass -Timeout <s> - it bounds the HTTP
                 wait (default 30 s; 60 s when a large script is sent as a
                 POST body). A client timeout is NOT a server verdict: the
                 action keeps running and may still apply - check 'log' /
                 re-read state, never blindly re-run.
                 Exit codes: 0 = HTTP success, 1 = request failed (HTTP
                 error / connection), 3 = client timeout (NO verdict).
  precheck       Sub-second syntax + name check of .lsf files against the
                 RUNNING dev server (~30 ms/file). -Files 'a.lsf','b.lsf'
                 (project-relative or absolute); default: every .lsf under
                 src/main. Strips the MODULE/REQUIRE/NAMESPACE headers and
                 KEEPS PRIORITY (eval's own wrapper header precedes it, so
                 the file's priority list applies as in the module) and puts
                 the module's own namespace FIRST in that list when the
                 server has it loaded (NAMESPACE itself is stripped), so the
                 own-namespace precedence applies too; posts to /eval.
                 Verdicts, each saying what was proven:
                   [OK]    eval compiled the file - syntax and names proven.
                   [FAIL]  a REAL error in the code: parse error, unknown
                           name, unclosed META, missing MODULE header, a
                           header out of order or duplicated, a PRIORITY
                           listing the module's own namespace.
                   [SKIP]  eval cannot check the file (or the rest of it) -
                           a limitation of this pre-check, NOT an error:
                           a construct the eval module refuses (CLASS,
                           TABLE, INDEX, persistent DATA options, WHEN, ON,
                           CONSTRAINT, ...), a construct that crashes its
                           compiler (EXTEND FORM / EXTEND CLASS, DESIGN or
                           NAVIGATOR edits of existing elements, '+ { }' /
                           '+=' of an existing ABSTRACT), a name declared in
                           another project file the server has not loaded,
                           a file that is ENTIRELY META / @-usages / EXTEND
                           FORM (structure still checked), or a file that
                           declares run() (eval would EXECUTE it).
                   [WARN]  an AMBIGUOUS name: eval's throwaway module
                           REQUIREs every loaded module, the real module only
                           its REQUIRE closure (where the name may be unique)
                           - never an error here, the full load decides;
                           names after that statement are unchecked.
                   [NEEDS DRYRUN]  follows every [SKIP] and [WARN]: the full
                           module loader checks it; the summary prints the
                           exact scoped 'dryrun -TopModule "<modules>"' command.
                 Coverage behind a [SKIP]: CLASS / TABLE stop eval's first
                 pass (syntax checked only up to that line, names nowhere);
                 every other refused construct stops the main pass (whole
                 file parsed, names checked only in the statements before it).
                 Exit codes: 0 = no real error found ([OK] / [SKIP] / [WARN] /
                 [NEEDS DRYRUN] only - the summary is never red for
                 pre-check limitations), 1 = at least one [FAIL], 3 = no
                 verdict (the endpoint could not be used: auth, wrong path,
                 connection). NEW modules are mostly refused declarations,
                 so for new code iterate on the scoped dryrun; precheck's
                 name coverage pays off on files free of them (computed
                 properties, actions, FORMs). REQUIRE completeness is never
                 checked (eval sees every loaded module) - a missing REQUIRE
                 surfaces only at restart or dryrun.
  dryrun         Full-fidelity validation of the project without starting
                 it - the inner validation loop for NEW code (scoped via
                 -TopModule) and the gate before a restart. Launches the
                 server JVM with -Dsettings.dryRun=true, which compiles and
                 checks every module in scope (parse, metacode expansion,
                 name resolution vs the real REQUIRE graph, EXTEND FORM -
                 everything a restart checks at LOAD time) and exits before
                 the DB sync. Binds NO ports, syncs NO schema, opens NO DB
                 connection at all (no PostgreSQL needed), runs safely NEXT
                 TO a live server (never stops or touches it). Covers
                 precheck's blind spots (missing REQUIRE, EXTEND FORM /
                 restart-only files, names behind load-only constructs) at
                 the cost of a JVM boot instead of milliseconds.
                 -TopModule <M> forces logics.topModule for
                 this run only, limiting the check to the REQUIRE closure
                 (faster on many-module projects); a comma-separated list
                 is allowed (quote it: -TopModule "A,B").
                 Exit code 0 = logic OK, 1 = validation failed (parse AND
                 semantic errors come batched - dryRun implies
                 batchScriptErrors - unlike a restart, which stops at the
                 first semantic error).
                 The restart is still what APPLIES the schema.
  versions       List lsFusion versions on download.lsfusion.org and aliases.

Common options:
  -AppId <id>           Short app identifier, chosen when the application is
                        created. It IS the database name (db.name) and the web
                        context path: the war deploys as <id>.war and the UI
                        lives at http://localhost:<web port>/<id>/ (/ redirects
                        there). Lowercase letter first, then [a-z0-9_], max 30
                        chars; persisted as db.name in settings.properties;
                        derived from folder name + path hash when omitted.
                        A validated -DbName, in effect - pass one or the other.
  -DbPassword <pwd>     PostgreSQL password (needed for setup).
  -DbUser / -DbServer / -DbName
  -Version <ver>        lsFusion version: '7' (default), 'stable', 'dev',
                        or exact (e.g. 7.0-SNAPSHOT). See 'versions'.
  -TomcatVersion <ver>  Pin a Tomcat 9 version.
  -TopModule <name>     Top lsFusion module to load. For 'dryrun': forces
                        logics.topModule for that run only (-D outranks the
                        project's lsfusion.properties), limiting the check to
                        that module's REQUIRE closure + system modules. A
                        comma-separated list is allowed (union of closures) -
                        quote it: -TopModule "A,B".
  -RmiPort <port>       App-server RMI port (default 7652). Set per project to
                        run several servers/configs at once.
  -HttpPort <port>      App-server HTTP / Action API port (default 7651).
  -WebSocketPort <port> App-server WebSocket port (default 8887). Shift it too
                        when running several servers - it is always bound.
  -WebPort <port>       Tomcat HTTP port (default 8080).
  -ShutdownPort <port>  Tomcat shutdown port (default 8005).
  -Timeout <seconds>    Startup wait (default 180, honored in FULL - no
                        internal cap). For 'api' an explicit value also
                        bounds the HTTP wait (see 'api' above); for 'verify'
                        it sets the whole-run watchdog budget (default 180).
  -JvmArgs "<args>"     Extra app-server JVM args, persisted at setup
                        (e.g. -JvmArgs "-Duser.language=ru -Xmx4g"; appended
                        after defaults, so a user -Xmx wins). On start /
                        start-server / restart / dryrun: applied to that run
                        only, NOT persisted (appended after the persisted set).
  -TomcatOpts "<args>"  Extra Tomcat JVM args (CATALINA_OPTS analog),
                        persisted at setup.
  -NoDevMode            Run the server WITHOUT devmode: real login form,
                        credentialed Action API - for acceptance-testing auth
                        and role-based UI. Persisted on 'setup' (undo with
                        -NoDevMode:`$false), one-shot on start/start-server/
                        restart. verify and api then send credentials
                        automatically (admin/empty password by default).
  -User <name>          Account for 'verify' (login form) and 'api' (Basic
                        auth); alias of -AdminUser. Default: admin.
  -Password <pwd>       Its password; alias of -AdminPassword. Default: empty
                        (the fresh-install admin password).
  -Url <url>            Target URL for 'verify'.
  -OpenScript <code>    'verify' only: open a form DIRECTLY by navigating to
                        /eval/action?script=<code> - no navigator clicking.
                        The code is an lsFusion action script, typically
                        SHOW <form> WINDOW; or
                        FOR <key> DO SHOW EDIT <Class> = o WINDOW;
                        (qualify names with the namespace; WINDOW renders the
                        form as a tab like in production - without it the
                        form opens as a small floating window). Output goes
                        to verify-open.png (the stem follows -OutPrefix).
                        ASCII-safe only; for non-ASCII
                        use -OpenScriptFile.
  -OpenScriptFile <path> 'verify': same as -OpenScript but read from a UTF-8
                        file (preferred for non-ASCII scripts).
  -OpenExpect <text>    'verify': with -OpenScript, wait for this text on the
                        opened form and report whether it appeared. Matches
                        visible text nodes AND the values of visible inputs
                        (a form field's content is an input VALUE, not
                        text); the report says which
                        kind matched. The open is cross-checked against the
                        DOM: the report prints the form really on screen
                        (active tab + lsfusion-form sIDs), WARNs when it is
                        not the form the script names, and scopes the text
                        sample to the matched form's subtree - found text on
                        the wrong form is NOT a pass. Do NOT pass the form's
                        own caption: it renders on the docked TAB (and in
                        the navigator), outside the form's subtree, so it
                        can never verify the open (the report names that
                        cause when it happens) - use a container/panel
                        caption or a known data value instead.
  -Click <text>         'verify' only: click navigator entry(ies) by visible
                        text before the final screenshot; chain with '>'
                        (e.g. -Click "Master data > Items"). Output goes to
                        verify-click.png (stem follows -OutPrefix); first
                        form open gets generous waits.
  -DoubleClick <text>   'verify' only: after the -OpenScript open / -Click
                        navigation, double-click the grid cell with this
                        visible text (e.g. -DoubleClick "Coffee beans") and
                        screenshot the result -> verify-dblclick.png (stem
                        follows -OutPrefix). A GESTURE, not "open the card":
                        the platform decides per cell - an editable cell
                        starts its in-place editor, a read-only cell of an
                        object whose class has an edit form opens that form,
                        a CHANGEMOUSE binding runs its action, a CUSTOM
                        renderer decides itself. The report classifies the
                        outcome (opened form <sID> / in-place editor / no
                        reaction) and never fails on it by itself.
  -DoubleClickExpect <text> 'verify': with -DoubleClick, assert that the
                        double-click OPENED a form: the form's sID, its tab
                        caption, or text inside it (visible text or a
                        visible input's value). Unmet = failed check (exit 2
                        unless -AllowWarnings). A deterministic card open
                        needs no gesture at all: -OpenScript "FOR
                        Shop.name(Shop.Item i) = 'Coffee beans' DO SHOW EDIT
                        Shop.Item = i WINDOW;" with -OpenExpect.
  -Do <step>[,<step>]   'verify' only: generic interaction steps, run in order
                        AFTER the -Click/-DoubleClick navigation - the way to
                        reach buttons/inputs inside CUSTOM (React) components
                        that text-based -Click cannot hit. Each step is
                        verb:rest with any Playwright selector (css, text=...,
                        button:has-text(...)); click/dblclick/rclick/hover/
                        drag/dnd selectors accept an @x,y offset from the
                        element's top-left corner:
                          click:<sel>[@x,y]         dblclick:<sel>[@x,y]
                          rclick:<sel>[@x,y]        hover:<sel>[@x,y]
                          drag:<sel>[@x,y]=><sel>[@x,y]
                          dnd:<sel>[@x,y]=><sel>[@x,y]
                          mouse:down[@x,y]  mouse:up[@x,y]  mouse:move@x,y[,steps]
                          fill:<sel>=><value>       type:<sel>=><value>
                          edit:<caption|sel>=><val> press:<key>  eval:<js>  wait:<ms>
                          screenshot:<name>         (-> <stem>-<name>.png, mid-chain)
                          assert-count:<sel>=><n>   assert-text:<sel>=><substring>
                        'drag' is a raw mouse gesture (mousedown/mousemove/
                        mouseup - drag-to-draw UIs); 'dnd' speaks HTML5
                        drag-and-drop (DragEvents sharing one live
                        DataTransfer - kanban/sortable components listening
                        dragstart/drop). A component understands one protocol
                        or the other - if drag: visibly does nothing on a
                        draggable UI, use dnd:.
                        Interaction verbs resolve selectors to the FIRST
                        VISIBLE match: the web client keeps whole duplicate
                        toolbars of inactive docked tabs in the DOM, and a
                        hidden duplicate often matches first - hidden
                        matches are skipped and reported
                        ('3 matched, 1 visible - using the first visible');
                        if every match is hidden the step fails with that
                        diagnosis. The assert-* verbs instead consider ALL
                        visible matches. 'edit' drives the lsFusion IN-PLACE
                        editor (fill/type can't - the <input> exists only
                        after the cell is focused): it finds the panel cell by
                        its visible caption (or any selector, e.g. a grid
                        cell), double-clicks it, selects all, types the value
                        and commits it - Enter for single-line editors, BLUR
                        for multiline textarea/rich-text ones (plain Enter is
                        a newline there); on a caption miss it lists the
                        editable panel captions of the page. 'drag' performs a
                        real mousedown -> interpolated mousemoves -> mouseup
                        gesture (drag-to-draw UIs: Gantt links, resize
                        handles); 'mouse' gives raw viewport-coordinate
                        primitives (move glides in 12 interpolated steps by
                        default so busy pages still see the path); 'type'
                        presses real keys (React inputs that ignore fill);
                        eval returns its value into the report; rclick is
                        the right button (the real contextmenu event, for
                        grid/row context menus); screenshot:<name> saves
                        <stem>-<name>.png at that point of the chain, so one
                        chain documents several screens (the opened menu,
                        the state after press:Escape) instead of one run per
                        screen - the post-chain <stem>-do.png is still
                        taken. The name takes letters, digits, '.', '_' and
                        NO dash - a stem may contain dashes, and only a
                        dash-free name makes <stem>-<name>.png split
                        unambiguously at its last dash (stem 'orders' +
                        'archive-menu' and stem 'orders-archive' + 'menu'
                        would otherwise share one file); the run's own
                        artifact names (login, app, open, click, dblclick,
                        do, dom, console, phase) are reserved. Failed
                        click/dblclick/rclick/hover steps are CLASSIFIED (disabled
                        the whole wait = server-side DISABLEIF, often an
                        uncommitted value; covered by a named overlay;
                        became hidden; disappeared) instead of a bare
                        Timeout line. edit: commits multiline editors
                        (textarea/rich text) by BLUR - plain Enter is a
                        newline there. The assert-*
                        steps are native checks: assert-count passes when
                        EXACTLY n visible matches exist, assert-text when some
                        visible match's text, its own value, or the value of
                        a visible input/textarea/select INSIDE it contains
                        the substring (case-insensitive - a container
                        selector sees what its fields show); both poll up to
                        5 s and fail the step (and the strict verify exit)
                        otherwise.
                        Chain stops at the first failed step. Screenshot goes
                        to verify-do.png (stem follows -OutPrefix). Example:
                          verify -Click "Schedule" -Do "edit:Comment=>Ivanov","drag:.task-a=>.task-b","click:text=Book","assert-count:.task-card=>3"
  -DoFile <path>        'verify': read -Do steps from a UTF-8 file - either a
                        JSON array of step strings, or ONE STEP PER LINE
                        (blank lines and # comments skipped). The robust
                        transport when calls are nested (a nested
                        'powershell -Command' collapses -Do array commas into
                        one argument, gluing steps into a single garbled
                        selector - lsfdev warns when a step looks glued).
                        File steps run before any -Do steps.
  -OutPrefix <stem>     'verify': filename stem for this run's artifacts -
                        <stem>-open.png, <stem>-do.png, <stem>-dom.html,
                        <stem>-console.txt, ... (default 'verify'). Every run
                        wipes and rewrites its own stem's STANDARD files (the
                        screenshot:<name> files of -Do chains stay until the
                        same name overwrites them), so when
                        checking several forms in a loop pass a per-form
                        stem (e.g. -OutPrefix items) or only the last run's
                        screenshots survive. Letters, digits, '.', '_', '-'.
  -AllowWarnings        'verify': report-only mode - failed checks still
                        print [WARN]/[FAIL] but the exit code stays 0. By
                        DEFAULT verify is strict: any failed check (expect
                        not found / found on the wrong form, open check
                        mismatch, failed click/double-click/do step, login
                        failure, playwright error) exits 2 so automation can
                        trust the exit code. Tool-level errors (bad usage,
                        missing python, an unusable Playwright result) exit 1
                        either way.
  -Session              'verify' only: keep a persistent headless browser
                        (per-project CDP port) so the page - navigation, open
                        form, JS state - SURVIVES between verify calls:
                        navigate once with -OpenScript/-Click, then iterate
                        with -Do only. While the page is on the app it is
                        NEVER reloaded implicitly - so edited JS/CSS are NOT
                        picked up until -Reload (or a re-navigation such as
                        -OpenScript). Ended by 'verify -EndSession';
                        stop/restart also close it. -Locale has no effect on
                        an existing session.
  -Reload               'verify -Session' only: force a page reload before the
                        steps - the reloaded page fetches fresh JS/CSS (a
                        changed web resource gets a new content-hash URL and
                        is served no-store, so an ordinary reload is always
                        enough - provided the edit reached the server's
                        classpath copy, normally target\classes: see the
                        'Source mirroring' line start-server prints)
                        but the app resets to its default state: open forms
                        close (reopen in the same call via -OpenScript).
                        Without -Session every verify starts a fresh browser
                        anyway.
  -EndSession           'verify' only: close the persistent session browser.
  -CdpPort <port>       'verify -Session' only: override the derived CDP port.
  -ViewportWidth/-ViewportHeight
                        'verify' browser viewport (default 1920x1080; narrow
                        viewports make dense forms look broken).
  -Locale <tag>         'verify' browser locale, e.g. ru-RU.
  -Script <code>        Inline lsFusion action code for 'api' (ASCII-safe only).
  -ScriptFile <path>    UTF-8 file with lsFusion action code for 'api'. Preferred
                        for non-ASCII scripts (read from disk, never via argv).
  -Files <p1>[,<p2>]    'precheck' only: .lsf files to lint (project-relative
                        or absolute). Default: every .lsf under src/main.
  PowerShell quoting    Wrap -Do/-Click/-Script values that contain double
                        quotes, brackets or commas in SINGLE quotes:
                        -Do 'click:[data-id="add"]'. Backslash-escaping
                        (\") splits the argument apart, and a comma in the
                        unquoted remainder aborts parsing ("Missing argument
                        in parameter list"). Several -Do steps = ONE array
                        argument: -Do 'step1','step2' (repeating -Do fails).
  -GitUrl <url>         Repository URL for 'clone'.
  -Target <dir>         Destination directory for 'clone' (default: subfolder named from the URL).
  -Branch <name>        Branch to check out for 'clone' (default: the repo's default branch).
  -Force                setup: regenerate config + settings.properties (does
                        NOT re-download binaries - downloads are version-driven);
                        clone: allow a non-empty target dir.
  -NoWeb                Skip the web client (server + Action API only).
  -Web                  restart only: restart Tomcat (the web client) as well.
                        Needed after setup -RefreshWar or a changed
                        -TomcatOpts / -WebPort - never for .lsf edits.
  -FullStart            Disable light start for this run (a full start also
                        re-syncs the Reflection tables and user-side prefs;
                        schema sync runs either way). The fix when code added
                        since the last full start must be visible in the
                        Reflection tables (scheduler tasks pick actions via
                        actionCanonicalName) - one full restart, then back to
                        light starts.
  -TakeOverDb           start / start-server / restart: start even though the
                        database was last started by another project (its
                        path is printed) or another lsFusion server is
                        connected to it. The database becomes this project's;
                        the other project's tables are dropped by the sync.
                        Normally give this project its own database instead:
                        setup -AppId <new id>.
  -RefreshWar           setup only: re-download the client war at the SAME
                        version (current -SNAPSHOT build). The fix when the war
                        and the server jar drift apart across snapshot builds
                        (Maven updated the server, the war stayed) and forms
                        fail with 'invalid stream header'; start-web/status
                        warn when they detect that drift.
  -Off                  keep-running only: re-enable the session-end auto-stop.
"@
}

# ---------------------------------------------------- stable entry point ----
# When installed as a plugin, this script's real path carries the PLUGIN
# VERSION (...\plugins\cache\<marketplace>\lsfusion-ai-skills\<version>\
# skills\lsfusion-dev\scripts\lsfdev.ps1), so every plugin update kills any
# remembered absolute path. A tiny forwarder therefore lives at a
# VERSION-INDEPENDENT path:
#
#   %LOCALAPPDATA%\lsfusion-dev\lsfdev.ps1
#
# which re-resolves the newest installed skill copy at call time and forwards
# all arguments (and the exit code) to it. The plugin's SessionStart hook
# installs / refreshes it at the start of every session (so it exists before
# the first lsfdev call and is re-pointed right after a plugin update), and
# every run of this script refreshes it too. The writer is lsfdev-shim.ps1
# next to this file, shared with the hook; without it (a lone copy of this
# script) there is simply no shim. That path is the one to remember,
# document, and put in session memories and permission rules.
try { . (Join-Path $PSScriptRoot 'lsfdev-shim.ps1') } catch { }

# ---------------------------------------------------------------- dispatch --

$script:StableShimPath = $null
if (Get-Command Sync-StableShim -ErrorAction SilentlyContinue) { $script:StableShimPath = Sync-StableShim -ScriptDir $PSScriptRoot }
try {
    switch ($Command.ToLower()) {
        "clone"           { Cmd-Clone }
        "check"           { Cmd-Check }
        "setup"           { Cmd-Setup }
        "start-server" { Cmd-StartServer }
        "start-web"    { Cmd-StartWeb }
        "start"        { Cmd-StartServer; Cmd-StartWeb }
        "restart" {
            Head "Restart"
            # Contradictory switches are refused before anything is stopped:
            # -Web would stop Tomcat and -NoWeb would then never start it.
            if ($Web -and $NoWeb) { throw "-Web (restart Tomcat as well) and -NoWeb (never touch nor start it) contradict each other - pass one of them." }
            $cfg = Load-Config
            $webPorts = @(8080)
            if ($cfg) { $webPorts = @($cfg.webPort) }
            # An .lsf edit needs only the APPLICATION SERVER restarted: the
            # web client reconnects to the new server on its next request
            # (measured: a form opened fine right after), so a running
            # Tomcat is left alone - restarting it cost about a minute per
            # iteration for nothing. Tomcat is started when it is not
            # running; -Web restarts it too (after setup -RefreshWar, a
            # changed -TomcatOpts / -WebPort, or a web client that stopped
            # answering); -NoWeb neither touches nor starts it. The app
            # server itself is stopped by Cmd-StartServer (its "Previous
            # application server ..." line is what the session-track hook
            # keys on).
            $webUp = [bool]($cfg -and (Test-TomcatUp $cfg))
            if ($Web) { Stop-Tracked $TomcatPid $webPorts "Tomcat" }
            elseif ($webUp -and -not $NoWeb) { Info "Tomcat (web client) is running and stays up - only the application server is restarted ('restart -Web' restarts both)." }
            # The session browser holds a page of the app being restarted -
            # a stale page after a schema change misleads more than it helps.
            if (Test-Path $PwSessionPid) { Stop-Tracked $PwSessionPid @() "Persistent verify-session browser" }
            Cmd-StartServer
            if ($NoWeb) { Info $(if ($webUp) { "Web client (Tomcat) left as it is (-NoWeb)." } else { "Web client not started (-NoWeb)." }) }
            elseif ($Web -or -not $webUp) { Cmd-StartWeb }
            else { Confirm-WebAfterRestart $cfg }
        }
        "stop" {
            Head "Stop"
            $cfg = Load-Config
            $srvPorts = @(7652, 7651, 8887); $webPorts = @(8080)
            if ($cfg) { $srvPorts = @($cfg.rmiPort, $cfg.httpPort, $cfg.webSocketPort); $webPorts = @($cfg.webPort) }
            Stop-Tracked $ServerPid $srvPorts "Application server"
            Stop-Tracked $TomcatPid $webPorts "Tomcat"
            if (Test-Path $PwSessionPid) { Stop-Tracked $PwSessionPid @() "Persistent verify-session browser" }
        }
        "keep-running" { Cmd-KeepRunning }
        "dryrun"       { Cmd-DryRun }
        "dry-run"      { Cmd-DryRun }
        "status"       { Cmd-Status }
        "log"          { Cmd-Log }
        "verify"       { Cmd-Verify }
        "open"         { Cmd-Open }
        "api"          { Cmd-Api }
        "precheck"     { Cmd-Precheck }
        "versions"     { Cmd-Versions }
        "help"         { Cmd-Help }
        default {
            # A typo (verfiy, strat) must not read as success to automation.
            Bad "Unknown command '$Command'."
            Cmd-Help
            exit 1
        }
    }
    # Explicit success code. Commands that fail exit nonzero themselves
    # (throw -> catch -> 1, strict verify -> 2, dryrun verdicts -> 1);
    # reaching this line means the command completed. Without the explicit
    # exit an in-process caller could read a STALE $LASTEXITCODE left by an
    # incidental native command (curl, psql, cmd) inside a successful run.
    exit 0
} catch {
    Bad $_.Exception.Message
    exit 1
}

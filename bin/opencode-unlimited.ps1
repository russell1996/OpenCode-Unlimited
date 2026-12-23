#requires -version 5.1
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = "help",

    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$Rest
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:UserHome = [Environment]::GetFolderPath("UserProfile")
if (-not $script:UserHome) { $script:UserHome = $env:USERPROFILE }
$script:ConfigDir = Join-Path $script:UserHome ".config\opencode"
$script:DataDir = Join-Path $script:UserHome ".local\share\opencode"
$script:StateFile = Join-Path $script:ConfigDir "unlimited.json"
$script:InfoFile = Join-Path $script:ConfigDir "unlimited-info.json"
$script:PluginDir = Join-Path $script:ConfigDir "plugins"
$script:PluginFile = Join-Path $script:PluginDir "unlimited-shield.js"
$script:PidFile = Join-Path $script:ConfigDir "unlimited-bridge.pid"
$script:BridgeUpstreamFile = Join-Path $script:ConfigDir "unlimited-bridge.upstream"
$script:LogFile = Join-Path $script:ConfigDir "unlimited-bridge.log"
$script:IpCacheFile = Join-Path $script:ConfigDir "unlimited-ip.json"
$script:Gateway = "https://opencode.ai/inference/openai/v1/chat/completions"
$script:TraceUrl = "https://opencode.ai/cdn-cgi/trace"
$script:DefaultModel = "deepseek-v4.1-flash-free"
$script:DefaultBridgePort = 8899
$script:ToolVersion = "1.1.0"
$script:InfoCache = $null

$script:ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$script:Root = Split-Path -Parent $script:ScriptDir
if (-not (Test-Path (Join-Path $script:Root "lib\proxy-bridge.js"))) { $script:Root = $script:ScriptDir }
$script:BridgeJs = Join-Path $script:Root "lib\proxy-bridge.js"
$script:BundledPlugin = Join-Path $script:Root "plugins\unlimited-shield.js"

function Write-Step([string]$Text) { Write-Host $Text }
function Write-Ok([string]$Text) { Write-Host "  [+] $Text" -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host "  [!] $Text" -ForegroundColor Yellow }
function Write-Bad([string]$Text) { Write-Host "  [x] $Text" -ForegroundColor Red }
function Write-Info([string]$Text) { Write-Host "      $Text" -ForegroundColor DarkGray }

function New-Hex([int]$Bytes) {
    $buf = New-Object byte[] $Bytes
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($buf)
    $rng.Dispose()
    -join ($buf | ForEach-Object { $_.ToString("x2") })
}

function Write-TextFile([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-TextFile([string]$Path) {
    if (-not (Test-Path $Path)) { return $null }
    return [System.IO.File]::ReadAllText($Path)
}

function Get-Json([string]$Path) {
    $raw = Read-TextFile $Path
    if (-not $raw) { return $null }
    try { return ($raw -replace "^\uFEFF", "" | ConvertFrom-Json) } catch { return $null }
}

function Get-Config([switch]$Dry) {
    $cfg = [ordered]@{
        pluginPath   = $script:PluginFile
        model        = $script:DefaultModel
        orgId        = ""
        proxy        = ""
        proxyPool    = @()
        proxyIndex   = 0
        bridgePort   = $script:DefaultBridgePort
        ipMode       = "manual"
        torSocksPort = 0
        torControlPort = 0
        torMode      = ""
        torHosts     = @()
        torExit      = ""
        torExitAt    = ""
        rotateDb     = $false
        lastIp       = ""
        lastBucket   = ""
        updatedAt    = ""
    }
    $saved = Get-Json $script:StateFile
    if ($saved) {
        foreach ($name in @($cfg.Keys)) {
            $prop = $saved.PSObject.Properties[$name]
            if ($null -ne $prop -and $null -ne $prop.Value) { $cfg[$name] = $prop.Value }
        }
    }
    # Upgrade configurations from the removed routing mode.
    if ($cfg.ipMode -eq "tor" -and -not $cfg.torSocksPort) {
        $cfg.proxy = ""
        $cfg.ipMode = "manual"
        $cfg.lastIp = ""
        if (-not $Dry) {
            Stop-Bridge
            Apply-Proxy $cfg | Out-Null
            Restart-Service
            Save-Config $cfg
        }
    }
    return $cfg
}

function Save-Config($cfg) {
    $cfg.updatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    Write-TextFile $script:StateFile ($cfg | ConvertTo-Json -Depth 5)
}

function Resolve-OpenCode {
    $cmd = Get-Command opencode -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:APPDATA "npm\opencode.cmd"),
        (Join-Path $env:APPDATA "npm\opencode.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\opencode\opencode.exe"),
        (Join-Path $script:UserHome ".opencode\bin\opencode.exe"),
        (Join-Path $script:UserHome ".bun\bin\opencode.exe"),
        (Join-Path $script:UserHome "scoop\shims\opencode.exe"),
        "C:\ProgramData\chocolatey\bin\opencode.exe",
        "C:\Program Files\opencode\opencode.exe"
    )
    foreach ($path in $candidates) { if (Test-Path $path) { return $path } }
    return "opencode"
}

function Get-Curl {
    $cmd = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ""
}

function Invoke-Curl([string[]]$CurlArgs) {
    $curl = Get-Curl
    if (-not $curl) { return $null }
    $raw = & $curl @CurlArgs 2>$null
    if ($null -eq $raw) { return "" }
    return ($raw -join "`n")
}

function Invoke-WebRequestRaw([string]$Method, [string]$Url, [string]$Body, [string]$ProxyUrl) {
    try {
        $request = [System.Net.WebRequest]::Create($Url)
        $request.Method = $Method
        $request.Timeout = 20000
        $request.UserAgent = (Get-UserAgent)
        if ($ProxyUrl -and $ProxyUrl -match "^(https?|socks5h?)://") {
            $request.Proxy = New-Object System.Net.WebProxy($ProxyUrl)
        }
        if ($Body) {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
            $request.ContentType = "application/json"
            $request.ContentLength = $bytes.Length
            $stream = $request.GetRequestStream()
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Dispose()
        }
        $response = $request.GetResponse()
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
        $text = $reader.ReadToEnd()
        $reader.Dispose()
        $status = [int]$response.StatusCode
        $response.Dispose()
        return [pscustomobject]@{ Status = $status; Body = $text }
    } catch [System.Net.WebException] {
        $response = $_.Exception.Response
        if ($null -eq $response) {
            return [pscustomobject]@{ Status = 0; Body = $_.Exception.Message }
        }
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
        $text = $reader.ReadToEnd()
        $reader.Dispose()
        $status = [int]$response.StatusCode
        $response.Dispose()
        return [pscustomobject]@{ Status = $status; Body = $text }
    } catch {
        return [pscustomobject]@{ Status = 0; Body = $_.Exception.Message }
    }
}

function Get-EgressIp([string]$ProxyUrl, [switch]$Force) {
    $cache = Get-Json $script:IpCacheFile
    if (-not $Force -and $cache -and $cache.ip -and $cache.ip -ne "unavailable") {
        $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$cache.at
        if ($age -ge 0 -and $age -lt 60 -and [string]$cache.via -eq $ProxyUrl) { return $cache.ip }
    }
    $ip = "unavailable"
    $curl = Get-Curl
    if ($curl) {
        $maxTime = if ($ProxyUrl) { "15" } else { "8" }
        $curlArgs = @("-s", "--max-time", $maxTime)
        if ($ProxyUrl) { $curlArgs += @("--proxy", $ProxyUrl) }
        $curlArgs += $script:TraceUrl
        $out = Invoke-Curl $curlArgs
        if ($out) {
            foreach ($line in ($out -split "`n")) {
                if ($line -match "^ip=(.+)$") { $ip = $Matches[1].Trim() }
            }
        }
    }
    if (-not $ProxyUrl -and $ip -eq "unavailable") {
        $result = Invoke-WebRequestRaw "GET" $script:TraceUrl $null $ProxyUrl
        if ($result.Status -eq 200) {
            foreach ($line in ($result.Body -split "`n")) {
                if ($line -match "^ip=(.+)$") { $ip = $Matches[1].Trim() }
            }
        }
    }
    if ($ip -ne "unavailable") {
        $entry = [ordered]@{
            ip  = $ip
            at  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            via = $ProxyUrl
        }
        Write-TextFile $script:IpCacheFile ($entry | ConvertTo-Json -Depth 3)
    }
    return $ip
}

function Get-OpenCodeInfo([switch]$Refresh) {
    if (-not $Refresh -and $script:InfoCache) { return $script:InfoCache }

    $info = [pscustomobject]@{
        exe          = (Resolve-OpenCode)
        version      = ""
        major        = 0
        api          = 0
        baseURL      = "https://opencode.ai/inference/openai/v1"
        gateway      = $script:Gateway
        orgId        = ""
        dbPath       = ""
        dataDir      = $script:DataDir
        configDir    = $script:ConfigDir
        freeModels   = @()
        freeModel    = $script:DefaultModel
        sessionTable = ""
        running      = $false
        source       = "fallback"
        detectedAt   = 0
    }

    $helper = Join-Path $script:Root "lib\oc-info.js"
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node -or -not (Test-Path $helper)) {
        $script:InfoCache = $info
        return $info
    }

    $previous = $env:NODE_NO_WARNINGS
    $env:NODE_NO_WARNINGS = "1"
    $raw = ""
    try {
        $nodeArgs = @($helper, "info")
        if ($Refresh) { $nodeArgs += "--refresh" }
        $raw = (& $node.Source @nodeArgs 2>$null | Out-String)
    } catch {
        $raw = ""
    } finally {
        if ($null -eq $previous) { Remove-Item Env:\NODE_NO_WARNINGS -ErrorAction SilentlyContinue }
        else { $env:NODE_NO_WARNINGS = $previous }
    }

    $parsed = $null
    try { $parsed = $raw | ConvertFrom-Json } catch { $parsed = $null }
    if ($parsed) {
        if ($parsed.exe) { $info.exe = [string]$parsed.exe }
        if ($parsed.version) { $info.version = [string]$parsed.version }
        if ($parsed.major) { $info.major = [int]$parsed.major }
        if ($parsed.api) { $info.api = [int]$parsed.api }
        if ($parsed.baseURL) { $info.baseURL = [string]$parsed.baseURL }
        if ($parsed.gateway) { $info.gateway = [string]$parsed.gateway }
        if ($parsed.orgId) { $info.orgId = [string]$parsed.orgId }
        if ($parsed.dbPath) { $info.dbPath = [string]$parsed.dbPath }
        if ($parsed.dataDir) { $info.dataDir = [string]$parsed.dataDir }
        if ($parsed.configDir) { $info.configDir = [string]$parsed.configDir }
        if ($parsed.freeModels) { $info.freeModels = @($parsed.freeModels) }
        if ($parsed.freeModel) { $info.freeModel = [string]$parsed.freeModel }
        if ($parsed.service) { $info.running = [bool]$parsed.service.running }
        if ($parsed.schema -and $parsed.schema.sessionTable) { $info.sessionTable = [string]$parsed.schema.sessionTable }
        if ($parsed.detectedAt) { $info.detectedAt = [int64]$parsed.detectedAt }
        $info.source = "detected"
    }

    $script:InfoCache = $info
    return $info
}

function Resolve-ProbeModel($cfg, $info) {
    $model = [string]$cfg.model
    if ($model -like "*/*") { $model = $model.Split("/")[-1] }
    $free = @($info.freeModels)
    if ($free.Count -gt 0 -and ($free -notcontains $model) -and $info.freeModel) {
        $model = [string]$info.freeModel
    }
    if (-not $model) { $model = $script:DefaultModel }
    return $model
}

function Get-OrgId($cfg) {
    if ($cfg.orgId) { return $cfg.orgId }
    $info = Get-OpenCodeInfo
    if ($info.orgId) {
        $cfg.orgId = $info.orgId
        Save-Config $cfg
        return $info.orgId
    }
    return ""
}

function Test-NodeSqlite {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { return $false }
    $version = & $node.Source --version 2>$null
    if (-not $version) { return $false }
    $clean = $version.Trim().TrimStart("v")
    $parts = $clean.Split(".")
    if ($parts.Count -lt 2) { return $false }
    $major = 0
    $minor = 0
    if (-not [int]::TryParse($parts[0], [ref]$major)) { return $false }
    if (-not [int]::TryParse($parts[1], [ref]$minor)) { return $false }
    if ($major -gt 22) { return $true }
    if ($major -eq 22 -and $minor -ge 5) { return $true }
    return $false
}

function Get-DatabasePath {
    $info = Get-OpenCodeInfo
    if ($info.dbPath -and (Test-Path $info.dbPath)) { return $info.dbPath }
    $candidates = @(
        (Join-Path $script:DataDir "opencode.db"),
        (Join-Path $script:DataDir "opencode.sqlite"),
        (Join-Path $env:LOCALAPPDATA "opencode\opencode.db"),
        (Join-Path $env:LOCALAPPDATA "opencode\data\opencode.db")
    )
    foreach ($path in $candidates) {
        if ($path -and (Test-Path $path)) { return $path }
    }
    return ""
}

function Invoke-NodeHelper([string]$Helper, [string[]]$HelperArgs) {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { return "" }
    $previous = $env:NODE_NO_WARNINGS
    $env:NODE_NO_WARNINGS = "1"
    try {
        return (& $node.Source $Helper @HelperArgs 2>$null | Out-String)
    } catch {
        return ""
    } finally {
        if ($null -eq $previous) { Remove-Item Env:\NODE_NO_WARNINGS -ErrorAction SilentlyContinue }
        else { $env:NODE_NO_WARNINGS = $previous }
    }
}

function Invoke-NodeScript([string]$Source, [string[]]$ScriptArgs) {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { return $null }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("unlimited-" + (New-Hex 5) + ".js")
    Write-TextFile $tmp $Source
    $warn = $env:NODE_NO_WARNINGS
    $env:NODE_NO_WARNINGS = "1"
    try {
        return (& $node.Source $tmp @ScriptArgs 2>&1)
    } catch {
        return @($_.Exception.Message)
    } finally {
        if ($null -eq $warn) { Remove-Item Env:\NODE_NO_WARNINGS -ErrorAction SilentlyContinue }
        else { $env:NODE_NO_WARNINGS = $warn }
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

function ConvertTo-DbPath([string]$Path) {
    $full = $Path
    try { $full = (Get-Item -LiteralPath $Path -ErrorAction Stop).FullName } catch {}
    return ($full -replace "\\", "/").TrimEnd("/")
}

function Invoke-DbTool([string]$Action, [string]$Argument) {
    $db = Get-DatabasePath
    if (-not $db) { return @("opencode.db not found") }
    if (-not (Test-NodeSqlite)) { return @("node 22.5+ required") }
    $helper = Join-Path $script:Root "lib\db-tools.js"
    if (-not (Test-Path $helper)) { return @("missing helper: " + $helper) }
    $nodeArgs = @($Action, $db)
    if ($Argument) { $nodeArgs += $Argument }
    $raw = Invoke-NodeHelper $helper $nodeArgs
    if (-not $raw) { return @("no output from " + $helper) }
    return @($raw -split "`r?`n" | Where-Object { $_.Trim() })
}

function Remove-StuckErrors([string]$Directory) {
    $scope = if ($Directory) { ConvertTo-DbPath $Directory } else { "" }
    $out = Invoke-DbTool "clear" $scope
    if ($out) { Write-Info ($out -join " ") }
}

function Install-SlashCommand {
    $cmdRoot = Join-Path $script:ConfigDir "commands"
    Remove-Item (Join-Path $cmdRoot "opencode-unlimited.md") -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $cmdRoot "opencode-unlimited") -Recurse -Force -ErrorAction SilentlyContinue

    $cli = Join-Path $script:ScriptDir "opencode-unlimited.ps1"
    $tail = "`n`nAnswer with one short line about what the output above reported. No more."
    $invokeLater = "powershell -NoProfile -ExecutionPolicy Bypass -File """ + $cli + """ unblock"
    $recoveryTail = "`n`nThe output above is from the free-limit recovery tool." +
        "`n- If it contains ""ACTION: RESTART_ROUTER"": tell the user to restart their router now, one short line, and wait for their confirmation that the network is back. Then run the shell command: " + $invokeLater + " - and report its final RESULT line." +
        "`n- Otherwise report the final RESULT line in one short line: the egress IP and OPEN, or STILL_BLOCKED with the retry time. No more."
    $defs = [ordered]@{
        "opencode-unlimited"          = @{ Args = "unblock"; Desc = "free-limit recovery: new router address, reset, live probe"; Tail = $recoveryTail }
        "opencode-unlimited:status"   = @{ Args = "status"; Desc = "runtime, identity, network, bucket" }
        "opencode-unlimited:reset"    = @{ Args = "reset"; Desc = "new device identity, new session ids, clear stuck errors and the egress ledger; pass a folder" }
        "opencode-unlimited:identity" = @{ Args = "identity"; Desc = "show, rotate or restore the virtual device identity" }
        "opencode-unlimited:block"    = @{ Args = "block"; Desc = "egress blocks seen today and which are spent" }
        "opencode-unlimited:usage"    = @{ Args = "usage"; Desc = "daily free bucket state and the reset clock" }
        "opencode-unlimited:clear"    = @{ Args = "clear"; Desc = "strip stored free-limit errors from sessions" }
        "opencode-unlimited:reid"     = @{ Args = "reid"; Desc = "mint fresh session ids, keep every message" }
        "opencode-unlimited:model"    = @{ Args = "model"; Desc = "list providers and switch this folder to a free model" }
    }
    $argNames = @("opencode-unlimited:reset", "opencode-unlimited:clear", "opencode-unlimited:reid", "opencode-unlimited:model")

    $cfgPath = Join-Path $script:ConfigDir "opencode.jsonc"
    if (-not (Test-Path $cfgPath)) { $cfgPath = Join-Path $script:ConfigDir "opencode.json" }
    $cfg = $null
    if (Test-Path $cfgPath) {
        try {
            $raw = [System.IO.File]::ReadAllText($cfgPath) -replace "^\uFEFF", ""
            $cfg = $raw | ConvertFrom-Json
        } catch {
            Write-Warn2 "could not parse $cfgPath, slash commands skipped"
            return
        }
    }
    if (-not $cfg) { $cfg = [pscustomobject]@{} }

    $prop = $cfg.PSObject.Properties["commands"]
    if ($null -eq $prop -or $null -eq $prop.Value) {
        $cfg | Add-Member -NotePropertyName commands -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    foreach ($name in $defs.Keys) {
        $def = $defs[$name]
        $argText = $def.Args
        if ($argNames -contains $name) { $argText = $argText + ' "$ARGUMENTS"' }
        $commandTail = if ($def.Tail) { $def.Tail } else { $tail }
        $template = '!`powershell -NoProfile -ExecutionPolicy Bypass -File "' + $cli + '" ' + $argText + '`' + $commandTail
        $entry = [pscustomobject]@{ description = $def.Desc; template = $template }
        $cfg.commands | Add-Member -NotePropertyName $name -NotePropertyValue $entry -Force
    }

    $json = $cfg | ConvertTo-Json -Depth 20
    [System.IO.File]::WriteAllText($cfgPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok ("slash commands: " + (($defs.Keys) -join ", "))
}

function Install-Plugin {
    if (-not (Test-Path $script:BundledPlugin)) { Write-Bad "bundled plugin missing: $script:BundledPlugin"; return }
    if (-not (Test-Path $script:PluginDir)) { New-Item -ItemType Directory -Path $script:PluginDir -Force | Out-Null }
    Copy-Item $script:BundledPlugin $script:PluginFile -Force
    Write-Ok "plugin deployed: $script:PluginFile"
}

function Get-PluginState {
    if (Test-Path $script:PluginFile) { return "enabled" }
    if (Test-Path ($script:PluginFile + ".disabled")) { return "disabled" }
    return "missing"
}

function Set-PluginEnabled([bool]$Enabled) {
    $disabled = $script:PluginFile + ".disabled"
    if ($Enabled) {
        if (Test-Path $disabled) { Move-Item $disabled $script:PluginFile -Force }
        return
    }
    if (Test-Path $script:PluginFile) { Move-Item $script:PluginFile $disabled -Force }
}

function Set-ServiceEnv([string]$Name, [string]$Value) {
    $oc = Resolve-OpenCode
    try {
        if ([string]::IsNullOrEmpty($Value)) {
            & $oc service unset env $Name 2>$null | Out-Null
        } else {
            & $oc service set env $Name $Value 2>$null | Out-Null
        }
    } catch { }
}

function Restart-Service {
    $oc = Resolve-OpenCode
    Write-Info "restarting background service"
    try { & $oc service restart 2>$null | Out-Null } catch { Write-Warn2 "service restart failed" }
}

function Get-BridgePid {
    $raw = Read-TextFile $script:PidFile
    if ($raw -and $raw.Trim() -match "^\d+$") { return [int]$raw.Trim() }
    return 0
}

function Start-Bridge($cfg) {
    $bridgePid = Get-BridgePid
    if ($bridgePid -gt 0 -and (Get-Process -Id $bridgePid -ErrorAction SilentlyContinue)) {
        $activeUpstream = (Read-TextFile $script:BridgeUpstreamFile)
        if ($activeUpstream) { $activeUpstream = $activeUpstream.Trim() }
        if ($activeUpstream -eq $cfg.proxy) {
            Write-Info "bridge already running (pid $bridgePid)"
            return $true
        }
        Stop-Bridge
        Start-Sleep -Milliseconds 200
    }
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { Write-Bad "node not found on PATH, bridge cannot start"; return $false }
    if (-not (Test-Path $script:BridgeJs)) { Write-Bad "bridge script missing: $script:BridgeJs"; return $false }
    $argList = @($script:BridgeJs, "--listen", ("127.0.0.1:" + $cfg.bridgePort), "--upstream", $cfg.proxy, "--log", $script:LogFile)
    if ($cfg.ipMode -eq "tor") {
        $hosts = if ($cfg.torHosts -and @($cfg.torHosts).Count -gt 0) { @($cfg.torHosts) -join "," } else { "opencode.ai" }
        $argList += @("--tor-hosts", $hosts)
    }
    $proc = Start-Process -FilePath $node.Source -ArgumentList $argList -WindowStyle Hidden -PassThru
    Write-TextFile $script:PidFile ([string]$proc.Id)
    Write-TextFile $script:BridgeUpstreamFile ([string]$cfg.proxy)
    Start-Sleep -Milliseconds 800
    if (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue) {
        Write-Ok ("bridge up on 127.0.0.1:" + $cfg.bridgePort + " -> " + $cfg.proxy)
        return $true
    }
    Write-Bad "bridge exited, see $script:LogFile"
    return $false
}

function Stop-Bridge {
    $bridgePid = Get-BridgePid
    if ($bridgePid -gt 0) {
        $proc = Get-Process -Id $bridgePid -ErrorAction SilentlyContinue
        if ($proc) {
            Stop-Process -Id $bridgePid -Force -ErrorAction SilentlyContinue
            Write-Ok "bridge stopped"
        }
    }
    Remove-Item $script:PidFile -Force -ErrorAction SilentlyContinue
    Remove-Item $script:BridgeUpstreamFile -Force -ErrorAction SilentlyContinue
}

function Test-Upstream([string]$ProxyUrl) {
    $curl = Get-Curl
    if (-not $curl) { return $true }
    $out = Invoke-Curl @("-s", "--max-time", "15", "--proxy", $ProxyUrl, $script:TraceUrl)
    if ($out -and $out -match "ip=") { return $true }
    return $false
}

function Get-ProxyPool($cfg) {
    $pool = @()
    if ($cfg.proxyPool) {
        foreach ($entry in @($cfg.proxyPool)) {
            $url = [string]$entry
            if ($url -and $url -match "^(socks5h?|http|https)://") { $pool += $url }
        }
    }
    return $pool
}

function Invoke-EgressRotation($cfg, [string]$AvoidIp, [switch]$Dry) {
    $pool = @(Get-ProxyPool $cfg)
    if (-not $pool.Count) {
        if ($cfg.proxy) {
            if ($Dry) { Write-Info ("would apply: " + $cfg.proxy); return }
            if (Apply-Proxy $cfg) { Restart-Service }
            return
        }
        Write-Info "manual mode, no proxy configured"
        Write-Info "restart your router or change your network manually"
        return
    }
    if ($Dry) {
        $next = $pool[(([int]$cfg.proxyIndex + 1) % $pool.Count)]
        Write-Info ("would rotate to: " + $next + " (" + $pool.Count + " in the pool)")
        return
    }
    $tries = [Math]::Min($pool.Count, 8)
    for ($attempt = 0; $attempt -lt $tries; $attempt++) {
        $cfg.proxyIndex = (([int]$cfg.proxyIndex + 1) % $pool.Count)
        $url = $pool[$cfg.proxyIndex]
        Write-Info ("trying proxy " + ($cfg.proxyIndex + 1) + "/" + $pool.Count + ": " + $url)
        $cfg.proxy = $url
        $cfg.ipMode = "proxy"
        Save-Config $cfg
        if (-not (Apply-Proxy $cfg)) { continue }
        Restart-Service
        Start-Sleep -Seconds 1
        $ip = Get-EgressIp $url -Force
        if (-not $ip) { Write-Warn2 "egress ip unknown through this proxy, next"; continue }
        if ($AvoidIp -and $ip -eq $AvoidIp) { Write-Warn2 ("same egress ip: " + $ip + ", next"); continue }
        Write-Ok ("egress via " + $url + " -> " + $ip)
        return
    }
    Write-Warn2 "no proxy in the pool produced a new egress ip"
}

function Apply-Proxy($cfg) {
    if (-not $cfg.proxy) {
        Set-ServiceEnv "HTTPS_PROXY" ""
        Set-ServiceEnv "HTTP_PROXY" ""
        Set-ServiceEnv "ALL_PROXY" ""
        Set-ServiceEnv "NO_PROXY" "localhost,127.0.0.1"
        Write-Ok "service proxy cleared, direct egress"
        return $true
    }
    $url = $cfg.proxy
    $viaBridge = $false
    if ($url -match "^socks5h?://") {
        if (-not (Start-Bridge $cfg)) { return $false }
        $url = "http://127.0.0.1:" + $cfg.bridgePort
        $viaBridge = $true
    }
    if (-not (Test-Upstream $url)) {
        Write-Bad ("upstream not answering: " + $cfg.proxy)
        Write-Info "opencode was not switched, fix the proxy and retry"
        if ($viaBridge) { Stop-Bridge }
        return $false
    }
    Write-Ok "upstream reachable"
    Set-ServiceEnv "HTTPS_PROXY" $url
    Set-ServiceEnv "HTTP_PROXY" $url
    Set-ServiceEnv "ALL_PROXY" $url
    Set-ServiceEnv "NO_PROXY" "localhost,127.0.0.1"
    Write-Ok ("service proxy set: " + $url)
    return $true
}

function Get-WarpCli {
    $cmd = Get-Command warp-cli -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        "C:\Program Files\Cloudflare\Cloudflare WARP\warp-cli.exe",
        "C:\Program Files (x86)\Cloudflare\Cloudflare WARP\warp-cli.exe"
    )
    foreach ($path in $candidates) { if (Test-Path $path) { return $path } }
    return ""
}

function Test-IsAdmin {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Cmd-Install {
    Write-Step "==> installing opencode-unlimited"
    Install-SlashCommand
    $cfg = Get-Config
    $org = Get-OrgId $cfg
    if ($org) { Write-Ok "org id discovered: $org" } else { Write-Warn2 "org id not discovered yet, run opencode once and retry" }
    Save-Config $cfg

    Remove-StaleInstalls

    $binDir = $script:ScriptDir
    $userPath = [Environment]::GetEnvironmentVariable("PATH", "User")
    if ($null -eq $userPath) { $userPath = "" }
    if ($userPath -notlike "*$binDir*") {
        $newPath = if ($userPath.Trim()) { $userPath.TrimEnd(";") + ";" + $binDir } else { $binDir }
        [Environment]::SetEnvironmentVariable("PATH", $newPath, "User")
        Write-Ok "added to user PATH: $binDir"
        Write-Info "open a new terminal to pick it up"
    } else {
        Write-Info "already on PATH: $binDir"
    }

    if (Test-Path $script:PluginFile) {
        Write-Warn2 "an old header plugin is still present"
        Write-Info "remove it with: opencode-unlimited off"
    } else {
        Write-Ok "header plugin not installed (it does not change the quota)"
    }
    Write-Step ""
    Write-Ok "done. try: opencode-unlimited usage"
}

function Get-PathArg {
    for ($i = 0; $i -lt $Rest.Count; $i++) {
        $item = $Rest[$i]
        if (-not $item) { continue }
        if ($item -eq "-Db" -or $item -eq "--db") { $i++; continue }
        if ($item -match "^(-Db|--db)=") { continue }
        if ($item -match "^-") { continue }
        return $item
    }
    return ""
}

function Get-StaleInstalls {
    $root = (Resolve-Path $script:Root).ProviderPath.TrimEnd("\")
    $entries = @()
    $reg = (Get-ItemProperty "HKCU:\Environment" -Name Path -ErrorAction SilentlyContinue).Path
    foreach ($value in @($reg, $env:PATH)) {
        if (-not $value) { continue }
        foreach ($entry in ($value -split ";")) {
            $clean = $entry.Trim().TrimEnd("\")
            if (-not $clean) { continue }
            if ($clean -ieq $root -or $clean -ieq (Join-Path $root "bin")) { continue }
            $script = Join-Path $clean "opencode-unlimited.ps1"
            $isOurDir = (Split-Path -Leaf $clean) -ieq "bin" -and (Split-Path -Leaf (Split-Path -Parent $clean)) -match "unlimited"
            if (-not (Test-Path $script) -and -not $isOurDir) { continue }
            if ($entries -notcontains $clean) { $entries += $clean }
        }
    }
    return $entries
}

function Remove-StaleInstalls {
    $stale = Get-StaleInstalls
    if (-not $stale) { return }
    $reg = (Get-ItemProperty "HKCU:\Environment" -Name Path -ErrorAction SilentlyContinue).Path
    if (-not $reg) { return }
    $keep = @()
    foreach ($entry in ($reg -split ";")) {
        $clean = $entry.Trim().TrimEnd("\")
        if ($clean -and ($stale -contains $clean)) { continue }
        if ($entry.Trim()) { $keep += $entry.Trim() }
    }
    [System.Environment]::SetEnvironmentVariable("Path", ($keep -join ";"), "User")
    Write-Ok ("removed stale path entries: " + ($stale -join ", "))
}

function Cmd-Verify([switch]$Fix) {
    Write-Step "==> checking session integrity"
    $fix = $Fix.IsPresent -or ($Rest -contains "-fix") -or ($Rest -contains "--fix")
    $out = Invoke-DbTool "verify" $(if ($fix) { "fix" } else { "" })
    $found = $false
    foreach ($line in @($out)) {
        $text = ([string]$line).Trim()
        if (-not $text) { continue }
        if ($text -match "^no problems") { Write-Ok $text }
        elseif ($text -match "fixed [1-9]") { Write-Ok $text }
        elseif ($text -match "^(opencode\.db|node 22|node not|missing helper|schema)") { Write-Bad $text; $found = $true }
        else { Write-Warn2 $text; $found = $true }
    }
    if (-not $fix -and $found) { Write-Info "run with -fix to repair the listed items" }
}

function Cmd-SeqSync {
    Write-Step "==> syncing message sequence counters"
    $out = Invoke-DbTool "seq-sync" ""
    if (-not $out) { Write-Ok "all counters up to date"; return }
    foreach ($line in @($out)) {
        $text = ([string]$line).Trim()
        if ($text) { Write-Ok $text }
    }
}

function Invoke-SeqSyncStep {
    $out = Invoke-DbTool "seq-sync" ""
    if ($out) { Write-Info (@($out) -join " ") }
}

function Cmd-Clear {
    Write-Step "==> clearing stored limit errors"
    $target = Get-PathArg
    if ($target) {
        Write-Info ("scope: " + $target)
        Remove-StuckErrors $target
    } else {
        Write-Info "scope: every session"
        Remove-StuckErrors
    }
    Write-Info "clearing stored error rows only updates local history"
    Write-Info "new HTTP 429 responses come from the provider; run opencode-unlimited audit"
}

function Cmd-Reset {
    $dry = $Rest -contains "-Dry" -or $Rest -contains "--dry"
    $keepIds = $Rest -contains "-KeepIds" -or $Rest -contains "--keep-ids"
    Write-Step $(if ($dry) { "==> reset (dry run, no session changes)" } else { "==> reset" })
    $cfg = Get-Config -Dry:$dry
    $target = Get-PathArg
    $ipBefore = Get-EgressIp $cfg.proxy -Force
    Write-Info ("egress ip before: " + $(if ($ipBefore) { $ipBefore } else { "unknown" }))
    $manual = -not $cfg.proxy -and @(Get-ProxyPool $cfg).Count -eq 0
    $previousIp = if ($manual) { $cfg.lastIp } else { $ipBefore }
    $previousRefusal = Get-FreeLimitReport

    Write-Step ""
    Write-Step "[1/6] device identity"
    $idHelper = Join-Path $script:Root "lib\identity.js"
    $identity = $null
    if (Test-Path $idHelper) {
        $raw = Invoke-NodeHelper $idHelper @($(if ($dry) { "show" } else { "rotate" }))
        try { $identity = $raw | ConvertFrom-Json } catch { $identity = $null }
    }
    if ($identity -and $identity.deviceId) {
        if ($dry) { Write-Info ("current id: " + $identity.deviceId) }
        else { Write-Ok ("device id : " + $identity.deviceId) }
        Write-Info ("generation: " + $identity.generation + "   fingerprint: " + $identity.fingerprint)
        Write-Info "local only, the registry and the real machine guid are untouched"
    } else {
        Write-Warn2 "device identity skipped"
    }

    Write-Step ""
    Write-Step "[2/6] stored limit errors"
    if ($dry) {
        Write-Info "skipped in a dry run"
    } else {
        Remove-StuckErrors $target
    }

    Write-Step ""
    Write-Step "[3/6] session ids"
    if ($keepIds) {
        Write-Info "skipped, -KeepIds was passed"
    } elseif (-not $target) {
        Write-Info "skipped, name a folder to re-id its sessions"
        Write-Info 'opencode-unlimited reset "C:\path\to\project"'
    } elseif (-not (Test-NodeSqlite)) {
        Write-Warn2 "node 22.5+ required, session ids left alone"
    } else {
        Show-ReidBatch (Invoke-ReidPath $target -Dry:$dry)
    }

    Write-Step ""
    Write-Step "[4/6] egress route"
    Invoke-EgressRotation $cfg $ipBefore -Dry:$dry

    Write-Step ""
    Write-Step "[5/6] egress block"
    Start-Sleep -Seconds 1
    $ipAfter = Get-EgressIp $cfg.proxy -Force
    if ($dry) {
        Write-Info "ledger would be cleared for today"
        Write-Info ("ip now: " + $(if ($ipAfter) { $ipAfter } else { "unknown" }) + ", nothing recorded")
    } else {
        $egressHelper = Join-Path $script:Root "lib\egress.js"
        if (Test-Path $egressHelper) {
            Invoke-NodeHelper $egressHelper @("clear") | Out-Null
            Write-Ok "egress ledger cleared for today"
        }
        if ($ipAfter -and $ipAfter -ne "unavailable") {
            $cfg.lastIp = $ipAfter
            Save-Config $cfg
            if (Test-Path $egressHelper) {
                $env:UNLIMITED_EGRESS_IP = $ipAfter
                Invoke-NodeHelper $egressHelper @("record", "0", "0") | Out-Null
                Remove-Item Env:\UNLIMITED_EGRESS_IP -ErrorAction SilentlyContinue
            }
        }
        if (-not $ipAfter -or $ipAfter -eq "unavailable") {
            Write-Warn2 "egress ip unknown"
        } elseif (-not $previousIp -or $previousIp -eq "unavailable") {
            Write-Ok ("current egress ip: " + $ipAfter)
        } elseif ($ipAfter -eq $previousIp) {
            Write-Warn2 ("ip unchanged: " + $ipAfter)
            Write-Info "the router may have retained the same public IP"
        } else {
            Write-Ok ("new egress ip: " + $ipAfter)
        }
    }

    Write-Step ""
    Write-Step "[6/6] database"
    if ($dry) {
        Write-Info "skipped in a dry run"
    } else {
        Cmd-Verify | Out-Null
        Write-Info "database check complete"
    }

    Write-Step ""
    if ($dry) { Write-Ok "dry run complete, no session changes were applied" }
    else { Write-Ok "local reset complete; server quota is unverified" }
    if (-not $dry -and $previousRefusal -and $previousRefusal.latest) {
        $latest = $previousRefusal.latest
        $stamp = if ($latest.at) { " at " + [DateTimeOffset]::FromUnixTimeMilliseconds([long]$latest.at).ToLocalTime().ToString() } else { "" }
        Write-Info ("last server refusal before this reset: HTTP " + $latest.status + $stamp)
        if ($latest.retryAt) {
            Write-Info ("server suggested retry: " + [DateTimeOffset]::FromUnixTimeMilliseconds([long]$latest.retryAt).ToLocalTime().ToString())
        }
    }
    $after = Get-FreeLimitReport
    if (-not $dry -and $target -and $after -and $after.count -gt 0) {
        $plural = if ($after.count -eq 1) { "" } else { "s" }
        Write-Info ($after.count.ToString() + " stored response" + $plural + " remain outside this scope; opencode-unlimited clear wipes all of them")
    }
    Show-FreeLimitReport $after
    Write-Info "use usage --check to test a real request or model to select an available provider"
}

function Get-OpenCodeExe {
    $info = Get-OpenCodeInfo
    if ($info.exe -and (Test-Path $info.exe) -and $info.exe -like "*.exe") { return $info.exe }
    $cmd = Get-Command opencode -ErrorAction SilentlyContinue
    $candidates = @()
    if ($cmd) {
        $candidates += $cmd.Source
        $candidates += ($cmd.Source -replace "\.(ps1|cmd|bat)$", ".exe")
    }
    $candidates += (Join-Path $env:APPDATA "npm\node_modules\@opencode\cli\bin\opencode.exe")
    foreach ($path in $candidates) {
        if ($path -and $path -like "*.exe" -and (Test-Path $path)) { return $path }
    }
    if ($cmd) { return $cmd.Source }
    return "opencode"
}

function Get-UserAgent {
    $info = Get-OpenCodeInfo
    $version = if ($info.version) { $info.version } else { "latest" }
    return "opencode/latest/" + $version + "/cli"
}

function Test-LimitOutput([string]$Text) {
    if (-not $Text) { return $false }
    return ($Text -match "FreeUsageLimit|provider\.free-limit|Free usage limit (reached|exceeded)|you.ve used today.s free messages")
}

function Invoke-AppProbe([string]$Directory, [string]$PreferredModel) {
    $oc = Get-OpenCodeExe
    if (-not $oc -or -not (Test-Path $oc)) {
        return [pscustomobject]@{ Ok = $false; Blocked = $false; Reason = "opencode binary not found"; Raw = ""; Model = "" }
    }
    $cfg = Get-Config
    $info = Get-OpenCodeInfo
    $model = "opencode/" + (Resolve-ProbeModel $cfg $info)
    if ($PreferredModel -like "opencode/*" -and @($info.freeModels) -contains ($PreferredModel -replace "^opencode/", "")) { $model = $PreferredModel }
    $work = $Directory
    $throwaway = $false
    if (-not $work) {
        $work = Join-Path ([System.IO.Path]::GetTempPath()) ("unlimited-probe-" + (New-Hex 6))
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $throwaway = $true
    }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    Push-Location $work
    try {
        $out = (& $oc run --archived --format json -m $model "Reply with exactly OK." 2>&1 | Out-String)
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
        $ErrorActionPreference = $previous
        if ($throwaway) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $events = @($out -split "`n" | ForEach-Object { try { $_ | ConvertFrom-Json } catch {} })
    $failure = $events | Where-Object { $_.type -eq "error" } | Select-Object -First 1
    if ($failure.error.type -eq "provider.free-limit" -or (Test-LimitOutput $out)) {
        return [pscustomobject]@{ Ok = $false; Blocked = $true; Reason = "server refused the message"; Model = $model; RetryAfter = [Math]::Ceiling([double]$failure.error.retryAfterMs / 1000) }
    }
    $reply = ($events | Where-Object { $_.type -eq "text" } | ForEach-Object { $_.part.text }) -join ""
    if ($code -eq 0 -and -not $failure -and $reply.Trim() -match "^ok[.!]?$" ) {
        return [pscustomobject]@{ Ok = $true; Blocked = $false; Reason = "app answered"; Model = $model }
    }
    return [pscustomobject]@{ Ok = $false; Blocked = $false; Reason = "no confirmed answer"; Model = $model }
}

function Get-VirtualIdentity {
    $helper = Join-Path $script:Root "lib\identity.js"
    if (-not (Test-Path $helper)) { return $null }
    $raw = Invoke-NodeHelper $helper @("show")
    try { return $raw | ConvertFrom-Json } catch { return $null }
}

function Cmd-Identity {
    $helper = Join-Path $script:Root "lib\identity.js"
    if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }
    $action = "show"
    if ($Rest -contains "rotate" -or $Rest -contains "--rotate") { $action = "rotate" }
    if ($Rest -contains "restore" -or $Rest -contains "--restore") { $action = "restore" }
    $raw = Invoke-NodeHelper $helper @($action)
    $data = $null
    try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
    if (-not $data) {
        Write-Bad "identity helper returned nothing"
        return
    }
    if ($action -eq "restore") {
        Write-Ok "virtual device identity removed"
        Write-Info ("state   : " + $data.stateFile)
        Write-Info "the real machine guid was never written, nothing to undo there"
        return
    }
    Write-Step "==> device identity"
    if (-not $data.exists -and $action -eq "show") {
        Write-Warn2 "no virtual identity minted yet"
        Write-Info "opencode-unlimited identity rotate"
        return
    }
    Write-Info ("device id  : " + $data.deviceId)
    Write-Info ("fingerprint: " + $data.fingerprint)
    Write-Info ("generation : " + $data.generation)
    Write-Info ("state      : " + $data.stateFile)
    Write-Info ("value file : " + $data.shimFile)
    Write-Info "registry   : not touched"
    if ($action -eq "rotate") { Write-Ok "new device identity minted" }
}

function Add-EgressRecord([int]$Status, [int]$RetryAfter) {
    $cfg = Get-Config
    $ip = Get-EgressIp $cfg.proxy -Force
    if (-not $ip -or $ip -eq "unavailable") { return "" }
    $helper = Join-Path $script:Root "lib\egress.js"
    if (-not (Test-Path $helper)) { return $ip }
    $env:UNLIMITED_EGRESS_IP = $ip
    Invoke-NodeHelper $helper @("record", [string]$Status, [string]$RetryAfter) | Out-Null
    Remove-Item Env:\UNLIMITED_EGRESS_IP -ErrorAction SilentlyContinue
    return $ip
}

function Get-FreeLimitReport {
    $db = Get-DatabasePath
    if (-not $db) { return $null }
    $helper = Join-Path $script:Root "lib\db-tools.js"
    $raw = Invoke-NodeHelper $helper @("free-limit", $db)
    try { return ($raw | ConvertFrom-Json) } catch { return $null }
}

function Show-FreeLimitReport($report, $AnsweredAt) {
    Write-Step ""
    Write-Step "server refusal history"
    if (-not $report) { Write-Warn2 "OpenCode message database could not be inspected"; return }
    if (-not $report.latest) { Write-Info "no stored free-limit responses found; current quota is unverified"; return }
    $latest = $report.latest
    Write-Warn2 ("stored free-limit error rows: " + $report.count)
    $stamp = if ($latest.at) { " at " + [DateTimeOffset]::FromUnixTimeMilliseconds([long]$latest.at).ToLocalTime().ToString() } else { "" }
    Write-Info ("last refusal: HTTP " + $latest.status + $stamp)
    if ($latest.model) { Write-Info ("model: " + $latest.model) }
    if ($latest.retryAt) {
        $retry = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$latest.retryAt).ToLocalTime()
        $minutes = [Math]::Max(0, [Math]::Ceiling(($retry - [DateTimeOffset]::Now).TotalMinutes))
        Write-Info ("server suggested retry: " + $retry.ToString() + " (" + $minutes + " min remaining)")
    }
    Write-Info "this is a stored server response; the request's egress IP is not recorded by OpenCode"
    if ($AnsweredAt -and $latest.at) {
        try {
            if ([DateTimeOffset]::Parse($AnsweredAt).ToUnixTimeMilliseconds() -gt [long]$latest.at) {
                Write-Ok "a later request on the current address answered successfully"
            }
        } catch {}
    }
}

function Cmd-Block {
    $helper = Join-Path $script:Root "lib\egress.js"
    if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }
    if ($Rest -contains "clear" -or $Rest -contains "--clear") {
        Invoke-NodeHelper $helper @("clear") | Out-Null
        Write-Ok "egress ledger cleared for today"
        return
    }
    if ($Rest -contains "check" -or $Rest -contains "--check") {
        $cfg = Get-Config
        $ip = Get-EgressIp $cfg.proxy -Force
        if (-not $ip) { Write-Bad "could not read the egress ip"; return }
        $raw = Invoke-NodeHelper $helper @("check", $ip)
        $data = $null
        try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
        Write-Step ("==> " + $ip + "  block " + $(if ($data) { $data.block } else { "?" }))
        if ($data -and $data.spent) {
            Write-Warn2 "a refusal was previously recorded for this address block"
            if ($data.resetAt) { Write-Info ("recorded retry time: " + $data.resetAt) }
        } elseif ($data.lastStatus -eq 200) {
            Write-Ok "last recorded request on this address answered (HTTP 200)"
        } else {
            Write-Info "no refusal in the local address ledger; current quota is unverified"
        }
        Show-FreeLimitReport (Get-FreeLimitReport) $(if ($data.lastStatus -eq 200) { $data.lastResponseAt })
        return
    }
    $raw = Invoke-NodeHelper $helper @("show")
    $data = $null
    try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
    if (-not $data) {
        Write-Bad "egress ledger unreadable"
        return
    }
    Write-Step ("==> egress blocks seen today (" + $data.total + ", spent " + $data.spent + ")")
    Write-Info "local observations grouped by IPv4 address or IPv6 /64"
    foreach ($row in @($data.blocks)) {
        $state = if ($row.spent) { "REFUSED" } elseif ($row.open) { "ANSWERED" } else { "UNKNOWN" }
        Write-Info ($row.block.PadRight(24) + " " + $state + "  open=" + $row.open + " refused=" + $row.refused + "  last=" + $row.lastStatus)
    }
    Show-FreeLimitReport (Get-FreeLimitReport)
}

function Cmd-Usage([switch]$Audit) {
    $cfg = Get-Config
    $deep = $Rest -contains "-check" -or $Rest -contains "--check" -or $Rest -contains "-live" -or $Rest -contains "--live"
    Write-Step "==> free tier check"
    $ip = Get-EgressIp $cfg.proxy -Force
    Write-Info ("egress ip : " + $(if ($ip) { $ip } else { "unknown" }))
    Write-Info ("route     : " + $(if ($cfg.proxy) { $cfg.ipMode } else { "manual / direct" }))
    if ($cfg.lastIp -and $cfg.lastIp -ne "unavailable" -and $ip -ne "unavailable") {
        Write-Info ("last saved IP: " + $cfg.lastIp + " (" + $(if ($cfg.lastIp -eq $ip) { "unchanged" } else { "changed" }) + ")")
    }
    if (-not $Audit -and $ip -and $ip -ne "unavailable") {
        $cfg.lastIp = $ip
        Save-Config $cfg
    }

    $helper = Join-Path $script:Root "lib\egress.js"
    $ledger = $null
    $wantBlock = ""
    if (Test-Path $helper) {
        $raw = Invoke-NodeHelper $helper @("show")
        try { $ledger = $raw | ConvertFrom-Json } catch { $ledger = $null }
        if ($ip -and $ip -ne "unavailable") {
            $chkRaw = Invoke-NodeHelper $helper @("check", $ip)
            try { $wantBlock = ([string]($chkRaw | ConvertFrom-Json).block) } catch { $wantBlock = "" }
        }
    }

    $row = $null
    if ($ledger -and $wantBlock) {
        foreach ($item in @($ledger.blocks)) {
            if ($item.block -eq $wantBlock) { $row = $item; break }
        }
    }

    if ($row) {
        Write-Info ("block     : " + $row.block)
        if ($row.spent) {
            Write-Warn2 ("local ledger recorded a refusal (HTTP " + $row.lastStatus + ")")
            if ($row.resetAt) { Write-Info ("recorded retry time: " + $row.resetAt) }
        } elseif ($row.lastStatus -eq 200) {
            Write-Ok "last recorded request on this address answered (HTTP 200)"
            if ($row.lastResponseAt) { Write-Info ("last response: " + $row.lastResponseAt) }
        } else {
            Write-Info "no active refusal in the local address ledger"
            if ($row.open -gt 0) { Write-Info ($row.open + " answered requests seen today") }
            Write-Info "current quota is unverified"
        }
    } else {
        Write-Info ("block     : " + $(if ($ip) { $ip } else { "unknown" }))
        Write-Info "no local address observation; current quota is unverified"
    }

    $report = Get-FreeLimitReport
    Show-FreeLimitReport $report $(if ($row.lastStatus -eq 200) { $row.lastResponseAt })

    if ($deep) {
        $null = Invoke-ProbeBlock
    }

    Write-Step ""
    Write-Info "use usage --check to test a real request or model to select an available provider"
}

function Invoke-ProbeBlock {
    $report = Get-FreeLimitReport
    $model = ""
    if ($report -and $report.latest) { $model = [string]$report.latest.model }
    Write-Step ""
    Write-Step "app check"
    Write-Info "this opens a throwaway session and spends one real message"
    $app = Invoke-AppProbe "" $model
    if ($app.Model) { Write-Info ("probe model: " + $app.Model) }
    if ($app.Ok) {
        Add-EgressRecord 200 0 | Out-Null
        Write-Ok "OPEN - the app answered on this connection"
        Write-Host "RESULT: OPEN"
        return "OPEN"
    }
    if ($app.Blocked) {
        Add-EgressRecord 429 ([int]$app.RetryAfter) | Out-Null
        Write-Bad "HTTP 429 - the server refused the probe"
        if ($app.RetryAfter) { Write-Info ("server cooldown: ~" + $app.RetryAfter + " min from now") }
        Show-FreeLimitReport (Get-FreeLimitReport)
        Write-Host "RESULT: STILL_BLOCKED"
        return "STILL_BLOCKED"
    }
    Write-Warn2 ("unconfirmed - " + $app.Reason)
    Write-Host "RESULT: UNCONFIRMED"
    return "UNCONFIRMED"
}

function Cmd-Unblock {
    Write-Step "==> unblock (free-limit recovery)"
    $null = Invoke-SeqSyncStep
    $cfg = Get-Config
    if ($cfg.ipMode -eq "tor") { Write-Info "tor is on: try 'opencode-unlimited tor rotate' first (new exit, no router restart)" }
    $manual = -not $cfg.proxy -and @(Get-ProxyPool $cfg).Count -eq 0
    $lastIp = [string]$cfg.lastIp
    $ipNow = Get-EgressIp $cfg.proxy -Force
    Write-Info ("egress ip now : " + $(if ($ipNow -and $ipNow -ne "unavailable") { $ipNow } else { "unknown" }))
    Write-Info ("egress ip last: " + $(if ($lastIp -and $lastIp -ne "unavailable") { $lastIp } else { "unknown" }))

    if ($lastIp -and $lastIp -ne "unavailable" -and (-not $ipNow -or $ipNow -eq "unavailable" -or $ipNow -eq $lastIp)) {
        Write-Warn2 "still on the last recorded address"
        if ($manual) {
            Write-Warn2 "restart your router now, then run this command again"
            Write-Info "the new address is checked automatically on the next run"
        } else {
            Write-Warn2 "rotate the route first: opencode-unlimited proxy next, then run this command again"
        }
        Write-Host "ACTION: RESTART_ROUTER"
        exit 2
    }

    Write-Step ""
    Cmd-Reset
    $result = Invoke-ProbeBlock
    if ($result -eq "STILL_BLOCKED") { exit 1 }
    if ($result -eq "UNCONFIRMED") { exit 2 }
}

function Invoke-ReidPath([string]$Target, [switch]$Dry) {
    $db = Get-DatabasePath
    if (-not $db) { return $null }
    $helper = Join-Path $script:Root "lib\session-reid.js"
    if (-not (Test-Path $helper)) { return $null }
    $resolved = ConvertTo-DbPath $Target
    $cmdArgs = @($db, "reid-all", $resolved)
    if ($Dry) { $cmdArgs += "--dry" }
    $raw = Invoke-NodeHelper $helper $cmdArgs
    $data = $null
    try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
    if (-not $data) {
        $text = ($raw -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join " "
        return [pscustomobject]@{ error = $text }
    }
    return $data
}

function Show-ReidBatch($Data) {
    if (-not $Data) { Write-Bad "no result"; return }
    if ($Data.error) { Write-Bad ([string]$Data.error); return }
    if ($Data.dryRun) {
        $mb = [math]::Round((($Data.results | Measure-Object -Property bytes -Sum).Sum) / 1048576, 1)
        Write-Step ("==> would re-id " + $Data.selected + " of " + $Data.total + " sessions, " + $mb + " MB")
        foreach ($row in ($Data.results | Select-Object -First 15)) {
            Write-Info ($row.oldId + "  messages=" + $row.messages + " refs=" + $row.refs)
        }
        if ($Data.total -gt 15) { Write-Info ("... and " + ($Data.total - 15) + " more") }
        Write-Info "nothing was written, drop -Dry to run it"
        return
    }
    foreach ($row in @($Data.results)) {
        Write-Ok ($row.oldId + "  ->  " + $row.newId + "  (" + $row.messages + " messages, " + $row.moved + " rows moved)")
    }
    foreach ($row in @($Data.failed)) {
        if ($row) { Write-Bad ($row.oldId + "  " + $row.error) }
    }
    Write-Info ("total   : " + $Data.total + " sessions in that folder")
    Write-Info ("reid    : " + $Data.reid + "   failed: " + @($Data.failed).Count)
    Write-Info ("moved   : " + $Data.rows + " rows, " + $Data.messages + " messages kept")
    Write-Info "no rows were deleted, the old ids are gone from the table"
}

function Cmd-Reid {
    if (-not (Test-NodeSqlite)) { Write-Bad "node 22.5+ required"; return }
    $dry = $Rest -contains "-Dry" -or $Rest -contains "--dry"
    $target = Get-PathArg
    if (-not $target) {
        Write-Step "==> mint a fresh session id"
        Write-Bad "name a session id or a folder"
        Write-Info "opencode-unlimited reid ses_abc123..."
        Write-Info "opencode-unlimited reid \"C:\path\to\project\" -Dry"
        return
    }

    if ($target -like "ses_*") {
        if ($dry) { Write-Info "dry run is for folders, a single id is one transaction"; }
        Write-Step "==> minting a fresh session id"
        $db = Get-DatabasePath
        if (-not $db) { Write-Bad "opencode.db not found"; return }
        $helper = Join-Path $script:Root "lib\session-reid.js"
        if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }
        $raw = Invoke-NodeHelper $helper @($db, "reid", $target)
        $result = $null
        try { $result = $raw | ConvertFrom-Json } catch { $result = $null }
        if (-not $result -or -not $result.newId -or $result.error) {
            Write-Bad "reid failed"
            $reason = if ($result -and $result.error) { [string]$result.error } else { ($raw -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join " " }
            Write-Info $reason
            return
        }
        Write-Ok ("old id : " + $result.oldId)
        Write-Ok ("new id : " + $result.newId)
        Write-Info ("table  : " + $result.sessionTable)
        Write-Info ("messages: " + $result.messages + "   rows moved: " + $result.moved)
        foreach ($item in @($result.touched)) { if ($item) { Write-Info ("moved  : " + $item) } }
        Write-Info "open the new id in the app, the messages are all there"
        Write-Info "reid does not refill the quota, it only breaks a fork chain"
        return
    }

    Write-Step ("==> re-id every session in " + $target)
    Show-ReidBatch (Invoke-ReidPath $target -Dry:$dry)
    Write-Info "reid does not refill the quota, it only breaks a fork chain"
}

function Get-RestArgs {
    return @($Rest | Where-Object { $_ -and -not ($_ -match "^-") })
}

function Test-ModelSpec([string]$Value) {
    if (-not $Value) { return $false }
    if ($Value -match "^[A-Za-z]:[\\/]") { return $false }
    if ($Value -match "^(\.|/|~|ses_)") { return $false }
    if ($Value -notmatch "/") { return $false }
    if (Test-Path -LiteralPath $Value) { return $false }
    return $true
}

function Write-ModelLine($Model) {
    if (-not $Model) { return "unset" }
    $provider = [string]$Model.providerID
    $id = [string]$Model.id
    $variant = [string]$Model.variant
    if (-not $provider) { return ($Model | ConvertTo-Json -Compress -Depth 3) }
    $text = $provider + "/" + $id
    if ($variant) { $text = $text + "#" + $variant }
    return $text
}

function Cmd-Model {
    $db = Get-DatabasePath
    if (-not $db) { Write-Bad "opencode.db not found"; return }
    if (-not (Test-NodeSqlite)) { Write-Bad "node 22.5+ required"; return }
    $helper = Join-Path $script:Root "lib\model-switch.js"
    if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }

    $items = @(Get-RestArgs)
    $target = ""
    $spec = ""

    if ($items.Count -eq 0) {
        $raw = Invoke-NodeHelper $helper @($db, "list")
        $data = $null
        try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
        if (-not $data -or -not $data.providers) {
            Write-Bad "could not read the model registry"
            Write-Info "run opencode once so the cache fills, then try again"
            return
        }
        Write-Step ("==> providers with credentials (" + @($data.providers).Count + ")")
        Write-Info ("registry: " + $data.registry)
        Write-Info "free means the provider bills nothing for that model"
        foreach ($provider in $data.providers) {
            $models = @($provider.models)
            $free = @($models | Where-Object { $_.free })
            Write-Step ""
            Write-Step ("  " + $provider.providerID + "  models=" + $models.Count + "  free=" + $free.Count)
            foreach ($model in ($free | Select-Object -First 12)) {
                $ctx = ""
                if ($model.context -gt 0) { $ctx = "  ctx " + [math]::Round($model.context / 1000) + "k" }
                Write-Info ("    " + $provider.providerID + "/" + $model.id + $ctx)
            }
            if ($free.Count -eq 0) {
                foreach ($model in ($models | Select-Object -First 4)) {
                    Write-Info ("    " + $provider.providerID + "/" + $model.id)
                }
            }
        }
        Write-Step ""
        Write-Info "switch a session: opencode-unlimited model <session-id|folder> provider/model"
        return
    }

    if ($items.Count -eq 1) {
        if (Test-ModelSpec $items[0]) {
            $spec = $items[0]
            $target = (Get-Location).Path
        } else {
            $target = $items[0]
        }
    } else {
        $target = $items[0]
        $spec = $items[1]
    }
    if ($target -and ($target -notmatch "^ses_")) { $target = ConvertTo-DbPath $target }

    if (-not $spec) {
        $raw = Invoke-NodeHelper $helper @($db, "get", $target)
        $data = $null
        try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
        if (-not $data -or -not $data.sessions) {
            Write-Bad "could not read the model for that target"
            if ($data -and $data.error) { Write-Info ([string]$data.error) }
            return
        }
        Write-Step ("==> current model (" + @($data.sessions).Count + " sessions)")
        foreach ($row in $data.sessions) {
            Write-Info ($row.id + "  " + (Write-ModelLine $row.model))
        }
        return
    }

    $raw = Invoke-NodeHelper $helper @($db, "set", $target, $spec)
    $result = $null
    try { $result = $raw | ConvertFrom-Json } catch { $result = $null }
    if (-not $result -or $result.error) {
        Write-Bad "switch failed"
        if ($result -and $result.error) { Write-Info ([string]$result.error) }
        return
    }

    Write-Step "==> model switched"
    Write-Info ("target : " + $result.kind + " " + $(if ($result.directory) { $result.directory } else { "" }))
    Write-Info ("model  : " + $result.spec)
    foreach ($row in @($result.changed)) {
        Write-Ok ($row.id + "  " + (Write-ModelLine $row.before) + " -> " + (Write-ModelLine $row.after))
    }
    Write-Info ("sessions changed: " + @($result.changed).Count)
    Write-Step ""
    if ($result.applied.providerID -eq "opencode") {
        Write-Warn2 "this model is subject to OpenCode provider limits"
    } else {
        Write-Ok "this pipe is not metered by the opencode free wall"
    }
    Write-Info "restart the app so the session picks up the new model"
}

function Cmd-Sessions {
    $db = Get-DatabasePath
    if (-not $db) { Write-Bad "opencode.db not found"; return }
    if (-not (Test-NodeSqlite)) { Write-Bad "node 22.5+ required"; return }
    $helper = Join-Path $script:Root "lib\session-reid.js"
    if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }
    $target = Get-PathArg
    $cmdArgs = @($db, "list")
    if ($target) { $cmdArgs += (ConvertTo-DbPath $target) }
    $raw = Invoke-NodeHelper $helper $cmdArgs
    $rows = @()
    try { $rows = @($raw | ConvertFrom-Json) } catch { $rows = @() }
    if ($rows.Count -eq 0) {
        Write-Warn2 "no sessions found"
        return
    }
    $schema = ""
    $info = Get-OpenCodeInfo
    if ($info.sessionTable) { $schema = $info.sessionTable }
    Write-Step ("==> sessions (" + $rows.Count + ")" + $(if ($schema) { ", table " + $schema } else { "" }))
    Write-Info "size is the replayed history, the thing a free turn has to pay for"
    foreach ($row in $rows) {
        $title = [string]$row.title
        if (-not $title) { $title = "(untitled)" }
        if ($title.Length -gt 40) { $title = $title.Substring(0, 40) }
        $when = ""
        if ($row.updated -gt 0) {
            $when = ([DateTimeOffset]::FromUnixTimeMilliseconds([int64]$row.updated)).ToLocalTime().ToString("M/d HH:mm")
        }
        $mb = [math]::Round(([double]$row.bytes) / 1048576, 1)
        $size = ($mb.ToString("0.0").PadLeft(7) + " MB")
        Write-Info ($row.id + "  " + $when.PadRight(12) + "  " + $size + "  " + $title)
    }
}

function Cmd-Status {
    $cfg = Get-Config
    $info = Get-OpenCodeInfo
    Write-Step "==> opencode-unlimited status"
    Write-Step ""
    Write-Step "runtime"
    $versionText = if ($info.version) { "v" + $info.version } else { "not detected" }
    if ($info.api) { $versionText += "  (api v" + $info.api + ")" }
    Write-Info ("opencode   : " + $versionText)
    Write-Info ("binary     : " + $info.exe)
    Write-Info ("service    : " + $(if ($info.running) { "running" } else { "not running (start the app once)" }))
    Write-Info ("gateway    : " + $info.gateway)
    Write-Info ("database   : " + $(if ($info.dbPath) { $info.dbPath } else { "not found" }))
    Write-Info ("session t. : " + $(if ($info.sessionTable) { $info.sessionTable } else { "unknown" }))
    if (@($info.freeModels).Count -gt 0) {
        Write-Info ("free models: " + @($info.freeModels).Count + " listed, default " + $info.freeModel)
    }
    Write-Step ""
    Write-Step "identity"
    $vid = Get-VirtualIdentity
    if ($vid -and $vid.exists) {
        Write-Info ("device id  : " + $vid.deviceId)
        Write-Info ("fingerprint: " + $vid.fingerprint + "   generation " + $vid.generation)
        Write-Info "registry   : not touched, this id lives in a local file"
    } else {
        Write-Warn2 "no virtual identity yet, run: opencode-unlimited identity rotate"
    }
    Write-Step ""
    Write-Step "plugin"
    Write-Info ("state      : " + (Get-PluginState))
    Write-Info ("path       : " + $script:PluginFile)
    Write-Step ""
    Write-Step "network"
    Write-Info ("egress ip  : " + (Get-EgressIp $cfg.proxy))
    Write-Info ("ipMode     : " + $cfg.ipMode)
    Write-Info ("upstream   : " + $(if ($cfg.proxy) { $cfg.proxy } else { "none (manual)" }))
    if ($cfg.ipMode -eq "tor" -and $cfg.torExit) { Write-Info ("tor exit   : " + $cfg.torExit) }
    $bridgePid = Get-BridgePid
    if ($bridgePid -gt 0 -and (Get-Process -Id $bridgePid -ErrorAction SilentlyContinue)) {
        Write-Info ("bridge     : running (pid " + $bridgePid + ", port " + $cfg.bridgePort + ")")
    } else {
        Write-Info "bridge     : stopped"
    }
    $warp = Get-WarpCli
    Write-Info ("warp-cli   : " + $(if ($warp) { $warp } else { "not installed (optional)" }))
    Write-Step ""
    Write-Step "egress ledger"
    $helper = Join-Path $script:Root "lib\egress.js"
    if (Test-Path $helper) {
        $raw = Invoke-NodeHelper $helper @("show")
        $ledger = $null
        try { $ledger = $raw | ConvertFrom-Json } catch { $ledger = $null }
        if ($ledger) {
            Write-Info ("today       : " + $ledger.day + "   blocks seen " + $ledger.total + "   spent " + $ledger.spent)
            Write-Info "this ledger contains local observations only"
        } else {
            Write-Warn2 "ledger unreadable"
        }
    } else {
        Write-Warn2 "egress helper missing"
    }
    Write-Info "details     : opencode-unlimited audit"
    Show-FreeLimitReport (Get-FreeLimitReport)
}

function Cmd-On {
    Install-Plugin
    Set-PluginEnabled $true
    Write-Ok "identity plugin enabled"
}

function Cmd-Off {
    Set-PluginEnabled $false
    Write-Ok "identity plugin disabled"
}

function Show-ProxyPool($cfg) {
    $pool = @(Get-ProxyPool $cfg)
    if (-not $pool.Count) {
        Write-Info "pool: empty"
        Write-Info "opencode-unlimited proxy pool add socks5://host:port"
        return
    }
    $active = [int]$cfg.proxyIndex
    Write-Info ("pool: " + $pool.Count + " entries, active #" + ($active + 1))
    for ($i = 0; $i -lt $pool.Count; $i++) {
        $mark = if ($i -eq $active) { "->" } else { "  " }
        Write-Info ("  " + $mark + " " + ($i + 1) + ". " + $pool[$i])
    }
}

function Cmd-Proxy {
    $cfg = Get-Config
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    switch ($sub) {
        "off" {
            Stop-Bridge
            $cfg.proxy = ""
            $cfg.ipMode = "manual"
            Save-Config $cfg
            Apply-Proxy $cfg
            Restart-Service
            Write-Info "egress is direct again"
        }
        "next" {
            Invoke-EgressRotation $cfg ""
            Save-Config $cfg
        }
        "pool" {
            $action = if ($Rest.Count -ge 2) { $Rest[1] } else { "show" }
            switch ($action) {
                "add" {
                    $urls = @($Rest | Select-Object -Skip 2)
                    if (-not $urls.Count) { Write-Bad "expected one or more proxy urls"; return }
                    $pool = @(Get-ProxyPool $cfg)
                    $added = 0
                    foreach ($url in $urls) {
                        if ($url -notmatch "^(socks5h?|http|https)://") { Write-Bad ("skipped, not a proxy url: " + $url); continue }
                        if ($pool -contains $url) { Write-Info ("already in the pool: " + $url); continue }
                        $pool += $url
                        $added++
                    }
                    $cfg.proxyPool = $pool
                    Save-Config $cfg
                    Write-Ok ("pool size: " + $pool.Count + " (+" + $added + ")")
                    Show-ProxyPool $cfg
                }
                "set" {
                    $urls = @($Rest | Select-Object -Skip 2 | Where-Object { $_ -match "^(socks5h?|http|https)://" })
                    if (-not $urls.Count) { Write-Bad "expected one or more proxy urls"; return }
                    $cfg.proxyPool = $urls
                    $cfg.proxyIndex = 0
                    Save-Config $cfg
                    Write-Ok ("pool replaced, " + $urls.Count + " entries")
                    Show-ProxyPool $cfg
                }
                "clear" {
                    $cfg.proxyPool = @()
                    $cfg.proxyIndex = 0
                    Save-Config $cfg
                    Write-Ok "pool cleared, the current upstream was left alone"
                }
                default {
                    Show-ProxyPool $cfg
                }
            }
        }
        "status" {
            Write-Info ("upstream : " + $(if ($cfg.proxy) { $cfg.proxy } else { "none (manual)" }))
            Write-Info ("bridge   : 127.0.0.1:" + $cfg.bridgePort)
            Write-Info ("ip       : " + (Get-EgressIp $cfg.proxy))
            Show-ProxyPool $cfg
        }
        default {
            $url = if ($sub -eq "set" -and $Rest.Count -ge 2) { $Rest[1] } else { $Rest[0] }
            if ($url -notmatch "^(socks5h?|http|https)://") {
                Write-Bad "expected socks5://host:port or http://host:port"
                return
            }
            $cfg.proxy = $url
            $cfg.ipMode = "proxy"
            if (-not (Apply-Proxy $cfg)) {
                $cfg.proxy = ""
                $cfg.ipMode = "manual"
                Save-Config $cfg
                Write-Info "state left on manual, nothing was restarted"
                return
            }
            Save-Config $cfg
            Restart-Service
            Start-Sleep -Seconds 1
            Write-Info ("egress ip via proxy: " + (Get-EgressIp $cfg.proxy))
        }
    }
}

# ----------------- Tor mode -----------------

function Test-TcpPort([int]$Port, [int]$TimeoutMs = 600) {
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $async = $client.BeginConnect("127.0.0.1", $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs)) { $client.Close(); return $false }
        $ok = $client.Connected
        $client.Close()
        return $ok
    } catch { return $false }
}

function Get-FreeTcpPort {
    $listener = New-Object System.Net.Sockets.TcpListener((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, 0)))
    $listener.Start()
    $port = [int]$listener.LocalEndpoint.Port
    $listener.Stop()
    return $port
}

function Find-TorBinary {
    $candidates = @()
    if ($env:TOR_BIN) { $candidates += $env:TOR_BIN }
    if ($env:TOR_PATH) { $candidates += $env:TOR_PATH }
    $cmd = Get-Command tor.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }
    $cmd = Get-Command tor -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }
    $candidates += @(
        (Join-Path $env:LOCALAPPDATA "Tor\tor.exe"),
        (Join-Path $env:LOCALAPPDATA "Tor Browser\Browser\TorBrowser\Tor\tor.exe"),
        (Join-Path $env:ProgramFiles "Tor\tor.exe"),
        (Join-Path $env:ProgramFiles "Tor Browser\Browser\TorBrowser\Tor\tor.exe"),
        (Join-Path $script:UserHome "scoop\shims\tor.exe"),
        "C:\ProgramData\chocolatey\bin\tor.exe"
    )
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    return ""
}

function Get-TorState {
    $pidFile = Join-Path $script:ConfigDir "unlimited-tor.pid"
    $metaFile = Join-Path $script:ConfigDir "unlimited-tor.json"
    if (Test-Path $pidFile) {
        $raw = Read-TextFile $pidFile
        $torPid = 0
        if ($raw -and $raw.Trim() -match "^\d+$") { $torPid = [int]$raw.Trim() }
        if ($torPid -gt 0 -and (Get-Process -Id $torPid -ErrorAction SilentlyContinue) -and (Test-Path $metaFile)) {
            $meta = Get-Json $metaFile
            if ($meta -and $meta.socksPort -and (Test-TcpPort ([int]$meta.socksPort) 600)) {
                return @{ running = $true; mode = "managed"; pid = $torPid; host = "127.0.0.1"; socksPort = [int]$meta.socksPort; controlPort = [int]$meta.controlPort; cookieFile = (Join-Path $script:ConfigDir "tor-data\control_auth_cookie") }
            }
        }
    }
    if (Test-TcpPort 9050 600) {
        return @{ running = $true; mode = "system"; pid = 0; host = "127.0.0.1"; socksPort = 9050; controlPort = $(if (Test-TcpPort 9051 300) { 9051 } else { 0 }); cookieFile = "" }
    }
    if (Test-TcpPort 9150 600) {
        return @{ running = $true; mode = "browser"; pid = 0; host = "127.0.0.1"; socksPort = 9150; controlPort = $(if (Test-TcpPort 9151 300) { 9151 } else { 0 }); cookieFile = "" }
    }
    return @{ running = $false; mode = "stopped"; pid = 0; host = "127.0.0.1"; socksPort = 0; controlPort = 0; cookieFile = "" }
}

function Invoke-TorControl([int]$Port, [string[]]$Commands, [string]$CookieFile = "") {
    if ($Port -le 0) { return @{ ok = $false; Lines = @() } }
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $async = $client.BeginConnect("127.0.0.1", $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne(3000)) { $client.Close(); return @{ ok = $false; Lines = @() } }
        $client.EndConnect($async)
        $stream = $client.GetStream()
        $stream.ReadTimeout = 3000
        $stream.WriteTimeout = 3000
        $auth = 'AUTHENTICATE ""'
        if ($CookieFile -and (Test-Path $CookieFile)) {
            try {
                $hex = [BitConverter]::ToString([System.IO.File]::ReadAllBytes($CookieFile)).Replace("-", "")
                $auth = "AUTHENTICATE " + $hex
            } catch {}
        }
        $writer = New-Object System.IO.StreamWriter($stream)
        $writer.NewLine = "`r`n"
        foreach ($line in @($auth) + $Commands + @("QUIT")) { $writer.WriteLine($line) }
        $writer.Flush()
        $reader = New-Object System.IO.StreamReader($stream)
        $raw = ""
        $deadline = (Get-Date).AddSeconds(3)
        while ((Get-Date) -lt $deadline) {
            if ($stream.DataAvailable) {
                $ch = $reader.Read()
                if ($ch -lt 0) { break }
                $raw += [char]$ch
            } else {
                Start-Sleep -Milliseconds 50
            }
        }
        $client.Close()
        $ok = $raw.Contains("250 OK") -or $raw.Contains("250-")
        return @{ ok = $ok; Lines = @($raw -split "`r?`n" | Where-Object { $_ -ne "" }) }
    } catch {
        return @{ ok = $false; Lines = @() }
    }
}

function Invoke-TorNewnym($state) {
    if (-not $state.controlPort -or $state.controlPort -le 0) { return $false }
    $res = Invoke-TorControl $state.controlPort @("SIGNAL NEWNYM") $state.cookieFile
    if (-not $res.ok) { return $false }
    $authOk = @($res.Lines | Where-Object { $_ -like "250 *" }).Count -gt 0
    $refused = @($res.Lines | Where-Object { $_ -like "515 *" -or $_ -like "514 *" }).Count -gt 0
    return ($authOk -and -not $refused)
}

function Invoke-TorBootstrapProgress($state) {
    $res = Invoke-TorControl $state.controlPort @("GETINFO status/bootstrap-phase") $state.cookieFile
    foreach ($line in $res.Lines) {
        if ($line -match "PROGRESS=(\d+)") {
            $summary = ""
            if ($line -match 'SUMMARY="([^"]*)"') { $summary = $Matches[1] }
            return @{ progress = [int]$Matches[1]; summary = $summary }
        }
    }
    return $null
}

function Wait-TorBootstrapped($state, [int]$TimeoutMs) {
    if (-not $state.running) { return $null }
    if (-not $state.controlPort -or $state.controlPort -le 0) { return @{ progress = 100; summary = "no control port, assumed ready" } }
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ((Get-Date) -lt $deadline) {
        $boot = Invoke-TorBootstrapProgress $state
        if ($boot -and $boot.progress -ge 100) { return $boot }
        Start-Sleep -Seconds 1
    }
    return $null
}

function Start-TorManaged {
    $bin = Find-TorBinary
    if (-not $bin) { Write-Bad ("tor binary not found (scoop install tor)"); return $null }
    $dataDir = Join-Path $script:ConfigDir "tor-data"
    if (-not (Test-Path $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }
    $socksPort = 19050
    if (Test-TcpPort 19050 250) { $socksPort = Get-FreeTcpPort }
    $controlPort = 19051
    if (Test-TcpPort 19051 250) { $controlPort = Get-FreeTcpPort }
    $rc = Join-Path $script:ConfigDir "unlimited-torrc"
    $defaults = Join-Path $script:ConfigDir "unlimited-torrc.defaults"
    $log = Join-Path $script:ConfigDir "unlimited-tor.log"
    $pidFile = Join-Path $script:ConfigDir "unlimited-tor.pid"
    $metaFile = Join-Path $script:ConfigDir "unlimited-tor.json"
    Write-TextFile $defaults ""
    Write-TextFile $rc (@(
        "SocksPort 127.0.0.1:$socksPort IsolateSOCKSAuth",
        "ControlPort 127.0.0.1:$controlPort",
        "CookieAuthentication 1",
        "DataDirectory $dataDir",
        "Log notice file $log"
    ) -join "`r`n")
    $proc = Start-Process -FilePath $bin -ArgumentList @("-f", $rc, "--defaults-torrc", $defaults) -WindowStyle Hidden -PassThru
    Write-TextFile $pidFile ([string]$proc.Id)
    Write-TextFile $metaFile (@{ socksPort = $socksPort; controlPort = $controlPort; startedAt = (Get-Date).ToUniversalTime().ToString("o") } | ConvertTo-Json)
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        if ($proc.HasExited) {
            Write-Bad ("tor exited during startup, see " + $log)
            Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
            return $null
        }
        if (Test-Path $log) {
            $tail = Get-Content $log -Tail 5 -ErrorAction SilentlyContinue
            if ($tail -match "Bootstrapped 100%") {
                return @{ running = $true; mode = "managed"; pid = $proc.Id; host = "127.0.0.1"; socksPort = $socksPort; controlPort = $controlPort; cookieFile = (Join-Path $dataDir "control_auth_cookie") }
            }
        }
        Start-Sleep -Milliseconds 500
    }
    Write-Bad ("tor bootstrap timed out after 60s, see " + $log)
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
    return $null
}

function Stop-TorManaged {
    $pidFile = Join-Path $script:ConfigDir "unlimited-tor.pid"
    if (Test-Path $pidFile) {
        $raw = Read-TextFile $pidFile
        $torPid = 0
        if ($raw -and $raw.Trim() -match "^\d+$") { $torPid = [int]$raw.Trim() }
        if ($torPid -gt 0) { Stop-Process -Id $torPid -Force -ErrorAction SilentlyContinue }
        Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
    }
}

function Add-EgressRecordIp([string]$Ip, [int]$Status, [int]$RetryAfter) {
    if (-not $Ip -or $Ip -eq "unavailable") { return }
    $helper = Join-Path $script:Root "lib\egress.js"
    if (-not (Test-Path $helper)) { return }
    $env:UNLIMITED_EGRESS_IP = $Ip
    Invoke-NodeHelper $helper @("record", [string]$Status, [string]$RetryAfter) | Out-Null
    Remove-Item Env:\UNLIMITED_EGRESS_IP -ErrorAction SilentlyContinue
}

function Invoke-TorProbe([string]$SocksHost, [int]$SocksPort, [string]$Model) {
    $curl = Get-Curl
    if (-not $curl) { Write-Bad "curl not found, tor probing requires curl"; return -1 }
    $body = '{"model":"' + $Model + '","messages":[{"role":"user","content":"ping"}],"max_tokens":1}'
    $out = Invoke-Curl @("-s", "-o", "NUL", "-w", "%{http_code}", "--max-time", "60", "--socks5-hostname", ($SocksHost + ":" + $SocksPort), $script:Gateway, "-H", "Content-Type: application/json", "-d", $body)
    if ($out -and $out.Trim() -match "^\d{3}$") { return [int]$out.Trim() }
    return 0
}

function Wait-TorExitChange([string]$SocksHost, [int]$SocksPort, [string]$OldIp, [int]$TimeoutMs) {
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $ip = Get-EgressIp ("socks5h://" + $SocksHost + ":" + $SocksPort) -Force
        if ($ip -and $ip -ne "unavailable" -and $ip -ne $OldIp) { return $ip }
    }
    return ""
}

function Cmd-TorOff {
    $cfg = Get-Config
    $state = Get-TorState
    Stop-Bridge
    if ($state.running -and $state.mode -eq "managed") {
        Stop-TorManaged
        Write-Ok "managed tor stopped"
    } elseif ($state.running) {
        Write-Info ("leaving " + $state.mode + " tor running (not started by this tool)")
    }
    $cfg.proxy = ""
    $cfg.ipMode = "manual"
    $cfg.torExit = ""
    $cfg.torExitAt = ""
    Save-Config $cfg
    Apply-Proxy $cfg | Out-Null
    Restart-Service
    $ip = Get-EgressIp "" -Force
    Write-Ok ("tor off, direct egress" + $(if ($ip -and $ip -ne "unavailable") { " (" + $ip + ")" } else { "" }))
}

function Cmd-Tor {
    $cfg = Get-Config
    $sub = if ($Rest.Count -ge 1) { $Rest[0].ToLower() } else { "status" }
    $tries = 10
    $probeModel = ""
    $i = 1
    while ($i -lt $Rest.Count) {
        if ($Rest[$i] -eq "--tries" -or $Rest[$i] -eq "-t") {
            $n = 0
            if ($i + 1 -lt $Rest.Count -and [int]::TryParse($Rest[$i + 1], [ref]$n)) { $tries = $n }
            $i += 2
        } elseif ($Rest[$i] -eq "--model" -or $Rest[$i] -eq "-m") {
            if ($i + 1 -lt $Rest.Count) { $probeModel = $Rest[$i + 1] }
            $i += 2
        } else {
            $i += 1
        }
    }
    if ($tries -lt 1) { $tries = 10 }
    if (-not $probeModel) {
        $m = ([string]$cfg.model -split "/")[-1]
        if ($m -like "*-free") { $probeModel = $m } else { $probeModel = $script:DefaultModel }
    }
    switch ($sub) {
        "off" {
            Cmd-TorOff
        }
        "status" {
            $state = Get-TorState
            $bootstrap = $null
            if ($state.running -and $state.controlPort -gt 0) { $bootstrap = Invoke-TorBootstrapProgress $state }
            $bridgeUp = $false
            $bp = Get-BridgePid
            if ($bp -gt 0 -and (Get-Process -Id $bp -ErrorAction SilentlyContinue)) { $bridgeUp = $true }
            $exitIp = ""
            if ($state.running -and $state.socksPort -gt 0) { $exitIp = Get-EgressIp ("socks5h://127.0.0.1:" + $state.socksPort) -Force }
            $directIp = Get-EgressIp "" -Force
            Write-Info ("ipMode    : " + $cfg.ipMode)
            Write-Info ("tor       : " + $(if ($state.running) { $state.mode + $(if ($state.pid -gt 0) { " (pid " + $state.pid + ")" } else { "" }) + " (socks 127.0.0.1:" + $state.socksPort + ")" } else { "stopped" }))
            if ($bootstrap) { Write-Info ("bootstrap : " + $bootstrap.progress + "% " + $bootstrap.summary) }
            $hosts = if ($cfg.torHosts -and @($cfg.torHosts).Count -gt 0) { @($cfg.torHosts) -join "," } else { "opencode.ai" }
            Write-Info ("bridge    : " + $(if ($bridgeUp) { "up (split: " + $hosts + ")" } else { "down" }))
            Write-Info ("tor exit  : " + $(if ($exitIp -and $exitIp -ne "unavailable") { $exitIp } elseif ($cfg.torExit) { $cfg.torExit } else { "unknown" }))
            Write-Info ("direct ip : " + $(if ($directIp -and $directIp -ne "unavailable") { $directIp } else { "unknown" }))
        }
        "on" {
            $bp = Get-BridgePid
            if ($cfg.ipMode -eq "tor" -and $bp -gt 0 -and (Get-Process -Id $bp -ErrorAction SilentlyContinue)) {
                Write-Info ("tor already on, exit " + $(if ($cfg.torExit) { $cfg.torExit } else { "unknown" }))
                Write-Info "if free models refuse, run: opencode-unlimited tor rotate"
                return
            }
            if ($cfg.ipMode -eq "proxy" -or $cfg.ipMode -eq "warp") {
                Write-Bad ("another route is active (" + $cfg.ipMode + "), run 'proxy off' or 'warp off' first")
                return
            }
            $state = Get-TorState
            if (-not $state.running) {
                Write-Step "starting managed tor"
                $state = Start-TorManaged
                if (-not $state) { return }
                $cfg.torMode = "managed"
            } else {
                $cfg.torMode = $state.mode
                Write-Info ("using " + $state.mode + " tor (socks 127.0.0.1:" + $state.socksPort + ")")
                if ($state.mode -ne "managed") {
                    $boot = Wait-TorBootstrapped $state 60000
                    if (-not $boot) { Write-Bad "tor bootstrap did not complete, aborting"; return }
                }
            }
            $socksHost = [string]$state.host
            $socksPort = [int]$state.socksPort
            Write-Step ("hunting for an open free-model exit (max " + $tries + ")")
            $directBefore = Get-EgressIp "" -Force
            $found = $false
            $foundIp = ""
            $foundAttempt = 0
            for ($attempt = 1; $attempt -le $tries -and -not $found; $attempt++) {
                $exitIp = Get-EgressIp ("socks5h://" + $socksHost + ":" + $socksPort) -Force
                $status = Invoke-TorProbe $socksHost $socksPort $probeModel
                Write-Info ("attempt " + $attempt + "/" + $tries + ": exit " + $(if ($exitIp -and $exitIp -ne "unavailable") { $exitIp } else { "unknown" }) + " -> " + $status)
                if ($status -eq 200) {
                    $found = $true
                    $foundIp = $(if ($exitIp -and $exitIp -ne "unavailable") { $exitIp } else { "" })
                    $foundAttempt = $attempt
                    break
                }
                if ($attempt -ge $tries) { break }
                if ($exitIp -and $exitIp -ne "unavailable") { Add-EgressRecordIp $exitIp 429 0 }
                $signaled = Invoke-TorNewnym $state
                Write-Info $(if ($signaled) { "NEWNYM sent, waiting for a new exit" } else { "NEWNYM unavailable (no control port), waiting for a new exit" })
                $null = Wait-TorExitChange $socksHost $socksPort $(if ($exitIp -and $exitIp -ne "unavailable") { $exitIp } else { "" }) 30000
            }
            if (-not $found) {
                if ($cfg.torMode -eq "managed") { Stop-TorManaged }
                Write-Bad ("no open tor exit after " + $tries + " attempts (shared exits' free pools are spent)")
                Write-Info "options: wait for pools to reset, restart your router (opencode-unlimited unblock), or add your own proxy (opencode-unlimited proxy pool add socks5://...)"
                return
            }
            if ($foundIp) { Add-EgressRecordIp $foundIp 200 0 }
            $cfg.proxy = "socks5h://" + $socksHost + ":" + $socksPort
            $cfg.ipMode = "tor"
            $cfg.torSocksPort = $socksPort
            $cfg.torControlPort = [int]$state.controlPort
            if (-not $cfg.torHosts -or @($cfg.torHosts).Count -eq 0) { $cfg.torHosts = @("opencode.ai") }
            $cfg.torExit = $foundIp
            $cfg.torExitAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            $cfg.lastIp = $foundIp
            Save-Config $cfg
            if (-not (Apply-Proxy $cfg)) {
                Stop-Bridge
                if ($cfg.torMode -eq "managed") { Stop-TorManaged }
                $cfg.proxy = ""
                $cfg.ipMode = "manual"
                $cfg.torExit = ""
                Save-Config $cfg
                Write-Bad "bridge upstream not answering after switch, rolled back to direct egress"
                return
            }
            Restart-Service
            $directAfter = Get-EgressIp "" -Force
            if ($directBefore -and $directAfter -and $directBefore -ne "unavailable" -and $directAfter -ne "unavailable" -and $directBefore -ne $directAfter) {
                Write-Warn2 ("direct egress changed unexpectedly: " + $directBefore + " -> " + $directAfter)
            }
            Write-Ok ("tor exit open: " + $foundIp + " (attempt " + $foundAttempt + "/" + $tries + ")")
            Write-Ok "opencode.ai routed through tor, everything else direct"
            Write-Info "new exit without router restart: opencode-unlimited tor rotate"
        }
        "rotate" {
            if ($cfg.ipMode -ne "tor") { Write-Bad "tor is not on, run: opencode-unlimited tor on"; return }
            $state = Get-TorState
            if (-not $state.running) { Write-Bad "tor not running, run 'tor on' to recover"; return }
            $socksHost = [string]$state.host
            $socksPort = [int]$state.socksPort
            $current = [string]$cfg.torExit
            $rotated = $false
            for ($attempt = 1; $attempt -le $tries -and -not $rotated; $attempt++) {
                if (-not (Invoke-TorNewnym $state)) { Write-Bad "NEWNYM unavailable (no control port on this tor), cannot rotate"; return }
                $exitIp = Wait-TorExitChange $socksHost $socksPort $current 30000
                if (-not $exitIp) { $exitIp = Get-EgressIp ("socks5h://" + $socksHost + ":" + $socksPort) -Force }
                $status = 0
                if ($exitIp -and $exitIp -ne "unavailable") { $status = Invoke-TorProbe $socksHost $socksPort $probeModel }
                Write-Info ("rotate " + $attempt + "/" + $tries + ": exit " + $(if ($exitIp -and $exitIp -ne "unavailable") { $exitIp } else { "unknown" }) + " -> " + $status)
                if ($status -eq 200 -and $exitIp -and $exitIp -ne "unavailable") {
                    Add-EgressRecordIp $exitIp 200 0
                    $cfg.torExit = $exitIp
                    $cfg.torExitAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                    Save-Config $cfg
                    Write-Ok ("new tor exit: " + $exitIp)
                    $rotated = $true
                    break
                }
                if ($exitIp -and $exitIp -ne "unavailable") {
                    Add-EgressRecordIp $exitIp 429 0
                    $current = $exitIp
                }
            }
            if (-not $rotated) {
                Write-Bad "all new exits spent, rolling back to direct egress"
                Cmd-TorOff
            }
        }
        default {
            Write-Bad ("unknown tor subcommand: " + $sub + " (use on|off|rotate|status)")
        }
    }
}

function Cmd-Warp {
    $warp = Get-WarpCli
    if (-not $warp) {
        Write-Bad "warp-cli not found, install Cloudflare WARP or use: proxy set socks5://host:port"
        return
    }
    $cfg = Get-Config
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    switch ($sub) {
        "on" {
            & $warp mode proxy 2>$null | Out-Null
            & $warp proxy port 40000 2>$null | Out-Null
            & $warp connect 2>$null | Out-Null
            $cfg.proxy = "socks5://127.0.0.1:40000"
            $cfg.ipMode = "warp"
            Save-Config $cfg
            Apply-Proxy $cfg
            Restart-Service
            Write-Ok "warp proxy mode on, opencode routed through the bridge"
        }
        "off" {
            & $warp disconnect 2>$null | Out-Null
            Stop-Bridge
            $cfg.proxy = ""
            $cfg.ipMode = "manual"
            Save-Config $cfg
            Apply-Proxy $cfg
            Restart-Service
            Write-Ok "warp off, direct egress"
        }
        "rotate" {
            Write-Info "reconnecting warp, this can change the egress ip"
            $before = Get-EgressIp $cfg.proxy
            & $warp disconnect 2>$null | Out-Null
            Start-Sleep -Seconds 2
            & $warp connect 2>$null | Out-Null
            Start-Sleep -Seconds 4
            $after = Get-EgressIp $cfg.proxy
            if ($after -eq $before) {
                Write-Warn2 ("ip unchanged: " + $after)
                Write-Info "warp does not guarantee a new ip, reconnect again or use a proxy"
            } else {
                Write-Ok ("new egress ip: " + $before + " -> " + $after)
            }
        }
        default {
            & $warp status 2>&1 | ForEach-Object { Write-Info $_ }
        }
    }
}

function Cmd-Run {
    if ($Rest.Count -eq 0) { Write-Bad "usage: opencode-unlimited run <opencode args>"; return }
    Get-Config | Out-Null
    $oc = Resolve-OpenCode
    $attempt = 1
    while ($attempt -le 3) {
        $out = & $oc @Rest 2>&1 | Out-String
        $code = $LASTEXITCODE
        if (Test-LimitOutput $out) {
            Write-Warn2 ("free limit hit (attempt " + $attempt + "/3)")
            $hitIp = Add-EgressRecord 429 0
            $idHelper = Join-Path $script:Root "lib\identity.js"
            if (Test-Path $idHelper) { Invoke-NodeHelper $idHelper @("rotate") | Out-Null }
            $cfg = Get-Config
            $pool = @(Get-ProxyPool $cfg)
            if ($pool.Count -gt 0) {
                Invoke-EgressRotation $cfg $hitIp
            } elseif ($cfg.proxy) {
                Apply-Proxy $cfg
                Restart-Service
            }
            Start-Sleep -Seconds 2
            $attempt++
            continue
        }
        Write-Host $out
        return $code
    }
    Write-Bad "still limited after 3 attempts"
    Write-Info "the provider refused the requests; run: opencode-unlimited audit"
    return 1
}

function Cmd-Doctor {
    Write-Step "==> opencode-unlimited doctor"
    Write-Step ""
    $os = [System.Environment]::OSVersion.Version
    Write-Info ("windows    : " + $os.Major + "." + $os.Minor + " build " + $os.Build)
    Write-Info ("powershell : " + $PSVersionTable.PSVersion.ToString())
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($node) {
        $nv = (& $node.Source --version 2>$null)
        Write-Ok ("node       : " + $nv)
        if (Test-NodeSqlite) { Write-Ok "sqlite     : node:sqlite available" } else { Write-Warn2 "sqlite     : needs node 22.5+ for -Db features" }
    } else {
        Write-Warn2 "node       : not found (proxy bridge and -Db need it)"
    }
    if (Get-Curl) { Write-Ok "curl       : found" } else { Write-Warn2 "curl       : missing, using .NET fallback" }
    Write-Info ("tool       : " + $PSCommandPath)
    $stale = Get-StaleInstalls
    if ($stale) {
        Write-Warn2 ("stale copy : " + ($stale -join ", "))
        Write-Info "this is why an old version can answer instead of this one"
        Write-Info "fix: opencode-unlimited install"
    } else {
        Write-Ok "stale copy : none"
    }
    $ocInfo = Get-OpenCodeInfo
    Write-Info ("opencode   : " + $ocInfo.exe)
    if ($ocInfo.version) {
        Write-Ok ("version    : v" + $ocInfo.version + $(if ($ocInfo.api) { " (api v" + $ocInfo.api + ")" } else { "" }))
    } else {
        Write-Warn2 "version    : not detected, is opencode on PATH?"
    }
    if ($ocInfo.running) {
        Write-Ok "service    : running"
    } else {
        Write-Warn2 "service    : not reachable, start opencode once"
    }
    Write-Info ("gateway    : " + $ocInfo.gateway)
    Write-Info ("database   : " + $(if ($ocInfo.dbPath) { $ocInfo.dbPath } else { "not found" }))
    Write-Info ("session t. : " + $(if ($ocInfo.sessionTable) { $ocInfo.sessionTable } else { "unknown" }))
    $pluginApi = & $ocInfo.exe api get /api/plugin 2>$null | Out-String
    if ($pluginApi -match '"id":"unlimited-shield"') {
        if ($pluginApi -match '"id":"unlimited-shield".{0,200}?"status":"active"') { Write-Ok "plugin     : loaded and active" } else { Write-Warn2 "plugin     : loaded but not active" }
    } else {
        Write-Warn2 "plugin     : not loaded (optional, it does not change the quota)"
    }
    $vid = Get-VirtualIdentity
    if ($vid -and $vid.exists) { Write-Ok ("identity   : " + $vid.deviceId) } else { Write-Warn2 "identity   : missing, run: opencode-unlimited identity rotate" }
    $cfg = Get-Config
    Write-Info ("upstream   : " + $(if ($cfg.proxy) { $cfg.proxy } else { "none (manual)" }))
    Write-Info ("egress ip  : " + (Get-EgressIp $cfg.proxy))
}

function Cmd-Uninstall {
    Write-Step "==> uninstalling opencode-unlimited"
    Stop-Bridge
    Set-PluginEnabled $false
    Remove-Item $script:PluginFile -Force -ErrorAction SilentlyContinue
    Remove-Item ($script:PluginFile + ".disabled") -Force -ErrorAction SilentlyContinue
    Write-Ok "plugin removed"

    $cfgPath = Join-Path $script:ConfigDir "opencode.jsonc"
    if (-not (Test-Path $cfgPath)) { $cfgPath = Join-Path $script:ConfigDir "opencode.json" }
    if (Test-Path $cfgPath) {
        try {
            $raw = [System.IO.File]::ReadAllText($cfgPath) -replace "^\uFEFF", ""
            $cfg = $raw | ConvertFrom-Json
            $prop = $cfg.PSObject.Properties["commands"]
            if ($prop -and $prop.Value) {
                foreach ($name in @($prop.Value.PSObject.Properties.Name)) {
                    if ($name -like "opencode-unlimited*") { $prop.Value.PSObject.Properties.Remove($name) }
                }
                [System.IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
                Write-Ok "slash commands removed"
            }
        } catch {
            Write-Warn2 "config not touched, edit it by hand: $cfgPath"
        }
    }

    Set-ServiceEnv "HTTPS_PROXY" ""
    Set-ServiceEnv "HTTP_PROXY" ""
    Set-ServiceEnv "ALL_PROXY" ""
    Write-Ok "service proxy cleared"
    Remove-Item $script:StateFile -Force -ErrorAction SilentlyContinue
    Remove-Item $script:InfoFile -Force -ErrorAction SilentlyContinue
    Remove-Item $script:PidFile -Force -ErrorAction SilentlyContinue
    Remove-Item $script:BridgeUpstreamFile -Force -ErrorAction SilentlyContinue
    Remove-Item $script:LogFile -Force -ErrorAction SilentlyContinue
    Remove-Item $script:IpCacheFile -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $script:ConfigDir "unlimited-identity.json") -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $script:ConfigDir "unlimited-egress.json") -Force -ErrorAction SilentlyContinue
    Write-Ok "state files removed"
    Write-Info ("repo and PATH entry kept, delete manually if you want: " + $script:Root)
}

function Cmd-Version {
    $info = Get-OpenCodeInfo
    Write-Step ("opencode-unlimited " + $script:ToolVersion)
    Write-Info ("opencode   : " + $(if ($info.version) { "v" + $info.version } else { "not detected" }))
    Write-Info ("api        : " + $(if ($info.api) { "v" + $info.api } else { "unknown" }))
    Write-Info ("session t. : " + $(if ($info.sessionTable) { $info.sessionTable } else { "unknown" }))
    Write-Info ("gateway    : " + $info.gateway)
}

function Cmd-Help {
    Write-Step "opencode-unlimited <command>"
    Write-Step ""
    Write-Info "reset [path]         new device id, new session ids, clear errors and today's egress ledger"
    Write-Info "reset [path] -Dry    show what the session re-id would touch"
    Write-Info "unblock              recovery: new router address + reset + live probe"
    Write-Info "identity [rotate]    show or rotate the virtual device identity"
    Write-Info "identity restore     drop the virtual identity, registry never touched"
    Write-Info "block                egress blocks seen today, and which are spent"
    Write-Info "block check          show current address and stored refusals"
    Write-Info "usage                read the network and stored server responses"
    Write-Info "audit                diagnose IP and stored server refusals"
    Write-Info "sessions [path]      list sessions and their ids for a folder"
    Write-Info "model                list providers and free models you can switch to"
    Write-Info "model <spec>         switch this folder to provider/model[#variant]"
    Write-Info "model <path> <spec>  switch a session id or a whole folder"
    Write-Info "reid <id|path>       mint fresh session ids, keep every message"
    Write-Info "clear [path]         strip stored free-limit errors"
    Write-Info "verify [-fix]        session integrity check; -fix heals stale message seq counters"
    Write-Info "seq-sync             heal stale message seq counters; idempotent, safe while running"
    Write-Info ""
    Write-Info "install              register PATH, install the slash command"
    Write-Info "status               runtime, identity, network, bucket"
    Write-Info "doctor               check node, service, schema, identity"
    Write-Info "version              tool version plus the detected opencode version"
    Write-Info "on | off             enable or disable the identity plugin"
    Write-Info "proxy set <url>      route opencode through socks5:// or http://"
    Write-Info "proxy off            drop the upstream, direct egress"
    Write-Info "proxy status         show the current upstream and the pool"
    Write-Info "proxy pool add <url> queue proxies for reset to cycle through"
    Write-Info "proxy pool clear     empty the pool, upstream left as is"
    Write-Info "proxy next           jump to the next pooled proxy now"
    Write-Info "warp on|off|rotate   Cloudflare WARP path (optional)"
    Write-Info "tor on|off|rotate|status  opencode.ai free models via tor (hunt for an open exit)"
    Write-Info "run <args...>        run opencode, rotate on free-limit"
    Write-Info "uninstall            remove plugin, slash commands, state"
}

switch ($Command.ToLowerInvariant()) {
    "install" { Cmd-Install }
    "reset" { Cmd-Reset }
    "unblock" { Cmd-Unblock }
    "seq-sync" { Cmd-SeqSync }
    "clear" { Cmd-Clear }
    "verify" { Cmd-Verify }
    "identity" { Cmd-Identity }
    "block" { Cmd-Block }
    "usage" { Cmd-Usage }
    "audit" { Cmd-Usage -Audit }
    "status" { Cmd-Status }
    "sessions" { Cmd-Sessions }
    "model" { Cmd-Model }
    "reid" { Cmd-Reid }
    "version" { Cmd-Version }
    "-v" { Cmd-Version }
    "--version" { Cmd-Version }
    "on" { Cmd-On }
    "off" { Cmd-Off }
    "proxy" { Cmd-Proxy }
    "warp" { Cmd-Warp }
    "tor" { Cmd-Tor }
    "run" { Cmd-Run }
    "doctor" { Cmd-Doctor }
    "uninstall" { Cmd-Uninstall }
    default { Cmd-Help }
}

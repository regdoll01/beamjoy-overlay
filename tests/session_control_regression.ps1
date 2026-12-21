$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression.FileSystem

$repoRoot = Split-Path -Parent $PSScriptRoot
$sessionScript = Join-Path $repoRoot 'scripts/Session-Control.ps1'
$pwsh = Join-Path $PSHOME 'pwsh.exe'
if (-not (Test-Path -LiteralPath $pwsh -PathType Leaf)) {
    $pwsh = (Get-Command pwsh -ErrorAction Stop).Source
}

$testRoot = Join-Path $env:TEMP ('BeamJoy-Session-Control-Test-' + [guid]::NewGuid().ToString('N'))
$serverRoot = Join-Path $testRoot 'fixture-server'
$manifestPath = Join-Path $testRoot 'BeamJoy-Overlay.manifest.json'
$beamNgLogPath = Join-Path $testRoot 'beamng.log'
$isolatedScriptDir = Join-Path $testRoot 'isolated-repo/scripts'
$isolatedSessionScript = Join-Path $isolatedScriptDir 'Session-Control.ps1'

$overlayHex = 'a1b2c3d4e5f6' + ('0' * 52)
$overlayPrefix = $overlayHex.Substring(0, 12)
$altOverlayHex = 'f6e5d4c3b2a1' + ('9' * 52)
$altOverlayPrefix = $altOverlayHex.Substring(0, 12)
$clientBuild = '2793'
$serverBuild = '2511'

function Assert-True([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

function Write-Utf8NoBomLf([string] $Path, [string] $Content) {
    $parent = Split-Path -Parent $Path
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    $lf = $Content -replace "`r`n", "`n"
    [IO.File]::WriteAllText($Path, $lf, [Text.UTF8Encoding]::new($false))
}

function Get-FileSha256([string] $Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function New-InstalledFixture([string] $TargetServerRoot, [string] $TargetManifestPath, [string] $MarkerHex = $overlayHex, [string] $MarkerSuffix = "`n", [switch] $UppercaseMarker) {
    if (Test-Path -LiteralPath $TargetServerRoot) {
        Remove-Item -LiteralPath $TargetServerRoot -Recurse -Force
    }
    $clientDir = Join-Path $TargetServerRoot 'Resources/Client'
    $serverDir = Join-Path $TargetServerRoot 'Resources/Server/BeamJoyServer'
    $hooksDir = Join-Path $TargetServerRoot 'Resources/Server/BeamJoyServerHooks'
    [IO.Directory]::CreateDirectory($clientDir) | Out-Null
    [IO.Directory]::CreateDirectory($serverDir) | Out-Null
    [IO.Directory]::CreateDirectory($hooksDir) | Out-Null

    $markerText = if ($UppercaseMarker) { $MarkerHex.ToUpperInvariant() } else { $MarkerHex }
    $markerBytes = [Text.Encoding]::ASCII.GetBytes($markerText + $MarkerSuffix)

    $clientZipPath = Join-Path $clientDir 'BJ.zip'
    $zip = [IO.Compression.ZipFile]::Open($clientZipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($item in @(
            @{ name = 'lua/ge/extensions/beamjoy/buildversion'; bytes = [Text.Encoding]::ASCII.GetBytes("$clientBuild`n") },
            @{ name = 'lua/ge/extensions/beamjoy/overlaybuild'; bytes = $markerBytes },
            @{ name = 'lua/ge/extensions/beamjoy/main.lua'; bytes = [Text.Encoding]::UTF8.GetBytes("-- main fixture`n") }
        )) {
            $entry = $zip.CreateEntry($item.name)
            $stream = $entry.Open()
            try { $stream.Write($item.bytes, 0, $item.bytes.Length) }
            finally { $stream.Dispose() }
        }
    } finally {
        $zip.Dispose()
    }

    Write-Utf8NoBomLf (Join-Path $serverDir 'buildversion') "$serverBuild`n"
    [IO.File]::WriteAllBytes((Join-Path $serverDir 'overlaybuild'), $markerBytes)
    Write-Utf8NoBomLf (Join-Path $serverDir 'BeamJoyServer.lua') "-- server entry`n"
    Write-Utf8NoBomLf (Join-Path $hooksDir 'BeamJoyServerHooks.lua') "-- hooks entry`n"

    $packageFiles = [ordered]@{
        'Client/BJ.zip'                                      = Get-FileSha256 $clientZipPath
        'Server/BeamJoyServer/BeamJoyServer.lua'             = Get-FileSha256 (Join-Path $serverDir 'BeamJoyServer.lua')
        'Server/BeamJoyServer/buildversion'                  = Get-FileSha256 (Join-Path $serverDir 'buildversion')
        'Server/BeamJoyServer/overlaybuild'                  = Get-FileSha256 (Join-Path $serverDir 'overlaybuild')
        'Server/BeamJoyServerHooks/BeamJoyServerHooks.lua'   = Get-FileSha256 (Join-Path $hooksDir 'BeamJoyServerHooks.lua')
    }

    $manifest = [ordered]@{
        schema_version         = 1
        artifact               = 'BeamJoy-Overlay.zip'
        package_sha256         = ('1' * 64)
        compatibility_status   = 'confirmed'
        upstream               = @{
            repository     = 'foodcache3/BeamJoy-Revived'
            commit         = ('a' * 40)
            archive_sha256 = ('c' * 64)
        }
        overlay_commit         = ('b' * 64)
        overlay_tree           = ('c' * 64)
        overlay_content_sha256 = $MarkerHex
        buildversions          = @{
            client = $clientBuild
            server = $serverBuild
        }
        package_files          = $packageFiles
    }
    Write-Utf8NoBomLf $TargetManifestPath ($manifest | ConvertTo-Json -Depth 10)
}

function Invoke-SessionScript([string] $ScriptFile, [string[]] $Arguments) {
    $output = & $pwsh -NoProfile -File $ScriptFile @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    $global:LASTEXITCODE = 0
    $text = ($output | Out-String).Trim()
    $parsed = $null
    if ($Arguments -contains '-Json' -and -not [string]::IsNullOrWhiteSpace($text)) {
        $parsed = $text | ConvertFrom-Json
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = $text
        Json     = $parsed
    }
}

function Start-MockBeamMcpServer {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port

    $state = [hashtable]::Synchronized(@{
        running            = $true
        launcherConnected  = $true
        isMPSession        = $true
        overlayBuild       = $overlayHex
        version            = '3.0.0'
        build              = [int]$clientBuild
        worldReady         = $true
        clientReady        = $true
        userPath           = $null
        omitUserPath       = $false
        omitOverlayBuild   = $false
        cefAvailable       = $true
        consoleLogText     = ''
        requests           = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
        protocolViolations = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    })

    $ps = [PowerShell]::Create()
    $ps.AddScript({
        param($Listener, $State)

        function Send-HttpResponse([System.Net.Sockets.NetworkStream] $Stream, [int] $Code, [string] $Reason, [string] $Body, [bool] $CloseConnection) {
            $bodyBytes = [Text.Encoding]::UTF8.GetBytes($Body)
            $connHeader = if ($CloseConnection) { 'close' } else { 'keep-alive' }
            $header = "HTTP/1.1 $Code $Reason`r`nContent-Type: application/json; charset=utf-8`r`nContent-Length: $($bodyBytes.Length)`r`nConnection: $connHeader`r`n`r`n"
            $headerBytes = [Text.Encoding]::ASCII.GetBytes($header)
            $Stream.Write($headerBytes, 0, $headerBytes.Length)
            if ($bodyBytes.Length -gt 0) {
                $Stream.Write($bodyBytes, 0, $bodyBytes.Length)
            }
            $Stream.Flush()
        }

        function Read-HttpRequest([System.Net.Sockets.NetworkStream] $Stream) {
            $headerMem = [IO.MemoryStream]::new()
            try {
                $tail = 0
                while ($true) {
                    $b = $Stream.ReadByte()
                    if ($b -lt 0) {
                        if ($headerMem.Length -eq 0) { return $null }
                        throw 'Unexpected EOF while reading HTTP headers.'
                    }
                    $headerMem.WriteByte([byte]$b)
                    $tail = (($tail -shl 8) -bor $b) -band 0xFFFFFFFF
                    if ($tail -eq 0x0D0A0D0A) { break }
                    if ($headerMem.Length -gt 65536) { throw 'HTTP header too large.' }
                }
                $headerText = [Text.Encoding]::ASCII.GetString($headerMem.ToArray())
            } finally {
                $headerMem.Dispose()
            }

            $lines = $headerText -split "`r`n"
            $reqLine = $lines[0].Split(' ')
            $headers = @{}
            for ($i = 1; $i -lt $lines.Length; $i++) {
                $line = $lines[$i]
                if ([string]::IsNullOrEmpty($line)) { continue }
                $idx = $line.IndexOf(':')
                if ($idx -gt 0) {
                    $k = $line.Substring(0, $idx).Trim().ToLowerInvariant()
                    $v = $line.Substring($idx + 1).Trim()
                    $headers[$k] = $v
                }
            }

            $contentLength = 0
            $hasContentLength = $headers.ContainsKey('content-length') -and [int]::TryParse($headers['content-length'], [ref]$contentLength)
            $hasChunked = $headers.ContainsKey('transfer-encoding') -and $headers['transfer-encoding'].ToLowerInvariant().Contains('chunked')

            $bodyBytes = New-Object byte[] $contentLength
            $readTotal = 0
            while ($readTotal -lt $contentLength) {
                $n = $Stream.Read($bodyBytes, $readTotal, $contentLength - $readTotal)
                if ($n -le 0) { throw 'Unexpected EOF reading HTTP body.' }
                $readTotal += $n
            }

            return [pscustomobject]@{
                method           = $reqLine[0]
                path             = $reqLine[1]
                headers          = $headers
                hasContentLength = $hasContentLength
                hasChunked       = $hasChunked
                body             = [Text.Encoding]::UTF8.GetString($bodyBytes)
            }
        }

        while ($State.running) {
            if (-not $Listener.Pending()) {
                Start-Sleep -Milliseconds 15
                continue
            }
            $client = $Listener.AcceptTcpClient()
            try {
                $stream = $client.GetStream()
                $stream.ReadTimeout = 5000
                while ($State.running -and $client.Connected) {
                    $req = Read-HttpRequest $stream
                    if ($null -eq $req) { break }
                    $State.requests.Enqueue($req)

                    if ($req.method -ne 'POST' -or $req.path -ne '/mcp') {
                        $State.protocolViolations.Enqueue("Unexpected HTTP route: $($req.method) $($req.path)")
                        Send-HttpResponse $stream 404 'Not Found' '{"error":"not found"}' $true
                        break
                    }
                    if (-not $req.hasContentLength -or $req.hasChunked) {
                        $State.protocolViolations.Enqueue("Header violation: hasContentLength=$($req.hasContentLength) hasChunked=$($req.hasChunked)")
                        Send-HttpResponse $stream 400 'Bad Request' '{"error":"Content-Length required without chunked"}' $true
                        break
                    }

                    $closeConn = $req.headers.ContainsKey('connection') -and $req.headers['connection'].ToLowerInvariant() -eq 'close'
                    $rpc = $req.body | ConvertFrom-Json
                    if ($rpc.method -eq 'initialize') {
                        $resp = @{
                            jsonrpc = '2.0'
                            id      = $rpc.id
                            result  = @{
                                protocolVersion = '2024-11-05'
                                serverInfo      = @{ name = 'mock-beammcp'; version = '1.0.0' }
                            }
                        } | ConvertTo-Json -Compress -Depth 6
                        Send-HttpResponse $stream 200 'OK' $resp $closeConn
                    } elseif ($rpc.method -eq 'notifications/initialized') {
                        Send-HttpResponse $stream 202 'Accepted' '' $closeConn
                    } elseif ($rpc.method -eq 'tools/call') {
                        $toolName = [string]$rpc.params.name
                        $isErr = $false
                        $textPayload = '{}'
                        switch ($toolName) {
                            'get_game_state' {
                                $textPayload = (@{ level = 'italy'; vehicle = 'vivace'; connected = $State.isMPSession } | ConvertTo-Json -Compress)
                            }
                            'lua_eval' {
                                $luaMap = @{
                                    has_beamjoy_main   = $true
                                    version            = $State.version
                                    build              = $State.build
                                    world_ready        = $State.worldReady
                                    client_ready       = $State.clientReady
                                    launcher_connected = $State.launcherConnected
                                    is_mp_session      = $State.isMPSession
                                }
                                if (-not $State.omitOverlayBuild) {
                                    $luaMap['overlay_build'] = $State.overlayBuild
                                }
                                if (-not $State.omitUserPath) {
                                    $luaMap['user_path'] = $State.userPath
                                }
                                $luaPayload = $luaMap | ConvertTo-Json -Compress
                                $textPayload = (@{ success = $true; result = $luaPayload } | ConvertTo-Json -Compress)
                            }
                            'cef_eval' {
                                if ($State.cefAvailable) {
                                    $cefInner = (@{ href = 'local://local/ui/entrypoints/main/index.html'; readyState = 'complete' } | ConvertTo-Json -Compress)
                                    $textPayload = (@{ success = $true; result = $cefInner } | ConvertTo-Json -Compress)
                                } else {
                                    $isErr = $true
                                    $textPayload = (@{ error = 'CEF debug endpoint :8080 unavailable' } | ConvertTo-Json -Compress)
                                }
                            }
                            'console_logs' {
                                $lines = @($State.consoleLogText -split "`r?`n")
                                $textPayload = (@{ lines = $lines } | ConvertTo-Json -Compress -Depth 4)
                            }
                            default {
                                $isErr = $true
                                $textPayload = (@{ error = "Unknown tool: $toolName" } | ConvertTo-Json -Compress)
                            }
                        }
                        $resp = @{
                            jsonrpc = '2.0'
                            id      = $rpc.id
                            result  = @{
                                isError = $isErr
                                content = @(
                                    @{ type = 'text'; text = $textPayload }
                                )
                            }
                        } | ConvertTo-Json -Compress -Depth 8
                        Send-HttpResponse $stream 200 'OK' $resp $closeConn
                    } else {
                        Send-HttpResponse $stream 400 'Bad Request' '{"error":"unsupported method"}' $true
                        break
                    }
                    if ($closeConn) { break }
                }
            } catch {
                # Ignore transient socket close during shutdown.
            } finally {
                $client.Dispose()
            }
        }
    }).AddArgument($listener).AddArgument($state) | Out-Null

    $asyncHandle = $ps.BeginInvoke()
    return [pscustomobject]@{
        Port        = $port
        Url         = "http://127.0.0.1:$port/mcp"
        State       = $state
        Listener    = $listener
        PowerShell  = $ps
        AsyncHandle = $asyncHandle
    }
}

function Start-MockCdpServer($McpState = $null) {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port

    $state = [hashtable]::Synchronized(@{
        running          = $true
        port             = $port
        requests         = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
        wsEvaluations    = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
        loggedIn         = $false
        autoLoginCalls   = 0
        guestLoginCalls  = 0
        connectCalls     = 0
    })

    $ps = [PowerShell]::Create()
    $ps.AddScript({
        param($Listener, $State, $McpState)

        function Read-Headers([System.Net.Sockets.NetworkStream] $Stream) {
            $mem = [IO.MemoryStream]::new()
            try {
                $tail = 0
                while ($true) {
                    $b = $Stream.ReadByte()
                    if ($b -lt 0) { return $null }
                    $mem.WriteByte([byte]$b)
                    $tail = (($tail -shl 8) -bor $b) -band 0xFFFFFFFF
                    if ($tail -eq 0x0D0A0D0A) { break }
                    if ($mem.Length -gt 65536) { throw 'Header too large' }
                }
                return [Text.Encoding]::ASCII.GetString($mem.ToArray())
            } finally {
                $mem.Dispose()
            }
        }

        function Send-WsText([System.Net.Sockets.NetworkStream] $Stream, [string] $Text) {
            $payload = [Text.Encoding]::UTF8.GetBytes($Text)
            $frame = [IO.MemoryStream]::new()
            try {
                $frame.WriteByte(0x81)
                if ($payload.Length -lt 126) {
                    $frame.WriteByte([byte]$payload.Length)
                } else {
                    $frame.WriteByte(126)
                    $frame.WriteByte([byte](($payload.Length -shr 8) -band 0xFF))
                    $frame.WriteByte([byte]($payload.Length -band 0xFF))
                }
                $frame.Write($payload, 0, $payload.Length)
                $bytes = $frame.ToArray()
                $Stream.Write($bytes, 0, $bytes.Length)
                $Stream.Flush()
            } finally {
                $frame.Dispose()
            }
        }

        function Read-WsText([System.Net.Sockets.NetworkStream] $Stream) {
            $b0 = $Stream.ReadByte()
            if ($b0 -lt 0) { return $null }
            $opcode = $b0 -band 0x0F
            if ($opcode -eq 8) { return $null }
            $b1 = $Stream.ReadByte()
            if ($b1 -lt 0) { return $null }
            $masked = ($b1 -band 0x80) -ne 0
            $len = $b1 -band 0x7F
            if ($len -eq 126) {
                $hi = $Stream.ReadByte(); $lo = $Stream.ReadByte()
                $len = ($hi -shl 8) -bor $lo
            }
            $mask = New-Object byte[] 4
            if ($masked) {
                $read = 0
                while ($read -lt 4) { $read += $Stream.Read($mask, $read, 4 - $read) }
            }
            $data = New-Object byte[] $len
            $readTotal = 0
            while ($readTotal -lt $len) {
                $n = $Stream.Read($data, $readTotal, $len - $readTotal)
                if ($n -le 0) { return $null }
                $readTotal += $n
            }
            if ($masked) {
                for ($i = 0; $i -lt $len; $i++) {
                    $data[$i] = $data[$i] -bxor $mask[$i % 4]
                }
            }
            return [Text.Encoding]::UTF8.GetString($data)
        }

        while ($State.running) {
            if (-not $Listener.Pending()) {
                Start-Sleep -Milliseconds 15
                continue
            }
            $client = $Listener.AcceptTcpClient()
            try {
                $stream = $client.GetStream()
                $stream.ReadTimeout = 5000
                $rawHeaders = Read-Headers $stream
                if ($null -eq $rawHeaders) { continue }
                $lines = $rawHeaders -split "`r`n"
                $reqParts = $lines[0].Split(' ')
                $path = $reqParts[1]
                $State.requests.Enqueue("$($reqParts[0]) $path")
                $headers = @{}
                for ($i = 1; $i -lt $lines.Length; $i++) {
                    $idx = $lines[$i].IndexOf(':')
                    if ($idx -gt 0) {
                        $headers[$lines[$i].Substring(0, $idx).Trim().ToLowerInvariant()] = $lines[$i].Substring($idx + 1).Trim()
                    }
                }

                if ($path -eq '/json') {
                    $targets = @(
                        @{
                            id                   = 'page-1'
                            type                 = 'page'
                            title                = 'BeamNG.drive'
                            url                  = 'local://local/ui/entrypoints/main/index.html'
                            webSocketDebuggerUrl = "ws://127.0.0.1:$($State.port)/devtools/page/1"
                        }
                    )
                    $body = ConvertTo-Json -InputObject $targets -Compress -Depth 4
                    $bodyBytes = [Text.Encoding]::UTF8.GetBytes($body)
                    $respHdr = "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nContent-Length: $($bodyBytes.Length)`r`nConnection: close`r`n`r`n"
                    $hdrBytes = [Text.Encoding]::ASCII.GetBytes($respHdr)
                    $stream.Write($hdrBytes, 0, $hdrBytes.Length)
                    $stream.Write($bodyBytes, 0, $bodyBytes.Length)
                    $stream.Flush()
                } elseif ($path -eq '/devtools/page/1' -and $headers.ContainsKey('sec-websocket-key')) {
                    $wsKey = $headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
                    $sha1 = [Security.Cryptography.SHA1]::Create()
                    try { $accept = [Convert]::ToBase64String($sha1.ComputeHash([Text.Encoding]::ASCII.GetBytes($wsKey))) }
                    finally { $sha1.Dispose() }
                    $hs = "HTTP/1.1 101 Switching Protocols`r`nUpgrade: websocket`r`nConnection: Upgrade`r`nSec-WebSocket-Accept: $accept`r`n`r`n"
                    $hsBytes = [Text.Encoding]::ASCII.GetBytes($hs)
                    $stream.Write($hsBytes, 0, $hsBytes.Length)
                    $stream.Flush()

                    while ($State.running -and $client.Connected) {
                        $msgText = Read-WsText $stream
                        if ($null -eq $msgText) { break }
                        $State.wsEvaluations.Enqueue($msgText)
                        $cmd = $msgText | ConvertFrom-Json
                        $expr = [string]$cmd.params.expression
                        $val = '{}'
                        if ($expr -match 'isLauncherConnected') {
                            $val = (@{ has_mp = $true; launcher_connected = $true; logged_in = $State.loggedIn; is_mp_session = $false } | ConvertTo-Json -Compress)
                        } elseif ($expr -match 'autoLogin') {
                            $State.autoLoginCalls++
                            $val = '{"called":"autoLogin"}'
                        } elseif ($expr -match 'MPCoreNetwork\.login') {
                            $State.guestLoginCalls++
                            $State.loggedIn = $true
                            $val = '{"called":"login"}'
                        } elseif ($expr -match 'connectToServer') {
                            $State.connectCalls++
                            if ($null -ne $McpState) { $McpState.isMPSession = $true }
                            $val = '{"already_connected":false,"triggered":true}'
                        } elseif ($expr -match 'bj-login button') {
                            $val = '{"clicked":true}'
                        }
                        $reply = @{
                            id     = $cmd.id
                            result = @{
                                result = @{
                                    type  = 'string'
                                    value = $val
                                }
                            }
                        } | ConvertTo-Json -Compress -Depth 6
                        Send-WsText $stream $reply
                    }
                } else {
                    $hdrBytes = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 404 Not Found`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
                    $stream.Write($hdrBytes, 0, $hdrBytes.Length)
                    $stream.Flush()
                }
            } catch {
                # Ignore transient socket close.
            } finally {
                $client.Dispose()
            }
        }
    }).AddArgument($listener).AddArgument($state).AddArgument($McpState) | Out-Null

    $asyncHandle = $ps.BeginInvoke()
    return [pscustomobject]@{
        Port        = $port
        Url         = "http://127.0.0.1:$port/json"
        WsUrl       = "ws://127.0.0.1:$port/devtools/page/1"
        State       = $state
        Listener    = $listener
        PowerShell  = $ps
        AsyncHandle = $asyncHandle
    }
}

$mock = $null
$mockCdp = $null
try {
    [IO.Directory]::CreateDirectory($testRoot) | Out-Null
    [IO.Directory]::CreateDirectory($isolatedScriptDir) | Out-Null
    Copy-Item -LiteralPath $sessionScript -Destination $isolatedSessionScript -Force

    New-InstalledFixture $serverRoot $manifestPath

    $validServerLog = @"
[2026-12-18 10:00:00] [INFO] Loading BeamJoyServer (v3.0.0, build $serverBuild, overlay $overlayPrefix)
[2026-12-18 10:00:02] [INFO] BeamJoyServer loaded (v3.0.0, build $serverBuild, overlay $overlayPrefix)
"@
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $validServerLog

    $validBeamNgLog = @"
  0.512|I|GFXVulkanDevice::init| Vulkan device initialized
  8.120|I|beamjoy_main| BeamJoyClient loaded (v3.0.0, build $clientBuild, overlay $overlayPrefix)
"@
    Write-Utf8NoBomLf $beamNgLogPath $validBeamNgLog

    $mock = Start-MockBeamMcpServer
    $mock.State.consoleLogText = $validBeamNgLog

    # 1. Missing .project-local/test-server.json: BLOCKED without params, READY with explicit params (and without BackupRoot).
    $noConfigBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-Json')
    Assert-True ($noConfigBlocked.ExitCode -eq 2 -and $noConfigBlocked.Json.status -eq 'BLOCKED') "Expected BLOCKED without config or target params: $($noConfigBlocked.Output)"

    $noConfigExplicitReady = Invoke-SessionScript $isolatedSessionScript @(
        '-Mode', 'Verify',
        '-ServerRoot', $serverRoot,
        '-ManifestPath', $manifestPath,
        '-BeamMcpUrl', $mock.Url,
        '-BeamNgLogPath', $beamNgLogPath,
        '-Json'
    )
    Assert-True ($noConfigExplicitReady.ExitCode -eq 0 -and $noConfigExplicitReady.Json.status -eq 'READY') "Expected READY without config when explicit params provided: $($noConfigExplicitReady.Output)"

    $versionedServerLog = $validServerLog.Replace("overlay $overlayPrefix", "overlay v0.1.0 $overlayPrefix")
    $versionedBeamNgLog = $validBeamNgLog.Replace("overlay $overlayPrefix", "overlay v0.1.0 $overlayPrefix")
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $versionedServerLog
    Write-Utf8NoBomLf $beamNgLogPath $versionedBeamNgLog
    $mock.State.consoleLogText = $versionedBeamNgLog
    $versionedReady = Invoke-SessionScript $isolatedSessionScript @(
        '-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath,
        '-BeamMcpUrl', $mock.Url, '-BeamNgLogPath', $beamNgLogPath, '-Json'
    )
    Assert-True ($versionedReady.ExitCode -eq 0 -and $versionedReady.Json.status -eq 'READY') "Versioned overlay log format should pass: $($versionedReady.Output)"
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $validServerLog
    Write-Utf8NoBomLf $beamNgLogPath $validBeamNgLog
    $mock.State.consoleLogText = $validBeamNgLog

    # Also verify git-common-dir auto-discovery across a temp git repo and worktree.
    $gitMain = Join-Path $testRoot 'git-main'
    $gitWt = Join-Path $testRoot 'git-wt'
    [IO.Directory]::CreateDirectory((Join-Path $gitMain 'scripts')) | Out-Null
    Copy-Item -LiteralPath $sessionScript -Destination (Join-Path $gitMain 'scripts/Session-Control.ps1') -Force
    & git -C $gitMain init -q
    & git -C $gitMain config user.email 'test@example.invalid'
    & git -C $gitMain config user.name 'Test'
    & git -C $gitMain add scripts/Session-Control.ps1
    & git -C $gitMain commit -q -m 'init'
    & git -C $gitMain worktree add -q $gitWt -b test-wt
    Write-Utf8NoBomLf (Join-Path $gitMain '.project-local/test-server.json') (@{
        ServerRoot    = $serverRoot
        BeamMcpUrl    = $mock.Url
        BeamNgLogPath = $beamNgLogPath
    } | ConvertTo-Json)
    $wtAutoConfig = Invoke-SessionScript (Join-Path $gitWt 'scripts/Session-Control.ps1') @('-Mode', 'Verify', '-ManifestPath', $manifestPath, '-Json')
    Assert-True ($wtAutoConfig.ExitCode -eq 0 -and $wtAutoConfig.Json.status -eq 'READY' -and $wtAutoConfig.Json.evidence.config_used) "Expected git-common-dir config discovery to succeed in worktree: $($wtAutoConfig.Output)"

    # 2. Installed file hashes vs manifest (corrupt file, extra file, bad BJ.zip, bad overlaybuild).
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/BeamJoyServer.lua') "-- tampered`n"
    $corruptServerFile = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($corruptServerFile.ExitCode -eq 2 -and $corruptServerFile.Json.status -eq 'BLOCKED') 'Corrupted BeamJoyServer file must be BLOCKED.'

    New-InstalledFixture $serverRoot $manifestPath
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $validServerLog
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Resources/Server/BeamJoyServerHooks/extra_unexpected.lua') "-- extra`n"
    $extraFile = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($extraFile.ExitCode -eq 2 -and $extraFile.Json.status -eq 'BLOCKED') 'Extra unexpected file under BeamJoyServerHooks must be BLOCKED.'

    New-InstalledFixture $serverRoot $manifestPath $overlayHex "`n" -UppercaseMarker
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $validServerLog
    $badMarker = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($badMarker.ExitCode -eq 2 -and $badMarker.Json.status -eq 'BLOCKED') 'Uppercase overlaybuild marker must be BLOCKED.'

    New-InstalledFixture $serverRoot $manifestPath
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $validServerLog
    [IO.File]::WriteAllText((Join-Path $serverRoot 'Resources/Client/BJ.zip'), 'corrupted zip bytes', [Text.Encoding]::ASCII)
    $corruptClientZip = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($corruptClientZip.ExitCode -eq 2 -and $corruptClientZip.Json.status -eq 'BLOCKED') 'Corrupted BJ.zip must be BLOCKED.'

    $prepareMissingRoot = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Prepare', '-Json')
    Assert-True ($prepareMissingRoot.ExitCode -eq 2 -and $prepareMissingRoot.Json.status -eq 'BLOCKED') 'Prepare without ServerRoot must be BLOCKED.'

    $launchMissingDir = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Launch', '-Json')
    Assert-True ($launchMissingDir.ExitCode -eq 2 -and $launchMissingDir.Json.status -eq 'BLOCKED') 'Launch without LauncherDir must be BLOCKED.'

    # Restore clean fixture.
    New-InstalledFixture $serverRoot $manifestPath

    # 3. Server.log parsing (latest session wins; overlay unknown or missing hooks => BLOCKED).
    $multiSessionServerLog = @"
[2026-12-18 09:00:00] [INFO] Loading BeamJoyServer (v3.0.0, build $serverBuild, overlay unknown)
[2026-12-18 09:00:01] [ERROR] BeamJoyServerHooks plugin not found (expected ...)
[2026-12-18 09:00:02] [INFO] BeamJoyServer loaded (v3.0.0, build $serverBuild, overlay unknown)
[2026-12-18 10:00:00] [INFO] Loading BeamJoyServer (v3.0.0, build $serverBuild, overlay $overlayPrefix)
[2026-12-18 10:00:02] [INFO] BeamJoyServer loaded (v3.0.0, build $serverBuild, overlay $overlayPrefix)
"@
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $multiSessionServerLog
    $multiSessionPass = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($multiSessionPass.ExitCode -eq 0 -and $multiSessionPass.Json.status -eq 'READY') "Latest valid Server.log session should pass even after older bad session: $($multiSessionPass.Output)"

    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') @"
[2026-12-18 10:00:00] [INFO] Loading BeamJoyServer (v3.0.0, build $serverBuild, overlay unknown)
[2026-12-18 10:00:02] [INFO] BeamJoyServer loaded (v3.0.0, build $serverBuild, overlay unknown)
"@
    $srvUnknown = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($srvUnknown.ExitCode -eq 2 -and $srvUnknown.Json.status -eq 'BLOCKED') 'Server.log with overlay unknown in latest session must be BLOCKED.'

    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') @"
[2026-12-18 10:00:00] [INFO] Loading BeamJoyServer (v3.0.0, build $serverBuild, overlay $overlayPrefix)
[2026-12-18 10:00:01] [ERROR] BeamJoyServerHooks plugin not found (expected Resources/Server/BeamJoyServerHooks/BeamJoyServerHooks.lua)
[2026-12-18 10:00:02] [INFO] BeamJoyServer loaded (v3.0.0, build $serverBuild, overlay $overlayPrefix)
"@
    $srvNoHooks = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($srvNoHooks.ExitCode -eq 2 -and $srvNoHooks.Json.status -eq 'BLOCKED') 'Server.log with BeamJoyServerHooks plugin not found must be BLOCKED.'

    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $validServerLog

    # 4. beamng.log parsing (default Vulkan PASS, -Renderer dx11 PASS, spoofing/fallback/ambiguous BLOCKED, mismatched overlaybuild BLOCKED, latest entry wins).
    $dx11BeamNgLog = @"
  0.512|I|GFXD3D11Device::init| D3D11 device initialized
  8.120|I|beamjoy_main| BeamJoyClient loaded (v3.0.0, build $clientBuild, overlay $overlayPrefix)
"@
    Write-Utf8NoBomLf $beamNgLogPath $dx11BeamNgLog
    $dx11WithDefaultBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($dx11WithDefaultBlocked.ExitCode -eq 2 -and $dx11WithDefaultBlocked.Json.status -eq 'BLOCKED') 'D3D11 beamng.log must be BLOCKED under default Vulkan renderer.'

    $dx11ExplicitReady = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-Renderer', 'dx11', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($dx11ExplicitReady.ExitCode -eq 0 -and $dx11ExplicitReady.Json.status -eq 'READY' -and $dx11ExplicitReady.Json.evidence.beamng_log.renderer -eq 'D3D11') "D3D11 beamng.log with -Renderer dx11 must be READY: $($dx11ExplicitReady.Output)"

    Write-Utf8NoBomLf $beamNgLogPath @"
  0.512|I|LaunchArgs| -gfx vk
  8.120|I|beamjoy_main| BeamJoyClient loaded (v3.0.0, build $clientBuild, overlay $overlayPrefix)
"@
    $vkArgOnlyBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($vkArgOnlyBlocked.ExitCode -eq 2 -and $vkArgOnlyBlocked.Json.status -eq 'BLOCKED' -and $vkArgOnlyBlocked.Json.evidence.beamng_log.renderer -eq 'unknown') 'Vulkan Verify with only -gfx vk (no GFXVulkanDevice) must be BLOCKED.'

    Write-Utf8NoBomLf $beamNgLogPath @"
  0.512|I|LaunchArgs| -gfx vk
  0.520|I|GFXD3D11Device::init| D3D11 device initialized
  8.120|I|beamjoy_main| BeamJoyClient loaded (v3.0.0, build $clientBuild, overlay $overlayPrefix)
"@
    $vkFallbackBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($vkFallbackBlocked.ExitCode -eq 2 -and $vkFallbackBlocked.Json.status -eq 'BLOCKED') 'Vulkan Verify with -gfx vk + GFXD3D11Device silent fallback must be BLOCKED.'

    Write-Utf8NoBomLf $beamNgLogPath @"
  0.512|I|GFXVulkanDevice::init| Vulkan device initialized
  0.520|I|GFXD3D11Device::init| D3D11 device initialized
  8.120|I|beamjoy_main| BeamJoyClient loaded (v3.0.0, build $clientBuild, overlay $overlayPrefix)
"@
    $ambiguousBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($ambiguousBlocked.ExitCode -eq 2 -and $ambiguousBlocked.Json.status -eq 'BLOCKED' -and $ambiguousBlocked.Json.evidence.beamng_log.renderer -eq 'ambiguous') 'Verify with both GFXVulkanDevice and GFXD3D11Device must be BLOCKED as ambiguous.'

    Write-Utf8NoBomLf $beamNgLogPath $validBeamNgLog
    $dx11WithVulkanBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-Renderer', 'dx11', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($dx11WithVulkanBlocked.ExitCode -eq 2 -and $dx11WithVulkanBlocked.Json.status -eq 'BLOCKED') 'Verify -Renderer dx11 with GFXVulkanDevice must be BLOCKED.'

    Write-Utf8NoBomLf $beamNgLogPath @"
  0.512|I|GFXVulkanDevice::init| Vulkan device initialized
  8.120|I|beamjoy_main| BeamJoyClient loaded (v3.0.0, build $clientBuild, overlay $altOverlayPrefix)
"@
    $clientMismatchBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($clientMismatchBlocked.ExitCode -eq 2 -and $clientMismatchBlocked.Json.status -eq 'BLOCKED') 'Mismatched client overlay in beamng.log must be BLOCKED.'

    Write-Utf8NoBomLf $beamNgLogPath @"
  0.512|I|GFXVulkanDevice::init| Vulkan device initialized
  4.000|I|beamjoy_main| BeamJoyClient loaded (v3.0.0, build $clientBuild, overlay unknown)
  8.120|I|beamjoy_main| BeamJoyClient loaded (v3.0.0, build $clientBuild, overlay $overlayPrefix)
"@
    $clientLatestPass = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($clientLatestPass.ExitCode -eq 0 -and $clientLatestPass.Json.status -eq 'READY') "Latest valid BeamJoyClient loaded entry should pass: $($clientLatestPass.Output)"

    Write-Utf8NoBomLf $beamNgLogPath @"
  0.410|I|Attempting to create GFX device: adapter 0 (Vulkan)
  0.420|I|gfx:Vulkan| Found vulkan device: Test GPU
  0.430|I|gfx.vk| Bindless rendering enabled
  8.120|I|beamjoy_main| BeamJoyClient loaded (v3.0.0, build $clientBuild, overlay $overlayPrefix)
"@
    $realVulkanLogPass = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($realVulkanLogPass.ExitCode -eq 0 -and $realVulkanLogPass.Json.status -eq 'READY' -and $realVulkanLogPass.Json.evidence.beamng_log.renderer -eq 'Vulkan') "Real BeamNG Vulkan log markers must pass: $($realVulkanLogPass.Output)"

    Write-Utf8NoBomLf $beamNgLogPath $validBeamNgLog

    # 5. Full Verify against mock BeamMCP (including console_logs(source="file") fallback).
    $mock.State.launcherConnected = $false
    $launcherDisconnected = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-BeamMcpUrl', $mock.Url, '-Json')
    Assert-True ($launcherDisconnected.ExitCode -eq 2 -and $launcherDisconnected.Json.status -eq 'BLOCKED') 'launcherConnected=false must be BLOCKED.'
    $mock.State.launcherConnected = $true

    $mock.State.overlayBuild = $altOverlayHex
    $memOverlayMismatch = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-BeamMcpUrl', $mock.Url, '-Json')
    Assert-True ($memOverlayMismatch.ExitCode -eq 2 -and $memOverlayMismatch.Json.status -eq 'BLOCKED') 'Mismatched in-memory OVERLAY_BUILD must be BLOCKED.'
    $mock.State.overlayBuild = $overlayHex

    $mock.State.cefAvailable = $false
    $cefBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-BeamMcpUrl', $mock.Url, '-CheckCef', '-Json')
    Assert-True ($cefBlocked.ExitCode -eq 2 -and $cefBlocked.Json.status -eq 'BLOCKED') 'Unavailable CEF with -CheckCef must be BLOCKED.'

    $noCheckCefReady = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-BeamMcpUrl', $mock.Url, '-Json')
    Assert-True ($noCheckCefReady.ExitCode -eq 0 -and $noCheckCefReady.Json.status -eq 'READY') "Unavailable CEF without -CheckCef should still be READY: $($noCheckCefReady.Output)"

    $mock.State.cefAvailable = $true
    $fullReady = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-BeamMcpUrl', $mock.Url, '-CheckCef', '-Json')
    Assert-True ($fullReady.ExitCode -eq 0) "Expected exit code 0 on full READY, got $($fullReady.ExitCode): $($fullReady.Output)"
    Assert-True ($fullReady.Json.status -eq 'READY') 'Expected status READY.'
    Assert-True (@($fullReady.Json.blockers).Count -eq 0) 'Expected zero blockers on full READY.'
    Assert-True ($fullReady.Json.evidence.beammcp.cef.available -eq $true) 'Expected CEF evidence available=true.'
    Assert-True ($fullReady.Json.evidence.beamng_log.source -eq 'beammcp:console_logs(file)') 'Expected console_logs(file) fallback source.'

    $humanReady = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-BeamMcpUrl', $mock.Url, '-CheckCef')
    Assert-True ($humanReady.ExitCode -eq 0 -and $humanReady.Output -match 'STATUS: READY \(Mode=Verify\)') "Expected human-readable READY summary: $($humanReady.Output)"

    # Verify strict HTTP protocol compliance across all mock requests.
    Assert-True ($mock.State.requests.Count -gt 0) 'Mock BeamMCP received no requests.'
    Assert-True ($mock.State.protocolViolations.Count -eq 0) ("Mock BeamMCP recorded protocol violations: " + ($mock.State.protocolViolations -join '; '))

    # 6. Server.log with ANSI escape sequences (\x1b[0m) and open FileStream lock (FileShare.ReadWrite).
    $esc = [char]27
    $ansiServerLog = "[2026-12-18 10:00:00] ${esc}[32m[INFO] Loading BeamJoyServer (v3.0.0, build $serverBuild, overlay $overlayPrefix)${esc}[0m`n[2026-12-18 10:00:02] [INFO] BeamJoyServer loaded (v3.0.0, build $serverBuild, overlay $overlayPrefix)${esc}[0m`n"
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $ansiServerLog
    $srvLock = [IO.FileStream]::new((Join-Path $serverRoot 'Server.log'), [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    $ngLock = [IO.FileStream]::new($beamNgLogPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try {
        $lockedReadResult = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
        Assert-True ($lockedReadResult.ExitCode -eq 0 -and $lockedReadResult.Json.status -eq 'READY') "Expected READY when Server.log has ANSI codes and both logs are held open for writing: $($lockedReadResult.Output)"
        Assert-True ($lockedReadResult.Json.evidence.server_log.loaded_line -eq "BeamJoyServer loaded (v3.0.0, build $serverBuild, overlay $overlayPrefix)") "ANSI escape sequences were not stripped from loaded_line: $($lockedReadResult.Json.evidence.server_log.loaded_line)"
    } finally {
        $ngLock.Dispose()
        $srvLock.Dispose()
    }
    Write-Utf8NoBomLf (Join-Path $serverRoot 'Server.log') $validServerLog

    # 7. Auto-discovery of beamng.log via Launcher.log ([INFO] Game user path: ...).
    $launcherDir = Join-Path $testRoot 'mock-launcher-dir'
    $launcherUserPath = Join-Path $testRoot 'beamng-user-dir'
    [IO.Directory]::CreateDirectory($launcherDir) | Out-Null
    [IO.Directory]::CreateDirectory($launcherUserPath) | Out-Null
    Write-Utf8NoBomLf (Join-Path $launcherUserPath 'beamng.log') $validBeamNgLog
    Write-Utf8NoBomLf (Join-Path $launcherDir 'Launcher.log') @"
[2026-12-18 10:00:00] [INFO] Launcher starting
[2026-12-18 10:00:01] [INFO] Game user path: $launcherUserPath
"@
    $launcherLogDiscovery = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-LauncherDir', $launcherDir, '-SkipMcp', '-Json')
    Assert-True ($launcherLogDiscovery.ExitCode -eq 0 -and $launcherLogDiscovery.Json.status -eq 'READY') "Expected Verify to discover beamng.log via Launcher.log: $($launcherLogDiscovery.Output)"
    Assert-True ($launcherLogDiscovery.Json.evidence.beamng_log.source -eq (Join-Path $launcherUserPath 'beamng.log')) 'beamng.log source did not come from Launcher.log Game user path.'

    # 8. Get-MatchingExecutableProcesses with 0 matches under StrictMode.
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($isolatedSessionScript, [ref]$tokens, [ref]$parseErrors)
    Assert-True ($parseErrors.Count -eq 0) 'Session-Control.ps1 has PowerShell parse errors.'
    $fnDefs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('Get-FullNormalizedPath', 'Get-MatchingExecutableProcesses') }, $true)
    foreach ($fn in $fnDefs) { . ([ScriptBlock]::Create($fn.Extent.Text)) }
    $zeroMatches = @(Get-MatchingExecutableProcesses 'BeamJoyNonExistentFixtureProcess.exe' $launcherDir)
    Assert-True ($zeroMatches.Count -eq 0) 'Expected 0 matching processes under StrictMode.'

    # 9. -Mode Launch with mock CDP /json endpoint, dummy launcher, and Launcher.log (default Vulkan PASS, -Renderer dx11 PASS, mismatch BLOCKED, Renderer config/CLI validation, -ClearCache).
    $mockCdp = Start-MockCdpServer $mock.State
    $launcherArgsFile = Join-Path $launcherDir 'captured-args.txt'
    $mockLauncherCmd = Join-Path $launcherDir 'mock-launcher.cmd'
    [IO.File]::WriteAllText($mockLauncherCmd, "@echo off`r`necho %* > `"$launcherArgsFile`"`r`nexit /b 0`r`n", [Text.Encoding]::ASCII)

    $waitLauncherArgs = {
        param($Result, [string]$ArgsFile)
        if ($null -ne $Result.Json -and $null -ne $Result.Json.evidence.launcher_process.pid) {
            try {
                $p = Get-Process -Id ([int]$Result.Json.evidence.launcher_process.pid) -ErrorAction SilentlyContinue
                if ($null -ne $p -and -not $p.HasExited) { $null = $p.WaitForExit(5000) }
            } catch {}
        }
        $deadline = [DateTime]::UtcNow.AddSeconds(2)
        while (-not (Test-Path -LiteralPath $ArgsFile -PathType Leaf) -and [DateTime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 50
        }
    }

    if (Test-Path -LiteralPath $launcherArgsFile) { Remove-Item -LiteralPath $launcherArgsFile -Force }
    $launchReady = Invoke-SessionScript $isolatedSessionScript @(
        '-Mode', 'Launch',
        '-LauncherDir', $launcherDir,
        '-LauncherExeName', 'mock-launcher.cmd',
        '-CdpUrl', $mockCdp.Url,
        '-WaitForCdp',
        '-NoKillClient',
        '-Json'
    )
    & $waitLauncherArgs $launchReady $launcherArgsFile
    Assert-True ($launchReady.ExitCode -eq 0 -and $launchReady.Json.status -eq 'READY') "Expected Launch -WaitForCdp default Vulkan READY: $($launchReady.Output)"
    Assert-True ($launchReady.Json.evidence.cdp.target_url -eq 'local://local/ui/entrypoints/main/index.html') 'Launch did not capture expected CDP target URL.'
    Assert-True ($launchReady.Json.evidence.expected_renderer -eq 'Vulkan') 'Launch did not record expected_renderer=Vulkan.'
    Assert-True ($launchReady.Json.evidence.beamng_log.renderer -eq 'Vulkan') 'Launch did not confirm Vulkan renderer from Launcher.log.'
    Assert-True ((Get-Content -LiteralPath $launcherArgsFile -Raw).Trim() -eq '--game -gfx vk -cefdev') 'Mock launcher did not receive expected --game -gfx vk -cefdev args.'

    if (Test-Path -LiteralPath $launcherArgsFile) { Remove-Item -LiteralPath $launcherArgsFile -Force }
    Write-Utf8NoBomLf (Join-Path $launcherUserPath 'beamng.log') "  0.512|I|GFXD3D11Device::init| D3D11 device initialized`n"
    $launchDx11Ready = Invoke-SessionScript $isolatedSessionScript @(
        '-Mode', 'Launch',
        '-Renderer', 'dx11',
        '-LauncherDir', $launcherDir,
        '-LauncherExeName', 'mock-launcher.cmd',
        '-CdpUrl', $mockCdp.Url,
        '-WaitForCdp',
        '-NoKillClient',
        '-Json'
    )
    & $waitLauncherArgs $launchDx11Ready $launcherArgsFile
    Assert-True ($launchDx11Ready.ExitCode -eq 0 -and $launchDx11Ready.Json.status -eq 'READY') "Expected Launch -Renderer dx11 READY: $($launchDx11Ready.Output)"
    Assert-True ($launchDx11Ready.Json.evidence.expected_renderer -eq 'D3D11') 'Launch -Renderer dx11 did not record expected_renderer=D3D11.'
    Assert-True ($launchDx11Ready.Json.evidence.beamng_log.renderer -eq 'D3D11') 'Launch -Renderer dx11 did not confirm D3D11 renderer.'
    Assert-True ((Get-Content -LiteralPath $launcherArgsFile -Raw).Trim() -eq '--game -gfx dx11 -cefdev') 'Mock launcher did not receive expected --game -gfx dx11 -cefdev args.'

    $launchNoWaitBlocked = Invoke-SessionScript $isolatedSessionScript @(
        '-Mode', 'Launch',
        '-LauncherDir', $launcherDir,
        '-LauncherExeName', 'mock-launcher.cmd',
        '-NoKillClient',
        '-Json'
    )
    & $waitLauncherArgs $launchNoWaitBlocked $launcherArgsFile
    Assert-True ($launchNoWaitBlocked.ExitCode -eq 2 -and $launchNoWaitBlocked.Json.status -eq 'BLOCKED') "Launch without -WaitForCdp/-WaitForMcp/-BeamNgLogPath must be BLOCKED: $($launchNoWaitBlocked.Output)"

    $launchMissingLogBlocked = Invoke-SessionScript $isolatedSessionScript @(
        '-Mode', 'Launch',
        '-LauncherDir', $launcherDir,
        '-LauncherExeName', 'mock-launcher.cmd',
        '-BeamNgLogPath', (Join-Path $testRoot 'does-not-exist-beamng.log'),
        '-NoKillClient',
        '-Json'
    )
    & $waitLauncherArgs $launchMissingLogBlocked $launcherArgsFile
    Assert-True ($launchMissingLogBlocked.ExitCode -eq 2 -and $launchMissingLogBlocked.Json.status -eq 'BLOCKED') "Launch with missing explicit -BeamNgLogPath must be BLOCKED: $($launchMissingLogBlocked.Output)"

    $launchVulkanMismatchBlocked = Invoke-SessionScript $isolatedSessionScript @(
        '-Mode', 'Launch',
        '-LauncherDir', $launcherDir,
        '-LauncherExeName', 'mock-launcher.cmd',
        '-CdpUrl', $mockCdp.Url,
        '-WaitForCdp',
        '-NoKillClient',
        '-Json'
    )
    Assert-True ($launchVulkanMismatchBlocked.ExitCode -eq 2 -and $launchVulkanMismatchBlocked.Json.status -eq 'BLOCKED') "Expected Launch default Vulkan with D3D11 log to be BLOCKED: $($launchVulkanMismatchBlocked.Output)"
    foreach ($procId in @($launchReady.Json.evidence.launcher_process.pid, $launchDx11Ready.Json.evidence.launcher_process.pid, $launchVulkanMismatchBlocked.Json.evidence.launcher_process.pid)) {
        if ($null -ne $procId) {
            try {
                $p = Get-Process -Id ([int]$procId) -ErrorAction SilentlyContinue
                if ($null -ne $p -and -not $p.HasExited) {
                    if (-not $p.WaitForExit(3000)) {
                        Stop-Process -Id ([int]$procId) -Force -ErrorAction SilentlyContinue
                    }
                }
            } catch {}
        }
    }

    # 9b. Renderer validation (CLI invalid, Config invalid, CLI precedence over Config).
    $invalidCliRenderer = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-Renderer', 'opengl', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-SkipMcp', '-BeamNgLogPath', $beamNgLogPath, '-Json')
    Assert-True ($invalidCliRenderer.ExitCode -eq 2 -and $invalidCliRenderer.Json.status -eq 'BLOCKED') 'Invalid CLI -Renderer must be BLOCKED.'

    $rendererCfgPath = Join-Path $testRoot 'renderer-invalid-config.json'
    Write-Utf8NoBomLf $rendererCfgPath (@{
        ServerRoot    = $serverRoot
        BeamNgLogPath = $beamNgLogPath
        Renderer      = 'metal'
    } | ConvertTo-Json)
    $invalidCfgRenderer = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ConfigPath', $rendererCfgPath, '-ManifestPath', $manifestPath, '-SkipMcp', '-Json')
    Assert-True ($invalidCfgRenderer.ExitCode -eq 2 -and $invalidCfgRenderer.Json.status -eq 'BLOCKED') 'Invalid config Renderer must be BLOCKED.'

    $dx11CfgPath = Join-Path $testRoot 'renderer-dx11-config.json'
    Write-Utf8NoBomLf $dx11CfgPath (@{
        ServerRoot    = $serverRoot
        BeamNgLogPath = $beamNgLogPath
        Renderer      = 'dx11'
    } | ConvertTo-Json)
    Write-Utf8NoBomLf $beamNgLogPath $validBeamNgLog
    $cliOverridesConfig = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ConfigPath', $dx11CfgPath, '-Renderer', 'vulkan', '-ManifestPath', $manifestPath, '-SkipMcp', '-Json')
    Assert-True ($cliOverridesConfig.ExitCode -eq 0 -and $cliOverridesConfig.Json.status -eq 'READY' -and $cliOverridesConfig.Json.evidence.expected_renderer -eq 'Vulkan') "CLI -Renderer must override config Renderer: $($cliOverridesConfig.Output)"

    # 9c. -ClearCache safety tests in Launch mode.
    $clearNoKillBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Launch', '-LauncherDir', $launcherDir, '-LauncherExeName', 'mock-launcher.cmd', '-ClearCache', '-NoKillClient', '-Json')
    Assert-True ($clearNoKillBlocked.ExitCode -eq 2 -and $clearNoKillBlocked.Json.status -eq 'BLOCKED') '-ClearCache with -NoKillClient must be BLOCKED.'

    $noUserPathLauncherDir = Join-Path $testRoot 'no-userpath-launcher'
    [IO.Directory]::CreateDirectory($noUserPathLauncherDir) | Out-Null
    [IO.File]::WriteAllText((Join-Path $noUserPathLauncherDir 'mock-launcher.cmd'), "@echo off`r`nexit /b 0`r`n", [Text.Encoding]::ASCII)
    $clearMissingUserPathBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Launch', '-LauncherDir', $noUserPathLauncherDir, '-LauncherExeName', 'mock-launcher.cmd', '-ClearCache', '-Json')
    Assert-True ($clearMissingUserPathBlocked.ExitCode -eq 2 -and $clearMissingUserPathBlocked.Json.status -eq 'BLOCKED') '-ClearCache without resolvable user path must be BLOCKED.'

    $cacheUserDir = Join-Path $testRoot 'cache-test-user-dir'
    [IO.Directory]::CreateDirectory((Join-Path $cacheUserDir 'temp')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $cacheUserDir 'cache')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $cacheUserDir 'settings')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $cacheUserDir 'mods')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $cacheUserDir 'current/temp')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $cacheUserDir 'current/settings')) | Out-Null
    Write-Utf8NoBomLf (Join-Path $cacheUserDir 'temp/stale.tmp') 'stale'
    Write-Utf8NoBomLf (Join-Path $cacheUserDir 'cache/shader.bin') 'shader'
    Write-Utf8NoBomLf (Join-Path $cacheUserDir 'settings/settings.json') '{"gfx":"vk"}'
    Write-Utf8NoBomLf (Join-Path $cacheUserDir 'mods/my_mod.zip') 'zipdata'
    Write-Utf8NoBomLf (Join-Path $cacheUserDir 'current/temp/nested.tmp') 'nested'
    Write-Utf8NoBomLf (Join-Path $cacheUserDir 'current/settings/cloud.json') '{"keep":true}'
    Write-Utf8NoBomLf (Join-Path $cacheUserDir 'beamng.log') $validBeamNgLog

    $clearCacheReady = Invoke-SessionScript $isolatedSessionScript @(
        '-Mode', 'Launch',
        '-LauncherDir', $launcherDir,
        '-LauncherExeName', 'mock-launcher.cmd',
        '-BeamNgUserPath', $cacheUserDir,
        '-BeamNgLogPath', (Join-Path $cacheUserDir 'beamng.log'),
        '-ClearCache',
        '-CdpUrl', $mockCdp.Url,
        '-WaitForCdp',
        '-Json'
    )
    if ($null -ne $clearCacheReady.Json -and $null -ne $clearCacheReady.Json.evidence.launcher_process.pid) {
        try {
            $p = Get-Process -Id ([int]$clearCacheReady.Json.evidence.launcher_process.pid) -ErrorAction SilentlyContinue
            if ($null -ne $p -and -not $p.HasExited) { $null = $p.WaitForExit(3000) }
        } catch {}
    }
    Assert-True ($clearCacheReady.ExitCode -eq 0 -and $clearCacheReady.Json.status -eq 'READY') "Launch -ClearCache should succeed: $($clearCacheReady.Output)"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $cacheUserDir 'temp'))) 'temp directory must be removed by -ClearCache.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $cacheUserDir 'cache'))) 'cache directory must be removed by -ClearCache.'
    Assert-True (Test-Path -LiteralPath (Join-Path $cacheUserDir 'settings/settings.json')) 'settings/settings.json must be preserved by -ClearCache.'
    Assert-True (Test-Path -LiteralPath (Join-Path $cacheUserDir 'mods/my_mod.zip')) 'mods/my_mod.zip must be preserved by -ClearCache.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $cacheUserDir 'current/temp'))) 'current/temp directory must be removed by -ClearCache.'
    Assert-True (Test-Path -LiteralPath (Join-Path $cacheUserDir 'current/settings/cloud.json')) 'current/settings/cloud.json must be preserved by -ClearCache.'

    $clearVerifyBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-BeamMcpUrl', $mock.Url, '-ClearCache', '-Json')
    Assert-True ($clearVerifyBlocked.ExitCode -eq 2 -and $clearVerifyBlocked.Json.status -eq 'BLOCKED') '-ClearCache in Verify mode must be BLOCKED.'

    $junctionTargetDir = Join-Path $testRoot 'junction-real-user-dir'
    $junctionUserDir = Join-Path $testRoot 'junction-link-user-dir'
    [IO.Directory]::CreateDirectory((Join-Path $junctionTargetDir 'temp')) | Out-Null
    Write-Utf8NoBomLf (Join-Path $junctionTargetDir 'temp/keep.tmp') 'keep'
    New-Item -ItemType Junction -Path $junctionUserDir -Target $junctionTargetDir | Out-Null
    $clearJunctionBlocked = Invoke-SessionScript $isolatedSessionScript @(
        '-Mode', 'Launch',
        '-LauncherDir', $launcherDir,
        '-LauncherExeName', 'mock-launcher.cmd',
        '-BeamNgUserPath', $junctionUserDir,
        '-ClearCache',
        '-Json'
    )
    Assert-True ($clearJunctionBlocked.ExitCode -eq 2 -and $clearJunctionBlocked.Json.status -eq 'BLOCKED') '-ClearCache through junction BeamNgUserPath must be BLOCKED.'
    Assert-True (Test-Path -LiteralPath (Join-Path $junctionTargetDir 'temp/keep.tmp')) 'Junction target temp file must remain untouched when -ClearCache is blocked.'

    # 10. CDP WebSocket AutoConnect flow (autoLogin -> GuestLogin -> connectToServer -> BeamMCP).
    $mock.State.isMPSession = $false
    $autoConnectCheckAst = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('Get-PropValue', 'Get-BoolPropValue', 'Get-ObjectPropertyValue', 'Read-SharedFileBytes', 'Read-ServerLogSlice', 'Invoke-McpHttpPost', 'Invoke-BeamMcpSession', 'Unwrap-McpEvalValue', 'Extract-ConsoleLogText', 'Get-BeamMcpSnapshot', 'Get-CdpMainTarget', 'Invoke-CdpJsEval', 'Invoke-CdpEngineLua', 'Invoke-AutoConnectFlow') }, $true)
    foreach ($fn in $autoConnectCheckAst) { . ([ScriptBlock]::Create($fn.Extent.Text)) }
    $autoConnRes = Invoke-AutoConnectFlow $mock.Url $mockCdp.Url '127.0.0.1:30814' 15 5 -UseGuestLogin -AutoLoginTimeoutSec 1
    Assert-True ($autoConnRes.ok -eq $true) "Expected CDP AutoConnect flow to succeed: $($autoConnRes | ConvertTo-Json -Compress)"
    Assert-True ($mockCdp.State.autoLoginCalls -ge 1 -and $mockCdp.State.guestLoginCalls -ge 1 -and $mockCdp.State.connectCalls -ge 1) 'Expected CDP WebSocket flow to invoke autoLogin, guest login, and connectToServer.'

    $badHostRes = Invoke-AutoConnectFlow $mock.Url $mockCdp.Url "127.0.0.1';evil:30814" 5 5
    Assert-True ($badHostRes.ok -eq $false -and $badHostRes.reason -match 'Invalid ServerAddress') 'Unsafe host string must be rejected before Lua interpolation.'

    # 11. Omitted JSON keys (BeamNG Lua jsonEncode omits nil keys) under StrictMode.
    $mock.State.isMPSession = $true
    $mock.State.omitUserPath = $true
    $mock.State.omitOverlayBuild = $false
    $omittedUserPathReady = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-BeamMcpUrl', $mock.Url, '-Json')
    Assert-True ($omittedUserPathReady.ExitCode -eq 0 -and $omittedUserPathReady.Json.status -eq 'READY') "Omitted user_path key must fall back cleanly: $($omittedUserPathReady.Output)"
    Assert-True ($omittedUserPathReady.Json.evidence.beamng_log.source -eq 'beammcp:console_logs(file)') 'Expected console_logs(file) fallback when user_path key is omitted.'

    $mock.State.omitOverlayBuild = $true
    $omittedOverlayBlocked = Invoke-SessionScript $isolatedSessionScript @('-Mode', 'Verify', '-ServerRoot', $serverRoot, '-ManifestPath', $manifestPath, '-BeamMcpUrl', $mock.Url, '-Json')
    Assert-True ($omittedOverlayBlocked.ExitCode -eq 2 -and $omittedOverlayBlocked.Json.status -eq 'BLOCKED') "Omitted overlay_build key must be BLOCKED: $($omittedOverlayBlocked.Output)"
    Assert-True (($omittedOverlayBlocked.Json.blockers -join ';') -match 'OVERLAY_BUILD is invalid or missing') "Expected exact OVERLAY_BUILD missing blocker, got: $($omittedOverlayBlocked.Json.blockers -join '; ')"
    $mock.State.omitUserPath = $false
    $mock.State.omitOverlayBuild = $false

    # 12. Server.log truncation and overwrite beyond previous file size (Read-ServerLogSlice).
    $rotLogPath = Join-Path $testRoot 'rotated-server.log'
    Write-Utf8NoBomLf $rotLogPath ("[OLD] " + ('x' * 200) + "`n")
    $rotBytes = Read-SharedFileBytes $rotLogPath
    $rotOffset = [long]$rotBytes.Length
    $rotHead = [Convert]::ToBase64String($rotBytes, 0, [Math]::Min(128, $rotBytes.Length))
    # Case A: truncated shorter than preOffset
    Write-Utf8NoBomLf $rotLogPath "[NEW] Loading BeamJoyServer (v3.0.0, build $serverBuild, overlay $overlayPrefix)`n"
    $sliceShorter = Read-ServerLogSlice $rotLogPath ([ref]$rotOffset) $rotHead
    Assert-True ($sliceShorter -match 'Loading BeamJoyServer' -and $rotOffset -eq 0) 'Truncated Server.log must reset offset to 0.'
    # Case B: overwritten larger than preOffset
    $rotOffset = [long]$rotBytes.Length
    Write-Utf8NoBomLf $rotLogPath ("[NEW-BIG] Loading BeamJoyServer (v3.0.0, build $serverBuild, overlay $overlayPrefix)`n" + ('y' * 300) + "`n")
    $sliceLarger = Read-ServerLogSlice $rotLogPath ([ref]$rotOffset) $rotHead
    Assert-True ($sliceLarger -match '\[NEW-BIG\] Loading BeamJoyServer' -and $rotOffset -eq 0) 'Overwritten larger Server.log must reset offset to 0 via header check.'

    Write-Output 'Session control regression checks passed: config fallback, manifest hashes, Server.log (ANSI/rotation), FileShare lock, Launcher.log discovery, StrictMode omitted keys, CDP Launch/WebSocket, and strict BeamMCP protocol.'
} finally {
    if ($null -ne $mockCdp) {
        $mockCdp.State.running = $false
        try { $mockCdp.Listener.Stop() } catch {}
        try { $mockCdp.PowerShell.EndInvoke($mockCdp.AsyncHandle) | Out-Null } catch {}
        try { $mockCdp.PowerShell.Dispose() } catch {}
    }
    if ($null -ne $mock) {
        $mock.State.running = $false
        try { $mock.Listener.Stop() } catch {}
        try { $mock.PowerShell.EndInvoke($mock.AsyncHandle) | Out-Null } catch {}
        try { $mock.PowerShell.Dispose() } catch {}
    }
    if (Test-Path -LiteralPath $testRoot) {
        for ($attempt = 0; $attempt -lt 5; $attempt++) {
            try {
                Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction Stop
                break
            } catch {
                if ($attempt -eq 4) { throw }
                Start-Sleep -Milliseconds 200
            }
        }
    }
}
$global:LASTEXITCODE = 0

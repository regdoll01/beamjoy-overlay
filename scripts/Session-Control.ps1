[CmdletBinding()]
param(
    [ValidateSet('Verify', 'Prepare', 'Launch', 'ServerOnly', 'Full')]
    [string] $Mode = 'Verify',

    [string] $ServerRoot,
    [string] $BackupRoot,
    [string] $ArtifactPath,
    [string] $ManifestPath,
    [string] $LauncherDir,
    [string] $LauncherExeName = 'BeamMP-Launcher.exe',
    [string] $ServerExeName = 'BeamMP-Server.exe',
    [string] $ServerAddress = '127.0.0.1:30814',
    [string] $BeamMcpUrl = 'http://127.0.0.1:23512/mcp',
    [string] $CdpUrl = 'http://127.0.0.1:8080/json',
    [string] $BeamNgLogPath,
    [string] $BeamNgUserPath,
    [string] $ServerLogPath,
    [string] $ConfigPath,
    [string] $Renderer,

    [switch] $SkipDeploy,
    [switch] $SkipMcp,
    [switch] $NoKillClient,
    [switch] $ClearCache,
    [switch] $WaitForMcp,
    [switch] $WaitForCdp,
    [switch] $GuestLogin,
    [switch] $CheckCef,
    [switch] $AutoConnect,
    [switch] $Json,

    [int] $ServerStartTimeoutSec = 30,
    [int] $CdpTimeoutSec = 60,
    [int] $McpTimeoutSec = 60,
    [int] $AutoConnectTimeoutSec = 30,
    [int] $HttpTimeoutSec = 10
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.Net.Http
Add-Type -AssemblyName System.Net.WebSockets

$script:TargetMap = [ordered]@{
    'client' = 'Resources/Client/BJ.zip'
    'server' = 'Resources/Server/BeamJoyServer'
    'hooks'  = 'Resources/Server/BeamJoyServerHooks'
}

function Get-FullNormalizedPath([string] $Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'Path must not be empty.'
    }
    return [IO.Path]::GetFullPath($Path).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
}

function Resolve-CommonRepoRoot([string] $WorktreeRoot) {
    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($null -ne $git) {
        try {
            $commonDir = (& $git.Source -C $WorktreeRoot rev-parse --git-common-dir 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($commonDir)) {
                $resolved = if ([IO.Path]::IsPathFullyQualified($commonDir)) {
                    [IO.Path]::GetFullPath($commonDir)
                } else {
                    [IO.Path]::GetFullPath((Join-Path $WorktreeRoot $commonDir))
                }
                return Split-Path -Parent $resolved
            }
        } catch {
            # Fallback to worktree root below.
        }
    }
    return $WorktreeRoot
}

function Read-LocalConfig([string] $WorktreeRoot, [string] $ExplicitConfigPath) {
    $candidates = [Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($ExplicitConfigPath)) {
        $fullExplicit = Get-FullNormalizedPath $ExplicitConfigPath
        if (-not (Test-Path -LiteralPath $fullExplicit -PathType Leaf)) {
            throw "Config file does not exist: $fullExplicit"
        }
        $candidates.Add($fullExplicit)
    } else {
        $commonRoot = Resolve-CommonRepoRoot $WorktreeRoot
        $candidates.Add((Join-Path $commonRoot '.project-local/test-server.json'))
        if (-not [string]::Equals($commonRoot, $WorktreeRoot, [StringComparison]::OrdinalIgnoreCase)) {
            $candidates.Add((Join-Path $WorktreeRoot '.project-local/test-server.json'))
        }
    }

    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            $raw = Get-Content -LiteralPath $candidate -Raw -Encoding UTF8
            $parsed = $raw | ConvertFrom-Json
            return [pscustomobject]@{
                found  = $true
                path   = $candidate
                values = $parsed
            }
        }
    }

    return [pscustomobject]@{
        found  = $false
        path   = $candidates[0]
        values = $null
    }
}

function Get-PropValue($Object, [string] $Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name) -and $null -ne $Object[$Name]) {
            return $Object[$Name]
        }
        return $Default
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop -and $null -ne $prop.Value) {
        return $prop.Value
    }
    return $Default
}

function Get-BoolPropValue($Object, [string] $Name, [bool] $Default = $false) {
    $val = Get-PropValue $Object $Name $null
    if ($null -eq $val) { return $Default }
    return [bool]$val
}

function Get-ObjectPropertyValue($Object, [string[]] $Names) {
    if ($null -eq $Object) { return $null }
    foreach ($name in $Names) {
        $val = Get-PropValue $Object $name $null
        if ($null -ne $val -and -not [string]::IsNullOrWhiteSpace([string]$val)) {
            return [string]$val
        }
    }
    return $null
}

function Resolve-Setting([bool] $WasBound, [string] $ExplicitValue, $ConfigValues, [string[]] $ConfigNames, [string] $DefaultValue = $null) {
    if ($WasBound) {
        return $ExplicitValue
    }
    $fromConfig = Get-ObjectPropertyValue $ConfigValues $ConfigNames
    if (-not [string]::IsNullOrWhiteSpace($fromConfig)) {
        return $fromConfig
    }
    return $DefaultValue
}

function Resolve-BoolSetting([bool] $WasBound, [bool] $ExplicitValue, $ConfigValues, [string[]] $ConfigNames, [bool] $DefaultValue = $false) {
    if ($WasBound) {
        return $ExplicitValue
    }
    if ($null -ne $ConfigValues) {
        foreach ($name in $ConfigNames) {
            $val = Get-PropValue $ConfigValues $name $null
            if ($null -ne $val) {
                if ($val -is [bool]) { return $val }
                $text = ([string]$val).Trim().ToLowerInvariant()
                if ($text -in @('true', '1', 'yes')) { return $true }
                if ($text -in @('false', '0', 'no')) { return $false }
                return [bool]$val
            }
        }
    }
    return $DefaultValue
}

function Resolve-RendererSetting([bool] $WasBound, [string] $ExplicitValue, $ConfigValues) {
    $raw = $null
    $hasValue = $false
    if ($WasBound) {
        $raw = $ExplicitValue
        $hasValue = $true
    } elseif ($null -ne $ConfigValues) {
        foreach ($name in @('Renderer', 'renderer', 'Gfx', 'gfx')) {
            $val = Get-PropValue $ConfigValues $name $null
            if ($null -ne $val) {
                $raw = [string]$val
                $hasValue = $true
                break
            }
        }
    }
    if (-not $hasValue) {
        return [ordered]@{ valid = $true; value = 'Vulkan'; raw = $null; error = $null }
    }
    $normalized = if ($null -eq $raw) { '' } else { $raw.Trim().ToLowerInvariant() }
    switch ($normalized) {
        'vk'     { return [ordered]@{ valid = $true; value = 'Vulkan'; raw = $raw; error = $null } }
        'vulkan' { return [ordered]@{ valid = $true; value = 'Vulkan'; raw = $raw; error = $null } }
        'dx11'   { return [ordered]@{ valid = $true; value = 'D3D11'; raw = $raw; error = $null } }
        'd3d11'  { return [ordered]@{ valid = $true; value = 'D3D11'; raw = $raw; error = $null } }
        default {
            return [ordered]@{
                valid = $false
                value = $null
                raw   = $raw
                error = "Invalid Renderer value '$raw'. Allowed values: vk, vulkan, dx11, d3d11."
            }
        }
    }
}

function Test-ReparsePointOrSymlink([string] $Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $false }
    $item = Get-Item -LiteralPath $Path -Force
    return (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) -or ($null -ne $item.PSObject.Properties['LinkType'] -and -not [string]::IsNullOrWhiteSpace([string]$item.LinkType))
}

function Clear-BeamNgCacheDirectories([string] $UserPath) {
    if ([string]::IsNullOrWhiteSpace($UserPath) -or -not (Test-Path -LiteralPath $UserPath -PathType Container)) {
        return [ordered]@{
            ok              = $false
            user_path       = $UserPath
            cleared_paths   = @()
            skipped_missing = @()
            error           = "BeamNG user path does not exist or is not a directory: '$UserPath'."
        }
    }
    $normUserPath = Get-FullNormalizedPath $UserPath
    $rootPath = [IO.Path]::GetPathRoot($normUserPath)
    $normRoot = if ([string]::IsNullOrWhiteSpace($rootPath)) { $null } else { $rootPath.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) }
    if ([string]::IsNullOrWhiteSpace($normUserPath) -or (-not [string]::IsNullOrWhiteSpace($normRoot) -and [string]::Equals($normUserPath, $normRoot, [StringComparison]::OrdinalIgnoreCase))) {
        return [ordered]@{
            ok              = $false
            user_path       = $normUserPath
            cleared_paths   = @()
            skipped_missing = @()
            error           = "Refusing to clear cache in drive root: '$normUserPath'."
        }
    }
    $probe = $normUserPath
    while (-not [string]::IsNullOrWhiteSpace($probe)) {
        if (-not [string]::IsNullOrWhiteSpace($normRoot) -and [string]::Equals($probe.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar), $normRoot, [StringComparison]::OrdinalIgnoreCase)) {
            break
        }
        if (Test-ReparsePointOrSymlink $probe) {
            return [ordered]@{
                ok              = $false
                user_path       = $normUserPath
                cleared_paths   = @()
                skipped_missing = @()
                error           = "Refusing to clear cache through reparse point / symlink / junction path: '$probe'."
            }
        }
        $parent = Split-Path -Parent $probe
        if ([string]::IsNullOrWhiteSpace($parent) -or [string]::Equals($parent, $probe, [StringComparison]::OrdinalIgnoreCase)) { break }
        $probe = $parent
    }

    $targetRoots = [Collections.Generic.List[string]]::new()
    $targetRoots.Add($normUserPath)
    $currentSubdir = Join-Path $normUserPath 'current'
    if (Test-Path -LiteralPath $currentSubdir -PathType Container) {
        if (Test-ReparsePointOrSymlink $currentSubdir) {
            return [ordered]@{
                ok              = $false
                user_path       = $normUserPath
                cleared_paths   = @()
                skipped_missing = @()
                error           = "Refusing to clear cache through reparse point / symlink / junction path: '$currentSubdir'."
            }
        }
        $targetRoots.Add($currentSubdir)
    }

    $clearedPaths = [Collections.Generic.List[string]]::new()
    $skippedMissing = [Collections.Generic.List[string]]::new()
    foreach ($rootDir in $targetRoots) {
        foreach ($subName in @('temp', 'cache')) {
            $targetPath = Join-Path $rootDir $subName
            if (Test-Path -LiteralPath $targetPath) {
                $item = Get-Item -LiteralPath $targetPath -Force
                if (Test-ReparsePointOrSymlink $targetPath) {
                    return [ordered]@{
                        ok              = $false
                        user_path       = $normUserPath
                        cleared_paths   = @($clearedPaths)
                        skipped_missing = @($skippedMissing)
                        error           = "Refusing to clear reparse point / symlink / junction directory: '$targetPath'."
                    }
                }
                if (-not $item.PSIsContainer) {
                    return [ordered]@{
                        ok              = $false
                        user_path       = $normUserPath
                        cleared_paths   = @($clearedPaths)
                        skipped_missing = @($skippedMissing)
                        error           = "Expected cache directory, found file: '$targetPath'."
                    }
                }
                Remove-Item -LiteralPath $targetPath -Recurse -Force
                $clearedPaths.Add($targetPath)
            } else {
                $skippedMissing.Add($targetPath)
            }
        }
    }

    return [ordered]@{
        ok              = $true
        user_path       = $normUserPath
        cleared_paths   = @($clearedPaths)
        skipped_missing = @($skippedMissing)
        error           = $null
    }
}

function Add-CheckResult([Collections.Generic.List[object]] $Checks, [string] $Name, [string] $Status, [string] $Detail, $Data = $null) {
    $Checks.Add([ordered]@{
        name   = $Name
        status = $Status
        detail = $Detail
        data   = $Data
    })
}

function Add-Blocker([Collections.Generic.List[string]] $Blockers, [string] $Reason) {
    if (-not [string]::IsNullOrWhiteSpace($Reason) -and -not $Blockers.Contains($Reason)) {
        $Blockers.Add($Reason)
    }
}

function Read-CanonicalOverlayMarker([byte[]] $Bytes, [string] $Label) {
    if ($null -eq $Bytes -or $Bytes.Length -ne 65 -or $Bytes[64] -ne 10) {
        throw "$Label overlaybuild marker must be exactly 64 lowercase hex bytes followed by LF."
    }
    for ($i = 0; $i -lt 64; $i++) {
        $b = $Bytes[$i]
        if (-not (($b -ge 48 -and $b -le 57) -or ($b -ge 97 -and $b -le 102))) {
            throw "$Label overlaybuild marker must be exactly 64 lowercase hex bytes followed by LF."
        }
    }
    return [Text.Encoding]::ASCII.GetString($Bytes, 0, 64)
}

function Get-ZipEntryRawBytes([string] $ZipPath, [string] $EntryName) {
    $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $entry = $zip.GetEntry($EntryName)
        if ($null -eq $entry) {
            throw "Required entry missing in $($ZipPath): $EntryName"
        }
        $stream = $entry.Open()
        $memory = [IO.MemoryStream]::new()
        try {
            $stream.CopyTo($memory)
            return ,$memory.ToArray()
        } finally {
            $memory.Dispose()
            $stream.Dispose()
        }
    } finally {
        $zip.Dispose()
    }
}

function Get-RelativeFileHashMap([string] $RootDir, [string] $Prefix) {
    $map = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $normalizedRoot = Get-FullNormalizedPath $RootDir
    if (-not (Test-Path -LiteralPath $normalizedRoot -PathType Container)) {
        throw "Required directory does not exist: $normalizedRoot"
    }
    $rootItem = Get-Item -LiteralPath $normalizedRoot -Force
    if (($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Reparse point is not allowed: $normalizedRoot"
    }
    foreach ($file in Get-ChildItem -LiteralPath $normalizedRoot -File -Recurse -Force | Sort-Object FullName) {
        if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Reparse point is not allowed: $($file.FullName)"
        }
        $rel = $file.FullName.Substring($normalizedRoot.Length).TrimStart('\', '/') -replace '\\', '/'
        $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $map.Add("$Prefix$rel", $hash)
    }
    return ,$map
}

function Read-VerifiedManifest([string] $Path) {
    $full = Get-FullNormalizedPath $Path
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        throw "Manifest file does not exist: $full"
    }
    $manifest = Get-Content -LiteralPath $full -Raw -Encoding UTF8 | ConvertFrom-Json
    if ((Get-PropValue $manifest 'schema_version') -ne 1) {
        throw 'Manifest schema_version must be 1.'
    }
    $overlaySha = [string](Get-PropValue $manifest 'overlay_content_sha256' '')
    if ($overlaySha -cnotmatch '^[0-9a-f]{64}$') {
        throw 'Manifest overlay_content_sha256 must be 64 lowercase hex characters.'
    }
    $buildVersions = Get-PropValue $manifest 'buildversions'
    $clientBuildVer = [string](Get-PropValue $buildVersions 'client' '')
    $serverBuildVer = [string](Get-PropValue $buildVersions 'server' '')
    if ($clientBuildVer -notmatch '^\d+$' -or $serverBuildVer -notmatch '^\d+$') {
        throw 'Manifest buildversions.client and buildversions.server must be numeric.'
    }
    if ($null -eq (Get-PropValue $manifest 'package_files')) {
        throw 'Manifest package_files is missing.'
    }
    return $manifest
}

function Compare-TreeHashesAgainstManifest($ActualMap, $ExpectedMap, [string] $ComponentLabel, [Collections.Generic.List[string]] $Errors) {
    foreach ($key in $ExpectedMap.Keys) {
        if (-not $ActualMap.ContainsKey($key)) {
            $Errors.Add("$ComponentLabel missing installed file: $key")
            continue
        }
        if (-not [string]::Equals($ActualMap[$key], $ExpectedMap[$key], [StringComparison]::Ordinal)) {
            $Errors.Add("$ComponentLabel SHA-256 mismatch: $key")
        }
    }
    foreach ($key in $ActualMap.Keys) {
        if (-not $ExpectedMap.ContainsKey($key)) {
            $Errors.Add("$ComponentLabel unexpected extra file on disk: $key")
        }
    }
}

function Test-InstalledDiskOverlay([string] $Root, $Manifest = $null) {
    $errors = [Collections.Generic.List[string]]::new()
    $normalizedRoot = Get-FullNormalizedPath $Root
    $clientZip = Join-Path $normalizedRoot ($script:TargetMap['client'] -replace '/', '\')
    $serverDir = Join-Path $normalizedRoot ($script:TargetMap['server'] -replace '/', '\')
    $hooksDir = Join-Path $normalizedRoot ($script:TargetMap['hooks'] -replace '/', '\')

    $clientOverlay = $null
    $serverOverlay = $null
    $clientBuild = $null
    $serverBuild = $null
    $filesChecked = 0

    if (-not (Test-Path -LiteralPath $clientZip -PathType Leaf)) {
        $errors.Add("Missing installed client archive: $clientZip")
    } else {
        $filesChecked += 1
        try {
            $clientMarkerBytes = Get-ZipEntryRawBytes $clientZip 'lua/ge/extensions/beamjoy/overlaybuild'
            $clientOverlay = Read-CanonicalOverlayMarker $clientMarkerBytes 'Client'
            $clientBuildBytes = Get-ZipEntryRawBytes $clientZip 'lua/ge/extensions/beamjoy/buildversion'
            $clientBuild = [Text.Encoding]::UTF8.GetString($clientBuildBytes).Trim()
        } catch {
            $errors.Add("Client BJ.zip validation failed: $($_.Exception.Message)")
        }
        if ($null -ne $Manifest) {
            $pkgFiles = Get-PropValue $Manifest 'package_files'
            $expectedClientHash = [string](Get-PropValue $pkgFiles 'Client/BJ.zip' '')
            if ([string]::IsNullOrWhiteSpace($expectedClientHash)) {
                $errors.Add('Manifest does not contain Client/BJ.zip hash.')
            } else {
                $actualClientHash = (Get-FileHash -LiteralPath $clientZip -Algorithm SHA256).Hash.ToLowerInvariant()
                if (-not [string]::Equals($actualClientHash, $expectedClientHash, [StringComparison]::Ordinal)) {
                    $errors.Add('Installed Client/BJ.zip SHA-256 does not match manifest.')
                }
            }
        }
    }

    $serverMarkerPath = Join-Path $serverDir 'overlaybuild'
    $serverBuildPath = Join-Path $serverDir 'buildversion'
    if (-not (Test-Path -LiteralPath $serverDir -PathType Container)) {
        $errors.Add("Missing installed server directory: $serverDir")
    } else {
        if (-not (Test-Path -LiteralPath $serverMarkerPath -PathType Leaf)) {
            $errors.Add("Missing server overlaybuild marker: $serverMarkerPath")
        } else {
            try {
                $serverOverlay = Read-CanonicalOverlayMarker ([IO.File]::ReadAllBytes($serverMarkerPath)) 'Server'
            } catch {
                $errors.Add("Server overlaybuild validation failed: $($_.Exception.Message)")
            }
        }
        if (-not (Test-Path -LiteralPath $serverBuildPath -PathType Leaf)) {
            $errors.Add("Missing server buildversion: $serverBuildPath")
        } else {
            $serverBuild = (Get-Content -LiteralPath $serverBuildPath -Raw -Encoding UTF8).Trim()
        }
    }

    if (-not (Test-Path -LiteralPath $hooksDir -PathType Container)) {
        $errors.Add("Missing installed BeamJoyServerHooks directory: $hooksDir")
    }

    if ($null -ne $Manifest) {
        $expectedServer = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        $expectedHooks = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        $pkgFiles = Get-PropValue $Manifest 'package_files'
        if ($null -ne $pkgFiles) {
            foreach ($prop in $pkgFiles.PSObject.Properties) {
                $name = [string]$prop.Name
                $hash = [string]$prop.Value
                if ($name.StartsWith('Server/BeamJoyServer/', [StringComparison]::Ordinal)) {
                    $expectedServer.Add($name, $hash)
                } elseif ($name.StartsWith('Server/BeamJoyServerHooks/', [StringComparison]::Ordinal)) {
                    $expectedHooks.Add($name, $hash)
                }
            }
        }

        if (Test-Path -LiteralPath $serverDir -PathType Container) {
            try {
                $actualServer = Get-RelativeFileHashMap $serverDir 'Server/BeamJoyServer/'
                $filesChecked += $actualServer.Count
                Compare-TreeHashesAgainstManifest $actualServer $expectedServer 'BeamJoyServer' $errors
            } catch {
                $errors.Add("BeamJoyServer scan failed: $($_.Exception.Message)")
            }
        }
        if (Test-Path -LiteralPath $hooksDir -PathType Container) {
            try {
                $actualHooks = Get-RelativeFileHashMap $hooksDir 'Server/BeamJoyServerHooks/'
                $filesChecked += $actualHooks.Count
                Compare-TreeHashesAgainstManifest $actualHooks $expectedHooks 'BeamJoyServerHooks' $errors
            } catch {
                $errors.Add("BeamJoyServerHooks scan failed: $($_.Exception.Message)")
            }
        }

        $expectedOverlay = [string](Get-PropValue $Manifest 'overlay_content_sha256' '')
        $buildVersions = Get-PropValue $Manifest 'buildversions'
        $expectedClientVer = [string](Get-PropValue $buildVersions 'client' '')
        $expectedServerVer = [string](Get-PropValue $buildVersions 'server' '')
        if ($null -ne $clientOverlay -and -not [string]::Equals($clientOverlay, $expectedOverlay, [StringComparison]::Ordinal)) {
            $errors.Add("Client overlaybuild ($clientOverlay) does not match manifest ($expectedOverlay).")
        }
        if ($null -ne $serverOverlay -and -not [string]::Equals($serverOverlay, $expectedOverlay, [StringComparison]::Ordinal)) {
            $errors.Add("Server overlaybuild ($serverOverlay) does not match manifest ($expectedOverlay).")
        }
        if ($null -ne $clientBuild -and $clientBuild -ne $expectedClientVer) {
            $errors.Add("Client buildversion ($clientBuild) does not match manifest ($expectedClientVer).")
        }
        if ($null -ne $serverBuild -and $serverBuild -ne $expectedServerVer) {
            $errors.Add("Server buildversion ($serverBuild) does not match manifest ($expectedServerVer).")
        }
    } elseif ($null -ne $clientOverlay -and $null -ne $serverOverlay -and -not [string]::Equals($clientOverlay, $serverOverlay, [StringComparison]::Ordinal)) {
        $errors.Add("Installed client overlaybuild ($clientOverlay) does not match server overlaybuild ($serverOverlay).")
    }

    return [ordered]@{
        ok             = ($errors.Count -eq 0)
        errors         = @($errors)
        client_overlay = $clientOverlay
        server_overlay = $serverOverlay
        client_build   = $clientBuild
        server_build   = $serverBuild
        files_checked  = $filesChecked
    }
}

function Remove-AnsiSequences([string] $Text) {
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    return [regex]::Replace($Text, '\x1b\[[0-9;]*[A-Za-z]', '')
}

function Inspect-ServerLogText([string] $Text, [string] $ExpectedOverlay = $null, [string] $ExpectedBuild = $null) {
    $errors = [Collections.Generic.List[string]]::new()
    $cleanText = Remove-AnsiSequences $Text
    if ([string]::IsNullOrWhiteSpace($cleanText)) {
        $errors.Add('Server.log is empty.')
        return [ordered]@{ ok = $false; errors = @($errors) }
    }

    $loadingMatches = [regex]::Matches($cleanText, 'Loading BeamJoyServer\b[^\r\n]*')
    if ($loadingMatches.Count -eq 0) {
        $errors.Add('No "Loading BeamJoyServer" session marker found in Server.log.')
        return [ordered]@{ ok = $false; errors = @($errors) }
    }

    $lastLoading = $loadingMatches[$loadingMatches.Count - 1]
    $sessionSlice = $cleanText.Substring($lastLoading.Index)

    if ($lastLoading.Value -match '\boverlay\s+unknown\b') {
        $errors.Add('Server.log latest session reports "overlay unknown" on load start.')
    }
    if ($sessionSlice -match 'BeamJoyServerHooks plugin not found') {
        $errors.Add('Server.log latest session reports "BeamJoyServerHooks plugin not found".')
    }

    $loadedMatches = [regex]::Matches($sessionSlice, 'BeamJoyServer loaded \(v([^,]+),\s*build\s+(\d+),\s*overlay\s+(?:v[0-9]+\.[0-9]+\.[0-9]+\s+)?([^\)\s]+)\)')
    if ($loadedMatches.Count -eq 0) {
        $errors.Add('Latest Server.log session has no "BeamJoyServer loaded (...)" line.')
        return [ordered]@{
            ok           = $false
            errors       = @($errors)
            loading_line = $lastLoading.Value.Trim()
        }
    }

    $loaded = $loadedMatches[$loadedMatches.Count - 1]
    $version = $loaded.Groups[1].Value.Trim()
    $build = $loaded.Groups[2].Value.Trim()
    $overlayToken = $loaded.Groups[3].Value.Trim()

    if ($overlayToken -eq 'unknown' -or $overlayToken -cnotmatch '^[0-9a-f]{12}$') {
        $errors.Add("Server.log latest session has invalid overlay marker: '$overlayToken'.")
    } elseif (-not [string]::IsNullOrWhiteSpace($ExpectedOverlay)) {
        $expectedPrefix = $ExpectedOverlay.Substring(0, 12)
        if (-not [string]::Equals($overlayToken, $expectedPrefix, [StringComparison]::Ordinal)) {
            $errors.Add("Server.log overlay marker '$overlayToken' does not match expected '$expectedPrefix'.")
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ExpectedBuild) -and $build -ne $ExpectedBuild) {
        $errors.Add("Server.log build '$build' does not match expected '$ExpectedBuild'.")
    }

    return [ordered]@{
        ok            = ($errors.Count -eq 0)
        errors        = @($errors)
        version       = $version
        build         = $build
        overlay_short = $overlayToken
        loading_line  = $lastLoading.Value.Trim()
        loaded_line   = $loaded.Value.Trim()
    }
}

function Read-SharedFileBytes([string] $Path) {
    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $memory = [IO.MemoryStream]::new()
        try {
            $stream.CopyTo($memory)
            return ,$memory.ToArray()
        } finally {
            $memory.Dispose()
        }
    } finally {
        $stream.Dispose()
    }
}

function Read-SharedFileUtf8([string] $Path) {
    $bytes = Read-SharedFileBytes $Path
    return [Text.Encoding]::UTF8.GetString($bytes)
}

function Resolve-UserPathFromLauncherLog([string] $LauncherDirectory) {
    if ([string]::IsNullOrWhiteSpace($LauncherDirectory)) { return $null }
    $launcherLog = Join-Path (Get-FullNormalizedPath $LauncherDirectory) 'Launcher.log'
    if (-not (Test-Path -LiteralPath $launcherLog -PathType Leaf)) { return $null }
    $logText = Remove-AnsiSequences (Read-SharedFileUtf8 $launcherLog)
    $matches = [regex]::Matches($logText, '(?m)\[INFO\]\s*Game user path:\s*([^\r\n]+)')
    if ($matches.Count -eq 0) { return $null }
    $rawPath = $matches[$matches.Count - 1].Groups[1].Value.Trim()
    if ([string]::IsNullOrWhiteSpace($rawPath)) { return $null }
    return $rawPath
}

function Resolve-BeamNgLogSource([string] $ExplicitLogPath, $McpSnapshot, [string] $LauncherDirectory = $null) {
    if (-not [string]::IsNullOrWhiteSpace($ExplicitLogPath)) {
        if (-not (Test-Path -LiteralPath $ExplicitLogPath -PathType Leaf)) {
            return [pscustomobject]@{ found = $false; missing_explicit = $true; text = $null; source = $ExplicitLogPath }
        }
        return [pscustomobject]@{
            found            = $true
            missing_explicit = $false
            text             = (Read-SharedFileUtf8 $ExplicitLogPath)
            source           = $ExplicitLogPath
        }
    }
    $mcpLua = Get-PropValue $McpSnapshot 'lua'
    $mcpUserPath = [string](Get-PropValue $mcpLua 'user_path' '')
    if (-not [string]::IsNullOrWhiteSpace($mcpUserPath)) {
        $candidate = Join-Path $mcpUserPath 'beamng.log'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return [pscustomobject]@{
                found            = $true
                missing_explicit = $false
                text             = (Read-SharedFileUtf8 $candidate)
                source           = $candidate
            }
        }
    }
    $launcherUserPath = Resolve-UserPathFromLauncherLog $LauncherDirectory
    if (-not [string]::IsNullOrWhiteSpace($launcherUserPath)) {
        $candidate = Join-Path $launcherUserPath 'beamng.log'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return [pscustomobject]@{
                found            = $true
                missing_explicit = $false
                text             = (Read-SharedFileUtf8 $candidate)
                source           = $candidate
            }
        }
    }
    $mcpConsoleLogs = [string](Get-PropValue $McpSnapshot 'console_logs' '')
    if (-not [string]::IsNullOrWhiteSpace($mcpConsoleLogs)) {
        return [pscustomobject]@{
            found            = $true
            missing_explicit = $false
            text             = $mcpConsoleLogs
            source           = 'beammcp:console_logs(file)'
        }
    }
    return [pscustomobject]@{ found = $false; missing_explicit = $false; text = $null; source = $null }
}

function Inspect-BeamNgLogText([string] $Text, [string] $ExpectedOverlay = $null, [string] $ExpectedBuild = $null, [bool] $RequireClientLoaded = $true, [string] $ExpectedRenderer = 'Vulkan') {
    $errors = [Collections.Generic.List[string]]::new()
    if ([string]::IsNullOrWhiteSpace($Text)) {
        $errors.Add('beamng.log content is empty.')
        return [ordered]@{ ok = $false; errors = @($errors); expected_renderer = $ExpectedRenderer }
    }

    $vulkanDeviceDetected = ($Text -match '(?im)\bGFXVulkanDevice\b|\bFound vulkan device\b|\bgfx\.vk\b|\bgfx:Vulkan\b|Attempting to create GFX device.*\(Vulkan\)')
    $d3d11DeviceDetected = ($Text -match '(?im)\bGFXD3D11Device\b|\bD3D11\b')
    $vkArgDetected = ($Text -match '(?im)(?:^|\s)-gfx\s+vk(?:\s|$)')

    if ($vulkanDeviceDetected -and $d3d11DeviceDetected) {
        $renderer = 'ambiguous'
        $errors.Add('beamng.log contains both Vulkan (GFXVulkanDevice) and D3D11 device markers.')
    } elseif ($vulkanDeviceDetected) {
        $renderer = 'Vulkan'
    } elseif ($d3d11DeviceDetected) {
        $renderer = 'D3D11'
    } else {
        $renderer = 'unknown'
    }

    if ($ExpectedRenderer -eq 'Vulkan') {
        if (-not ($vulkanDeviceDetected -and -not $d3d11DeviceDetected)) {
            if ($d3d11DeviceDetected -and -not $vulkanDeviceDetected) {
                $errors.Add('beamng.log indicates D3D11 renderer (expected Vulkan; silent fallback is not allowed).')
            } elseif (-not $vulkanDeviceDetected -and $vkArgDetected) {
                $errors.Add('beamng.log contains -gfx vk argument without GFXVulkanDevice confirmation.')
            } elseif (-not $vulkanDeviceDetected) {
                $errors.Add('beamng.log does not confirm Vulkan renderer (GFXVulkanDevice not found).')
            }
        }
    } elseif ($ExpectedRenderer -eq 'D3D11') {
        if (-not ($d3d11DeviceDetected -and -not $vulkanDeviceDetected -and -not $vkArgDetected)) {
            if ($vulkanDeviceDetected -and -not $d3d11DeviceDetected) {
                $errors.Add('beamng.log indicates Vulkan renderer (expected D3D11).')
            } elseif ($vkArgDetected) {
                $errors.Add('beamng.log contains -gfx vk launch argument (expected D3D11).')
            } elseif (-not $d3d11DeviceDetected) {
                $errors.Add('beamng.log does not confirm D3D11 renderer.')
            }
        }
    }

    $loadedMatches = [regex]::Matches($Text, 'BeamJoyClient loaded \(v([^,]+),\s*build\s+(\d+),\s*overlay\s+(?:v[0-9]+\.[0-9]+\.[0-9]+\s+)?([^\)\s]+)\)')
    $version = $null
    $build = $null
    $overlayToken = $null
    $loadedLine = $null

    if ($loadedMatches.Count -eq 0) {
        if ($RequireClientLoaded) {
            $errors.Add('No "BeamJoyClient loaded (...)" line found in beamng.log.')
        }
    } else {
        $loaded = $loadedMatches[$loadedMatches.Count - 1]
        $version = $loaded.Groups[1].Value.Trim()
        $build = $loaded.Groups[2].Value.Trim()
        $overlayToken = $loaded.Groups[3].Value.Trim()
        $loadedLine = $loaded.Value.Trim()

        if ($overlayToken -eq 'unknown' -or $overlayToken -cnotmatch '^[0-9a-f]{12}$') {
            $errors.Add("beamng.log latest BeamJoyClient entry has invalid overlay marker: '$overlayToken'.")
        } elseif (-not [string]::IsNullOrWhiteSpace($ExpectedOverlay)) {
            $expectedPrefix = $ExpectedOverlay.Substring(0, 12)
            if (-not [string]::Equals($overlayToken, $expectedPrefix, [StringComparison]::Ordinal)) {
                $errors.Add("beamng.log overlay marker '$overlayToken' does not match expected '$expectedPrefix'.")
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($ExpectedBuild) -and $build -ne $ExpectedBuild) {
            $errors.Add("beamng.log client build '$build' does not match expected '$ExpectedBuild'.")
        }
    }

    return [ordered]@{
        ok                = ($errors.Count -eq 0)
        errors            = @($errors)
        expected_renderer = $ExpectedRenderer
        renderer          = $renderer
        d3d11_detected    = $d3d11DeviceDetected
        vulkan_detected   = $vulkanDeviceDetected
        vk_arg_detected   = $vkArgDetected
        version           = $version
        build             = $build
        overlay_short     = $overlayToken
        loaded_line       = $loadedLine
    }
}

function Invoke-McpHttpPost([System.Net.Http.HttpClient] $Client, [string] $Url, [string] $JsonBody) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($JsonBody)
    $content = [System.Net.Http.ByteArrayContent]::new($bytes)
    $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::new('application/json')
    $content.Headers.ContentLength = $bytes.Length
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $Url)
    $request.Headers.Accept.Add([System.Net.Http.Headers.MediaTypeWithQualityHeaderValue]::new('application/json'))
    $request.Content = $content
    try {
        $response = $Client.SendAsync($request).GetAwaiter().GetResult()
        try {
            $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            return [pscustomobject]@{
                status_code = [int]$response.StatusCode
                body        = $body
            }
        } finally {
            $response.Dispose()
        }
    } finally {
        $request.Dispose()
        $content.Dispose()
    }
}

function Invoke-BeamMcpSession([string] $Url, [int] $TimeoutSec, [scriptblock] $Callback) {
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
    try {
        $initReq = @{
            jsonrpc = '2.0'
            id      = 1
            method  = 'initialize'
            params  = @{
                protocolVersion = '2024-11-05'
                capabilities    = @{}
                clientInfo      = @{
                    name    = 'beamjoy-session-control'
                    version = '1.0.0'
                }
            }
        } | ConvertTo-Json -Compress -Depth 6
        $initResp = Invoke-McpHttpPost $client $Url $initReq
        if ($initResp.status_code -ne 200) {
            throw "BeamMCP initialize returned HTTP $($initResp.status_code): $($initResp.body)"
        }
        $initParsed = $initResp.body | ConvertFrom-Json
        if ($null -ne $initParsed.PSObject.Properties['error'] -and $null -ne $initParsed.error) {
            throw "BeamMCP initialize error: $($initParsed.error | ConvertTo-Json -Compress)"
        }

        $notifReq = @{
            jsonrpc = '2.0'
            method  = 'notifications/initialized'
        } | ConvertTo-Json -Compress
        $notifResp = Invoke-McpHttpPost $client $Url $notifReq
        if ($notifResp.status_code -notin @(200, 202, 204)) {
            throw "BeamMCP notifications/initialized returned HTTP $($notifResp.status_code): $($notifResp.body)"
        }

        $nextId = 2
        $callTool = {
            param([string] $ToolName, $Arguments = @{})
            $callId = $nextId
            $nextId++
            $payload = @{
                jsonrpc = '2.0'
                id      = $callId
                method  = 'tools/call'
                params  = @{
                    name      = $ToolName
                    arguments = $Arguments
                }
            } | ConvertTo-Json -Compress -Depth 10
            $resp = Invoke-McpHttpPost $client $Url $payload
            if ($resp.status_code -ne 200) {
                throw "BeamMCP tools/call '$ToolName' returned HTTP $($resp.status_code): $($resp.body)"
            }
            $rpc = $resp.body | ConvertFrom-Json
            if ($null -ne $rpc.PSObject.Properties['error'] -and $null -ne $rpc.error) {
                throw "BeamMCP tools/call '$ToolName' RPC error: $($rpc.error | ConvertTo-Json -Compress)"
            }
            $resultObj = Get-PropValue $rpc 'result'
            $isError = Get-BoolPropValue $resultObj 'isError' $false
            $rawText = ''
            $contentItems = Get-PropValue $resultObj 'content'
            if ($null -ne $contentItems -and @($contentItems).Count -gt 0) {
                $rawText = [string](Get-PropValue (@($contentItems)[0]) 'text' '')
            }
            $parsedText = $null
            if (-not [string]::IsNullOrWhiteSpace($rawText)) {
                try { $parsedText = $rawText | ConvertFrom-Json }
                catch { $parsedText = $rawText }
            }
            if ($isError) {
                throw "BeamMCP tool '$ToolName' failed: $rawText"
            }
            return [pscustomobject]@{
                raw    = $rawText
                parsed = $parsedText
            }
        }

        return & $Callback $callTool
    } finally {
        $client.Dispose()
        $handler.Dispose()
    }
}

function Unwrap-McpEvalValue($Parsed) {
    if ($null -eq $Parsed) { return $null }
    if ($Parsed -is [string]) {
        $trimmed = $Parsed.Trim()
        if ($trimmed.StartsWith('{') -or $trimmed.StartsWith('[')) {
            try { return ($trimmed | ConvertFrom-Json) } catch { return $Parsed }
        }
        return $Parsed
    }
    if ($null -ne $Parsed.PSObject.Properties['error'] -and -not [string]::IsNullOrWhiteSpace([string]$Parsed.error)) {
        throw "Eval error: $($Parsed.error)"
    }
    if ($null -ne $Parsed.PSObject.Properties['success'] -and $Parsed.success -eq $false) {
        $msg = Get-ObjectPropertyValue $Parsed @('message', 'error', 'detail')
        throw "Eval reported failure: $msg"
    }
    foreach ($wrapperKey in @('result', 'value', 'data')) {
        $prop = $Parsed.PSObject.Properties[$wrapperKey]
        if ($null -ne $prop -and $null -ne $prop.Value) {
            if ($prop.Value -is [string]) {
                $inner = $prop.Value.Trim()
                if ($inner.StartsWith('{') -or $inner.StartsWith('[')) {
                    try { return ($inner | ConvertFrom-Json) } catch { return $prop.Value }
                }
            }
            return $prop.Value
        }
    }
    return $Parsed
}

function Extract-ConsoleLogText($Parsed) {
    $unwrapped = Unwrap-McpEvalValue $Parsed
    if ($null -eq $unwrapped) { return '' }
    if ($unwrapped -is [string]) { return $unwrapped }
    if ($unwrapped -is [System.Array]) {
        return (($unwrapped | ForEach-Object { if ($_ -is [string]) { $_ } else { ($_ | ConvertTo-Json -Compress) } }) -join "`n")
    }
    foreach ($key in @('content', 'text', 'log', 'logs', 'lines')) {
        $prop = $unwrapped.PSObject.Properties[$key]
        if ($null -ne $prop -and $null -ne $prop.Value) {
            if ($prop.Value -is [System.Array]) {
                return (($prop.Value | ForEach-Object { [string]$_ }) -join "`n")
            }
            return [string]$prop.Value
        }
    }
    return ($unwrapped | ConvertTo-Json -Compress)
}

function Get-BeamMcpSnapshot([string] $Url, [int] $TimeoutSec, [switch] $QueryCef, [switch] $QueryConsoleLogs) {
    $luaCode = @'
local bm = beamjoy_main or (extensions and extensions.beamjoy_main)
local connected = (MPGameNetwork and MPGameNetwork.launcherConnected and MPGameNetwork.launcherConnected()) or false
local mp = (MPCoreNetwork and MPCoreNetwork.isMPSession and MPCoreNetwork.isMPSession()) or false
local userPath = (FS and FS.getUserPath and FS:getUserPath()) or ""
return jsonEncode({
  has_beamjoy_main = bm ~= nil,
  version = bm and tostring(bm.VERSION or "") or "",
  build = bm and tonumber(bm.BUILD) or 0,
  overlay_build = bm and tostring(bm.OVERLAY_BUILD or "") or "",
  world_ready = (bm and bm.world_ready) and true or false,
  client_ready = (bm and bm.client_ready) and true or false,
  launcher_connected = connected and true or false,
  is_mp_session = mp and true or false,
  user_path = userPath
})
'@

    return Invoke-BeamMcpSession $Url $TimeoutSec {
        param($CallTool)
        $gameStateRes = & $CallTool 'get_game_state' @{}
        $luaRes = & $CallTool 'lua_eval' @{ code = $luaCode }
        $luaData = Unwrap-McpEvalValue $luaRes.parsed

        $cefResult = [ordered]@{
            checked   = [bool]$QueryCef
            available = $null
            data      = $null
            error     = $null
        }
        if ($QueryCef) {
            try {
                $cefRes = & $CallTool 'cef_eval' @{ code = 'JSON.stringify({ href: window.location.href, readyState: document.readyState })' }
                $cefResult.available = $true
                $cefResult.data = Unwrap-McpEvalValue $cefRes.parsed
            } catch {
                $cefResult.available = $false
                $cefResult.error = $_.Exception.Message
            }
        }

        $consoleText = $null
        if ($QueryConsoleLogs) {
            try {
                $logsRes = & $CallTool 'console_logs' @{ source = 'file' }
                $consoleText = Extract-ConsoleLogText $logsRes.parsed
            } catch {
                $consoleText = $null
            }
        }

        return [ordered]@{
            game_state   = Unwrap-McpEvalValue $gameStateRes.parsed
            lua          = $luaData
            cef          = $cefResult
            console_logs = $consoleText
        }
    }
}

function Get-MatchingExecutableProcesses([string] $ImageNamePattern, [string] $RequiredDirectory = $null) {
    $processes = @(Get-CimInstance -ClassName Win32_Process -Filter "Name LIKE '$ImageNamePattern'" -ErrorAction Stop)
    $matched = [Collections.Generic.List[object]]::new()
    $normalizedDir = if ([string]::IsNullOrWhiteSpace($RequiredDirectory)) { $null } else { Get-FullNormalizedPath $RequiredDirectory }
    foreach ($proc in $processes) {
        if ($null -eq $normalizedDir) {
            $matched.Add($proc)
            continue
        }
        if ([string]::IsNullOrWhiteSpace($proc.ExecutablePath)) {
            throw "Process $($proc.Name) (PID $($proc.ProcessId)) is running without an accessible ExecutablePath."
        }
        $exe = [IO.Path]::GetFullPath($proc.ExecutablePath)
        if ($exe.StartsWith($normalizedDir + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or
            $exe.Equals($normalizedDir, [StringComparison]::OrdinalIgnoreCase)) {
            $matched.Add($proc)
        }
    }
    return @($matched)
}

function Stop-MatchingExecutableProcesses([string] $ImageNamePattern, [string] $RequiredDirectory = $null, [int] $TimeoutSec = 10) {
    $targets = @(Get-MatchingExecutableProcesses $ImageNamePattern $RequiredDirectory)
    if ($targets.Count -eq 0) {
        return 0
    }
    foreach ($proc in $targets) {
        Stop-Process -Id ([int]$proc.ProcessId) -Force -ErrorAction SilentlyContinue
    }
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    while ([DateTime]::UtcNow -lt $deadline) {
        $remaining = @(Get-MatchingExecutableProcesses $ImageNamePattern $RequiredDirectory)
        if ($remaining.Count -eq 0) {
            return $targets.Count
        }
        Start-Sleep -Milliseconds 200
    }
    throw "Timed out waiting for processes matching '$ImageNamePattern' to exit."
}

function Invoke-DeployStep([string] $RepoRoot, [string] $Root, [string] $Backups, [string] $Artifact, [string] $Manifest) {
    $deployScript = Join-Path $RepoRoot 'scripts/Deploy-Overlay.ps1'
    if (-not (Test-Path -LiteralPath $deployScript -PathType Leaf)) {
        throw "Deploy script not found: $deployScript"
    }
    $pwshExe = Join-Path $PSHOME 'pwsh.exe'
    if (-not (Test-Path -LiteralPath $pwshExe -PathType Leaf)) {
        $pwshExe = (Get-Command pwsh -ErrorAction Stop).Source
    }

    $baseArgs = @(
        '-NoProfile', '-File', $deployScript,
        '-Action', 'Install',
        '-ServerRoot', $Root,
        '-BackupRoot', $Backups,
        '-ArtifactPath', $Artifact,
        '-ManifestPath', $Manifest
    )

    $dryOutput = & $pwshExe @baseArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Deploy-Overlay.ps1 dry-run failed: $($dryOutput | Out-String)"
    }

    $stoppedCount = Stop-MatchingExecutableProcesses $ServerExeName $Root
    $applyArgs = $baseArgs + @('-Apply', '-ConfirmServerStopped')
    $applyOutput = & $pwshExe @applyArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Deploy-Overlay.ps1 apply failed: $($applyOutput | Out-String)"
    }

    return [ordered]@{
        stopped_before_apply = $stoppedCount
        dry_run_output       = ($dryOutput | Out-String).Trim()
        apply_output         = ($applyOutput | Out-String).Trim()
    }
}

function Read-ServerLogSlice([string] $LogPath, [ref] $PreOffsetRef, [string] $PreHead) {
    $bytes = Read-SharedFileBytes $LogPath
    if ($PreOffsetRef.Value -gt 0) {
        if ($bytes.Length -lt $PreOffsetRef.Value) {
            $PreOffsetRef.Value = [long]0
        } else {
            $curHeadLen = [Math]::Min(128, $bytes.Length)
            $curHead = [Convert]::ToBase64String($bytes, 0, $curHeadLen)
            if ($curHead -ne $PreHead) {
                $PreOffsetRef.Value = [long]0
            }
        }
    }
    return [Text.Encoding]::UTF8.GetString($bytes, [int]$PreOffsetRef.Value, $bytes.Length - [int]$PreOffsetRef.Value)
}

function Start-ServerAndWaitForLoad([string] $Root, [string] $ExeName, [string] $LogPath, [int] $TimeoutSec, [string] $ExpectedOverlay = $null, [string] $ExpectedBuild = $null) {
    $serverExe = Join-Path $Root $ExeName
    if (-not (Test-Path -LiteralPath $serverExe -PathType Leaf)) {
        throw "BeamMP server executable not found: $serverExe"
    }
    Stop-MatchingExecutableProcesses $ExeName $Root | Out-Null

    $preOffset = [long]0
    $preHead = ''
    if (Test-Path -LiteralPath $LogPath -PathType Leaf) {
        $preBytes = Read-SharedFileBytes $LogPath
        $preOffset = [long]$preBytes.Length
        $headLen = [Math]::Min(128, $preBytes.Length)
        $preHead = [Convert]::ToBase64String($preBytes, 0, $headLen)
    }

    $proc = Start-Process -FilePath $serverExe -WorkingDirectory $Root -PassThru
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    $lastInspection = $null

    while ([DateTime]::UtcNow -lt $deadline) {
        if ($proc.HasExited) {
            throw "BeamMP server process exited prematurely with code $($proc.ExitCode)."
        }
        if (Test-Path -LiteralPath $LogPath -PathType Leaf) {
            $sliceText = Read-ServerLogSlice $LogPath ([ref]$preOffset) $preHead
            if ($sliceText -match 'Loading BeamJoyServer\b') {
                $lastInspection = Inspect-ServerLogText $sliceText $ExpectedOverlay $ExpectedBuild
                if ($lastInspection.ok) {
                    return [ordered]@{
                        pid        = $proc.Id
                        log        = $lastInspection
                        log_path   = $LogPath
                    }
                }
                if ($lastInspection.Contains('loaded_line') -or ($lastInspection.errors -join ';') -match 'BeamJoyServerHooks|overlay unknown') {
                    throw ($lastInspection.errors -join '; ')
                }
            }
        }
        Start-Sleep -Milliseconds 300
    }

    $detail = if ($null -ne $lastInspection -and @($lastInspection.errors).Count -gt 0) {
        $lastInspection.errors -join '; '
    } else {
        "Timed out after ${TimeoutSec}s waiting for BeamJoyServer loaded in $LogPath."
    }
    throw $detail
}

function Get-CdpMainTarget([string] $CdpJsonUrl, [int] $TimeoutSec) {
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
    try {
        $resp = $client.GetAsync($CdpJsonUrl).GetAwaiter().GetResult()
        try {
            if ([int]$resp.StatusCode -ne 200) {
                throw "CDP endpoint returned HTTP $([int]$resp.StatusCode)."
            }
            $json = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $targets = @($json | ConvertFrom-Json)
            foreach ($t in $targets) {
                $tUrl = [string](Get-PropValue $t 'url' '')
                $tWs = [string](Get-PropValue $t 'webSocketDebuggerUrl' '')
                if ($tUrl -like 'local://*main/index.html*' -and -not [string]::IsNullOrWhiteSpace($tWs)) {
                    return $t
                }
            }
            return $null
        } finally {
            $resp.Dispose()
        }
    } finally {
        $client.Dispose()
        $handler.Dispose()
    }
}

function Invoke-CdpJsEval([string] $WebSocketUrl, [string] $Expression, [int] $TimeoutSec) {
    $ws = [System.Net.WebSockets.ClientWebSocket]::new()
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSec))
    try {
        $ws.ConnectAsync([Uri]$WebSocketUrl, $cts.Token).GetAwaiter().GetResult() | Out-Null
        $cmd = @{
            id     = 1
            method = 'Runtime.evaluate'
            params = @{
                expression    = $Expression
                awaitPromise  = $true
                returnByValue = $true
            }
        } | ConvertTo-Json -Compress -Depth 6
        $sendBytes = [Text.Encoding]::UTF8.GetBytes($cmd)
        $sendSeg = [ArraySegment[byte]]::new($sendBytes)
        $ws.SendAsync($sendSeg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $cts.Token).GetAwaiter().GetResult() | Out-Null

        $buf = New-Object byte[] 8192
        while ($ws.State -eq [System.Net.WebSockets.WebSocketState]::Open -and -not $cts.IsCancellationRequested) {
            $msgStream = [IO.MemoryStream]::new()
            try {
                do {
                    $recvSeg = [ArraySegment[byte]]::new($buf)
                    $recv = $ws.ReceiveAsync($recvSeg, $cts.Token).GetAwaiter().GetResult()
                    if ($recv.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) {
                        throw 'CDP WebSocket closed before returning evaluation result.'
                    }
                    if ($recv.Count -gt 0) {
                        $msgStream.Write($buf, 0, $recv.Count)
                    }
                } while (-not $recv.EndOfMessage -and $ws.State -eq [System.Net.WebSockets.WebSocketState]::Open)

                $msgText = [Text.Encoding]::UTF8.GetString($msgStream.ToArray())
                if ([string]::IsNullOrWhiteSpace($msgText)) { continue }
                $msg = $msgText | ConvertFrom-Json
                if ($null -ne (Get-PropValue $msg 'id') -and [int](Get-PropValue $msg 'id') -eq 1) {
                    $rpcErr = Get-PropValue $msg 'error'
                    if ($null -ne $rpcErr) {
                        throw "CDP Runtime.evaluate error: $($rpcErr | ConvertTo-Json -Compress)"
                    }
                    $resObj = Get-PropValue $msg 'result'
                    $excObj = Get-PropValue $resObj 'exceptionDetails'
                    if ($null -ne $excObj) {
                        throw "CDP JS exception: $($excObj | ConvertTo-Json -Compress)"
                    }
                    $innerResult = Get-PropValue $resObj 'result'
                    return (Get-PropValue $innerResult 'value' $null)
                }
            } finally {
                $msgStream.Dispose()
            }
        }
        throw "CDP WebSocket ended without response (State=$($ws.State))."
    } finally {
        if ($ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
            $closeCts = [System.Threading.CancellationTokenSource]::new(1000)
            try { $ws.CloseOutputAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', $closeCts.Token).GetAwaiter().GetResult() | Out-Null }
            catch {}
            finally { $closeCts.Dispose() }
        }
        $ws.Dispose()
        $cts.Dispose()
    }
}

function Invoke-CdpEngineLua([string] $WebSocketUrl, [string] $LuaCode, [int] $TimeoutSec) {
    $singleLineBody = ($LuaCode -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }) -join ' '
    $wrappedExpr = "(function() $singleLineBody end)()"
    $luaLiteral = $wrappedExpr | ConvertTo-Json -Compress
    $timeoutMs = [Math]::Max(1000, $TimeoutSec * 1000)
    $js = @"
new Promise((resolve, reject) => {
  if (typeof bngApi === 'undefined' || !bngApi.engineLua) {
    reject(new Error('bngApi.engineLua is unavailable'));
    return;
  }
  const tid = setTimeout(() => reject(new Error('bngApi.engineLua timed out')), $timeoutMs);
  bngApi.engineLua($luaLiteral, (res) => { clearTimeout(tid); resolve(res); });
})
"@
    $raw = Invoke-CdpJsEval $WebSocketUrl $js $TimeoutSec
    return Unwrap-McpEvalValue $raw
}

function Invoke-AutoConnectFlow([string] $McpUrl, [string] $CdpJsonUrl, [string] $TargetAddress, [int] $TimeoutSec, [int] $HttpTimeout, [switch] $UseGuestLogin, [int] $AutoLoginTimeoutSec = 10) {
    $parts = $TargetAddress.Split(':')
    if ($parts.Count -ne 2 -or [string]::IsNullOrWhiteSpace($parts[0]) -or $parts[0] -notmatch '^[A-Za-z0-9._-]+$' -or $parts[1] -notmatch '^\d+$') {
        return [ordered]@{
            ok     = $false
            reason = "Invalid ServerAddress format: '$TargetAddress' (expected host:port with alphanumeric/dot/dash/underscore host)."
        }
    }
    $hostAddr = $parts[0]
    $portNum = [int]$parts[1]

    $statusLua = @'
return jsonEncode({
  has_mp = MPCoreNetwork ~= nil,
  launcher_connected = (MPCoreNetwork and MPCoreNetwork.isLauncherConnected and MPCoreNetwork.isLauncherConnected()) or (MPGameNetwork and MPGameNetwork.launcherConnected and MPGameNetwork.launcherConnected()) or false,
  logged_in = MPCoreNetwork and MPCoreNetwork.isLoggedIn and MPCoreNetwork.isLoggedIn() or false,
  is_mp_session = MPCoreNetwork and MPCoreNetwork.isMPSession and MPCoreNetwork.isMPSession() or false
})
'@

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    $cdpTarget = $null
    $usedTransport = $null
    $alreadyInSession = $false

    try {
        $initialMcp = Get-BeamMcpSnapshot $McpUrl $HttpTimeout
        if (Get-BoolPropValue (Get-PropValue $initialMcp 'lua') 'is_mp_session') {
            $alreadyInSession = $true
            $usedTransport = 'beammcp'
        }
    } catch {
        # BeamMCP is expected to be inactive in Main Menu until server join.
    }

    if (-not $alreadyInSession) {
        try {
            $cdpTarget = Get-CdpMainTarget $CdpJsonUrl $HttpTimeout
            if ($null -ne $cdpTarget) { $usedTransport = 'cdp' }
        } catch {
            $cdpTarget = $null
        }
        if ($null -eq $cdpTarget) {
            try {
                $null = Get-BeamMcpSnapshot $McpUrl $HttpTimeout
                $usedTransport = 'beammcp'
            } catch {
                return [ordered]@{
                    ok     = $false
                    reason = "Neither CDP ($CdpJsonUrl) nor BeamMCP ($McpUrl) is reachable for AutoConnect."
                }
            }
        }
    }

    $evalPreJoinLua = {
        param([string] $LuaCode)
        if ($usedTransport -eq 'cdp') {
            return Invoke-CdpEngineLua ([string](Get-PropValue $cdpTarget 'webSocketDebuggerUrl' '')) $LuaCode $HttpTimeout
        }
        return Invoke-BeamMcpSession $McpUrl $HttpTimeout {
            param($CallTool)
            $out = & $CallTool 'lua_eval' @{ code = $LuaCode }
            return Unwrap-McpEvalValue $out.parsed
        }
    }

    $loginMethod = $null
    $connectTriggered = $false
    $preJoinState = $null

    if (-not $alreadyInSession) {
        # (a) Wait for MPCoreNetwork.isLauncherConnected() == true
        $launcherReady = $false
        while ([DateTime]::UtcNow -lt $deadline) {
            try {
                $preJoinState = & $evalPreJoinLua $statusLua
                if (Get-BoolPropValue $preJoinState 'is_mp_session') {
                    $alreadyInSession = $true
                    $launcherReady = $true
                    break
                }
                if (Get-BoolPropValue $preJoinState 'launcher_connected') {
                    $launcherReady = $true
                    break
                }
            } catch {}
            Start-Sleep -Milliseconds 500
        }
        if (-not $launcherReady) {
            return [ordered]@{
                ok             = $false
                transport      = $usedTransport
                last_pre_state = $preJoinState
                reason         = "AutoConnect timed out waiting for MPCoreNetwork.isLauncherConnected() == true."
            }
        }

        # (b) Ensure logged in: autoLogin(), then optional guest login()
        if (-not $alreadyInSession -and -not (Get-BoolPropValue $preJoinState 'logged_in')) {
            $autoLoginLua = @'
if MPCoreNetwork and MPCoreNetwork.autoLogin then
  MPCoreNetwork.autoLogin()
  return jsonEncode({ called = 'autoLogin' })
end
return jsonEncode({ called = 'unavailable' })
'@
            try {
                $null = & $evalPreJoinLua $autoLoginLua
                $loginMethod = 'autoLogin'
            } catch {}

            $autoLoginWaitEnd = [DateTime]::UtcNow.AddSeconds([Math]::Min($AutoLoginTimeoutSec, [Math]::Max(1, ($deadline - [DateTime]::UtcNow).TotalSeconds)))
            while ([DateTime]::UtcNow -lt $autoLoginWaitEnd) {
                try {
                    $preJoinState = & $evalPreJoinLua $statusLua
                    if ((Get-BoolPropValue $preJoinState 'logged_in') -or (Get-BoolPropValue $preJoinState 'is_mp_session')) {
                        break
                    }
                } catch {}
                Start-Sleep -Milliseconds 500
            }

            if (-not (Get-BoolPropValue $preJoinState 'logged_in') -and -not (Get-BoolPropValue $preJoinState 'is_mp_session')) {
                if ($UseGuestLogin) {
                    $guestLua = @'
if MPCoreNetwork and MPCoreNetwork.login then
  MPCoreNetwork.login()
  return jsonEncode({ called = 'login' })
end
return jsonEncode({ called = 'unavailable' })
'@
                    $null = & $evalPreJoinLua $guestLua
                    $loginMethod = 'guest_login'
                    while ([DateTime]::UtcNow -lt $deadline) {
                        try {
                            $preJoinState = & $evalPreJoinLua $statusLua
                            if ((Get-BoolPropValue $preJoinState 'logged_in') -or (Get-BoolPropValue $preJoinState 'is_mp_session')) {
                                break
                            }
                        } catch {}
                        Start-Sleep -Milliseconds 500
                    }
                }
            }

            if (-not (Get-BoolPropValue $preJoinState 'logged_in') -and -not (Get-BoolPropValue $preJoinState 'is_mp_session')) {
                return [ordered]@{
                    ok             = $false
                    transport      = $usedTransport
                    login_method   = $loginMethod
                    last_pre_state = $preJoinState
                    reason         = "MPCoreNetwork.isLoggedIn() remained false after $loginMethod (pass -GuestLogin for guest fallback)."
                }
            }
        }

        # (c) Connect to server
        if (-not $alreadyInSession -and -not (Get-BoolPropValue $preJoinState 'is_mp_session')) {
            $connectLua = @"
if MPCoreNetwork and MPCoreNetwork.isMPSession and MPCoreNetwork.isMPSession() then
  return jsonEncode({ already_connected = true, triggered = false })
end
if MPCoreNetwork and MPCoreNetwork.connectToServer then
  MPCoreNetwork.connectToServer('$hostAddr', $portNum, 'Test Server', true)
  return jsonEncode({ already_connected = false, triggered = true })
end
return jsonEncode({ already_connected = false, triggered = false })
"@
            $connRes = & $evalPreJoinLua $connectLua
            $connectTriggered = (Get-BoolPropValue $connRes 'triggered') -or (Get-BoolPropValue $connRes 'already_connected')
            if (-not $connectTriggered) {
                return [ordered]@{
                    ok             = $false
                    transport      = $usedTransport
                    login_method   = $loginMethod
                    last_pre_state = $preJoinState
                    reason         = 'MPCoreNetwork.connectToServer is unavailable.'
                }
            }
        }
    }

    # (d) Wait for BeamMCP (:23512) + connected world_ready/client_ready + dismiss <bj-login>
    $connected = $false
    $loginDismissed = $false
    $lastState = $null
    $dismissJs = @'
(() => {
  const btn = document.querySelector('bj-login button');
  if (btn && btn.offsetParent !== null) {
    btn.click();
    return JSON.stringify({ clicked: true });
  }
  return JSON.stringify({ clicked: false });
})()
'@

    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $snap = Get-BeamMcpSnapshot $McpUrl $HttpTimeout -QueryCef
            $lastState = Get-PropValue $snap 'lua'
            if (Get-BoolPropValue (Get-PropValue $snap 'cef') 'available') {
                try {
                    $dismissRes = Invoke-BeamMcpSession $McpUrl $HttpTimeout {
                        param($CallTool)
                        $res = & $CallTool 'cef_eval' @{ code = $dismissJs }
                        return Unwrap-McpEvalValue $res.parsed
                    }
                    if (Get-BoolPropValue $dismissRes 'clicked') {
                        $loginDismissed = $true
                    }
                } catch {}
            } elseif ($null -ne $cdpTarget) {
                try {
                    $rawCdp = Invoke-CdpJsEval ([string](Get-PropValue $cdpTarget 'webSocketDebuggerUrl' '')) $dismissJs $HttpTimeout
                    $parsedCdp = Unwrap-McpEvalValue $rawCdp
                    if (Get-BoolPropValue $parsedCdp 'clicked') {
                        $loginDismissed = $true
                    }
                } catch {}
            }
            if ((Get-BoolPropValue $lastState 'launcher_connected') -and (Get-BoolPropValue $lastState 'is_mp_session') -and (Get-BoolPropValue $lastState 'world_ready') -and (Get-BoolPropValue $lastState 'client_ready')) {
                $connected = $true
                break
            }
        } catch {
            # BeamMCP may still be loading as server mod during map transition.
        }
        Start-Sleep -Milliseconds 1000
    }

    return [ordered]@{
        ok                = $connected
        transport         = $usedTransport
        login_method      = $loginMethod
        connect_triggered = $connectTriggered
        login_dismissed   = $loginDismissed
        last_lua_state    = $lastState
        reason            = if ($connected) { $null } else { "AutoConnect did not reach BeamMCP connected client_ready state for $TargetAddress within ${TimeoutSec}s." }
    }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$checks = [Collections.Generic.List[object]]::new()
$blockers = [Collections.Generic.List[string]]::new()
$evidence = [ordered]@{
    mode        = $Mode
    config_path = $null
    config_used = $false
}

try {
    $configInfo = Read-LocalConfig $repoRoot $ConfigPath
    $evidence.config_path = $configInfo.path
    $evidence.config_used = [bool]$configInfo.found
    $cfg = $configInfo.values

    $resolvedServerRoot = Resolve-Setting ($PSBoundParameters.ContainsKey('ServerRoot')) $ServerRoot $cfg @('ServerRoot', 'serverRoot', 'server_root')
    $resolvedBackupRoot = Resolve-Setting ($PSBoundParameters.ContainsKey('BackupRoot')) $BackupRoot $cfg @('BackupRoot', 'backupRoot', 'backup_root')
    $resolvedArtifactPath = Resolve-Setting ($PSBoundParameters.ContainsKey('ArtifactPath')) $ArtifactPath $cfg @('ArtifactPath', 'artifactPath', 'artifact_path')
    $resolvedManifestPath = Resolve-Setting ($PSBoundParameters.ContainsKey('ManifestPath')) $ManifestPath $cfg @('ManifestPath', 'manifestPath', 'manifest_path')
    $resolvedLauncherDir = Resolve-Setting ($PSBoundParameters.ContainsKey('LauncherDir')) $LauncherDir $cfg @('LauncherDir', 'launcherDir', 'launcher_dir')
    $resolvedServerAddress = Resolve-Setting ($PSBoundParameters.ContainsKey('ServerAddress')) $ServerAddress $cfg @('ServerAddress', 'serverAddress', 'server_address') '127.0.0.1:30814'
    $resolvedMcpUrl = Resolve-Setting ($PSBoundParameters.ContainsKey('BeamMcpUrl')) $BeamMcpUrl $cfg @('BeamMcpUrl', 'beamMcpUrl', 'beam_mcp_url') 'http://127.0.0.1:23512/mcp'
    $resolvedCdpUrl = Resolve-Setting ($PSBoundParameters.ContainsKey('CdpUrl')) $CdpUrl $cfg @('CdpUrl', 'cdpUrl', 'cdp_url') 'http://127.0.0.1:8080/json'
    $resolvedBeamNgLogPath = Resolve-Setting ($PSBoundParameters.ContainsKey('BeamNgLogPath')) $BeamNgLogPath $cfg @('BeamNgLogPath', 'beamNgLogPath', 'beamng_log_path')
    $resolvedBeamNgUserPath = Resolve-Setting ($PSBoundParameters.ContainsKey('BeamNgUserPath')) $BeamNgUserPath $cfg @('BeamNgUserPath', 'beamng_user_path')
    $resolvedClearCache = Resolve-BoolSetting ($PSBoundParameters.ContainsKey('ClearCache')) ([bool]$ClearCache) $cfg @('ClearCache', 'clear_cache') $false
    $rendererResolution = Resolve-RendererSetting ($PSBoundParameters.ContainsKey('Renderer')) $Renderer $cfg
    $resolvedRenderer = $rendererResolution.value
    $evidence.expected_renderer = $resolvedRenderer
    if (-not $rendererResolution.valid) {
        Add-Blocker $blockers $rendererResolution.error
    }
    $resolvedServerLogPath = if (-not [string]::IsNullOrWhiteSpace($ServerLogPath)) {
        $ServerLogPath
    } elseif (-not [string]::IsNullOrWhiteSpace($resolvedServerRoot)) {
        Join-Path (Get-FullNormalizedPath $resolvedServerRoot) 'Server.log'
    } else {
        $null
    }

    $hasExplicitMcpParam = $PSBoundParameters.ContainsKey('BeamMcpUrl') -and -not [string]::IsNullOrWhiteSpace($BeamMcpUrl)
    $manifest = $null
    if (-not [string]::IsNullOrWhiteSpace($resolvedManifestPath)) {
        $manifest = Read-VerifiedManifest $resolvedManifestPath
        $manifestBuilds = Get-PropValue $manifest 'buildversions'
        $evidence.manifest = [ordered]@{
            path                   = Get-FullNormalizedPath $resolvedManifestPath
            overlay_content_sha256 = [string](Get-PropValue $manifest 'overlay_content_sha256' '')
            client_build           = [string](Get-PropValue $manifestBuilds 'client' '')
            server_build           = [string](Get-PropValue $manifestBuilds 'server' '')
            overlay_commit         = [string](Get-PropValue $manifest 'overlay_commit' '')
        }
    }

    $manifestBuildsTop = Get-PropValue $manifest 'buildversions'
    $expectedOverlay = if ($null -ne $manifest) { [string](Get-PropValue $manifest 'overlay_content_sha256' '') } else { $null }
    $expectedClientBuild = if ($null -ne $manifest) { [string](Get-PropValue $manifestBuildsTop 'client' '') } else { $null }
    $expectedServerBuild = if ($null -ne $manifest) { [string](Get-PropValue $manifestBuildsTop 'server' '') } else { $null }

    $needsDeploy = (-not $SkipDeploy) -and (
        $Mode -in @('Prepare', 'ServerOnly', 'Full') -and
        (-not [string]::IsNullOrWhiteSpace($resolvedArtifactPath) -or -not [string]::IsNullOrWhiteSpace($resolvedManifestPath))
    )

    # Validate required paths per mode deterministically.
    if ($Mode -eq 'Verify') {
        $hasAnyTarget = $configInfo.found -or
            -not [string]::IsNullOrWhiteSpace($resolvedServerRoot) -or
            -not [string]::IsNullOrWhiteSpace($resolvedBeamNgLogPath) -or
            -not [string]::IsNullOrWhiteSpace($resolvedLauncherDir) -or
            $hasExplicitMcpParam
        if (-not $hasAnyTarget) {
            Add-Blocker $blockers 'No local config (.project-local/test-server.json) and no explicit verification target (-ServerRoot, -BeamMcpUrl, or -BeamNgLogPath) were provided.'
        }
        if (-not [string]::IsNullOrWhiteSpace($resolvedManifestPath) -and [string]::IsNullOrWhiteSpace($resolvedServerRoot)) {
            Add-Blocker $blockers '-ManifestPath verification requires -ServerRoot (or ServerRoot in config).'
        }
    }
    if ($Mode -in @('Prepare', 'ServerOnly', 'Full')) {
        if ([string]::IsNullOrWhiteSpace($resolvedServerRoot)) {
            Add-Blocker $blockers "Mode '$Mode' requires ServerRoot (via -ServerRoot or config)."
        }
        if ($needsDeploy) {
            if ([string]::IsNullOrWhiteSpace($resolvedBackupRoot)) {
                Add-Blocker $blockers 'Deploy requires BackupRoot (via -BackupRoot or config).'
            }
            if ([string]::IsNullOrWhiteSpace($resolvedArtifactPath) -or [string]::IsNullOrWhiteSpace($resolvedManifestPath)) {
                Add-Blocker $blockers 'Deploy requires both -ArtifactPath and -ManifestPath.'
            }
        }
    }
    if ($resolvedClearCache -and $Mode -notin @('Launch', 'Full')) {
        $msg = "-ClearCache is only supported in Launch or Full mode (not '$Mode')."
        Add-Blocker $blockers $msg
        Add-CheckResult $checks 'cache_clear' 'BLOCKED' $msg
    }
    if ($Mode -in @('Launch', 'Full')) {
        if ([string]::IsNullOrWhiteSpace($resolvedLauncherDir)) {
            Add-Blocker $blockers "Mode '$Mode' requires LauncherDir (via -LauncherDir or config)."
        }
        if ($resolvedClearCache -and $NoKillClient) {
            $msg = '-ClearCache cannot be used together with -NoKillClient.'
            Add-Blocker $blockers $msg
            Add-CheckResult $checks 'cache_clear' 'BLOCKED' $msg
        }
    }

    if ($blockers.Count -eq 0) {
        if ($Mode -in @('Prepare', 'ServerOnly', 'Full')) {
            $normServerRoot = Get-FullNormalizedPath $resolvedServerRoot
            if ($needsDeploy) {
                $deployResult = Invoke-DeployStep $repoRoot $normServerRoot (Get-FullNormalizedPath $resolvedBackupRoot) (Get-FullNormalizedPath $resolvedArtifactPath) (Get-FullNormalizedPath $resolvedManifestPath)
                $evidence.deploy = $deployResult
                Add-CheckResult $checks 'deploy_overlay' 'PASS' 'Dry-run and apply succeeded.' $deployResult
            } else {
                Add-CheckResult $checks 'deploy_overlay' 'SKIP' 'Deployment skipped.'
            }

            $diskPre = Test-InstalledDiskOverlay $normServerRoot $manifest
            $evidence.installed_disk = $diskPre
            if (-not $diskPre.ok) {
                foreach ($err in $diskPre.errors) { Add-Blocker $blockers $err }
                Add-CheckResult $checks 'installed_files' 'BLOCKED' ($diskPre.errors -join '; ') $diskPre
            } else {
                Add-CheckResult $checks 'installed_files' 'PASS' 'Installed files and markers verified.' $diskPre
                if ([string]::IsNullOrWhiteSpace($expectedOverlay) -and -not [string]::IsNullOrWhiteSpace($diskPre.server_overlay)) {
                    $expectedOverlay = $diskPre.server_overlay
                }
                if ([string]::IsNullOrWhiteSpace($expectedServerBuild) -and -not [string]::IsNullOrWhiteSpace($diskPre.server_build)) {
                    $expectedServerBuild = $diskPre.server_build
                }
            }

            if ($blockers.Count -eq 0) {
                try {
                    $serverStart = Start-ServerAndWaitForLoad $normServerRoot $ServerExeName $resolvedServerLogPath $ServerStartTimeoutSec $expectedOverlay $expectedServerBuild
                    $evidence.server_process = $serverStart
                    Add-CheckResult $checks 'server_start' 'PASS' 'BeamMP-Server started and loaded BeamJoyServer.' $serverStart
                } catch {
                    $msg = $_.Exception.Message
                    Add-Blocker $blockers $msg
                    Add-CheckResult $checks 'server_start' 'BLOCKED' $msg
                }
            }
        }

        if ($blockers.Count -eq 0 -and $Mode -in @('Launch', 'Full')) {
            $normLauncherDir = Get-FullNormalizedPath $resolvedLauncherDir
            $launcherExe = Join-Path $normLauncherDir $LauncherExeName
            if (-not (Test-Path -LiteralPath $launcherExe -PathType Leaf)) {
                Add-Blocker $blockers "BeamMP launcher executable not found: $launcherExe"
            } else {
                if (-not $NoKillClient) {
                    Stop-MatchingExecutableProcesses $LauncherExeName $normLauncherDir | Out-Null
                    Stop-MatchingExecutableProcesses 'BeamNG.drive%' $null | Out-Null
                }
                if ($resolvedClearCache) {
                    $candidateUserPath = $null
                    if (-not [string]::IsNullOrWhiteSpace($resolvedBeamNgUserPath)) {
                        $candidateUserPath = $resolvedBeamNgUserPath
                    } else {
                        $candidateUserPath = Resolve-UserPathFromLauncherLog $normLauncherDir
                        if ([string]::IsNullOrWhiteSpace($candidateUserPath) -and -not [string]::IsNullOrWhiteSpace($resolvedBeamNgLogPath)) {
                            $candidateUserPath = Split-Path -Parent $resolvedBeamNgLogPath
                        }
                    }
                    if ([string]::IsNullOrWhiteSpace($candidateUserPath) -or -not (Test-Path -LiteralPath $candidateUserPath -PathType Container)) {
                        $msg = "Cannot clear cache: unable to resolve an existing BeamNG user path directory (checked -BeamNgUserPath, Launcher.log, and -BeamNgLogPath parent)."
                        Add-Blocker $blockers $msg
                        Add-CheckResult $checks 'cache_clear' 'BLOCKED' $msg
                    } else {
                        $clearRes = Clear-BeamNgCacheDirectories $candidateUserPath
                        if (-not $clearRes.ok) {
                            Add-Blocker $blockers $clearRes.error
                            Add-CheckResult $checks 'cache_clear' 'BLOCKED' $clearRes.error
                        } else {
                            $evidence.cache_clear = [ordered]@{
                                user_path       = $clearRes.user_path
                                cleared_paths   = $clearRes.cleared_paths
                                skipped_missing = $clearRes.skipped_missing
                            }
                            Add-CheckResult $checks 'cache_clear' 'PASS' "Cleared BeamNG cache directories under $($clearRes.user_path)." $evidence.cache_clear
                        }
                    }
                }
                if ($blockers.Count -eq 0) {
                    $gfxFlag = if ($resolvedRenderer -eq 'Vulkan') { 'vk' } else { 'dx11' }
                    $launchArgs = @('--game', '-gfx', $gfxFlag, '-cefdev')
                    $launcherProc = Start-Process -FilePath $launcherExe -WorkingDirectory $normLauncherDir -ArgumentList $launchArgs -PassThru
                    $evidence.launcher_process = [ordered]@{
                        pid  = $launcherProc.Id
                        exe  = $launcherExe
                        args = $launchArgs
                    }
                    Add-CheckResult $checks 'client_launch' 'PASS' "Started BeamMP-Launcher with $($launchArgs -join ' ')." $evidence.launcher_process

                    $shouldWaitMcp = [bool]$WaitForMcp
                    $shouldWaitCdp = $WaitForCdp -or ($Mode -eq 'Full' -and -not $PSBoundParameters.ContainsKey('WaitForMcp'))
                    $launchMcpSnap = $null

                    if ($shouldWaitCdp) {
                        $deadline = [DateTime]::UtcNow.AddSeconds($CdpTimeoutSec)
                        $cdpTarget = $null
                        $lastCdpErr = $null
                        while ([DateTime]::UtcNow -lt $deadline) {
                            try {
                                $cdpTarget = Get-CdpMainTarget $resolvedCdpUrl $HttpTimeoutSec
                                if ($null -ne $cdpTarget) { break }
                                $lastCdpErr = 'No local://*main/index.html* CDP target yet.'
                            } catch {
                                $lastCdpErr = $_.Exception.Message
                            }
                            Start-Sleep -Milliseconds 1000
                        }
                        if ($null -eq $cdpTarget) {
                            Add-Blocker $blockers "Timed out waiting for CDP at $resolvedCdpUrl ($lastCdpErr)."
                            Add-CheckResult $checks 'wait_for_cdp' 'BLOCKED' "Timed out waiting for CDP: $lastCdpErr"
                        } else {
                            $evidence.cdp = [ordered]@{
                                url        = $resolvedCdpUrl
                                target_url = [string]$cdpTarget.url
                                title      = if ($null -ne $cdpTarget.PSObject.Properties['title']) { [string]$cdpTarget.title } else { $null }
                            }
                            Add-CheckResult $checks 'wait_for_cdp' 'PASS' "CDP main UI target responded ($($cdpTarget.url))." $evidence.cdp
                        }
                    } elseif ($shouldWaitMcp -and -not $SkipMcp) {
                        $deadline = [DateTime]::UtcNow.AddSeconds($McpTimeoutSec)
                        $lastErr = $null
                        while ([DateTime]::UtcNow -lt $deadline) {
                            try {
                                $launchMcpSnap = Get-BeamMcpSnapshot $resolvedMcpUrl $HttpTimeoutSec -QueryConsoleLogs
                                break
                            } catch {
                                $lastErr = $_.Exception.Message
                            }
                            Start-Sleep -Milliseconds 1000
                        }
                        if ($null -eq $launchMcpSnap) {
                            Add-Blocker $blockers "Timed out waiting for BeamMCP at $resolvedMcpUrl ($lastErr)."
                            Add-CheckResult $checks 'wait_for_mcp' 'BLOCKED' "Timed out waiting for BeamMCP: $lastErr"
                        } else {
                            $evidence.beammcp = $launchMcpSnap
                            Add-CheckResult $checks 'wait_for_mcp' 'PASS' 'BeamMCP responded.'
                        }
                    }

                    if ($blockers.Count -eq 0 -and ($shouldWaitCdp -or ($shouldWaitMcp -and -not $SkipMcp) -or -not [string]::IsNullOrWhiteSpace($resolvedBeamNgLogPath))) {
                        $logDeadline = [DateTime]::UtcNow.AddSeconds(5)
                        $logSource = Resolve-BeamNgLogSource $resolvedBeamNgLogPath $launchMcpSnap $normLauncherDir
                        while ((-not $logSource.found -or $logSource.text -notmatch '(?im)\bGFXD3D11Device\b|\bD3D11\b|\bGFXVulkanDevice\b|\bFound vulkan device\b|\bgfx\.vk\b|\bgfx:Vulkan\b|Attempting to create GFX device.*\(Vulkan\)') -and [DateTime]::UtcNow -lt $logDeadline) {
                            Start-Sleep -Milliseconds 250
                            $logSource = Resolve-BeamNgLogSource $resolvedBeamNgLogPath $launchMcpSnap $normLauncherDir
                        }
                        if ($logSource.found) {
                            $ngCheck = Inspect-BeamNgLogText $logSource.text $expectedOverlay $expectedClientBuild $false $resolvedRenderer
                            $ngCheck['source'] = $logSource.source
                            $evidence.beamng_log = $ngCheck
                            if (-not $ngCheck.ok) {
                                foreach ($err in $ngCheck.errors) { Add-Blocker $blockers $err }
                                Add-CheckResult $checks 'launch_renderer_log' 'BLOCKED' ($ngCheck.errors -join '; ') $ngCheck
                            } else {
                                Add-CheckResult $checks 'launch_renderer_log' 'PASS' "Renderer confirmed: $($ngCheck.renderer) ($($logSource.source))." $ngCheck
                            }
                        } else {
                            $msg = "Could not locate beamng.log via -BeamNgLogPath or Launcher.log in $normLauncherDir."
                            Add-Blocker $blockers $msg
                            Add-CheckResult $checks 'launch_renderer_log' 'BLOCKED' $msg
                        }
                    } elseif ($blockers.Count -eq 0 -and $Mode -eq 'Launch') {
                        $msg = 'Launch mode requires -WaitForCdp, -WaitForMcp, or -BeamNgLogPath to confirm the actual renderer in beamng.log.'
                        Add-Blocker $blockers $msg
                        Add-CheckResult $checks 'launch_renderer_log' 'BLOCKED' $msg
                    }
                }
            }
        }

        if ($blockers.Count -eq 0 -and $Mode -eq 'Full' -and $AutoConnect -and -not $SkipMcp) {
            $connectResult = Invoke-AutoConnectFlow $resolvedMcpUrl $resolvedCdpUrl $resolvedServerAddress $AutoConnectTimeoutSec $HttpTimeoutSec -UseGuestLogin:$GuestLogin
            $evidence.auto_connect = $connectResult
            if ($connectResult.ok) {
                Add-CheckResult $checks 'auto_connect' 'PASS' "Client connected to $resolvedServerAddress." $connectResult
            } else {
                Add-Blocker $blockers $connectResult.reason
                Add-CheckResult $checks 'auto_connect' 'BLOCKED' $connectResult.reason $connectResult
            }
        }

        if ($blockers.Count -eq 0 -and $Mode -in @('Verify', 'Full')) {
            # 1. Disk & Server.log checks when ServerRoot is present.
            if (-not [string]::IsNullOrWhiteSpace($resolvedServerRoot)) {
                $normServerRoot = Get-FullNormalizedPath $resolvedServerRoot
                $disk = Test-InstalledDiskOverlay $normServerRoot $manifest
                $evidence.installed_disk = $disk
                if (-not $disk.ok) {
                    foreach ($err in $disk.errors) { Add-Blocker $blockers $err }
                    Add-CheckResult $checks 'installed_files' 'BLOCKED' ($disk.errors -join '; ') $disk
                } else {
                    Add-CheckResult $checks 'installed_files' 'PASS' 'Installed client/server/hooks markers and hashes verified.' $disk
                }
                if ([string]::IsNullOrWhiteSpace($expectedOverlay) -and -not [string]::IsNullOrWhiteSpace($disk.server_overlay)) {
                    $expectedOverlay = $disk.server_overlay
                }
                if ([string]::IsNullOrWhiteSpace($expectedServerBuild) -and -not [string]::IsNullOrWhiteSpace($disk.server_build)) {
                    $expectedServerBuild = $disk.server_build
                }
                if ([string]::IsNullOrWhiteSpace($expectedClientBuild) -and -not [string]::IsNullOrWhiteSpace($disk.client_build)) {
                    $expectedClientBuild = $disk.client_build
                }

                if (-not (Test-Path -LiteralPath $resolvedServerLogPath -PathType Leaf)) {
                    $msg = "Server.log not found: $resolvedServerLogPath"
                    Add-Blocker $blockers $msg
                    Add-CheckResult $checks 'server_log' 'BLOCKED' $msg
                } else {
                    $srvLogText = Read-SharedFileUtf8 $resolvedServerLogPath
                    $srvCheck = Inspect-ServerLogText $srvLogText $expectedOverlay $expectedServerBuild
                    $evidence.server_log = $srvCheck
                    if (-not $srvCheck.ok) {
                        foreach ($err in $srvCheck.errors) { Add-Blocker $blockers $err }
                        Add-CheckResult $checks 'server_log' 'BLOCKED' ($srvCheck.errors -join '; ') $srvCheck
                    } else {
                        Add-CheckResult $checks 'server_log' 'PASS' 'Latest Server.log session verified.' $srvCheck
                    }
                }
            } else {
                Add-CheckResult $checks 'installed_files' 'SKIP' 'ServerRoot not specified.'
                Add-CheckResult $checks 'server_log' 'SKIP' 'ServerRoot not specified.'
            }

            # 2. BeamMCP checks.
            $mcpSnap = $null
            if (-not $SkipMcp -and -not [string]::IsNullOrWhiteSpace($resolvedMcpUrl)) {
                try {
                    $needConsoleLogs = [string]::IsNullOrWhiteSpace($resolvedBeamNgLogPath)
                    $mcpSnap = Get-BeamMcpSnapshot $resolvedMcpUrl $HttpTimeoutSec -QueryCef:$CheckCef -QueryConsoleLogs:$needConsoleLogs
                    $evidence.beammcp = $mcpSnap
                    $lua = Get-PropValue $mcpSnap 'lua'
                    $mcpErrors = [Collections.Generic.List[string]]::new()
                    if ($null -eq $lua) {
                        $mcpErrors.Add('BeamMCP lua_eval returned null.')
                    } else {
                        if (-not (Get-BoolPropValue $lua 'launcher_connected')) {
                            $mcpErrors.Add('MPGameNetwork.launcherConnected() is false.')
                        }
                        if (-not (Get-BoolPropValue $lua 'is_mp_session')) {
                            $mcpErrors.Add('MPCoreNetwork.isMPSession() is false.')
                        }
                        if (-not (Get-BoolPropValue $lua 'has_beamjoy_main')) {
                            $mcpErrors.Add('beamjoy_main extension is not loaded.')
                        } else {
                            $memOverlay = [string](Get-PropValue $lua 'overlay_build' '')
                            if ($memOverlay -cnotmatch '^[0-9a-f]{64}$') {
                                $mcpErrors.Add("beamjoy_main.OVERLAY_BUILD is invalid or missing: '$memOverlay'.")
                            } elseif (-not [string]::IsNullOrWhiteSpace($expectedOverlay) -and -not [string]::Equals($memOverlay, $expectedOverlay, [StringComparison]::Ordinal)) {
                                $mcpErrors.Add("beamjoy_main.OVERLAY_BUILD ($memOverlay) does not match expected ($expectedOverlay).")
                            }
                            $memBuild = [string](Get-PropValue $lua 'build' '')
                            if (-not [string]::IsNullOrWhiteSpace($expectedClientBuild) -and $memBuild -ne $expectedClientBuild) {
                                $mcpErrors.Add("beamjoy_main.BUILD ($memBuild) does not match expected ($expectedClientBuild).")
                            }
                            if (-not (Get-BoolPropValue $lua 'world_ready')) {
                                $mcpErrors.Add('beamjoy_main.world_ready is false.')
                            }
                            if (-not (Get-BoolPropValue $lua 'client_ready')) {
                                $mcpErrors.Add('beamjoy_main.client_ready is false.')
                            }
                        }
                    }

                    $cefObj = Get-PropValue $mcpSnap 'cef'
                    if ($CheckCef -and -not (Get-BoolPropValue $cefObj 'available')) {
                        $cefErr = [string](Get-PropValue $cefObj 'error' '')
                        $mcpErrors.Add("CEF debug endpoint unavailable (-cefdev required): $cefErr")
                    }

                    if ($mcpErrors.Count -gt 0) {
                        foreach ($err in $mcpErrors) { Add-Blocker $blockers $err }
                        Add-CheckResult $checks 'beammcp' 'BLOCKED' ($mcpErrors -join '; ') $mcpSnap
                    } else {
                        Add-CheckResult $checks 'beammcp' 'PASS' 'BeamMCP state, session, and OVERLAY_BUILD verified.' $mcpSnap
                    }
                } catch {
                    $msg = "BeamMCP unreachable or failed at $($resolvedMcpUrl): $($_.Exception.Message)"
                    Add-Blocker $blockers $msg
                    Add-CheckResult $checks 'beammcp' 'BLOCKED' $msg
                }
            } else {
                Add-CheckResult $checks 'beammcp' 'SKIP' 'BeamMCP check skipped.'
            }

            # 3. beamng.log check (explicit path, user_path from BeamMCP, Launcher.log, or console_logs fallback).
            $logSource = Resolve-BeamNgLogSource $resolvedBeamNgLogPath $mcpSnap $resolvedLauncherDir
            if ($logSource.missing_explicit) {
                $msg = "beamng.log not found at explicit path: $($logSource.source)"
                Add-Blocker $blockers $msg
                Add-CheckResult $checks 'beamng_log' 'BLOCKED' $msg
            } elseif ($logSource.found) {
                $ngCheck = Inspect-BeamNgLogText $logSource.text $expectedOverlay $expectedClientBuild $true $resolvedRenderer
                $ngCheck['source'] = $logSource.source
                $evidence.beamng_log = $ngCheck
                if (-not $ngCheck.ok) {
                    foreach ($err in $ngCheck.errors) { Add-Blocker $blockers $err }
                    Add-CheckResult $checks 'beamng_log' 'BLOCKED' ($ngCheck.errors -join '; ') $ngCheck
                } else {
                    Add-CheckResult $checks 'beamng_log' 'PASS' "beamng.log verified ($($ngCheck.renderer), $($logSource.source))." $ngCheck
                }
            } elseif ([string]::IsNullOrWhiteSpace($resolvedBeamNgLogPath) -and $null -ne $mcpSnap) {
                $msg = 'Could not locate or read beamng.log via FS:getUserPath() or BeamMCP console_logs.'
                Add-Blocker $blockers $msg
                Add-CheckResult $checks 'beamng_log' 'BLOCKED' $msg
            } else {
                Add-CheckResult $checks 'beamng_log' 'SKIP' 'beamng.log not requested without BeamMCP or -BeamNgLogPath.'
            }
        }
    }
} catch {
    Add-Blocker $blockers $_.Exception.Message
}

$status = if ($blockers.Count -eq 0) { 'READY' } else { 'BLOCKED' }
$exitCode = if ($status -eq 'READY') { 0 } else { 2 }
$result = [ordered]@{
    status    = $status
    mode      = $Mode
    exit_code = $exitCode
    blockers  = @($blockers)
    checks    = @($checks)
    evidence  = $evidence
}

if ($Json) {
    $result | ConvertTo-Json -Depth 12
} else {
    Write-Output "STATUS: $status (Mode=$Mode)"
    if ($blockers.Count -gt 0) {
        Write-Output 'Blockers:'
        foreach ($b in $blockers) { Write-Output "  - $b" }
    }
    if ($checks.Count -gt 0) {
        Write-Output 'Checks:'
        foreach ($c in $checks) { Write-Output "  - [$($c.status)] $($c.name): $($c.detail)" }
    }
}

exit $exitCode

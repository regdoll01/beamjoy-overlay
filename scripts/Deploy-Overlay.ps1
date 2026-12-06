[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Install', 'Rollback')]
    [string] $Action,

    [Parameter(Mandatory = $true)]
    [string] $ServerRoot,

    [Parameter(Mandatory = $true)]
    [string] $BackupRoot,

    [string] $ArtifactPath,
    [string] $ManifestPath,
    [string] $BackupPath,

    [switch] $Apply,
    [switch] $ConfirmServerStopped
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.Threading.AccessControl

$script:TargetMap = [ordered]@{
    'client' = 'Resources/Client/BJ.zip'
    'server' = 'Resources/Server/BeamJoyServer'
    'hooks' = 'Resources/Server/BeamJoyServerHooks'
}

function Get-FullPath([string] $Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not [IO.Path]::IsPathFullyQualified($Path)) {
        throw "A fully qualified path is required: $Path"
    }
    return [IO.Path]::GetFullPath($Path).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
}

function Test-Within([string] $Path, [string] $Parent) {
    $candidate = (Get-FullPath $Path) + [IO.Path]::DirectorySeparatorChar
    $parentPath = (Get-FullPath $Parent) + [IO.Path]::DirectorySeparatorChar
    return $candidate.StartsWith($parentPath, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-NoReparsePoint([string] $Path, [bool] $MustExist = $true) {
    $full = Get-FullPath $Path
    if (-not (Test-Path -LiteralPath $full)) {
        if ($MustExist) { throw "Required path does not exist: $full" }
        return
    }
    $item = Get-Item -LiteralPath $full -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Reparse points and junctions are not allowed in deployment paths: $full"
    }
}

function Assert-NoReparseComponents([string] $Path) {
    $full = Get-FullPath $Path
    $driveRoot = [IO.Path]::GetPathRoot($full)
    $current = $driveRoot
    foreach ($part in ($full.Substring($driveRoot.Length) -split '[\\/]')) {
        if ([string]::IsNullOrEmpty($part)) { continue }
        $current = Join-Path $current $part
        if (-not (Test-Path -LiteralPath $current)) { break }
        Assert-NoReparsePoint $current
    }
}

function Assert-NoReparseTree([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    Assert-NoReparsePoint $Path
    if ((Get-Item -LiteralPath $Path -Force).PSIsContainer) {
        foreach ($child in Get-ChildItem -LiteralPath $Path -Recurse -Force) {
            if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Reparse point found below a deployment component: $($child.FullName)"
            }
        }
    }
}

function Assert-ServerLayout([string] $Root, [string] $Backups) {
    if ($Root -match '^[A-Za-z]:$') { throw 'ServerRoot cannot be a drive root.' }
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { throw "Server root does not exist: $Root" }
    if (-not (Test-Path -LiteralPath $Backups -PathType Container)) { throw "Backup root must already exist: $Backups" }
    if (Test-Within $Backups $Root) { throw 'BackupRoot must be outside the entire server root and Resources.' }
    if (Test-Within $Root $Backups) { throw 'ServerRoot cannot be inside BackupRoot.' }
    Assert-NoReparseComponents $Root
    Assert-NoReparseComponents $Backups
    $resources = Join-Path $Root 'Resources'
    $clientParent = Join-Path $resources 'Client'
    $serverParent = Join-Path $resources 'Server'
    foreach ($required in @($resources, $clientParent, $serverParent)) {
        if (-not (Test-Path -LiteralPath $required -PathType Container)) { throw "Expected server directory is missing: $required" }
        Assert-NoReparsePoint $required
    }
    foreach ($relative in $script:TargetMap.Values) {
        $target = Join-Path $Root ($relative -replace '/', [IO.Path]::DirectorySeparatorChar)
        Assert-NoReparseTree $target
    }
}

function Assert-ServerStopped([string] $Root) {
    try {
        $processes = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'BeamMP-Server.exe'" -ErrorAction Stop)
    } catch {
        throw "Could not verify the BeamMP server process state. Stop the server and retry: $($_.Exception.Message)"
    }
    foreach ($process in $processes) {
        if ([string]::IsNullOrWhiteSpace($process.ExecutablePath)) {
            throw 'A BeamMP-Server.exe process is running but its executable path is unavailable; refusing deployment.'
        }
        $exe = [IO.Path]::GetFullPath($process.ExecutablePath)
        if ($exe.StartsWith($Root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or
            $exe.Equals($Root, [StringComparison]::OrdinalIgnoreCase)) {
            throw "BeamMP server is running from the selected ServerRoot: $exe"
        }
    }
}

function Get-TreeHash([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer) {
        $parts = [Collections.Generic.List[string]]::new()
        foreach ($file in Get-ChildItem -LiteralPath $Path -File -Recurse -Force | Sort-Object FullName) {
            if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Reparse point found under target: $($file.FullName)" }
            $relative = $file.FullName.Substring($Path.TrimEnd([char]92, [char]47).Length).TrimStart([char]92, [char]47) -replace '\\', '/'
            $parts.Add("$relative`0$((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant())")
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes(($parts -join "`n"))
    } else {
        $bytes = [IO.File]::ReadAllBytes($Path)
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-ZipFileHashes([string] $Path, [bool] $IsPackage) {
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $result = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
        $totalSize = [long]0
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName
            if ([string]::IsNullOrWhiteSpace($name) -or $name.Contains('\') -or $name.StartsWith('/') -or $name -match '^[A-Za-z]:' -or
                @($name.Split('/')) -contains '..' -or @($name.Split('/')) -contains '.') {
                throw "Unsafe archive path: $name"
            }
            foreach ($part in $name.TrimEnd('/').Split('/')) {
                if ($part -match '[:\x00-\x1f]' -or $part.EndsWith('.') -or $part.EndsWith(' ') -or
                    $part -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$') {
                    throw "Archive path is not safe for Windows: $name"
                }
            }
            if ($name.EndsWith('/')) { continue }
            if (($entry.ExternalAttributes -shr 16) -band 0xF000 -eq 0xA000) { throw "Symbolic links are not allowed: $name" }
            if ($result.ContainsKey($name)) { throw "Duplicate archive path: $name" }
            if ($entry.Length -gt 268435456) { throw "Archive entry is too large: $name" }
            $totalSize += $entry.Length
            if ($totalSize -gt 1073741824) { throw 'Archive expands beyond the 1 GiB size limit.' }
            if ($IsPackage) {
                $allowed = $name -eq 'Client/BJ.zip' -or $name.StartsWith('Server/BeamJoyServer/', [StringComparison]::Ordinal) -or
                    $name.StartsWith('Server/BeamJoyServerHooks/', [StringComparison]::Ordinal) -or
                    $name -match '^(LICENSE(\.md|\.txt)?|COPYING(\.md)?|NOTICE(\.md)?|AUTHORS|CREDITS)$'
                if (-not $allowed) { throw "Unexpected path in overlay package: $name" }
            }
            $stream = $entry.Open()
            $memory = [IO.MemoryStream]::new()
            try {
                $stream.CopyTo($memory)
                $sha = [Security.Cryptography.SHA256]::Create()
                try { $hash = [BitConverter]::ToString($sha.ComputeHash($memory.ToArray())).Replace('-', '').ToLowerInvariant() }
                finally { $sha.Dispose() }
            } finally {
                $memory.Dispose()
                $stream.Dispose()
            }
            $result.Add($name, $hash)
        }
        return ,$result
    } finally { $zip.Dispose() }
}

function Get-ZipEntryBytes([string] $Path, [string] $Name) {
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $entry = $zip.GetEntry($Name)
        if ($null -eq $entry) { throw "Required ZIP file is missing: $Name" }
        $stream = $entry.Open()
        $memory = [IO.MemoryStream]::new()
        try {
            $stream.CopyTo($memory)
            return ,$memory.ToArray()
        } finally { $memory.Dispose(); $stream.Dispose() }
    } finally { $zip.Dispose() }
}

function Get-ZipEntryText([string] $Path, [string] $Name) {
    $bytes = Get-ZipEntryBytes $Path $Name
    try { return [Text.UTF8Encoding]::new($false, $true).GetString($bytes).Trim() }
    catch { throw "ZIP text entry is not valid UTF-8: $Name" }
}

function Assert-OverlayMarker([byte[]] $Bytes, [string] $Name) {
    # Canonical bytes are exactly 64 lowercase ASCII hex digits followed by LF.
    if ($Bytes.Length -ne 65 -or $Bytes[64] -ne 10) { throw "$Name overlay build marker must be exactly 64 lowercase hex bytes followed by LF." }
    for ($index = 0; $index -lt 64; $index++) {
        $value = $Bytes[$index]
        if (-not (($value -ge 48 -and $value -le 57) -or ($value -ge 97 -and $value -le 102))) {
            throw "$Name overlay build marker must be exactly 64 lowercase hex bytes followed by LF."
        }
    }
    return [Text.Encoding]::ASCII.GetString($Bytes, 0, 64)
}

function Assert-ClientZip([string] $Path, [string] $ExpectedVersion, [string] $ExpectedOverlay) {
    $files = Get-ZipFileHashes $Path $false
    if (-not $files.ContainsKey('lua/ge/extensions/beamjoy/buildversion')) { throw 'Client/BJ.zip has an extra directory layer or no BeamJoy buildversion.' }
    if ((Get-ZipEntryText $Path 'lua/ge/extensions/beamjoy/buildversion') -ne $ExpectedVersion) { throw 'Client/BJ.zip buildversion does not match its manifest.' }
    if (-not $files.ContainsKey('lua/ge/extensions/beamjoy/overlaybuild')) { throw 'Client/BJ.zip has no overlay build marker.' }
    $clientOverlay = Assert-OverlayMarker (Get-ZipEntryBytes $Path 'lua/ge/extensions/beamjoy/overlaybuild') 'Client'
    if (-not [string]::Equals($clientOverlay, $ExpectedOverlay, [StringComparison]::Ordinal)) { throw 'Client overlay build marker does not match its manifest.' }
    if (-not @($files.Keys | Where-Object { $_.StartsWith('art/', [StringComparison]::OrdinalIgnoreCase) }).Count) { throw 'Client/BJ.zip has no overlay art assets.' }
    foreach ($mode in @('football', 'escort', 'avalanche')) {
        if (-not @($files.Keys | Where-Object { $_.ToLowerInvariant().Contains($mode) }).Count) { throw "Client/BJ.zip is missing the $mode overlay files." }
    }
}

function Assert-Package([string] $PackagePath, [string] $ManifestFile) {
    if (-not (Test-Path -LiteralPath $PackagePath -PathType Leaf)) { throw "Package ZIP is missing: $PackagePath" }
    if (-not (Test-Path -LiteralPath $ManifestFile -PathType Leaf)) { throw "Package manifest is missing: $ManifestFile" }
    try { $manifest = Get-Content -LiteralPath $ManifestFile -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { throw "Could not parse package manifest: $($_.Exception.Message)" }
    if ($manifest.schema_version -ne 1 -or $manifest.compatibility_status -ne 'confirmed') { throw 'Manifest does not certify a compatible upstream base.' }
    if ($manifest.artifact -ne [IO.Path]::GetFileName($PackagePath)) { throw 'Manifest artifact name does not match the package file.' }
    if ($manifest.overlay_commit -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$' -or $manifest.upstream.commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Manifest must pin full upstream and overlay commits.' }
    if ($manifest.overlay_tree -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { throw 'Manifest must include the verified overlay Git tree SHA.' }
    if ($manifest.upstream.repository -ne 'foodcache3/BeamJoy-Revived' -or $manifest.upstream.archive_sha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'Manifest upstream provenance is invalid.' }
    if ($manifest.buildversions.client -notmatch '^\d+$' -or $manifest.buildversions.server -notmatch '^\d+$') { throw 'Manifest client/server versions are missing or invalid.' }
    if ($manifest.overlay_content_sha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'Manifest overlay content SHA-256 is missing or invalid.' }
    $packageHash = (Get-FileHash -LiteralPath $PackagePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($packageHash -ne $manifest.package_sha256) { throw 'Package SHA-256 does not match its manifest.' }
    $actual = Get-ZipFileHashes $PackagePath $true
    $expected = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($property in $manifest.package_files.PSObject.Properties) { $expected.Add($property.Name, [string]$property.Value) }
    if ($actual.Count -ne $expected.Count) { throw 'Package contents do not match the manifest file list.' }
    foreach ($name in $actual.Keys) {
        if (-not $expected.ContainsKey($name) -or $actual[$name] -ne $expected[$name]) { throw "Package file SHA-256 does not match the manifest: $name" }
    }
    foreach ($required in @('Client/BJ.zip', 'Server/BeamJoyServer/buildversion', 'Server/BeamJoyServer/BeamJoyServer.lua', 'Server/BeamJoyServerHooks')) {
        if ($required -eq 'Server/BeamJoyServerHooks') {
            if (-not @($actual.Keys | Where-Object { $_.StartsWith('Server/BeamJoyServerHooks/', [StringComparison]::Ordinal) }).Count) { throw 'BeamJoyServerHooks is missing.' }
        } elseif (-not $actual.ContainsKey($required)) { throw "Required package file is missing: $required" }
    }
    if ((Get-ZipEntryText $PackagePath 'Server/BeamJoyServer/buildversion') -ne [string]$manifest.buildversions.server) { throw 'Server buildversion does not match its manifest.' }
    $serverOverlay = Assert-OverlayMarker (Get-ZipEntryBytes $PackagePath 'Server/BeamJoyServer/overlaybuild') 'Server'
    if (-not [string]::Equals($serverOverlay, [string]$manifest.overlay_content_sha256, [StringComparison]::Ordinal)) { throw 'Server overlay build marker does not match its manifest.' }
    Assert-ClientZipFromPackage $PackagePath ([string]$manifest.buildversions.client) ([string]$manifest.overlay_content_sha256)
    $clientTemp = Join-Path ([IO.Path]::GetTempPath()) ("beamjoy-overlay-marker-" + [guid]::NewGuid().ToString('N') + '.zip')
    $outer = [IO.Compression.ZipFile]::OpenRead($PackagePath)
    try {
        $entry = $outer.GetEntry('Client/BJ.zip')
        $input = $entry.Open(); $output = [IO.File]::Create($clientTemp)
        try { $input.CopyTo($output) } finally { $output.Dispose(); $input.Dispose() }
    } finally { $outer.Dispose() }
    try {
        $clientOverlay = Assert-OverlayMarker (Get-ZipEntryBytes $clientTemp 'lua/ge/extensions/beamjoy/overlaybuild') 'Client'
        if (-not [string]::Equals($clientOverlay, [string]$manifest.overlay_content_sha256, [StringComparison]::Ordinal)) { throw 'Client overlay build marker does not match the server and manifest.' }
    } finally { Remove-Item -LiteralPath $clientTemp -Force -ErrorAction SilentlyContinue }
    return $manifest
}

function Assert-ClientZipFromPackage([string] $PackagePath, [string] $ExpectedVersion, [string] $ExpectedOverlay) {
    $temp = Join-Path ([IO.Path]::GetTempPath()) ("beamjoy-client-check-" + [guid]::NewGuid().ToString('N') + '.zip')
    $zip = [IO.Compression.ZipFile]::OpenRead($PackagePath)
    try {
        $entry = $zip.GetEntry('Client/BJ.zip')
        if ($null -eq $entry) { throw 'Client/BJ.zip is missing.' }
        $input = $entry.Open()
        $output = [IO.File]::Create($temp)
        try { $input.CopyTo($output) }
        finally { $output.Dispose(); $input.Dispose() }
    } finally { $zip.Dispose() }
    try { Assert-ClientZip $temp $ExpectedVersion $ExpectedOverlay }
    finally { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
}

function Copy-Path([string] $Source, [string] $Destination) {
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Recurse -Force }
    $parent = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $parent)) { throw "Target parent directory is missing: $parent" }
    if ((Get-Item -LiteralPath $Source -Force).PSIsContainer) {
        Copy-Item -LiteralPath $Source -Destination $Destination -Recurse -Force
    } else {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
    }
}

function Remove-Target([string] $Path) {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
}

function Get-TargetPaths([string] $Root) {
    $targets = [ordered]@{}
    foreach ($key in $script:TargetMap.Keys) {
        $targets[$key] = Join-Path $Root ($script:TargetMap[$key] -replace '/', [IO.Path]::DirectorySeparatorChar)
    }
    return $targets
}

function Get-LockName([string] $Root) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Root.ToLowerInvariant()))).Replace('-', '').Substring(0, 24) }
    finally { $sha.Dispose() }
    return "Global\BeamJoyOverlayDeploy-$hash"
}

function New-DeploymentMutex([string] $Name) {
    $security = [System.Security.AccessControl.MutexSecurity]::new()
    $users = [System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::AuthenticatedUserSid, $null)
    $rights = [System.Security.AccessControl.MutexRights]::FullControl
    $rule = [System.Security.AccessControl.MutexAccessRule]::new($users, $rights, [System.Security.AccessControl.AccessControlType]::Allow)
    $security.AddAccessRule($rule)
    $created = $false
    return [System.Threading.MutexAcl]::Create($false, $Name, [ref]$created, $security)
}

function Copy-PackageToStage([string] $PackagePath, [string] $StageRoot) {
    $zip = [IO.Compression.ZipFile]::OpenRead($PackagePath)
    try {
        foreach ($entry in $zip.Entries) {
            if ($entry.FullName.EndsWith('/')) { continue }
            $relative = $entry.FullName -replace '/', [IO.Path]::DirectorySeparatorChar
            $destination = Join-Path $StageRoot $relative
            $fullStage = Get-FullPath $StageRoot
            $fullDestination = [IO.Path]::GetFullPath($destination)
            if (-not $fullDestination.StartsWith($fullStage + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw "Archive path escaped the staging directory: $($entry.FullName)" }
            $parent = Split-Path -Parent $fullDestination
            [IO.Directory]::CreateDirectory($parent) | Out-Null
            $input = $entry.Open()
            $output = [IO.File]::Create($fullDestination)
            try { $input.CopyTo($output) }
            finally { $output.Dispose(); $input.Dispose() }
        }
    } finally { $zip.Dispose() }
}

function Get-FileHashesUnderRoot([string] $Root) {
    $hashes = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    $rootPath = Get-FullPath $Root
    foreach ($file in Get-ChildItem -LiteralPath $rootPath -File -Recurse -Force | Sort-Object FullName) {
        if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Reparse point found in staged package: $($file.FullName)" }
        $relative = $file.FullName.Substring($rootPath.Length).TrimStart([char]92, [char]47) -replace '\\', '/'
        $hashes.Add($relative, (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant())
    }
    return ,$hashes
}

function Assert-StagedPackage([string] $StageRoot, $Manifest) {
    $actual = Get-FileHashesUnderRoot $StageRoot
    $expected = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($property in $Manifest.package_files.PSObject.Properties) { $expected.Add($property.Name, [string]$property.Value) }
    if ($actual.Count -ne $expected.Count) { throw 'Staged package files do not match the manifest list.' }
    foreach ($name in $actual.Keys) {
        if (-not $expected.ContainsKey($name) -or $actual[$name] -ne $expected[$name]) { throw "Staged package SHA-256 does not match the manifest: $name" }
    }
}

function New-Backup([string] $Root, [string] $Backups, [string] $BackupFolder, $Targets) {
    [IO.Directory]::CreateDirectory($BackupFolder) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $BackupFolder 'Components')) | Out-Null
    $components = @()
    foreach ($key in $script:TargetMap.Keys) {
        $target = $Targets[$key]
        $exists = Test-Path -LiteralPath $target
        $backupRelative = "Components/$key"
        if ($exists) {
            Copy-Path $target (Join-Path $BackupFolder ($backupRelative -replace '/', [IO.Path]::DirectorySeparatorChar))
        }
        $components += [pscustomobject]@{
            key = $key
            relative_target = $script:TargetMap[$key]
            backup_relative = $backupRelative
            existed_before = [bool]$exists
            original_sha256 = if ($exists) { Get-TreeHash $target } else { $null }
            installed_sha256 = $null
        }
    }
    $record = [pscustomobject]@{
        schema_version = 1
        server_root = $Root
        state = 'prepared'
        created_utc = [DateTime]::UtcNow.ToString('o')
        components = $components
    }
    $record | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $BackupFolder 'backup.json') -Encoding UTF8
    return $record
}

function Restore-Backup([string] $Root, [string] $BackupFolder, $Record, $Targets) {
    foreach ($component in $Record.components) {
        $key = [string]$component.key
        if (-not $script:TargetMap.Contains($key) -or $component.relative_target -ne $script:TargetMap[$key] -or $component.backup_relative -ne "Components/$key") { throw 'Backup contains an unexpected target or backup path.' }
        $target = $Targets[$key]
        Remove-Target $target
        if ($component.existed_before) {
            $saved = Join-Path $BackupFolder ([string]$component.backup_relative -replace '/', [IO.Path]::DirectorySeparatorChar)
            if (-not (Test-Path -LiteralPath $saved)) { throw "Original component is missing from backup: $key" }
            Copy-Path $saved $target
            if ((Get-TreeHash $target) -ne $component.original_sha256) { throw "Restored component hash mismatch: $key" }
        }
    }
}

function Invoke-Install([string] $Root, [string] $Backups, [string] $Package, [string] $ManifestFile, $Targets) {
    $manifest = Assert-Package $Package $ManifestFile
    $id = [guid]::NewGuid().ToString('N')
    $backupFolder = Join-Path $Backups ("BeamJoyOverlay-" + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ') + "-$id")
    $stage = Join-Path $Root (".beamjoy-overlay-stage-$id")
    $stageContents = Join-Path $stage 'extracted'
    $stagedHashes = @{}
    $oldPaths = [Collections.Generic.List[string]]::new()
    if (-not $Apply) {
        Write-Output "Validated package $($manifest.package_sha256) for $Root."
        Write-Output "Targets: $($TargetMap.Values -join ', ')"
        Write-Output "Backup would be created outside ServerRoot at: $backupFolder"
        Write-Output 'Dry run only. Pass -Apply -ConfirmServerStopped to install.'
        return
    }
    if (-not $ConfirmServerStopped) { throw 'Installing requires -ConfirmServerStopped after you have stopped this server.' }
    Assert-ServerStopped $Root
    $mutex = New-DeploymentMutex (Get-LockName $Root)
    $ownsMutex = $false
    try {
        try { $ownsMutex = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { throw 'A previous deployment ended while holding the lock; inspect the server and backup before retrying.' }
        if (-not $ownsMutex) { throw 'Another install or rollback is already running for this ServerRoot.' }
        $record = New-Backup $Root $Backups $backupFolder $Targets
        try {
            [IO.Directory]::CreateDirectory($stage) | Out-Null
            $packageSnapshot = Join-Path $stage 'BeamJoy-Overlay.input.zip'
            [IO.File]::Copy($Package, $packageSnapshot)
            if ((Get-FileHash -LiteralPath $packageSnapshot -Algorithm SHA256).Hash.ToLowerInvariant() -ne $manifest.package_sha256) {
                throw 'Package changed after validation; refusing to install.'
            }
            [IO.Directory]::CreateDirectory($stageContents) | Out-Null
            Copy-PackageToStage $packageSnapshot $stageContents
            Assert-StagedPackage $stageContents $manifest
            foreach ($key in $script:TargetMap.Keys) {
                $relativeStage = switch ($key) {
                    'client' { 'Client/BJ.zip' }
                    'server' { 'Server/BeamJoyServer' }
                    'hooks' { 'Server/BeamJoyServerHooks' }
                }
                $stagedHashes[$key] = Get-TreeHash (Join-Path $stageContents ($relativeStage -replace '/', [IO.Path]::DirectorySeparatorChar))
            }
            Assert-ServerStopped $Root
            foreach ($key in $script:TargetMap.Keys) {
                $relativeStage = switch ($key) {
                    'client' { 'Client/BJ.zip' }
                    'server' { 'Server/BeamJoyServer' }
                    'hooks' { 'Server/BeamJoyServerHooks' }
                }
                $stagedPath = Join-Path $stageContents ($relativeStage -replace '/', [IO.Path]::DirectorySeparatorChar)
                $target = $Targets[$key]
                if (-not (Test-Path -LiteralPath $stagedPath)) { throw "Staged component is missing: $key" }
                $oldPath = "$target.overlay-old-$id"
                if (Test-Path -LiteralPath $oldPath) { throw "Unexpected staging target exists: $oldPath" }
                if (Test-Path -LiteralPath $target) {
                    Move-Item -LiteralPath $target -Destination $oldPath
                    $oldPaths.Add($oldPath)
                }
                try { Move-Item -LiteralPath $stagedPath -Destination $target }
                catch {
                    if (Test-Path -LiteralPath $oldPath) { Move-Item -LiteralPath $oldPath -Destination $target }
                    throw
                }
                if ((Get-TreeHash $target) -ne $stagedHashes[$key]) { throw "Installed component hash differs from the verified stage: $key" }
                if ($env:BEAMJOY_OVERLAY_TEST_FAIL_AFTER_COMPONENT -eq $key) {
                    if ($Root -notmatch '[\\/]BeamJoy-Overlay-Deploy-Test-[^\\/]+[\\/]fixture-server$') {
                        throw 'The fixture failure injection is restricted to a disposable test server path.'
                    }
                    throw "Injected fixture failure after replacing $key."
                }
            }
            foreach ($oldPath in $oldPaths) { Remove-Target $oldPath }
            foreach ($component in $record.components) {
                $key = [string]$component.key
                $component.installed_sha256 = Get-TreeHash $Targets[$key]
                if ($component.installed_sha256 -ne $stagedHashes[$key]) { throw "Installed component changed after verification: $key" }
            }
            $record.state = 'installed'
            $record | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $backupFolder 'backup.json') -Encoding UTF8
            Write-Output "Installed verified overlay components. Backup: $backupFolder"
        } catch {
            $installError = $_
            try { Restore-Backup $Root $backupFolder $record $Targets }
            catch { throw "Install failed ($($installError.Exception.Message)); automatic restore also failed ($($_.Exception.Message)). Keep the backup and inspect only the three BeamJoy targets." }
            foreach ($oldPath in $oldPaths) { Remove-Target $oldPath }
            $record.state = 'rolled_back_after_failure'
            $record | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $backupFolder 'backup.json') -Encoding UTF8
            throw "Install failed; original components were restored. Backup retained at $backupFolder. $($installError.Exception.Message)"
        } finally {
            if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
        }
    } finally {
        if ($ownsMutex) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Invoke-Rollback([string] $Root, [string] $Backups, [string] $SelectedBackup, $Targets) {
    if ([string]::IsNullOrWhiteSpace($SelectedBackup)) { throw '-BackupPath is required for rollback.' }
    $folder = Get-FullPath $SelectedBackup
    if ([IO.Path]::GetDirectoryName($folder) -ne $Backups -or -not [IO.Path]::GetFileName($folder).StartsWith('BeamJoyOverlay-', [StringComparison]::Ordinal)) {
        throw 'BackupPath must be one direct BeamJoyOverlay-* child of BackupRoot.'
    }
    $recordPath = Join-Path $folder 'backup.json'
    Assert-NoReparseTree $folder
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) { throw 'Backup record does not exist.' }
    $record = Get-Content -LiteralPath $recordPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($record.schema_version -ne 1 -or $record.state -ne 'installed' -or $record.server_root -ne $Root) { throw 'Backup does not describe a completed install for this exact ServerRoot.' }
    foreach ($component in $record.components) {
        $key = [string]$component.key
        if (-not $script:TargetMap.Contains($key) -or $component.relative_target -ne $script:TargetMap[$key] -or $component.backup_relative -ne "Components/$key") { throw 'Backup contains an unexpected target or backup path.' }
        $target = $Targets[$key]
        if (-not (Test-Path -LiteralPath $target) -or (Get-TreeHash $target) -ne $component.installed_sha256) {
            throw "Current component changed since installation; refusing to overwrite it during rollback: $key"
        }
        if ($component.existed_before) {
            $saved = Join-Path $folder ([string]$component.backup_relative -replace '/', [IO.Path]::DirectorySeparatorChar)
            if (-not (Test-Path -LiteralPath $saved) -or (Get-TreeHash $saved) -ne $component.original_sha256) { throw "Original backup is missing or corrupt: $key" }
        }
    }
    if (-not $Apply) {
        Write-Output "Validated rollback of $folder for $Root."
        Write-Output 'Dry run only. Pass -Apply -ConfirmServerStopped to restore the three BeamJoy components.'
        return
    }
    if (-not $ConfirmServerStopped) { throw 'Rollback requires -ConfirmServerStopped after you have stopped this server.' }
    Assert-ServerStopped $Root
    $mutex = New-DeploymentMutex (Get-LockName $Root)
    $ownsMutex = $false
    try {
        try { $ownsMutex = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { throw 'A previous deployment ended while holding the lock; inspect the server and backup before retrying.' }
        if (-not $ownsMutex) { throw 'Another install or rollback is already running for this ServerRoot.' }
        $stage = Join-Path $Root ('.beamjoy-overlay-rollback-' + [guid]::NewGuid().ToString('N'))
        [IO.Directory]::CreateDirectory($stage) | Out-Null
        try {
            foreach ($component in $record.components) {
                $key = [string]$component.key
                if ($component.existed_before) {
                    Copy-Path (Join-Path $folder ([string]$component.backup_relative -replace '/', [IO.Path]::DirectorySeparatorChar)) (Join-Path $stage $key)
                }
                Copy-Path $Targets[$key] (Join-Path $stage ("current-$key"))
            }
            Assert-ServerStopped $Root
            try {
                foreach ($component in $record.components) {
                    $key = [string]$component.key
                    Remove-Target $Targets[$key]
                    if ($component.existed_before) { Copy-Path (Join-Path $stage $key) $Targets[$key] }
                }
                foreach ($component in $record.components) {
                    $key = [string]$component.key
                    if ($component.existed_before) {
                        if ((Get-TreeHash $Targets[$key]) -ne $component.original_sha256) { throw "Rollback verification failed for $key" }
                    } elseif (Test-Path -LiteralPath $Targets[$key]) { throw "Rollback left a new component behind: $key" }
                }
            } catch {
                $rollbackError = $_
                foreach ($component in $record.components) {
                    $key = [string]$component.key
                    $current = Join-Path $stage ("current-$key")
                    if (Test-Path -LiteralPath $current) {
                        Copy-Path $current $Targets[$key]
                        if ((Get-TreeHash $Targets[$key]) -ne $component.installed_sha256) { throw "Rollback recovery could not restore the installed component: $key" }
                    }
                }
                throw "Rollback failed; the installed overlay was restored. $($rollbackError.Exception.Message)"
            }
            $record.state = 'rolled_back'
            $record | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $recordPath -Encoding UTF8
            Write-Output "Rollback completed from backup: $folder"
        } finally {
            if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
        }
    } finally {
        if ($ownsMutex) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

try {
    $rootPath = Get-FullPath $ServerRoot
    $backupRootPath = Get-FullPath $BackupRoot
    Assert-ServerLayout $rootPath $backupRootPath
    $targetPaths = Get-TargetPaths $rootPath
    if ($Action -eq 'Install') {
        if ([string]::IsNullOrWhiteSpace($ArtifactPath) -or [string]::IsNullOrWhiteSpace($ManifestPath)) { throw '-ArtifactPath and -ManifestPath are required for install.' }
        $package = Get-FullPath $ArtifactPath
        $manifest = Get-FullPath $ManifestPath
        Invoke-Install $rootPath $backupRootPath $package $manifest $targetPaths
    } else {
        Invoke-Rollback $rootPath $backupRootPath $BackupPath $targetPaths
    }
} catch {
    Write-Error -ErrorRecord $_
    exit 1
}

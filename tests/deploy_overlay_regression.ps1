$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression.FileSystem

$repoRoot = Split-Path -Parent $PSScriptRoot
$deployScript = Join-Path $repoRoot 'scripts/Deploy-Overlay.ps1'
$pwsh = Join-Path $PSHOME 'pwsh.exe'
$testRoot = Join-Path $env:TEMP ('BeamJoy-Overlay-Deploy-Test-' + [guid]::NewGuid().ToString('N'))
$serverRoot = Join-Path $testRoot 'fixture-server'
$backupRoot = Join-Path $testRoot 'backups'
$artifactRoot = Join-Path $testRoot 'artifact'
$packageRoot = Join-Path $testRoot 'package-tree'
$packagePath = Join-Path $artifactRoot 'BeamJoy-Overlay.zip'
$manifestPath = Join-Path $artifactRoot 'BeamJoy-Overlay.manifest.json'
$traversalEntry = 'Server/BeamJoyServer/../../../../../outside.txt'

function Assert-True([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

function Get-OverlayMarkerVector([string] $Transform) {
    $id = 'a' * 64
    $canonical = [Text.Encoding]::ASCII.GetBytes($id + "`n")
    switch ($Transform) {
        'canonical' { return ,$canonical }
        'no-final-lf' { return ,[Text.Encoding]::ASCII.GetBytes($id) }
        'crlf' { return ,[Text.Encoding]::ASCII.GetBytes($id + "`r`n") }
        'leading-space' { return ,[Text.Encoding]::ASCII.GetBytes(' ' + $id + "`n") }
        'trailing-tab' { return ,[Text.Encoding]::ASCII.GetBytes($id + "`t`n") }
        'nbsp' { return ,[Text.Encoding]::UTF8.GetBytes($id + [char]0x00a0 + "`n") }
        'utf8-bom' { return ,([byte[]]@(0xef, 0xbb, 0xbf) + $canonical) }
        'utf16le' { return ,([Text.Encoding]::Unicode.GetPreamble() + [Text.Encoding]::Unicode.GetBytes($id + "`n")) }
        'utf16be' { $encoding = [Text.Encoding]::BigEndianUnicode; return ,($encoding.GetPreamble() + $encoding.GetBytes($id + "`n")) }
        'utf32le' { $encoding = [Text.UTF32Encoding]::new($false, $true); return ,($encoding.GetPreamble() + $encoding.GetBytes($id + "`n")) }
        'utf32be' { $encoding = [Text.UTF32Encoding]::new($true, $true); return ,($encoding.GetPreamble() + $encoding.GetBytes($id + "`n")) }
        'nul' { return ,[Text.Encoding]::ASCII.GetBytes(('a' * 32) + [char]0 + ('a' * 32) + "`n") }
        'uppercase' { return ,[Text.Encoding]::ASCII.GetBytes(('A' * 64) + "`n") }
        'short' { return ,[Text.Encoding]::ASCII.GetBytes(('a' * 63) + "`n") }
        'long' { return ,[Text.Encoding]::ASCII.GetBytes(('a' * 65) + "`n") }
        default { throw "Unknown overlay marker vector: $Transform" }
    }
}

function Write-Fixture([string] $Path, [string] $Value) {
    $parent = Split-Path -Parent $Path
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    [IO.File]::WriteAllText($Path, $Value, [Text.Encoding]::UTF8)
}

function Read-Fixture([string] $Path) {
    return [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
}

function Get-PackageFileHashes([string] $Path) {
    $files = [ordered]@{}
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        foreach ($entry in $zip.Entries) {
            if ($entry.FullName.EndsWith('/')) { continue }
            $stream = $entry.Open()
            $memory = [IO.MemoryStream]::new()
            try {
                $stream.CopyTo($memory)
                $sha = [Security.Cryptography.SHA256]::Create()
                try { $files[$entry.FullName] = [BitConverter]::ToString($sha.ComputeHash($memory.ToArray())).Replace('-', '').ToLowerInvariant() }
                finally { $sha.Dispose() }
            } finally {
                $memory.Dispose()
                $stream.Dispose()
            }
        }
    } finally { $zip.Dispose() }
    return $files
}

function New-TestPackage([bool] $Malicious = $false, [string] $ClientMarker, [string] $ServerMarker, [bool] $ClientMarkerUtf16Le = $false, [bool] $ServerMarkerUtf16Le = $false, [byte[]] $ClientMarkerBytes = $null, [byte[]] $ServerMarkerBytes = $null) {
    $fixtureOverlayId = ('a' * 64)
    if (-not $ClientMarker) { $ClientMarker = $fixtureOverlayId }
    if (-not $ServerMarker) { $ServerMarker = $fixtureOverlayId }
    if (Test-Path $packageRoot) { Remove-Item -LiteralPath $packageRoot -Recurse -Force }
    if (Test-Path $artifactRoot) { Remove-Item -LiteralPath $artifactRoot -Recurse -Force }
    [IO.Directory]::CreateDirectory($artifactRoot) | Out-Null
    Write-Fixture (Join-Path $packageRoot 'Client/BJ.zip') 'placeholder'
    $innerPath = Join-Path $packageRoot 'Client/BJ.zip'
    Remove-Item -LiteralPath $innerPath -Force
    $inner = [IO.Compression.ZipFile]::Open($innerPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($entry in @{
            'lua/ge/extensions/beamjoy/buildversion' = '2793'
            'lua/ge/extensions/beamjoy/overlaybuild' = $ClientMarker
            'art/fixture.bin' = 'test asset'
            'footballRunner.lua' = 'football'
            'escortRunner.lua' = 'escort'
            'avalancheRunner.lua' = 'avalanche'
        }.GetEnumerator()) {
            $zipEntry = $inner.CreateEntry($entry.Key)
            if ($entry.Key -eq 'lua/ge/extensions/beamjoy/overlaybuild' -and $null -ne $ClientMarkerBytes) {
                $stream = $zipEntry.Open()
                try { $stream.Write($ClientMarkerBytes, 0, $ClientMarkerBytes.Length) } finally { $stream.Dispose() }
            } elseif (($entry.Key -eq 'lua/ge/extensions/beamjoy/overlaybuild' -and $ClientMarkerUtf16Le) -or
                ($entry.Key -eq 'Server/BeamJoyServer/overlaybuild' -and $ServerMarkerUtf16Le)) {
                $stream = $zipEntry.Open()
                try {
                    $encoding = [Text.Encoding]::Unicode
                    $stream.Write($encoding.GetPreamble(), 0, $encoding.GetPreamble().Length)
                    $bytes = $encoding.GetBytes($entry.Value)
                    $stream.Write($bytes, 0, $bytes.Length)
                } finally { $stream.Dispose() }
            } else {
                $writer = [IO.StreamWriter]::new($zipEntry.Open(), [Text.UTF8Encoding]::new($false))
                try { $writer.Write($(if ($entry.Key -eq 'lua/ge/extensions/beamjoy/overlaybuild') { $entry.Value + "`n" } else { $entry.Value })) } finally { $writer.Dispose() }
            }
        }
    } finally { $inner.Dispose() }

    Write-Fixture (Join-Path $packageRoot 'Server/BeamJoyServer/buildversion') '2511'
    $serverMarkerPath = Join-Path $packageRoot 'Server/BeamJoyServer/overlaybuild'
    if ($null -ne $ServerMarkerBytes) {
        [IO.Directory]::CreateDirectory((Split-Path -Parent $serverMarkerPath)) | Out-Null
        [IO.File]::WriteAllBytes($serverMarkerPath, $ServerMarkerBytes)
    } elseif ($ServerMarkerUtf16Le) {
        [IO.Directory]::CreateDirectory((Split-Path -Parent $serverMarkerPath)) | Out-Null
        $encoding = [Text.Encoding]::Unicode
        $markerBytes = $encoding.GetPreamble() + $encoding.GetBytes($ServerMarker + "`n")
        [IO.File]::WriteAllBytes($serverMarkerPath, $markerBytes)
    } else { [IO.File]::WriteAllBytes($serverMarkerPath, [Text.Encoding]::ASCII.GetBytes($ServerMarker + "`n")) }
    Write-Fixture (Join-Path $packageRoot 'Server/BeamJoyServer/BeamJoyServer.lua') 'overlay server'
    Write-Fixture (Join-Path $packageRoot 'Server/BeamJoyServer/new.lua') 'new server file'
    Write-Fixture (Join-Path $packageRoot 'Server/BeamJoyServerHooks/hook.lua') 'original hook'
    if ($Malicious) {
        Remove-Item -LiteralPath $packagePath -Force -ErrorAction SilentlyContinue
        $zip = [IO.Compression.ZipFile]::Open($packagePath, [IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($file in Get-ChildItem -LiteralPath $packageRoot -File -Recurse) {
                $rel = [IO.Path]::GetRelativePath($packageRoot, $file.FullName) -replace '\\', '/'
                [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $file.FullName, $rel) | Out-Null
            }
            $zip.CreateEntry($traversalEntry) | Out-Null
        } finally { $zip.Dispose() }
    } else {
        if (Test-Path $packagePath) { Remove-Item -LiteralPath $packagePath -Force }
        [IO.Compression.ZipFile]::CreateFromDirectory($packageRoot, $packagePath)
    }

    $files = Get-PackageFileHashes $packagePath

    $packageHash = (Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash.ToLowerInvariant()
    $manifest = [ordered]@{
        schema_version = 1
        artifact = 'BeamJoy-Overlay.zip'
        package_sha256 = $packageHash
        compatibility_status = 'confirmed'
        upstream = @{
            repository = 'foodcache3/BeamJoy-Revived'
            commit = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
            archive_sha256 = ('c' * 64)
        }
        overlay_commit = ('b' * 64)
        overlay_tree = ('c' * 64)
        overlay_content_sha256 = $fixtureOverlayId
        buildversions = @{ client = '2793'; server = '2511' }
        package_files = $files
    }
    $manifest | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
}

function Invoke-Deploy([string] $Mode, [string[]] $Extra = @()) {
    $arguments = @('-NoProfile', '-File', $deployScript, '-Action', $Mode, '-ServerRoot', $serverRoot, '-BackupRoot', $backupRoot)
    if ($Mode -eq 'Install') { $arguments += @('-ArtifactPath', $packagePath, '-ManifestPath', $manifestPath) }
    $arguments += $Extra
    $output = & $pwsh @arguments 2>&1
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
}

function Get-RootLockName([string] $Root) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Root.ToLowerInvariant()))).Replace('-', '').Substring(0, 24) }
    finally { $sha.Dispose() }
    return "Global\BeamJoyOverlayDeploy-$hash"
}

try {
    [IO.Directory]::CreateDirectory($testRoot) | Out-Null
    [IO.Directory]::CreateDirectory($backupRoot) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $serverRoot 'Resources/Client')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $serverRoot 'Resources/Server/BeamJoyServer')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $serverRoot 'Resources/Server/BeamJoyServerHooks')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $serverRoot 'Resources/Mods/ThirdParty')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $serverRoot 'BeamJoyData')) | Out-Null
    Write-Fixture (Join-Path $serverRoot 'Resources/Client/BJ.zip') 'old client package'
    Write-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/buildversion') 'old server version'
    Write-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/BeamJoyServer.lua') 'old server entry'
    Write-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServerHooks/hook.lua') 'old hook'
    Write-Fixture (Join-Path $serverRoot 'Resources/Mods/ThirdParty/mod.lua') 'third party mod'
    Write-Fixture (Join-Path $serverRoot 'BeamJoyData/leaderboard.db') 'leaderboards sentinel'
    Write-Fixture (Join-Path $serverRoot 'ServerConfig.toml') 'config sentinel'
    New-TestPackage

    $dryRun = Invoke-Deploy 'Install'
    Assert-True ($dryRun.ExitCode -eq 0) "Install dry-run failed: $($dryRun.Output)"
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/BeamJoyServer.lua')) -eq 'old server entry') 'Dry-run changed the fixture server.'
    Assert-True (@(Get-ChildItem -LiteralPath $backupRoot -Force).Count -eq 0) 'Dry-run created a backup.'

    foreach ($line in Get-Content -LiteralPath (Join-Path $PSScriptRoot 'overlay_marker_vectors.tsv') -Encoding UTF8) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $vectorName, $transform, $expectedText = $line.Split('|')
        $expectedValid = $expectedText -eq 'true'
        $markerBytes = Get-OverlayMarkerVector $transform
        New-TestPackage $false $null $null $false $false $markerBytes (Get-OverlayMarkerVector 'canonical')
        $clientVectorResult = Invoke-Deploy 'Install'
        Assert-True (($clientVectorResult.ExitCode -eq 0) -eq $expectedValid) "Client marker vector '$vectorName' had unexpected result: $($clientVectorResult.Output)"
        New-TestPackage $false $null $null $false $false (Get-OverlayMarkerVector 'canonical') $markerBytes
        $serverVectorResult = Invoke-Deploy 'Install'
        Assert-True (($serverVectorResult.ExitCode -eq 0) -eq $expectedValid) "Server marker vector '$vectorName' had unexpected result: $($serverVectorResult.Output)"
    }
    New-TestPackage

    $badHash = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $badHash.package_sha256 = '0' * 64
    $badHash | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    $badDigestResult = Invoke-Deploy 'Install'
    Assert-True ($badDigestResult.ExitCode -ne 0 -and $badDigestResult.Output.Contains('SHA-256')) 'A bad package digest was accepted.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Client/BJ.zip')) -eq 'old client package') 'Bad digest changed the server.'
    New-TestPackage

    $badOverlayId = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $badOverlayId.overlay_content_sha256 = ('f' * 64)
    $badOverlayId | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    $badOverlayIdResult = Invoke-Deploy 'Install'
    Assert-True ($badOverlayIdResult.ExitCode -ne 0 -and $badOverlayIdResult.Output.Contains('overlay build marker')) 'Mismatched overlay IDs were accepted.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Client/BJ.zip')) -eq 'old client package') 'Bad overlay ID changed the server.'
    New-TestPackage

    New-TestPackage $false ('A' * 64) ('a' * 64)
    $uppercaseClientResult = Invoke-Deploy 'Install'
    Assert-True ($uppercaseClientResult.ExitCode -ne 0 -and $uppercaseClientResult.Output.Contains('overlay build marker')) 'An uppercase client marker was accepted.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Client/BJ.zip')) -eq 'old client package') 'Uppercase client marker changed the server.'

    New-TestPackage $false ('a' * 64) ('A' * 64)
    $uppercaseServerResult = Invoke-Deploy 'Install'
    Assert-True ($uppercaseServerResult.ExitCode -ne 0 -and $uppercaseServerResult.Output.Contains('overlay build marker')) 'An uppercase server marker was accepted.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Client/BJ.zip')) -eq 'old client package') 'Uppercase server marker changed the server.'

    New-TestPackage $false $null $null $true $false
    $utf16ClientResult = Invoke-Deploy 'Install'
    Assert-True ($utf16ClientResult.ExitCode -ne 0 -and $utf16ClientResult.Output.Contains('overlay build marker')) 'A UTF-16LE client marker was accepted.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Client/BJ.zip')) -eq 'old client package') 'UTF-16LE client marker changed the server.'

    New-TestPackage $false $null $null $false $true
    $utf16ServerResult = Invoke-Deploy 'Install'
    Assert-True ($utf16ServerResult.ExitCode -ne 0 -and $utf16ServerResult.Output.Contains('overlay build marker')) 'A UTF-16LE server marker was accepted.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Client/BJ.zip')) -eq 'old client package') 'UTF-16LE server marker changed the server.'
    New-TestPackage

    New-TestPackage $true
    $unsafePackageFiles = Get-PackageFileHashes $packagePath
    Assert-True ($unsafePackageFiles.Contains($traversalEntry)) 'The fixture ZIP writer did not preserve its traversal entry.'
    $unsafeResult = Invoke-Deploy 'Install'
    Assert-True ($unsafeResult.ExitCode -ne 0) "A ZIP containing a traversal path was accepted: $($unsafeResult.Output)"
    $pathRejected = $unsafeResult.Output.Contains('Unsafe archive path') -or $unsafeResult.Output.Contains('Archive path is not safe for Windows')
    Assert-True $pathRejected "The traversal ZIP was rejected for an unexpected reason: $($unsafeResult.Output)"
    Assert-True (-not (Test-Path (Join-Path $testRoot 'outside.txt'))) 'A malicious archive created a file outside staging.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/BeamJoyServer.lua')) -eq 'old server entry') 'A malicious archive changed the server.'
    New-TestPackage

    $badRoot = & $pwsh -NoProfile -File $deployScript -Action Install -ServerRoot $testRoot -BackupRoot $backupRoot -ArtifactPath $packagePath -ManifestPath $manifestPath 2>&1
    Assert-True ($LASTEXITCODE -ne 0) 'An invalid server root was accepted.'

    $lockHelper = Join-Path $testRoot 'hold-lock.ps1'
    $readyPath = Join-Path $testRoot 'lock-ready'
    $releasePath = Join-Path $testRoot 'lock-release'
    $normalizedServerRoot = [IO.Path]::GetFullPath($serverRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $lockName = Get-RootLockName $normalizedServerRoot
    $lockSource = @'
param($Name, $Ready, $Release)
Add-Type -AssemblyName System.Threading.AccessControl
$security = [System.Security.AccessControl.MutexSecurity]::new()
$users = [System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::AuthenticatedUserSid, $null)
$rights = [System.Security.AccessControl.MutexRights]::FullControl
$rule = [System.Security.AccessControl.MutexAccessRule]::new($users, $rights, [System.Security.AccessControl.AccessControlType]::Allow)
$security.AddAccessRule($rule)
$created = $false
$mutex = [System.Threading.MutexAcl]::Create($false, $Name, [ref]$created, $security)
$mutex.WaitOne() | Out-Null
[IO.File]::WriteAllText($Ready, 'ready')
while (-not (Test-Path -LiteralPath $Release)) { Start-Sleep -Milliseconds 50 }
$mutex.ReleaseMutex()
$mutex.Dispose()
'@
    [IO.File]::WriteAllText($lockHelper, $lockSource, [Text.Encoding]::UTF8)
    $lockProcess = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-File', $lockHelper, $lockName, $readyPath, $releasePath) -PassThru -WindowStyle Hidden
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        while (-not (Test-Path -LiteralPath $readyPath) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
        Assert-True (Test-Path -LiteralPath $readyPath) 'The lock fixture did not acquire its mutex.'
        $locked = Invoke-Deploy 'Install' @('-Apply', '-ConfirmServerStopped')
        Assert-True ($locked.ExitCode -ne 0 -and $locked.Output.Contains('Another install or rollback is already running')) "A second install was not blocked by the mutex: $($locked.Output)"
        Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/BeamJoyServer.lua')) -eq 'old server entry') 'The parallel install changed the server.'
    } finally {
        [IO.File]::WriteAllText($releasePath, 'release')
        $lockProcess.WaitForExit(10000) | Out-Null
        if (-not $lockProcess.HasExited) { Stop-Process -Id $lockProcess.Id -Force }
    }

    $env:BEAMJOY_OVERLAY_TEST_FAIL_AFTER_COMPONENT = 'client'
    try { $partialInstall = Invoke-Deploy 'Install' @('-Apply', '-ConfirmServerStopped') }
    finally { Remove-Item Env:BEAMJOY_OVERLAY_TEST_FAIL_AFTER_COMPONENT -ErrorAction SilentlyContinue }
    Assert-True ($partialInstall.ExitCode -ne 0 -and $partialInstall.Output.Contains('original components were restored')) 'The injected partial install did not report an automatic restore.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Client/BJ.zip')) -eq 'old client package') 'Partial failure left the client component replaced.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/BeamJoyServer.lua')) -eq 'old server entry') 'Partial failure changed the server component.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServerHooks/hook.lua')) -eq 'old hook') 'Partial failure changed the hooks component.'
    Assert-True (@(Get-ChildItem -LiteralPath (Join-Path $serverRoot 'Resources') -Recurse -Force | Where-Object { $_.Name -like '*.overlay-old-*' }).Count -eq 0) 'Partial failure left a temporary old target under Resources.'

    $install = Invoke-Deploy 'Install' @('-Apply', '-ConfirmServerStopped')
    Assert-True ($install.ExitCode -eq 0) "Install failed: $($install.Output)"
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/BeamJoyServer.lua')) -eq 'overlay server') 'Server overlay was not installed.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServerHooks/hook.lua')) -eq 'original hook') 'Hooks component was not installed.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Mods/ThirdParty/mod.lua')) -eq 'third party mod') 'Third-party mod was changed.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'BeamJoyData/leaderboard.db')) -eq 'leaderboards sentinel') 'BeamJoyData was changed.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'ServerConfig.toml')) -eq 'config sentinel') 'Server configuration was changed.'
    $backupMatch = [regex]::Match($install.Output, 'Backup: ([^\r\n]+)')
    Assert-True $backupMatch.Success "Install did not print its backup path: $($install.Output)"
    $selectedBackup = $backupMatch.Groups[1].Value.Trim()

    $rollbackDryRun = Invoke-Deploy 'Rollback' @('-BackupPath', $selectedBackup)
    Assert-True ($rollbackDryRun.ExitCode -eq 0) "Rollback dry-run failed: $($rollbackDryRun.Output)"
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/BeamJoyServer.lua')) -eq 'overlay server') 'Rollback dry-run changed the installation.'
    $rollback = Invoke-Deploy 'Rollback' @('-BackupPath', $selectedBackup, '-Apply', '-ConfirmServerStopped')
    Assert-True ($rollback.ExitCode -eq 0) "Rollback failed: $($rollback.Output)"
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Client/BJ.zip')) -eq 'old client package') 'Client component was not restored.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServer/BeamJoyServer.lua')) -eq 'old server entry') 'Server component was not restored.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Server/BeamJoyServerHooks/hook.lua')) -eq 'old hook') 'Hooks component was not restored.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'Resources/Mods/ThirdParty/mod.lua')) -eq 'third party mod') 'Rollback changed a third-party mod.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'BeamJoyData/leaderboard.db')) -eq 'leaderboards sentinel') 'Rollback changed BeamJoyData.'
    Assert-True ((Read-Fixture (Join-Path $serverRoot 'ServerConfig.toml')) -eq 'config sentinel') 'Rollback changed configuration.'

    Write-Output 'Deploy fixture checks passed: dry-run, digest/path rejection, parallel lock, install, preservation, and rollback.'
} finally {
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}

#requires -Version 7.0
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
[CmdletBinding()]
param(
    [string]$ProfilePath,
    [string]$SourcePath,
    [switch]$CloneIfMissing
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Firmware.psm1') -Force
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
if (-not $ProfilePath) { $ProfilePath = Join-Path $root 'profiles\openhcl\limiar-reference.json' }
if (-not $SourcePath) { $SourcePath = Join-Path $root '.limiar\sources\mu-msvm-26.0.36' }

function Resolve-ProjectPath {
    param([string]$Path)
    return Resolve-LimiarFirmwarePath -Path $Path -ProjectRoot $root
}

function Invoke-Git {
    param([string[]]$Arguments)
    $output = @(& git @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "git failed: $($output -join [Environment]::NewLine)" }
    return $output
}

$pinFile = Resolve-ProjectPath (Join-Path $root 'runtime\openhcl.json')
$pin = Get-Content -LiteralPath $pinFile -Raw | ConvertFrom-Json -AsHashtable
if ($pin.schema_version -ne 1 -or $pin.execution -cne 'hyperv_native_vtl2' -or
    $pin.recipe -cne 'x64' -or $pin.mu_msvm.revision -cnotmatch '\A[a-f0-9]{40}\z' -or
    $pin.mu_msvm.repository -cne 'https://github.com/microsoft/mu_msvm.git') {
    throw 'Unsupported OpenHCL firmware pin'
}

if (-not (Test-Path -LiteralPath $SourcePath)) {
    if (-not $CloneIfMissing) {
        throw "mu_msvm source checkout not found at $SourcePath. Re-run with -CloneIfMissing to clone pinned $($pin.mu_msvm.tag) ($($pin.mu_msvm.revision))."
    }
    $sourceParent = Split-Path -Parent $SourcePath
    if (-not (Test-Path -LiteralPath $sourceParent)) {
        [void][IO.Directory]::CreateDirectory($sourceParent)
    }
    Write-Host "Cloning pinned microsoft/mu_msvm ($($pin.mu_msvm.tag)) into $SourcePath..."
    [void](Invoke-Git @('-c', 'core.longpaths=true', 'clone', '--no-checkout', '--filter=blob:none', '--', $pin.mu_msvm.repository, $SourcePath))
    [void](Invoke-Git @('-C', $SourcePath, 'checkout', '--detach', $pin.mu_msvm.revision))
}

$source = Resolve-ProjectPath $SourcePath
$profileFile = Resolve-ProjectPath $ProfilePath
$profileText = Get-Content -LiteralPath $profileFile -Raw
$profile = $profileText | ConvertFrom-Json -AsHashtable
$files = ConvertTo-LimiarFirmwareFiles $profile

$patch = Resolve-ProjectPath (Join-Path $root $pin.mu_msvm.patch)
$platformPatch = if ($profile.acpi.Contains('preferred_pm_profile') -or $profile.acpi.Contains('low_power_s0_idle_capable')) {
    Resolve-ProjectPath (Join-Path $root $pin.mu_msvm.platform_patch)
} else { $null }
$acpiPatchOptions = @('profile_replacement_headers', 'waet_enabled', 'hibernate_enabled',
    'legacy_timer_enabled', 'generation_counter_enabled', 'pch_container_enabled')
$acpiPatch = if (@($acpiPatchOptions | Where-Object { $profile.acpi.Contains($_) }).Count -gt 0) {
    Resolve-ProjectPath (Join-Path $root $pin.mu_msvm.acpi_patch)
} else { $null }
$revision = (Invoke-Git @('-C', $source, 'rev-parse', 'HEAD')) -join ''
$origin = (Invoke-Git @('-C', $source, 'remote', 'get-url', 'origin')) -join ''
if ($revision -cne $pin.mu_msvm.revision -or $origin -cne $pin.mu_msvm.repository) {
    throw 'mu_msvm source revision/origin differs from the pin'
}
if (@(Invoke-Git @('-C', $source, 'status', '--porcelain', '--untracked-files=all')).Count) {
    throw 'mu_msvm source has local changes; no reset or overwrite was performed'
}

# Deep crypto submodules exceed Git for Windows' path limits under long roots.
$buildRoot = Join-Path $root '.limiar\hcl'
if (-not (Test-Path -LiteralPath $buildRoot)) {
    [void][IO.Directory]::CreateDirectory($buildRoot)
}
[void](Resolve-ProjectPath $buildRoot)
$directory = Join-Path $buildRoot ([guid]::NewGuid().ToString('N').Substring(0, 8))
if (Test-Path -LiteralPath $directory) { throw 'Firmware staging directory already exists' }
[void](Invoke-Git @('-c', 'core.longpaths=true', 'clone', '--shared', '--no-checkout', '--', $source, $directory))
[void](Invoke-Git @('-C', $directory, 'checkout', '--detach', $revision))
[void](Resolve-ProjectPath $directory)
[void](Invoke-Git @('-C', $directory, 'apply', '--check', $patch))
[void](Invoke-Git @('-C', $directory, 'apply', $patch))
if ($platformPatch) {
    [void](Invoke-Git @('-C', $directory, 'apply', '--check', $platformPatch))
    [void](Invoke-Git @('-C', $directory, 'apply', $platformPatch))
}
if ($acpiPatch) {
    [void](Invoke-Git @('-C', $directory, 'apply', '--check', $acpiPatch))
    [void](Invoke-Git @('-C', $directory, 'apply', $acpiPatch))
    $acpiHeader = Resolve-ProjectPath (Join-Path $root $pin.mu_msvm.acpi_header)
    Copy-Item -LiteralPath $acpiHeader -Destination (Join-Path $directory 'MsvmPkg\Include\LimiarAcpiPublication.h')
}
$encoding = [Text.UTF8Encoding]::new($false)
$header = Join-Path $directory 'MsvmPkg\Include\LimiarFirmwareProfile.h'
$dsc = Join-Path $directory 'MsvmPkg\LimiarFirmwareProfile.dsc.inc'
[IO.File]::WriteAllText($header, $files.Header, $encoding)
[IO.File]::WriteAllText($dsc, $files.Dsc, $encoding)
$generatedProfile = Join-Path $directory 'limiar-firmware-profile.json'
[IO.File]::WriteAllText($generatedProfile, $profileText, $encoding)
$openvmmPin = Get-Content -LiteralPath (Join-Path $root 'runtime\openvmm.json') -Raw | ConvertFrom-Json
$hashes = [ordered]@{}
$sourceFiles = @('MsvmPkg/SmbiosPlatformDxe/SmbiosPlatform.c',
    'MsvmPkg/Include/AcpiTables.h', 'MsvmPkg/MsvmPkgX64.dsc',
    'MsvmPkg/Include/LimiarFirmwareProfile.h', 'MsvmPkg/LimiarFirmwareProfile.dsc.inc')
if ($platformPatch) { $sourceFiles += 'MsvmPkg/AcpiPlatformDxe/Facp.c' }
if ($acpiPatch) {
    $sourceFiles += @('MsvmPkg/AcpiPlatformDxe/AcpiPlatform.c', 'MsvmPkg/AcpiPlatformDxe/AcpiPlatformDxe.inf',
        'MsvmPkg/AcpiPlatformDxe/Dsdt.c', 'MsvmPkg/AcpiTables/Dsdt.asl',
        'MsvmPkg/Include/LimiarAcpiPublication.h')
}
foreach ($relative in $sourceFiles) {
    $hashes[$relative] = (Get-FileHash -LiteralPath (Join-Path $directory $relative) -Algorithm SHA256).Hash.ToLowerInvariant()
}
$receipt = [ordered]@{
    schema_version = $(if ($acpiPatch) { 3 } elseif ($platformPatch) { 2 } else { 1 })
    created_utc = [DateTime]::UtcNow.ToString('o')
    status = 'source_prepared'
    source_revision = $revision
    source_repository = $pin.mu_msvm.repository
    openvmm_revision = $openvmmPin.revision
    profile_sha256 = (Get-FileHash -LiteralPath $generatedProfile -Algorithm SHA256).Hash.ToLowerInvariant()
    patch_sha256 = (Get-FileHash -LiteralPath $patch -Algorithm SHA256).Hash.ToLowerInvariant()
    files = $hashes
    firmware_built = $false
    igvm_built = $false
    guest_boot_verified = $false
    gpu_pv_verified = $false
    host_modified = $false
}
if ($platformPatch) {
    $receipt.platform_patch_sha256 = (Get-FileHash -LiteralPath $platformPatch -Algorithm SHA256).Hash.ToLowerInvariant()
}
if ($acpiPatch) {
    $receipt.acpi_patch_sha256 = (Get-FileHash -LiteralPath $acpiPatch -Algorithm SHA256).Hash.ToLowerInvariant()
}
$receiptPath = Join-Path $directory 'limiar-firmware-receipt.json'
[IO.File]::WriteAllText($receiptPath, ($receipt | ConvertTo-Json -Depth 6), $encoding)
[pscustomobject]@{ Directory = $directory; Receipt = $receiptPath; Status = $receipt.status }

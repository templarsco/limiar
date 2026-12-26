#requires -Version 7.0
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$SourcePath,
    [ValidateSet('Setup', 'Update', 'Build')][string]$Phase = 'Build',
    [string]$ToolEnvironmentPath,
    [switch]$CheckOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Firmware.psm1') -Force
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
if (-not $ToolEnvironmentPath) { $ToolEnvironmentPath = Join-Path $root '.limiar\build\openhcl-python' }
$source = Resolve-LimiarFirmwarePath $SourcePath $root
$toolRoot = Resolve-LimiarFirmwarePath $ToolEnvironmentPath $root
$receiptPath = Resolve-LimiarFirmwarePath (Join-Path $source 'limiar-firmware-receipt.json') $root
$receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json -AsHashtable
$pin = Get-Content -LiteralPath (Join-Path $root 'runtime\openhcl.json') -Raw | ConvertFrom-Json
$profilePath = Resolve-LimiarFirmwarePath (Join-Path $source 'limiar-firmware-profile.json') $root
if ((Get-FileHash -LiteralPath $profilePath -Algorithm SHA256).Hash.ToLowerInvariant() -cne $receipt.profile_sha256) {
    throw 'Prepared firmware profile changed'
}
$profile = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json -AsHashtable
$generated = ConvertTo-LimiarFirmwareFiles $profile
$hasPlatformProfile = $profile.acpi.Contains('preferred_pm_profile') -or $profile.acpi.Contains('low_power_s0_idle_capable')
$acpiPatchOptions = @('profile_replacement_headers', 'waet_enabled', 'hibernate_enabled',
    'legacy_timer_enabled', 'generation_counter_enabled', 'pch_container_enabled')
$hasAcpiProfile = @($acpiPatchOptions | Where-Object { $profile.acpi.Contains($_) }).Count -gt 0
$expectedVersion = if ($hasAcpiProfile) { 3 } elseif ($hasPlatformProfile) { 2 } else { 1 }
$tracked = @('MsvmPkg/SmbiosPlatformDxe/SmbiosPlatform.c',
    'MsvmPkg/Include/AcpiTables.h', 'MsvmPkg/MsvmPkgX64.dsc')
if ($hasPlatformProfile) { $tracked += 'MsvmPkg/AcpiPlatformDxe/Facp.c' }
if ($hasAcpiProfile) {
    $tracked += @('MsvmPkg/AcpiPlatformDxe/AcpiPlatform.c', 'MsvmPkg/AcpiPlatformDxe/AcpiPlatformDxe.inf')
    if ($receipt.files.Contains('MsvmPkg/AcpiPlatformDxe/Dsdt.c') -or
        @('hibernate_enabled', 'legacy_timer_enabled', 'generation_counter_enabled', 'pch_container_enabled' |
            Where-Object { $profile.acpi.Contains($_) }).Count -gt 0) {
        $tracked += @('MsvmPkg/AcpiPlatformDxe/Dsdt.c', 'MsvmPkg/AcpiTables/Dsdt.asl')
    }
}
$expectedFiles = $tracked + @('MsvmPkg/Include/LimiarFirmwareProfile.h', 'MsvmPkg/LimiarFirmwareProfile.dsc.inc')
if ($hasAcpiProfile) { $expectedFiles += 'MsvmPkg/Include/LimiarAcpiPublication.h' }
if ($receipt.schema_version -ne $expectedVersion -or $receipt.status -cne 'source_prepared' -or
    $receipt.source_revision -cne $pin.mu_msvm.revision -or $receipt.files.Count -ne $expectedFiles.Count) {
    throw 'Invalid firmware preparation receipt'
}
foreach ($relative in $expectedFiles) {
    $file = Resolve-LimiarFirmwarePath (Join-Path $source $relative) $root
    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant() -cne $receipt.files[$relative]) {
        throw "Prepared firmware input changed: $relative"
    }
}
if ($hasPlatformProfile -and
    ($receipt.platform_patch_sha256 -isnot [string] -or
     $receipt.platform_patch_sha256 -cnotmatch '\A[a-f0-9]{64}\z')) {
    throw 'Invalid platform patch provenance'
}
if ($hasAcpiProfile -and
    ($receipt.acpi_patch_sha256 -isnot [string] -or
     $receipt.acpi_patch_sha256 -cnotmatch '\A[a-f0-9]{64}\z')) {
    throw 'Invalid ACPI patch provenance'
}
foreach ($output in @(
    @('MsvmPkg/Include/LimiarFirmwareProfile.h', $generated.Header),
    @('MsvmPkg/LimiarFirmwareProfile.dsc.inc', $generated.Dsc)
)) {
    if ([IO.File]::ReadAllText((Join-Path $source $output[0])) -cne $output[1]) {
        throw "Generated firmware input differs from its profile: $($output[0])"
    }
}
$head = & git -C $source rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $head -cne $receipt.source_revision) { throw 'Prepared source revision changed' }
$changed = @(& git -C $source diff --no-ext-diff --ignore-submodules=all --name-only HEAD)
if ($LASTEXITCODE -ne 0) { throw 'Cannot verify prepared source changes' }
foreach ($file in $changed) {
    if ($tracked -cnotcontains $file) { throw "Unexpected tracked source change: $file" }
}
$submodules = @()
if ($Phase -eq 'Build') {
    $submodules = @(& git -C $source submodule status --recursive)
    if ($LASTEXITCODE -ne 0 -or $submodules.Count -eq 0 -or
        @($submodules | Where-Object { -not $_.StartsWith(' ') }).Count) {
        throw 'Firmware submodules are incomplete or differ from the pin; finish Setup before Build'
    }
}
$invocable = @{ Setup = 'stuart_setup.exe'; Update = 'stuart_update.exe'; Build = 'stuart_build.exe' }[$Phase]
$program = Resolve-LimiarFirmwarePath (Join-Path $toolRoot "Scripts\$invocable") $root
$arguments = @('-c', 'MsvmPkg/PlatformBuild.py', 'TOOL_CHAIN_TAG=VS2022',
    'TARGET=RELEASE', 'BUILD_ARCH=X64', 'BLD_*_USE_LEGACY_C_CORE=TRUE',
    'LaunchLogOnSuccess=False', 'LaunchLogOnError=False', 'MAX_CONCURRENT_THREAD_NUMBER=2')
if ($CheckOnly) {
    [pscustomobject]@{ Status = 'inputs_verified'; Phase = $Phase; Source = $source; Arguments = $arguments }
    return
}

$environment = @{
    GIT_CONFIG_COUNT = '1'
    GIT_CONFIG_KEY_0 = 'core.longpaths'
    GIT_CONFIG_VALUE_0 = 'true'
    NUGET_PACKAGES = (Join-Path $root '.limiar\build\nuget-packages')
    NUGET_HTTP_CACHE_PATH = (Join-Path $root '.limiar\build\nuget-http')
    PATH = (Join-Path $toolRoot 'Scripts') + [IO.Path]::PathSeparator + $env:PATH
    VIRTUAL_ENV = $toolRoot
}
$previous = @{}
$exitCode = -1
$started = [DateTime]::UtcNow
Push-Location -LiteralPath $source
try {
    foreach ($name in $environment.Keys) {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $environment[$name], 'Process')
    }
    & $program @arguments
    $exitCode = $LASTEXITCODE
} finally {
    foreach ($name in $previous.Keys) {
        [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
    }
    Pop-Location
}
$result = [ordered]@{
    schema_version = 1; phase = $Phase; started_utc = $started.ToString('o')
    finished_utc = [DateTime]::UtcNow.ToString('o'); exit_code = $exitCode
    source_revision = $receipt.source_revision
    submodules = $submodules
    preparation_sha256 = (Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash.ToLowerInvariant()
    program = $program; arguments = $arguments
    firmware_built = $false; igvm_built = $false; guest_boot_verified = $false
    gpu_pv_verified = $false; host_configuration_modified = $false
}
if ($Phase -eq 'Build' -and $exitCode -eq 0) {
    foreach ($relative in $expectedFiles) {
        if ((Get-FileHash -LiteralPath (Join-Path $source $relative) -Algorithm SHA256).Hash.ToLowerInvariant() -cne $receipt.files[$relative]) {
            throw "Firmware input changed during build: $relative"
        }
    }
    $binary = Resolve-LimiarFirmwarePath (Join-Path $source 'Build\MsvmX64\RELEASE_VS2022\FV\MSVM.fd') $root
    $result.firmware_built = $true
    $result.firmware_path = $binary
    $result.firmware_sha256 = (Get-FileHash -LiteralPath $binary -Algorithm SHA256).Hash.ToLowerInvariant()
}
$output = Join-Path $source ('limiar-' + $Phase.ToLowerInvariant() + '-' + [guid]::NewGuid().ToString('N') + '.json')
[IO.File]::WriteAllText($output, ($result | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
if ($exitCode -ne 0) { throw "Firmware $Phase failed with exit code $exitCode. Receipt: $output" }
[pscustomobject]@{ Phase = $Phase; Receipt = $output; FirmwareBuilt = $result.firmware_built }

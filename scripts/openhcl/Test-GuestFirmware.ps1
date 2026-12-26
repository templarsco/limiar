#requires -Version 7.0
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
<#
.SYNOPSIS
    Verifies a Collect-GuestFirmware.ps1 JSON capture against a schema-v2
    Limiar OpenHCL firmware profile (raw SMBIOS Type 0/1/2/3 + ACPI headers).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$GuestReport,
    [Parameter(Mandatory = $true)][string]$ProfilePath,
    [string]$OutputPath = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
Import-Module (Join-Path $PSScriptRoot 'Firmware.psm1') -Force
Import-Module (Join-Path $root 'scripts\qemu\Smbios.psm1') -Force

$profile = Get-Content -LiteralPath $ProfilePath -Raw | ConvertFrom-Json -AsHashtable
[void](ConvertTo-LimiarFirmwareFiles $profile)
$guest = Get-Content -LiteralPath $GuestReport -Raw | ConvertFrom-Json -AsHashtable

[byte[]]$raw = [Convert]::FromBase64String($guest.raw_smbios_base64)
$observed = ConvertFrom-LimiarSmbios -Data $raw

# Extract SMBIOS Type 3 chassis type from the already-validated raw buffer
$offset = 8
$limit = 8 + [BitConverter]::ToUInt32($raw, 4)
while ($offset -lt $limit) {
    $kind = [int]$raw[$offset]
    $length = [int]$raw[$offset + 1]
    if ($kind -eq 3) {
        if ($length -lt 6) { throw 'Chassis record omits chassis type' }
        $observed.chassis_type = [string]($raw[$offset + 5] -band 127)
        break
    }
    $end = $offset + $length
    while ($end + 1 -lt $limit -and -not ($raw[$end] -eq 0 -and $raw[$end + 1] -eq 0)) {
        $end++
    }
    $offset = $end + 2
    if ($kind -eq 127) { break }
}

$expected = [ordered]@{
    bios_vendor = $profile.bios.vendor
    bios_version = $profile.bios.version
    bios_date = $profile.bios.release_date
    bios_release = "$($profile.bios.release_major).$($profile.bios.release_minor)"
    bios_uefi = 'true'
    bios_virtual_machine = ([bool]$profile.bios.virtual_machine).ToString().ToLowerInvariant()
    sys_vendor = $profile.machine.system.manufacturer
    product_name = $profile.machine.system.product_name
    product_version = $profile.machine.system.version
    product_sku = $profile.machine.system.sku_number
    product_family = $profile.machine.system.family
    board_vendor = $profile.machine.baseboard.manufacturer
    board_name = $profile.machine.baseboard.product_name
    board_version = $profile.machine.baseboard.version
    board_asset_tag = $profile.machine.baseboard.asset_tag
    board_location = $profile.machine.baseboard.location
    chassis_vendor = $profile.machine.chassis.manufacturer
    chassis_version = $profile.machine.chassis.version
    chassis_asset_tag = $profile.machine.chassis.asset_tag
    chassis_sku = $profile.machine.chassis.sku_number
    chassis_type = [string]$profile.machine.chassis.type
}

$comparisons = @(
    foreach ($key in $expected.Keys) {
        [ordered]@{
            field = $key
            expected = [string]$expected[$key]
            observed = if ($observed.Contains($key)) { [string]$observed[$key] } else { $null }
            matches = $observed.Contains($key) -and
                [string]::Equals([string]$expected[$key], [string]$observed[$key], [StringComparison]::Ordinal)
        }
    }
)

$acpiChecks = [Collections.Generic.List[object]]::new()
$allChecksumsValid = (-not $guest.acpi.enumeration_error) -and
    @($guest.acpi.headers | Where-Object {
        $_.error -or -not $_.Contains('checksum_valid') -or -not $_.checksum_valid
    }).Count -eq 0
$acpiChecks.Add([ordered]@{ field = 'enumerated_table_checksums'; matches = $allChecksumsValid })

if ($profile.acpi.Contains('preferred_pm_profile')) {
    $fadt = @($guest.acpi.headers | Where-Object { $_.signature -ceq 'FACP' })
    $acpiChecks.Add([ordered]@{
        field = 'fadt_preferred_pm_profile'
        matches = $fadt.Count -eq 1 -and $fadt[0].Contains('preferred_pm_profile') -and
            [int]$fadt[0].preferred_pm_profile -eq [int]$profile.acpi.preferred_pm_profile
    })
}
if ($profile.acpi.Contains('waet_enabled')) {
    $waetPresent = @($guest.acpi.headers | Where-Object { $_.signature -ceq 'WAET' }).Count -gt 0
    $acpiChecks.Add([ordered]@{ field = 'waet_publication'; matches = ($waetPresent -eq [bool]$profile.acpi.waet_enabled) })
}

$smbiosPassed = @($comparisons | Where-Object { -not $_.matches }).Count -eq 0
$acpiPassed = @($acpiChecks | Where-Object { -not $_.matches }).Count -eq 0

$result = [ordered]@{
    schema_version = 1
    status = if ($smbiosPassed -and $acpiPassed) { 'passed' } else { 'failed' }
    smbios_fields_matched = @($comparisons | Where-Object { $_.matches }).Count
    smbios_fields_total = $comparisons.Count
    acpi_checks_passed = $acpiPassed
    smbios_comparisons = $comparisons
    acpi_checks = @($acpiChecks.ToArray())
}

$json = $result | ConvertTo-Json -Depth 10
if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    [IO.File]::WriteAllText($OutputPath, $json, [Text.UTF8Encoding]::new($false))
}
$json
if (-not ($smbiosPassed -and $acpiPassed)) {
    throw 'Guest SMBIOS/ACPI verification failed against profile.'
}

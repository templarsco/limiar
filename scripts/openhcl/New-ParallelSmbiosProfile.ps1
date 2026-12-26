#requires -Version 7.0
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
<#
.SYNOPSIS
    Auto-detects the client's physical SMBIOS/ACPI metadata and constructs a
    parallel, schema-v2 Limiar OpenHCL firmware profile without copying raw
    serial numbers, UUIDs, or MAC addresses.
.DESCRIPTION
    Reads host BIOS (SMBIOS Type 0), System (Type 1), Baseboard (Type 2),
    Chassis (Type 3), and ACPI FADT (FACP) header fields on Windows, or loads
    an offline JSON snapshot via -InputSnapshot. Builds a parallel guest
    configuration that matches the host platform family/shape while keeping
    per-VM identifiers runtime-owned and generating distinct parallel SKU/tag
    defaults. Every field can be overridden via parameters before validation.
#>
[CmdletBinding()]
param(
    [ValidateSet('BareMetal', 'Neutral')][string]$Mode = 'BareMetal',
    [string]$OutputPath = '',
    [string]$InputSnapshot = '',
    [string]$ParallelSuffix = 'VM',
    [string]$BiosVendor = '',
    [string]$BiosVersion = '',
    [string]$BiosReleaseDate = '',
    [Nullable[int]]$BiosReleaseMajor = $null,
    [Nullable[int]]$BiosReleaseMinor = $null,
    [Nullable[bool]]$VirtualMachine = $null,
    [string]$AcpiOemId = '',
    [string]$AcpiOemTableId = '',
    [Nullable[uint32]]$AcpiOemRevision = $null,
    [string]$AcpiCreatorId = '',
    [Nullable[uint32]]$AcpiCreatorRevision = $null,
    [Nullable[int]]$PreferredPmProfile = $null,
    [string]$SystemManufacturer = '',
    [string]$SystemProductName = '',
    [string]$SystemVersion = '',
    [string]$SystemSkuNumber = '',
    [string]$SystemFamily = '',
    [string]$BaseboardManufacturer = '',
    [string]$BaseboardProductName = '',
    [string]$BaseboardVersion = '',
    [string]$BaseboardAssetTag = '',
    [string]$BaseboardLocation = '',
    [string]$ChassisManufacturer = '',
    [string]$ChassisVersion = '',
    [string]$ChassisAssetTag = '',
    [string]$ChassisSkuNumber = '',
    [Nullable[int]]$ChassisType = $null,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Firmware.psm1') -Force

function ConvertTo-CleanSmbiosString {
    param(
        [AllowNull()][string]$Value,
        [Parameter(Mandatory = $true)][string]$Fallback
    )
    if ([string]::IsNullOrWhiteSpace($Value)) { return $Fallback }
    $cleaned = ($Value -replace '[^A-Za-z0-9 ._,()+/-]', ' ') -replace '\s+', ' '
    $cleaned = $cleaned.Trim()
    if ([string]::IsNullOrWhiteSpace($cleaned)) { return $Fallback }
    if ($cleaned.Length -gt 64) { $cleaned = $cleaned.Substring(0, 64).Trim() }
    if ([string]::IsNullOrWhiteSpace($cleaned)) { return $Fallback }
    return $cleaned
}

function ConvertTo-FixedAcpiId {
    param(
        [AllowNull()][string]$Value,
        [Parameter(Mandatory = $true)][int]$Length,
        [Parameter(Mandatory = $true)][string]$Fallback
    )
    $raw = if ([string]::IsNullOrWhiteSpace($Value)) { $Fallback } else { $Value }
    $cleaned = ($raw -replace '[^A-Za-z0-9_ -]', ' ')
    if ([string]::IsNullOrWhiteSpace($cleaned)) { $cleaned = $Fallback }
    if ($cleaned.Length -gt $Length) {
        $cleaned = $cleaned.Substring(0, $Length)
    } elseif ($cleaned.Length -lt $Length) {
        $cleaned = $cleaned.PadRight($Length, ' ')
    }
    if ([string]::IsNullOrWhiteSpace($cleaned)) {
        return $Fallback.PadRight($Length, ' ').Substring(0, $Length)
    }
    return $cleaned
}

function ConvertTo-SmbiosDate {
    param(
        [AllowNull()]$RawDate,
        [string]$Fallback = '01/15/2026'
    )
    if ($null -eq $RawDate) { return $Fallback }
    if ($RawDate -is [DateTime]) {
        return $RawDate.ToString('MM/dd/yyyy', [Globalization.CultureInfo]::InvariantCulture)
    }
    $text = ([string]$RawDate).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $Fallback }
    if ($text -match '\A[0-9]{2}/[0-9]{2}/[0-9]{4}\z') {
        $parsed = [DateTime]::MinValue
        if ([DateTime]::TryParseExact($text, 'MM/dd/yyyy',
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            return $text
        }
    }
    if ($text -match '\A([0-9]{4})([0-9]{2})([0-9]{2})') {
        $candidate = "$($Matches[2])/$($Matches[3])/$($Matches[1])"
        $parsed = [DateTime]::MinValue
        if ([DateTime]::TryParseExact($candidate, 'MM/dd/yyyy',
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            return $candidate
        }
    }
    $isoParsed = [DateTime]::MinValue
    if ([DateTime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::None, [ref]$isoParsed)) {
        return $isoParsed.ToString('MM/dd/yyyy', [Globalization.CultureInfo]::InvariantCulture)
    }
    return $Fallback
}

function Read-HostAcpiFadt {
    if (-not $IsWindows) { return $null }
    if (-not ('LimiarHostFirmwareReader' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class LimiarHostFirmwareReader {
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint GetSystemFirmwareTable(uint provider, uint id, IntPtr buffer, uint size);
    public static byte[] ReadAcpi(uint tableId) {
        const uint acpiProvider = 0x41435049;
        uint size = GetSystemFirmwareTable(acpiProvider, tableId, IntPtr.Zero, 0);
        if (size < 36 || size > 1048576) return null;
        IntPtr buffer = Marshal.AllocHGlobal((int)size);
        try {
            uint read = GetSystemFirmwareTable(acpiProvider, tableId, buffer, size);
            if (read != size) return null;
            byte[] result = new byte[size];
            Marshal.Copy(buffer, result, 0, (int)size);
            return result;
        } finally { Marshal.FreeHGlobal(buffer); }
    }
}
'@
    }
    try {
        # 'FACP' little-endian signature = 0x50434146
        [byte[]]$fadt = [LimiarHostFirmwareReader]::ReadAcpi(0x50434146)
        if ($null -eq $fadt -or $fadt.Length -lt 46) { return $null }
        return [ordered]@{
            oem_id = [Text.Encoding]::ASCII.GetString($fadt, 10, 6)
            oem_table_id = [Text.Encoding]::ASCII.GetString($fadt, 16, 8)
            oem_revision = [uint32][BitConverter]::ToUInt32($fadt, 24)
            creator_id = [Text.Encoding]::ASCII.GetString($fadt, 28, 4)
            creator_revision = [uint32][BitConverter]::ToUInt32($fadt, 32)
            preferred_pm_profile = [int]$fadt[45]
        }
    } catch {
        return $null
    }
}

function Get-HostHardwareSnapshot {
    if (-not [string]::IsNullOrWhiteSpace($InputSnapshot)) {
        $resolved = (Resolve-Path -LiteralPath $InputSnapshot -ErrorAction Stop).Path
        return Get-Content -LiteralPath $resolved -Raw | ConvertFrom-Json -AsHashtable
    }
    if (-not $IsWindows) {
        throw 'Host hardware auto-detection requires Windows; pass -InputSnapshot <json> on Linux/macOS.'
    }
    $bios = Get-CimInstance -ClassName Win32_BIOS | Select-Object -First 1
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem | Select-Object -First 1
    $product = Get-CimInstance -ClassName Win32_ComputerSystemProduct | Select-Object -First 1
    $board = Get-CimInstance -ClassName Win32_BaseBoard | Select-Object -First 1
    $chassis = Get-CimInstance -ClassName Win32_SystemEnclosure | Select-Object -First 1
    $fadt = Read-HostAcpiFadt

    $chassisType = 3
    if ($chassis -and $chassis.ChassisTypes -and @($chassis.ChassisTypes).Count -gt 0) {
        $candidateType = [int]@($chassis.ChassisTypes)[0]
        if ($candidateType -ge 1 -and $candidateType -le 0x24) {
            $chassisType = $candidateType
        }
    }

    return [ordered]@{
        source = 'windows_cim_and_acpi_fadt'
        bios = [ordered]@{
            vendor = if ($bios) { [string]$bios.Manufacturer } else { '' }
            version = if ($bios) { [string]$bios.SMBIOSBIOSVersion } else { '' }
            release_date = if ($bios) { $bios.ReleaseDate } else { $null }
            release_major = if ($bios -and $null -ne $bios.SystemBiosMajorVersion) { [int]$bios.SystemBiosMajorVersion } else { 1 }
            release_minor = if ($bios -and $null -ne $bios.SystemBiosMinorVersion) { [int]$bios.SystemBiosMinorVersion } else { 0 }
        }
        acpi = if ($fadt) { $fadt } else { [ordered]@{} }
        system = [ordered]@{
            manufacturer = if ($cs) { [string]$cs.Manufacturer } else { '' }
            product_name = if ($cs) { [string]$cs.Model } else { '' }
            version = if ($product) { [string]$product.Version } else { '' }
            sku_number = if ($cs) { [string]$cs.SystemSKUNumber } else { '' }
            family = if ($cs) { [string]$cs.SystemFamily } else { '' }
        }
        baseboard = [ordered]@{
            manufacturer = if ($board) { [string]$board.Manufacturer } else { '' }
            product_name = if ($board) { [string]$board.Product } else { '' }
            version = if ($board) { [string]$board.Version } else { '' }
            asset_tag = 'Default string'
            location = 'Default string'
        }
        chassis = [ordered]@{
            manufacturer = if ($chassis) { [string]$chassis.Manufacturer } else { '' }
            version = if ($chassis) { [string]$chassis.Version } else { '' }
            asset_tag = 'Default string'
            sku_number = 'Default string'
            type = $chassisType
        }
    }
}

function Get-NestedValue {
    param($Map, [string]$Section, [string]$Key)
    if ($Map -is [Collections.IDictionary] -and $Map.Contains($Section)) {
        $sub = $Map[$Section]
        if ($sub -is [Collections.IDictionary] -and $sub.Contains($Key)) {
            return $sub[$Key]
        }
    }
    return $null
}

function Test-IsGenericPlaceholder {
    param([AllowNull()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $true }
    return $Value.Trim() -imatch '^(System Product Name|System manufacturer|System Version|To be filled by O\.E\.M\.|Default string|Not Specified|SKU|None|N/A)$'
}

$snapshot = Get-HostHardwareSnapshot
$cleanSuffix = ConvertTo-CleanSmbiosString $ParallelSuffix 'VM'

# Determine detected host values (strictly non-serial, non-UUID metadata only)
$detBoardMfg = ConvertTo-CleanSmbiosString (Get-NestedValue $snapshot 'baseboard' 'manufacturer') 'Limiar Hardware Reference'
$detBoardProd = ConvertTo-CleanSmbiosString (Get-NestedValue $snapshot 'baseboard' 'product_name') 'LMR-ATX-REF'
$detBoardVer = ConvertTo-CleanSmbiosString (Get-NestedValue $snapshot 'baseboard' 'version') 'Rev 1.xx'

$rawSysMfg = [string](Get-NestedValue $snapshot 'system' 'manufacturer')
$rawSysProd = [string](Get-NestedValue $snapshot 'system' 'product_name')
$rawSysVer = [string](Get-NestedValue $snapshot 'system' 'version')
$rawSysSku = [string](Get-NestedValue $snapshot 'system' 'sku_number')
$rawSysFam = [string](Get-NestedValue $snapshot 'system' 'family')

# DIY motherboards frequently expose "System Product Name" in Type 1; fall back to the detected baseboard model.
$detSysMfg = if (Test-IsGenericPlaceholder $rawSysMfg) { $detBoardMfg } else { ConvertTo-CleanSmbiosString $rawSysMfg $detBoardMfg }
$detSysProd = if (Test-IsGenericPlaceholder $rawSysProd) { $detBoardProd } else { ConvertTo-CleanSmbiosString $rawSysProd $detBoardProd }
$detSysVer = if (Test-IsGenericPlaceholder $rawSysVer) { '1.0' } else { ConvertTo-CleanSmbiosString $rawSysVer '1.0' }
$detSysFam = if (Test-IsGenericPlaceholder $rawSysFam) { 'Desktop' } else { ConvertTo-CleanSmbiosString $rawSysFam 'Desktop' }

# Build a parallel SKU distinct from the host's raw SKU
$baseSku = if (Test-IsGenericPlaceholder $rawSysSku) {
    $token = ($detBoardProd -replace '[^A-Za-z0-9]+', '-').Trim('-').ToUpperInvariant()
    if ($token.Length -gt 24) { $token = $token.Substring(0, 24).TrimEnd('-') }
    if ([string]::IsNullOrWhiteSpace($token)) { 'DESKTOP' } else { $token }
} else {
    ConvertTo-CleanSmbiosString $rawSysSku 'DESKTOP'
}
$parallelSku = ConvertTo-CleanSmbiosString ("$baseSku-$cleanSuffix") 'LIMIAR-PARALLEL-VM'

$rawChassisMfg = [string](Get-NestedValue $snapshot 'chassis' 'manufacturer')
$detChassisMfg = if (Test-IsGenericPlaceholder $rawChassisMfg) { $detSysMfg } else { ConvertTo-CleanSmbiosString $rawChassisMfg $detSysMfg }
$detChassisVer = ConvertTo-CleanSmbiosString (Get-NestedValue $snapshot 'chassis' 'version') 'Default string'
$rawChassisType = Get-NestedValue $snapshot 'chassis' 'type'
$detChassisType = if ($null -ne $rawChassisType -and [int]$rawChassisType -ge 1 -and [int]$rawChassisType -le 0x24) { [int]$rawChassisType } else { 3 }

$detBiosVendor = ConvertTo-CleanSmbiosString (Get-NestedValue $snapshot 'bios' 'vendor') 'American Megatrends Inc.'
$detBiosVersion = ConvertTo-CleanSmbiosString (Get-NestedValue $snapshot 'bios' 'version') '1.00'
$detBiosDate = ConvertTo-SmbiosDate (Get-NestedValue $snapshot 'bios' 'release_date') '01/15/2026'
$rawMajor = Get-NestedValue $snapshot 'bios' 'release_major'
$rawMinor = Get-NestedValue $snapshot 'bios' 'release_minor'
$detMajor = if ($null -ne $rawMajor -and [int]$rawMajor -ge 0 -and [int]$rawMajor -le 255) { [int]$rawMajor } else { 1 }
$detMinor = if ($null -ne $rawMinor -and [int]$rawMinor -ge 0 -and [int]$rawMinor -le 255) { [int]$rawMinor } else { 0 }

$detOemId = ConvertTo-FixedAcpiId (Get-NestedValue $snapshot 'acpi' 'oem_id') 6 'ALASKA'
$detOemTableId = ConvertTo-FixedAcpiId (Get-NestedValue $snapshot 'acpi' 'oem_table_id') 8 'A M I   '
$rawOemRev = Get-NestedValue $snapshot 'acpi' 'oem_revision'
$detOemRev = if ($null -ne $rawOemRev) { [uint32]$rawOemRev } else { [uint32]17244169 }
$detCreatorId = ConvertTo-FixedAcpiId (Get-NestedValue $snapshot 'acpi' 'creator_id') 4 'AMI '
$rawCreatorRev = Get-NestedValue $snapshot 'acpi' 'creator_revision'
$detCreatorRev = if ($null -ne $rawCreatorRev) { [uint32]$rawCreatorRev } else { [uint32]65555 }
$rawPmProfile = Get-NestedValue $snapshot 'acpi' 'preferred_pm_profile'
$detPmProfile = if ($null -ne $rawPmProfile -and [int]$rawPmProfile -ge 0 -and [int]$rawPmProfile -le 8) { [int]$rawPmProfile } else { 1 }

# Apply Mode defaults (Neutral keeps Limiar branding + VM bit; BareMetal mirrors platform shape with parallel SKU & VM bit off)
$isBareMetal = $Mode -ceq 'BareMetal'
$finalVmBit = if ($null -ne $VirtualMachine) { [bool]$VirtualMachine } else { -not $isBareMetal }

$finalBiosVendor = if ($BiosVendor) { ConvertTo-CleanSmbiosString $BiosVendor $detBiosVendor } elseif ($isBareMetal) { $detBiosVendor } else { 'Limiar' }
$finalBiosVersion = if ($BiosVersion) { ConvertTo-CleanSmbiosString $BiosVersion $detBiosVersion } elseif ($isBareMetal) { $detBiosVersion } else { 'Limiar OpenHCL 0.2' }
$finalBiosDate = if ($BiosReleaseDate) { ConvertTo-SmbiosDate $BiosReleaseDate $detBiosDate } else { $detBiosDate }
$finalMajor = if ($null -ne $BiosReleaseMajor) { [int]$BiosReleaseMajor } elseif ($isBareMetal) { $detMajor } else { 0 }
$finalMinor = if ($null -ne $BiosReleaseMinor) { [int]$BiosReleaseMinor } elseif ($isBareMetal) { $detMinor } else { 2 }

$finalOemId = if ($AcpiOemId) { ConvertTo-FixedAcpiId $AcpiOemId 6 'LIMIAR' } elseif ($isBareMetal) { $detOemId } else { 'LIMIAR' }
$finalOemTableId = if ($AcpiOemTableId) { ConvertTo-FixedAcpiId $AcpiOemTableId 8 'LMRBOARD' } elseif ($isBareMetal) { $detOemTableId } else { 'LMRBOARD' }
$finalOemRev = if ($null -ne $AcpiOemRevision) { [uint32]$AcpiOemRevision } elseif ($isBareMetal) { $detOemRev } else { [uint32]1 }
$finalCreatorId = if ($AcpiCreatorId) { ConvertTo-FixedAcpiId $AcpiCreatorId 4 'LMAR' } elseif ($isBareMetal) { $detCreatorId } else { 'LMAR' }
$finalCreatorRev = if ($null -ne $AcpiCreatorRevision) { [uint32]$AcpiCreatorRevision } elseif ($isBareMetal) { $detCreatorRev } else { [uint32]1 }
$finalPmProfile = if ($null -ne $PreferredPmProfile) { [int]$PreferredPmProfile } else { $detPmProfile }

$acpiSection = [ordered]@{
    oem_id = $finalOemId
    oem_table_id = $finalOemTableId
    oem_revision = $finalOemRev
    creator_id = $finalCreatorId
    creator_revision = $finalCreatorRev
    preferred_pm_profile = $finalPmProfile
}
if ($isBareMetal) {
    $acpiSection.profile_replacement_headers = $true
    $acpiSection.waet_enabled = $false
    $acpiSection.low_power_s0_idle_capable = $true
    $acpiSection.hibernate_enabled = $true
    $acpiSection.legacy_timer_enabled = $true
    $acpiSection.generation_counter_enabled = $false
    $acpiSection.pch_container_enabled = $true
}

$profile = [ordered]@{
    schema_version = 2
    bios = [ordered]@{
        vendor = $finalBiosVendor
        version = $finalBiosVersion
        release_date = $finalBiosDate
        release_major = $finalMajor
        release_minor = $finalMinor
        virtual_machine = $finalVmBit
    }
    acpi = $acpiSection
    machine = [ordered]@{
        system = [ordered]@{
            manufacturer = if ($SystemManufacturer) { ConvertTo-CleanSmbiosString $SystemManufacturer $detSysMfg } elseif ($isBareMetal) { $detSysMfg } else { 'Limiar' }
            product_name = if ($SystemProductName) { ConvertTo-CleanSmbiosString $SystemProductName $detSysProd } elseif ($isBareMetal) { $detSysProd } else { "Limiar Parallel ($detBoardProd)" }
            version = if ($SystemVersion) { ConvertTo-CleanSmbiosString $SystemVersion $detSysVer } else { $detSysVer }
            sku_number = if ($SystemSkuNumber) { ConvertTo-CleanSmbiosString $SystemSkuNumber $parallelSku } else { $parallelSku }
            family = if ($SystemFamily) { ConvertTo-CleanSmbiosString $SystemFamily $detSysFam } elseif ($isBareMetal) { $detSysFam } else { 'Limiar Desktop' }
        }
        baseboard = [ordered]@{
            manufacturer = if ($BaseboardManufacturer) { ConvertTo-CleanSmbiosString $BaseboardManufacturer $detBoardMfg } elseif ($isBareMetal) { $detBoardMfg } else { 'Limiar' }
            product_name = if ($BaseboardProductName) { ConvertTo-CleanSmbiosString $BaseboardProductName $detBoardProd } elseif ($isBareMetal) { $detBoardProd } else { 'Limiar Reference Board' }
            version = if ($BaseboardVersion) { ConvertTo-CleanSmbiosString $BaseboardVersion $detBoardVer } else { $detBoardVer }
            asset_tag = if ($BaseboardAssetTag) { ConvertTo-CleanSmbiosString $BaseboardAssetTag 'Default string' } else { 'Default string' }
            location = if ($BaseboardLocation) { ConvertTo-CleanSmbiosString $BaseboardLocation 'Default string' } else { 'Default string' }
        }
        chassis = [ordered]@{
            manufacturer = if ($ChassisManufacturer) { ConvertTo-CleanSmbiosString $ChassisManufacturer $detChassisMfg } elseif ($isBareMetal) { $detChassisMfg } else { 'Limiar' }
            version = if ($ChassisVersion) { ConvertTo-CleanSmbiosString $ChassisVersion $detChassisVer } else { $detChassisVer }
            asset_tag = if ($ChassisAssetTag) { ConvertTo-CleanSmbiosString $ChassisAssetTag 'Default string' } else { 'Default string' }
            sku_number = if ($ChassisSkuNumber) { ConvertTo-CleanSmbiosString $ChassisSkuNumber 'Default string' } else { 'Default string' }
            type = if ($null -ne $ChassisType) { [int]$ChassisType } else { $detChassisType }
        }
    }
}

# Validate immediately against the exact firmware header/DSC producer
$generated = ConvertTo-LimiarFirmwareFiles $profile
$profileJson = ($profile | ConvertTo-Json -Depth 6).Replace("`r`n", "`n") + "`n"

if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    if ((Test-Path -LiteralPath $OutputPath) -and -not $Force) {
        throw "Output file already exists (use -Force to overwrite): $OutputPath"
    }
    $parent = Split-Path -Parent $OutputPath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        [void][IO.Directory]::CreateDirectory($parent)
    }
    [IO.File]::WriteAllText($OutputPath, $profileJson, [Text.UTF8Encoding]::new($false))
}

[ordered]@{
    status = 'validated'
    mode = $Mode
    output_path = if ($OutputPath) { $OutputPath } else { $null }
    serials_and_uuids_excluded = $true
    detected_host_summary = [ordered]@{
        bios_vendor = $detBiosVendor
        bios_version = $detBiosVersion
        baseboard = "$detBoardMfg $detBoardProd"
        acpi_oem_id = $detOemId
        chassis_type = $detChassisType
    }
    profile = $profile
    generated_header_lines = ($generated.Header.TrimEnd("`n") -split "`n").Count
    generated_dsc_lines = ($generated.Dsc.TrimEnd("`n") -split "`n").Count
} | ConvertTo-Json -Depth 8

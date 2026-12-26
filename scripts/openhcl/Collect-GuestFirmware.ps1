#requires -Version 5.1
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
<#
.SYNOPSIS
    Captures raw SMBIOS (RSMB) and ACPI table headers inside a Windows guest
    for offline verification against a Limiar schema-v2 firmware profile.
#>
[CmdletBinding()]
param(
    [guid]$ExpectedUuid = [guid]::Empty,
    [string]$OutputPath = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$product = Get-CimInstance -ClassName Win32_ComputerSystemProduct
if ($ExpectedUuid -ne [guid]::Empty -and [guid]$product.UUID -ne $ExpectedUuid) {
    throw "Guest UUID mismatch: expected $ExpectedUuid, observed $($product.UUID)"
}

if (-not ('LimiarOpenHclFirmwareCapture' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class LimiarOpenHclFirmwareCapture {
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint GetSystemFirmwareTable(
        uint provider, uint id, IntPtr buffer, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint EnumSystemFirmwareTables(
        uint provider, IntPtr buffer, uint size);
    public static byte[] Read(uint provider, uint id) {
        uint size = GetSystemFirmwareTable(provider, id, IntPtr.Zero, 0);
        if (size == 0)
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Firmware table unavailable");
        if (size > 4194304)
            throw new InvalidOperationException("Firmware table exceeds capture bound");
        IntPtr buffer = Marshal.AllocHGlobal((int)size);
        try {
            uint read = GetSystemFirmwareTable(provider, id, buffer, size);
            if (read != size) throw new InvalidOperationException("Firmware table size changed");
            byte[] result = new byte[size];
            Marshal.Copy(buffer, result, 0, (int)size);
            return result;
        } finally { Marshal.FreeHGlobal(buffer); }
    }
    public static byte[] EnumerateAcpi() {
        const uint provider = 0x41435049;
        uint size = EnumSystemFirmwareTables(provider, IntPtr.Zero, 0);
        if (size == 0)
            throw new Win32Exception(Marshal.GetLastWin32Error(), "ACPI enumeration unavailable");
        if (size > 65536 || (size % 4) != 0)
            throw new InvalidOperationException("Invalid ACPI enumeration size");
        IntPtr buffer = Marshal.AllocHGlobal((int)size);
        try {
            uint read = EnumSystemFirmwareTables(provider, buffer, size);
            if (read != size) throw new InvalidOperationException("ACPI enumeration size changed");
            byte[] result = new byte[size];
            Marshal.Copy(buffer, result, 0, (int)size);
            return result;
        } finally { Marshal.FreeHGlobal(buffer); }
    }
}
'@
}

$system = Get-CimInstance -ClassName Win32_ComputerSystem
$bios = Get-CimInstance -ClassName Win32_BIOS
$os = Get-CimInstance -ClassName Win32_OperatingSystem
[byte[]]$rawSmbios = [LimiarOpenHclFirmwareCapture]::Read(0x52534D42, 0)
if ($rawSmbios.Length -lt 8 -or $rawSmbios.Length -gt 1MB) {
    throw 'Invalid RawSMBIOSData capture size'
}

$acpiHeaders = [Collections.Generic.List[object]]::new()
$tableIds = @()
$enumerationError = $null
try {
    [byte[]]$enumeration = [LimiarOpenHclFirmwareCapture]::EnumerateAcpi()
    $tableIds = @(
        for ($index = 0; $index -lt $enumeration.Length; $index += 4) {
            [BitConverter]::ToUInt32($enumeration, $index)
        }
    )
    foreach ($tableId in @($tableIds | Sort-Object -Unique)) {
        $idText = [Text.Encoding]::ASCII.GetString([BitConverter]::GetBytes([uint32]$tableId))
        try {
            [byte[]]$table = [LimiarOpenHclFirmwareCapture]::Read(0x41435049, $tableId)
            if ($table.Length -lt 8) { throw 'Truncated ACPI table' }
            $signature = [Text.Encoding]::ASCII.GetString($table, 0, 4)
            $declaredLength = [BitConverter]::ToUInt32($table, 4)
            if ($declaredLength -gt $table.Length -or $declaredLength -lt 8) {
                throw 'ACPI length exceeds returned data or omits its prefix'
            }
            $hasStandardHeader = $signature -ne 'FACS'
            if ($hasStandardHeader -and $declaredLength -lt 36) {
                throw 'Truncated standard ACPI header'
            }
            $sha = [Security.Cryptography.SHA256]::Create()
            try {
                $tableHash = ([BitConverter]::ToString($sha.ComputeHash($table))).Replace('-', '').ToLowerInvariant()
            } finally { $sha.Dispose() }
            $entry = [ordered]@{
                table_id = $idText
                signature = $signature
                enumeration_occurrences = @($tableIds | Where-Object { $_ -eq $tableId }).Count
                returned_length = $table.Length
                declared_length = $declaredLength
                table_sha256 = $tableHash
                standard_header = $hasStandardHeader
                error = $null
            }
            if ($hasStandardHeader) {
                $checksum = 0
                for ($index = 0; $index -lt $declaredLength; $index++) {
                    $checksum = ($checksum + [int]$table[$index]) -band 255
                }
                $entry.header_base64 = [Convert]::ToBase64String($table, 0, 36)
                $entry.revision = [int]$table[8]
                $entry.checksum_valid = $checksum -eq 0
                $entry.oem_id = [Text.Encoding]::ASCII.GetString($table, 10, 6)
                $entry.oem_table_id = [Text.Encoding]::ASCII.GetString($table, 16, 8)
                $entry.oem_revision = [BitConverter]::ToUInt32($table, 24)
                $entry.creator_id = [Text.Encoding]::ASCII.GetString($table, 28, 4)
                $entry.creator_revision = [BitConverter]::ToUInt32($table, 32)
                if ($signature -eq 'FACP' -and $declaredLength -ge 46) {
                    $entry.preferred_pm_profile = [int]$table[45]
                }
                if ($signature -eq 'FACP' -and $declaredLength -ge 116) {
                    $fadtFlags = [BitConverter]::ToUInt32($table, 112)
                    $entry.fadt_flags = $fadtFlags
                    $entry.low_power_s0_idle_capable = (($fadtFlags -band 0x00200000) -ne 0)
                }
            }
            [void]$acpiHeaders.Add($entry)
        } catch {
            [void]$acpiHeaders.Add([ordered]@{
                table_id = $idText
                enumeration_occurrences = @($tableIds | Where-Object { $_ -eq $tableId }).Count
                error = $_.Exception.Message
            })
        }
    }
} catch {
    $enumerationError = $_.Exception.Message
}

$report = [ordered]@{
    schema_version = 1
    scope = 'openhcl_windows_guest_firmware_capture'
    captured_utc = [DateTime]::UtcNow.ToString('o')
    os = [ordered]@{ caption = $os.Caption; version = $os.Version; build = $os.BuildNumber }
    system = [ordered]@{
        manufacturer = $system.Manufacturer
        product = $system.Model
        version = $product.Version
        uuid = $product.UUID
        sku = $system.SystemSKUNumber
        family = $system.SystemFamily
        logical_processors = $system.NumberOfLogicalProcessors
        total_physical_memory_bytes = $system.TotalPhysicalMemory
        hypervisor_present = $system.HypervisorPresent
    }
    bios = [ordered]@{
        manufacturer = $bios.Manufacturer
        version = $bios.SMBIOSBIOSVersion
        release_date = $bios.ReleaseDate.ToUniversalTime().ToString('o')
    }
    raw_smbios_base64 = [Convert]::ToBase64String($rawSmbios)
    acpi = [ordered]@{
        enumerated_table_ids = @($tableIds | ForEach-Object {
            [Text.Encoding]::ASCII.GetString([BitConverter]::GetBytes([uint32]$_))
        })
        headers = @($acpiHeaders.ToArray())
        enumeration_error = $enumerationError
    }
}

$json = $report | ConvertTo-Json -Depth 10
if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    [IO.File]::WriteAllText($OutputPath, $json, [Text.UTF8Encoding]::new($false))
}
$json

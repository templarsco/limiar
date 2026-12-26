#requires -Version 7.0
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'scripts\openhcl\Firmware.psm1') -Force

$script:assertions = 0
function Assert-True {
    param([bool]$Value, [string]$Name)
    if (-not $Value) { throw "Assertion failed: $Name" }
    $script:assertions++
}

# 1. Verify bare-metal reference profile parses and generates expected macros
$bmPath = Join-Path $root 'profiles\openhcl\bare-metal-reference.json'
$bmText = Get-Content -LiteralPath $bmPath -Raw
Assert-True ($bmText -cnotmatch '[^\x00-\x7F]') 'bare-metal reference is pure ASCII'
$bmProfile = $bmText | ConvertFrom-Json -AsHashtable
$bmFiles = ConvertTo-LimiarFirmwareFiles $bmProfile
Assert-True ($bmProfile.bios.virtual_machine -eq $false) 'bare-metal clears VM bit'
Assert-True ($bmFiles.Header.Contains('#define LIMIAR_BIOS_CHARACTERISTICS_EXT2 0x0C')) 'bare-metal emits 0x0C ext2'
Assert-True ($bmFiles.Header.Contains('#define LIMIAR_ACPI_PREFERRED_PM_PROFILE 1')) 'bare-metal sets desktop PM profile'
Assert-True ($bmFiles.Header.Contains('#define LIMIAR_ACPI_PROFILE_REPLACEMENT_HEADERS 1')) 'bare-metal enables replacement headers'
Assert-True ($bmFiles.Header.Contains('#define LIMIAR_ACPI_WAET_ENABLED 0')) 'bare-metal disables WAET'
Assert-True ($bmFiles.Header.Contains('#define LIMIAR_ACPI_PCH_CONTAINER_ENABLED 1')) 'bare-metal enables PCH container'
Assert-True ($bmFiles.Header.Contains('#define LIMIAR_CHASSIS_TYPE 3')) 'bare-metal sets desktop chassis'

# 2. Test New-ParallelSmbiosProfile.ps1 against a synthetic AMD AM5 DIY host snapshot
$tempDir = Join-Path ([IO.Path]::GetTempPath()) ('limiar-parallel-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tempDir)
try {
    $amdSnapshot = [ordered]@{
        bios = [ordered]@{
            vendor = 'American Megatrends Inc.'
            version = '3057'
            release_date = '20250918000000.000000+000'
            release_major = 30
            release_minor = 57
        }
        acpi = [ordered]@{
            oem_id = 'ALASKA'
            oem_table_id = 'A M I'
            oem_revision = 17244169
            creator_id = 'AMI'
            creator_revision = 65555
            preferred_pm_profile = 1
        }
        system = [ordered]@{
            manufacturer = 'System manufacturer'
            product_name = 'System Product Name'
            version = 'System Version'
            sku_number = 'SKU'
            family = 'To be filled by O.E.M.'
            serial = 'SENSITIVE-HOST-SERIAL-12345'
            uuid = '11111111-2222-3333-4444-555555555555'
        }
        baseboard = [ordered]@{
            manufacturer = 'ExampleBoard Inc.'
            product_name = 'X870E-PRO-WIFI'
            version = 'Rev 1.xx'
            serial = 'BOARD-SECRET-9999'
        }
        chassis = [ordered]@{
            manufacturer = 'Default string'
            version = 'Default string'
            type = 3
        }
    }
    $snapPath = Join-Path $tempDir 'amd-host.json'
    $outPath = Join-Path $tempDir 'parallel-baremetal.json'
    [IO.File]::WriteAllText($snapPath, ($amdSnapshot | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

    $builderScript = Join-Path $root 'scripts\openhcl\New-ParallelSmbiosProfile.ps1'
    $rawOut = & $builderScript -Mode BareMetal -InputSnapshot $snapPath -OutputPath $outPath | Out-String
    $result = $rawOut | ConvertFrom-Json
    Assert-True ($result.status -ceq 'validated') 'parallel builder validates output'
    Assert-True ($result.serials_and_uuids_excluded -eq $true) 'serial exclusion flag set'

    $writtenText = Get-Content -LiteralPath $outPath -Raw
    Assert-True (-not $writtenText.Contains('SENSITIVE-HOST-SERIAL-12345')) 'system serial never copied'
    Assert-True (-not $writtenText.Contains('BOARD-SECRET-9999')) 'board serial never copied'
    Assert-True (-not $writtenText.Contains('11111111-2222-3333-4444-555555555555')) 'host UUID never copied'

    $writtenProfile = $writtenText | ConvertFrom-Json -AsHashtable
    Assert-True ($writtenProfile.bios.release_date -ceq '09/18/2025') 'CIM date normalized to MM/dd/yyyy'
    Assert-True ($writtenProfile.bios.virtual_machine -eq $false) 'BareMetal mode clears VM bit'
    Assert-True ($writtenProfile.acpi.oem_id -ceq 'ALASKA') 'ACPI OEM ID preserved'
    Assert-True ($writtenProfile.acpi.oem_table_id -ceq 'A M I   ') 'ACPI OEM Table ID padded to 8 bytes'
    Assert-True ($writtenProfile.acpi.creator_id -ceq 'AMI ') 'ACPI Creator ID padded to 4 bytes'
    Assert-True ($writtenProfile.machine.system.product_name -ceq 'X870E-PRO-WIFI') 'DIY placeholder replaced with board model'
    Assert-True ($writtenProfile.machine.system.sku_number -ceq 'X870E-PRO-WIFI-VM') 'parallel SKU derived'
    $gen = ConvertTo-LimiarFirmwareFiles $writtenProfile
    Assert-True ($gen.Header.Contains('#define LIMIAR_SYSTEM_SKU_NUMBER "X870E-PRO-WIFI-VM"')) 'parallel profile generates clean C header'

    # 3. Test Neutral mode + custom CLI overrides
    $neutralOut = Join-Path $tempDir 'parallel-neutral.json'
    $neutralRaw = & $builderScript -Mode Neutral -InputSnapshot $snapPath `
        -SystemProductName 'Custom Workstation 9950' `
        -AcpiOemId 'CUSTOM' `
        -ChassisType 7 `
        -OutputPath $neutralOut | Out-String
    $neutralProfile = Get-Content -LiteralPath $neutralOut -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($neutralProfile.bios.virtual_machine -eq $true) 'Neutral mode keeps VM bit'
    Assert-True ($neutralProfile.bios.vendor -ceq 'Limiar') 'Neutral mode uses Limiar vendor'
    Assert-True ($neutralProfile.machine.system.product_name -ceq 'Custom Workstation 9950') 'CLI product override honored'
    Assert-True ($neutralProfile.acpi.oem_id -ceq 'CUSTOM') 'CLI ACPI OEM override honored'
    Assert-True ($neutralProfile.machine.chassis.type -eq 7) 'CLI chassis type override honored'
    Assert-True (-not $neutralProfile.acpi.Contains('waet_enabled')) 'Neutral mode omits experimental WAET override'
    [void](ConvertTo-LimiarFirmwareFiles $neutralProfile)

    # 4. Verify New-OpenHclVm.ps1 dry-run mode does not mutate anything
    $dummyIgvm = Join-Path $tempDir 'dummy.bin'
    [IO.File]::WriteAllBytes($dummyIgvm, [byte[]](1..32))
    $vmPlanRaw = & (Join-Path $root 'scripts\openhcl\New-OpenHclVm.ps1') -VmName 'Test-DryRun-VM' -IgvmPath $dummyIgvm | Out-String
    $vmPlan = $vmPlanRaw | ConvertFrom-Json
    Assert-True ($vmPlan.mode -ceq 'dry_run') 'New-OpenHclVm defaults to dry_run'
    Assert-True ($vmPlan.vm_name -ceq 'Test-DryRun-VM') 'New-OpenHclVm reports target VM name'
    Assert-True ($vmPlan.igvm_sha256.Length -eq 64) 'New-OpenHclVm hashes IGVM in dry_run'
} finally {
    if (Test-Path -LiteralPath $tempDir) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force
    }
}

Write-Host "$($script:assertions) parallel SMBIOS and bare-metal profile assertions passed"

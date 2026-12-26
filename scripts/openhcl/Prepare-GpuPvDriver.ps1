#requires -Version 7.0
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
<#
.SYNOPSIS
    Vendor-aware (AMD & NVIDIA) GPU-PV driver payload discovery, manifest
    builder, and guest installer generator.
.DESCRIPTION
    Discovers the active DriverStore package for an explicitly selected
    partitionable GPU via DEVPKEY_Device_Service -> ImagePath, then inspects
    the adapter's active Display Class registry key to collect companion
    DriverStore packages (such as AMD's amdogl.inf_amd64_* OpenGL companion)
    and, for NVIDIA GPUs, matching signed System32/SysWOW64 user-mode runtime
    DLLs (nvapi64.dll, nvcuda.dll, nvEncodeAPI64.dll, etc.).
    Verifies every copied file by SHA-256 and generates Install-GuestGpuPvDriver.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Adapter,
    [string]$OutputDirectory = '',
    [string]$MockInputPath = '',
    [switch]$DryRun,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$nvidiaSystem32Companions = @(
    'nvapi64.dll',
    'nvcuda.dll',
    'nvEncodeAPI64.dll',
    'nvcuvid.dll',
    'nvFBC64.dll',
    'nvml.dll',
    'nvopencl64.dll',
    'nvofapi64.dll',
    'nvdxgdmal64.dll',
    'nvoptix.dll',
    'nvdispco64.dll'
)
$nvidiaSysWow64Companions = @(
    'nvapi.dll',
    'nvcuda.dll',
    'nvEncodeAPI.dll',
    'nvcuvid.dll',
    'nvFBC.dll',
    'nvopencl32.dll'
)

function Resolve-GpuVendor {
    param([string]$DeviceInterface, [string]$AdapterName)
    if ($DeviceInterface -match 'VEN_1002' -or $AdapterName -imatch 'AMD|Radeon') { return 'AMD' }
    if ($DeviceInterface -match 'VEN_10DE' -or $AdapterName -imatch 'NVIDIA|GeForce|RTX|Quadro|Tesla') { return 'NVIDIA' }
    if ($DeviceInterface -match 'VEN_8086' -or $AdapterName -imatch 'Intel|Arc') { return 'Intel' }
    return 'Unknown'
}

function Normalize-WindowsSystemPath {
    param([string]$RawPath, [string]$WindowsRoot)
    if ([string]::IsNullOrWhiteSpace($RawPath)) { return $null }
    $p = [Environment]::ExpandEnvironmentVariables($RawPath.Trim().Trim('"'))
    if ($p.StartsWith('\SystemRoot\', [StringComparison]::OrdinalIgnoreCase)) {
        $p = Join-Path $WindowsRoot $p.Substring(12)
    } elseif ($p.StartsWith('\??\')) {
        $p = $p.Substring(4)
    } elseif ($p -match '^[A-Za-z]:\\') {
        # absolute Windows path
    } elseif ($p.StartsWith('System32\', [StringComparison]::OrdinalIgnoreCase) -or
              $p.StartsWith('SysWOW64\', [StringComparison]::OrdinalIgnoreCase)) {
        $p = Join-Path $WindowsRoot $p
    }
    return $p
}

function Extract-DriverStorePackageName {
    param([string]$FilePath, [string]$FileRepositoryRoot)
    if ([string]::IsNullOrWhiteSpace($FilePath)) { return $null }
    $normalized = $FilePath.Replace('/', '\')
    $marker = 'DriverStore\FileRepository\'
    $idx = $normalized.IndexOf($marker, [StringComparison]::OrdinalIgnoreCase)
    if ($idx -ge 0) {
        $tail = $normalized.Substring($idx + $marker.Length)
        $parts = $tail.Split('\', [StringSplitOptions]::RemoveEmptyEntries)
        if ($parts.Count -ge 1) { return $parts[0] }
    }
    if (-not [string]::IsNullOrWhiteSpace($FileRepositoryRoot)) {
        $fullRepo = [IO.Path]::GetFullPath($FileRepositoryRoot).TrimEnd('\', '/')
        try {
            $full = [IO.Path]::GetFullPath($FilePath)
            if ($full.StartsWith($fullRepo + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                $rel = $full.Substring($fullRepo.Length + 1)
                return $rel.Split([IO.Path]::DirectorySeparatorChar, [StringSplitOptions]::RemoveEmptyEntries)[0]
            }
        } catch {}
    }
    return $null
}

function Assert-NoReparsePoints {
    param([string]$RootPath)
    $rootItem = Get-Item -LiteralPath $RootPath -Force
    if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Refusing reparse point: $RootPath"
    }
    $bad = @(Get-ChildItem -LiteralPath $RootPath -Recurse -Force -ErrorAction Stop |
        Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint })
    if ($bad.Count -gt 0) {
        throw "Driver payload contains reparse points: $($bad[0].FullName)"
    }
}

function Get-LiveHostGpuPayloadInfo {
    param([string]$AdapterSelector)
    if (-not $IsWindows) {
        throw 'Live GPU-PV discovery requires Windows; use -MockInputPath for offline testing.'
    }
    $root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
    $invScript = Join-Path $root 'scripts\gpu-pv-inventory.ps1'
    $inventory = & $invScript | ConvertFrom-Json
    if ($inventory.status -cne 'queried') {
        throw "Partitionable GPU inventory unavailable: $($inventory.error)"
    }
    $matches = @($inventory.adapters | Where-Object {
        $_.device_interface -ieq $AdapterSelector -or
        $_.name.IndexOf($AdapterSelector, [StringComparison]::OrdinalIgnoreCase) -ge 0
    })
    if ([string]::IsNullOrWhiteSpace($AdapterSelector) -or $matches.Count -ne 1) {
        $avail = ($inventory.adapters | ForEach-Object { "$($_.name) [$($_.device_interface)]" }) -join '; '
        throw "Select exactly one partitionable GPU (matched $($matches.Count)). Available: $avail"
    }
    $gpu = $matches[0]
    $parts = $gpu.device_interface.Substring(4).Split('#')
    if ($parts.Count -lt 4 -or $parts[0] -cne 'PCI') {
        throw "Expected a PCI GPU device interface: $($gpu.device_interface)"
    }
    $instanceId = $parts[0..2] -join '\'
    $serviceName = (Get-PnpDeviceProperty -InstanceId $instanceId -KeyName DEVPKEY_Device_Service -ErrorAction Stop).Data
    if ($serviceName -cnotmatch '^[A-Za-z0-9_-]{1,128}$') {
        throw "Invalid GPU service identifier: $serviceName"
    }
    $rawImagePath = (Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName" -ErrorAction Stop).ImagePath
    $winRoot = $env:SystemRoot
    $fileRepo = [IO.Path]::GetFullPath((Join-Path $winRoot 'System32\DriverStore\FileRepository'))
    $serviceImage = Normalize-WindowsSystemPath $rawImagePath $winRoot

    $driverClassRef = (Get-PnpDeviceProperty -InstanceId $instanceId -KeyName DEVPKEY_Device_Driver -ErrorAction SilentlyContinue).Data
    $classValues = [Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($driverClassRef)) {
        $classKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$driverClassRef"
        if (Test-Path -LiteralPath $classKey) {
            $props = Get-ItemProperty -LiteralPath $classKey -ErrorAction SilentlyContinue
            foreach ($propName in @(
                'UserModeDriverName', 'UserModeDriverNameWow',
                'OpenGLDriverName', 'OpenGLDriverNameWow',
                'OpenGLVendorName', 'OpenGLVendorNameWow',
                'OpenCLDriverName', 'OpenCLDriverNameWow',
                'VulkanDriverName', 'VulkanDriverNameWow',
                'InstalledDisplayDrivers'
            )) {
                if ($props.PSObject.Properties[$propName]) {
                    foreach ($entry in @($props.$propName)) {
                        if (-not [string]::IsNullOrWhiteSpace([string]$entry)) {
                            $classValues.Add([string]$entry)
                        }
                    }
                }
            }
        }
    }

    return [ordered]@{
        adapter_name = [string]$gpu.name
        device_interface = [string]$gpu.device_interface
        driver_version = [string]$gpu.driver_version
        instance_id = $instanceId
        service_name = [string]$serviceName
        service_image = $serviceImage
        windows_root = $winRoot
        file_repository_root = $fileRepo
        class_driver_references = @($classValues.ToArray())
    }
}

if (-not [string]::IsNullOrWhiteSpace($MockInputPath)) {
    $resolvedMock = (Resolve-Path -LiteralPath $MockInputPath -ErrorAction Stop).Path
    $info = Get-Content -LiteralPath $resolvedMock -Raw | ConvertFrom-Json -AsHashtable
} else {
    $info = Get-LiveHostGpuPayloadInfo $Adapter
}

$vendor = Resolve-GpuVendor -DeviceInterface $info.device_interface -AdapterName $info.adapter_name
$fileRepoRoot = [IO.Path]::GetFullPath($info.file_repository_root)
$winRoot = [IO.Path]::GetFullPath($info.windows_root)

$primaryPkg = Extract-DriverStorePackageName -FilePath $info.service_image -FileRepositoryRoot $fileRepoRoot
if ([string]::IsNullOrWhiteSpace($primaryPkg)) {
    throw "Primary GPU service image is not inside DriverStore\FileRepository: $($info.service_image)"
}

$packageSet = [Collections.Generic.List[string]]::new()
$packageSet.Add($primaryPkg)
foreach ($ref in @($info.class_driver_references)) {
    $pkg = Extract-DriverStorePackageName -FilePath $ref -FileRepositoryRoot $fileRepoRoot
    if (-not [string]::IsNullOrWhiteSpace($pkg) -and -not ($packageSet -icontains $pkg)) {
        $packageSet.Add($pkg)
    }
}

$discoveredPackages = @(
    foreach ($pkgName in $packageSet) {
        $pkgPath = Join-Path $fileRepoRoot $pkgName
        if (-not (Test-Path -LiteralPath $pkgPath -PathType Container)) {
            throw "Referenced DriverStore package missing: $pkgPath"
        }
        Assert-NoReparsePoints $pkgPath
        $pkgFiles = @(Get-ChildItem -LiteralPath $pkgPath -Recurse -File |
            Where-Object { $_.Extension -notin @('.log', '.etl', '.tmp') } |
            Sort-Object FullName)
        if ($pkgFiles.Count -eq 0 -or $pkgFiles.Count -gt 10000) {
            throw "Unexpected file count ($($pkgFiles.Count)) in package $pkgName"
        }
        [pscustomobject]@{
            name = $pkgName
            role = if ($pkgName -ieq $primaryPkg) { 'primary' } else { 'companion' }
            source_path = $pkgPath
            file_count = $pkgFiles.Count
            total_bytes = [int64](($pkgFiles | Measure-Object -Property Length -Sum).Sum)
            files = $pkgFiles
        }
    }
)

# Discover System32 / SysWOW64 user-mode companions (primarily required for NVIDIA GPU-PV)
$sys32Root = Join-Path $winRoot 'System32'
$wow64Root = Join-Path $winRoot 'SysWOW64'
$sys32Companions = [Collections.Generic.List[object]]::new()
$wow64Companions = [Collections.Generic.List[object]]::new()

if ($vendor -ceq 'NVIDIA') {
    foreach ($dll in $nvidiaSystem32Companions) {
        $full = Join-Path $sys32Root $dll
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            $item = Get-Item -LiteralPath $full -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Refusing reparse point companion DLL: $full"
            }
            $sys32Companions.Add($item)
        }
    }
    foreach ($dll in $nvidiaSysWow64Companions) {
        $full = Join-Path $wow64Root $dll
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            $item = Get-Item -LiteralPath $full -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Refusing reparse point companion DLL: $full"
            }
            $wow64Companions.Add($item)
        }
    }
}

[int64]$totalPackageBytes = 0
[int]$totalPackageFiles = 0
foreach ($pkg in $discoveredPackages) {
    $totalPackageBytes += [int64]$pkg.total_bytes
    $totalPackageFiles += [int]$pkg.file_count
}
if ($totalPackageBytes -gt 4GB) {
    throw "Combined GPU driver payload exceeds 4 GiB safety limit ($totalPackageBytes bytes)"
}
[int64]$sys32Bytes = 0
foreach ($f in $sys32Companions) { $sys32Bytes += [int64]$f.Length }
[int64]$wow64Bytes = 0
foreach ($f in $wow64Companions) { $wow64Bytes += [int64]$f.Length }

$notes = switch ($vendor) {
    'AMD' {
        @(
            'Lab-verified vendor path (Radeon RX 9070 XT on native OpenHCL + GPU-PV).'
            'Includes primary u*.inf_amd64_* package plus active OpenGL/registry companion packages (e.g. amdogl.inf_amd64_* to prevent Error 126).'
        )
    }
    'NVIDIA' {
        @(
            'Community-path NVIDIA GPU-PV layout: stages DriverStore nv*.inf_amd64_* package(s) into guest HostDriverStore plus matching System32/SysWOW64 nv*.dll companions (nvapi64.dll, nvcuda.dll, nvEncodeAPI64.dll, etc.).'
            'Not yet hardware-verified in Limiar''s AMD-only lab; validate with limiar.exe gpu list and limiar.exe gpu test inside the guest.'
        )
    }
    default {
        @(
            'Generic vendor discovery via active service ImagePath and Display Class registry references.'
        )
    }
}

if ($DryRun -or [string]::IsNullOrWhiteSpace($OutputDirectory)) {
    [ordered]@{
        schema_version = 2
        mode = 'dry_run'
        vendor = $vendor
        adapter_name = $info.adapter_name
        device_interface = $info.device_interface
        driver_version = $info.driver_version
        service_name = $info.service_name
        driver_store_packages = @($discoveredPackages | ForEach-Object {
            [ordered]@{
                name = $_.name
                role = $_.role
                file_count = $_.file_count
                total_bytes = $_.total_bytes
            }
        })
        system32_companions = @($sys32Companions | ForEach-Object { $_.Name })
        syswow64_companions = @($wow64Companions | ForEach-Object { $_.Name })
        total_files = $totalPackageFiles + $sys32Companions.Count + $wow64Companions.Count
        total_bytes = $totalPackageBytes + $sys32Bytes + $wow64Bytes
        notes = $notes
    } | ConvertTo-Json -Depth 7
    return
}

if ((Test-Path -LiteralPath $OutputDirectory) -and -not $Force) {
    throw "Output directory already exists (use -Force to replace): $OutputDirectory"
}
if (Test-Path -LiteralPath $OutputDirectory) {
    Remove-Item -LiteralPath $OutputDirectory -Recurse -Force
}
[void][IO.Directory]::CreateDirectory($OutputDirectory)

$manifestPackages = @(
    foreach ($pkg in $discoveredPackages) {
        $dstPkgRoot = Join-Path $OutputDirectory (Join-Path 'HostDriverStore\FileRepository' $pkg.name)
        [void][IO.Directory]::CreateDirectory($dstPkgRoot)
        $entries = @(
            foreach ($file in $pkg.files) {
                $rel = [IO.Path]::GetRelativePath($pkg.source_path, $file.FullName).Replace('\', '/')
                $dst = Join-Path $dstPkgRoot $rel
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst))
                [IO.File]::Copy($file.FullName, $dst, $false)
                $srcHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
                $dstHash = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($srcHash -cne $dstHash) {
                    throw "File hash changed during staging: $($file.FullName)"
                }
                [ordered]@{ path = $rel; sha256 = $srcHash; bytes = $file.Length }
            }
        )
        [ordered]@{
            name = $pkg.name
            role = $pkg.role
            file_count = $entries.Count
            files = $entries
        }
    }
)

function Copy-CompanionList {
    param([object[]]$Items, [string]$Subfolder)
    if ($Items.Count -eq 0) { return @() }
    $dstDir = Join-Path $OutputDirectory $Subfolder
    [void][IO.Directory]::CreateDirectory($dstDir)
    return @(
        foreach ($item in $Items) {
            $dst = Join-Path $dstDir $item.Name
            [IO.File]::Copy($item.FullName, $dst, $false)
            $srcHash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            $dstHash = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($srcHash -cne $dstHash) {
                throw "Companion DLL hash changed during staging: $($item.FullName)"
            }
            [ordered]@{ name = $item.Name; sha256 = $srcHash; bytes = $item.Length }
        }
    )
}

$stagedSys32 = @(Copy-CompanionList -Items @($sys32Companions.ToArray()) -Subfolder 'System32')
$stagedWow64 = @(Copy-CompanionList -Items @($wow64Companions.ToArray()) -Subfolder 'SysWOW64')

$manifest = [ordered]@{
    schema_version = 2
    created_utc = [DateTime]::UtcNow.ToString('o')
    vendor = $vendor
    adapter_name = $info.adapter_name
    device_interface = $info.device_interface
    driver_version = $info.driver_version
    service_name = $info.service_name
    packages = $manifestPackages
    system32_companions = $stagedSys32
    syswow64_companions = $stagedWow64
    notes = $notes
}
$manifestPath = Join-Path $OutputDirectory 'driver-manifest.json'
$utf8NoBom = [Text.UTF8Encoding]::new($false)
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 8), $utf8NoBom)

$guestInstaller = @'
#requires -Version 5.1
# Generated by Limiar scripts/openhcl/Prepare-GpuPvDriver.ps1
# Run inside the Windows guest VM as Administrator from the staged payload directory.
[CmdletBinding()]
param(
    [string]$PayloadRoot = $PSScriptRoot,
    [switch]$ForceOverwrite
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$manifestPath = Join-Path $PayloadRoot 'driver-manifest.json'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    throw "driver-manifest.json not found in $PayloadRoot"
}
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
$verifiedCount = 0

function Copy-AndVerify {
    param([string]$Source, [string]$Destination, [string]$ExpectedSha256)
    $parent = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $parent)) {
        [void][IO.Directory]::CreateDirectory($parent)
    }
    if ((Get-Item -LiteralPath $parent -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Refusing to write through reparse point: $parent"
    }
    if (Test-Path -LiteralPath $Destination -PathType Leaf) {
        $existing = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($existing -ceq $ExpectedSha256) {
            return
        }
        if (-not $ForceOverwrite) {
            throw "Destination exists with a different hash (use -ForceOverwrite to update): $Destination"
        }
    }
    Copy-Item -LiteralPath $Source -Destination $Destination -Force
    $actual = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -cne $ExpectedSha256) {
        throw "SHA-256 verification failed after copy: $Destination"
    }
}

$guestHostStore = Join-Path $env:SystemRoot 'System32\HostDriverStore\FileRepository'
foreach ($pkg in @($manifest.packages)) {
    foreach ($entry in @($pkg.files)) {
        $relWin = $entry.path.Replace('/', '\')
        $src = Join-Path $PayloadRoot (Join-Path (Join-Path 'HostDriverStore\FileRepository' $pkg.name) $relWin)
        $dst = Join-Path (Join-Path $guestHostStore $pkg.name) $relWin
        Copy-AndVerify -Source $src -Destination $dst -ExpectedSha256 $entry.sha256
        $verifiedCount++
    }
}

foreach ($entry in @($manifest.system32_companions)) {
    $src = Join-Path $PayloadRoot (Join-Path 'System32' $entry.name)
    $dst = Join-Path $env:SystemRoot (Join-Path 'System32' $entry.name)
    Copy-AndVerify -Source $src -Destination $dst -ExpectedSha256 $entry.sha256
    $verifiedCount++
}

foreach ($entry in @($manifest.syswow64_companions)) {
    $src = Join-Path $PayloadRoot (Join-Path 'SysWOW64' $entry.name)
    $dst = Join-Path $env:SystemRoot (Join-Path 'SysWOW64' $entry.name)
    Copy-AndVerify -Source $src -Destination $dst -ExpectedSha256 $entry.sha256
    $verifiedCount++
}

[ordered]@{
    status = 'installed_and_verified'
    vendor = $manifest.vendor
    adapter = $manifest.adapter_name
    driver_version = $manifest.driver_version
    verified_files = $verifiedCount
} | ConvertTo-Json
'@

$installerPath = Join-Path $OutputDirectory 'Install-GuestGpuPvDriver.ps1'
[IO.File]::WriteAllText($installerPath, $guestInstaller.Replace("`r`n", "`n") + "`n", $utf8NoBom)

[ordered]@{
    status = 'payload_staged'
    vendor = $vendor
    adapter_name = $info.adapter_name
    driver_version = $info.driver_version
    output_directory = $OutputDirectory
    manifest_path = $manifestPath
    guest_installer = $installerPath
    packages = @($manifestPackages | ForEach-Object { [ordered]@{ name = $_.name; role = $_.role; files = $_.file_count } })
    system32_companions = $stagedSys32.Count
    syswow64_companions = $stagedWow64.Count
} | ConvertTo-Json -Depth 7

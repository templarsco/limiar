#requires -Version 7.0
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
<#
.SYNOPSIS
    Creates a native Hyper-V Generation-2 VM configured with OpenHCL (VTL2)
    isolation, binds a verified custom IGVM image, and optionally attaches
    nested virtualization and a single explicitly selected GPU-PV adapter.
.DESCRIPTION
    Dry-run by default: pass -Apply in an elevated PowerShell 7 session to
    create the VM and write the lab record under .limiar/openhcl/<VmName>/.
    Never dismounts the host GPU or modifies unrelated VMs.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{1,63}$')]
    [string]$VmName,

    [Parameter(Mandatory = $true)]
    [string]$IgvmPath,

    [ValidateRange(2, 64)][int]$CpuCount = 8,
    [ValidateRange(4, 256)][int]$MemoryGB = 16,
    [ValidateRange(40, 2048)][int]$DiskSizeGB = 120,
    [string]$SwitchName = 'Default Switch',
    [string]$IsoPath = '',
    [string]$GpuInstancePath = '',
    [ValidateRange(1, 8)][int]$LowMmioSpaceGB = 1,
    [ValidateRange(8, 128)][int]$HighMmioSpaceGB = 32,
    [switch]$EnableNestedVirtualization,
    [switch]$IncreaseVtl2Memory,
    [switch]$EnableSecureBoot,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$resolvedIgvm = (Resolve-Path -LiteralPath $IgvmPath -ErrorAction Stop).Path
$igvmHash = (Get-FileHash -LiteralPath $resolvedIgvm -Algorithm SHA256).Hash.ToLowerInvariant()
$labDir = Join-Path $root ".limiar\openhcl\$VmName"
$diskPath = Join-Path $labDir 'system.vhdx'
$vmRoot = Join-Path $labDir 'vm'
$stagedIgvm = Join-Path $labDir (Split-Path -Leaf $resolvedIgvm)
$recordPath = Join-Path $labDir 'lab.json'

$plan = [ordered]@{
    schema_version = 1
    mode = if ($Apply) { 'apply' } else { 'dry_run' }
    execution = 'hyperv_native_vtl2'
    vm_name = $VmName
    cpu_count = $CpuCount
    memory_gb = $MemoryGB
    disk_size_gb = $DiskSizeGB
    switch_name = $SwitchName
    source_igvm = $resolvedIgvm
    igvm_sha256 = $igvmHash
    staged_igvm = $stagedIgvm
    nested_virtualization = [bool]$EnableNestedVirtualization
    increase_vtl2_memory = [bool]$IncreaseVtl2Memory
    secure_boot = [bool]$EnableSecureBoot
    gpu_instance_path = if ($GpuInstancePath) { $GpuInstancePath } else { $null }
    low_mmio_gb = $LowMmioSpaceGB
    high_mmio_gb = $HighMmioSpaceGB
    iso_path = if ($IsoPath) { $IsoPath } else { $null }
    lab_directory = $labDir
}

if (-not $Apply) {
    $plan | ConvertTo-Json -Depth 6
    return
}

if (-not $IsWindows) {
    throw 'New-OpenHclVm.ps1 -Apply requires Windows 11 24H2+ or Windows Server with Hyper-V.'
}
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'New-OpenHclVm.ps1 -Apply must be run from an elevated Administrator PowerShell 7 session.'
}
if (-not (Get-Command Hyper-V\New-VM -ErrorAction SilentlyContinue)) {
    throw 'Hyper-V PowerShell module is not installed. Enable Microsoft-Hyper-V-All first.'
}
if (Hyper-V\Get-VM -Name $VmName -ErrorAction SilentlyContinue) {
    throw "A Hyper-V VM named '$VmName' already exists; refusing to modify or overwrite it."
}
if (Test-Path -LiteralPath $labDir) {
    throw "Lab directory already exists: $labDir"
}
if (-not [string]::IsNullOrWhiteSpace($IsoPath) -and -not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) {
    throw "Windows ISO not found: $IsoPath"
}

$selectedGpu = $null
if (-not [string]::IsNullOrWhiteSpace($GpuInstancePath)) {
    $partGpus = @(Hyper-V\Get-VMHostPartitionableGpu -ErrorAction Stop | Where-Object { $_.Name -ieq $GpuInstancePath })
    if ($partGpus.Count -ne 1) {
        throw "Exact partitionable GPU not found: $GpuInstancePath"
    }
    $selectedGpu = $partGpus[0]
}

if (-not $PSCmdlet.ShouldProcess($VmName, 'Create native OpenHCL Hyper-V VM and bind custom IGVM firmware')) {
    return
}

# 1. Enable host developer firmware loading policy (required by Hyper-V for custom OpenHCL IGVM)
$virtRegPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Virtualization'
if (-not (Test-Path -LiteralPath $virtRegPath)) {
    [void](New-Item -Path $virtRegPath -Force)
}
$existingAllow = (Get-ItemProperty -LiteralPath $virtRegPath -Name 'AllowFirmwareLoadFromFile' -ErrorAction SilentlyContinue).AllowFirmwareLoadFromFile
if ($existingAllow -ne 1) {
    [void](New-ItemProperty -LiteralPath $virtRegPath -Name 'AllowFirmwareLoadFromFile' -PropertyType DWord -Value 1 -Force)
}

# 2. Stage IGVM locally and create Generation-2 OpenHCL VM
[void][IO.Directory]::CreateDirectory($labDir)
Copy-Item -LiteralPath $resolvedIgvm -Destination $stagedIgvm -Force

$ownerToken = [guid]::NewGuid().ToString('D')
$vmParams = @{
    Name = $VmName
    Generation = 2
    GuestStateIsolationType = 'OpenHCL'
    MemoryStartupBytes = ([int64]$MemoryGB * 1GB)
    NewVHDPath = $diskPath
    NewVHDSizeBytes = ([int64]$DiskSizeGB * 1GB)
    Path = $vmRoot
}
if (-not [string]::IsNullOrWhiteSpace($SwitchName)) {
    $sw = Hyper-V\Get-VMSwitch -Name $SwitchName -ErrorAction Stop
    $vmParams.SwitchName = $sw.Name
}

$vm = Hyper-V\New-VM @vmParams -ErrorAction Stop
Hyper-V\Set-VM -VM $vm `
    -Notes "Limiar.OpenHCL:$ownerToken" `
    -AutomaticStartAction Nothing `
    -AutomaticStopAction ShutDown `
    -AutomaticCheckpointsEnabled $false `
    -CheckpointType Disabled `
    -StaticMemory `
    -ErrorAction Stop

Hyper-V\Set-VMProcessor -VM $vm `
    -Count $CpuCount `
    -ExposeVirtualizationExtensions ([bool]$EnableNestedVirtualization) `
    -ErrorAction Stop

Hyper-V\Set-VMFirmware -VM $vm `
    -EnableSecureBoot $(if ($EnableSecureBoot) { 'On' } else { 'Off' }) `
    -ErrorAction Stop

# 3. Grant the VM worker process (NT VIRTUAL MACHINE\<VM-GUID>) Read access to the IGVM image
$item = Get-Item -LiteralPath $stagedIgvm
$acl = [IO.FileSystemAclExtensions]::GetAccessControl($item, [Security.AccessControl.AccessControlSections]::Access)
$vmSid = [Security.Principal.NTAccount]::new('NT VIRTUAL MACHINE', $vm.Id.ToString()).Translate([Security.Principal.SecurityIdentifier])
$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
    $vmSid,
    [Security.AccessControl.FileSystemRights]::Read,
    [Security.AccessControl.AccessControlType]::Allow
))
[IO.FileSystemAclExtensions]::SetAccessControl($item, $acl)

# 4. Bind OpenHCL IGVM firmware via WMI Msvm_VirtualSystemSettingData (matches upstream Set-OpenHCLFirmware)
$vssd = Get-CimInstance -Namespace 'root\virtualization\v2' `
    -ClassName 'Msvm_VirtualSystemSettingData' `
    -Filter "VirtualSystemIdentifier='$($vm.Id)' AND VirtualSystemType='Microsoft:Hyper-V:System:Realized'" `
    -ErrorAction Stop
$vmms = Get-CimInstance -Namespace 'root\virtualization\v2' `
    -ClassName 'Msvm_VirtualSystemManagementService' `
    -ErrorAction Stop
$vssd.GuestFeatureSet = [uint32]0x00000201
$vssd.FirmwareFile = $stagedIgvm
if ($IncreaseVtl2Memory) {
    $vssd.Vtl2AddressSpaceConfigurationMode = [uint16]1
    $vssd.Vtl2AddressRangeSize = [uint64]1024
    $vssd.Vtl2MmioAddressRangeSize = [uint64]512
}
$serializer = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
$xml = [Text.Encoding]::Unicode.GetString(
    $serializer.Serialize($vssd, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None)
)
$mod = Invoke-CimMethod -InputObject $vmms -MethodName 'ModifySystemSettings' -Arguments @{ SystemSettings = $xml } -ErrorAction Stop
if ($mod.ReturnValue -ne 0) {
    throw "ModifySystemSettings failed binding OpenHCL IGVM (ReturnValue=$($mod.ReturnValue))."
}

# 5. Optional ISO attachment
if (-not [string]::IsNullOrWhiteSpace($IsoPath)) {
    $dvd = Hyper-V\Add-VMDvdDrive -VM $vm -Path (Resolve-Path -LiteralPath $IsoPath).Path -Passthru -ErrorAction Stop
    Hyper-V\Set-VMFirmware -VM $vm -FirstBootDevice $dvd -ErrorAction Stop
}

# 6. Optional single GPU-PV partition attachment (never dismounts host GPU)
$gpuAttached = $false
if ($null -ne $selectedGpu) {
    Hyper-V\Set-VM -VM $vm `
        -GuestControlledCacheTypes $true `
        -LowMemoryMappedIoSpace ([uint64]$LowMmioSpaceGB * 1GB) `
        -HighMemoryMappedIoSpace ([uint64]$HighMmioSpaceGB * 1GB) `
        -ErrorAction Stop
    $part = Hyper-V\Add-VMGpuPartitionAdapter -VM $vm -InstancePath $selectedGpu.Name -Passthru -ErrorAction Stop
    if ($part.InstancePath -ine $selectedGpu.Name) {
        Hyper-V\Remove-VMGpuPartitionAdapter -VMGpuPartitionAdapter $part
        throw 'Attached GPU-PV partition did not match requested InstancePath.'
    }
    $gpuAttached = $true
}

$updatedVssd = Get-CimInstance -Namespace 'root\virtualization\v2' `
    -ClassName 'Msvm_VirtualSystemSettingData' `
    -Filter "VirtualSystemIdentifier='$($vm.Id)' AND VirtualSystemType='Microsoft:Hyper-V:System:Realized'" `
    -ErrorAction Stop

$record = [ordered]@{
    schema_version = 1
    execution = 'hyperv_native_vtl2'
    created_utc = [DateTime]::UtcNow.ToString('o')
    name = $vm.Name
    vm_id = $vm.Id.ToString('D')
    bios_guid = ([guid]$updatedVssd.BIOSGUID).ToString('D')
    owner_token = $ownerToken
    directory = $labDir
    disk_path = $diskPath
    firmware_path = $stagedIgvm
    firmware_sha256 = $igvmHash
    cpu_count = $CpuCount
    memory_gb = $MemoryGB
    nested_virtualization = [bool]$EnableNestedVirtualization
    gpu_pv_attached = $gpuAttached
    gpu_instance_path = if ($gpuAttached) { $selectedGpu.Name } else { $null }
    status = 'created_ready_for_os_install'
}
[IO.File]::WriteAllText($recordPath, ($record | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
$record | ConvertTo-Json -Depth 6

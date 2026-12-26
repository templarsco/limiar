#requires -Version 7.0
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
<#
.SYNOPSIS
    Packages a compiled mu_msvm MSVM.fd into an OpenHCL x64 IGVM image inside
    WSL2 using the pinned Microsoft OpenVMM revision, then verifies byte-exact
    UEFI embedding offline with verify_igvm.py.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$SourcePath,
    [Parameter(Mandatory = $true)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,39}$')][string]$BuildLabel,
    [string]$Distribution = 'Ubuntu',
    [string]$OpenVmmWslPath = '',
    [string]$PythonExecutable = 'python3',
    [switch]$CloneIfMissing,
    [switch]$InstallMissingDeps
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Firmware.psm1') -Force
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$source = Resolve-LimiarFirmwarePath $SourcePath $root
$pin = Get-Content -LiteralPath (Join-Path $root 'runtime\openvmm.json') -Raw | ConvertFrom-Json
$firmware = Resolve-LimiarFirmwarePath (Join-Path $source 'Build\MsvmX64\RELEASE_VS2022\FV\MSVM.fd') $root
$firmwareHash = (Get-FileHash -LiteralPath $firmware -Algorithm SHA256).Hash.ToLowerInvariant()

$buildReceipt = @(Get-ChildItem -LiteralPath $source -Filter 'limiar-build-*.json' |
    Sort-Object LastWriteTimeUtc -Descending | Where-Object {
        $r = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json
        $r.firmware_built -and $r.exit_code -eq 0 -and $r.firmware_sha256 -ceq $firmwareHash
    } | Select-Object -First 1)
if ($buildReceipt.Count -ne 1) {
    throw 'A successful Build-Firmware.ps1 receipt matching this MSVM.fd is required'
}

function Invoke-Wsl {
    param([string[]]$Arguments)
    $out = & wsl.exe --distribution $Distribution --exec @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "WSL command failed ($LASTEXITCODE): $($out -join [Environment]::NewLine)"
    }
    return ($out | Out-String).Trim()
}

if ([string]::IsNullOrWhiteSpace($OpenVmmWslPath)) {
    $wslHome = Invoke-Wsl @('sh', '-lc', 'printf %s "$HOME"')
    $OpenVmmWslPath = "$wslHome/.local/share/limiar/openvmm-$($pin.revision.Substring(0, 12))"
}

$exists = (& wsl.exe --distribution $Distribution --exec test -d $OpenVmmWslPath; $LASTEXITCODE) -eq 0
if (-not $exists) {
    if (-not $CloneIfMissing) {
        throw "OpenVMM checkout not found in WSL at $OpenVmmWslPath. Re-run with -CloneIfMissing to clone pinned $($pin.revision)."
    }
    Write-Host "Cloning pinned microsoft/openvmm ($($pin.revision)) inside WSL ($Distribution)..."
    [void](Invoke-Wsl @('mkdir', '-p', (Split-Path -Parent $OpenVmmWslPath).Replace('\', '/')))
    [void](Invoke-Wsl @('git', 'clone', '--no-checkout', '--filter=blob:none', $pin.repository, $OpenVmmWslPath))
    [void](Invoke-Wsl @('git', '-C', $OpenVmmWslPath, 'checkout', '--detach', $pin.revision))
}

$head = Invoke-Wsl @('git', '-C', $OpenVmmWslPath, 'rev-parse', 'HEAD')
if ($head -cne $pin.revision) {
    throw "WSL OpenVMM revision ($head) differs from pinned runtime/openvmm.json ($($pin.revision))"
}
$dirty = Invoke-Wsl @('git', '-C', $OpenVmmWslPath, 'status', '--porcelain')
if (-not [string]::IsNullOrWhiteSpace($dirty)) {
    throw "WSL OpenVMM checkout at $OpenVmmWslPath is not clean; refusing to overwrite or reset"
}

$output = Join-Path $root ('.limiar\build\openhcl-igvm-' + $BuildLabel + '-' + (Split-Path -Leaf $source))
if (Test-Path -LiteralPath $output) {
    throw "IGVM output directory already exists: $output"
}
[void][IO.Directory]::CreateDirectory($output)

$firmwareW = Invoke-Wsl @('wslpath', '-a', $firmware)
$outputW = Invoke-Wsl @('wslpath', '-a', $output)

$floweyArgs = @('cargo', "+$($pin.rust_toolchain)", 'xflowey', 'build-igvm', 'x64',
    '--release', '--custom-uefi', $firmwareW, '--build-label', $BuildLabel)
if ($InstallMissingDeps) { $floweyArgs += '--install-missing-deps' }

$receiptPath = Join-Path $output 'igvm-receipt.json'
$receipt = [ordered]@{
    schema_version = 1
    status = 'building'
    started_utc = [DateTime]::UtcNow.ToString('o')
    source_revision = $pin.revision
    rust_toolchain = $pin.rust_toolchain
    wsl_distribution = $Distribution
    linux_source = $OpenVmmWslPath
    build_label = $BuildLabel
    recipe = 'x64'
    firmware_path = $firmware
    firmware_sha256 = $firmwareHash
    firmware_build_receipt = $buildReceipt[0].FullName
    igvm_built = $false
    embedded_firmware_verified = $false
    guest_boot_verified = $false
    host_configuration_modified = $false
}
function Save-Receipt {
    [IO.File]::WriteAllText($receiptPath, ($receipt | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
}
Save-Receipt

try {
    $log = Join-Path $output 'build.log'
    Write-Host "Building OpenHCL IGVM ($BuildLabel) in WSL $Distribution; log: $log"
    $cmdString = ($floweyArgs | ForEach-Object { "'" + ($_ -replace "'", "'""'""'") + "'" }) -join ' '
    & wsl.exe --distribution $Distribution --cd $OpenVmmWslPath -- bash -lc "export PATH=`"`$HOME/.cargo/bin:`$PATH`"; $cmdString" *> $log
    $receipt.build_exit_code = $LASTEXITCODE
    if ($LASTEXITCODE -ne 0) { throw "IGVM build failed; inspect $log" }

    $artifactRoot = "$OpenVmmWslPath/flowey-out/artifacts/build-igvm/ship/$BuildLabel"
    $name = "openhcl-$BuildLabel.bin"
    [void](Invoke-Wsl @('cp', '--no-clobber', '--', "$artifactRoot/$name", "$outputW/$name"))
    $mapExists = (& wsl.exe --distribution $Distribution --exec test -f "$artifactRoot/$name.map"; $LASTEXITCODE) -eq 0
    if ($mapExists) {
        [void](Invoke-Wsl @('cp', '--no-clobber', '--', "$artifactRoot/$name.map", "$outputW/$name.map"))
    }

    $image = Join-Path $output $name
    $pythonCmd = Get-Command $PythonExecutable -ErrorAction SilentlyContinue
    if (-not $pythonCmd) { $pythonCmd = Get-Command python -ErrorAction Stop }
    & $pythonCmd.Source (Join-Path $PSScriptRoot 'verify_igvm.py') `
        --igvm $image `
        --firmware $firmware `
        --firmware-sha256 $firmwareHash `
        --receipt (Join-Path $output 'embedded-uefi-verification.json') `
        --extracted (Join-Path $output 'embedded-MSVM.fd') *> (Join-Path $output 'embedded-verification.log')
    if ($LASTEXITCODE -ne 0) { throw 'Embedded UEFI verification failed' }
    if ((Get-FileHash -LiteralPath $firmware -Algorithm SHA256).Hash.ToLowerInvariant() -cne $firmwareHash) {
        throw 'Firmware input changed during packaging'
    }

    $receipt.igvm_path = $image
    $receipt.igvm_sha256 = (Get-FileHash -LiteralPath $image -Algorithm SHA256).Hash.ToLowerInvariant()
    $receipt.igvm_size = (Get-Item -LiteralPath $image).Length
    $receipt.igvm_built = $true
    $receipt.embedded_firmware_verified = $true
    $receipt.status = 'verified_ready_for_runtime_test'
} catch {
    $receipt.status = 'failed'
    $receipt.error = $_.Exception.Message
    throw
} finally {
    $receipt.finished_utc = [DateTime]::UtcNow.ToString('o')
    Save-Receipt
}
[pscustomobject]@{ Status = $receipt.status; Image = $receipt.igvm_path; Receipt = $receiptPath }

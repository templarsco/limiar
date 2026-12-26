#requires -Version 7.0
# SPDX-FileCopyrightText: 2026 SANSI GROUP
# SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent $PSScriptRoot
$prepScript = Join-Path $root 'scripts\openhcl\Prepare-GpuPvDriver.ps1'

$script:assertions = 0
function Assert-True {
    param([bool]$Value, [string]$Name)
    if (-not $Value) { throw "Assertion failed: $Name" }
    $script:assertions++
}

$tempDir = Join-Path ([IO.Path]::GetTempPath()) ('limiar-gpupv-prep-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tempDir)
try {
    $winRoot = Join-Path $tempDir 'Windows'
    $fileRepo = Join-Path $winRoot 'System32\DriverStore\FileRepository'
    $sys32 = Join-Path $winRoot 'System32'
    $wow64 = Join-Path $winRoot 'SysWOW64'

    # --- Mock AMD driver packages (primary + amdogl companion) ---
    $amdMain = Join-Path $fileRepo 'u0410000.inf_amd64_1111111111111111'
    $amdOgl = Join-Path $fileRepo 'amdogl.inf_amd64_2222222222222222'
    [void][IO.Directory]::CreateDirectory((Join-Path $amdMain 'B410000'))
    [void][IO.Directory]::CreateDirectory($amdOgl)
    [IO.File]::WriteAllText((Join-Path $amdMain 'B410000\amdkmdag.sys'), 'amd-kmd-bytes')
    [IO.File]::WriteAllText((Join-Path $amdMain 'B410000\aticfx64.dll'), 'amd-d3d-bytes')
    [IO.File]::WriteAllText((Join-Path $amdMain 'debug.log'), 'should-be-excluded')
    [IO.File]::WriteAllText((Join-Path $amdOgl 'atio6axx.dll'), 'amd-opengl-x64')
    [IO.File]::WriteAllText((Join-Path $amdOgl 'atioglxx.dll'), 'amd-opengl-x86')

    $amdMock = [ordered]@{
        adapter_name = 'AMD Radeon RX 9070 XT'
        device_interface = '\\?\PCI#VEN_1002&DEV_7550&SUBSYS_00000000&REV_C0#6&1111&0&0000#{064092b3-625e-43bf-9eb5-dc845897dd59}\GPUPARAV'
        driver_version = '32.0.32031.5009'
        instance_id = 'PCI\VEN_1002&DEV_7550&SUBSYS_00000000&REV_C0\6&1111&0&0000'
        service_name = 'amdwddmg'
        service_image = (Join-Path $amdMain 'B410000\amdkmdag.sys')
        windows_root = $winRoot
        file_repository_root = $fileRepo
        class_driver_references = @(
            (Join-Path $amdMain 'B410000\aticfx64.dll'),
            (Join-Path $amdOgl 'atio6axx.dll'),
            (Join-Path $amdOgl 'atioglxx.dll')
        )
    }
    $amdMockPath = Join-Path $tempDir 'amd-mock.json'
    [IO.File]::WriteAllText($amdMockPath, ($amdMock | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

    $amdDry = (& $prepScript -Adapter 'RX 9070 XT' -MockInputPath $amdMockPath -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($amdDry.vendor -ceq 'AMD') 'AMD vendor detected'
    Assert-True ($amdDry.driver_store_packages.Count -eq 2) 'AMD primary + amdogl companion discovered'
    Assert-True ($amdDry.total_files -eq 4) 'AMD log files excluded (4 valid files)'

    $amdOut = Join-Path $tempDir 'amd-payload'
    $amdStaged = (& $prepScript -Adapter 'RX 9070 XT' -MockInputPath $amdMockPath -OutputDirectory $amdOut | Out-String) | ConvertFrom-Json
    Assert-True ($amdStaged.status -ceq 'payload_staged') 'AMD payload staged cleanly'
    Assert-True (Test-Path -LiteralPath (Join-Path $amdOut 'HostDriverStore\FileRepository\amdogl.inf_amd64_2222222222222222\atio6axx.dll')) 'AMD OpenGL companion staged'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $amdOut 'HostDriverStore\FileRepository\u0410000.inf_amd64_1111111111111111\debug.log'))) 'AMD .log excluded'

    # --- Mock NVIDIA driver package + System32/SysWOW64 companions ---
    $nvMain = Join-Path $fileRepo 'nv_dispi.inf_amd64_3333333333333333'
    [void][IO.Directory]::CreateDirectory($nvMain)
    [void][IO.Directory]::CreateDirectory($sys32)
    [void][IO.Directory]::CreateDirectory($wow64)
    [IO.File]::WriteAllText((Join-Path $nvMain 'nvlddmkm.sys'), 'nv-kmd-bytes')
    [IO.File]::WriteAllText((Join-Path $nvMain 'nvwgf2umx.dll'), 'nv-d3d-bytes')
    [IO.File]::WriteAllText((Join-Path $sys32 'nvapi64.dll'), 'nvapi64-bytes')
    [IO.File]::WriteAllText((Join-Path $sys32 'nvcuda.dll'), 'nvcuda64-bytes')
    [IO.File]::WriteAllText((Join-Path $sys32 'nvEncodeAPI64.dll'), 'nvenc64-bytes')
    [IO.File]::WriteAllText((Join-Path $wow64 'nvapi.dll'), 'nvapi32-bytes')

    $nvMock = [ordered]@{
        adapter_name = 'NVIDIA GeForce RTX 4090 D'
        device_interface = '\\?\PCI#VEN_10DE&DEV_2685&SUBSYS_00000000&REV_A1#4&2222&0&0008#{064092b3-625e-43bf-9eb5-dc845897dd59}\GPUPARAV'
        driver_version = '32.0.15.6636'
        instance_id = 'PCI\VEN_10DE&DEV_2685&SUBSYS_00000000&REV_A1\4&2222&0&0008'
        service_name = 'nvlddmkm'
        service_image = (Join-Path $nvMain 'nvlddmkm.sys')
        windows_root = $winRoot
        file_repository_root = $fileRepo
        class_driver_references = @(
            (Join-Path $nvMain 'nvwgf2umx.dll')
        )
    }
    $nvMockPath = Join-Path $tempDir 'nv-mock.json'
    [IO.File]::WriteAllText($nvMockPath, ($nvMock | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

    $nvOut = Join-Path $tempDir 'nv-payload'
    $nvStaged = (& $prepScript -Adapter 'RTX 4090 D' -MockInputPath $nvMockPath -OutputDirectory $nvOut | Out-String) | ConvertFrom-Json
    Assert-True ($nvStaged.vendor -ceq 'NVIDIA') 'NVIDIA vendor detected'
    Assert-True ($nvStaged.system32_companions -eq 3) 'NVIDIA System32 companions staged (nvapi64, nvcuda, nvEncodeAPI64)'
    Assert-True ($nvStaged.syswow64_companions -eq 1) 'NVIDIA SysWOW64 companion staged (nvapi.dll)'
    Assert-True (Test-Path -LiteralPath (Join-Path $nvOut 'System32\nvapi64.dll')) 'nvapi64.dll copied'
    Assert-True (Test-Path -LiteralPath (Join-Path $nvOut 'SysWOW64\nvapi.dll')) 'SysWOW64 nvapi.dll copied'

    # Parse-check generated guest installer PowerShell syntax
    $installerCode = Get-Content -LiteralPath (Join-Path $nvOut 'Install-GuestGpuPvDriver.ps1') -Raw
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($installerCode, [ref]$tokens, [ref]$errors)
    Assert-True ($errors.Count -eq 0) 'generated Install-GuestGpuPvDriver.ps1 has valid PowerShell syntax'
} finally {
    if (Test-Path -LiteralPath $tempDir) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force
    }
}

Write-Host "$($script:assertions) AMD and NVIDIA GPU-PV driver staging assertions passed"

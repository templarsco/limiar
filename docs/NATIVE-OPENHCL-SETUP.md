<!-- SPDX-FileCopyrightText: 2026 SANSI GROUP -->
<!-- SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0 -->

# Reproducible Native OpenHCL + Custom `mu_msvm` + GPU-PV Setup Guide

This guide provides the complete public build-and-boot path for running a
Windows 11 guest under **native Hyper-V**, **OpenHCL (VTL2)**, custom
**`mu_msvm` UEFI firmware** (configured from a Neutral, Bare-Metal, or
auto-detected Parallel SMBIOS/ACPI profile), **shared GPU-PV (AMD & NVIDIA)**,
and a low-latency remote display/input path (**Steam Remote Play**, **Parsec**,
**Moonlight / Sunshine**, or streaming tools built on the
[**PyroWave**](https://github.com/Themaister/pyrowave) protocol).

![Limiar Native Workflow Execution](assets/limiar-native-workflow.gif)

> **Honest Scope & Support Matrix**
> - **AMD GPU-PV (Radeon RX 9070 XT)** has been validated on Windows 11 with
>   native Hyper-V, OpenHCL VTL2, custom `mu_msvm` UEFI, and hardware D3D11/D3D12
>   rendering while keeping the host GPU active.
> - **NVIDIA GPU-PV (e.g., GeForce RTX 4090 / 4090 D / 4080)** uses the same
>   Hyper-V `Add-VMGpuPartitionAdapter` and `HostDriverStore` architecture plus
>   NVIDIA's `System32`/`SysWOW64` user-mode companion DLLs (`nvapi64.dll`,
>   `nvcuda.dll`, `nvEncodeAPI64.dll`, etc.), automated by
>   [`Prepare-GpuPvDriver.ps1`](../scripts/openhcl/Prepare-GpuPvDriver.ps1).
>   Because the project lab is AMD-only, the NVIDIA path is **untested on
>   Limiar's local hardware** — community verification reports on Issue #10 are
>   welcome.
> - Microsoft treats OpenHCL VMs on Windows Client (`24H2`/`25H2`) as
>   **development support**, not production support, and excludes consumer
>   client GPUs from the official Windows Server GPU-P/DDA support matrix.
> - Private lab firmware binaries, private serials, and in-RAM kernel patching
>   experiments are intentionally excluded per [PUBLICATION-REVIEW.md](PUBLICATION-REVIEW.md).

---

## Architecture Overview

![Limiar Native OpenHCL + GPU-PV + Streaming Architecture](assets/architecture-overview.png)

## Pinned Public Upstream Sources

All upstream revisions and local producer patches are pinned in
[`runtime/openhcl.json`](../runtime/openhcl.json) and
[`runtime/openvmm.json`](../runtime/openvmm.json):

| Component | Upstream Repository | Pinned Revision | Limiar Integration |
|---|---|---|---|
| **Guest UEFI (`mu_msvm`)** | `https://github.com/microsoft/mu_msvm.git` | `v26.0.36` (`9aebaaf125ee9a857e7394c7a3142c0ef0f981ce`) | [`patches/mu-msvm/`](../patches/mu-msvm/README.md) (`0001`–`0003` + `LimiarAcpiPublication.h`) |
| **Paravisor (`OpenHCL` / `OpenVMM`)** | `https://github.com/microsoft/openvmm.git` | `f60e3d6a57ce5d0cfee48ead3bca5ce9908effba` | Stock OpenHCL `x64` IGVM recipe with `--custom-uefi <MSVM.fd>` |
| **Rust Toolchain** | `rust-toolchain.toml` | `1.95.0` | Limiar CLI + OpenVMM `xflowey` IGVM builder |
| **Display / Input** | External low-latency streaming | Steam Remote Play / Parsec / Moonlight / [PyroWave](https://github.com/Themaister/pyrowave) | Guest virtual display adapter (IddCx) + host-to-guest LAN/virtual-switch streaming |

---

## Prerequisites (Windows 11 24H2/25H2 Host)

1. **OS & Virtualization:** Windows 11 Pro / Pro for Workstations / Enterprise
   (`24H2` build `26100+` or `25H2`) with hardware virtualization (AMD-V /
   Intel VT-x) enabled in host BIOS and `Microsoft-Hyper-V-All` enabled.
2. **PowerShell 7 x64** (`pwsh`), **Git for Windows** (`core.longpaths=true`),
   and **Python 3.12+** (with a virtual environment for Project Mu `stuart_*`
   tools when compiling `mu_msvm`).
3. **Visual Studio 2022 Build Tools** (Desktop development with C++ + Windows
   SDK) and **Rust `1.95.0`** via `rustup` (for building `limiar.exe`).
4. **WSL2 (Ubuntu 24.04)** with Rust `1.95.0` (used by `Build-Igvm.ps1` to run
   OpenVMM's `cargo xflowey build-igvm x64` packager).

Build the portable Limiar CLI first:

```powershell
pwsh -NoProfile -File .\scripts\Build-PortableCli.ps1
.\target\portable\x86_64-pc-windows-msvc\release\limiar.exe doctor
.\target\portable\x86_64-pc-windows-msvc\release\limiar.exe gpu list
```

---

## Step 1 — Choose Or Auto-Generate Your SMBIOS/ACPI Firmware Profile

Limiar ships **three** supported firmware profile paths (all schema-v2 JSON,
validated identically by [`scripts/openhcl/Firmware.psm1`](../scripts/openhcl/Firmware.psm1)):

| Profile Option | File / Command | `bios.virtual_machine` | ACPI Policy | Best For |
|---|---|---|---|---|
| **Neutral Reference** | [`profiles/openhcl/limiar-reference.json`](../profiles/openhcl/limiar-reference.json) | `true` (`0x1C`) | Upstream WAET / headers inherited; desktop PM profile `1` | Minimal reproducible evaluation with clean Limiar-owned strings |
| **Bare-Metal Desktop Reference** | [`profiles/openhcl/bare-metal-reference.json`](../profiles/openhcl/bare-metal-reference.json) | `false` (`0x0C`) | Desktop PM profile `1`, replacement headers enabled, WAET disabled, legacy timer + PCH container enabled | Physical-desktop-style guest metadata without copying any real machine |
| **Auto-Detected Parallel Profile** | [`scripts/openhcl/New-ParallelSmbiosProfile.ps1`](../scripts/openhcl/New-ParallelSmbiosProfile.ps1) | `false` (`-Mode BareMetal`) or `true` (`-Mode Neutral`) | Mirrors detected host ACPI FADT OEM/Creator IDs | Matching your own host platform family (AMD AM5, Intel Z790, etc.) with a distinct parallel SKU and zero copied serials/UUIDs |

Generate a parallel profile auto-detected from your physical machine:

```powershell
pwsh -NoProfile -File .\scripts\openhcl\New-ParallelSmbiosProfile.ps1 `
  -Mode BareMetal `
  -OutputPath .limiar\profiles\my-parallel-desktop.json
```

![Parallel SMBIOS Profile Builder Output](assets/parallel-smbios-builder.png)

To customize any BIOS, ACPI, System, Baseboard, or Chassis field to your own
values, follow the full field-by-field guide in
[SMBIOS-CUSTOMIZATION.md](SMBIOS-CUSTOMIZATION.md).

---

## Step 2 — Prepare And Build Custom `mu_msvm` UEFI (`MSVM.fd`)

1. **Create the Python `stuart` build environment once:**
   ```powershell
   python -m venv .limiar\build\openhcl-python
   .\.limiar\build\openhcl-python\Scripts\pip.exe install edk2-pytool-extensions edk2-pytool-library
   ```

2. **Prepare a clean staged `mu_msvm` checkout with your chosen profile**
   (use `profiles\openhcl\limiar-reference.json`,
   `profiles\openhcl\bare-metal-reference.json`, or your generated
   `.limiar\profiles\my-parallel-desktop.json`):
   ```powershell
   $prep = pwsh -NoProfile -File .\scripts\openhcl\Prepare-Firmware.ps1 `
     -ProfilePath profiles\openhcl\limiar-reference.json `
     -CloneIfMissing
   $sourceDir = $prep.Directory
   ```
   `Prepare-Firmware.ps1` verifies the pinned `mu_msvm` revision, applies
   `0001` (plus `0002` and `0003` + `LimiarAcpiPublication.h` automatically
   when your profile uses platform/ACPI options), generates
   `MsvmPkg/Include/LimiarFirmwareProfile.h` and
   `MsvmPkg/LimiarFirmwareProfile.dsc.inc`, and writes a SHA-256 receipt.

3. **Run the three Project Mu `stuart` build phases** (requires Visual Studio
   2022 C++ Build Tools):
   ```powershell
   pwsh -NoProfile -File .\scripts\openhcl\Build-Firmware.ps1 -SourcePath $sourceDir -Phase Setup
   pwsh -NoProfile -File .\scripts\openhcl\Build-Firmware.ps1 -SourcePath $sourceDir -Phase Update
   pwsh -NoProfile -File .\scripts\openhcl\Build-Firmware.ps1 -SourcePath $sourceDir -Phase Build
   ```
   Output: `$sourceDir\Build\MsvmX64\RELEASE_VS2022\FV\MSVM.fd` (6 MiB) plus a
   SHA-256 build receipt (`limiar-build-*.json`).

---

## Step 3 — Package And Verify The OpenHCL VTL2 IGVM Image (WSL2)

Package your compiled `MSVM.fd` into a bootable OpenHCL `x64` IGVM binary
using the pinned OpenVMM revision in WSL2:

```powershell
$igvm = pwsh -NoProfile -File .\scripts\openhcl\Build-Igvm.ps1 `
  -SourcePath $sourceDir `
  -BuildLabel limiar-neutral `
  -Distribution Ubuntu `
  -CloneIfMissing `
  -InstallMissingDeps
```

`Build-Igvm.ps1`:
1. Verifies the pinned `microsoft/openvmm` commit
   (`f60e3d6a57ce5d0cfee48ead3bca5ce9908effba`) in WSL2.
2. Runs `cargo +1.95.0 xflowey build-igvm x64 --release --custom-uefi <MSVM.fd> --build-label <label>`.
3. Runs [`scripts/openhcl/verify_igvm.py`](../scripts/openhcl/verify_igvm.py)
   offline to verify the raw IGVM v1 header CRC32, `VSM_ISOLATION` VTL2
   platform descriptor, VTL0 UEFI region (`0x100000`, `0x600000` bytes), and
   **byte-for-byte SHA-256 equality** of the embedded `MSVM.fd`.

Output: `.limiar\build\openhcl-igvm-<label>-<id>\openhcl-<label>.bin`.

---

## Step 4 — Create The Native OpenHCL Hyper-V VM

First, inspect your partitionable host GPUs (read-only):

```powershell
.\scripts\gpu-pv-inventory.ps1
```

Copy the exact `device_interface` string of the GPU you want to share
(never guess or dismount the host GPU). Preview the VM creation plan
(dry-run by default):

```powershell
pwsh -NoProfile -File .\scripts\openhcl\New-OpenHclVm.ps1 `
  -VmName Limiar-OpenHCL-01 `
  -IgvmPath $igvm.Image `
  -CpuCount 8 `
  -MemoryGB 16 `
  -DiskSizeGB 120 `
  -SwitchName "Default Switch" `
  -IsoPath "D:\ISOs\Win11_25H2_x64.iso" `
  -GpuInstancePath "<YOUR_EXACT_GPU_DEVICE_INTERFACE>" `
  -HighMmioSpaceGB 32 `
  -EnableNestedVirtualization
```

When the JSON plan looks right, re-run the exact same command with `-Apply`
in an **elevated Administrator PowerShell 7** window.

What `New-OpenHclVm.ps1 -Apply` performs safely:
- Sets `HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Virtualization\AllowFirmwareLoadFromFile = 1`.
- Creates a Generation-2 VM with `-GuestStateIsolationType OpenHCL`, static RAM,
  and checkpoints disabled.
- Grants `NT VIRTUAL MACHINE\<VM-GUID>:R` ACL on the staged IGVM file so
  `vmwp.exe` can load it.
- Binds `GuestFeatureSet = 0x201` and `FirmwareFile = <igvm>` via
  `Msvm_VirtualSystemSettingData` (matching upstream `Set-OpenHCLFirmware`).
- Attaches the single explicitly selected GPU-PV partition with configured
  Low/High MMIO windows (for 24 GB VRAM GPUs such as an RTX 4090 / 4090 D,
  `-HighMmioSpaceGB 64` is recommended if 32 GB is tight under large apertures).

Boot the VM via Hyper-V Manager (`Start-VM -Name Limiar-OpenHCL-01`) and
complete the standard Windows 11 installation.

---

## Step 5 — Complete GPU-PV Driver Provisioning (AMD & NVIDIA)

Hyper-V GPU-PV passes the host GPU into the guest through the inbox Microsoft
Virtual Render Driver (`vrd.sys` / `PCI\VEN_1414&DEV_008E`), while Direct3D,
OpenGL, Vulkan, and compute user-mode drivers load from the guest's
`C:\Windows\System32\HostDriverStore\FileRepository\`.

**Do NOT run the vendor installer `.exe` inside the guest and do NOT dismount
the host GPU.** Instead, stage the exact active host driver payload with
[`scripts/openhcl/Prepare-GpuPvDriver.ps1`](../scripts/openhcl/Prepare-GpuPvDriver.ps1).

### AMD vs. NVIDIA GPU-PV Comparison

| Layer | AMD (Lab-Verified: RX 9070 XT) | NVIDIA (Community Path: e.g. RTX 4090 / 4090 D) |
|---|---|---|
| **PCI Vendor ID** | `VEN_1002` | `VEN_10DE` |
| **Host kernel service** | `amdkmdag` / `amduw23g` | `nvlddmkm` |
| **Primary `DriverStore` package** | `u*.inf_amd64_<hash>` | `nv_dispi.inf_amd64_<hash>` (or OEM `nv*.inf_amd64_<hash>`) |
| **Extra `DriverStore` companions** | `amdogl.inf_amd64_<hash>` (required for OpenGL `atio6axx.dll` / `atioglxx.dll` to avoid Error 126) | Auto-discovered from `Control\Class\{4d36e968-...}` (`UserModeDriverName`, `OpenGLDriverName`, etc.) |
| **`System32` / `SysWOW64` user-mode DLLs** | All required UMD DLLs live inside the `FileRepository` packages | DCH drivers place stub/API DLLs in `System32` (`nvapi64.dll`, `nvcuda.dll`, `nvEncodeAPI64.dll`, `nvcuvid.dll`, `nvFBC64.dll`, `nvml.dll`, `nvopencl64.dll`, `nvoptix.dll`) and `SysWOW64` (`nvapi.dll`, `nvcuda.dll`, etc.) — `Prepare-GpuPvDriver.ps1` automatically stages and SHA-256-verifies all present companions |
| **Suggested High MMIO** | `32` GB (tested on 16 GB RX 9070 XT) | `32` GB or `64` GB (recommended for 24 GB RTX 4090 / 4090 D) |
| **Lab verification status** | Verified end-to-end (D3D11 + D3D12 SM6 on OpenHCL) | Mechanism supported by `Prepare-GpuPvDriver.ps1`; awaits community hardware validation |

### 5.1 Stage The Complete Payload On The Host

Inspect first with `-DryRun` (works for both AMD and NVIDIA):

```powershell
# AMD example:
pwsh -NoProfile -File .\scripts\openhcl\Prepare-GpuPvDriver.ps1 `
  -Adapter "RX 9070 XT" `
  -DryRun

# NVIDIA example:
pwsh -NoProfile -File .\scripts\openhcl\Prepare-GpuPvDriver.ps1 `
  -Adapter "RTX 4090" `
  -DryRun
```

Stage the verified payload + SHA-256 manifest + guest installer script:

```powershell
pwsh -NoProfile -File .\scripts\openhcl\Prepare-GpuPvDriver.ps1 `
  -Adapter "RX 9070 XT" `
  -OutputDirectory .limiar\gpu-payload
```

This creates `.limiar\gpu-payload\` containing:
- `HostDriverStore\FileRepository\<packages>\...` (primary + all active companion packages)
- `System32\...` and `SysWOW64\...` (for NVIDIA companion DLLs when present)
- `driver-manifest.json` (SHA-256 of every file)
- `Install-GuestGpuPvDriver.ps1` (guest installer that copies and verifies every SHA-256)

### 5.2 Install And Verify Inside The Windows Guest

Copy `.limiar\gpu-payload` and the portable `limiar.exe` into the guest (via
PowerShell Direct `Copy-Item -ToSession` or a read-only ISO), then run as
Administrator **inside the guest**:

```powershell
pwsh -NoProfile -File C:\Limiar\gpu-payload\Install-GuestGpuPvDriver.ps1
Restart-Computer
```

After reboot, verify DXGI enumeration and hardware D3D11 rendering inside the
guest:

```powershell
C:\Limiar\limiar.exe gpu list
C:\Limiar\limiar.exe gpu test --adapter 0 --iterations 3
```

![Hardware D3D11 GPU Verification Output](assets/gpu-pv-d3d11-verified.png)

> **Updating Host GPU Drivers:** Whenever you update AMD Adrenalin or NVIDIA
> GeForce drivers on the host, re-run `Prepare-GpuPvDriver.ps1` and
> `Install-GuestGpuPvDriver.ps1 -ForceOverwrite` in the guest so host and
> guest user-mode driver versions remain strictly matched.

---

## Step 6 — Display, Audio & Input Path (Steam Remote Play / Parsec / Moonlight / PyroWave)

Hyper-V's built-in VMConnect console uses the synthetic video adapter and does
not present hardware-accelerated GPU-PV frames at high refresh rates. Limiar no
longer maintains a custom in-repo display viewer; instead, pair a guest virtual
display adapter (IddCx) with an established low-latency streaming stack over
the Hyper-V virtual switch (sub-millisecond local RTT):

| Option | Guest Host Component | Host Client | Notes |
|---|---|---|---|
| **Steam Remote Play** | Steam (Remote Play enabled) | Steam client on host | Zero extra server setup for Steam titles; hardware encoding via GPU-PV |
| **Parsec** | Parsec Host + Parsec Virtual Display Driver | Parsec client on host | Simple desktop + game streaming with built-in virtual monitor management |
| **Moonlight** | Sunshine or Apollo inside the guest | Moonlight client on host | Open-source GameStream protocol, high bitrate, HDR/high-refresh support, virtual display integration (Apollo) |
| **[PyroWave](https://github.com/Themaister/pyrowave)-based streaming** | PyroWave-capable capture/encoder host | PyroWave-capable receiver on host | Ultra-low-latency GPU wavelet video codec (4:4:4 / sub-frame latency without traditional H.264/HEVC GOP buffering) |

### Guest Display Setup Checklist
1. Install a virtual display driver inside the Windows guest (e.g., an IddCx
   virtual display adapter or Apollo/Parsec VDD) so Windows attaches a monitor
   rendered by your partitioned AMD/NVIDIA GPU.
2. Disable or disconnect the synthetic `Microsoft Hyper-V Video` output only
   **after** confirming the virtual display monitor is attached and reachable
   through your chosen streaming client.
3. Connect over the Hyper-V virtual switch IP (`Default Switch` or a dedicated
   Internal Switch) so video, audio, mouse/keyboard, and gamepad traffic stays
   strictly local between host and guest.

---

## Step 7 — Verify Raw Guest SMBIOS/ACPI & Optional Nested Hyper-V

### Verify Raw Firmware Readback

Inside the guest (Administrator):

```powershell
powershell -NoProfile -File C:\Limiar\Collect-GuestFirmware.ps1 -OutputPath C:\Limiar\guest-firmware.json
```

Copy `guest-firmware.json` back to the host and verify every single Type
0/1/2/3 SMBIOS field and ACPI policy against the profile you built:

```powershell
pwsh -NoProfile -File .\scripts\openhcl\Test-GuestFirmware.ps1 `
  -GuestReport .limiar\guest-firmware.json `
  -ProfilePath profiles\openhcl\limiar-reference.json
```

### Optional: Nested Hyper-V L1 Root-Partition Mode

If you created the VM with `-EnableNestedVirtualization`, enabling the guest
Hyper-V hypervisor shifts the guest Windows kernel into an L1 root partition
(matching a physical Windows 11 host with VBS / Core Isolation):

```powershell
# Inside the guest (Administrator), then reboot:
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Hypervisor -All -NoRestart
bcdedit /set hypervisorlaunchtype auto
```

See [KERNEL-COMPATIBILITY-STUDY.md](KERNEL-COMPATIBILITY-STUDY.md) for the full
architectural explanation of nested root-partition telemetry vs. child-partition
guests.

---

## Step 8 — Known Issues & Troubleshooting

### 1. Windows 11 24H2/25H2 `dxgkrnl.sys` BSOD (`0x3B`) With D3D12 + Virtual Display
When a D3D12 application probes all DXGI adapters in a Windows 11 24H2/25H2
GPU-PV guest that also has a non-GPU-PV virtual display (`ROOT\BASICRENDER\0000`),
`dxgkrnl!IsFeatureEnabledUncached` can dereference a NULL VMBus pointer in
`DXGVMBUSMESSAGE::InitializeMessage` when `D3D12Core.dll` queries
`Feature_D3DVideoEncoderExclusiveAccess` (`0x10000009`).
- **Symptom:** Instant VM bugcheck (`SYSTEM_SERVICE_EXCEPTION 0x3B`) and
  automatic reboot the moment a Direct3D 12 game launches.
- **Diagnostics:** Disable automatic restart on system failure in the guest
  (`SystemPropertiesAdvanced` -> Startup and Recovery -> uncheck *Automatically
  restart*) and inspect `C:\Windows\Minidump` + Event Viewer (`Event ID 1001`,
  BugCheck). See [KERNEL-COMPATIBILITY-STUDY.md §3.4](KERNEL-COMPATIBILITY-STUDY.md#34-companion-finding-d3d12--virtual-display-bsod-0x3b-in-dxgkrnlsys)
  for the exact root-cause trace.

### 2. Guest Reboots After Anti-Cheat Updates Or Custom Kernel-Memory Patches
If a private experimental build patches guest kernel binaries in RAM (such as
`ntoskrnl.exe`, `hvax64.exe`, or `storport.sys`) or intercepts Ring-0
exceptions/CPUID leaves, Windows **Kernel Patch Protection (PatchGuard,
`0x109`)**, HVCI, or updated kernel anti-cheat drivers (`EasyAntiCheat_EOS.sys`)
can trigger a bugcheck or triple-fault reset immediately on game launch.
- This public build path uses **stock upstream OpenHCL** plus clean compile-time
  `mu_msvm` UEFI patches (`0001`–`0003`) with **zero in-RAM kernel patching**,
  avoiding PatchGuard and Windows-Update offset breakage.

### 3. AMD OpenGL Error 126 Inside The Guest
If OpenGL apps fail with Win32 Error 126 (`ERROR_MOD_NOT_FOUND`), confirm that
`Prepare-GpuPvDriver.ps1` staged **both** `u*.inf_amd64_*` and
`amdogl.inf_amd64_*` into `C:\Windows\System32\HostDriverStore\FileRepository\`.

### 4. OpenHCL VM Fails To Start With Access Denied On `.bin`
Confirm both:
1. `HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Virtualization\AllowFirmwareLoadFromFile` is `DWORD 1`.
2. `icacls <igvm-path>` shows `NT VIRTUAL MACHINE\<VM-GUID>:(R)` (or `Everyone:(R)`).

---

## Related Documentation

- [SMBIOS & ACPI Field Customization Tutorial](SMBIOS-CUSTOMIZATION.md)
- [GPUs in Limiar: GPU-PV and DDA](GPU-PV-E-DDA.md)
- [Limiar Firmware Reference Base](LIMIAR-FIRMWARE-BASE.md)
- [Native OpenHCL Workstream](OPENHCL-COMPATIBILITY.md)
- [Kernel Anti-Cheat, Nested Hyper-V & GPU-PV Study](KERNEL-COMPATIBILITY-STUDY.md)
- [Component Licensing](../LICENSING.md)

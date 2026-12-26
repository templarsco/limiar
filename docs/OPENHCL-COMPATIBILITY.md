# Native OpenHCL Workstream

Public status summary, updated November 2026 (recording the October 2026
native `r10` lab milestone). Limiar's active direction is Windows + native
Hyper-V + OpenHCL in real VTL2 + custom `mu_msvm` guest firmware, with shared
GPU-PV. QEMU/WHPX and VirGL are retained historical references and regression
fixtures, not the current implementation focus.

This page is a selected feasibility and study summary. The full private lab
patches, real-machine-model profiles, compiled firmware images, and raw
receipts are not published here. See the
[kernel anti-cheat, nested Hyper-V, and GPU-PV compatibility study](KERNEL-COMPATIBILITY-STUDY.md)
for the detailed technical findings.

## Purpose And Architecture

The goal is to run games and applications in a controlled guest separate
from the main Windows installation, while retaining useful graphics and
user-controlled machine configuration. This is virtualization development
and compatibility research, not cheat development. Isolation is a security
property to validate, not a guarantee inferred from booting a VM.

The [AWS Nitro System](https://aws.amazon.com/ec2/nitro/) inspires the
separation of management, execution and device services. Limiar uses
Hyper-V/OpenHCL on a Windows PC, not Nitro hardware or its security model.
Hyper-V is type 1; the desktop runs in the root partition. OpenHCL runs
inside the guest partition and is not a replacement for Hyper-V L0.
See the [architecture](ARCHITECTURE.md) and [core contract](CORE-CONTRACT.md).

## Demonstrated Feasibility

The following observations belong to an internal lab configuration. They
do not validate a binary built from the newly published neutral profile.

| Area | Local result | Limit |
|---|---|---|
| Runtime | Persistent Windows boot under native Hyper-V with OpenHCL in VTL2, custom `mu_msvm`, and nested L1 Hyper-V (`hvax64.exe`) | Not a turnkey public VM installer |
| Guest firmware | Configured BIOS, SMBIOS Type 0/1/2/3/4/17, desktop FADT (virtual battery disabled), and post-boot VTL2 ACPI `DSDT` cleanup verified through guest readback | Private `r10` lab firmware images remain unpublished; neutral public reference stays schema-v2 source only |
| Nested virtualization & CPU clock | Host `ExposeVirtualizationExtensions` + guest Hyper-V places Windows into an L1 root partition, reporting live CPU clock speeds and *"Virtualization: Enabled"* in Task Manager instead of *"Virtual machine: Yes"* | Does not remove Hyper-V L0; must be paired with firmware, ACPI, and GPU-PV alignment |
| Graphics | Hardware D3D11 and Direct3D 12 (Feature Level SM6) rendering verified in that same guest through GPU-PV; physical-host GPU retained | VMBus command serialization imposes a draw-call ceiling vs. dedicated DDA |
| Kernel anti-cheat & applications | All tested kernel-level anti-cheats run cleanly on the current native base: **Skate 4** (EA Javelin), **Wuthering Waves**, **Marvel Rivals**, and **Roblox** worked on the first try after removing Hyper-V parameters via complete SMBIOS customization; **EasyAntiCheat EOS** (**VRChat** and **Fortnite** DX12 SM6) was the longest investigation and passes with code `301` after isolating and aligning the GPU-PV `VirtualRender`/`vrd.sys` driver surface | Version- and configuration-scoped research result; future upstream anti-cheat updates may add new checks |
| Combined requirement | Custom guest firmware, nested root-partition parity, hardware GPU-PV, and kernel-level anti-cheat games coexist in one persistent guest | Does not imply unrestricted L0 control or permanent immunity to upstream anti-cheat changes |

This demonstrates more than changing a VM display name or guest registry
label. It does not establish physical-hardware equivalence, protection from
every guest-to-host vulnerability, or a permanent guarantee against future
upstream anti-cheat updates.

The [GPU-PV and DDA guide](GPU-PV-E-DDA.md) describes the selected public
setup and validation reference. It separates working experimental GPU-PV
from dedicated DDA, which is not validated in this OpenHCL configuration.
The [kernel anti-cheat, nested Hyper-V, and GPU-PV compatibility study](KERNEL-COMPATIBILITY-STUDY.md)
documents the nested-virtualization clock/root-partition study and the
`VirtualRender` / `vrd.sys` root-cause isolation behind EasyAntiCheat `301`.

## Reproducible Public Source & Build Path

The public repository now ships a complete reproducible build-and-boot path
from pinned Microsoft upstream sources (`runtime/openhcl.json` +
`runtime/openvmm.json`):

- **End-to-end setup tutorial (AMD & NVIDIA GPU-PV + OpenHCL + Streaming):**
  [NATIVE-OPENHCL-SETUP.md](NATIVE-OPENHCL-SETUP.md)
- **SMBIOS/ACPI customization tutorial & auto-detected parallel builder:**
  [SMBIOS-CUSTOMIZATION.md](SMBIOS-CUSTOMIZATION.md),
  [profiles/openhcl/limiar-reference.json](../profiles/openhcl/limiar-reference.json) (Neutral),
  [profiles/openhcl/bare-metal-reference.json](../profiles/openhcl/bare-metal-reference.json) (Bare-Metal), and
  [scripts/openhcl/New-ParallelSmbiosProfile.ps1](../scripts/openhcl/New-ParallelSmbiosProfile.ps1)
- **Pinned `mu_msvm` patches & build pipeline:**
  [patches/mu-msvm/](../patches/mu-msvm/README.md),
  `Prepare-Firmware.ps1`, `Build-Firmware.ps1`, `Build-Igvm.ps1`,
  `verify_igvm.py`, `New-OpenHclVm.ps1`, `Collect-GuestFirmware.ps1`,
  `Test-GuestFirmware.ps1`, and vendor-aware `Prepare-GpuPvDriver.ps1`
- **Recommended display, audio & input path:**
  Guest IddCx virtual display + **Steam Remote Play**, **Parsec**,
  **Moonlight (Sunshine/Apollo)**, or streaming tools built on
  [**PyroWave**](https://github.com/Themaister/pyrowave) (in-repo custom
  viewers are retired)

Private lab firmware binaries, private machine serials, and in-RAM kernel
patching experiments remain excluded per [PUBLICATION-REVIEW.md](PUBLICATION-REVIEW.md).

## Current Priorities

1. Maintain regression coverage for the validated kernel-level anti-cheat
   baseline (**Skate 4**, **Wuthering Waves**, **Marvel Rivals**, **Roblox** on
   first-try SMBIOS/Hyper-V cleanup, and **EasyAntiCheat `301`** on **VRChat**
   and **Fortnite** DX12 SM6 over GPU-PV) as documented in
   [KERNEL-COMPATIBILITY-STUDY.md](KERNEL-COMPATIBILITY-STUDY.md).
2. Complete and publish Looking Glass capture in the guest, transport, and
   viewer/input on physical Windows; measure the resulting frame pacing and
   latency.
3. Evaluate dedicated GPU passthrough (DDA on Windows Server) and native
   OpenHCL device models (such as NVMe) alongside reliability and isolation
   gates.

TPM work remains deferred. Looking Glass is the intended complete public
integration under its upstream GPL terms; it is not delivered by this
source-reference update. Neither QEMU work nor a different runtime is
automatically resumed by these open gates.

## Publication Boundaries

The private lab firmware, detailed study and raw evidence remain local.
The selected original reference uses the [component license map](../LICENSING.md);
earlier MIT/Apache and third-party grants are preserved. GitHub platform
viewing/forking rights remain applicable to this public publication.
Follow the [publication review](PUBLICATION-REVIEW.md) for future updates.

## References

- [Microsoft Hyper-V architecture](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/architecture)
- [OpenHCL architecture](https://openvmm.dev/guide/reference/architecture/openhcl.html)
- [mu_msvm](https://github.com/microsoft/mu_msvm)
- [Development plan](DEVELOPMENT-PLAN.md)

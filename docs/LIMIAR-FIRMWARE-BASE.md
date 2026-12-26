<!-- SPDX-FileCopyrightText: 2026 SANSI GROUP -->
<!-- SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0 -->

# Limiar Firmware Reference Base

Status: reproducible public source base with pinned `mu_msvm` producer
patches, neutral and bare-metal schema-v2 profiles, an auto-detected parallel
SMBIOS/ACPI profile builder, firmware/IGVM build scripts, and offline IGVM
byte-verification. Compiled firmware binaries are not redistributed; users
build their own `MSVM.fd` and OpenHCL IGVM from pinned Microsoft upstream
sources. See [NATIVE-OPENHCL-SETUP.md](NATIVE-OPENHCL-SETUP.md) and
[SMBIOS-CUSTOMIZATION.md](SMBIOS-CUSTOMIZATION.md).

The base demonstrates editable guest-facing firmware metadata with
project-owned names. It is a starting point for independent virtualization
projects, not a complete export of the Limiar laboratory or an application
compatibility guarantee.

The listed original profile, generator, test and documentation use the
[Limiar Private-Use License](../LICENSE-LIMIAR): private use and adaptation
are allowed; sale and redistribution need written permission. This does
not relicense upstream firmware or earlier releases. See the
[component license map](../LICENSING.md) before packaging a combined image.

## Neutral, Bare-Metal, And Parallel Profiles

Limiar provides three schema-v2 starting points validated by
[Firmware.psm1](../scripts/openhcl/Firmware.psm1):

1. **Neutral Reference** ([limiar-reference.json](../profiles/openhcl/limiar-reference.json)) —
   project-owned Limiar strings with `bios.virtual_machine = true` (`0x1C`) and
   upstream WAET/replacement-table defaults:

| Area | Reference values |
|---|---|
| BIOS / UEFI vendor | Limiar |
| System | Limiar Virtual Desktop |
| Baseboard | Limiar Reference Board |
| Chassis | Limiar desktop, type 3 |
| ACPI identity | LIMIAR / LMRBOARD / LMAR |
| ACPI preferred power profile | Desktop, value 1 |

2. **Bare-Metal Desktop Reference** ([bare-metal-reference.json](../profiles/openhcl/bare-metal-reference.json)) —
   generic physical-desktop schema-v2 template (`bios.virtual_machine = false`,
   desktop PM profile `1`, replacement ACPI headers enabled, `WAET` disabled,
   legacy timer and PCH container enabled) with zero copied physical serials.
3. **Auto-Detected Parallel Profile** ([New-ParallelSmbiosProfile.ps1](../scripts/openhcl/New-ParallelSmbiosProfile.ps1)) —
   inspects the client's physical host SMBIOS/ACPI and generates a sanitized
   parallel schema-v2 JSON profile with distinct parallel SKUs and all raw
   serial numbers, UUIDs, and MAC addresses excluded.

These are editable defaults. String lengths, allowed characters, numeric
enums and schema validation still apply to user preferences. See
[SMBIOS-CUSTOMIZATION.md](SMBIOS-CUSTOMIZATION.md) for every supported field.

The profiles contain no fixed UUID, serial number, MAC address or copied
physical-computer identity. Per-VM identifiers remain runtime-owned.
Only the supported BIOS, Type 1/2/3 and ACPI fields are configured here;
unconfigured firmware/device fields retain their producer behavior.
A compiled binary candidate should always be checked with guest raw readback
using [Collect-GuestFirmware.ps1](../scripts/openhcl/Collect-GuestFirmware.ps1)
and [Test-GuestFirmware.ps1](../scripts/openhcl/Test-GuestFirmware.ps1).

Validate the profiles and parallel builder offline without modifying any VM:

```powershell
pwsh -NoProfile -File tests/openhcl_limiar_profile.ps1
pwsh -NoProfile -File tests/openhcl_parallel_smbios.ps1
```

The public build pipeline uses pinned upstream revisions in
[runtime/openhcl.json](../runtime/openhcl.json) and
[runtime/openvmm.json](../runtime/openvmm.json), clean `mu_msvm` patches in
[patches/mu-msvm/](../patches/mu-msvm/README.md), and the preparation, build,
IGVM packaging, and VM creation scripts under `scripts/openhcl/`.

## Feasibility And Limits

A separate internal configuration has demonstrated native Hyper-V plus
OpenHCL in real VTL2, custom guest UEFI, raw SMBIOS/ACPI readback and
hardware D3D11 GPU-PV rendering within the same Windows guest. This
establishes combined firmware/graphics feasibility beyond renaming a VM
or editing a guest registry label.

That result does not validate this new neutral profile in a live guest.
It also does not establish unrestricted hardware/CPU control, universal
application acceptance, presentation latency or end-to-end Looking Glass.
The detailed lab study and its firmware images are not part of this base.

## Runtime Model

Hyper-V is a type-1 hypervisor even when the user works in a Windows
desktop. Windows management and device services run in its root
partition. OpenHCL is a paravisor inside the guest partition; changing
guest firmware does not replace the physical host's UEFI or Hyper-V L0.

```mermaid
flowchart TB
    hardware["Hardware and host UEFI"] --> hyperv["Hyper-V (type 1)"]
    hyperv --> root["Windows root partition"]
    hyperv --> partition["Guest partition"]
    partition --> paravisor["OpenHCL (VTL2)"]
    partition --> guest["Guest Windows (VTL0/VTL1)"]
    paravisor -. "Boot and virtualization services" .-> guest
```

This is a runtime overview, not a claim that the guest is protected from
every host or device vulnerability. Shared-device and management paths
have their own isolation contracts.

## Display & Input (Recommended Streaming Paths)

Limiar focuses on the virtualization, firmware, and GPU-PV stack rather than
maintaining a custom viewer. For high-refresh interactive display, audio, and
input from a GPU-PV Windows guest over the local Hyper-V virtual switch, pair
a guest IddCx virtual display adapter with **Steam Remote Play**, **Parsec**,
**Moonlight** (with Sunshine/Apollo), or any low-latency streaming tool
implementing the [**PyroWave**](https://github.com/Themaister/pyrowave)
wavelet protocol. See [NATIVE-OPENHCL-SETUP.md](NATIVE-OPENHCL-SETUP.md).

## References

- [Reproducible Native OpenHCL + GPU-PV Setup Guide](NATIVE-OPENHCL-SETUP.md)
- [SMBIOS & ACPI Customization Guide](SMBIOS-CUSTOMIZATION.md)
- [Microsoft Hyper-V architecture](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/architecture)
- [OpenHCL architecture](https://openvmm.dev/guide/reference/architecture/openhcl.html)
- [Neutral-profile tests](../tests/openhcl_limiar_profile.ps1)

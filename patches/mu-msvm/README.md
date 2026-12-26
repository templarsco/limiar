# `mu_msvm` Configurable Firmware Patches

Base upstream revision: Microsoft [`mu_msvm`](https://github.com/microsoft/mu_msvm)
`v26.0.36` (`9aebaaf125ee9a857e7394c7a3142c0ef0f981ce`), matching the UEFI
version expected by the pinned OpenVMM/OpenHCL revision in
[`runtime/openvmm.json`](../../runtime/openvmm.json). Upstream source files
keep their original `BSD-2-Clause-Patent` notices.

## Patches

1. **`0001-configurable-firmware-identity.patch`** — Replaces hardcoded
   Microsoft/Hyper-V firmware strings and defaults in X64 `SmbiosPlatform.c`,
   `AcpiTables.h`, and `MsvmPkgX64.dsc` with macros generated from a validated
   schema-v2 JSON profile:
   - `MsvmPkg/Include/LimiarFirmwareProfile.h`
   - `MsvmPkg/LimiarFirmwareProfile.dsc.inc`
   Covers SMBIOS Type 0 (BIOS vendor, version, release date, major/minor
   release, independent `VirtualMachineSupported` extension bit), Type 1
   (System), Type 2 (Baseboard), Type 3 (Chassis + chassis type), UEFI
   `PcdFirmwareVendor`, and default ACPI OEM/Creator metadata. Per-VM UUIDs
   and serials remain runtime-owned.

2. **`0002-configurable-platform-profile.patch`** — Applied when a schema-v2
   profile sets `acpi.preferred_pm_profile` (ACPI enum `0..8`, desktop = `1`)
   or `acpi.low_power_s0_idle_capable`. Overrides `FADT.PreferredPmProfile`
   after the virtual-battery hint and configures the `LOW_POWER_S0_IDLE_CAPABLE`
   FADT flag.

3. **`0003-configurable-acpi-publication.patch` + `LimiarAcpiPublication.h`** —
   Applied when a schema-v2 profile sets any optional ACPI publication policy:
   - `profile_replacement_headers`: rewrites incoming VMM-provided replacement
     ACPI table headers to match profile OEM/Creator IDs on a temporary copy
     and recalculates the ACPI byte checksum without altering topology bytes.
   - `waet_enabled`: controls publication of the Windows ACPI Emulated Devices
     Table (`WAET`).
   - `hibernate_enabled`, `legacy_timer_enabled`, `generation_counter_enabled`,
     `pch_container_enabled`: optional DSDT device/container flags.

## Usage

Do not apply these patches manually to a dirty checkout. Use the reproducible
preparation and build scripts from the repository root:

```powershell
pwsh -NoProfile -File scripts/openhcl/Prepare-Firmware.ps1 `
  -ProfilePath profiles/openhcl/limiar-reference.json `
  -CloneIfMissing
```

See [docs/NATIVE-OPENHCL-SETUP.md](../../docs/NATIVE-OPENHCL-SETUP.md) and
[docs/SMBIOS-CUSTOMIZATION.md](../../docs/SMBIOS-CUSTOMIZATION.md) for the
complete end-to-end build, IGVM packaging, and guest verification steps.

## Scope Limits

These patches configure UEFI SMBIOS Types 0/1/2/3 and UEFI-published ACPI
tables. They do not alter Hyper-V L0 CPUID hypervisor behavior, SMBIOS Types
4/17, PCIe topology, or GPU drivers, and do not contain private machine
identifiers or compiled firmware binaries.

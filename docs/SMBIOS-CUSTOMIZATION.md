<!-- SPDX-FileCopyrightText: 2026 SANSI GROUP -->
<!-- SPDX-License-Identifier: LicenseRef-Limiar-Private-Use-1.0 -->

# SMBIOS & ACPI Firmware Customization Guide

Limiar configures guest UEFI firmware metadata declaratively through a
validated **schema-v2 JSON profile**. At build time,
[`scripts/openhcl/Firmware.psm1`](../scripts/openhcl/Firmware.psm1) validates
every field against strict character, byte-length, date, and enum rules and
emits deterministic C/DSC inputs consumed by the [`mu_msvm` patches](../patches/mu-msvm/README.md):

- `MsvmPkg/Include/LimiarFirmwareProfile.h`
- `MsvmPkg/LimiarFirmwareProfile.dsc.inc`

This guide explains the three built-in profile workflows — **Neutral**,
**Bare-Metal**, and **Auto-Detected Parallel** — and documents every field you
can customize.

---

## 1. Choosing Your Starting Profile

### Option A — Neutral Reference Profile (`profiles/openhcl/limiar-reference.json`)
- Uses clean project-owned names (`Limiar`, `Limiar Virtual Desktop`,
  `Limiar Reference Board`, ACPI `LIMIAR` / `LMRBOARD` / `LMAR`).
- Keeps `bios.virtual_machine = true` (`0x1C` in SMBIOS Type 0 Characteristics
  Extension Byte 2) and inherits upstream `WAET` and replacement-table behavior.
- Contains zero serial numbers, UUIDs, or copied physical hardware strings.

### Option B — Bare-Metal Desktop Reference (`profiles/openhcl/bare-metal-reference.json`)
- Clean physical-desktop-style schema-v2 template with no private hardware IDs:
  - `bios.virtual_machine = false` (`0x0C` — clears SMBIOS bit 4 while
    preserving UEFI and target-content distribution bits)
  - `acpi.preferred_pm_profile = 1` (Desktop)
  - `acpi.profile_replacement_headers = true` (aligns incoming VMM replacement
    ACPI table headers and recalculates checksums)
  - `acpi.waet_enabled = false` (omits Windows ACPI Emulated Devices Table)
  - `acpi.low_power_s0_idle_capable = true`, `hibernate_enabled = true`,
    `legacy_timer_enabled = true`, `generation_counter_enabled = false`,
    `pch_container_enabled = true`

### Option C — Auto-Detected Parallel Profile (`New-ParallelSmbiosProfile.ps1`)
Instead of hand-typing every field or accidentally copying your physical PC's
personal serial numbers and UUID, run:

```powershell
pwsh -NoProfile -File .\scripts\openhcl\New-ParallelSmbiosProfile.ps1 `
  -Mode BareMetal `
  -OutputPath .limiar\profiles\my-parallel.json
```

What `New-ParallelSmbiosProfile.ps1` does automatically:
1. Reads your physical Windows host via `Win32_BIOS`, `Win32_ComputerSystem`,
   `Win32_BaseBoard`, `Win32_SystemEnclosure`, and raw `GetSystemFirmwareTable('ACPI', 'FACP')`.
2. **Never copies serial numbers, motherboard UUIDs, or MAC addresses** —
   per-VM identifiers stay runtime-owned by Hyper-V/OpenHCL.
3. Replaces DIY motherboard placeholders (`"System Product Name"`,
   `"To be filled by O.E.M."`) with coherent detected baseboard/platform values
   and constructs a **parallel SKU** (e.g., `<BOARD>-VM`, customizable via
   `-ParallelSuffix`).
4. Sanitizes every string to the ASCII character set, normalizes BIOS release
   dates to `MM/dd/yyyy`, pads ACPI OEM/Creator IDs to exact 6/8/4-byte widths,
   and validates the final JSON through `ConvertTo-LimiarFirmwareFiles` before
   writing it to disk.

You can also generate a **Neutral** parallel profile (`-Mode Neutral`) or
override any individual field directly on the command line:

```powershell
pwsh -NoProfile -File .\scripts\openhcl\New-ParallelSmbiosProfile.ps1 `
  -Mode BareMetal `
  -SystemManufacturer "Workstation OEM" `
  -SystemProductName "WS-AM5-Desktop" `
  -BaseboardProductName "WS-X870E-PRO" `
  -AcpiOemId "WSOEM " `
  -AcpiOemTableId "WSX870E " `
  -AcpiCreatorId "AMI " `
  -ChassisType 3 `
  -OutputPath .limiar\profiles\custom-workstation.json `
  -Force
```

---

## 2. Complete Field-By-Field Reference

Edit any generated JSON file with any text editor (UTF-8 ASCII, no comments).
Every field below is strictly validated — unsupported keys or out-of-range
values fail fast rather than being silently ignored.

### 2.1 `bios` (SMBIOS Type 0 & UEFI `PcdFirmwareVendor`)

| JSON Key | Generated Macro / PCD | Format & Validation Rules | Example |
|---|---|---|---|
| `bios.vendor` | `LIMIAR_BIOS_VENDOR` & `PcdFirmwareVendor` | ASCII `[A-Za-z0-9 ._,()+/-]{1,64}` | `"American Megatrends Inc."` |
| `bios.version` | `LIMIAR_BIOS_VERSION` | ASCII `[A-Za-z0-9 ._,()+/-]{1,64}` | `"2403"` or `"1.00"` |
| `bios.release_date` | `LIMIAR_BIOS_DATE` | Exact `MM/dd/yyyy` valid calendar date | `"01/15/2026"` |
| `bios.release_major` | `LIMIAR_BIOS_RELEASE_MAJOR` | Integer `0..255` | `24` |
| `bios.release_minor` | `LIMIAR_BIOS_RELEASE_MINOR` | Integer `0..255` | `3` |
| `bios.virtual_machine` | `LIMIAR_BIOS_CHARACTERISTICS_EXT2` | Boolean (`true` -> `0x1C`, `false` -> `0x0C`) | `false` |

### 2.2 `acpi` (ACPI Standard Table Headers, FADT & DSDT Policy)

| JSON Key | Generated Macro / PCD | Format & Validation Rules | Notes |
|---|---|---|---|
| `acpi.oem_id` | `LIMIAR_ACPI_OEM_ID` | **Exactly 6** ASCII chars `[A-Za-z0-9_ -]` | Pad right with spaces if shorter (e.g. `"ASUS  "`) |
| `acpi.oem_table_id` | `LIMIAR_ACPI_OEM_TABLE_ID` | **Exactly 8** ASCII chars `[A-Za-z0-9_ -]` | Pad right with spaces (e.g. `"A M I   "`, `"DESKTOP "`) |
| `acpi.oem_revision` | `LIMIAR_ACPI_OEM_REVISION` | Unsigned 32-bit integer (`0..4294967295`) | e.g. `17244169` (`0x01072009`) |
| `acpi.creator_id` | `LIMIAR_ACPI_CREATOR_ID` | **Exactly 4** ASCII chars `[A-Za-z0-9_ -]` | e.g. `"AMI "`, `"LMAR"` |
| `acpi.creator_revision` | `LIMIAR_ACPI_CREATOR_REVISION` | Unsigned 32-bit integer (`0..4294967295`) | e.g. `65555` (`0x00010013`) |
| `acpi.preferred_pm_profile` *(optional)* | `LIMIAR_ACPI_PREFERRED_PM_PROFILE` | Integer `0..8` (see table below) | Triggers patch `0002` (`Facp.c`) |
| `acpi.low_power_s0_idle_capable` *(optional)* | `LIMIAR_ACPI_LOW_POWER_S0_IDLE_CAPABLE` | Boolean | Sets/clears FADT `LOW_POWER_S0_IDLE_CAPABLE` |
| `acpi.profile_replacement_headers` *(optional)* | `LIMIAR_ACPI_PROFILE_REPLACEMENT_HEADERS` | Boolean | Triggers patch `0003`; updates incoming replacement table OEM/Creator headers + checksum |
| `acpi.waet_enabled` *(optional)* | `LIMIAR_ACPI_WAET_ENABLED` | Boolean | `false` omits ACPI `WAET` table |
| `acpi.hibernate_enabled` *(optional)* | `LIMIAR_ACPI_HIBERNATE_ENABLED` | Boolean | Controls DSDT `\_S4` hibernate state |
| `acpi.legacy_timer_enabled` *(optional)* | `LIMIAR_ACPI_LEGACY_TIMER_ENABLED` | Boolean | Exposes `PNP0100` AT system timer in DSDT |
| `acpi.generation_counter_enabled` *(optional)* | `LIMIAR_ACPI_GENERATION_COUNTER_ENABLED` | Boolean | `false` hides `VM_Gen_Counter` (`_STA` returns `0`) |
| `acpi.pch_container_enabled` *(optional)* | `LIMIAR_ACPI_PCH_CONTAINER_ENABLED` | Boolean | Renames `VMOD`/`VMBS` AML container names to `PCH0`/`LPC0` |

#### ACPI `preferred_pm_profile` Enum Values

| Value | Meaning |
|---|---|
| `0` | Unspecified |
| `1` | **Desktop** *(recommended for gaming/workstation VMs)* |
| `2` | Mobile |
| `3` | Workstation |
| `4` | Enterprise Server |
| `5` | SOHO Server |
| `6` | Appliance PC |
| `7` | Performance Server |
| `8` | Tablet |

### 2.3 `machine` (SMBIOS Types 1, 2, and 3)

All string fields require ASCII `[A-Za-z0-9 ._,()+/-]{1,64}` and cannot be blank.

| JSON Section & Key | SMBIOS Table | Generated Macro |
|---|---|---|
| `machine.system.manufacturer` | Type 1 — System | `LIMIAR_SYSTEM_MANUFACTURER` |
| `machine.system.product_name` | Type 1 — System | `LIMIAR_SYSTEM_PRODUCT_NAME` |
| `machine.system.version` | Type 1 — System | `LIMIAR_SYSTEM_VERSION` |
| `machine.system.sku_number` | Type 1 — System | `LIMIAR_SYSTEM_SKU_NUMBER` |
| `machine.system.family` | Type 1 — System | `LIMIAR_SYSTEM_FAMILY` |
| `machine.baseboard.manufacturer` | Type 2 — Baseboard | `LIMIAR_BASEBOARD_MANUFACTURER` |
| `machine.baseboard.product_name` | Type 2 — Baseboard | `LIMIAR_BASEBOARD_PRODUCT_NAME` |
| `machine.baseboard.version` | Type 2 — Baseboard | `LIMIAR_BASEBOARD_VERSION` |
| `machine.baseboard.asset_tag` | Type 2 — Baseboard | `LIMIAR_BASEBOARD_ASSET_TAG` |
| `machine.baseboard.location` | Type 2 — Baseboard | `LIMIAR_BASEBOARD_LOCATION` |
| `machine.chassis.manufacturer` | Type 3 — Chassis | `LIMIAR_CHASSIS_MANUFACTURER` |
| `machine.chassis.version` | Type 3 — Chassis | `LIMIAR_CHASSIS_VERSION` |
| `machine.chassis.asset_tag` | Type 3 — Chassis | `LIMIAR_CHASSIS_ASSET_TAG` |
| `machine.chassis.sku_number` | Type 3 — Chassis | `LIMIAR_CHASSIS_SKU_NUMBER` |
| `machine.chassis.type` | Type 3 — Chassis | `LIMIAR_CHASSIS_TYPE` (`1..36`, e.g. `3` = Desktop, `6` = Mini Tower, `7` = Tower, `10` = Notebook, `17` = Main Server Chassis) |

---

## 3. Validating Your Custom Profile Before Compiling

Always dry-run your edited JSON against `Firmware.psm1` before spending time
compiling `mu_msvm`:

```powershell
Import-Module .\scripts\openhcl\Firmware.psm1 -Force
$profile = Get-Content .limiar\profiles\my-parallel.json -Raw | ConvertFrom-Json -AsHashtable
$files = ConvertTo-LimiarFirmwareFiles $profile
$files.Header
$files.Dsc
```

If any string contains disallowed characters, exceeds 64 bytes, has an invalid
`MM/dd/yyyy` date, or has an ACPI ID with the wrong byte width, PowerShell
throws an explicit error naming the exact field.

---

## 4. Verifying Inside The Booted Windows Guest

After compiling `MSVM.fd`, packaging the OpenHCL IGVM, and booting your VM
([NATIVE-OPENHCL-SETUP.md](NATIVE-OPENHCL-SETUP.md)):

1. Run inside the guest:
   ```powershell
   powershell -NoProfile -File C:\Limiar\Collect-GuestFirmware.ps1 -OutputPath C:\Limiar\guest-firmware.json
   ```
2. Copy `guest-firmware.json` to the host and verify all 21 raw SMBIOS Type
   0/1/2/3 fields + ACPI checksums/FADT/WAET policy:
   ```powershell
   pwsh -NoProfile -File .\scripts\openhcl\Test-GuestFirmware.ps1 `
     -GuestReport .limiar\guest-firmware.json `
     -ProfilePath .limiar\profiles\my-parallel.json
   ```

---

## 5. Explicit Coverage Boundaries

- **Covered by public `mu_msvm` patches (`0001`–`0003`):** SMBIOS Type 0, 1, 2,
  3; UEFI `PcdFirmwareVendor`; ACPI default OEM/Creator headers; FADT
  `PreferredPmProfile` and `LOW_POWER_S0_IDLE_CAPABLE`; incoming replacement
  ACPI header rewriting with checksum recalculation; `WAET` and DSDT flags.
- **Runtime-owned per VM (intentionally not in profile JSON):** SMBIOS Type 1
  UUID (`BIOSGUID`), per-VM serial strings, MAC addresses, and vTPM state.
- **Not covered by UEFI profiles alone:** SMBIOS Type 4 (Processor), Type 17
  (Memory DIMMs), Hyper-V L0 CPUID hypervisor leaves, VMBus/PCIe device IDs,
  and GPU-PV driver surfaces. See [IDENTITY.md](IDENTITY.md),
  [KERNEL-COMPATIBILITY-STUDY.md](KERNEL-COMPATIBILITY-STUDY.md), and
  [Component Licensing](../LICENSING.md) for the full layer breakdown and
  licensing terms.

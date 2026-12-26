/* Copyright (c) Limiar contributors. SPDX-License-Identifier: BSD-2-Clause-Patent */
#ifndef LIMIAR_ACPI_PUBLICATION_H
#define LIMIAR_ACPI_PUBLICATION_H

#include <Uefi.h>
#include <Protocol/AcpiTable.h>
#include <IndustryStandard/Acpi.h>
#include <Library/BaseMemoryLib.h>
#include <Library/MemoryAllocationLib.h>
#include <LimiarFirmwareProfile.h>

#ifndef LIMIAR_ACPI_PROFILE_REPLACEMENT_HEADERS
#define LIMIAR_ACPI_PROFILE_REPLACEMENT_HEADERS  0
#endif

#ifndef LIMIAR_ACPI_WAET_ENABLED
#define LIMIAR_ACPI_WAET_ENABLED  1
#endif

STATIC inline BOOLEAN
LimiarAcpiTableEnabled (
  IN UINT32  Signature
  )
{
  return LIMIAR_ACPI_WAET_ENABLED ||
         (Signature != EFI_ACPI_6_2_WINDOWS_ACPI_EMULATED_DEVICES_TABLE_SIGNATURE);
}

STATIC inline EFI_STATUS
LimiarInstallReplacementTable (
  IN EFI_ACPI_TABLE_PROTOCOL       *Protocol,
  IN EFI_ACPI_DESCRIPTION_HEADER   *Table,
  IN UINTN                        AvailableLength,
  OUT UINTN                       *TableKey
  )
{
  if ((Protocol == NULL) || (Table == NULL) || (TableKey == NULL) ||
      (AvailableLength < sizeof (*Table)) || (Table->Length < sizeof (*Table)) ||
      (Table->Length > AvailableLength) || (Table->Length > 0x100000)) {
    return EFI_INVALID_PARAMETER;
  }

  if (!LimiarAcpiTableEnabled (Table->Signature)) {
    *TableKey = 0;
    return EFI_SUCCESS;
  }

#if LIMIAR_ACPI_PROFILE_REPLACEMENT_HEADERS
  {
    EFI_ACPI_DESCRIPTION_HEADER  *Copy;
    EFI_STATUS                  Status;
    UINT8                       Sum;
    UINTN                       Index;

    Copy = AllocateCopyPool (Table->Length, Table);
    if (Copy == NULL) {
      return EFI_OUT_OF_RESOURCES;
    }

    /* HOB-owned input and all topology payload bytes remain unchanged. */
    CopyMem (Copy->OemId, LIMIAR_ACPI_OEM_ID, sizeof (Copy->OemId));
    Copy->OemTableId      = LIMIAR_ACPI_OEM_TABLE_ID;
    Copy->OemRevision     = LIMIAR_ACPI_OEM_REVISION;
    Copy->CreatorId       = LIMIAR_ACPI_CREATOR_ID;
    Copy->CreatorRevision = LIMIAR_ACPI_CREATOR_REVISION;
    Copy->Checksum        = 0;
    Sum                   = 0;
    for (Index = 0; Index < Copy->Length; Index++) {
      Sum = (UINT8)(Sum + ((UINT8 *)Copy)[Index]);
    }

    Copy->Checksum = (UINT8)(0 - Sum);
    Status = Protocol->InstallAcpiTable (Protocol, Copy, Copy->Length, TableKey);
    FreePool (Copy);
    return Status;
  }
#else
  return Protocol->InstallAcpiTable (Protocol, Table, Table->Length, TableKey);
#endif
}

#endif

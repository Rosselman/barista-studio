class SlotInfo {
  /// Display name used for occupied hardware slots whose recipe cannot be
  /// resolved locally (unknown UUID or unmapped factory CRC).
  static const String unresolvedRecipeName = 'On-Device Recipe';

  /// Subtitle shown for unresolved on-device slots.
  static const String unresolvedSubtitle =
      'Stored on machine (parameters cannot be read over BLE) — flash slot to customize';

  final int slotIndex; // 0..12 (0-indexed internally)
  final bool isOccupied;
  final String? recipeUuid;
  final String recipeName;
  final int? crc;

  /// Occupied slot whose recipe parameters are unknown to the app (the
  /// Barista only reports CRC-16 + UUID over BLE, never phase parameters).
  final bool isUnresolvedHardwareSlot;

  /// Slot carries the factory-reset ROM identity (all-zero UUID, non-zero CRC).
  final bool isFactoryRomSlot;

  const SlotInfo({
    required this.slotIndex,
    this.isOccupied = false,
    this.recipeUuid,
    required this.recipeName,
    this.crc,
    this.isUnresolvedHardwareSlot = false,
    this.isFactoryRomSlot = false,
  });

  /// Display number for consumer UI (1..13)
  int get displayNumber => slotIndex + 1;

  /// CRC formatted as `0xABCD` (or `-` when unknown).
  String get crcHex => crc == null
      ? '-'
      : '0x${(crc! & 0xFFFF).toRadixString(16).padLeft(4, '0').toUpperCase()}';

  SlotInfo copyWith({
    int? slotIndex,
    bool? isOccupied,
    String? recipeUuid,
    String? recipeName,
    int? crc,
    bool? isUnresolvedHardwareSlot,
    bool? isFactoryRomSlot,
  }) {
    return SlotInfo(
      slotIndex: slotIndex ?? this.slotIndex,
      isOccupied: isOccupied ?? this.isOccupied,
      recipeUuid: recipeUuid ?? this.recipeUuid,
      recipeName: recipeName ?? this.recipeName,
      crc: crc ?? this.crc,
      isUnresolvedHardwareSlot:
          isUnresolvedHardwareSlot ?? this.isUnresolvedHardwareSlot,
      isFactoryRomSlot: isFactoryRomSlot ?? this.isFactoryRomSlot,
    );
  }
}

import 'barista_ble_constants.dart';
import 'recipe_packet_builder.dart';

/// Classification of an 18-byte `CMD_GET_ID` (0x8A) slot identity payload.
enum SlotIdKind {
  /// Erased / uninitialized EEPROM: CRC **and** UUID are all `0x00` or all `0xFF`.
  erased,

  /// Factory-reset ROM default slot: all-zero 16-byte UUID with a distinct,
  /// non-zero (and non-`0xFFFF`) CRC-16 checksum (e.g. `0xEC5D` on Slot 11).
  factoryRom,

  /// Regular recipe slot carrying a real 16-byte recipe UUID.
  standard,
}

/// Decoded identity of a hardware recipe slot (`payload[0..1]` = Big-Endian
/// CRC-16, `payload[2..17]` = 16-byte recipe UUID).
class SlotIdPayload {
  static const int length = 18;

  final int crc;
  final List<int> uuidBytes;

  SlotIdPayload({required this.crc, required List<int> uuidBytes})
      : uuidBytes = List.unmodifiable(uuidBytes) {
    if (uuidBytes.length != 16) {
      throw ArgumentError('UUID must be exactly 16 bytes (got ${uuidBytes.length}).');
    }
  }

  /// Parses an 18-byte reassembled payload.
  factory SlotIdPayload.fromBytes(List<int> payload) {
    if (payload.length < length) {
      throw ArgumentError('GET_ID payload must be $length bytes (got ${payload.length}).');
    }
    final crc = ((payload[0] & 0xFF) << 8) | (payload[1] & 0xFF);
    return SlotIdPayload(
      crc: crc,
      uuidBytes: payload.sublist(2, length).map((b) => b & 0xFF).toList(),
    );
  }

  String get uuid => RecipePacketBuilder.bytesToUuid(uuidBytes);
  String get crcHex => formatCrc(crc);

  bool get isAllZeroUuid => uuidBytes.every((b) => b == 0x00);
  bool get isAllFfUuid => uuidBytes.every((b) => b == 0xFF);

  SlotIdKind get kind => classify(crc: crc, uuidBytes: uuidBytes);

  /// Shared classification rules (also used for cached slots).
  static SlotIdKind classify({required int crc, required List<int> uuidBytes}) {
    final allZero = uuidBytes.every((b) => b == 0x00);
    final allFf = uuidBytes.every((b) => b == 0xFF);
    // Erased EEPROM: both CRC and UUID blank. An all-0xFF UUID is never a
    // valid recipe identity, so it is treated as blank regardless of CRC.
    if (allFf) return SlotIdKind.erased;
    if (allZero) {
      if (crc == 0x0000 || crc == 0xFFFF) return SlotIdKind.erased;
      return SlotIdKind.factoryRom;
    }
    return SlotIdKind.standard;
  }

  static String formatCrc(int crc) =>
      '0x${(crc & 0xFFFF).toRadixString(16).padLeft(4, '0').toUpperCase()}';
}

/// Result of feeding one BLE notification into [GetIdResponseAssembler].
sealed class GetIdFrameResult {
  const GetIdFrameResult();
}

/// More chunks are required (`hasNext == 1`).
class GetIdIncomplete extends GetIdFrameResult {
  final int bufferedBytes;
  const GetIdIncomplete(this.bufferedBytes);
}

/// A duplicate chunk (same toggle bit as the previous slice) was dropped.
class GetIdDuplicateChunk extends GetIdFrameResult {
  const GetIdDuplicateChunk();
}

/// Full 18-byte identity payload reassembled.
class GetIdPayloadComplete extends GetIdFrameResult {
  final SlotIdPayload payload;
  const GetIdPayloadComplete(this.payload);
}

/// Single-packet status frame (e.g. `[0x0A, 0x01, 0x23]` = empty slot).
class GetIdStatus extends GetIdFrameResult {
  final int statusCode;
  const GetIdStatus(this.statusCode);
  bool get isEmptySlot => statusCode == BaristaBleConstants.rspOutOfRange;
}

/// Final chunk arrived but the reassembled payload is too short.
class GetIdTruncated extends GetIdFrameResult {
  final int receivedBytes;
  const GetIdTruncated(this.receivedBytes);
}

/// Reassembles Barista chunk-framed `CMD_GET_ID` responses received on
/// `CHAR_RECIPE_RESPONSE`.
///
/// Framing: `Byte 0 = 0x8A` (command id `0x0A`), `Byte 1 = controlByte` where
/// bit 7 (`0x80`) = `hasNext`, bit 6 (`0x40`) = `toggle`, bits 0..4 (`0x1F`) =
/// number of payload bytes in this chunk. An occupied slot arrives as:
///
/// * Chunk 0: `8a 90 <CRC hi> <CRC lo> <UUID[0..13]>` (hasNext=1, toggle=0, len=16)
/// * Chunk 1: `8a 42 <UUID[14..15]>`                  (hasNext=0, toggle=1, len=2)
class GetIdResponseAssembler {
  final List<int> _buffer = [];
  int? _lastToggle;

  int get bufferedBytes => _buffer.length;
  bool get isMidFrame => _buffer.isNotEmpty;

  void reset() {
    _buffer.clear();
    _lastToggle = null;
  }

  static bool isGetIdPacket(List<int> data) =>
      data.isNotEmpty && (data[0] & 0x3F) == BaristaBleConstants.cmdGetId;

  /// True if the packet is a continuation slice (toggle bit set, buffer empty).
  static bool isContinuationChunk(List<int> data) =>
      data.length > 1 && (data[1] & 0x40) != 0;

  GetIdFrameResult feed(List<int> data) {
    if (data.length < 2) {
      reset();
      return const GetIdTruncated(0);
    }

    final ctrl = data[1] & 0xFF;
    final hasNext = (ctrl & 0x80) != 0;
    final toggle = (ctrl & 0x40) != 0 ? 1 : 0;
    final declaredLen = ctrl & 0x1F;
    final available = data.length - 2;
    final sliceLen = declaredLen < available ? declaredLen : available;
    final slice = data.sublist(2, 2 + sliceLen).map((b) => b & 0xFF).toList();

    // Single-packet status frame (e.g. empty slot [0x0A, 0x01, 0x23]).
    if (_buffer.isEmpty && !hasNext && sliceLen < SlotIdPayload.length) {
      reset();
      if (sliceLen >= 1) return GetIdStatus(slice[0]);
      return const GetIdTruncated(0);
    }

    // Drop retransmitted / duplicated slices (toggle must alternate).
    if (_buffer.isNotEmpty && _lastToggle == toggle) {
      return const GetIdDuplicateChunk();
    }

    _lastToggle = toggle;
    for (final b in slice) {
      if (_buffer.length < SlotIdPayload.length) _buffer.add(b);
    }

    if (hasNext) {
      return GetIdIncomplete(_buffer.length);
    }

    // Final chunk.
    final received = List<int>.from(_buffer);
    reset();
    if (received.length < SlotIdPayload.length) {
      return GetIdTruncated(received.length);
    }
    return GetIdPayloadComplete(SlotIdPayload.fromBytes(received));
  }
}

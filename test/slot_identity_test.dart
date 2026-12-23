import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:barista_studio/data/factory_slot_catalog.dart';
import 'package:barista_studio/data/preset_catalog.dart';
import 'package:barista_studio/models/auth_failure.dart';
import 'package:barista_studio/models/machine_telemetry.dart';
import 'package:barista_studio/models/slot_info.dart';
import 'package:barista_studio/protocol/get_id_response.dart';
import 'package:barista_studio/services/barista_ble_service.dart';
import 'package:barista_studio/services/storage_service.dart';
import 'package:barista_studio/theme/app_theme.dart';
import 'package:barista_studio/ui/tabs/slots_tab.dart';
import 'package:barista_studio/ui/widgets/cmid_locked_dialog.dart';

/// Realistic 16-byte recipe UUID whose final two bytes (0xBE 0xEF) are only
/// delivered in the second BLE chunk.
const List<int> kUuid = [
  0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, //
  0x0f, 0xed, 0xcb, 0xa9, 0x87, 0x65, 0xbe, 0xef,
];
const String kZeroUuid = '00000000-0000-0000-0000-000000000000';

List<int> chunk0(int crc, List<int> uuid) =>
    [0x8a, 0x90, (crc >> 8) & 0xFF, crc & 0xFF, ...uuid.sublist(0, 14)];
List<int> chunk1(List<int> uuid) => [0x8a, 0x42, ...uuid.sublist(14, 16)];

Future<StorageService> freshStorage() async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  return StorageService(prefs);
}

void main() {
  tearDown(() => FactorySlotCatalog.debugSetEntries(null));

  // ---------------------------------------------------------------------------
  // (a) Multi-chunk 0x8A (CMD_GET_ID) reassembly
  // ---------------------------------------------------------------------------
  group('GetIdResponseAssembler 0x8A chunk reassembly', () {
    test('0x90 + 0x42 chunks reassemble into exact CRC-16 + full 16-byte UUID', () {
      final asm = GetIdResponseAssembler();

      final r0 = asm.feed(chunk0(0xABCD, kUuid));
      expect(r0, isA<GetIdIncomplete>());
      expect((r0 as GetIdIncomplete).bufferedBytes, 16);

      final r1 = asm.feed(chunk1(kUuid));
      expect(r1, isA<GetIdPayloadComplete>());
      final payload = (r1 as GetIdPayloadComplete).payload;
      expect(payload.crc, 0xABCD);
      expect(payload.uuidBytes, kUuid);
      expect(payload.uuidBytes.length, 16);
      // Final 2 UUID bytes (from chunk 1) must not be truncated.
      expect(payload.uuidBytes.sublist(14), [0xbe, 0xef]);
      expect(payload.uuid.replaceAll('-', ''), endsWith('beef'));
      expect(payload.kind, SlotIdKind.standard);
      expect(asm.isMidFrame, isFalse);
    });

    test('respects controlByte & 0x1F slice length (ignores trailing padding)', () {
      final asm = GetIdResponseAssembler();
      asm.feed(chunk0(0x1234, kUuid));
      // Chunk 1 declares len=2 but carries 2 junk padding bytes.
      final r = asm.feed([0x8a, 0x42, 0xbe, 0xef, 0x00, 0x00]);
      final payload = (r as GetIdPayloadComplete).payload;
      expect(payload.uuidBytes, kUuid);
    });

    test('CRC high byte 0x23 in chunk 0 is not mistaken for rspOutOfRange', () {
      final asm = GetIdResponseAssembler();
      expect(asm.feed(chunk0(0x2311, kUuid)), isA<GetIdIncomplete>());
      final r = asm.feed(chunk1(kUuid)) as GetIdPayloadComplete;
      expect(r.payload.crc, 0x2311);
    });

    test('duplicate chunk 0 (same toggle bit) is dropped', () {
      final asm = GetIdResponseAssembler();
      asm.feed(chunk0(0xABCD, kUuid));
      expect(asm.feed(chunk0(0xABCD, kUuid)), isA<GetIdDuplicateChunk>());
      final r = asm.feed(chunk1(kUuid)) as GetIdPayloadComplete;
      expect(r.payload.uuidBytes, kUuid);
    });

    test('single-packet empty slot responses are preserved', () {
      final asm = GetIdResponseAssembler();
      final r = asm.feed([0x0A, 0x01, 0x23]);
      expect(r, isA<GetIdStatus>());
      expect((r as GetIdStatus).isEmptySlot, isTrue);

      final r2 = asm.feed([0x8A, 0x01, 0x23]) as GetIdStatus;
      expect(r2.isEmptySlot, isTrue);

      final r3 = asm.feed([0x8A, 0x01, 0x22]) as GetIdStatus;
      expect(r3.isEmptySlot, isFalse);
      expect(r3.statusCode, 0x22);
    });

    test('service consumes chunk 1 cleanly with no late-packet log spam', () async {
      final storage = await freshStorage();
      final ble = BaristaBleService(storageService: storage);
      final logs = <String>[];
      final sub = ble.logStream.listen(logs.add);

      final future = ble.debugBeginSlotQuery(10);
      ble.debugHandleRecipeResponse(chunk0(0xABCD, kUuid));
      ble.debugHandleRecipeResponse(chunk1(kUuid));
      final info = await future;
      await Future<void>.delayed(Duration.zero);

      expect(info.isOccupied, isTrue);
      expect(info.crc, 0xABCD);
      expect(info.recipeUuid!.replaceAll('-', ''), '123456789abcdef00fedcba98765beef');
      expect(logs.where((l) => l.contains('Ignoring late or unsolicited')), isEmpty);
      expect(
        logs.any((l) => l.startsWith('Slot 11: CRC=0xABCD, UUID=') && l.endsWith('beef')),
        isTrue,
      );
      await sub.cancel();
      ble.dispose();
    });
  });

  // ---------------------------------------------------------------------------
  // (b) Erased vs factory-ROM vs standard slot classification
  // ---------------------------------------------------------------------------
  group('Slot identity classification', () {
    test('erased EEPROM: all-0x00 and all-0xFF CRC+UUID', () {
      expect(
        SlotIdPayload.fromBytes(List.filled(18, 0x00)).kind,
        SlotIdKind.erased,
      );
      expect(
        SlotIdPayload.fromBytes(List.filled(18, 0xFF)).kind,
        SlotIdKind.erased,
      );
    });

    test('factory-reset ROM slot: non-zero CRC with all-zero UUID', () {
      final p = SlotIdPayload.fromBytes([0xEC, 0x5D, ...List.filled(16, 0)]);
      expect(p.kind, SlotIdKind.factoryRom);
      expect(p.crcHex, '0xEC5D');
      expect(p.uuid, kZeroUuid);
    });

    test('standard UUID slot', () {
      final p = SlotIdPayload.fromBytes([0x12, 0x34, ...kUuid]);
      expect(p.kind, SlotIdKind.standard);
    });

    test('service maps rspOutOfRange / erased / factory / standard to SlotInfo', () async {
      final storage = await freshStorage();
      final ble = BaristaBleService(storageService: storage);

      // rspOutOfRange (0x23)
      var f = ble.debugBeginSlotQuery(0);
      ble.debugHandleRecipeResponse([0x0A, 0x01, 0x23]);
      expect((await f).isOccupied, isFalse);

      // Erased all-0x00
      f = ble.debugBeginSlotQuery(1);
      ble.debugHandleRecipeResponse(chunk0(0x0000, List.filled(16, 0)));
      ble.debugHandleRecipeResponse(chunk1(List.filled(16, 0)));
      expect((await f).isOccupied, isFalse);

      // Erased all-0xFF
      f = ble.debugBeginSlotQuery(2);
      ble.debugHandleRecipeResponse(chunk0(0xFFFF, List.filled(16, 0xFF)));
      ble.debugHandleRecipeResponse(chunk1(List.filled(16, 0xFF)));
      expect((await f).isOccupied, isFalse);

      // Factory ROM (CRC != 0, all-zero UUID) — occupied, NOT empty
      f = ble.debugBeginSlotQuery(10);
      ble.debugHandleRecipeResponse(chunk0(0xEC5D, List.filled(16, 0)));
      ble.debugHandleRecipeResponse(chunk1(List.filled(16, 0)));
      final factory = await f;
      expect(factory.isOccupied, isTrue);
      expect(factory.isFactoryRomSlot, isTrue);
      expect(factory.crc, 0xEC5D);

      // Standard UUID slot (known preset)
      final preset = PresetCatalog.presets.first;
      final presetBytes = <int>[];
      final hex = preset.id.replaceAll('-', '');
      for (int i = 0; i < 32; i += 2) {
        presetBytes.add(int.parse(hex.substring(i, i + 2), radix: 16));
      }
      f = ble.debugBeginSlotQuery(3);
      ble.debugHandleRecipeResponse(chunk0(0x4242, presetBytes));
      ble.debugHandleRecipeResponse(chunk1(presetBytes));
      final standard = await f;
      expect(standard.isOccupied, isTrue);
      expect(standard.isUnresolvedHardwareSlot, isFalse);
      expect(standard.isFactoryRomSlot, isFalse);
      expect(standard.recipeName, preset.name);
      ble.dispose();
    });
  });

  // ---------------------------------------------------------------------------
  // (c) Factory CRC lookup + honest unresolved on-device slots
  // ---------------------------------------------------------------------------
  group('FactorySlotCatalog & unresolved on-device slots', () {
    test('factory CRC lookup resolves built-in preset via StorageService', () async {
      final storage = await freshStorage();
      final preset = PresetCatalog.presets.first;
      FactorySlotCatalog.debugSetEntries({0xEC5D: preset.name});

      expect(FactorySlotCatalog.isFactoryRomSlot(uuid: kZeroUuid, crc: 0xEC5D), isTrue);
      expect(FactorySlotCatalog.isFactoryRomSlot(uuid: kZeroUuid, crc: 0x0000), isFalse);
      expect(FactorySlotCatalog.isFactoryRomSlot(uuid: kZeroUuid, crc: 0xFFFF), isFalse);
      expect(storage.resolveRecipeName(kZeroUuid, crc: 0xEC5D), preset.name);
      expect(storage.resolveRecipe(uuid: kZeroUuid, crc: 0xEC5D)?.id, preset.id);
      // Unmapped factory CRC does not resolve (and never falls back to name).
      expect(storage.resolveRecipeName(kZeroUuid, crc: 0x1111), isNull);
      expect(storage.resolveRecipe(uuid: kZeroUuid, name: preset.name, crc: 0x1111), isNull);
    });

    test('preset may also be referenced by UUID in the factory map', () async {
      final storage = await freshStorage();
      final preset = PresetCatalog.presets[1];
      FactorySlotCatalog.debugSetEntries({0xEC5D: preset.id});
      expect(storage.resolveRecipeName(kZeroUuid, crc: 0xEC5D), preset.name);
    });

    test('all-zero UUID is never used as a name-cache key', () async {
      final storage = await freshStorage();
      await storage.cacheRecipeName(kZeroUuid, 'Should Not Stick');
      expect(storage.getCachedRecipeName(kZeroUuid), isNull);
    });

    test('mapped factory slot resolves; unmapped / unknown UUID are unresolved', () async {
      final storage = await freshStorage();
      final ble = BaristaBleService(storageService: storage);
      final preset = PresetCatalog.presets.first;
      FactorySlotCatalog.debugSetEntries({0xEC5D: preset.name});

      final zero = SlotIdPayload(crc: 0xEC5D, uuidBytes: List.filled(16, 0));
      final mapped = ble.slotInfoFromGetIdPayload(10, zero);
      expect(mapped.recipeName, preset.name);
      expect(mapped.isUnresolvedHardwareSlot, isFalse);
      expect(mapped.isFactoryRomSlot, isTrue);

      final unmapped = ble.slotInfoFromGetIdPayload(
          4, SlotIdPayload(crc: 0x7777, uuidBytes: List.filled(16, 0)));
      expect(unmapped.isOccupied, isTrue);
      expect(unmapped.isUnresolvedHardwareSlot, isTrue);
      expect(unmapped.recipeName, SlotInfo.unresolvedRecipeName);

      final unknown = ble.slotInfoFromGetIdPayload(
          5, SlotIdPayload(crc: 0x1234, uuidBytes: kUuid));
      expect(unknown.isUnresolvedHardwareSlot, isTrue);
      expect(unknown.recipeName, SlotInfo.unresolvedRecipeName);
      ble.dispose();
    });

    test('unresolved flags survive the slot cache round-trip', () async {
      final storage = await freshStorage();
      final slots = List.generate(
        13,
        (i) => i == 10
            ? const SlotInfo(
                slotIndex: 10,
                isOccupied: true,
                recipeUuid: kZeroUuid,
                recipeName: SlotInfo.unresolvedRecipeName,
                crc: 0xEC5D,
                isUnresolvedHardwareSlot: true,
                isFactoryRomSlot: true,
              )
            : SlotInfo(slotIndex: i, recipeName: 'Slot ${i + 1}'),
      );
      await storage.saveCachedSlots('AA:BB', slots);
      final restored = storage.getCachedSlots('AA:BB')!;
      expect(restored[10].isUnresolvedHardwareSlot, isTrue);
      expect(restored[10].isFactoryRomSlot, isTrue);
      expect(restored[10].crcHex, '0xEC5D');
    });

    Future<BaristaBleService> pumpSlotsTab(
        WidgetTester tester, List<SlotInfo> slots) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final storage = StorageService(prefs);
      const mac = 'AA:BB:CC:DD:EE:FF';
      await storage.setLastConnectedMac(mac);
      await storage.saveCachedSlots(mac, slots);
      final ble = BaristaBleService(storageService: storage);
      ble.updateTelemetryForTesting(
        const MachineTelemetry(isConnected: true, selectedSlot: 0),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: SlotsTab(bleService: ble, storageService: storage),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return ble;
    }

    void expectNoFakeTelemetry() {
      expect(find.textContaining('3000 RPM'), findsNothing);
      expect(find.textContaining('RPM'), findsNothing);
      expect(find.textContaining('65°C'), findsNothing);
      expect(find.textContaining('30s'), findsNothing);
    }

    testWidgets('SlotsTab shows honest On-Device Recipe card without fake phases',
        (tester) async {
      // Slot 2 (index 1) keeps the card inside the default test viewport.
      final slots = List.generate(
        13,
        (i) => i == 1
            ? const SlotInfo(
                slotIndex: 1,
                isOccupied: true,
                recipeUuid: kZeroUuid,
                recipeName: SlotInfo.unresolvedRecipeName,
                crc: 0xEC5D,
                isUnresolvedHardwareSlot: true,
                isFactoryRomSlot: true,
              )
            : SlotInfo(slotIndex: i, recipeName: 'Slot ${i + 1} (Empty)'),
      );
      await pumpSlotsTab(tester, slots);

      expect(find.text('On-Device Recipe'), findsOneWidget);
      expect(find.text('CRC: 0xEC5D'), findsOneWidget);
      expect(find.text(SlotInfo.unresolvedSubtitle), findsOneWidget);
      expect(find.text('Guide'), findsNothing);
      expect(find.text('Info'), findsOneWidget);
      expectNoFakeTelemetry();

      await tester.tap(find.text('Info'));
      await tester.pumpAndSettle();
      expect(find.textContaining('cannot be read back'), findsOneWidget);
      expect(find.text('Flash Slot'), findsOneWidget);
      expectNoFakeTelemetry();
    });

    testWidgets('Guide on an occupied slot without a recipe model shows no dummy phases',
        (tester) async {
      final slots = List.generate(
        13,
        (i) => i == 0
            ? const SlotInfo(
                slotIndex: 0,
                isOccupied: true,
                recipeUuid: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
                recipeName: 'Mystery Brew',
                crc: 0x1234,
              )
            : SlotInfo(slotIndex: i, recipeName: 'Slot ${i + 1} (Empty)'),
      );
      await pumpSlotsTab(tester, slots);

      await tester.tap(find.text('Guide'));
      await tester.pumpAndSettle();
      expect(find.textContaining('cannot be read back'), findsOneWidget);
      expectNoFakeTelemetry();
    });
  });

  // ---------------------------------------------------------------------------
  // Locked CMID (error 252 / 0xFC) hard handshake abort
  // ---------------------------------------------------------------------------
  group('Locked CMID handshake abort', () {
    final err252 = FlutterBluePlusException(
        ErrorPlatform.android, 'writeCharacteristic', 252, 'GATT_WRITE_REQUEST_REJECTED');

    test('classifies 252 / 0xFC / disconnect on FINAL pairing as cmidLocked', () {
      expect(BaristaBleService.extractErrorCode(err252), 252);
      expect(BaristaBleService.isCmidWriteRejection(err252), isTrue);
      expect(
        BaristaBleService.classifyHandshakeFailure(pairingState: 2, error: err252),
        BaristaAuthFailureKind.cmidLocked,
      );
      expect(
        BaristaBleService.classifyHandshakeFailure(
            pairingState: 2, error: const HandshakeDisconnectedException()),
        BaristaAuthFailureKind.cmidLocked,
      );
      expect(
        BaristaBleService.classifyHandshakeFailure(
            pairingState: 2, error: Exception('ATT error 0xFC')),
        BaristaAuthFailureKind.cmidLocked,
      );
      // Not FINAL-paired -> not a lock, but still a fatal rejection.
      expect(
        BaristaBleService.classifyHandshakeFailure(pairingState: 0, error: err252),
        BaristaAuthFailureKind.cmidRejected,
      );
      expect(
        BaristaBleService.classifyHandshakeFailure(
            pairingState: 1,
            error: const HandshakeAbortException('CMID_TYPE rejected: expected 0x02 (FINAL), got 0x01')),
        BaristaAuthFailureKind.cmidRejected,
      );
      expect(
        BaristaBleService.classifyHandshakeFailure(
            pairingState: 0, error: TimeoutException('read')),
        BaristaAuthFailureKind.handshakeFailed,
      );
    });

    test('abort emits locked event and never leaves the machine online / polling', () async {
      final storage = await freshStorage();
      final ble = BaristaBleService(storageService: storage);
      final events = <BaristaAuthFailure>[];
      final sub = ble.authFailures.listen(events.add);

      await ble.debugAbortHandshake(pairingState: 2, error: err252);
      await Future<void>.delayed(Duration.zero);

      expect(events, hasLength(1));
      expect(events.single.isCmidLocked, isTrue);
      expect(events.single.errorCode, 252);
      expect(ble.lastAuthFailure?.isCmidLocked, isTrue);
      expect(ble.isConnected, isFalse);
      expect(ble.isScanningSlots, isFalse);
      expect(ble.isStatusPollingActive, isFalse);
      expect(ble.hasActiveGattSubscriptions, isFalse);

      ble.clearAuthFailure();
      expect(ble.lastAuthFailure, isNull);
      await sub.cancel();
      ble.dispose();
    });

    testWidgets('CmidLockedDialog explains single pairing key and 3-second reset',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => CmidLockedDialog.show(
                  context,
                  failure: BaristaAuthFailure(
                    kind: BaristaAuthFailureKind.cmidLocked,
                    initialPairingState: 2,
                    stage: 'CHAR_CMID write',
                    message: 'android-code: 252',
                    errorCode: 252,
                  ),
                  onRetry: () {},
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text(CmidLockedDialog.title), findsOneWidget);
      expect(find.textContaining('one pairing key at a time'), findsOneWidget);
      expect(find.textContaining('Nespresso Smart'), findsOneWidget);
      expect(find.textContaining('Wake the Barista display'), findsOneWidget);
      expect(find.textContaining('BOTH < and >', findRichText: true), findsOneWidget);
      expect(find.textContaining('3 seconds', findRichText: true), findsOneWidget);
      expect(find.textContaining('center button to confirm', findRichText: true),
          findsOneWidget);
      expect(find.textContaining('ATT 0xFC'), findsOneWidget);

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text(CmidLockedDialog.title), findsNothing);
    });
  });

  // ---------------------------------------------------------------------------
  // Linux BlueZ notification fallback & re-assert helpers
  // ---------------------------------------------------------------------------
  group('Linux notification diagnostics & fallback', () {
    test('shouldPollRecipeSelection only polls when StartNotify failed', () {
      // Failed setNotifyValue falls back to polling
      expect(
        BaristaBleService.shouldPollRecipeSelection(notifySubscribed: false),
        isTrue,
      );
      // Successful setNotifyValue (even when FBP Linux leaves isNotifying=false)
      // disables the periodic selection read fallback.
      expect(
        BaristaBleService.shouldPollRecipeSelection(notifySubscribed: true),
        isFalse,
      );
    });

    test('identical CHAR_MACHINE_STATUS frames are deduplicated', () async {
      final storage = await freshStorage();
      final ble = BaristaBleService(storageService: storage);
      final logs = <String>[];
      final sub = ble.logStream.listen(logs.add);
      int notifications = 0;
      ble.addListener(() => notifications++);

      const frameA = [0x42, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00];
      const frameB = [0x42, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00];

      ble.debugHandleMachineStatus(frameA);
      ble.debugHandleMachineStatus(frameA);
      ble.debugHandleMachineStatus(frameA);
      await Future<void>.delayed(Duration.zero);

      expect(notifications, 1);
      expect(logs.where((l) => l.startsWith('>>> [STATUS RAW]')), hasLength(1));

      // Actual state change fires once more.
      ble.debugHandleMachineStatus(frameB);
      ble.debugHandleMachineStatus(frameB);
      await Future<void>.delayed(Duration.zero);

      expect(notifications, 2);
      expect(logs.where((l) => l.startsWith('>>> [STATUS RAW]')), hasLength(2));

      await sub.cancel();
      ble.dispose();
    });

    test('identical CHAR_RECIPE_SELECTION frames are deduplicated', () async {
      final storage = await freshStorage();
      final ble = BaristaBleService(storageService: storage);
      final logs = <String>[];
      final sub = ble.logStream.listen(logs.add);
      int notifications = 0;
      ble.addListener(() => notifications++);

      // Initial read sets Slot 13 (1-based 13 -> 0-based index 12).
      ble.debugHandleRecipeSelection([13], source: 'initial read');
      // Repeated echoes (read / notify) must not log or rebuild.
      ble.debugHandleRecipeSelection([13], source: 'read');
      ble.debugHandleRecipeSelection([13], source: 'notify');
      await Future<void>.delayed(Duration.zero);

      expect(ble.telemetry.selectedSlot, 12);
      expect(notifications, 1);
      expect(logs, hasLength(1));
      expect(logs.single, 'Initial active slot read: Slot 13');

      // Moving the dial to Slot 4 emits exactly one update.
      ble.debugHandleRecipeSelection([4], source: 'notify');
      ble.debugHandleRecipeSelection([4], source: 'notify');
      await Future<void>.delayed(Duration.zero);

      expect(ble.telemetry.selectedSlot, 3);
      expect(notifications, 2);
      expect(logs.last, 'Machine selected slot changed (notify): Slot 4');

      await sub.cancel();
      ble.dispose();
    });

    test('isNoisyFbpLogLine filters BlueZ chatter while keeping real events', () {
      expect(
        BaristaBleService.isNoisyFbpLogLine(
            '[FBP-Linux] device 19:10:7D:71:4A:E9 properties changed [RSSI, ManufacturerData]'),
        isTrue,
      );
      expect(
        BaristaBleService.isNoisyFbpLogLine(
            '[FBP-Linux] device AA:BB:CC:DD:EE:FF properties changed []'),
        isTrue,
      );
      expect(
        BaristaBleService.isNoisyFbpLogLine(
            '[FBP-Linux] device AA:BB:CC:DD:EE:FF removed'),
        isTrue,
      );
      expect(
        BaristaBleService.isNoisyFbpLogLine(
            '[FBP-Linux] device AA:BB:CC:DD:EE:FF added'),
        isTrue,
      );
      expect(
        BaristaBleService.isNoisyFbpLogLine(
            '[FBP-Linux] device 19:10:7D:71:4A:E9 service 65241920 characteristic 65243a12 properties changed [Value]'),
        isTrue,
      );
      // Keep non-status characteristic notifications and errors.
      expect(
        BaristaBleService.isNoisyFbpLogLine(
            '[FBP-Linux] device 19:10:7D:71:4A:E9 service 65241990 characteristic 65243a39 properties changed [Value]'),
        isFalse,
      );
      expect(
        BaristaBleService.isNoisyFbpLogLine(
            '[FBP-Linux] BlueZ stream error: org.bluez.Error.Failed'),
        isFalse,
      );
    });

    test('buildSlotSummaryBlock prints all 13 slots with CRC and UUID', () {
      final slots = List.generate(
        13,
        (i) => i == 10
            ? const SlotInfo(
                slotIndex: 10,
                isOccupied: true,
                recipeUuid: kZeroUuid,
                recipeName: SlotInfo.unresolvedRecipeName,
                crc: 0xEC5D,
                isUnresolvedHardwareSlot: true,
                isFactoryRomSlot: true,
              )
            : SlotInfo(slotIndex: i, isOccupied: false, recipeName: 'Slot ${i + 1} (Empty)'),
      );
      final block = BaristaBleService.buildSlotSummaryBlock(slots);
      expect(block, contains('=== 13-Slot Summary ==='));
      expect(block, contains('Slot  1: Empty'));
      expect(block, contains('Slot 11: CRC=0xEC5D, UUID=$kZeroUuid (On-Device Recipe)'));
      expect(block, contains('Slot 13: Empty'));
    });

    test('isAlreadyNotifyingError matches BlueZ duplicate StartNotify errors', () {
      expect(
        BaristaBleService.isAlreadyNotifyingError(
            Exception('org.bluez.Error.NotPermitted: Already notifying')),
        isTrue,
      );
      expect(
        BaristaBleService.isAlreadyNotifyingError(
            Exception('AlreadyNotifying')),
        isTrue,
      );
      expect(
        BaristaBleService.isAlreadyNotifyingError(
            Exception('org.bluez.Error.Failed: Characteristic not found')),
        isFalse,
      );
    });
  });

  // ---------------------------------------------------------------------------
  // Linux/BlueZ scan-to-connect mutex & error classification
  // ---------------------------------------------------------------------------
  group('Linux/BlueZ connect mutex & error classification', () {
    test('isConnecting guard prevents re-entrant autoConnect/startScan/connect', () async {
      final storage = await freshStorage();
      final ble = BaristaBleService(storageService: storage);
      final dummyDevice = BluetoothDevice.fromId('19:10:7D:71:4A:E9');

      ble.debugSetConnecting(true);
      expect(ble.isConnecting, isTrue);

      await ble.autoConnect();
      await ble.startScan();
      await ble.connect(dummyDevice);

      expect(ble.telemetry.isScanning, isFalse);
      expect(ble.telemetry.isConnected, isFalse);
      expect(ble.isConnecting, isTrue);

      await ble.disconnect();
      expect(ble.isConnecting, isFalse);
      ble.dispose();
    });

    test('isLinuxConnectAbortError classifies abort and InProgress errors', () {
      expect(
        BaristaBleService.isLinuxConnectAbortError(
            Exception('org.bluez.Error.Failed: le-connection-abort-by-local')),
        isTrue,
      );
      expect(
        BaristaBleService.isLinuxConnectAbortError(
            Exception('org.bluez.Error.InProgress: Operation already in progress')),
        isTrue,
      );
      expect(
        BaristaBleService.isLinuxConnectAbortError(
            Exception('org.bluez.Error.NotReady')),
        isFalse,
      );
    });

    test('isBluezDeviceEvictedError classifies StateError(No element)', () {
      expect(
        BaristaBleService.isBluezDeviceEvictedError(StateError('No element')),
        isTrue,
      );
      expect(
        BaristaBleService.isBluezDeviceEvictedError(
            Exception('Bad state: No element')),
        isTrue,
      );
      expect(
        BaristaBleService.isBluezDeviceEvictedError(
            StateError('Unexpected state')),
        isFalse,
      );
      expect(
        BaristaBleService.isBluezDeviceEvictedError(
            Exception('le-connection-abort-by-local')),
        isFalse,
      );
    });

    test('shouldUseSystemDevice skips disconnected BlueZ cache on Linux', () {
      expect(
        BaristaBleService.shouldUseSystemDevice(isConnected: false, isLinux: true),
        isFalse,
      );
      expect(
        BaristaBleService.shouldUseSystemDevice(isConnected: true, isLinux: true),
        isTrue,
      );
      expect(
        BaristaBleService.shouldUseSystemDevice(isConnected: false, isLinux: false),
        isTrue,
      );
    });
  });

  // ---------------------------------------------------------------------------
  // Phase 2: 13 hardware-verified factory ROM CRC-16 mappings
  // ---------------------------------------------------------------------------
  group('FactorySlotCatalog 13 hardware-verified ROM mappings', () {
    const expected = <int, String>{
      0xD32E: 'Café Viennois',
      0xFCE1: 'Latte Macchiato',
      0xB582: 'Cappuccino',
      0x57F3: 'Latte Art',
      0xA16E: 'Flat White',
      0xB525: 'Espresso on Ice Macchiato',
      0x9D52: 'Iced Frappé',
      0xEE47: 'Iced Nitro',
      0x4909: 'Espresso Con Panna',
      0xA4D3: 'Mocha Viennois',
      0xEC5D: 'Mocha',
      0x5817: 'Hot Chocolate',
      0x6EF2: 'Hot Milk',
    };

    test('all 13 factory CRCs resolve to canonical titles and unique non-zero UUIDs',
        () async {
      final storage = await freshStorage();
      final ble = BaristaBleService(storageService: storage);
      final seenIds = <String>{};

      expect(FactorySlotCatalog.factoryCrcMap.length, 13);

      for (final entry in expected.entries) {
        final crc = entry.key;
        final title = entry.value;

        expect(FactorySlotCatalog.resolveName(crc), title,
            reason: 'Wrong factory name for 0x${crc.toRadixString(16)}');
        expect(storage.resolveRecipeName(kZeroUuid, crc: crc), title);

        final recipe = storage.resolveRecipe(uuid: kZeroUuid, crc: crc);
        expect(recipe, isNotNull,
            reason: 'Missing Recipe model for factory CRC 0x${crc.toRadixString(16)}');
        expect(recipe!.name, title);
        expect(FactorySlotCatalog.isAllZeroUuid(recipe.id), isFalse,
            reason: '$title must never carry an all-zero UUID');
        expect(recipe.id, isNotEmpty);
        expect(seenIds.add(recipe.id.toLowerCase()), isTrue,
            reason: 'Duplicate UUID ${recipe.id} for $title');
        expect(recipe.ingredients, isNotEmpty);
        expect(recipe.instructions, isNotEmpty);
        expect(recipe.phases, isNotEmpty);

        // Slot info from GET_ID must be resolved (not unresolved hardware slot).
        final info = ble.slotInfoFromGetIdPayload(
          0,
          SlotIdPayload(crc: crc, uuidBytes: List.filled(16, 0)),
        );
        expect(info.isOccupied, isTrue);
        expect(info.isFactoryRomSlot, isTrue);
        expect(info.isUnresolvedHardwareSlot, isFalse);
        expect(info.recipeName, title);
      }

      // Slot 10 (Mocha Viennois) must preserve 2-step guidance.
      final mochaViennois = FactorySlotCatalog.resolveRecipe(0xA4D3)!;
      expect(mochaViennois.isMultiStep, isTrue);
      expect(mochaViennois.stepCount, 2);

      // Unknown non-zero CRC on all-zero UUID still falls back honestly.
      expect(storage.resolveRecipeName(kZeroUuid, crc: 0x9999), isNull);
      expect(storage.resolveRecipe(uuid: kZeroUuid, crc: 0x9999), isNull);
      final unknown = ble.slotInfoFromGetIdPayload(
        0,
        SlotIdPayload(crc: 0x9999, uuidBytes: List.filled(16, 0)),
      );
      expect(unknown.isOccupied, isTrue);
      expect(unknown.isFactoryRomSlot, isTrue);
      expect(unknown.isUnresolvedHardwareSlot, isTrue);
      expect(unknown.recipeName, SlotInfo.unresolvedRecipeName);
      ble.dispose();
    });

    testWidgets('SlotsTab renders FACTORY badge and Guide for resolved ROM slot',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final storage = StorageService(prefs);
      const mac = 'AA:BB:CC:DD:EE:FF';
      await storage.setLastConnectedMac(mac);
      final slots = List.generate(
        13,
        (i) => i == 0
            ? const SlotInfo(
                slotIndex: 0,
                isOccupied: true,
                recipeUuid: kZeroUuid,
                recipeName: 'Café Viennois',
                crc: 0xD32E,
                isFactoryRomSlot: true,
              )
            : SlotInfo(slotIndex: i, recipeName: 'Slot ${i + 1} (Empty)'),
      );
      await storage.saveCachedSlots(mac, slots);
      final ble = BaristaBleService(storageService: storage);
      ble.updateTelemetryForTesting(
        const MachineTelemetry(isConnected: true, selectedSlot: 0),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: SlotsTab(bleService: ble, storageService: storage),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Café Viennois'), findsOneWidget);
      expect(find.text('FACTORY'), findsOneWidget);
      expect(find.text('Guide'), findsOneWidget);
      expect(find.text('Info'), findsNothing);
      expect(find.text('On-Device Recipe'), findsNothing);
    });
  });
}

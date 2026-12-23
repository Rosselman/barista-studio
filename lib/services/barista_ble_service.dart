import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import '../models/auth_failure.dart';
import '../models/machine_telemetry.dart';
import '../models/recipe.dart';
import '../models/slot_info.dart';
import '../models/wheel_loadout.dart';
import '../protocol/barista_ble_constants.dart';
import '../protocol/gatt_op_queue.dart';
import '../protocol/get_id_response.dart';
import '../protocol/recipe_packet_builder.dart';
import 'storage_service.dart';

/// Thrown internally when the GATT link drops while the CMID handshake runs.
class HandshakeDisconnectedException implements Exception {
  const HandshakeDisconnectedException();
  @override
  String toString() => 'Barista disconnected during CMID handshake';
}

/// Thrown internally when the CMID handshake must be aborted.
class HandshakeAbortException implements Exception {
  final String reason;
  const HandshakeAbortException(this.reason);
  @override
  String toString() => reason;
}

class BaristaBleService extends ChangeNotifier {
  final StorageService storageService;
  final GattOpQueue _opQueue = GattOpQueue();

  BluetoothDevice? _device;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  StreamSubscription<List<int>>? _statusSub;
  StreamSubscription<List<int>>? _recipeResponseSub;
  StreamSubscription<List<int>>? _recipeSelectionSub;

  // Cached Characteristics
  BluetoothCharacteristic? _charSerialNumber;
  BluetoothCharacteristic? _charCmid;
  BluetoothCharacteristic? _charCmidType;
  BluetoothCharacteristic? _charTxLevelRequest;
  BluetoothCharacteristic? _charMachineStatus;
  BluetoothCharacteristic? _charCommandReq;
  BluetoothCharacteristic? _charRecipeSelection;
  BluetoothCharacteristic? _charRecipeCommand;
  BluetoothCharacteristic? _charRecipeResponse;

  MachineTelemetry _telemetry = const MachineTelemetry();
  MachineTelemetry get telemetry => _telemetry;

  final List<SlotInfo> _slots = List.generate(
    13,
    (i) => SlotInfo(slotIndex: i, recipeName: 'Slot ${i + 1}'),
  );
  List<SlotInfo> get slots => List.unmodifiable(_slots);

  // Connection attempt bookkeeping. Every connect()/disconnect() bumps the
  // generation so callbacks belonging to stale attempts become no-ops.
  int _connectionGeneration = 0;
  int _setupStartedForGeneration = -1;
  int _connectAttemptId = 0;
  bool _isConnecting = false;
  bool _isDisposed = false;
  bool _handshakeInProgress = false;
  Completer<void>? _handshakeDisconnectSignal;
  Timer? _scanTimeoutTimer;
  Timer? _rescanTimer;
  bool _evictedRescanUsed = false;

  /// True while a scan-to-connect transition, `device.connect()`, service
  /// discovery, or CMID handshake is in flight.
  bool get isConnecting => _isConnecting;

  // CMID Authentication Failure Events
  final _authFailureController = StreamController<BaristaAuthFailure>.broadcast();
  Stream<BaristaAuthFailure> get authFailures => _authFailureController.stream;
  BaristaAuthFailure? _lastAuthFailure;
  BaristaAuthFailure? get lastAuthFailure => _lastAuthFailure;
  void clearAuthFailure() {
    if (_lastAuthFailure == null) return;
    _lastAuthFailure = null;
    notifyListeners();
  }

  // Slot Query State (Atomic Sequential Transactor)
  Completer<SlotInfo>? _currentSlotCompleter;
  int _currentFetchingSlot = -1;
  bool _isFetchingAllSlots = false;
  final GetIdResponseAssembler _getIdAssembler = GetIdResponseAssembler();

  int get currentFetchingSlot => _currentFetchingSlot;
  bool get isScanningSlots => _isFetchingAllSlots || _currentFetchingSlot != -1;

  // Upload State
  double _uploadProgress = 0.0;
  double get uploadProgress => _uploadProgress;
  bool _isUploading = false;
  bool get isUploading => _isUploading;
  bool get isFlashing => _isUploading;
  String? _uploadStatusText;
  String? get uploadStatusText => _uploadStatusText;
  Completer<bool>? _uploadCompleter;
  Completer<bool>? _clearCompleter;
  bool _refreshSlotsAfterClear = true;
  bool _refreshSlotsAfterUpload = true;

  // Notification Diagnostics & Active-Slot Poll Fallback State
  bool _recipeSelectionNotifySubscribed = false;
  bool _isReadingRecipeSelection = false;
  bool _recipeSelectionFallbackLogged = false;
  List<int>? _lastRawMachineStatus;
  StreamSubscription<String>? _fbpLogSub;

  // Protocol Log Stream
  final _logController = StreamController<String>.broadcast();
  Stream<String> get logStream => _logController.stream;
  StreamSubscription<List<ScanResult>>? _scanSub;

  void _log(String message) {
    debugPrint('[BaristaBLE] $message');
    if (!_logController.isClosed) {
      _logController.add(message);
    }
  }

  /// True for high-frequency BlueZ / FBP verbose lines that crowd out slot
  /// scan output in the in-app Protocol Log.
  @visibleForTesting
  static bool isNoisyFbpLogLine(String line) {
    final s = line.toLowerCase();
    if (s.contains('properties changed [rssi')) return true;
    if (s.contains('properties changed []')) return true;
    if (s.contains('device ') && (s.endsWith(' removed') || s.endsWith(' added'))) {
      return true;
    }
    if (s.contains('65243a12') && s.contains('properties changed [value]')) {
      return true;
    }
    return false;
  }

  Future<void> _setFbpLogLevel(LogLevel level) async {
    if (kIsWeb || !Platform.isLinux) return;
    try {
      await FlutterBluePlus.setLogLevel(level, color: false);
    } catch (e) {
      _log('Notice setting FlutterBluePlus log level ($level): $e');
    }
  }

  /// Forwards filtered `FlutterBluePlus.logs` into the Developer Protocol Log
  /// and enables verbose logging on Linux during scan/connect/auth so BlueZ
  /// `StartNotify` diagnostics remain visible. Lowered to `warning` after
  /// authentication completes.
  Future<void> _ensureFbpLogBridge() async {
    if (_fbpLogSub == null) {
      try {
        _fbpLogSub = FlutterBluePlus.logs.listen((line) {
          final clean = line.trim();
          if (clean.isEmpty || isNoisyFbpLogLine(clean)) return;
          if (!_logController.isClosed) {
            _logController.add('[FBP] $clean');
          }
        });
      } catch (e) {
        _log('Notice attaching FlutterBluePlus.logs bridge: $e');
      }
    }
    await _setFbpLogLevel(LogLevel.verbose);
  }

  BaristaBleService({required this.storageService}) {
    _initCachedSlots();
  }

  void _initCachedSlots() {
    final lastMac = storageService.getLastConnectedMac();
    if (lastMac != null && lastMac.isNotEmpty) {
      final cached = storageService.getCachedSlots(lastMac);
      if (cached != null && cached.length == 13) {
        for (int i = 0; i < 13; i++) {
          _slots[i] = cached[i];
        }
      }
    }
  }

  void _persistSlotsCache() {
    final mac = _telemetry.macAddress;
    if (mac != null && mac.isNotEmpty) {
      storageService.saveCachedSlots(mac, _slots);
    }
  }

  bool get isConnected => _telemetry.isConnected;

  // ===========================================================================
  // 1. Scanning & Connection Management
  // ===========================================================================

  bool _isBaristaDevice({
    required String name,
    required String advName,
    required String mac,
    required List<Guid> serviceUuids,
    required Map<Guid, List<int>> serviceData,
    required Map<int, List<int>> manufacturerData,
  }) {
    final n = name.trim().toUpperCase();
    final an = advName.trim().toUpperCase();

    // 1. Universal Nespresso Barista W545 naming patterns
    if (n.startsWith('WHITE_') || an.startsWith('WHITE_')) return true;
    if (n.startsWith('BLACK_') || an.startsWith('BLACK_')) return true;
    if (n.contains('BARISTA') || an.contains('BARISTA')) return true;
    if (n.contains('W545') || an.contains('W545')) return true;

    // 2. Match previously paired MAC or Device UUID
    final lastMac = storageService.getLastConnectedMac()?.trim().toUpperCase();
    final m = mac.trim().toUpperCase();
    if (lastMac != null && lastMac.isNotEmpty && (m == lastMac || n == lastMac)) return true;

    // 3. Match by custom Barista GATT Service UUIDs
    // All Nespresso Barista services share the Eugster base: 6524xxxx-0253-11e7-93ae-92361f002671
    // (DeviceInfo: 65241910, Status: 65241920, Error: 65241930, Recipe: 65241990, Language: 652419a0)
    for (final uuid in serviceUuids) {
      final s = uuid.str128.toLowerCase();
      if (s.contains('-0253-11e7-93ae-92361f002671') || s.startsWith('652419')) {
        return true;
      }
    }

    // 4. Match in Service Data keys
    for (final uuid in serviceData.keys) {
      final s = uuid.str128.toLowerCase();
      if (s.contains('-0253-11e7-93ae-92361f002671') || s.startsWith('652419')) {
        return true;
      }
    }

    return false;
  }

  Future<bool> _checkAndRequestPermissions() async {
    if (kIsWeb) return true;

    try {
      if (Platform.isAndroid) {
        final scanStatus = await Permission.bluetoothScan.status;
        final connStatus = await Permission.bluetoothConnect.status;

        if (!scanStatus.isGranted || !connStatus.isGranted) {
          _log('Requesting Bluetooth permissions (BLUETOOTH_SCAN & BLUETOOTH_CONNECT)...');
          final statuses = await [
            Permission.bluetoothScan,
            Permission.bluetoothConnect,
          ].request();

          final granted = (statuses[Permission.bluetoothScan]?.isGranted == true) &&
              (statuses[Permission.bluetoothConnect]?.isGranted == true);
          if (!granted) {
            _log('Warning: Bluetooth permissions denied.');
          }
          return granted;
        }
      } else if (Platform.isIOS || Platform.isMacOS) {
        final status = await Permission.bluetooth.status;
        if (!status.isGranted) {
          _log('Requesting Bluetooth permission on macOS/iOS...');
          final res = await Permission.bluetooth.request();
          if (!res.isGranted) {
            _log('Warning: Bluetooth permission denied on macOS/iOS.');
            return false;
          }
        }
      }
      return true;
    } catch (e) {
      _log('Permission check notice: $e');
      return true;
    }
  }

  /// Automatically connects to an active nearby Barista machine via BLE scan
  Future<void> autoConnect() async {
    if (_telemetry.isConnected || _telemetry.isScanning || _isConnecting) return;

    final hasPerms = await _checkAndRequestPermissions();
    if (!hasPerms) {
      _log('Bluetooth permissions missing; cannot connect.');
      return;
    }

    // Always scan for live advertising machines instead of blind direct connection.
    // If the machine is powered off, scanning simply completes with DISCONNECTED state.
    await startScan();
  }

  /// True when a system/bonded device entry may short-circuit a live LE scan.
  /// On Linux (`flutter_blue_plus_linux`), BlueZ keeps unbonded `Device1`
  /// objects cached for ~30s after a scan; only connect directly if the link
  /// is already live.
  @visibleForTesting
  static bool shouldUseSystemDevice({
    required bool isConnected,
    required bool isLinux,
  }) =>
      isLinux ? isConnected : true;

  /// True for BlueZ errors raised when `Connect()` collides with an in-flight
  /// discovery stop (`le-connection-abort-by-local` / `InProgress`).
  @visibleForTesting
  static bool isLinuxConnectAbortError(Object error) {
    final s = error.toString().toLowerCase();
    return s.contains('le-connection-abort-by-local') ||
        s.contains('org.bluez.error.inprogress');
  }

  /// True when BlueZ evicted the `org.bluez.Device1` D-Bus object before
  /// `connect()` looked it up (`StateError: Bad state: No element`).
  @visibleForTesting
  static bool isBluezDeviceEvictedError(Object error) {
    if (error is StateError && error.message.toLowerCase().contains('no element')) {
      return true;
    }
    return error.toString().toLowerCase().contains('bad state: no element');
  }

  Future<void> startScan() async {
    if (_telemetry.isScanning || _telemetry.isConnected || _isConnecting) {
      return;
    }

    _rescanTimer?.cancel();
    _rescanTimer = null;

    final hasPerms = await _checkAndRequestPermissions();
    if (!hasPerms) {
      _log('Bluetooth permissions missing; cannot start scan.');
      return;
    }

    await _ensureFbpLogBridge();

    // Ensure Bluetooth adapter is powered on before starting scan (especially on macOS / iOS / Windows)
    try {
      if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
        _log('Waiting for Bluetooth adapter to power on...');
        await FlutterBluePlus.adapterState
            .where((s) => s == BluetoothAdapterState.on)
            .first
            .timeout(const Duration(seconds: 4), onTimeout: () => BluetoothAdapterState.unknown);
      }
    } catch (e) {
      _log('Notice waiting for adapterState: $e');
    }

    // Re-check after async waits in case a connect or another scan began.
    if (_telemetry.isScanning || _telemetry.isConnected || _isConnecting || _isDisposed) {
      return;
    }

    _updateTelemetry(_telemetry.copyWith(isScanning: true));
    _log('Scanning for nearby Barista machines (White_* / Black_* / W545)...');

    final isLinux = !kIsWeb && Platform.isLinux;

    // On iOS and macOS (CoreBluetooth), if the machine is already bonded or connected to the OS,
    // CoreBluetooth will NOT return it in active advertising scan results. Check connected & system devices first!
    // On Linux (BlueZ), NEVER short-circuit on cached unbonded Device1 entries unless already connected.
    try {
      final baristaServiceGuids = [
        Guid(BaristaBleConstants.recipeService),
        Guid(BaristaBleConstants.statusControlService),
        Guid(BaristaBleConstants.deviceInfoService),
      ];

      // 1. Check already connected devices in FlutterBluePlus
      for (final d in FlutterBluePlus.connectedDevices) {
        if (_isBaristaDevice(
          name: d.platformName,
          advName: d.advName,
          mac: d.remoteId.str,
          serviceUuids: const [],
          serviceData: const {},
          manufacturerData: const {},
        )) {
          final displayName = d.platformName.isNotEmpty ? d.platformName : d.remoteId.str;
          _log('Discovered active Barista machine (already connected): $displayName');
          _beginScanToConnectTransition(d);
          return;
        }
      }

      // 2. Query system-paired peripherals (on Linux, only accept if already connected)
      if (!kIsWeb && (Platform.isIOS || Platform.isMacOS || Platform.isAndroid || isLinux)) {
        final sysDevices = await FlutterBluePlus.systemDevices(baristaServiceGuids);
        if (_isConnecting || _telemetry.isConnected || _isDisposed) return;
        for (final d in sysDevices) {
          if (!shouldUseSystemDevice(isConnected: d.isConnected, isLinux: isLinux)) {
            continue;
          }
          if (_isBaristaDevice(
            name: d.platformName,
            advName: d.advName,
            mac: d.remoteId.str,
            serviceUuids: const [],
            serviceData: const {},
            manufacturerData: const {},
          )) {
            final displayName = d.platformName.isNotEmpty ? d.platformName : d.remoteId.str;
            _log('Discovered system-paired Barista machine: $displayName');
            _beginScanToConnectTransition(d);
            return;
          }
        }
      }
    } catch (e) {
      _log('Notice checking system/connected devices: $e');
    }

    if (_isConnecting || _telemetry.isConnected || _isDisposed) return;

    try {
      await _scanSub?.cancel();
      _scanTimeoutTimer?.cancel();
      _scanSub = FlutterBluePlus.scanResults.listen((results) {
        if (_isConnecting || _telemetry.isConnected) return;
        for (final r in results) {
          final name = r.device.platformName;
          final advName = r.advertisementData.advName;
          final mac = r.device.remoteId.str;
          final serviceUuids = r.advertisementData.serviceUuids;

          if (_isBaristaDevice(
            name: name,
            advName: advName,
            mac: mac,
            serviceUuids: serviceUuids,
            serviceData: r.advertisementData.serviceData,
            manufacturerData: r.advertisementData.manufacturerData,
          )) {
            final displayName = name.isNotEmpty
                ? name
                : (advName.isNotEmpty ? advName : 'Barista W545');
            _log('Discovered active Barista machine: $displayName ($mac)');
            _beginScanToConnectTransition(r.device);
            break;
          }
        }
      });

      // Scan for 10 seconds with continuousUpdates to ensure scan responses with names are received
      await FlutterBluePlus.startScan(
        timeout: const Duration(seconds: 10),
        continuousUpdates: true,
      );

      // Auto stop scan after timeout (cancelled synchronously on discovery)
      _scanTimeoutTimer = Timer(const Duration(seconds: 10), () {
        _scanTimeoutTimer = null;
        if (_telemetry.isScanning && !_isConnecting) {
          stopScan();
          _log('Scan completed. No active Barista machine found.');
        }
      });
    } catch (e) {
      _log('Scan error: $e');
      _updateTelemetry(_telemetry.copyWith(isScanning: false));
    }
  }

  /// Synchronously claims the connect mutex, cancels the scan listener, waits
  /// for BlueZ `Adapter1.StopDiscovery` to finish, then calls `_performConnect`.
  void _beginScanToConnectTransition(BluetoothDevice device) {
    if (_isConnecting || _telemetry.isConnected) return;
    _isConnecting = true;
    final attempt = ++_connectAttemptId;

    _scanTimeoutTimer?.cancel();
    _scanTimeoutTimer = null;
    _rescanTimer?.cancel();
    _rescanTimer = null;

    final sub = _scanSub;
    _scanSub = null;
    unawaited(_finishScanThenConnect(device, sub, attempt));
  }

  Future<void> _finishScanThenConnect(
    BluetoothDevice device,
    StreamSubscription<List<ScanResult>>? sub,
    int attempt,
  ) async {
    try {
      await sub?.cancel();
    } catch (_) {}
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    _updateTelemetry(_telemetry.copyWith(isScanning: false));

    await _waitForScanToStop();
    if (attempt != _connectAttemptId || _isDisposed) return;

    await _performConnect(device, attempt);
  }

  Future<void> _waitForScanToStop() async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (FlutterBluePlus.isScanningNow && DateTime.now().isBefore(deadline)) {
      await Future.delayed(const Duration(milliseconds: 50));
    }
    if (!kIsWeb && Platform.isLinux) {
      // Allow BlueZ time to complete Adapter1.StopDiscovery before Connect().
      await Future.delayed(const Duration(milliseconds: 450));
    }
  }

  Future<void> stopScan() async {
    _scanTimeoutTimer?.cancel();
    _scanTimeoutTimer = null;
    try {
      final sub = _scanSub;
      _scanSub = null;
      await sub?.cancel();
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    _updateTelemetry(_telemetry.copyWith(isScanning: false));
  }

  Future<void> connect(BluetoothDevice device) async {
    if (_isConnecting || _telemetry.isConnected) return;
    _isConnecting = true;
    final attempt = ++_connectAttemptId;
    _rescanTimer?.cancel();
    _rescanTimer = null;
    await _performConnect(device, attempt);
  }

  /// Internal connect path assuming `_isConnecting == true` and [attempt] is
  /// the active `_connectAttemptId`.
  Future<void> _performConnect(BluetoothDevice device, int attempt) async {
    final isLinux = !kIsWeb && Platform.isLinux;

    // Tear down any previous session state without releasing our _isConnecting lock.
    await _tearDownConnectionState();
    await _ensureFbpLogBridge();
    if (attempt != _connectAttemptId || _isDisposed) return;

    final generation = ++_connectionGeneration;
    _clearCachedCharacteristics();
    _device = device;
    _lastAuthFailure = null;
    _log('Connecting to GATT: ${device.remoteId.str}...');

    // Ensure discovery has stopped before calling Connect() on BlueZ.
    if (isLinux) {
      await _waitForScanToStop();
      if (attempt != _connectAttemptId || _isDisposed) return;
    }

    // 1. Await device.connect() strictly BEFORE attaching connectionState
    //    listener or starting discoverServices().
    bool connectedOk = false;
    final maxAttempts = isLinux ? 2 : 1;
    for (int tryIdx = 1; tryIdx <= maxAttempts; tryIdx++) {
      if (attempt != _connectAttemptId || _isDisposed) return;
      try {
        if (!device.isConnected) {
          await device.connect(
            license: License.nonprofit,
            timeout: const Duration(seconds: 25),
            autoConnect: false,
            mtu: isLinux ? null : 512,
          );
        } else {
          _log('Device already connected. Proceeding to service discovery...');
        }
        connectedOk = true;
        break;
      } catch (e) {
        if (attempt != _connectAttemptId || _isDisposed) return;
        final errStr = e.toString().toLowerCase();
        if (errStr.contains('already connected')) {
          connectedOk = true;
          break;
        }
        if (isLinux && isBluezDeviceEvictedError(e)) {
          _log('BlueZ evicted device ${device.remoteId.str} during connect ($e). Scheduling fresh LE scan.');
          await _releaseFailedConnect(attempt);
          _scheduleEvictedRescan();
          return;
        }
        if (isLinux && tryIdx < maxAttempts && isLinuxConnectAbortError(e)) {
          _log('BlueZ connect aborted ($e). Waiting 650ms for discovery settle and retrying once...');
          await Future.delayed(const Duration(milliseconds: 650));
          await _waitForScanToStop();
          continue;
        }
        _log('Connection failed: $e');
        await _releaseFailedConnect(attempt);
        return;
      }
    }

    if (!connectedOk || attempt != _connectAttemptId || _isDisposed) {
      if (attempt == _connectAttemptId) {
        await _releaseFailedConnect(attempt);
      }
      return;
    }

    // 2. Attach disconnect watcher ONLY after device.connect() succeeded.
    //    Ignore initial replay events while device.isConnected is true.
    _connSub = device.connectionState.listen((state) async {
      if (generation != _connectionGeneration) return;
      if (state == BluetoothConnectionState.connected) {
        return;
      }
      if (state == BluetoothConnectionState.disconnected) {
        if (device.isConnected) {
          return;
        }
        if (_handshakeInProgress) {
          _log('Barista dropped the connection during CMID handshake.');
          _signalHandshakeDisconnect();
          return;
        }
        _log('Disconnected from Barista.');
        await _cancelGattSubscriptions();
        _handleDisconnection();
      }
    });

    // 3. Proceed synchronously into service discovery and CMID handshake.
    _log('GATT transport connected to ${device.remoteId.str}. Discovering services...');
    await _discoverAndSetupServices(device, generation);
  }

  void _scheduleEvictedRescan() {
    if (_evictedRescanUsed || _isDisposed) return;
    _evictedRescanUsed = true;
    _rescanTimer?.cancel();
    _rescanTimer = Timer(const Duration(milliseconds: 400), () {
      _rescanTimer = null;
      if (_isDisposed || _telemetry.isConnected || _isConnecting || _telemetry.isScanning) {
        return;
      }
      _log('Restarting live LE scan after BlueZ device eviction...');
      startScan();
    });
  }

  Future<void> _releaseFailedConnect(int attempt) async {
    if (attempt != _connectAttemptId) return;
    _isConnecting = false;
    await _cancelGattSubscriptions();
    await _cancelConnectionSubscription();
    _device = null;
    _clearCachedCharacteristics();
    _handleDisconnection();
  }

  /// Helper for tests to exercise the `_isConnecting` re-entrancy guard.
  @visibleForTesting
  void debugSetConnecting(bool value) {
    _isConnecting = value;
  }

  Future<void> _tearDownConnectionState() async {
    // Invalidate every callback / in-flight handshake of the current attempt.
    _connectionGeneration++;
    _setupStartedForGeneration = -1;
    _signalHandshakeDisconnect();
    _handshakeInProgress = false;

    _stopStatusPollingLoop();
    _currentSlotCompleter = null;
    _currentFetchingSlot = -1;
    _isFetchingAllSlots = false;
    _getIdAssembler.reset();
    _opQueue.clear();

    await _cancelGattSubscriptions();
    await _cancelConnectionSubscription();

    if (_device != null) {
      try {
        await _device!.disconnect();
      } catch (_) {}
      _device = null;
    }
    _clearCachedCharacteristics();
    _handleDisconnection();
  }

  Future<void> disconnect() async {
    _connectAttemptId++;
    _isConnecting = false;
    _rescanTimer?.cancel();
    _rescanTimer = null;
    _scanTimeoutTimer?.cancel();
    _scanTimeoutTimer = null;
    await _tearDownConnectionState();
  }

  /// Cancels and clears every GATT characteristic notification subscription
  /// (CHAR_MACHINE_STATUS, CHAR_RECIPE_RESPONSE, CHAR_RECIPE_SELECTION).
  Future<void> _cancelGattSubscriptions() async {
    final subs = <StreamSubscription<List<int>>?>[
      _statusSub,
      _recipeResponseSub,
      _recipeSelectionSub,
    ];
    _statusSub = null;
    _recipeResponseSub = null;
    _recipeSelectionSub = null;
    for (final sub in subs) {
      try {
        await sub?.cancel();
      } catch (_) {}
    }
  }

  Future<void> _cancelConnectionSubscription() async {
    final sub = _connSub;
    _connSub = null;
    try {
      await sub?.cancel();
    } catch (_) {}
  }

  void _clearCachedCharacteristics() {
    _charSerialNumber = null;
    _charCmid = null;
    _charCmidType = null;
    _charTxLevelRequest = null;
    _charMachineStatus = null;
    _charCommandReq = null;
    _charRecipeSelection = null;
    _charRecipeCommand = null;
    _charRecipeResponse = null;
  }

  void _signalHandshakeDisconnect() {
    final signal = _handshakeDisconnectSignal;
    if (signal != null && !signal.isCompleted) {
      signal.complete();
    }
  }

  @visibleForTesting
  bool get hasActiveGattSubscriptions =>
      _statusSub != null ||
      _recipeResponseSub != null ||
      _recipeSelectionSub != null ||
      _connSub != null;

  @visibleForTesting
  bool get isStatusPollingActive => _statusPollingTimer != null;

  void _handleDisconnection() {
    _stopStatusPollingLoop();
    _currentSlotCompleter = null;
    _currentFetchingSlot = -1;
    _isFetchingAllSlots = false;
    _recipeSelectionNotifySubscribed = false;
    _isReadingRecipeSelection = false;
    _recipeSelectionFallbackLogged = false;
    _lastRawMachineStatus = null;
    _getIdAssembler.reset();
    _opQueue.clear();
    _updateTelemetry(const MachineTelemetry());
  }

  // ===========================================================================
  // 1.5. Live Status & Telemetry Polling Loop
  // ===========================================================================
  // The physical Barista firmware does not reliably emit spontaneous GATT
  // notifications for autonomous machine state transitions (Ready -> Executing
  // -> Paused -> Standby). An active background polling loop targeting
  // CHAR_MACHINE_STATUS serves dual duty as real-time machine state telemetry
  // and connection liveness heartbeat. Rotary dial selection (CHAR_RECIPE_SELECTION)
  // remains strictly event-driven via its native hardware GATT notifications.

  Timer? _statusPollingTimer;
  int _consecutivePollingFailures = 0;

  /// Whether the periodic status poll should also read `CHAR_RECIPE_SELECTION`.
  ///
  /// Uses whether `setNotifyValue(true)` succeeded (or threw
  /// `AlreadyNotifying`) rather than `characteristic.isNotifying`, because
  /// `flutter_blue_plus_linux` never updates the `0x2902` CCCD descriptor's
  /// `lastValue` so `isNotifying` is permanently `false` on Linux even when
  /// BlueZ `StartNotify` is active.
  @visibleForTesting
  static bool shouldPollRecipeSelection({
    required bool notifySubscribed,
  }) =>
      !notifySubscribed;

  /// True for BlueZ errors indicating notifications are already active on the
  /// characteristic (e.g. when re-asserting `StartNotify` after CMID auth).
  @visibleForTesting
  static bool isAlreadyNotifyingError(Object error) {
    final s = error.toString().toLowerCase();
    return s.contains('already notifying') ||
        s.contains('alreadynotifying') ||
        s.contains('already subscribed');
  }

  /// Formats a characteristic's properties and descriptor summary (including
  /// CCCD `0x2902` presence) for Protocol Log diagnostics.
  static String formatCharacteristicDiagnostics(BluetoothCharacteristic c) {
    final p = c.properties;
    final props = <String>[
      if (p.read) 'read',
      if (p.write) 'write',
      if (p.writeWithoutResponse) 'writeNoRsp',
      if (p.notify) 'notify',
      if (p.indicate) 'indicate',
    ].join('|');

    final descParts = <String>[];
    bool hasCccd = false;
    for (final d in c.descriptors) {
      final uuid = d.uuid.str.toLowerCase();
      final isCccd = uuid == '2902' || uuid.startsWith('00002902-');
      if (isCccd) hasCccd = true;
      final valHex = d.lastValue.isEmpty
          ? '[]'
          : d.lastValue.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
      descParts.add(isCccd ? 'CCCD(0x2902)=$valHex' : uuid);
    }
    final descSummary = descParts.isEmpty ? 'none' : descParts.join(', ');
    return 'props=[${props.isEmpty ? 'none' : props}], '
        'hasCCCD=$hasCccd, descriptors=[$descSummary], '
        'isNotifying=${c.isNotifying}';
  }

  void _startStatusPollingLoop() {
    _statusPollingTimer?.cancel();
    _consecutivePollingFailures = 0;
    _statusPollingTimer = Timer.periodic(const Duration(milliseconds: 1500), (timer) {
      if (!isConnected || _device == null || _charMachineStatus == null) {
        _stopStatusPollingLoop();
        return;
      }

      // If active flash, 13-slot EEPROM scan, or pending queue operations are running, yield BLE bandwidth
      if (isFlashing || isScanningSlots || _opQueue.isBusy) {
        _consecutivePollingFailures = 0;
        return;
      }

      _opQueue.enqueue(() async {
        if (!isConnected || _device == null || _charMachineStatus == null) return false;
        try {
          // Poll Machine Status (Byte 1: Standby, Ready, Executing, Paused)
          final statusData = await _charMachineStatus!.read().timeout(const Duration(seconds: 2));
          _handleMachineStatus(statusData);

          // Lightweight active-slot poll fallback ONLY when StartNotify actually
          // failed (never triggered solely because FBP Linux leaves isNotifying=false).
          final selChar = _charRecipeSelection;
          if (selChar != null &&
              shouldPollRecipeSelection(
                notifySubscribed: _recipeSelectionNotifySubscribed,
              )) {
            if (!_recipeSelectionFallbackLogged) {
              _recipeSelectionFallbackLogged = true;
              _log('CHAR_RECIPE_SELECTION poll fallback ACTIVE '
                  '(StartNotify failed; notifySubscribed=false).');
            }
            _isReadingRecipeSelection = true;
            try {
              final val = await selChar.read().timeout(const Duration(seconds: 2));
              _handleRecipeSelection(val, source: 'poll fallback');
            } catch (e) {
              _log('CHAR_RECIPE_SELECTION poll fallback read error: $e');
            } finally {
              _isReadingRecipeSelection = false;
            }
          }

          _consecutivePollingFailures = 0;
          return true;
        } catch (e) {
          _consecutivePollingFailures++;
          _log('Status poll missed ($_consecutivePollingFailures/3): $e');
          if (_consecutivePollingFailures >= 3) {
            _log('Machine unreachable after 3 consecutive poll attempts. Disconnecting.');
            _stopStatusPollingLoop();
            disconnect();
          }
          return false;
        }
      }, description: 'Poll Machine Status', timeout: const Duration(seconds: 4));
    });
  }

  void _stopStatusPollingLoop() {
    _statusPollingTimer?.cancel();
    _statusPollingTimer = null;
    _consecutivePollingFailures = 0;
  }

  // ===========================================================================
  // 2. Service Discovery & Characteristic Caching
  // ===========================================================================

  Future<void> _discoverAndSetupServices(BluetoothDevice device, int generation) async {
    if (generation != _connectionGeneration) return;
    // Guard against duplicate discovery for the same attempt (the replayed
    // connectionState event + the explicit "already connected" path), which
    // previously attached duplicate notification listeners.
    if (_setupStartedForGeneration == generation) return;
    _setupStartedForGeneration = generation;

    try {
      final services = await device.discoverServices().timeout(const Duration(seconds: 10));
      if (generation != _connectionGeneration) return;
      for (final s in services) {
        final sUuid = s.uuid.str128.toLowerCase();
        if (sUuid == BaristaBleConstants.deviceInfoService.toLowerCase()) {
          for (final c in s.characteristics) {
            final cUuid = c.uuid.str128.toLowerCase();
            if (cUuid == BaristaBleConstants.charSerialNumber.toLowerCase()) {
              _charSerialNumber = c;
            } else if (cUuid == BaristaBleConstants.charCmid.toLowerCase()) {
              _charCmid = c;
            } else if (cUuid == BaristaBleConstants.charCmidType.toLowerCase()) {
              _charCmidType = c;
            } else if (cUuid == BaristaBleConstants.charTxLevelRequest.toLowerCase()) {
              _charTxLevelRequest = c;
            }
          }
        } else if (sUuid == BaristaBleConstants.statusControlService.toLowerCase()) {
          for (final c in s.characteristics) {
            final cUuid = c.uuid.str128.toLowerCase();
            if (cUuid == BaristaBleConstants.charMachineStatus.toLowerCase()) {
              _charMachineStatus = c;
            } else if (cUuid == BaristaBleConstants.charCommandReq.toLowerCase()) {
              _charCommandReq = c;
            }
          }
        } else if (sUuid == BaristaBleConstants.recipeService.toLowerCase()) {
          for (final c in s.characteristics) {
            final cUuid = c.uuid.str128.toLowerCase();
            if (cUuid == BaristaBleConstants.charRecipeSelection.toLowerCase()) {
              _charRecipeSelection = c;
            } else if (cUuid == BaristaBleConstants.charRecipeCommand.toLowerCase()) {
              _charRecipeCommand = c;
            } else if (cUuid == BaristaBleConstants.charRecipeResponse.toLowerCase()) {
              _charRecipeResponse = c;
            }
          }
        }
      }

      if (_charMachineStatus == null || _charRecipeCommand == null) {
        _log('Essential Barista GATT characteristics missing. Aborting connection.');
        await disconnect();
        return;
      }

      _log('GATT Characteristics cached. Enabling notifications & handshake...');
      await _setupNotificationsAndAuth(device, generation);
    } catch (e) {
      if (generation != _connectionGeneration) return;
      _log('Service discovery error: $e. Disconnecting.');
      await disconnect();
    }
  }

  // ===========================================================================
  // 3. Notifications & CMID Authentication Handshake
  // ===========================================================================

  /// Enables GATT notifications on [char] with full Protocol Log diagnostics.
  /// Never swallows `setNotifyValue(true)` failures silently.
  Future<bool> _enableCharacteristicNotify({
    required String label,
    required BluetoothCharacteristic char,
    bool reassert = false,
  }) async {
    final phase = reassert ? 'post-auth re-assert' : 'initial';
    if (!reassert) {
      _log('$label [$phase]: ${formatCharacteristicDiagnostics(char)}');
    }
    try {
      final result = await char.setNotifyValue(true);
      final isNotifying = char.isNotifying;
      final linuxNote = (!kIsWeb && Platform.isLinux && !isNotifying)
          ? ' (BlueZ StartNotify succeeded; FBP Linux leaves CCCD isNotifying=false)'
          : '';
      _log('$label [$phase]: setNotifyValue(true) -> $result, '
          'isNotifying=$isNotifying$linuxNote');
      return result;
    } catch (e) {
      if (isAlreadyNotifyingError(e)) {
        _log('$label [$phase]: already notifying on BlueZ ($e).');
        return true;
      }
      _log('ERROR: $label [$phase] setNotifyValue(true) FAILED '
          '(isNotifying=${char.isNotifying}): $e');
      return false;
    }
  }

  Future<void> _setupNotificationsAndAuth(BluetoothDevice device, int generation) async {
    // Never stack listeners: drop any subscription left by a previous attempt.
    await _cancelGattSubscriptions();
    _recipeSelectionNotifySubscribed = false;
    _recipeSelectionFallbackLogged = false;
    _lastRawMachineStatus = null;
    if (generation != _connectionGeneration) return;

    // 1. Subscribe to MACHINE_STATUS (attach listener BEFORE setNotifyValue)
    if (_charMachineStatus != null) {
      _statusSub = _charMachineStatus!.onValueReceived.listen(_handleMachineStatus);
      await _enableCharacteristicNotify(
        label: 'CHAR_MACHINE_STATUS',
        char: _charMachineStatus!,
      );
    }

    // 2. Subscribe to RECIPE_RESPONSE (attach listener BEFORE setNotifyValue)
    if (_charRecipeResponse != null) {
      _recipeResponseSub = _charRecipeResponse!.onValueReceived.listen(_handleRecipeResponse);
      await _enableCharacteristicNotify(
        label: 'CHAR_RECIPE_RESPONSE',
        char: _charRecipeResponse!,
      );
    } else {
      _log('WARNING: CHAR_RECIPE_RESPONSE characteristic not found; slot scans will time out.');
    }

    // 3. Subscribe to RECIPE_SELECTION (attach listener BEFORE setNotifyValue)
    if (_charRecipeSelection != null) {
      _recipeSelectionSub = _charRecipeSelection!.onValueReceived.listen((val) {
        final source = _isReadingRecipeSelection ? 'read' : 'notify';
        _handleRecipeSelection(val, source: source);
      });
      _recipeSelectionNotifySubscribed = await _enableCharacteristicNotify(
        label: 'CHAR_RECIPE_SELECTION',
        char: _charRecipeSelection!,
      );
    } else {
      _log('WARNING: CHAR_RECIPE_SELECTION characteristic not found.');
    }

    if (generation != _connectionGeneration) {
      // A newer attempt / disconnect superseded us while enabling notifications.
      await _cancelGattSubscriptions();
      return;
    }

    // 4. CMID Handshake (initial reads & slot scan happen only after successful auth)
    _performPairingHandshake(device, generation);
  }

  /// Reads issued only once the session is authenticated.
  void _enqueuePostAuthReads() {
    if (_charRecipeSelection != null) {
      _opQueue.enqueue(() async {
        _isReadingRecipeSelection = true;
        try {
          final val = await _charRecipeSelection!.read();
          _handleRecipeSelection(val, source: 'initial read');
          return true;
        } catch (e) {
          _log('Initial active slot read error: $e');
          return false;
        } finally {
          _isReadingRecipeSelection = false;
        }
      }, description: 'Read Active Slot');
    }

    if (_charSerialNumber != null) {
      _opQueue.enqueue(() async {
        try {
          final data = await _charSerialNumber!.read();
          final sn = utf8.decode(data, allowMalformed: true).trim();
          _updateTelemetry(_telemetry.copyWith(serialNumber: sn));
          _log('Machine Serial Number: $sn');
          return true;
        } catch (_) {
          return false;
        }
      }, description: 'Read Serial Number');
    }
  }

  void _performPairingHandshake(BluetoothDevice device, int generation) {
    if (_charMachineStatus == null) {
      disconnect();
      return;
    }
    _opQueue.enqueue(
      () => _runPairingHandshake(device, generation),
      description: 'Pairing Handshake',
      timeout: const Duration(seconds: 25),
    );
  }

  /// Races a handshake GATT operation against a timeout and the link-drop
  /// signal so an unexpected disconnect aborts immediately.
  Future<T> _guardHandshake<T>(Future<T> op, Duration timeout) {
    final signal = _handshakeDisconnectSignal;
    final futures = <Future<T>>[op.timeout(timeout)];
    if (signal != null) {
      futures.add(signal.future.then<T>((_) => throw const HandshakeDisconnectedException()));
    }
    return Future.any(futures);
  }

  void _ensureHandshakeAlive(BluetoothDevice device, int generation) {
    final signal = _handshakeDisconnectSignal;
    if (generation != _connectionGeneration ||
        (signal != null && signal.isCompleted) ||
        !device.isConnected) {
      throw const HandshakeDisconnectedException();
    }
  }

  Future<bool> _runPairingHandshake(BluetoothDevice device, int generation) async {
    if (generation != _connectionGeneration) return false;
    _handshakeInProgress = true;
    _handshakeDisconnectSignal = Completer<void>();

    int pairingCode = -1;
    MachineState initialState = MachineState.standby;
    String stage = 'CHAR_MACHINE_STATUS read';

    try {
      final data = await _guardHandshake(_charMachineStatus!.read(), const Duration(seconds: 4));
      if (data.length < 2) {
        throw const HandshakeAbortException('Failed to read pairing state (short MACHINE_STATUS).');
      }
      final b0 = data[0] & 0xFF;
      final b1 = data[1] & 0xFF;
      pairingCode = (b0 & 0x60) >> 5;
      initialState = MachineState.fromByte(b1);
      _log('Machine pairing state: $pairingCode (0=NONE, 1=TEMP, 2=FINAL), state: ${initialState.label}');

      // Step A: Only write TX_LEVEL_REQUEST (0x01) if NOT already FINAL (non-fatal)
      stage = 'TX_LEVEL_REQUEST write';
      if (pairingCode != 2 && _charTxLevelRequest != null) {
        _log('Sending TX_LEVEL_REQUEST (0x01)...');
        try {
          await _guardHandshake(
            _charTxLevelRequest!.write([0x01], withoutResponse: false),
            const Duration(seconds: 4),
          );
        } on HandshakeDisconnectedException {
          rethrow;
        } catch (e) {
          _log('TX_LEVEL_REQUEST write error (non-fatal): $e');
        }
      } else {
        _log('Machine is already in FINAL pairing state; skipping TX Level Request.');
      }
      _ensureHandshakeAlive(device, generation);

      // Step B: Write 8-byte CMID key. ANY failure here is fatal.
      stage = 'CHAR_CMID write';
      if (_charCmid == null) {
        throw const HandshakeAbortException('CHAR_CMID characteristic not found.');
      }
      final cmidBytes = deriveCmidFromSeed(storageService.getCmidKey());
      final hexStr = cmidBytes.map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join();
      _log('Authenticating session: Writing 8-byte CMID to charCmid: $hexStr');
      await _guardHandshake(
        _charCmid!.write(cmidBytes, withoutResponse: false),
        const Duration(seconds: 5),
      );
      _ensureHandshakeAlive(device, generation);
      _log('CMID key write acknowledged.');

      // Step C: Verify CMID_TYPE == 0x02 (FINAL / authenticated). Fatal otherwise.
      stage = 'CHAR_CMID_TYPE verification';
      if (_charCmidType == null) {
        throw const HandshakeAbortException('CHAR_CMID_TYPE characteristic not found.');
      }
      final typeData = await _guardHandshake(_charCmidType!.read(), const Duration(seconds: 4));
      _ensureHandshakeAlive(device, generation);
      final cmidType = typeData.isNotEmpty ? (typeData[0] & 0xFF) : -1;
      if (cmidType != 0x02) {
        throw HandshakeAbortException(
            'CMID_TYPE rejected: expected 0x02 (FINAL), got ${cmidType < 0 ? 'empty' : '0x${cmidType.toRadixString(16).padLeft(2, '0')}'}');
      }
      _log('CMID_TYPE response: FINAL (Authenticated)');
    } catch (e) {
      _handshakeInProgress = false;
      _handshakeDisconnectSignal = null;
      if (generation != _connectionGeneration) {
        // User-initiated disconnect / newer attempt: nothing to report.
        return false;
      }
      await _abortHandshake(pairingCode: pairingCode, stage: stage, error: e);
      return false;
    }

    _handshakeInProgress = false;
    _handshakeDisconnectSignal = null;
    if (generation != _connectionGeneration || !device.isConnected) {
      await disconnect();
      return false;
    }

    // Step D: Re-assert notifications on RECIPE_RESPONSE and RECIPE_SELECTION
    // serially after authentication succeeds, in case the Barista ignored
    // pre-auth CCCD writes on an unbonded BlueZ link. Kept outside the auth
    // try/catch so a post-auth notify quirk never falsely reports a locked CMID.
    // (Runs directly inside the handshake op so it cannot deadlock _opQueue.)
    if (_charRecipeResponse != null) {
      if (generation != _connectionGeneration || !device.isConnected) {
        await disconnect();
        return false;
      }
      await _enableCharacteristicNotify(
        label: 'CHAR_RECIPE_RESPONSE',
        char: _charRecipeResponse!,
        reassert: true,
      );
    }
    if (_charRecipeSelection != null) {
      if (generation != _connectionGeneration || !device.isConnected) {
        await disconnect();
        return false;
      }
      final ok = await _enableCharacteristicNotify(
        label: 'CHAR_RECIPE_SELECTION',
        char: _charRecipeSelection!,
        reassert: true,
      );
      _recipeSelectionNotifySubscribed =
          _recipeSelectionNotifySubscribed || ok;
    }
    if (generation != _connectionGeneration || !device.isConnected) {
      await disconnect();
      return false;
    }

    // Confirmed active & authenticated connection!
    _isConnecting = false;
    _evictedRescanUsed = false;
    await _setFbpLogLevel(LogLevel.warning);
    storageService.setLastConnectedMac(device.remoteId.str);

    // Load cached slots immediately for instant responsiveness!
    final cached = storageService.getCachedSlots(device.remoteId.str);
    if (cached != null && cached.length == 13) {
      for (int i = 0; i < 13; i++) {
        _slots[i] = cached[i];
      }
      _log('Loaded 13 cached slots from local storage for ${device.remoteId.str}.');
      notifyListeners();
    }

    _updateTelemetry(_telemetry.copyWith(
      isConnected: true,
      deviceName: device.platformName.isNotEmpty
          ? device.platformName
          : 'Barista (${device.remoteId.str})',
      macAddress: device.remoteId.str,
      machineState: initialState,
      pairingState: pairingCode == 2 ? 'FINAL' : (pairingCode == 1 ? 'TEMPORARY' : 'NONE'),
    ));

    _enqueuePostAuthReads();
    _startStatusPollingLoop();
    _log('Machine authenticated and confirmed ONLINE. Fetching all 13 slots...');
    fetchAllSlots();
    return true;
  }

  /// Hard abort: tears down listeners, timers, queue and the GATT link, then
  /// publishes a [BaristaAuthFailure]. Never starts slot scanning / polling.
  Future<void> _abortHandshake({
    required int pairingCode,
    required String stage,
    required Object error,
  }) async {
    final kind = classifyHandshakeFailure(pairingState: pairingCode, error: error);
    final failure = BaristaAuthFailure(
      kind: kind,
      initialPairingState: pairingCode,
      stage: stage,
      message: error.toString(),
      errorCode: extractErrorCode(error),
    );

    _log('CMID authentication FAILED at $stage: $error. Aborting connection.');
    if (kind == BaristaAuthFailureKind.cmidLocked) {
      _log('Barista is locked to another client (pairing FINAL, CMID rejected). '
          'A 3-second < + > service-menu Reset is required to pair Barista Studio.');
    }

    await disconnect();
    _lastAuthFailure = failure;
    if (!_authFailureController.isClosed) {
      _authFailureController.add(failure);
    }
    notifyListeners();
  }

  /// Extracts a platform / ATT error code (e.g. `252`) from a GATT error.
  static int? extractErrorCode(Object error) {
    if (error is FlutterBluePlusException) return error.code;
    final match = RegExp(r'code:\s*(-?\d+)').firstMatch(error.toString());
    return match != null ? int.tryParse(match.group(1)!) : null;
  }

  /// True for the CMID write rejection raised when the Barista already stores
  /// another client's pairing key (android-code 252 / ATT 0xFC).
  static bool isCmidWriteRejection(Object error) {
    if (extractErrorCode(error) == 252) return true;
    final s = error.toString().toLowerCase();
    return s.contains('0xfc') || s.contains('write request rejected');
  }

  static bool _isDisconnectError(Object error) {
    if (error is HandshakeDisconnectedException) return true;
    final s = error.toString().toLowerCase();
    return s.contains('disconnected') || s.contains('not connected');
  }

  /// Maps a handshake error to a [BaristaAuthFailureKind]. A FINAL-paired
  /// machine (`pairingState == 2`) that rejects our CMID (252 / 0xFC) or drops
  /// the link mid-handshake is locked to another client.
  static BaristaAuthFailureKind classifyHandshakeFailure({
    required int pairingState,
    required Object error,
  }) {
    if (pairingState == 2 && (isCmidWriteRejection(error) || _isDisconnectError(error))) {
      return BaristaAuthFailureKind.cmidLocked;
    }
    if (error is HandshakeAbortException && error.reason.startsWith('CMID_TYPE rejected')) {
      return BaristaAuthFailureKind.cmidRejected;
    }
    if (isCmidWriteRejection(error)) return BaristaAuthFailureKind.cmidRejected;
    return BaristaAuthFailureKind.handshakeFailed;
  }

  /// Simulates a handshake abort in tests (runs the real cleanup + event path).
  @visibleForTesting
  Future<void> debugAbortHandshake({
    required int pairingState,
    required Object error,
    String stage = 'CHAR_CMID write',
  }) =>
      _abortHandshake(pairingCode: pairingState, stage: stage, error: error);

  // ===========================================================================
  // 4. Machine Status Telemetry Parser
  // ===========================================================================

  void _handleMachineStatus(List<int> data) {
    if (data.isEmpty) return;
    final normalized = data.map((b) => b & 0xFF).toList(growable: false);
    if (listEquals(_lastRawMachineStatus, normalized)) {
      return;
    }
    _lastRawMachineStatus = normalized;

    final rawHex = normalized.map((b) => b.toRadixString(16).padLeft(2, "0")).join(" ");
    debugPrint('>>> [STATUS RAW] $rawHex');
    if (!_logController.isClosed) {
      _logController.add('>>> [STATUS RAW] $rawHex');
    }

    if (normalized.length < 2) return;
    final b0 = normalized[0];
    final b1 = normalized[1];

    final pairingCode = (b0 & 0x60) >> 5;
    // Byte 1 directly encodes the machine state enum (0=Standby, 1=Ready, 2=Executing, 3=Settings, 7=Paused)
    final state = MachineState.fromByte(b1);

    final pStateStr = (pairingCode < BaristaBleConstants.pairingStates.length)
        ? BaristaBleConstants.pairingStates[pairingCode]
        : 'UNKNOWN';

    if (state != _telemetry.machineState) {
      _log('Machine state changed: ${_telemetry.machineState.label} -> ${state.label} (${state.code})');
    }

    _updateTelemetry(_telemetry.copyWith(
      machineState: state,
      pairingState: pStateStr,
    ));
  }

  void _handleRecipeSelection(List<int> val, {required String source}) {
    if (val.isEmpty) return;
    final raw = val[0] & 0xFF;
    // Physical Barista sends 1-based position (1..13). Convert to 0-based index for app UI (0..12).
    final slotIndex = raw > 0 ? (raw - 1) : 0;
    final previous = _telemetry.selectedSlot;
    if (previous == slotIndex) return;

    _updateTelemetry(_telemetry.copyWith(selectedSlot: slotIndex));
    if (previous == null && source == 'initial read') {
      _log('Initial active slot read: Slot ${slotIndex + 1}');
    } else {
      _log('Machine selected slot changed ($source): Slot ${slotIndex + 1}');
    }
  }

  @visibleForTesting
  void debugHandleMachineStatus(List<int> data) => _handleMachineStatus(data);

  @visibleForTesting
  void debugHandleRecipeSelection(List<int> val, {String source = 'notify'}) =>
      _handleRecipeSelection(val, source: source);

  // ===========================================================================
  // 5. Slot Scanning & Recipe Response Parser
  // ===========================================================================

  void queryActiveSlot() {
    if (_charRecipeSelection == null || !isConnected) return;
    _opQueue.enqueue(() async {
      _isReadingRecipeSelection = true;
      try {
        final val = await _charRecipeSelection!.read();
        _handleRecipeSelection(val, source: 'read');
        return true;
      } catch (e) {
        _log('Error querying active slot: $e');
        return false;
      } finally {
        _isReadingRecipeSelection = false;
      }
    }, description: 'Query Active Slot');
  }

  Future<void> fetchAllSlots() async {
    if (_isFetchingAllSlots || !isConnected || _charRecipeCommand == null) return;
    _isFetchingAllSlots = true;
    notifyListeners();

    _log('Starting sequential scan of all 13 slots...');
    try {
      for (int i = 0; i < 13; i++) {
        if (!isConnected) break;
        await _querySlotInternal(i);
        // Brief settling delay between slots (35ms)
        await Future.delayed(const Duration(milliseconds: 35));
      }
      _log('Completed sequential scan of all 13 slots.');
      _log(buildSlotSummaryBlock(_slots));
    } catch (e) {
      _log('Error during fetchAllSlots: $e');
    } finally {
      _isFetchingAllSlots = false;
      _currentFetchingSlot = -1;
      _currentSlotCompleter = null;
      notifyListeners();
    }
  }

  /// Formats all 13 slots into a compact copy-pasteable summary block.
  @visibleForTesting
  static String buildSlotSummaryBlock(List<SlotInfo> slots) {
    final buf = StringBuffer('=== 13-Slot Summary ===');
    for (final s in slots) {
      final numLabel = s.displayNumber.toString().padLeft(2);
      if (s.isOccupied) {
        final uuid = s.recipeUuid ?? '-';
        buf.write('\nSlot $numLabel: CRC=${s.crcHex}, UUID=$uuid (${s.recipeName})');
      } else {
        buf.write('\nSlot $numLabel: Empty');
      }
    }
    buf.write('\n=======================');
    return buf.toString();
  }

  Future<SlotInfo> fetchSlot(int slot) async {
    if (!isConnected || _charRecipeCommand == null || slot < 0 || slot >= 13) {
      return (slot >= 0 && slot < 13) ? _slots[slot] : const SlotInfo(slotIndex: 0, recipeName: 'Slot 1');
    }
    return await _querySlotInternal(slot);
  }

  Future<SlotInfo> _querySlotInternal(int slotIndex) async {
    if (!isConnected || _charRecipeCommand == null) {
      return _slots[slotIndex];
    }

    final pos = slotIndex + 1; // 1-based (1..13)
    final completer = Completer<SlotInfo>();

    await _opQueue.enqueue(() async {
      _currentFetchingSlot = slotIndex;
      _currentSlotCompleter = completer;
      _getIdAssembler.reset();

      final cmd = [BaristaBleConstants.cmdGetId, 0x01, pos & 0xFF];
      try {
        await _charRecipeCommand!.write(cmd, withoutResponse: false);
      } catch (e) {
        _log('Error sending CMD_GET_ID for Slot $pos: $e');
        _currentFetchingSlot = -1;
        _currentSlotCompleter = null;
        return false;
      }

      try {
        final result = await completer.future.timeout(
          const Duration(milliseconds: 2500),
          onTimeout: () {
            _log('Timeout waiting for Slot $pos response.');
            // Do NOT overwrite already known occupied slot with empty on a transient timeout!
            return _slots[slotIndex].isOccupied
                ? _slots[slotIndex]
                : SlotInfo(
                    slotIndex: slotIndex,
                    isOccupied: false,
                    recipeName: 'Slot $pos (Empty)',
                  );
          },
        );

        _slots[slotIndex] = result;
        _persistSlotsCache();
        notifyListeners();
        return true;
      } catch (e) {
        _log('Exception during slot $pos query: $e');
        return false;
      } finally {
        _currentFetchingSlot = -1;
        _currentSlotCompleter = null;
        _getIdAssembler.reset();
      }
    }, description: 'Query Slot $pos', timeout: const Duration(milliseconds: 3200));

    return _slots[slotIndex];
  }

  void _handleRecipeResponse(List<int> data) {
    if (data.isEmpty) return;
    final rawHex = data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
    debugPrint('>>> [RECIPE_RSP RAW] $rawHex');
    _logController.add('>>> [RECIPE_RSP RAW] $rawHex');

    final cmdId = data[0] & 0x3F;

    if (cmdId == BaristaBleConstants.cmdGetId) {
      final completer = _currentSlotCompleter;
      final slot = _currentFetchingSlot;
      if (completer == null || completer.isCompleted || slot < 0 || slot >= 13) {
        _getIdAssembler.reset();
        if (GetIdResponseAssembler.isContinuationChunk(data)) {
          // Trailing slice of a response whose query already timed out.
          debugPrint('[BaristaBLE] Dropped trailing GET_ID continuation chunk: $rawHex');
        } else {
          _log('Ignoring late or unsolicited GET_ID packet: $rawHex');
        }
        return;
      }

      final pos = slot + 1;
      final result = _getIdAssembler.feed(data);

      if (result is GetIdIncomplete) {
        // Buffered chunk 0 (hasNext=1); wait for continuation chunk(s).
        return;
      } else if (result is GetIdDuplicateChunk) {
        _log('Slot $pos: dropped duplicate GET_ID chunk (repeated toggle bit): $rawHex');
        return;
      } else if (result is GetIdPayloadComplete) {
        completer.complete(slotInfoFromGetIdPayload(slot, result.payload));
        return;
      } else if (result is GetIdStatus) {
        if (result.isEmptySlot) {
          _log('Slot $pos is Empty (0x23 rspOutOfRange)');
          completer.complete(SlotInfo(
            slotIndex: slot,
            isOccupied: false,
            recipeName: 'Slot $pos (Empty)',
          ));
          return;
        }
        _log('Slot $pos query returned non-payload code: 0x${result.statusCode.toRadixString(16)} (${BaristaBleConstants.getStatusMessage(result.statusCode)})');
      } else if (result is GetIdTruncated) {
        _log('Slot $pos query packet truncated (${result.receivedBytes} bytes received).');
      }

      final fallback = _slots[slot].isOccupied
          ? _slots[slot]
          : SlotInfo(slotIndex: slot, isOccupied: false, recipeName: 'Slot $pos (Empty)');
      completer.complete(fallback);
    } else if (cmdId == BaristaBleConstants.cmdInsert ||
        cmdId == BaristaBleConstants.cmdAppend ||
        cmdId == BaristaBleConstants.cmdReplace) {
      final statusCode = data[2] & 0xFF;
      if (statusCode == BaristaBleConstants.rspSuccess) {
        _log('Recipe flashed successfully to Barista! (Status: 0x20)');
        _isUploading = false;
        _uploadProgress = 1.0;
        _uploadStatusText = 'Recipe added! Check your Barista.';
        _uploadCompleter?.complete(true);
        notifyListeners();
        if (_refreshSlotsAfterUpload) {
          fetchAllSlots();
        }
      } else {
        final err = BaristaBleConstants.getStatusMessage(statusCode);
        _log('Upload failed: $err (0x${statusCode.toRadixString(16)})');
        _isUploading = false;
        _uploadStatusText = 'Error: $err';
        _uploadCompleter?.complete(false);
        notifyListeners();
      }
    } else if (cmdId == BaristaBleConstants.cmdDelete) {
      final statusCode = data[2] & 0xFF;
      if (statusCode == BaristaBleConstants.rspSuccess) {
        _log('Recipe deleted successfully.');
        fetchAllSlots();
      }
    } else if (cmdId == BaristaBleConstants.cmdClear) {
      final statusCode = data[2] & 0xFF;
      if (statusCode == BaristaBleConstants.rspSuccess) {
        _log('All 13 slots cleared.');
        for (int i = 0; i < 13; i++) {
          _slots[i] = SlotInfo(slotIndex: i, recipeName: 'Slot ${i + 1} (Empty)');
        }
        _persistSlotsCache();
        _clearCompleter?.complete(true);
        notifyListeners();
        if (_refreshSlotsAfterClear) {
          fetchAllSlots();
        }
      } else {
        _clearCompleter?.complete(false);
      }
    }
  }

  /// Converts a reassembled 18-byte GET_ID identity into a [SlotInfo],
  /// distinguishing erased EEPROM, factory-reset ROM slots and standard slots.
  @visibleForTesting
  SlotInfo slotInfoFromGetIdPayload(int slot, SlotIdPayload payload) {
    final pos = slot + 1;
    final uuidStr = payload.uuid;
    final crcHex = payload.crcHex;
    _log('Slot $pos: CRC=$crcHex, UUID=$uuidStr');

    switch (payload.kind) {
      case SlotIdKind.erased:
        _log('Slot $pos EEPROM is erased/uninitialized (CRC+UUID blank). Treating as Empty.');
        return SlotInfo(
          slotIndex: slot,
          isOccupied: false,
          recipeName: 'Slot $pos (Empty)',
        );
      case SlotIdKind.factoryRom:
        final factoryName = storageService.resolveRecipeName(uuidStr, crc: payload.crc);
        if (factoryName != null) {
          _log('Slot $pos FACTORY ROM recipe: "$factoryName" (CRC: $crcHex)');
          return SlotInfo(
            slotIndex: slot,
            isOccupied: true,
            recipeUuid: uuidStr,
            recipeName: factoryName,
            crc: payload.crc,
            isFactoryRomSlot: true,
          );
        }
        _log('Slot $pos FACTORY ROM recipe with unmapped CRC $crcHex '
            '(TODO(v1.6.0): add to FactorySlotCatalog).');
        return SlotInfo(
          slotIndex: slot,
          isOccupied: true,
          recipeUuid: uuidStr,
          recipeName: SlotInfo.unresolvedRecipeName,
          crc: payload.crc,
          isFactoryRomSlot: true,
          isUnresolvedHardwareSlot: true,
        );
      case SlotIdKind.standard:
        final resolvedName = storageService.resolveRecipeName(uuidStr);
        if (resolvedName != null) {
          _log('Slot $pos OCCUPIED: "$resolvedName" (UUID: $uuidStr, CRC: $crcHex)');
          return SlotInfo(
            slotIndex: slot,
            isOccupied: true,
            recipeUuid: uuidStr,
            recipeName: resolvedName,
            crc: payload.crc,
          );
        }
        _log('Slot $pos OCCUPIED by unrecognized on-device recipe (UUID: $uuidStr, CRC: $crcHex)');
        return SlotInfo(
          slotIndex: slot,
          isOccupied: true,
          recipeUuid: uuidStr,
          recipeName: SlotInfo.unresolvedRecipeName,
          crc: payload.crc,
          isUnresolvedHardwareSlot: true,
        );
    }
  }

  /// Arms the GET_ID transactor for [slotIndex] without BLE I/O (tests).
  @visibleForTesting
  Future<SlotInfo> debugBeginSlotQuery(int slotIndex) {
    final completer = Completer<SlotInfo>();
    _currentFetchingSlot = slotIndex;
    _currentSlotCompleter = completer;
    _getIdAssembler.reset();
    return completer.future;
  }

  /// Feeds a raw CHAR_RECIPE_RESPONSE notification into the parser (tests).
  @visibleForTesting
  void debugHandleRecipeResponse(List<int> data) => _handleRecipeResponse(data);

  // ===========================================================================
  // 6. Recipe Upload / Flashing Engine
  // ===========================================================================

  /// Flashes a recipe to the designated hardware slot (or auto-appends if slot < 0)
  Future<bool> flashRecipe({
    required Recipe recipe,
    int targetSlot = -1, // -1 = next available slot (Auto-Append)
    void Function(double progress)? onProgress,
    bool refreshSlotsAfter = true,
  }) async {
    if (!isConnected || _charRecipeCommand == null) {
      _log('Cannot flash: Machine not connected.');
      return false;
    }

    _refreshSlotsAfterUpload = refreshSlotsAfter;
    _isUploading = true;
    _uploadProgress = 0.0;
    _uploadStatusText = 'Preparing binary packet...';
    _uploadCompleter = Completer<bool>();
    notifyListeners();

    // Determine occupied count
    final occupiedCount = _slots.where((s) => s.isOccupied).length;

    // Reject auto-append if hardware memory is completely full
    if (targetSlot < 0 && occupiedCount >= 13) {
      _log('Cannot flash: Hardware memory is full (13/13). Overwrite required.');
      _isUploading = false;
      _uploadStatusText = 'Memory full (13/13). Select an existing slot to overwrite.';
      notifyListeners();
      return false;
    }

    // Determine target slot characteristics
    final isExplicitSlot = targetSlot >= 0 && targetSlot < 13;
    final isOverwrite = isExplicitSlot && _slots[targetSlot].isOccupied;

    // SDataWay firmware rules:
    // CMD_REPLACE (0x02): Overwrites an existing occupied slot in place.
    // CMD_APPEND (0x01): Appends recipe to the next free slot (omits targetPos).
    // CMD_INSERT (0x00): Inserts before target position and shifts existing down.
    final bool isAppend;
    final int commandId;
    final int clampedPos;

    if (isOverwrite) {
      isAppend = false;
      commandId = BaristaBleConstants.cmdReplace;
      clampedPos = (targetSlot + 1).clamp(1, 13);
    } else if (targetSlot < 0 || occupiedCount == 0 || targetSlot >= occupiedCount) {
      isAppend = true;
      commandId = BaristaBleConstants.cmdAppend;
      clampedPos = (occupiedCount + 1).clamp(1, 13);
    } else {
      isAppend = false;
      commandId = BaristaBleConstants.cmdInsert;
      clampedPos = (targetSlot + 1).clamp(1, 13);
    }

    final cmdName = commandId == BaristaBleConstants.cmdReplace
        ? 'CMD_REPLACE'
        : (isAppend ? 'CMD_APPEND' : 'CMD_INSERT');
    _log('Flashing "${recipe.name}" via $cmdName at slot position $clampedPos');

    try {
      final packet = RecipePacketBuilder.buildPacket(
        isAppend: isAppend,
        targetPos: clampedPos,
        name: recipe.hardwareName,
        uuidStr: recipe.id,
        steps: recipe.steps,
        phases: recipe.phases,
      );

      final chunks = RecipePacketBuilder.buildChunks(commandId, packet);
      final totalChunks = chunks.length;

      _log('Packet size: ${packet.length} bytes, divided into $totalChunks BLE chunks.');
      await storageService.cacheRecipeName(recipe.id, recipe.name);

      for (int i = 0; i < totalChunks; i++) {
        final chunkData = chunks[i];
        final chunkIndex = i + 1;

        await _opQueue.enqueue(() async {
          try {
            await _charRecipeCommand!.write(chunkData, withoutResponse: false);
            final progress = chunkIndex / totalChunks;
            _uploadProgress = progress;
            _uploadStatusText = 'Sending chunk $chunkIndex of $totalChunks (${(progress * 100).round()}%)...';
            onProgress?.call(progress);
            notifyListeners();
            return true;
          } catch (e) {
            _log('Error sending chunk $chunkIndex: $e');
            return false;
          }
        }, description: 'Chunk $chunkIndex/$totalChunks');
      }

      _uploadStatusText = 'Verifying hardware CRC-16...';
      notifyListeners();

      // Return future completed by handleRecipeResponse
      return await _uploadCompleter!.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () {
          _isUploading = false;
          _uploadStatusText = 'Timeout waiting for machine ACK.';
          notifyListeners();
          return false;
        },
      );
    } catch (e) {
      _log('Recipe serialization error: $e');
      _isUploading = false;
      _uploadStatusText = 'Serialization error: $e';
      notifyListeners();
      return false;
    }
  }

  // ===========================================================================
  // 7. Slot Management Actions & Machine Controls
  // ===========================================================================

  /// Selects slot on the machine display matrix
  Future<void> selectSlot(int slotIndex) async {
    if (_charRecipeSelection == null) return;
    // Physical Barista expects 1-based position (1..13)
    final hardwarePos = (slotIndex + 1).clamp(1, 13);
    final payload = [hardwarePos & 0xFF];
    final success = await _opQueue.enqueue(() async {
      try {
        await _charRecipeSelection!.write(payload, withoutResponse: false);
        _log('Slot $hardwarePos selected on physical machine.');
        return true;
      } catch (e) {
        _log('Error selecting slot: $e');
        return false;
      }
    }, description: 'Select Slot $hardwarePos');

    if (success == true) {
      _updateTelemetry(_telemetry.copyWith(selectedSlot: slotIndex));
    }
  }

  /// Emergency STOP: cuts motor rotation and kills induction heater coil
  Future<void> emergencyStop() async {
    if (_charCommandReq == null) return;
    final stopPayload = [0x01, 0x00];
    await _opQueue.enqueue(() async {
      try {
        await _charCommandReq!.write(stopPayload, withoutResponse: false);
        _log('Emergency STOP triggered! Whisk & induction power cut.');
        return true;
      } catch (e) {
        _log('Error executing emergency stop: $e');
        return false;
      }
    }, description: 'Emergency STOP');
  }

  /// Deletes a specific slot from machine memory
  Future<void> deleteSlot(int slot) async {
    if (_charRecipeCommand == null) return;
    final pos = slot + 1; // 1-based (1..13)
    final cmd = [BaristaBleConstants.cmdDelete, 0x01, pos & 0xFF];
    _log('Deleting slot $pos...');
    await _opQueue.enqueue(() async {
      try {
        await _charRecipeCommand!.write(cmd, withoutResponse: false);
        return true;
      } catch (e) {
        _log('Error deleting slot: $e');
        return false;
      }
    }, description: 'Delete Slot $pos');
  }

  /// Clears all 13 slots in machine EEPROM
  Future<bool> clearAllSlots({bool waitForAck = false, bool refreshSlots = true}) async {
    if (_charRecipeCommand == null) return false;
    _refreshSlotsAfterClear = refreshSlots;
    if (waitForAck) {
      _clearCompleter = Completer<bool>();
    }
    final cmd = [BaristaBleConstants.cmdClear, 0x00];
    _log('Clearing all 13 slots on machine...');
    final sent = await _opQueue.enqueue(() async {
      try {
        await _charRecipeCommand!.write(cmd, withoutResponse: false);
        return true;
      } catch (e) {
        _log('Error clearing slots: $e');
        return false;
      }
    }, description: 'Clear All Slots');

    if (sent != true) {
      _clearCompleter?.complete(false);
      return false;
    }

    if (waitForAck && _clearCompleter != null) {
      return await _clearCompleter!.future.timeout(
        const Duration(seconds: 6),
        onTimeout: () {
          _clearCompleter = null;
          return false;
        },
      );
    }
    return true;
  }

  /// Batch-flashes an entire 13-slot WheelLoadout to the machine in one operation
  Future<bool> flashBatchLoadout({
    required WheelLoadout loadout,
    required List<Recipe> customRecipes,
    void Function(int currentStep, int totalSteps, String recipeName, double stepProgress)? onProgress,
  }) async {
    if (!isConnected || _charRecipeCommand == null) {
      _log('Cannot batch flash: Machine not connected.');
      return false;
    }

    final resolved = loadout.resolveRecipes(customRecipes);
    final itemsToFlash = <(int slotIndex, Recipe recipe)>[];
    for (int i = 0; i < 13; i++) {
      final r = resolved[i];
      if (r != null) {
        itemsToFlash.add((i, r));
      }
    }

    if (itemsToFlash.isEmpty) {
      _log('Cannot batch flash: No valid recipes found in loadout.');
      return false;
    }

    final total = itemsToFlash.length;
    _log('Starting batch flash of "${loadout.name}" ($total recipes)...');

    // Step 0: Erase EEPROM memory cleanly
    onProgress?.call(0, total, 'Erasing wheel EEPROM...', 0.0);
    final cleared = await clearAllSlots(waitForAck: true, refreshSlots: false);
    if (!cleared) {
      _log('Batch flash aborted: Failed to clear slots.');
      return false;
    }

    // Settling delay for hardware EEPROM write cycle
    await Future.delayed(const Duration(milliseconds: 400));

    // Sequentially flash each recipe into empty slots 1..N
    for (int i = 0; i < total; i++) {
      final (_, recipe) = itemsToFlash[i];
      onProgress?.call(i + 1, total, recipe.name, 0.0);

      final success = await flashRecipe(
        recipe: recipe,
        targetSlot: -1, // auto-append sequentially
        refreshSlotsAfter: false,
        onProgress: (prog) {
          onProgress?.call(i + 1, total, recipe.name, prog);
        },
      );

      if (!success) {
        _log('Batch flash failed on slot ${i + 1} (${recipe.name})');
        fetchAllSlots();
        return false;
      }

      // Brief buffer pause between recipes
      await Future.delayed(const Duration(milliseconds: 300));
    }

    // All flashed successfully! Single refresh to populate all 13 slots from EEPROM
    _log('Batch flash completed successfully! Fetching slot table...');
    fetchAllSlots();
    return true;
  }

  /// Moves/reorders slot position on the machine
  Future<void> moveSlot(int fromSlot, int toSlot) async {
    if (_charRecipeCommand == null) return;
    final fromPos = fromSlot + 1;
    final toPos = toSlot + 1;
    final cmd = [BaristaBleConstants.cmdMove, 0x02, fromPos & 0xFF, toPos & 0xFF];
    _log('Moving slot from $fromPos to $toPos...');
    await _opQueue.enqueue(() async {
      try {
        await _charRecipeCommand!.write(cmd, withoutResponse: false);
        fetchAllSlots();
        return true;
      } catch (e) {
        _log('Error moving slot: $e');
        return false;
      }
    }, description: 'Move Slot');
  }

  void _updateTelemetry(MachineTelemetry newTelemetry) {
    _telemetry = newTelemetry;
    notifyListeners();
  }

  @visibleForTesting
  void updateTelemetryForTesting(MachineTelemetry newTelemetry) {
    _updateTelemetry(newTelemetry);
  }

  static List<int> deriveCmidFromSeed(String seedHex) {
    var seed = seedHex.replaceAll(' ', '').trim();
    if (seed.isEmpty) {
      seed = BaristaBleConstants.defaultPairedCmid;
    }
    // If it is already an 8-byte (16 hex chars) CMID starting with 8 or 9:
    if (seed.length == 16 && (seed.startsWith('8') || seed.startsWith('9'))) {
      return _hexToBytes(seed);
    }
    final s = ('${seed}0').substring(0, 16);
    final bArr = List<int>.filled(8, 0);
    for (int i = 0; i < 16; i += 2) {
      final high = int.parse(s[i], radix: 16);
      final low = int.parse(s[i + 1], radix: 16);
      bArr[i ~/ 2] = ((high << 4) | low) & 0xFF;
    }
    final res = List<int>.filled(8, 0);
    res[0] = (((bArr[0] & 0xF0) >> 4) | 0x80) & 0xFF;
    for (int i = 0; i < 7; i++) {
      res[i + 1] = (((bArr[i] & 0x0F) << 4) | ((bArr[i + 1] & 0xF0) >> 4)) & 0xFF;
    }
    return res;
  }

  static List<int> _hexToBytes(String hex) {
    final clean = hex.replaceAll(' ', '').trim();
    final bytes = <int>[];
    for (int i = 0; i < clean.length; i += 2) {
      bytes.add(int.parse(clean.substring(i, i + 2), radix: 16));
    }
    return bytes;
  }

  @override
  void dispose() {
    _isDisposed = true;
    _scanTimeoutTimer?.cancel();
    _rescanTimer?.cancel();
    _connSub?.cancel();
    _statusSub?.cancel();
    _recipeResponseSub?.cancel();
    _recipeSelectionSub?.cancel();
    _scanSub?.cancel();
    _statusPollingTimer?.cancel();
    _fbpLogSub?.cancel();
    _authFailureController.close();
    _logController.close();
    super.dispose();
  }
}

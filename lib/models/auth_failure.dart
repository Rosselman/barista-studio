/// Why a Barista CMID authentication handshake was aborted.
enum BaristaAuthFailureKind {
  /// The machine is already permanently paired (`pairingState == 2` / FINAL)
  /// to another client (e.g. the official Nespresso app) and rejected our CMID
  /// (`CHAR_CMID` write → ATT `0xFC` / android-code `252`, or an immediate
  /// disconnect during the handshake). Requires the 3-second `<` + `>` reset.
  cmidLocked,

  /// `CHAR_CMID_TYPE` did not confirm `0x02` (FINAL / authenticated).
  cmidRejected,

  /// Any other handshake error (timeouts, missing characteristics, drops
  /// while the machine was not in FINAL pairing state, …).
  handshakeFailed,
}

/// Emitted by `BaristaBleService.authFailures` when CMID authentication fails.
class BaristaAuthFailure {
  final BaristaAuthFailureKind kind;

  /// Pairing state read from `CHAR_MACHINE_STATUS` before the handshake
  /// (0 = NONE, 1 = TEMPORARY, 2 = FINAL, -1 = unknown).
  final int initialPairingState;

  /// Handshake stage that failed (e.g. `CHAR_CMID write`).
  final String stage;

  /// Human-readable diagnostic (raw error text).
  final String message;

  /// Platform / ATT error code if one could be extracted (e.g. 252).
  final int? errorCode;

  final DateTime timestamp;

  BaristaAuthFailure({
    required this.kind,
    required this.initialPairingState,
    required this.stage,
    required this.message,
    this.errorCode,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  bool get isCmidLocked => kind == BaristaAuthFailureKind.cmidLocked;

  @override
  String toString() =>
      'BaristaAuthFailure($kind, pairingState=$initialPairingState, stage=$stage, '
      'code=$errorCode, message=$message)';
}

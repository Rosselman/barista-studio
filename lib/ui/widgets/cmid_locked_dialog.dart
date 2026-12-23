import 'package:flutter/material.dart';
import '../../models/auth_failure.dart';
import '../../theme/app_theme.dart';

/// Modal shown when a FINAL-paired Barista rejects our CMID (error 252 / 0xFC):
/// the machine only stores ONE pairing key at a time and is currently locked
/// to the official Nespresso app or another device.
class CmidLockedDialog extends StatelessWidget {
  final BaristaAuthFailure? failure;
  final VoidCallback? onRetry;

  const CmidLockedDialog({super.key, this.failure, this.onRetry});

  static const String title = 'Barista Is Paired to Another App';

  static Future<void> show(
    BuildContext context, {
    BaristaAuthFailure? failure,
    VoidCallback? onRetry,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => CmidLockedDialog(failure: failure, onRetry: onRetry),
    );
  }

  Widget _step(String number, Widget content) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 22,
            height: 22,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: AppTheme.goldPrimary,
              borderRadius: BorderRadius.circular(11),
            ),
            child: Text(
              number,
              style: const TextStyle(
                color: Colors.black,
                fontSize: 12,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(child: content),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const body = TextStyle(color: AppTheme.textSecondary, fontSize: 13, height: 1.35);
    const strong = TextStyle(color: AppTheme.crema, fontWeight: FontWeight.w700);
    final code = failure?.errorCode;

    return AlertDialog(
      backgroundColor: AppTheme.surfaceCard,
      title: const Row(
        children: [
          Icon(Icons.lock_outline, color: AppTheme.amberHeat, size: 22),
          SizedBox(width: 8),
          Expanded(
            child: Text(title, style: TextStyle(color: AppTheme.crema, fontSize: 17)),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Your Barista only stores one pairing key at a time. It is currently '
              'locked to Nespresso Smart (or another phone/tablet), so it rejected '
              "Barista Studio's key and closed the connection.",
              style: body,
            ),
            if (code != null) ...[
              const SizedBox(height: 6),
              Text(
                'CMID write rejected (error $code${code == 252 ? ' / ATT 0xFC' : ''}).',
                style: const TextStyle(
                  color: AppTheme.textMuted,
                  fontSize: 11,
                  fontFamily: 'monospace',
                ),
              ),
            ],
            const SizedBox(height: 14),
            const Text(
              'Reset the pairing on the machine (no Nespresso app or account needed):',
              style: TextStyle(color: AppTheme.crema, fontSize: 13, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 10),
            _step('1', const Text('Wake the Barista display.', style: body)),
            _step(
              '2',
              const Text.rich(
                TextSpan(
                  style: body,
                  children: [
                    TextSpan(text: 'Press and hold '),
                    TextSpan(text: 'BOTH < and >', style: strong),
                    TextSpan(text: ' touch arrows simultaneously for '),
                    TextSpan(text: '3 seconds', style: strong),
                    TextSpan(text: ' to open the hidden service menu.'),
                  ],
                ),
              ),
            ),
            _step(
              '3',
              const Text.rich(
                TextSpan(
                  style: body,
                  children: [
                    TextSpan(text: 'Select '),
                    TextSpan(text: 'Reset', style: strong),
                    TextSpan(text: ' and press the center button to confirm.'),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'Then tap Connect again. Note: the reset may also restore the factory default recipe slots.',
              style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close', style: TextStyle(color: AppTheme.textMuted)),
        ),
        if (onRetry != null)
          ElevatedButton.icon(
            icon: const Icon(Icons.bluetooth_searching, size: 16),
            label: const Text('I Reset It — Connect'),
            onPressed: () {
              Navigator.of(context).pop();
              onRetry!();
            },
          ),
      ],
    );
  }
}

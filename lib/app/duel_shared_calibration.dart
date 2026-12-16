import 'package:flutter/material.dart';
import 'package:hoopito/app/l10n/app_localizations.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';
import 'package:hoopito/features/duel/duel_headset.dart';

class DuelSharedCalibration extends StatelessWidget {
  const DuelSharedCalibration({required this.headset, super.key});

  final DuelHeadset headset;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final controls = switch (headset.sharedCalibrationStage) {
      SharedCalibrationStage.discovering => _discovery(context, l10n),
      SharedCalibrationStage.binding => _bindings(context, l10n),
      SharedCalibrationStage.swipe => _swipe(context, l10n),
      null => [_status(l10n.duelSharedPreparing)],
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 16,
      children: [
        ...controls,
        Center(
          child: TextButton(
            key: const Key('duel-shared-calibration-fail'),
            onPressed: headset.failSharedCalibration,
            child: Text(l10n.duelSharedAbort),
          ),
        ),
      ],
    );
  }

  List<Widget> _discovery(BuildContext context, AppLocalizations l10n) {
    final keys = headset.sharedDetectedKeys;
    final complete = keys.length == DuelHeadset.maxSharedGestures;
    final candidate = headset.sharedCandidateKey;
    final accepted = headset.sharedSignalAccepted;
    final duplicate = headset.sharedDuplicateKey;
    final mismatch = headset.sharedMismatchKey;
    final unavailable = headset.sharedUnavailableSignalKey;
    final colors = Theme.of(context).colorScheme;
    final feedback = accepted
        ? l10n.duelSharedAccepted
        : duplicate != null
        ? l10n.duelSharedDuplicate(keys.indexOf(duplicate) + 1)
        : unavailable != null
        ? _unavailable(l10n, unavailable)
        : mismatch != null && candidate != null
        ? l10n.duelSharedMismatch(
            _command(l10n, mismatch),
            _command(l10n, candidate),
          )
        : headset.sharedSampleRejected
        ? l10n.duelSharedRetry
        : l10n.duelSharedWaiting;

    return [
      _status(
        l10n.duelSharedDiscovered(keys.length, DuelHeadset.maxSharedGestures),
      ),
      if (!complete) ...[
        Text(
          candidate == null ? l10n.duelSharedDetect : l10n.duelSharedRepeat,
          textAlign: TextAlign.center,
        ),
        Center(
          child: AnimatedContainer(
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 180),
            width: 96,
            height: 96,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: accepted
                  ? const Color(0xff15683d)
                  : colors.surfaceContainerHighest,
            ),
            child: Icon(
              accepted ? Icons.check_rounded : Icons.hourglass_empty_rounded,
              key: Key(
                accepted ? 'duel-shared-accepted' : 'duel-shared-waiting',
              ),
              color: accepted ? Colors.white : colors.onSurfaceVariant,
              size: 36,
            ),
          ),
        ),
        _status(feedback),
        if (candidate != null)
          Center(
            child: TextButton(
              onPressed: headset.discardSharedCandidate,
              child: Text(l10n.duelSharedTryAnother),
            ),
          ),
      ],
      if (keys.isNotEmpty)
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final key in keys) Chip(label: Text(_gesture(l10n, key))),
          ],
        ),
      FilledButton(
        key: const Key('duel-shared-discovery-next'),
        onPressed: keys.isEmpty ? null : headset.finishSharedDiscovery,
        child: Text(l10n.duelSharedAssign, textAlign: TextAlign.center),
      ),
    ];
  }

  List<Widget> _bindings(BuildContext context, AppLocalizations l10n) {
    final bindings = headset.sharedBindings;
    final preview = headset.sharedPreviewKey;
    final award = bindings[preview];
    return [
      Text(l10n.duelSharedAssignHelp, textAlign: TextAlign.center),
      if (preview != null)
        _status(
          award == null
              ? l10n.duelSharedBindingPreviewUnassigned(_gesture(l10n, preview))
              : l10n.duelSharedBindingPreview(_award(l10n, award)),
        ),
      for (final key in headset.sharedDetectedKeys)
        DropdownButtonFormField<SharedGestureBinding>(
          key: ValueKey('duel-shared-bind-$key'),
          initialValue: bindings[key],
          isExpanded: true,
          decoration: InputDecoration(
            labelText: _gesture(l10n, key),
            floatingLabelBehavior: FloatingLabelBehavior.always,
            border: const OutlineInputBorder(),
            filled: preview == key,
            fillColor: Theme.of(context).colorScheme.secondaryContainer,
          ),
          hint: Text(
            l10n.duelSharedChooseAward,
            overflow: TextOverflow.ellipsis,
          ),
          items: [
            for (final recipient in TeamSide.values)
              for (var points = 1; points <= 3; points++)
                DropdownMenuItem(
                  value: (recipient: recipient, points: points),
                  child: Text(
                    _award(l10n, (recipient: recipient, points: points)),
                  ),
                ),
          ],
          onChanged: (binding) => headset.setSharedBinding(key, binding),
        ),
      FilledButton(
        key: const Key('duel-shared-binding-next'),
        onPressed: headset.canStartSharedSwipe
            ? headset.startSharedSwipe
            : null,
        child: Text(l10n.duelSharedNextSwipe, textAlign: TextAlign.center),
      ),
    ];
  }

  List<Widget> _swipe(BuildContext context, AppLocalizations l10n) {
    final side = headset.sharedSwipeSide;
    if (side == null) return [_status(l10n.duelSharedPreparing)];
    return [
      Text(
        l10n.duelSharedVolumeTitle,
        style: Theme.of(context).textTheme.titleLarge,
        textAlign: TextAlign.center,
      ),
      _status(
        l10n.duelSharedVolumePrompt(
          side == TeamSide.red ? l10n.duelLeftEar : l10n.duelRightEar,
        ),
      ),
      OutlinedButton.icon(
        onPressed: headset.hearTest,
        icon: const Icon(Icons.volume_up_outlined),
        label: Text(l10n.duelTestAudio),
      ),
      FilledButton(
        onPressed: headset.sharedSwipeChecking
            ? null
            : () => headset.confirmSharedSwipe(unchanged: true),
        child: Text(
          l10n.duelSharedVolumeUnchanged,
          textAlign: TextAlign.center,
        ),
      ),
      OutlinedButton(
        onPressed: headset.sharedSwipeChecking
            ? null
            : () => headset.confirmSharedSwipe(unchanged: false),
        child: Text(l10n.duelSharedVolumeUnsafe, textAlign: TextAlign.center),
      ),
    ];
  }

  Widget _status(String text) => Semantics(
    liveRegion: true,
    child: Text(text, textAlign: TextAlign.center),
  );

  String _gesture(AppLocalizations l10n, int key) =>
      l10n.duelSharedDetectedGesture(
        headset.sharedDetectedKeys.indexOf(key) + 1,
        _command(l10n, key),
      );

  String _award(AppLocalizations l10n, SharedGestureBinding binding) =>
      l10n.duelAward(
        binding.recipient == TeamSide.red ? l10n.duelRed : l10n.duelBlue,
        binding.points,
      );

  String _unavailable(AppLocalizations l10n, int key) =>
      switch (headset.sharedUnavailableSignalIssue) {
        SharedSignalIssue.mediaController =>
          l10n.duelSharedUnavailableController(_command(l10n, key)),
        SharedSignalIssue.volume => l10n.duelSharedUnavailableVolume,
        SharedSignalIssue.system => l10n.duelSharedUnavailableSystem,
        SharedSignalIssue.held => l10n.duelSharedUnavailableHeld,
        SharedSignalIssue.filtered ||
        null => l10n.duelSharedUnavailable(_command(l10n, key)),
      };

  // Values are the native Android KeyEvent codes forwarded by the headset channel.
  String _command(AppLocalizations l10n, int key) => switch (key) {
    79 => l10n.duelMediaHeadset,
    85 || 126 || 127 => l10n.duelMediaPlayPause,
    86 => l10n.duelMediaStop,
    87 => l10n.duelMediaNext,
    88 => l10n.duelMediaPrevious,
    89 => l10n.duelMediaRewind,
    90 => l10n.duelMediaFastForward,
    272 => l10n.duelMediaSkipForward,
    273 => l10n.duelMediaSkipBackward,
    274 => l10n.duelMediaStepForward,
    275 => l10n.duelMediaStepBackward,
    _ => l10n.duelMediaUnknown(key),
  };
}

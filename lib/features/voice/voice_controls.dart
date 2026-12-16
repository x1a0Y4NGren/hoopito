import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:hoopito/app/l10n/app_localizations.dart';
import 'package:hoopito/app/l10n/app_localizations_zh.dart';
import 'package:hoopito/core/domain/rules/scoring_convention.dart';
import 'package:hoopito/features/voice/score_input.dart';
import 'package:hoopito/features/voice/voice_scoring_controller.dart';

AppLocalizations _labels(BuildContext context) =>
    AppLocalizations.of(context) ?? AppLocalizationsZh();

String _device(AppLocalizations l, VoiceInput input) => switch (input) {
  VoiceInput.auto => l.voiceAuto,
  VoiceInput.phone => l.voicePhone,
  VoiceInput.headset => l.voiceHeadset,
};

String _problem(AppLocalizations l, VoiceIssue issue) => switch (issue) {
  VoiceIssue.permission => l.voicePermission,
  VoiceIssue.speech => l.voiceTts,
  VoiceIssue.route => l.voiceRoute,
  VoiceIssue.unsupported => l.voiceUnsupported,
  VoiceIssue.unavailable => l.voiceUnavailable,
};

bool _checkingVoice = false;

/// The Android permission prompt and audio setup have a single owner.
Future<ScoreInput?> checkVoiceSetup(
  BuildContext context,
  ScoreInput choice,
) async {
  if (choice.mode == ScoreInputMode.screen) return choice;
  if (_checkingVoice) return null;
  _checkingVoice = true;
  try {
    return await _prepareVoice(context, choice);
  } finally {
    _checkingVoice = false;
  }
}

Future<ScoreInput?> _prepareVoice(
  BuildContext context,
  ScoreInput choice,
) async {
  final l = _labels(context);
  while (context.mounted) {
    final issue = await VoiceScoringController.prepare(choice.microphone);
    if (!context.mounted) return null;
    if (issue == null) return choice;
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.voiceMode),
        content: Text(_problem(l, issue)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.cancelAction),
          ),
          if (issue == VoiceIssue.permission)
            TextButton(
              onPressed: () => Navigator.pop(context, 'settings'),
              child: Text(l.voiceSettings),
            ),
          if (issue != VoiceIssue.unsupported)
            TextButton(
              onPressed: () => Navigator.pop(context, 'retry'),
              child: Text(l.voiceRetry),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'screen'),
            child: Text(l.voiceSwitchScreen),
          ),
        ],
      ),
    );
    if (result == 'settings') await VoiceScoringController.settings();
    if (result == 'screen') return const ScoreInput.screen();
    if (result != 'retry') return null;
  }
  return null;
}

class FutureInputOptions extends StatelessWidget {
  const FutureInputOptions({super.key});
  @override
  Widget build(BuildContext context) {
    final l = _labels(context);
    return ExpansionTile(
      key: const Key('voice-future-options'),
      tilePadding: EdgeInsets.zero,
      title: Text(l.voiceFuture, style: Theme.of(context).textTheme.bodyMedium),
      children: [
        for (final option in [
          (Icons.headphones_outlined, l.voiceEarbuds),
          (Icons.bluetooth, l.voiceRemote),
          (Icons.watch_outlined, l.voiceWatch),
          (Icons.front_hand_outlined, l.voiceCamera),
        ])
          ListTile(
            contentPadding: EdgeInsets.zero,
            enabled: false,
            leading: Icon(option.$1),
            title: Text(option.$2),
            subtitle: Text(l.voiceLater),
            dense: true,
          ),
      ],
    );
  }
}

class VoiceOptions extends StatelessWidget {
  const VoiceOptions({
    required this.input,
    required this.convention,
    required this.buttons,
    required this.onChange,
    required this.onSwitchToScreen,
    this.showAll = false,
    super.key,
  });
  final VoiceInput input;
  final ScoringConvention? convention;
  final List<int> buttons;
  final ValueChanged<VoiceInput> onChange;
  final VoidCallback onSwitchToScreen;
  final bool showAll;

  @override
  Widget build(BuildContext context) {
    final l = _labels(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            border: Border(left: BorderSide(color: scheme.primary, width: 3)),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  showAll ? l.voiceTitle : l.voiceIntro,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 6),
                _Examples(convention, buttons, all: showAll),
                const SizedBox(height: 6),
                Text(
                  showAll ? l.voiceUndoHint : l.voiceQuickHelp,
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                Text(l.voiceInput, style: theme.textTheme.labelMedium),
                DropdownButton<VoiceInput>(
                  key: const Key('voice-input'),
                  isExpanded: true,
                  value: input,
                  items: [
                    for (final mic in VoiceInput.values)
                      DropdownMenuItem(
                        value: mic,
                        child: Text(_device(l, mic)),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) onChange(v);
                  },
                ),
                const SizedBox(height: 6),
                OutlinedButton.icon(
                  key: const Key('voice-try'),
                  onPressed: () async {
                    final selected = await checkVoiceSetup(
                      context,
                      ScoreInput.voice(input),
                    );
                    if (!context.mounted || selected == null) return;
                    if (selected.mode == ScoreInputMode.screen) {
                      onSwitchToScreen();
                      return;
                    }
                    final mic = await showModalBottomSheet<VoiceInput>(
                      context: context,
                      isScrollControlled: true,
                      useSafeArea: true,
                      builder: (_) => _Trial(input, convention, buttons),
                    );
                    if (context.mounted && mic != null) onChange(mic);
                  },
                  icon: const Icon(Icons.graphic_eq),
                  label: Text(l.voiceTest),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(l.voiceHint, style: theme.textTheme.bodySmall),
        const SizedBox(height: 4),
        Text(
          '${l.voiceNotice} ${l.voiceStartingHint}',
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _Examples extends StatelessWidget {
  const _Examples(this.convention, this.buttons, {this.all = false});
  final ScoringConvention? convention;
  final List<int> buttons;
  final bool all;
  @override
  Widget build(BuildContext context) {
    final l = _labels(context);
    final basket =
        convention == ScoringConvention.onePerBasket ||
        convention == ScoringConvention.oneAndTwo;
    final options = <VoiceCommand>{
      if (basket) VoiceCommand.redBall else VoiceCommand.red2,
      if (convention == ScoringConvention.onePerBasket)
        VoiceCommand.blueBall
      else if (basket)
        VoiceCommand.blue2
      else
        VoiceCommand.blue3,
      ...VoiceCommand.values,
    }.where((c) => c.allowed(convention, buttons));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final cmd in all ? options : options.take(2))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text('“${cmd.phrase(l)}”'),
          ),
      ],
    );
  }
}

class _Trial extends StatefulWidget {
  const _Trial(this.input, this.convention, this.buttons);
  final VoiceInput input;
  final ScoringConvention? convention;
  final List<int> buttons;
  @override
  State<_Trial> createState() => _TrialState();
}

class _TrialState extends State<_Trial>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  late VoiceScoringController voice;
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_ready) _activate(widget.input);
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulse.stop();
    } else if (!_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    }
  }

  void _activate(VoiceInput input) {
    if (_ready) voice.dispose();
    voice = VoiceScoringController.trial(
      labels: _labels(context),
      convention: widget.convention,
      buttons: widget.buttons,
      input: input,
    );
    _ready = true;
    unawaited(voice.start());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_ready) return;
    if (state != AppLifecycleState.resumed) {
      voice.stop();
    } else if (ModalRoute.of(context)?.isCurrent == true) {
      unawaited(voice.start());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_ready) voice.dispose();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l = _labels(context);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l.voiceTest, style: theme.textTheme.titleLarge),
            Text(l.voiceTesting, style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            ListenableBuilder(
              listenable: voice,
              builder: (context, _) {
                final error = voice.issue;
                final heard = voice.trialResult == TrialResult.heard;
                final color = heard
                    ? const Color(0xff158553)
                    : voice.level > 0.06
                    ? theme.colorScheme.primary
                    : theme.colorScheme.outline;
                final message = error != null
                    ? _problem(l, error)
                    : voice.phase == VoicePhase.starting
                    ? l.voiceLoading
                    : switch (voice.trialResult) {
                        null => l.voiceReady,
                        TrialResult.unclear => l.voiceNoMatch,
                        TrialResult.illegal => l.voiceRules,
                        TrialResult.heard =>
                          '${l.voiceHeard} · ${voice.preview!.phrase(l)}',
                      };
                return Column(
                  children: [
                    if (error == null) ...[
                      AnimatedBuilder(
                        animation: _pulse,
                        builder: (context, _) => Container(
                          width: 112,
                          height: 112,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: color.withValues(alpha: 0.1),
                            border: Border.all(width: 2, color: color),
                            boxShadow: [
                              BoxShadow(
                                color: color.withValues(alpha: 0.09),
                                spreadRadius: _pulse.value * 9,
                              ),
                            ],
                          ),
                          child: Icon(
                            heard
                                ? Icons.check_rounded
                                : Icons.mic_none_rounded,
                            size: 46,
                            color: color,
                          ),
                        ),
                      ),
                      SizedBox(
                        height: 42,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (var i = -8; i <= 8; i++)
                              AnimatedContainer(
                                duration: const Duration(milliseconds: 95),
                                width: 3,
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 2,
                                ),
                                height:
                                    3 +
                                    voice.level *
                                        32 *
                                        (0.55 + 0.45 * math.cos(i * 2.4)),
                                decoration: BoxDecoration(
                                  color: color,
                                  borderRadius: BorderRadius.circular(3),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        message,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    if (voice.actual != null)
                      Text(
                        l.voiceActualMic(_device(l, voice.actual!)),
                        style: theme.textTheme.bodySmall,
                      ),
                    if (error != null)
                      TextButton(
                        onPressed: () => setState(() => _activate(voice.input)),
                        child: Text(l.voiceRetry),
                      ),
                  ],
                );
              },
            ),
            const SizedBox(height: 12),
            _Examples(widget.convention, widget.buttons),
            TextButton.icon(
              icon: const Icon(Icons.swap_horiz),
              onPressed: () => setState(
                () => _activate(
                  voice.input == VoiceInput.phone
                      ? VoiceInput.auto
                      : VoiceInput.phone,
                ),
              ),
              label: Text(
                voice.input == VoiceInput.phone
                    ? l.voicePreferHeadset
                    : l.voiceUsePhone,
              ),
            ),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () {
                  voice.stop();
                  Navigator.pop(context, voice.input);
                },
                child: Text(l.voiceClose),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<ScoreInput?> showVoiceSettings(
  BuildContext context, {
  required VoiceInput initial,
  required VoiceIssue? issue,
  required ScoringConvention? convention,
  required List<int> buttons,
  required bool enabled,
}) async {
  var input = initial;
  final l = _labels(context);
  return showModalBottomSheet<ScoreInput>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    builder: (sheet) => StatefulBuilder(
      builder: (context, update) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (issue != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    _problem(l, issue),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              VoiceOptions(
                input: input,
                convention: convention,
                buttons: buttons,
                showAll: true,
                onChange: (choice) => update(() => input = choice),
                onSwitchToScreen: () =>
                    Navigator.pop(context, const ScoreInput.screen()),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () async {
                  final result = await checkVoiceSetup(
                    context,
                    ScoreInput.voice(input),
                  );
                  if (context.mounted && result != null) {
                    Navigator.pop(context, result);
                  }
                },
                child: Text(l.voiceConfirm),
              ),
              if (enabled)
                TextButton(
                  onPressed: () =>
                      Navigator.pop(context, const ScoreInput.screen()),
                  child: Text(l.voiceSwitchScreen),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

class VoiceStatusButton extends StatelessWidget {
  const VoiceStatusButton({
    super.key,
    required this.voice,
    required this.onPressed,
  });
  final VoiceScoringController voice;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) {
    final l = _labels(context);
    return ListenableBuilder(
      listenable: voice,
      builder: (context, _) {
        final message = switch (voice.phase) {
          VoicePhase.starting => l.voiceLoading,
          VoicePhase.listening =>
            voice.actual == null ? l.voiceListening : _device(l, voice.actual!),
          VoicePhase.processing || VoicePhase.speaking => l.voiceSpeaking,
          VoicePhase.stopped => l.voiceStopped,
        };
        return TextButton.icon(
          key: const Key('voice-status'),
          onPressed: onPressed,
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.symmetric(horizontal: 6),
          ),
          icon: Icon(
            voice.active ? Icons.mic : Icons.mic_off_outlined,
            size: 18,
          ),
          label: Text(
            message,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
        );
      },
    );
  }
}

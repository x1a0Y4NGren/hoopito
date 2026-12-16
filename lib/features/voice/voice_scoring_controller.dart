import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hoopito/app/l10n/app_localizations.dart';
import 'package:hoopito/core/data/commands/match_command_service.dart';
import 'package:hoopito/core/domain/rules/scoring_convention.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';
import 'package:hoopito/features/scoring/scoring_controller.dart';
import 'package:hoopito/features/voice/score_input.dart';

enum VoicePhase { stopped, starting, listening, processing, speaking }

enum VoiceIssue { permission, speech, unavailable, route, unsupported }

enum TrialResult { heard, unclear, illegal }

/// The acoustic vocabulary is Mandarin even when the interface is in English.
enum VoiceCommand {
  red1(TeamSide.red, 1),
  red2(TeamSide.red, 2),
  red3(TeamSide.red, 3),
  blue1(TeamSide.blue, 1),
  blue2(TeamSide.blue, 2),
  blue3(TeamSide.blue, 3),
  redBall(TeamSide.red, 1),
  blueBall(TeamSide.blue, 1),
  report(null, 0),
  undo(null, 0);

  const VoiceCommand(this.side, this.points);
  final TeamSide? side;
  final int points;
  bool get basket => this == redBall || this == blueBall;
  String get announcement {
    final color = side == TeamSide.red ? '红方' : '蓝方';
    return '$color加${const ['', '一', '两', '三'][points]}分';
  }

  String phrase(AppLocalizations labels) => switch (this) {
    report => labels.voiceAsk,
    undo => labels.voiceUndo,
    redBall => labels.voiceBall,
    blueBall => '球豆，蓝方加一球',
    _ => '球豆，$announcement',
  };

  bool allowed(ScoringConvention? convention, List<int> buttons) {
    if (side == null) return true;
    if (basket &&
        (convention == null || convention == ScoringConvention.standard)) {
      return false;
    }
    return (convention?.scoreButtons ?? buttons).contains(points);
  }
}

VoiceIssue? _issue(Object? code) => switch (code) {
  null => null,
  'permission' => VoiceIssue.permission,
  'speech' => VoiceIssue.speech,
  'route' => VoiceIssue.route,
  _ => VoiceIssue.unavailable,
};

/// One foreground capture owner. An independent test instance has no write
/// capability. A session token fences callbacks across routes and mic changes.
class VoiceScoringController extends ChangeNotifier {
  VoiceScoringController.trial({
    required this.labels,
    required this.convention,
    required this.buttons,
    required this.input,
  }) : scoring = null,
       canAct = null,
       onCommit = null,
       onFailure = null,
       onExpired = null;

  VoiceScoringController.match({
    required this.labels,
    required ScoringController controller,
    required this.input,
    required this.canAct,
    required this.onCommit,
    required this.onFailure,
    required this.onExpired,
  }) : scoring = controller,
       convention = controller.state.ruleTemplate.scoringConvention,
       buttons = controller.scoringPolicy.scoreButtons;

  final AppLocalizations labels;
  final ScoringController? scoring;
  final ScoringConvention? convention;
  final List<int> buttons;
  final VoiceInput input;
  final bool Function()? canAct;
  final ValueChanged<bool>? onCommit;
  final ValueChanged<MatchCommandFailure>? onFailure;
  final VoidCallback? onExpired;

  static const _channel = MethodChannel('hoopito/voice_scoring');
  static int _serial = 0;
  static VoiceScoringController? _owner;

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static Future<Map<Object?, Object?>> _request(
    String method, [
    Object? arguments,
  ]) async {
    try {
      return await _channel.invokeMapMethod<Object?, Object?>(
            method,
            arguments,
          ) ??
          const {'error': 'unavailable'};
    } on PlatformException {
      return const {'error': 'unavailable'};
    } on MissingPluginException {
      return const {'error': 'unavailable'};
    }
  }

  static Future<VoiceIssue?> prepare(VoiceInput input) async {
    if (!supported) return VoiceIssue.unsupported;
    final status = await _request('prepare');
    final error = _issue(status['error']);
    if (error != null) return error;
    return input == VoiceInput.headset && status['headset'] != true
        ? VoiceIssue.route
        : null;
  }

  static Future<void> _send(String method, [int? session]) async {
    try {
      await _channel.invokeMethod<void>(method, {'session': ?session});
    } on PlatformException {
      // Stopping after the native activity was already paused is harmless.
    } on MissingPluginException {
      // The activity may already have detached.
    }
  }

  static Future<void> settings() => _send('settings');

  VoicePhase phase = VoicePhase.stopped;
  VoiceIssue? issue;
  VoiceInput? actual;
  TrialResult? trialResult;
  VoiceCommand? preview;
  double level = 0;
  int? _session;
  int _lastSignal = -1;
  bool _disposed = false;
  final _recent = <(TeamSide?, int, bool), Timer>{};
  Timer? _undoTimer;
  Timer? _previewTimer;
  String? _undoId;
  int _manualGeneration = 0;

  bool get active => _session != null;
  bool get busy =>
      phase == VoicePhase.processing || phase == VoicePhase.speaking;

  Future<void> start() async {
    if (_disposed || active || issue != null) return;
    _owner?.stop();
    _owner = this;
    final session = ++_serial;
    _session = session;
    _lastSignal = -1;
    _channel.setMethodCallHandler(_event);
    phase = VoicePhase.starting;
    notifyListeners();
    final result = await _request('start', {
      'session': session,
      'input': input.name,
      'test': scoring == null,
    });
    if (_session != session) return;
    final route = result['input'];
    final error = _issue(result['error']);
    if (error != null ||
        (route != 'phone' && route != 'headset') ||
        (input != VoiceInput.auto && route != input.name)) {
      issue = error ?? VoiceIssue.route;
      stop();
      return;
    }
    actual = route == 'phone' ? VoiceInput.phone : VoiceInput.headset;
    phase = VoicePhase.listening;
    notifyListeners();
  }

  void stop() {
    final session = _session;
    if (session == null) return;
    _session = null;
    if (_owner == this) {
      _owner = null;
      _channel.setMethodCallHandler(null);
    }
    _clearUndo();
    _clearPreview();
    phase = VoicePhase.stopped;
    level = 0;
    actual = null;
    unawaited(_send('stop', session));
    if (!_disposed) notifyListeners();
  }

  void _clearUndo() {
    _undoTimer?.cancel();
    _undoId = null;
  }

  void _clearPreview() {
    _previewTimer?.cancel();
    trialResult = null;
    preview = null;
  }

  void _expirePreview() {
    _previewTimer = Timer(const Duration(milliseconds: 1500), () {
      _clearPreview();
      notifyListeners();
    });
  }

  void manualAction() {
    _manualGeneration++;
    _clearUndo();
    if (active && !busy) unawaited(_send('reset', _session));
  }

  Future<void> _event(MethodCall call) async {
    final args = call.arguments;
    final session = _session;
    if (session == null || args is! Map || args['session'] != session) return;
    if (call.method == 'interrupted') {
      if (args['error'] != 'inactive') {
        issue = _issue(args['error']) ?? VoiceIssue.unavailable;
      }
      stop();
      return;
    }
    if (call.method == 'level' &&
        scoring == null &&
        phase == VoicePhase.listening) {
      level = ((args['level'] as num?) ?? 0).clamp(0, 1).toDouble();
      notifyListeners();
      return;
    }
    final id = args['id'];
    if (call.method != 'signal' || id is! int || id <= _lastSignal) return;
    _lastSignal = id;
    if (phase != VoicePhase.listening) return;
    final command = VoiceCommand.values
        .where((c) => c.name == args['command'])
        .firstOrNull;
    final legal = command?.allowed(convention, buttons) ?? false;
    if (scoring == null) {
      _clearPreview();
      level = 0;
      preview = command;
      trialResult = command == null
          ? TrialResult.unclear
          : legal
          ? TrialResult.heard
          : TrialResult.illegal;
      if (!legal) _expirePreview();
      notifyListeners();
    }
    if (command == null || !legal) return;
    final live = scoring;
    if (live != null &&
        (!live.canReceiveVoiceScore || canAct?.call() != true)) {
      return;
    }
    // "一球" and "一分" are the same scoring action under basket rules.
    final key = (command.side, command.points, command == VoiceCommand.undo);
    if (live != null && _recent.containsKey(key)) return;
    phase = VoicePhase.processing;
    notifyListeners();
    final generation = _manualGeneration;
    try {
      String? eventId;
      final String phrase;
      if (live == null) {
        phrase = switch (command) {
          VoiceCommand.report => labels.voicePracticeReport,
          VoiceCommand.undo => labels.voicePracticeUndo,
          _ => command.announcement,
        };
      } else {
        if (command == VoiceCommand.undo) {
          final expected = _undoId;
          _clearUndo();
          if (expected == null ||
              !await live.undoVoiceScoreCommitted(expectedEventId: expected)) {
            if (_session == session) onExpired?.call();
            return;
          }
        } else if (command.side != null) {
          eventId = await live.recordVoiceScoreCommitted(
            side: command.side!,
            points: command.points,
          );
          if (eventId == null) return;
          _clearUndo();
        }
        if (_session != session || generation != _manualGeneration) return;
        _recent[key] = Timer(
          const Duration(seconds: 2),
          () => _recent.remove(key),
        );
        if (command != VoiceCommand.report) {
          onCommit?.call(live.scoringPolicy.isStandard && command.points == 1);
        }
        final score = live.state.score;
        final report = labels.voiceSpokenReport(
          score.redScore,
          score.blueScore,
        );
        phrase = switch (command) {
          VoiceCommand.report => report,
          VoiceCommand.undo => '${labels.voiceSpokenUndo}$report',
          _ => '${command.announcement}。$report',
        };
      }
      phase = VoicePhase.speaking;
      notifyListeners();
      final played = await _channel.invokeMethod<bool>('speak', {
        'session': session,
        'text': phrase,
      });
      if (_session != session) return;
      if (played != true) {
        issue = VoiceIssue.speech;
        stop();
      } else if (eventId != null && generation == _manualGeneration) {
        _undoId = eventId;
        _undoTimer = Timer(const Duration(seconds: 10), _clearUndo);
      }
    } on MatchCommandFailure catch (failure) {
      if (_session == session) onFailure?.call(failure);
    } on PlatformException {
      if (_session == session) {
        issue = VoiceIssue.unavailable;
        stop();
      }
    } finally {
      if (_session == session) {
        phase = VoicePhase.listening;
        if (scoring == null) _expirePreview();
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    stop();
    for (final timer in _recent.values) {
      timer.cancel();
    }
    super.dispose();
  }
}

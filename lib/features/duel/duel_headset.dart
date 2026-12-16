import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';

import 'duel_session.dart';

enum SharedCalibrationStage { discovering, binding, swipe }

enum SharedSignalIssue { filtered, mediaController, volume, system, held }

typedef SharedGestureBinding = ({TeamSide recipient, int points});

class DuelHeadset extends ChangeNotifier {
  DuelHeadset({
    required this.score,
    this.sharedPair = false,
    this.sharedScore,
  }) {
    _channel.setMethodCallHandler(_onEvent);
  }

  static const _channel = MethodChannel(
    'io.github.x1a0y4ngren.hooptrace/duel_headset',
  );
  static const _sampleWindow = Duration(milliseconds: 400);
  static const _sharedFeedbackDuration = Duration(milliseconds: 500);
  static const _individualPrompts = [1, 2, 3, 3, 1, 2];
  static const maxSharedGestures = 6;

  final ValueChanged<int> score;
  final bool sharedPair;
  final void Function(TeamSide recipient, int points)? sharedScore;
  final _individualKeysByPoints = <int, int>{};
  final _sharedDetectedKeys = <int>[];
  final _sharedBindings = <int, SharedGestureBinding>{};
  SharedCalibrationStage? _sharedCalibrationStage;
  int? _sharedCandidateKey;
  int? _sharedSamplingKey;
  int? _sharedDuplicateKey;
  int? _sharedMismatchKey;
  ({int key, SharedSignalIssue issue})? _sharedUnavailableSignal;
  int? _sharedPreviewKey;
  Timer? _expired;
  Timer? _settle;
  Timer? _sharedAdvance;
  bool _sharedSampleRejected = false;
  TeamSide? _sharedSwipeSide;
  int? _sharedSwipeBaseline;
  bool _sharedSwipeTainted = false;
  bool _sharedSwipeChecking = false;
  Timer? _sharedSwipeGuard;
  bool _sharedSwipeFailed = false;
  bool _disposed = false;
  bool _visible = true;
  bool _diagnostic = false;
  bool _captureRequested = false;
  int _generation = 0;
  int? step;
  bool supported = false;
  bool headphone = false;
  bool voiceReady = false;
  bool diagnostics = false;
  bool enabled = false;
  bool failed = false;
  bool diagnosticPassed = false;
  String _language = 'zh';
  int? get expectedGesture => step == null ? null : _individualPrompts[step!];
  bool get sharedCalibrationActive =>
      sharedPair && _captureRequested && !enabled;
  SharedCalibrationStage? get sharedCalibrationStage => _sharedCalibrationStage;
  int? get sharedCandidateKey => _sharedCandidateKey;
  List<int> get sharedDetectedKeys => List.unmodifiable(_sharedDetectedKeys);
  int? get sharedDuplicateKey => _sharedDuplicateKey;
  int? get sharedMismatchKey => _sharedMismatchKey;
  int? get sharedUnavailableSignalKey => _sharedUnavailableSignal?.key;
  SharedSignalIssue? get sharedUnavailableSignalIssue =>
      _sharedUnavailableSignal?.issue;
  int? get sharedPreviewKey => _sharedPreviewKey;
  Map<int, SharedGestureBinding> get sharedBindings =>
      Map.unmodifiable(_sharedBindings);
  bool get canStartSharedSwipe =>
      _sharedCalibrationStage == SharedCalibrationStage.binding &&
      _sharedBindings.length == _sharedDetectedKeys.length;
  bool get sharedSignalAccepted => _sharedAdvance != null;
  bool get sharedSampleRejected => _sharedSampleRejected;
  TeamSide? get sharedSwipeSide =>
      _sharedSwipeBaseline == null ? null : _sharedSwipeSide;
  bool get sharedSwipeChecking => _sharedSwipeChecking;
  bool get sharedSwipeFailed => _sharedSwipeFailed;

  Future<void> setVisible(bool visible) async {
    if (_disposed) return;
    _visible = visible;
    if (!visible) await stop();
    if (_disposed || _visible != visible) return;
    await _invoke<void>('keepScreenOn', {'enabled': visible});
  }

  Future<void> refresh(String language) async {
    _language = language;
    final status = await _invoke<Map<Object?, Object?>>('status', {
      'language': language,
    });
    if (!_disposed && status != null) _applyStatus(status);
  }

  Future<void> hearTest() => announce((side: null, points: -1));

  Future<void> announce(DuelAnnouncement value) async {
    if (!_visible || !headphone) return;
    await _invoke<void>('announce', {
      'language': _language,
      'side': value.side?.name,
      'points': value.points,
    });
  }

  bool _canCalibrate(bool diagnostic) =>
      !_disposed &&
      _visible &&
      headphone &&
      voiceReady &&
      (diagnostic
          ? diagnostics
          : supported && (!sharedPair || sharedScore != null));

  Future<void> calibrate({required bool diagnostic}) async {
    if (!_canCalibrate(diagnostic) || sharedCalibrationActive) return;
    _clear();
    final generation = ++_generation;
    _diagnostic = diagnostic;
    _captureRequested = true;
    failed = false;
    diagnosticPassed = false;
    _sharedSwipeFailed = false;
    final capture = _invoke<bool>('capture', {
      'enabled': true,
      'diagnostic': diagnostic,
      'sharedPair': sharedPair,
    });
    if (sharedPair) notifyListeners();
    final captured = await capture;
    if (_disposed || generation != _generation) return;
    if (captured != true) {
      _fail();
      return;
    }
    if (sharedPair) {
      _sharedCalibrationStage = SharedCalibrationStage.discovering;
      notifyListeners();
    } else {
      _beginIndividualStep(0);
    }
  }

  void _beginIndividualStep(int next) {
    _expired?.cancel();
    step = next;
    _expired = Timer(const Duration(seconds: 5), _fail);
    notifyListeners();
  }

  void _acceptIndividualKey(int key) {
    if (step == null) {
      if (!enabled) return;
      for (final entry in _individualKeysByPoints.entries) {
        if (entry.value != key) continue;
        score(entry.key);
        return;
      }
      return;
    }
    if (_settle != null) {
      _fail();
      return;
    }
    _settle = Timer(_sampleWindow, () {
      _settle = null;
      final points = expectedGesture!;
      if ((_individualKeysByPoints[points] ?? key) != key ||
          _individualKeysByPoints.entries.any(
            (entry) => entry.key != points && entry.value == key,
          )) {
        _fail();
        return;
      }
      _individualKeysByPoints[points] = key;
      final next = step! + 1;
      if (next < _individualPrompts.length) {
        _beginIndividualStep(next);
      } else {
        _completeCalibration();
      }
    });
  }

  void _acceptSharedKey(int key) {
    switch (_sharedCalibrationStage) {
      case SharedCalibrationStage.discovering:
        _discoverSharedKey(key);
      case SharedCalibrationStage.binding:
        final preview = _sharedDetectedKeys.contains(key) ? key : null;
        if (_sharedPreviewKey != preview) {
          _sharedPreviewKey = preview;
          notifyListeners();
        }
      case SharedCalibrationStage.swipe:
        if (_sharedBindings.containsKey(key)) _sharedSwipeTainted = true;
      case null:
        final binding = enabled ? _sharedBindings[key] : null;
        if (binding != null) {
          sharedScore?.call(binding.recipient, binding.points);
        }
    }
  }

  void _discoverSharedKey(int key) {
    if (_sharedDetectedKeys.length == maxSharedGestures) return;
    if (_settle != null || sharedSignalAccepted) {
      // A burst cannot supply either sample. Wait for a quiet interval.
      _waitForSharedQuiet();
      _rejectSharedSample();
      return;
    }
    _sharedSamplingKey = key;
    _settle = Timer(_sampleWindow, () {
      _settle = null;
      if (_sharedDetectedKeys.contains(key)) {
        _sharedSamplingKey = null;
        _sharedDuplicateKey = key;
        notifyListeners();
        return;
      }
      final candidate = _sharedCandidateKey;
      if (candidate != null && candidate != key) {
        _sharedSamplingKey = null;
        _sharedMismatchKey = key;
        notifyListeners();
        return;
      }
      _sharedUnavailableSignal = null;
      _sharedAdvance = Timer(_sharedFeedbackDuration, () {
        _sharedAdvance = null;
        _sharedSamplingKey = null;
        _sharedUnavailableSignal = null;
        if (candidate == null) {
          _sharedCandidateKey = key;
        } else {
          _sharedDetectedKeys.add(key);
          _sharedCandidateKey = null;
        }
        notifyListeners();
      });
      notifyListeners();
    });
    if (_sharedSampleRejected ||
        _sharedDuplicateKey != null ||
        _sharedMismatchKey != null ||
        _sharedUnavailableSignal != null) {
      _sharedSampleRejected = false;
      _sharedDuplicateKey = null;
      _sharedMismatchKey = null;
      _sharedUnavailableSignal = null;
      notifyListeners();
    }
  }

  void _waitForSharedQuiet() {
    _cancelSampleTimers();
    _settle = Timer(_sampleWindow, () => _settle = null);
  }

  void _rejectSharedSample() {
    if (_sharedSampleRejected) return;
    _sharedSampleRejected = true;
    notifyListeners();
  }

  void discardSharedCandidate() {
    if (_sharedCalibrationStage != SharedCalibrationStage.discovering) return;
    _clearSharedDiscoveryAttempt();
    notifyListeners();
  }

  void finishSharedDiscovery() {
    if (_sharedCalibrationStage != SharedCalibrationStage.discovering ||
        _sharedDetectedKeys.isEmpty) {
      return;
    }
    _clearSharedDiscoveryAttempt();
    _sharedCalibrationStage = SharedCalibrationStage.binding;
    notifyListeners();
  }

  void setSharedBinding(int key, SharedGestureBinding? binding) {
    if (_sharedCalibrationStage != SharedCalibrationStage.binding ||
        !_sharedDetectedKeys.contains(key)) {
      return;
    }
    if (binding == null) {
      _sharedBindings.remove(key);
    } else {
      if (binding.points < 1 || binding.points > 3) return;
      _sharedBindings[key] = binding;
    }
    notifyListeners();
  }

  Future<void> startSharedSwipe() async {
    if (!canStartSharedSwipe) return;
    _sharedPreviewKey = null;
    _sharedCalibrationStage = SharedCalibrationStage.swipe;
    await _prepareSharedSwipe(TeamSide.red);
  }

  Future<void> _prepareSharedSwipe(TeamSide side) async {
    final generation = _generation;
    _sharedSwipeSide = side;
    _sharedSwipeBaseline = null;
    _sharedSwipeTainted = false;
    notifyListeners();
    final baseline = await _invoke<int>('sharedVolumeLevel', {});
    if (_disposed || generation != _generation) return;
    if (baseline == null) {
      await failSharedCalibration();
      return;
    }
    _sharedSwipeBaseline = baseline;
    notifyListeners();
  }

  Future<void> confirmSharedSwipe({required bool unchanged}) async {
    final side = sharedSwipeSide;
    if (side == null || _sharedSwipeChecking) return;
    if (!unchanged) {
      await failSharedCalibration();
      return;
    }

    final generation = _generation;
    _sharedSwipeChecking = true;
    notifyListeners();
    final level = await _invoke<int>('sharedVolumeLevel', {});
    if (_disposed || generation != _generation) return;
    if (level != _sharedSwipeBaseline || _sharedSwipeTainted) {
      await failSharedCalibration();
      return;
    }

    if (side == TeamSide.red) {
      _sharedSwipeChecking = false;
      await _prepareSharedSwipe(TeamSide.blue);
      return;
    }
    _sharedSwipeGuard = Timer(_sampleWindow, () {
      _sharedSwipeGuard = null;
      unawaited(_finishSharedSwipe(generation));
    });
  }

  Future<void> _finishSharedSwipe(int generation) async {
    final level = await _invoke<int>('sharedVolumeLevel', {});
    if (_disposed || generation != _generation) return;
    if (level != _sharedSwipeBaseline || _sharedSwipeTainted) {
      await failSharedCalibration();
      return;
    }
    _clearSharedSwipe();
    _completeCalibration();
  }

  Future<void> failSharedCalibration() async {
    if (!sharedCalibrationActive) return;
    _sharedSwipeFailed = _sharedSwipeSide != null;
    failed = true;
    await stop();
  }

  void _completeCalibration() {
    _expired?.cancel();
    step = null;
    _sharedCalibrationStage = null;
    enabled = !_diagnostic;
    diagnosticPassed = _diagnostic;
    if (_diagnostic) {
      _captureRequested = false;
      _clear();
      unawaited(_invoke<void>('capture', {'enabled': false}));
    }
    notifyListeners();
  }

  Future<void> _onEvent(MethodCall call) async {
    if (_disposed) return;
    switch (call.method) {
      case 'mediaKey':
        final key = call.arguments;
        if (!_visible || key is! int) return;
        if (sharedPair) {
          _acceptSharedKey(key);
        } else {
          _acceptIndividualKey(key);
        }
      case 'diagnosticSignal':
        final signal = call.arguments;
        if (signal case {
          'key': final int key,
          'bindable': false,
        } when _sharedCalibrationStage == SharedCalibrationStage.discovering) {
          final issue = switch (signal['reason']) {
            'mediaController' => SharedSignalIssue.mediaController,
            'volume' => SharedSignalIssue.volume,
            'system' => SharedSignalIssue.system,
            'held' => SharedSignalIssue.held,
            _ => SharedSignalIssue.filtered,
          };
          final gestureKey = signal['gestureKey'];
          if (issue == SharedSignalIssue.held &&
              gestureKey is int &&
              gestureKey == _sharedSamplingKey) {
            _waitForSharedQuiet();
            _sharedSampleRejected = true;
          }
          _sharedUnavailableSignal = (key: key, issue: issue);
          notifyListeners();
        }
      case 'interrupted':
        if (_captureRequested) _fail();
      case 'statusChanged':
        final status = call.arguments;
        if (status is Map) _applyStatus(status);
    }
  }

  void _applyStatus(Map<Object?, Object?> status) {
    supported =
        status[sharedPair ? 'sharedPairSupported' : 'supported'] == true;
    headphone = status['headphone'] == true;
    voiceReady = status['voiceReady'] == true;
    diagnostics = status['diagnostics'] == true;
    if (_captureRequested && !_canCalibrate(_diagnostic)) {
      _fail();
      return;
    }
    notifyListeners();
  }

  void _fail() {
    failed = true;
    unawaited(stop());
  }

  Future<void> stop() async {
    _generation++;
    _captureRequested = false;
    _clear();
    final release = _invoke<void>('capture', {'enabled': false});
    if (!_disposed) notifyListeners();
    await release;
  }

  void _clear() {
    _expired?.cancel();
    _clearSharedDiscoveryAttempt();
    _clearSharedSwipe();
    _individualKeysByPoints.clear();
    _sharedDetectedKeys.clear();
    _sharedBindings.clear();
    _sharedCalibrationStage = null;
    _sharedPreviewKey = null;
    enabled = false;
    step = null;
  }

  void _cancelSampleTimers() {
    _settle?.cancel();
    _settle = null;
    _sharedAdvance?.cancel();
    _sharedAdvance = null;
    _sharedSamplingKey = null;
  }

  void _clearSharedDiscoveryAttempt() {
    _cancelSampleTimers();
    _sharedCandidateKey = null;
    _sharedDuplicateKey = null;
    _sharedMismatchKey = null;
    _sharedUnavailableSignal = null;
    _sharedSampleRejected = false;
  }

  void _clearSharedSwipe() {
    _sharedSwipeGuard?.cancel();
    _sharedSwipeGuard = null;
    _sharedSwipeSide = null;
    _sharedSwipeBaseline = null;
    _sharedSwipeTainted = false;
    _sharedSwipeChecking = false;
  }

  Future<T?> _invoke<T>(String method, Map<String, Object?> args) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _channel.setMethodCallHandler(null);
    _clear();
    unawaited(_invoke<void>('keepScreenOn', {'enabled': false}));
    unawaited(_invoke<void>('capture', {'enabled': false}));
    super.dispose();
  }
}

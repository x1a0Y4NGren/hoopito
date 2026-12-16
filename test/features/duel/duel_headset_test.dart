import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';
import 'package:hoopito/features/duel/duel_headset.dart';

const _channel = MethodChannel('io.github.x1a0y4ngren.hooptrace/duel_headset');
const _codec = StandardMethodCodec();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<void> event(String name, [Object? args]) async {
    await messenger.handlePlatformMessage(
      _channel.name,
      _codec.encodeMethodCall(MethodCall(name, args)),
      (_) {},
    );
  }

  for (final diagnostic in [false, true]) {
    testWidgets('calibration only arms a verified headset ($diagnostic)', (
      tester,
    ) async {
      final actions = <int>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'status') {
          return {
            'supported': !diagnostic,
            'diagnostics': true,
            'headphone': true,
            'voiceReady': true,
          };
        }
        if (call.method == 'capture' && call.arguments['enabled'] == true) {
          return true;
        }
        return null;
      });
      final headset = DuelHeadset(score: actions.add);
      addTearDown(headset.dispose);
      await headset.refresh('en');
      await headset.calibrate(diagnostic: diagnostic);
      for (final key in [85, 87, 88, 88, 85, 87]) {
        await event('mediaKey', key);
        await tester.pump(const Duration(milliseconds: 410));
        expect(actions, isEmpty);
      }
      expect(headset.enabled, !diagnostic);
      expect(headset.diagnosticPassed, diagnostic);
      await event('mediaKey', 87);
      expect(actions, diagnostic ? isEmpty : [2]);

      await event('interrupted', 'audioFocus');
      expect(headset.enabled, false);
      await event('mediaKey', 87);
      expect(actions, diagnostic ? isEmpty : [2]);
    });
  }

  const sharedKeys = {
    79: (recipient: TeamSide.blue, points: 2),
    85: (recipient: TeamSide.red, points: 3),
    90: (recipient: TeamSide.red, points: 1),
    87: (recipient: TeamSide.blue, points: 1),
    89: (recipient: TeamSide.blue, points: 3),
    88: (recipient: TeamSide.red, points: 3),
  };
  const validSharedStatus = {
    'supported': false,
    'sharedPairSupported': true,
    'diagnostics': true,
    'headphone': true,
    'voiceReady': true,
  };

  ({
    DuelHeadset headset,
    List<(TeamSide, int)> actions,
    List<Map<Object?, Object?>> captureCalls,
    List<String> volumeCalls,
  })
  sharedFixture({
    Map<String, bool> status = validSharedStatus,
    Future<bool> Function()? enableCapture,
    FutureOr<int?> Function()? volumeLevel,
  }) {
    final actions = <(TeamSide, int)>[];
    final captureCalls = <Map<Object?, Object?>>[];
    final volumeCalls = <String>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'status') return status;
      if (call.method == 'sharedVolumeLevel') {
        volumeCalls.add(call.method);
        return volumeLevel == null ? 5 : await volumeLevel();
      }
      if (call.method == 'capture') {
        final args = call.arguments as Map<Object?, Object?>;
        captureCalls.add(args);
        if (args['enabled'] == true) {
          return enableCapture == null ? true : await enableCapture();
        }
      }
      return null;
    });
    final headset = DuelHeadset(
      score: (_) => fail('Shared-pair input must identify the player'),
      sharedPair: true,
      sharedScore: (side, points) => actions.add((side, points)),
    );
    addTearDown(headset.dispose);
    return (
      headset: headset,
      actions: actions,
      captureCalls: captureCalls,
      volumeCalls: volumeCalls,
    );
  }

  Future<void> submitIsolatedSample(
    WidgetTester tester,
    DuelHeadset headset,
    int key,
  ) async {
    await event('mediaKey', key);
    await tester.pump(const Duration(milliseconds: 400));
    expect(headset.sharedSignalAccepted, isTrue);
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> detectGesture(
    WidgetTester tester,
    DuelHeadset headset,
    int key,
  ) async {
    await submitIsolatedSample(tester, headset, key);
    expect(headset.sharedCandidateKey, key);
    expect(headset.sharedDetectedKeys, isNot(contains(key)));
    await submitIsolatedSample(tester, headset, key);
    expect(headset.sharedCandidateKey, isNull);
    expect(headset.sharedDetectedKeys.last, key);
  }

  Future<void> startSwipeWithOneBinding(
    WidgetTester tester,
    DuelHeadset headset,
  ) async {
    await detectGesture(tester, headset, 85);
    headset.finishSharedDiscovery();
    headset.setSharedBinding(85, sharedKeys[85]);
    await headset.startSharedSwipe();
  }

  for (final diagnostic in [false, true]) {
    testWidgets(
      'shared pair discovers, binds, and checks swipes ($diagnostic)',
      (tester) async {
        final volumes = [5, 5, 6, 6, 6];
        var volumeRead = 0;
        final fixture = sharedFixture(
          status: {...validSharedStatus, 'sharedPairSupported': !diagnostic},
          volumeLevel: () => volumes[volumeRead++],
        );
        final headset = fixture.headset;
        await headset.refresh('en');
        await headset.calibrate(diagnostic: diagnostic);

        expect(fixture.captureCalls.single, {
          'enabled': true,
          'diagnostic': diagnostic,
          'sharedPair': true,
        });
        expect(headset.sharedCalibrationActive, isTrue);
        expect(
          headset.sharedCalibrationStage,
          SharedCalibrationStage.discovering,
        );
        headset.finishSharedDiscovery();
        expect(
          headset.sharedCalibrationStage,
          SharedCalibrationStage.discovering,
        );
        final keys = diagnostic ? [79] : sharedKeys.keys;
        for (final key in keys) {
          await detectGesture(tester, headset, key);
        }
        expect(headset.sharedDetectedKeys, orderedEquals(keys));
        if (!diagnostic) {
          await event('mediaKey', 86);
          await tester.pump(const Duration(milliseconds: 900));
          expect(headset.sharedDetectedKeys, hasLength(6));
          expect(headset.sharedCandidateKey, isNull);
        }
        expect(fixture.actions, isEmpty);
        headset.finishSharedDiscovery();
        expect(headset.sharedCalibrationStage, SharedCalibrationStage.binding);
        expect(headset.canStartSharedSwipe, isFalse);
        await headset.startSharedSwipe();
        expect(fixture.volumeCalls, isEmpty);

        headset.setSharedBinding(20, sharedKeys[85]);
        headset.setSharedBinding(79, (recipient: TeamSide.red, points: 4));
        expect(headset.sharedBindings, isEmpty);
        for (final key in keys) {
          headset.setSharedBinding(key, sharedKeys[key]);
        }
        expect(headset.canStartSharedSwipe, isTrue);
        headset.setSharedBinding(79, null);
        expect(headset.canStartSharedSwipe, isFalse);
        headset.setSharedBinding(79, sharedKeys[79]);
        await event('mediaKey', 79);
        expect(headset.sharedPreviewKey, 79);
        expect(fixture.actions, isEmpty);
        await event('mediaKey', 20);
        expect(headset.sharedPreviewKey, isNull);

        await headset.startSharedSwipe();
        expect(headset.sharedCalibrationStage, SharedCalibrationStage.swipe);
        expect(headset.enabled, isFalse);
        expect(headset.diagnosticPassed, isFalse);
        expect(headset.sharedSwipeSide, TeamSide.red);
        expect(fixture.volumeCalls, hasLength(1));

        await headset.confirmSharedSwipe(unchanged: true);
        expect(headset.sharedSwipeSide, TeamSide.blue);
        expect(fixture.volumeCalls, hasLength(3));
        await headset.confirmSharedSwipe(unchanged: true);
        expect(fixture.volumeCalls, hasLength(4));
        expect(headset.sharedSwipeChecking, isTrue);
        expect(headset.enabled, isFalse);
        await tester.pump(const Duration(milliseconds: 400));
        expect(fixture.volumeCalls, hasLength(5));
        expect(headset.sharedCalibrationActive, isFalse);
        expect(headset.sharedCalibrationStage, isNull);
        expect(headset.enabled, !diagnostic);
        expect(headset.diagnosticPassed, diagnostic);
        await event('mediaKey', 79);
        await event('mediaKey', 20);
        await event('mediaKey', 88);
        expect(
          fixture.actions,
          diagnostic ? isEmpty : [(TeamSide.blue, 2), (TeamSide.red, 3)],
        );
      },
    );
  }

  testWidgets('a two-phone profile cannot arm shared-pair scoring', (
    tester,
  ) async {
    final fixture = sharedFixture(
      status: {
        ...validSharedStatus,
        'supported': true,
        'sharedPairSupported': false,
      },
    );
    await fixture.headset.refresh('en');
    await fixture.headset.calibrate(diagnostic: false);

    expect(fixture.captureCalls, isEmpty);
    expect(fixture.headset.enabled, isFalse);
  });

  testWidgets('shared discovery waits indefinitely for the matching signal', (
    tester,
  ) async {
    final fixture = sharedFixture();
    final headset = fixture.headset;
    await headset.refresh('en');
    await headset.calibrate(diagnostic: false);

    await tester.pump(const Duration(minutes: 1));
    expect(headset.sharedCandidateKey, isNull);
    expect(headset.sharedSignalAccepted, isFalse);
    await submitIsolatedSample(tester, headset, 85);
    expect(headset.sharedCandidateKey, 85);
    await tester.pump(const Duration(minutes: 1));
    expect(headset.sharedCandidateKey, 85);
    expect(headset.sharedDetectedKeys, isEmpty);

    await event('mediaKey', 87);
    await tester.pump(const Duration(milliseconds: 900));
    expect(headset.sharedCandidateKey, 85);
    expect(headset.sharedMismatchKey, 87);
    await submitIsolatedSample(tester, headset, 85);
    expect(headset.sharedMismatchKey, isNull);
    expect(headset.sharedDetectedKeys, [85]);
    expect(headset.sharedCandidateKey, isNull);
    expect(fixture.actions, isEmpty);
  });

  testWidgets('discarding a mismatched candidate allows a different gesture', (
    tester,
  ) async {
    final fixture = sharedFixture();
    final headset = fixture.headset;
    await headset.refresh('en');
    await headset.calibrate(diagnostic: false);

    await submitIsolatedSample(tester, headset, 85);
    await event('mediaKey', 88);
    await tester.pump(const Duration(milliseconds: 400));
    expect(headset.sharedMismatchKey, 88);
    expect(headset.sharedCandidateKey, 85);

    headset.discardSharedCandidate();
    expect(headset.sharedMismatchKey, isNull);
    await detectGesture(tester, headset, 88);
    expect(headset.sharedDetectedKeys, [88]);
    expect(fixture.actions, isEmpty);
  });

  testWidgets('a late burst cancels a tentative matching sample', (
    tester,
  ) async {
    final fixture = sharedFixture();
    final headset = fixture.headset;
    await headset.refresh('en');
    await headset.calibrate(diagnostic: false);

    await submitIsolatedSample(tester, headset, 90);
    await event('mediaKey', 90);
    await tester.pump(const Duration(milliseconds: 450));
    expect(headset.sharedDetectedKeys, isEmpty);
    expect(headset.sharedSignalAccepted, isTrue);
    await event('mediaKey', 90);
    expect(headset.sharedSignalAccepted, isFalse);
    expect(headset.sharedSampleRejected, isTrue);

    await tester.pump(const Duration(milliseconds: 300));
    await event('mediaKey', 90);
    await tester.pump(const Duration(milliseconds: 400));
    expect(headset.sharedDetectedKeys, isEmpty);
    expect(headset.sharedCandidateKey, 90);
    expect(headset.sharedSignalAccepted, isFalse);
    expect(headset.sharedSampleRejected, isTrue);

    await submitIsolatedSample(tester, headset, 90);
    expect(headset.sharedDetectedKeys, [90]);
    expect(headset.sharedSampleRejected, isFalse);
    expect(fixture.captureCalls.single['enabled'], isTrue);
    expect(fixture.actions, isEmpty);
  });

  testWidgets('discovery can identify duplicates and discard a first sample', (
    tester,
  ) async {
    final fixture = sharedFixture();
    final headset = fixture.headset;
    await headset.refresh('en');
    await headset.calibrate(diagnostic: false);
    await detectGesture(tester, headset, 85);
    await event('mediaKey', 85);
    await tester.pump(const Duration(milliseconds: 900));
    expect(headset.sharedDuplicateKey, 85);
    expect(headset.sharedDetectedKeys, [85]);
    expect(headset.sharedCandidateKey, isNull);

    await submitIsolatedSample(tester, headset, 90);
    expect(headset.sharedDuplicateKey, isNull);
    headset.discardSharedCandidate();
    expect(headset.sharedCandidateKey, isNull);
    await detectGesture(tester, headset, 89);
    expect(headset.sharedDetectedKeys, [85, 89]);

    await headset.failSharedCalibration();
    expect(headset.failed, isTrue);
    expect(headset.sharedCalibrationActive, isFalse);
    expect(headset.sharedDetectedKeys, isEmpty);
    expect(fixture.captureCalls.last['enabled'], isFalse);
    expect(fixture.actions, isEmpty);
  });

  testWidgets('unavailable diagnostics never enter calibration or scoring', (
    tester,
  ) async {
    final fixture = sharedFixture();
    final headset = fixture.headset;
    await headset.refresh('en');
    await headset.calibrate(diagnostic: false);
    await submitIsolatedSample(tester, headset, 85);
    await event('diagnosticSignal', {'key': 24, 'bindable': false});
    await event('diagnosticSignal', {'key': 85, 'bindable': true});
    await tester.pump(const Duration(milliseconds: 900));
    expect(headset.sharedUnavailableSignalKey, 24);
    expect(headset.sharedUnavailableSignalIssue, SharedSignalIssue.filtered);
    expect(headset.sharedCandidateKey, 85);
    expect(headset.sharedDetectedKeys, isEmpty);
    await submitIsolatedSample(tester, headset, 85);
    expect(headset.sharedUnavailableSignalKey, isNull);
    expect(headset.sharedUnavailableSignalIssue, isNull);
    expect(headset.sharedDetectedKeys, [85]);
    expect(fixture.actions, isEmpty);
  });

  testWidgets('diagnostic reasons are informational without a matching hold', (
    tester,
  ) async {
    final fixture = sharedFixture();
    final headset = fixture.headset;
    await headset.refresh('en');
    await headset.calibrate(diagnostic: false);
    await event('mediaKey', 88);

    for (final (reason, issue) in [
      ('mediaController', SharedSignalIssue.mediaController),
      ('volume', SharedSignalIssue.volume),
      ('system', SharedSignalIssue.system),
      ('held', SharedSignalIssue.held),
      ('futureReason', SharedSignalIssue.filtered),
    ]) {
      await event('diagnosticSignal', {
        'key': 79,
        'bindable': false,
        'reason': reason,
        'gestureKey': 79,
      });
      expect(headset.sharedUnavailableSignalIssue, issue);
    }
    await tester.pump(const Duration(milliseconds: 900));
    expect(headset.sharedCandidateKey, 88);
    expect(headset.sharedDetectedKeys, isEmpty);
    expect(fixture.actions, isEmpty);
  });

  for (final delay in [250, 450]) {
    testWidgets('a matching hold cancels a tentative sample at ${delay}ms', (
      tester,
    ) async {
      final fixture = sharedFixture();
      final headset = fixture.headset;
      await headset.refresh('en');
      await headset.calibrate(diagnostic: false);
      await detectGesture(tester, headset, 85);
      await submitIsolatedSample(tester, headset, 88);

      await event('mediaKey', 88);
      await tester.pump(Duration(milliseconds: delay));
      expect(headset.sharedSignalAccepted, delay > 400);
      await event('diagnosticSignal', {
        'key': 88,
        'bindable': false,
        'reason': 'held',
        'gestureKey': 88,
      });
      expect(headset.sharedUnavailableSignalIssue, SharedSignalIssue.held);
      expect(headset.sharedSignalAccepted, isFalse);

      // A further signal inside the quiet window cannot start a new sample.
      await tester.pump(const Duration(milliseconds: 200));
      await event('mediaKey', 88);
      await tester.pump(const Duration(milliseconds: 900));
      expect(headset.sharedCandidateKey, 88);
      expect(headset.sharedDetectedKeys, [85]);
      await submitIsolatedSample(tester, headset, 88);
      expect(headset.sharedDetectedKeys, [85, 88]);
      expect(headset.sharedUnavailableSignalIssue, isNull);
      expect(fixture.actions, isEmpty);
    });
  }

  for (final failure in ['reported', 'changed', 'unreadable', 'scoring key']) {
    testWidgets('shared swipe fails safely for $failure', (tester) async {
      var volumeReads = 0;
      final fixture = sharedFixture(
        volumeLevel: () {
          if (++volumeReads == 1) return 5;
          if (failure == 'unreadable') return null;
          return failure == 'changed' ? 6 : 5;
        },
      );
      final headset = fixture.headset;
      await headset.refresh('en');
      await headset.calibrate(diagnostic: failure == 'scoring key');
      await startSwipeWithOneBinding(tester, headset);
      expect(headset.sharedSwipeSide, TeamSide.red);
      if (failure == 'scoring key') await event('mediaKey', 85);
      await headset.confirmSharedSwipe(unchanged: failure != 'reported');

      expect(headset.sharedSwipeFailed, isTrue);
      expect(headset.sharedCalibrationActive, isFalse);
      expect(headset.enabled, isFalse);
      expect(headset.diagnosticPassed, isFalse);
      expect(headset.sharedSwipeSide, isNull);
      expect(fixture.captureCalls.last['enabled'], isFalse);
      expect(fixture.actions, isEmpty);
    });
  }

  for (final lateScoringKey in [false, true]) {
    testWidgets('final swipe guards against late input ($lateScoringKey)', (
      tester,
    ) async {
      var reads = 0;
      final fixture = sharedFixture(
        volumeLevel: () => ++reads == 5 && !lateScoringKey ? 6 : 5,
      );
      final headset = fixture.headset;
      await headset.refresh('en');
      await headset.calibrate(diagnostic: false);
      await startSwipeWithOneBinding(tester, headset);
      await headset.confirmSharedSwipe(unchanged: true);
      await headset.confirmSharedSwipe(unchanged: true);

      await tester.pump(const Duration(milliseconds: 250));
      expect(headset.sharedCalibrationStage, SharedCalibrationStage.swipe);
      expect(headset.sharedSwipeChecking, isTrue);
      if (lateScoringKey) await event('mediaKey', 85);
      expect(fixture.actions, isEmpty);
      expect(fixture.volumeCalls, hasLength(4));
      await tester.pump(const Duration(milliseconds: 150));

      expect(fixture.volumeCalls, hasLength(5));
      expect(headset.sharedSwipeFailed, isTrue);
      expect(headset.enabled, isFalse);
      expect(fixture.captureCalls.last['enabled'], isFalse);
      expect(fixture.actions, isEmpty);
    });
  }

  testWidgets('leaving during the final swipe guard cancels its reading', (
    tester,
  ) async {
    final fixture = sharedFixture();
    final headset = fixture.headset;
    await headset.refresh('en');
    await headset.calibrate(diagnostic: false);
    await startSwipeWithOneBinding(tester, headset);
    await headset.confirmSharedSwipe(unchanged: true);
    await headset.confirmSharedSwipe(unchanged: true);

    await headset.setVisible(false);
    await tester.pump(const Duration(milliseconds: 400));

    expect(fixture.volumeCalls, hasLength(4));
    expect(fixture.captureCalls.last['enabled'], isFalse);
    expect(headset.sharedCalibrationActive, isFalse);
    expect(headset.enabled, isFalse);
  });

  testWidgets('route loss cancels an in-flight calibration start', (
    tester,
  ) async {
    final start = Completer<bool>();
    final fixture = sharedFixture(enableCapture: () => start.future);
    final headset = fixture.headset;
    await headset.refresh('en');
    final calibrating = headset.calibrate(diagnostic: false);
    expect(headset.sharedCalibrationActive, isTrue);
    expect(headset.sharedCalibrationStage, isNull);
    await event('statusChanged', {...validSharedStatus, 'headphone': false});
    start.complete(true);
    await calibrating;

    expect(headset.sharedCalibrationActive, isFalse);
    expect(headset.sharedCalibrationStage, isNull);
    expect(headset.enabled, isFalse);
    expect(fixture.captureCalls.last['enabled'], isFalse);
    await event('mediaKey', 85);
    expect(fixture.actions, isEmpty);
  });

  testWidgets('backgrounding discards an unfinished calibration sample', (
    tester,
  ) async {
    final fixture = sharedFixture();
    final headset = fixture.headset;
    await headset.refresh('en');
    await headset.calibrate(diagnostic: false);
    await event('mediaKey', 85);
    await headset.setVisible(false);
    await headset.setVisible(true);
    await tester.pump(const Duration(seconds: 1));

    expect(headset.sharedCalibrationStage, isNull);
    expect(headset.sharedDetectedKeys, isEmpty);
    expect(headset.enabled, isFalse);
    expect(fixture.captureCalls.last['enabled'], isFalse);
    await event('mediaKey', 85);
    expect(fixture.actions, isEmpty);
  });

  testWidgets('interruption invalidates an outstanding swipe reading', (
    tester,
  ) async {
    final pending = Completer<int?>();
    var reads = 0;
    final fixture = sharedFixture(
      volumeLevel: () => ++reads == 1 ? 5 : pending.future,
    );
    final headset = fixture.headset;
    await headset.refresh('en');
    await headset.calibrate(diagnostic: false);
    await startSwipeWithOneBinding(tester, headset);
    final confirming = headset.confirmSharedSwipe(unchanged: true);
    expect(headset.sharedSwipeChecking, isTrue);
    await event('interrupted', 'audioFocus');
    pending.complete(5);
    await confirming;

    expect(headset.sharedSwipeSide, isNull);
    expect(headset.sharedSwipeChecking, isFalse);
    expect(headset.sharedCalibrationActive, isFalse);
    expect(headset.enabled, isFalse);
    expect(fixture.volumeCalls, hasLength(2));
    expect(fixture.captureCalls.last['enabled'], isFalse);
  });
}

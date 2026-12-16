import 'package:flutter_test/flutter_test.dart';
import 'package:hoopito/core/data/commands/match_command_service.dart';
import 'package:hoopito/core/domain/domain_enums.dart';
import 'package:hoopito/core/domain/entities/rule_template.dart';
import 'package:hoopito/core/domain/value_objects/court_point.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';
import 'package:hoopito/features/scoring/scoring_controller.dart';

import '../../test_helpers/test_database.dart';

void main() {
  late DateTime now;
  late MatchCommandService service;
  bool failNextWrite = false;

  setUp(() {
    now = DateTime.utc(2026, 12, 12, 12);
    failNextWrite = false;
    service = MatchCommandService(
      createTestDatabase(),
      now: () => now,
      failureInjector: (point) {
        if (failNextWrite && point == MatchCommandFailurePoint.beforeCommit) {
          failNextWrite = false;
          throw StateError('write failed');
        }
      },
    );
  });

  Future<ScoringController> start({
    ScoringConvention? convention = ScoringConvention.standard,
    bool isDuel = false,
    int? target,
    bool countdown = false,
  }) async {
    final projection = await service.start(
      StartMatchCommand(
        redName: 'Red',
        blueName: 'Blue',
        recordingMode: RecordingMode.simple,
        ruleTemplate: RuleTemplate(
          id: 'free',
          name: 'Free',
          scoreButtons: convention?.scoreButtons ?? [2],
          scoringConvention: convention,
          targetScore: target,
        ),
        isDuel: isDuel,
        timerEnabled: countdown,
        clockMode: countdown ? ClockMode.countdown : ClockMode.countUp,
        regulationSeconds: countdown ? 60 : null,
        createdAt: now,
      ),
    );
    final controller = ScoringController.fromCommittedProjection(
      projection,
      service,
      nowUtc: () => now,
    );
    addTearDown(controller.dispose);
    return controller;
  }

  for (final convention in [...ScoringConvention.values, null]) {
    test('voice follows the scoring buttons for $convention', () async {
      final controller = await start(convention: convention);
      final allowed = convention?.scoreButtons ?? [2];
      for (final points in [0, 1, 2, 3, 4]) {
        final eventId = await controller.recordVoiceScoreCommitted(
          side: TeamSide.blue,
          points: points,
        );
        if (!allowed.contains(points)) {
          expect(eventId, isNull);
          continue;
        }
        final event = controller.state.events.last;
        expect(event.id, eventId);
        expect(event.side, TeamSide.blue);
        expect(event.points, points);
        expect(event.outcome, ShotOutcome.made);
        final freeThrow =
            convention == ScoringConvention.standard && points == 1;
        expect(
          event.type,
          freeThrow ? EventKind.freeThrow : EventKind.fieldGoal,
        );
        expect(
          controller.locationSupplementWindow?.eventId,
          freeThrow ? null : eventId,
        );
      }
      expect(controller.state.events, hasLength(allowed.length));
      expect(controller.state.shotLocations, isEmpty);
      expect(controller.trackingCoverage, TrackingCoverage.scoresOnly);
      expect(controller.state.score.blueScore, allowed.reduce((a, b) => a + b));
    });
  }

  test('only the expected latest score can be undone once', () async {
    final controller = await start();
    final first = await controller.recordVoiceScoreCommitted(
      side: TeamSide.red,
      points: 2,
    );
    final next = await controller.recordVoiceScoreCommitted(
      side: TeamSide.blue,
      points: 1,
    );
    expect(
      await controller.undoVoiceScoreCommitted(expectedEventId: first!),
      isFalse,
    );
    expect(controller.hasSaveFailure, isFalse);
    expect(
      await controller.undoVoiceScoreCommitted(expectedEventId: next!),
      isTrue,
    );
    expect(
      await controller.undoVoiceScoreCommitted(expectedEventId: next),
      isFalse,
    );
    expect(controller.state.score.redScore, 2);
    expect(controller.state.score.blueScore, 0);
    expect(controller.canReceiveVoiceScore, isTrue);
  });

  test('a later supplement for the same event blocks delayed undo', () async {
    final controller = await start();
    final id = await controller.recordVoiceScoreCommitted(
      side: TeamSide.blue,
      points: 2,
    );
    await service.confirmShotLocation(
      ConfirmShotLocationCommand(
        matchId: controller.state.matchId,
        eventId: id!,
        point: CourtPoint(x: .5, y: .3),
        requestedAtUtc: now,
      ),
    );
    // The controller has not received the committed location yet.
    expect(controller.state.shotLocations, isEmpty);
    expect(
      await controller.undoVoiceScoreCommitted(expectedEventId: id),
      isFalse,
    );
    expect(controller.state.score.blueScore, 2);
    expect(controller.state.shotLocations.single.isLocked, isTrue);
    expect(controller.hasSaveFailure, isFalse);
    expect(await controller.undoLastScoringActionCommitted(), isTrue);
    expect(controller.state.score.blueScore, 2);
  });

  test(
    'a later manual action cannot be undone by a stale voice result',
    () async {
      final controller = await start();
      final id = await controller.recordVoiceScoreCommitted(
        side: TeamSide.red,
        points: 3,
      );
      final foul = RecordMatchEventCommand(
        matchId: controller.state.matchId,
        type: EventKind.foul,
        side: TeamSide.red,
        points: 0,
        occurredAt: now,
      );
      await service.record(foul);
      for (final expected in [id!, foul.eventId]) {
        expect(
          await controller.undoVoiceScoreCommitted(expectedEventId: expected),
          isFalse,
        );
      }
      expect(controller.state.redFouls, 1);
      expect(controller.state.score.redScore, 3);
      expect(controller.hasSaveFailure, isFalse);
    },
  );

  test(
    'guard is included in receipt identity without changing old payloads',
    () async {
      final controller = await start();
      final id = await controller.recordVoiceScoreCommitted(
        side: TeamSide.red,
        points: 3,
      );
      UndoLastScoringActionCommand undo([String? expected]) =>
          UndoLastScoringActionCommand(
            commandId: 'undo',
            auditId: 'audit',
            matchId: controller.state.matchId,
            expectedEventId: expected,
          );
      expect(undo().payload.containsKey('expectedEventId'), isFalse);
      expect(undo(id).payload['expectedEventId'], id);
      expect((await service.undoLastScoringAction(undo(id))).redScore, 0);
      expect((await service.undoLastScoringAction(undo(id))).redScore, 0);
      await expectLater(
        service.undoLastScoringAction(undo()),
        throwsA(isA<CommandConflictFailure>()),
      );
    },
  );

  test(
    'pause and explicit drafts block voice but optional supplements do not',
    () async {
      final controller = await start();
      expect(
        controller.beginOrMoveCourtFirstShot(CourtPoint(x: .5, y: .3)),
        isTrue,
      );
      expect(controller.canReceiveVoiceScore, isFalse);
      expect(
        await controller.recordVoiceScoreCommitted(
          side: TeamSide.red,
          points: 2,
        ),
        isNull,
      );
      expect(controller.cancelCourtFirstShot(), isTrue);
      final id = await controller.recordVoiceScoreCommitted(
        side: TeamSide.red,
        points: 2,
      );
      expect(controller.canReceiveVoiceScore, isTrue);
      expect(controller.beginLocateLastUnlocatedShot(), isTrue);
      expect(controller.canReceiveVoiceScore, isFalse);
      expect(
        await controller.undoVoiceScoreCommitted(expectedEventId: id!),
        isFalse,
      );
      expect(controller.cancelLocateLastUnlocatedShot(), isTrue);
      await controller.pauseCommitted();
      expect(controller.canReceiveVoiceScore, isFalse);
      await controller.resumeCommitted();
      expect(controller.canReceiveVoiceScore, isTrue);
    },
  );

  test(
    'a pause committed elsewhere wins over a stale recognition result',
    () async {
      final controller = await start();
      await service.pause(
        PauseMatchCommand(matchId: controller.state.matchId, occurredAt: now),
      );
      expect(controller.canReceiveVoiceScore, isTrue);
      expect(
        await controller.recordVoiceScoreCommitted(
          side: TeamSide.red,
          points: 2,
        ),
        isNull,
      );
      expect(controller.isManuallyPaused, isTrue);
      expect(controller.state.score.redScore, 0);
      expect(controller.hasSaveFailure, isFalse);
    },
  );

  test(
    'countdown expiry blocks speech before the next database tick',
    () async {
      final controller = await start(countdown: true);
      expect(controller.canReceiveVoiceScore, isTrue);
      now = now.add(const Duration(seconds: 60));
      expect(controller.canReceiveVoiceScore, isFalse);
      expect(
        await controller.recordVoiceScoreCommitted(
          side: TeamSide.red,
          points: 3,
        ),
        isNull,
      );
    },
  );

  test(
    'target decisions return the score ID and block subsequent speech',
    () async {
      final controller = await start(target: 2);
      final id = await controller.recordVoiceScoreCommitted(
        side: TeamSide.red,
        points: 2,
      );
      expect(
        id,
        controller.state.events
            .singleWhere((event) => event.type == EventKind.fieldGoal)
            .id,
      );
      expect(controller.decision?.reason, MatchDecisionReason.targetReached);
      expect(controller.canReceiveVoiceScore, isFalse);
      expect(
        await controller.undoVoiceScoreCommitted(expectedEventId: id!),
        isFalse,
      );
      expect(await controller.undoTargetScoreCommitted(), isTrue);
      expect(controller.canReceiveVoiceScore, isTrue);
    },
  );

  test('local and duel boards do not accept ordinary voice scores', () async {
    final local = ScoringController();
    addTearDown(local.dispose);
    expect(local.canReceiveVoiceScore, isFalse);
    final controller = await start(isDuel: true);
    expect(controller.canReceiveVoiceScore, isFalse);
  });

  test('finished matches cannot accept voice commands', () async {
    final controller = await start();
    final finished = await service.finish(
      FinishMatchCommand(
        matchId: controller.state.matchId,
        endedAt: now,
        confirmFinalScore: true,
      ),
    );
    controller.replaceCommittedProjection(finished);
    expect(controller.canReceiveVoiceScore, isFalse);
  });

  test(
    'in-flight writes and failed writes block input until an original-command retry',
    () async {
      final controller = await start();
      failNextWrite = true;
      final pending = controller.recordVoiceScoreCommitted(
        side: TeamSide.red,
        points: 2,
      );
      expect(controller.canReceiveVoiceScore, isFalse);
      expect(
        await controller.recordVoiceScoreCommitted(
          side: TeamSide.blue,
          points: 3,
        ),
        isNull,
      );
      late MatchCommandFailure failed;
      try {
        await pending;
        fail('Expected a rolled-back score');
      } on MatchCommandFailure catch (failure) {
        failed = failure;
      }
      expect(controller.canReceiveVoiceScore, isFalse);
      expect(controller.hasSaveFailure, isTrue);
      expect(controller.state.events, isEmpty);
      expect(await controller.retryCommand(failed), isTrue);
      expect(controller.canReceiveVoiceScore, isTrue);
      expect(
        controller.state.events.single.id,
        (failed.command as RecordMatchEventCommand).eventId,
      );
    },
  );
}

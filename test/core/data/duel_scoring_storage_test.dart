import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hoopito/core/data/commands/match_command_service.dart';
import 'package:hoopito/core/data/repositories/match_repository.dart';
import 'package:hoopito/core/domain/domain_enums.dart';
import 'package:hoopito/core/domain/entities/rule_template.dart';
import 'package:hoopito/core/domain/rules/duel_scoring.dart';
import 'package:hoopito/core/domain/value_objects/court_point.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';
import 'package:hoopito/core/export/json_backup_codec.dart';
import 'package:hoopito/features/scoring/scoring_controller.dart';

import '../../test_helpers/test_database.dart';

const _rules = RuleTemplate(
  id: 'free',
  name: 'Free',
  scoreButtons: [1, 2, 3],
  scoringConvention: ScoringConvention.standard,
);

void main() {
  test(
    'single-phone scoring survives restart, deduplicates and undoes',
    () async {
      final db = createTestDatabase();
      var now = DateTime.utc(2026, 11, 19);
      final service = MatchCommandService(db, now: () => now);
      final start = StartMatchCommand(
        redName: 'Red',
        blueName: 'Blue',
        ruleTemplate: _rules,
        recordingMode: RecordingMode.simple,
        createdAt: now,
        isDuel: true,
        duelSelfScore: true,
        duelMode: DuelMode.singlePhone,
      );
      final started = await service.start(start);
      expect(started.match.isDuel, isTrue);
      expect(started.match.duelMode, DuelMode.singlePhone);
      final receipt = await service.start(start);
      expect(receipt.match.duelSelfScore, isTrue);
      expect(receipt.match.duelMode, DuelMode.singlePhone);
      expect(start.payload['scoreInput'], 'duel');
      expect(start.payload['duelMode'], 'singlePhone');
      final snapshot =
          jsonDecode((await db.select(db.matches).getSingle()).ruleTemplateJson)
              as Map<String, dynamic>;
      expect(snapshot['scoreInput'], 'duel');
      expect(snapshot['duelSelfScore'], isTrue);
      expect(snapshot['duelMode'], 'singlePhone');

      final controller = ScoringController.fromCommittedProjection(
        started,
        service,
        nowUtc: () => now,
      );
      addTearDown(controller.dispose);
      expect(
        controller.beginOrMoveCourtFirstShot(CourtPoint(x: .5, y: .6)),
        isFalse,
      );
      expect(
        await controller.recordDuelScoreCommitted(
          side: TeamSide.red,
          points: 1,
          requestId: 'first-shot',
        ),
        isTrue,
      );
      now = now.add(const Duration(seconds: 1));
      expect(
        await controller.recordDuelScoreCommitted(
          side: TeamSide.blue,
          points: 3,
          requestId: 'second-shot',
        ),
        isTrue,
      );
      expect(controller.locationSupplementWindow, isNull);
      final current = (await MatchRepository(db).getActiveMatch())!;
      expect(current.match.isDuel, isTrue);
      expect(current.match.duelSelfScore, isTrue);
      expect(current.match.duelMode, DuelMode.singlePhone);
      expect(current.events.map((event) => event.type), [
        EventKind.freeThrow,
        EventKind.fieldGoal,
      ]);
      final recovered = ScoringController.fromCommittedProjection(
        current,
        MatchCommandService(db, now: () => now),
        nowUtc: () => now,
      );
      addTearDown(recovered.dispose);
      expect(recovered.locationSupplementWindow, isNull);
      now = now.add(const Duration(seconds: 1));
      expect(
        await recovered.recordDuelScoreCommitted(
          side: TeamSide.red,
          points: 1,
          requestId: 'first-shot',
        ),
        isFalse,
      );
      expect(recovered.state.score.blueScore, 3);
      await expectLater(
        recovered.recordDuelScoreCommitted(
          side: TeamSide.blue,
          points: 1,
          requestId: 'first-shot',
        ),
        throwsA(isA<CommandConflictFailure>()),
      );
      expect(await recovered.undoLastScoringActionCommitted(), isTrue);
      expect(recovered.state.score.blueScore, 0);
      expect(await db.select(db.shotLocations).get(), isEmpty);
    },
  );

  test(
    'duel command boundary enforces scores-only and preserves backup',
    () async {
      final now = DateTime.utc(2026, 11, 19);
      final (matchId, backup) = await withTestDatabase((source) async {
        final service = MatchCommandService(source, now: () => now);
        final started = await service.start(
          StartMatchCommand(
            isDuel: true,
            redName: 'Red',
            blueName: 'Blue',
            ruleTemplate: _rules,
            recordingMode: RecordingMode.simple,
            createdAt: now,
          ),
        );
        final matchId = started.match.id;
        final result = await service.recordDuelScore(
          RecordDuelScoreCommand(
            matchId: matchId,
            side: TeamSide.red,
            points: 2,
            occurredAt: now,
            requestId: 'score-a',
          ),
        );
        final invalid = [
          service.record(
            RecordMatchEventCommand(
              matchId: matchId,
              side: TeamSide.blue,
              type: EventKind.fieldGoal,
              outcome: ShotOutcome.made,
              points: 2,
              occurredAt: now,
              shotLocation: const MatchShotLocationInput(x: .5, y: .5),
            ),
          ),
          service.record(
            RecordMatchEventCommand(
              matchId: matchId,
              side: TeamSide.blue,
              type: EventKind.freeThrow,
              outcome: ShotOutcome.missed,
              points: 0,
              occurredAt: now,
            ),
          ),
          service.confirmShotLocation(
            ConfirmShotLocationCommand(
              matchId: matchId,
              eventId: result.projection.events.single.id,
              point: CourtPoint(x: .5, y: .5),
              requestedAtUtc: now,
            ),
          ),
          service.setTrackingCoverage(
            SetTrackingCoverageCommand(
              matchId: matchId,
              trackingCoverage: TrackingCoverage.full,
              reason: 'test',
            ),
          ),
          service.finish(
            FinishMatchCommand(
              matchId: matchId,
              endedAt: now,
              confirmFinalScore: true,
              trackingCoverage: TrackingCoverage.full,
            ),
          ),
        ];
        await Future.wait(
          invalid.map(
            (operation) => expectLater(
              operation,
              throwsA(isA<CommandValidationFailure>()),
            ),
          ),
        );
        final finished = await service.finish(
          FinishMatchCommand(
            matchId: matchId,
            endedAt: now,
            confirmFinalScore: true,
          ),
        );
        expect(finished.match.trackingCoverage, TrackingCoverage.scoresOnly);
        return (
          matchId,
          await JsonBackupCodec(source, appVersion: '2.1.1').export(),
        );
      });
      final restored = createTestDatabase();
      await JsonBackupCodec(restored, appVersion: '2.1.1').restore(backup);
      final reloaded = (await MatchRepository(
        restored,
      ).getMatchDetail(matchId))!;
      expect(reloaded.match.isDuel, isTrue);
      expect(reloaded.match.duelSelfScore, isFalse);
      expect(reloaded.match.duelMode, DuelMode.twoPhones);
      expect(reloaded.redScore, 2);
      expect(reloaded.shotLocations, isEmpty);
    },
  );

  test('single-phone mode survives a format 2 backup', () async {
    final now = DateTime.utc(2026, 11, 19);
    final source = createTestDatabase();
    final service = MatchCommandService(source, now: () => now);
    final command = StartMatchCommand(
      redName: 'Red',
      blueName: 'Blue',
      ruleTemplate: _rules,
      recordingMode: RecordingMode.simple,
      isDuel: true,
      duelMode: DuelMode.singlePhone,
      duelSelfScore: true,
      createdAt: now,
    );
    final started = await service.start(command);
    await service.recordDuelScore(
      RecordDuelScoreCommand(
        matchId: started.match.id,
        side: TeamSide.blue,
        points: 3,
        occurredAt: now,
        requestId: 'single-side',
      ),
    );
    await service.finish(
      FinishMatchCommand(
        matchId: started.match.id,
        endedAt: now,
        confirmFinalScore: true,
      ),
    );
    final backup = await JsonBackupCodec(source, appVersion: '2.1.1').export();
    final restored = createTestDatabase();
    await JsonBackupCodec(restored, appVersion: '2.1.1').restore(backup);
    final detail = (await MatchRepository(
      restored,
    ).getMatchDetail(started.match.id))!;
    expect(detail.match.duelMode, DuelMode.singlePhone);
    expect(detail.match.duelSelfScore, isTrue);
    expect(detail.blueScore, 3);
    expect(
      (await MatchCommandService(
        restored,
        now: () => now,
      ).start(command)).match.duelMode,
      DuelMode.singlePhone,
    );
  });

  test('only duel starts can select single-phone mode', () async {
    final db = createTestDatabase();
    final command = StartMatchCommand(
      redName: 'Red',
      blueName: 'Blue',
      ruleTemplate: _rules,
      recordingMode: RecordingMode.simple,
      duelMode: DuelMode.singlePhone,
    );
    await expectLater(
      MatchCommandService(db).start(command),
      throwsA(isA<CommandValidationFailure>()),
    );
  });

  test(
    'duel commands serialize concurrent requests across pause and target',
    () async {
      final db = createTestDatabase();
      final now = DateTime.utc(2026, 11, 19);
      final service = MatchCommandService(db, now: () => now);
      final started = await service.start(
        StartMatchCommand(
          redName: 'Red',
          blueName: 'Blue',
          recordingMode: RecordingMode.simple,
          ruleTemplate: const RuleTemplate(
            id: 'duel',
            name: 'Duel',
            scoreButtons: [1, 2, 3],
            scoringConvention: ScoringConvention.standard,
            targetScore: 4,
          ),
          isDuel: true,
          createdAt: now,
        ),
      );
      final controller = ScoringController.fromCommittedProjection(
        started,
        service,
        nowUtc: () => now,
      );
      addTearDown(controller.dispose);
      Future<bool> score(int points, String id) =>
          controller.recordDuelScoreCommitted(
            side: TeamSide.red,
            points: points,
            requestId: id,
          );

      expect(await controller.pauseCommitted(), isTrue);
      await expectLater(
        score(2, 'first'),
        throwsA(isA<CommandValidationFailure>()),
      );
      expect(await controller.resumeCommitted(), isTrue);
      expect(await Future.wait([score(2, 'first'), score(2, 'first')]), [
        true,
        false,
      ]);
      expect(await score(2, 'second'), isTrue);
      expect(controller.decision?.reason, MatchDecisionReason.targetReached);
      await expectLater(score(1, 'third'), throwsA(isA<EndConditionFailure>()));
      expect(await score(2, 'first'), isFalse);
      expect(controller.state.score.redScore, 4);
      expect(await controller.undoLastScoringActionCommitted(), isTrue);
      expect(controller.decision, isNull);
      expect(await score(2, 'second'), isFalse);
      expect(controller.state.score.redScore, 2);
    },
  );
}

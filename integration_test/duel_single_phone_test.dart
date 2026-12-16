import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hoopito/app/hoopito_app.dart';
import 'package:hoopito/app/l10n/app_localizations.dart';
import 'package:hoopito/core/data/app_database.dart';
import 'package:hoopito/core/data/repositories/match_repository.dart';
import 'package:hoopito/core/domain/domain_enums.dart';
import 'package:hoopito/core/domain/rules/duel_scoring.dart';
import 'package:hoopito/core/settings/practice_preferences.dart';
import 'package:hoopito/features/summary/match_summary_page.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('single phone plays and restores a standard score-only game', (
    tester,
  ) async {
    final db = AppDatabase.inMemory();
    final repository = MatchRepository(db);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(db.close);
    });
    await PracticePreferences(db).markInvitationHandled();
    await tester.pumpWidget(
      HoopitoApp(database: db, showEntryAnimation: false),
    );

    Finder key(String key) => find.byKey(ValueKey(key));
    Future<void> tap(Finder finder) async {
      for (
        var attempt = 0;
        attempt < 50 && finder.evaluate().isEmpty;
        attempt++
      ) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(finder, findsOneWidget);
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    // Retained for existing games. New games no longer advertise this route.
    await tester.pumpAndSettle();
    expect(key('home-duel'), findsNothing);
    GoRouter.of(tester.element(key('home-start-scoring'))).push('/duel');
    await tester.pumpAndSettle();
    await tap(key('duel-two-phones'));
    expect(key('duel-host'), findsOneWidget);
    await tap(find.byType(BackButton).last);
    await tap(key('duel-single-phone'));
    expect(key('duel-host'), findsNothing);
    expect(key('duel-join'), findsNothing);

    await tester.enterText(key('duel-target'), '3');
    await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    await tap(key('duel-start'));
    expect(key('duel-screen-start-dialog'), findsOneWidget);
    expect(await repository.getActiveMatch(), isNull);
    await tap(key('duel-screen-start-confirm'));
    await tap(key('duel-score-red-2'));
    await tap(key('duel-score-blue-1'));
    final active = (await repository.getActiveMatch())!;
    expect(active.match.duelMode, DuelMode.singlePhone);
    expect((active.redScore, active.blueScore), (1, 2));
    expect(active.shotLocations, isEmpty);
    expect(
      active.events.where((event) => event.type == EventKind.freeThrow),
      hasLength(1),
    );

    final l10n = AppLocalizations.of(tester.element(key('duel-score-red-2')))!;
    expect(find.text(l10n.duelHeadsetMissing), findsNothing);
    await tap(key('duel-headset-shortcut'));
    expect(find.text(l10n.duelHeadsetMissing), findsOneWidget);
    await tap(find.byType(BackButton).last);
    expect(key('duel-score-red-2'), findsOneWidget);
    expect((await repository.getMatchDetail(active.match.id))!.blueScore, 2);

    await tap(find.byType(BackButton).last);
    await tap(find.widgetWithText(FilledButton, l10n.duelLeave));
    await tap(key('home-resume'));
    expect(key('duel-host'), findsNothing);
    expect(key('duel-join'), findsNothing);
    expect(key('duel-screen-start-dialog'), findsNothing);
    expect(key('duel-headset-shortcut'), findsOneWidget);

    await tap(find.widgetWithText(OutlinedButton, l10n.duelPause));
    expect(key('duel-score-red-1'), findsNothing);
    await tap(find.widgetWithText(OutlinedButton, l10n.duelResume));
    await tap(key('duel-score-red-1'));
    expect(find.text(l10n.duelLocalTargetReached), findsOneWidget);
    expect(key('duel-headset-shortcut'), findsOneWidget);
    await tap(key('duel-undo'));
    expect((await repository.getMatchDetail(active.match.id))!.blueScore, 2);
    await tap(key('duel-score-red-1'));
    await tap(key('duel-finish'));
    await tap(find.widgetWithText(FilledButton, l10n.finishMatch));
    final finished = (await repository.getMatchDetail(active.match.id))!;
    expect(finished.match.lifecycle, MatchLifecycle.finished);
    expect(finished.match.trackingCoverage, TrackingCoverage.scoresOnly);
    expect((finished.redScore, finished.blueScore), (1, 3));
    expect(finished.shotLocations, isEmpty);
    await tap(find.widgetWithText(FilledButton, l10n.duelDone));
    expect(find.byType(MatchSummaryPage), findsOneWidget);
  });
}

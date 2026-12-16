import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hoopito/app/app_providers.dart';
import 'package:hoopito/app/app_theme.dart';
import 'package:hoopito/app/duel_route.dart';
import 'package:hoopito/app/l10n/app_localizations.dart';
import 'package:hoopito/core/data/app_database.dart';
import 'package:hoopito/core/data/repositories/match_repository.dart';
import 'package:hoopito/core/domain/rules/duel_scoring.dart';

const _channel = MethodChannel('io.github.x1a0y4ngren.hooptrace/duel_headset');
const _codec = StandardMethodCodec();

Finder _key(String name) => find.byKey(ValueKey(name));

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  Future<MatchRepository> showDuel(
    WidgetTester tester, {
    bool connected = false,
    bool diagnosticOnly = false,
    Locale locale = const Locale('zh'),
    ThemeData? theme,
  }) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          return switch (call.method) {
            'status' => {
              'headphone': connected,
              'voiceReady': connected,
              'sharedPairSupported': connected && !diagnosticOnly,
              'diagnostics': diagnosticOnly,
            },
            'capture' when call.arguments['enabled'] == true => true,
            'sharedVolumeLevel' => 5,
            _ => null,
          };
        });
    final database = AppDatabase.inMemory();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(database.close);
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appDatabaseProvider.overrideWithValue(database)],
        child: MaterialApp(
          locale: locale,
          theme: theme,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const DuelRoute(mode: DuelMode.singlePhone),
        ),
      ),
    );
    await tester.runAsync(() async {
      await MatchRepository(database).getActiveMatch();
    });
    await tester.pumpAndSettle();
    return MatchRepository(database);
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> headsetEvent(String name, Object argument) async {
    await messenger.handlePlatformMessage(
      _channel.name,
      _codec.encodeMethodCall(MethodCall(name, argument)),
      (_) {},
    );
  }

  testWidgets('screen start asks first and keeps headset setup off the board', (
    tester,
  ) async {
    final repository = await showDuel(tester);
    final l10n = AppLocalizations.of(tester.element(_key('duel-start')))!;
    await tester.enterText(_key('duel-target'), '9');
    await tap(tester, _key('duel-start'));
    expect(_key('duel-screen-start-dialog'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(await tester.runAsync(repository.getActiveMatch), isNull);

    await tap(tester, _key('duel-start'));
    await tap(tester, _key('duel-screen-start-calibrate'));
    expect(find.text(l10n.duelHeadsetMissing), findsOneWidget);
    await tap(tester, find.byType(BackButton));
    expect(tester.widget<TextField>(_key('duel-target')).controller!.text, '9');
    expect(await tester.runAsync(repository.getActiveMatch), isNull);

    await tap(tester, _key('duel-start'));
    await tap(tester, _key('duel-screen-start-confirm'));
    expect(_key('duel-headset-shortcut'), findsOneWidget);
    expect(find.text(l10n.duelHeadsetMissing), findsNothing);
    expect(find.text(l10n.duelHeadsetOff), findsNothing);
    await tap(tester, _key('duel-score-red-2'));
    final before = (await tester.runAsync(repository.getActiveMatch))!;
    expect(before.blueScore, 2);

    await tap(tester, _key('duel-headset-shortcut'));
    expect(find.text(l10n.duelHeadsetMissing), findsOneWidget);
    await tap(tester, find.byType(BackButton));
    expect(_key('duel-score-red-2'), findsOneWidget);
    expect((await tester.runAsync(repository.getActiveMatch))!.blueScore, 2);
  });

  testWidgets('shared calibration waits, acknowledges a signal and can exit', (
    tester,
  ) async {
    final repository = await showDuel(
      tester,
      connected: true,
      diagnosticOnly: true,
    );
    final l10n = AppLocalizations.of(tester.element(_key('duel-start')))!;
    await tap(tester, _key('duel-start'));
    await tap(tester, _key('duel-screen-start-confirm'));
    await tap(tester, _key('duel-score-red-2'));
    await tap(tester, _key('duel-headset-shortcut'));
    await tap(tester, find.text(l10n.duelDiagnostic));
    await tap(tester, find.text(l10n.duelBothHeard));

    expect(_key('duel-shared-waiting'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(_key('duel-shared-discovery-next')).onPressed,
      isNull,
    );
    await tester.pump(const Duration(seconds: 30));
    expect(_key('duel-shared-waiting'), findsOneWidget);
    expect(_key('duel-score-red-2'), findsNothing);
    await headsetEvent('diagnosticSignal', {'key': 88, 'bindable': false});
    await tester.pump();
    expect(
      find.text(l10n.duelSharedUnavailable(l10n.duelMediaPrevious)),
      findsOneWidget,
    );
    for (final (key, reason, message) in [
      (
        88,
        'mediaController',
        l10n.duelSharedUnavailableController(l10n.duelMediaPrevious),
      ),
      (24, 'volume', l10n.duelSharedUnavailableVolume),
      (231, 'system', l10n.duelSharedUnavailableSystem),
      (85, 'held', l10n.duelSharedUnavailableHeld),
    ]) {
      await headsetEvent('diagnosticSignal', {
        'key': key,
        'bindable': false,
        'reason': reason,
      });
      await tester.pump();
      expect(find.text(message), findsOneWidget);
    }
    await headsetEvent('mediaKey', 85);
    await tester.pump(const Duration(milliseconds: 410));
    expect(_key('duel-shared-accepted'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 550));
    expect(_key('duel-shared-waiting'), findsOneWidget);

    await headsetEvent('mediaKey', 87);
    await tester.pump(const Duration(milliseconds: 410));
    expect(
      find.text(
        l10n.duelSharedMismatch(l10n.duelMediaNext, l10n.duelMediaPlayPause),
      ),
      findsOneWidget,
    );

    await tap(tester, _key('duel-shared-calibration-fail'));
    await headsetEvent('mediaKey', 85);
    await tester.pumpAndSettle();
    expect(_key('duel-score-red-2'), findsOneWidget);
    expect((await tester.runAsync(repository.getActiveMatch))!.blueScore, 2);
  });

  testWidgets('one earbud binding previews and awards the chosen recipient', (
    tester,
  ) async {
    final repository = await showDuel(tester, connected: true);
    final l10n = AppLocalizations.of(tester.element(_key('duel-start')))!;
    await tap(tester, _key('duel-start'));
    await tap(tester, _key('duel-screen-start-calibrate'));
    await tap(tester, find.text(l10n.duelCalibrate));
    await tap(tester, find.text(l10n.duelBothHeard));

    for (var sample = 0; sample < 2; sample++) {
      await headsetEvent('mediaKey', 87);
      await tester.pump(const Duration(milliseconds: 410));
      await tester.pump(const Duration(milliseconds: 510));
    }
    await tap(tester, _key('duel-shared-discovery-next'));
    expect(
      tester.widget<FilledButton>(_key('duel-shared-binding-next')).onPressed,
      isNull,
    );
    await tap(tester, _key('duel-shared-bind-87'));
    await tap(tester, find.text(l10n.duelAward(l10n.duelRed, 2)).last);
    await headsetEvent('mediaKey', 87);
    await tester.pumpAndSettle();
    expect(
      find.text(l10n.duelSharedBindingPreview(l10n.duelAward(l10n.duelRed, 2))),
      findsOneWidget,
    );
    expect(await tester.runAsync(repository.getActiveMatch), isNull);

    await tap(tester, _key('duel-shared-binding-next'));
    await tap(tester, find.text(l10n.duelTestAudio));
    await tap(tester, find.text(l10n.duelSharedVolumeUnchanged));
    await tap(tester, find.text(l10n.duelSharedVolumeUnchanged));
    await tester.pump(const Duration(milliseconds: 410));
    await tester.pumpAndSettle();
    expect(find.text(l10n.duelHeadsetEnabledShortcut), findsOneWidget);
    expect(await tester.runAsync(repository.getActiveMatch), isNull);

    await tap(tester, _key('duel-start'));
    expect(_key('duel-screen-start-dialog'), findsNothing);
    await headsetEvent('mediaKey', 87);
    await tester.pumpAndSettle();
    final result = (await tester.runAsync(repository.getActiveMatch))!;
    expect((result.redScore, result.blueScore), (2, 0));
    expect(result.events, hasLength(1));

    await headsetEvent('mediaKey', 88);
    await tester.pumpAndSettle();
    expect((await tester.runAsync(repository.getActiveMatch))!.redScore, 2);
    await tap(tester, _key('duel-undo'));
    expect((await tester.runAsync(repository.getActiveMatch))!.redScore, 0);
    await headsetEvent('mediaKey', 87);
    await tester.pumpAndSettle();

    await headsetEvent('interrupted', 'headphoneRoute');
    await headsetEvent('mediaKey', 87);
    await tester.pumpAndSettle();
    expect(find.text(l10n.duelCalibrateShortcut), findsOneWidget);
    expect((await tester.runAsync(repository.getActiveMatch))!.redScore, 2);
    await tap(tester, _key('duel-score-blue-1'));
    expect((await tester.runAsync(repository.getActiveMatch))!.redScore, 3);
  });

  testWidgets('narrow English board keeps an accessible headset shortcut', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(340, 580);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await showDuel(
      tester,
      connected: true,
      locale: const Locale('en'),
      theme: buildHoopitoTheme(brightness: Brightness.dark),
    );
    await tester.scrollUntilVisible(
      _key('duel-start').hitTestable(),
      108,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    final l10n = AppLocalizations.of(tester.element(_key('duel-start')))!;
    await tap(tester, _key('duel-start'));
    expect(find.text(l10n.duelScreenStartBody), findsOneWidget);
    await tap(tester, _key('duel-screen-start-confirm'));
    expect(tester.widget(_key('duel-headset-shortcut')), isA<IconButton>());
    expect(find.byTooltip(l10n.duelCalibrateShortcutHint), findsOneWidget);
    await tap(tester, _key('duel-headset-shortcut'));
    await tap(tester, find.text(l10n.duelCalibrate));
    await tap(tester, find.text(l10n.duelBothHeard));
    for (var sample = 0; sample < 2; sample++) {
      await headsetEvent('mediaKey', 88);
      await tester.pump(const Duration(milliseconds: 410));
      await tester.pump(const Duration(milliseconds: 510));
    }
    await tap(tester, _key('duel-shared-discovery-next'));
    await tap(
      tester,
      find.descendant(
        of: _key('duel-shared-bind-88'),
        matching: find.byIcon(Icons.arrow_drop_down),
      ),
    );
    final option = find.text(l10n.duelAward(l10n.duelBlue, 3)).hitTestable();
    await tester.scrollUntilVisible(
      option,
      60,
      scrollable: find.byType(Scrollable).last,
    );
    await tap(tester, option);
    expect(
      tester.widget<FilledButton>(_key('duel-shared-binding-next')).onPressed,
      isNotNull,
    );
    expect(tester.takeException(), isNull);
  });
}

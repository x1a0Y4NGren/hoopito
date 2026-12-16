import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hoopito/app/hoopito_app.dart';
import 'package:hoopito/app/l10n/app_localizations_zh.dart';
import 'package:hoopito/core/data/commands/match_command_service.dart';
import 'package:hoopito/core/data/repositories/match_repository.dart';
import 'package:hoopito/core/domain/domain_enums.dart';
import 'package:hoopito/core/domain/entities/rule_template.dart';
import 'package:hoopito/core/settings/practice_preferences.dart';
import 'package:hoopito/features/pregame/pregame_controller.dart';
import 'package:hoopito/features/pregame/pregame_page.dart';
import 'package:hoopito/features/scoring/scoring_controller.dart';
import 'package:hoopito/features/scoring/scoring_page.dart';
import 'package:hoopito/features/voice/score_input.dart';
import 'package:hoopito/features/voice/voice_scoring_controller.dart';

import '../../test_helpers/test_database.dart';

const channel = MethodChannel('hoopito/voice_scoring');
const codec = StandardMethodCodec();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late int session;
  late int next;
  late List<String> spoken;
  late List<String> calls;
  String? problem;
  Completer<bool>? playback;
  setUp(() {
    session = next = 0;
    spoken = [];
    calls = [];
    problem = null;
    playback = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'prepare':
          return {'headset': true, 'error': problem};
        case 'start':
          session = call.arguments['session'] as int;
          return {
            'input': call.arguments['input'] == 'phone' ? 'phone' : 'headset',
          };
        case 'speak':
          spoken.add(call.arguments['text'] as String);
          return playback?.future ?? true;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  });

  Future<void> event(String name, Map<String, Object> args) async {
    await messenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(MethodCall(name, args)),
      (_) {},
    );
  }

  Future<void> send(String code, {int? owner, int? id}) => event('signal', {
    'session': owner ?? session,
    'id': id ?? ++next,
    'command': code,
  });

  Future<ScoringController> startScores() async {
    final service = MatchCommandService(createTestDatabase());
    final detail = await service.start(
      StartMatchCommand(
        redName: 'R',
        blueName: 'B',
        recordingMode: RecordingMode.simple,
        timerEnabled: false,
        ruleTemplate: const RuleTemplate(
          id: 'one',
          name: 'one',
          scoreButtons: [1],
          scoringConvention: ScoringConvention.onePerBasket,
        ),
      ),
    );
    final result = ScoringController.fromCommittedProjection(detail, service);
    addTearDown(result.dispose);
    return result;
  }

  Future<VoiceScoringController> startVoice(
    ScoringController scores, {
    VoidCallback? onExpired,
  }) async {
    final voice = VoiceScoringController.match(
      labels: AppLocalizationsZh(),
      controller: scores,
      input: VoiceInput.auto,
      canAct: () => true,
      onCommit: (_) {},
      onFailure: (_) => fail('write failed'),
      onExpired: onExpired,
    );
    addTearDown(voice.dispose);
    await voice.start();
    return voice;
  }

  Finder key(String key) => find.byKey(Key(key));
  Future<void> tap(WidgetTester tester, String name) async {
    final finder = key(name);
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> chooseScreenAfterDenial(
    WidgetTester tester,
    String action, {
    VoidCallback? beforeFallback,
  }) async {
    // The start button may keep animating while the permission dialog is up.
    await tester.ensureVisible(key(action));
    await tester.pump();
    await tester.tap(key(action));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.textContaining('麦克风权限'), findsOneWidget);
    beforeFallback?.call();
    await tester.tap(find.text('用屏幕计分'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'screen input is default, future choices are inert, no recording on open',
    (tester) async {
      ScoreInput? chosen;
      await tester.pumpWidget(
        MaterialApp(
          home: PregamePage(
            onStartMatch: (setup) async {
              chosen = setup.input;
            },
          ),
        ),
      );
      await tap(tester, 'pregame-advanced');
      await tap(tester, 'voice-future-options');
      expect(find.text('待后续开发'), findsNWidgets(4));
      await tap(tester, 'pregame-start-match');
      expect(chosen?.mode, ScoreInputMode.screen);
      expect(calls, isEmpty);
    },
  );

  testWidgets('permission denial requires explicit fallback before start', (
    tester,
  ) async {
    problem = 'permission';
    ScoreInput? chosen;
    await tester.pumpWidget(
      MaterialApp(
        home: PregamePage(
          onStartMatch: (setup) async {
            chosen = setup.input;
          },
        ),
      ),
    );
    await tap(tester, 'pregame-advanced');
    await tap(tester, 'pregame-input-voice');
    expect(calls, isEmpty);
    await chooseScreenAfterDenial(
      tester,
      'pregame-start-match',
      beforeFallback: () => expect(chosen, isNull),
    );
    expect(chosen?.mode, ScoreInputMode.screen);
    expect(calls, ['prepare']);
  });

  testWidgets(
    'denying a trial can switch back to taps without starting a match',
    (tester) async {
      problem = 'permission';
      final starts = <MatchSetup>[];
      await tester.pumpWidget(
        MaterialApp(home: PregamePage(onStartMatch: starts.add)),
      );
      await tap(tester, 'pregame-advanced');
      await tap(tester, 'pregame-input-voice');
      await chooseScreenAfterDenial(tester, 'voice-try');
      expect(key('voice-try'), findsNothing);
      expect(key('voice-input'), findsNothing);
      expect(starts, isEmpty);
      await tap(tester, 'pregame-start-match');
      expect(starts.single.input.mode, ScoreInputMode.screen);
      expect(calls, ['prepare']);
    },
  );

  testWidgets(
    'retry after a failed voice start uses the same match ID with the new input',
    (tester) async {
      final attempts = <MatchSetup>[];
      await tester.pumpWidget(
        MaterialApp(
          home: PregamePage(
            onStartMatch: (setup) async {
              attempts.add(setup);
              if (attempts.length == 1) throw StateError('failed start');
            },
          ),
        ),
      );
      await tap(tester, 'pregame-advanced');
      await tap(tester, 'pregame-input-voice');
      await tap(tester, 'pregame-start-match');
      expect(attempts.single.input.mode, ScoreInputMode.voice);
      final id = attempts.single.matchId;
      expect(find.text(AppLocalizationsZh().v2StartFailed), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      problem = 'permission';
      await chooseScreenAfterDenial(tester, 'pregame-start-match');
      expect(attempts, hasLength(2));
      expect(attempts.last.matchId, id);
      expect(attempts.last.input.mode, ScoreInputMode.screen);
      expect(calls, ['prepare', 'prepare']);
    },
  );

  testWidgets(
    'trial waits for both players, clears each result after playback and stops on close',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: PregamePage()));
      await tap(tester, 'pregame-advanced');
      await tap(tester, 'pregame-input-voice');
      await tester.ensureVisible(key('voice-try'));
      await tester.tap(key('voice-try'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump();
      expect(session, isPositive);
      expect(find.textContaining('轮流试喊'), findsOneWidget);
      await tester.pump(const Duration(minutes: 2));
      expect(find.text('等你开口'), findsOneWidget);
      expect(calls, ['prepare', 'start']);
      expect(spoken, isEmpty);
      await send('rejected');
      await tester.pump();
      expect(find.textContaining('没听清'), findsOneWidget);
      final trialSession = session;
      playback = Completer<bool>();
      final first = send('red2');
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(find.textContaining('听到了'), findsOneWidget);
      expect(spoken, ['红方加两分']);
      playback!.complete(true);
      await first;
      playback = null;
      await tester.pump(const Duration(milliseconds: 1499));
      expect(find.textContaining('听到了'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      expect(find.text('等你开口'), findsOneWidget);
      expect(find.textContaining('听到了'), findsNothing);
      await send('blue3');
      await tester.pump();
      expect(session, trialSession);
      expect(find.textContaining('听到了'), findsOneWidget);
      expect(spoken, ['红方加两分', '蓝方加三分']);
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(calls.last, 'stop');
    },
  );

  testWidgets(
    'real router carries input, records once, blocks stale voice and retains tap scoring',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(915, 430);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final db = createTestDatabase();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
      await PracticePreferences(db).markInvitationHandled();
      await tester.pumpWidget(
        HoopitoApp(database: db, showEntryAnimation: false),
      );
      await tester.pumpAndSettle();
      expect(key('home-duel'), findsNothing);
      await tap(tester, 'home-start-scoring');
      await tap(tester, 'pregame-advanced');
      await tap(tester, 'pregame-input-voice');
      await tap(tester, 'pregame-start-match');
      expect(find.byType(ScoringPage), findsOneWidget);
      expect(key('voice-status'), findsOneWidget);
      final repository = MatchRepository(db);
      await send('rejected');
      await send('redBall');
      expect(spoken, isEmpty);
      await send('blue2');
      await tester.pump(const Duration(milliseconds: 150));
      expect((await repository.getActiveMatch())!.blueScore, 2);
      expect(spoken.single, contains('蓝方加两分'));
      await send('blue2', id: next);
      await send('blue2');
      expect(spoken, hasLength(1));
      await send('undo');
      await tester.pumpAndSettle();
      expect((await repository.getActiveMatch())!.blueScore, 0);
      // A location highlight animates for ten seconds. Don't let pumpAndSettle
      // advance the entire undo window before the next simulated command.
      await tester.tap(key('red-score-2'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await send('undo');
      await tester.pump();
      expect((await repository.getActiveMatch())!.redScore, 2);
      final old = session;
      await tester.tap(key('voice-status'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(calls.last, 'stop');
      Navigator.of(tester.element(find.text('开启语音计分').first)).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(session, isNot(old));
      await send('red1', owner: old);
      await send('report');
      expect((await repository.getActiveMatch())!.redScore, 2);
      expect(spoken.last, contains('红方2'));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(calls.last, 'stop');
    },
  );

  testWidgets(
    'undo is available for 10 seconds after playback and cannot be triggered by its own echo',
    (tester) async {
      final scores = await startScores();
      var expired = 0;
      final voice = await startVoice(scores, onExpired: () => expired++);
      await send('red2');
      expect(spoken, isEmpty);
      playback = Completer<bool>();
      final pending = send('redBall');
      await tester.pump();
      expect(scores.state.score.redScore, 1);
      expect(voice.phase, VoicePhase.speaking);
      await send('blueBall');
      await send('undo');
      await tester.pump(const Duration(seconds: 11));
      playback!.complete(true);
      await pending;
      playback = null;
      await tester.pump(const Duration(milliseconds: 9999));
      await send('undo');
      expect(scores.state.score.redScore, 0);
      expect(scores.state.score.blueScore, 0);
      await send('blue1');
      await tester.pump(const Duration(seconds: 10));
      await send('undo');
      expect(scores.state.score.blueScore, 1);
      expect(expired, 1);
      voice.stop();
      await send('red1');
      expect(scores.state.score.redScore, 0);
    },
  );

  testWidgets(
    'a manual action during playback prevents arming a stale undo window',
    (tester) async {
      final scores = await startScores();
      var expired = 0;
      final voice = await startVoice(scores, onExpired: () => expired++);
      playback = Completer<bool>();
      final pending = send('blue1');
      await tester.pump();
      expect(voice.phase, VoicePhase.speaking);
      voice.manualAction();
      playback!.complete(true);
      await pending;
      playback = null;
      await send('undo');
      expect(expired, 1);
      expect(scores.state.score.blueScore, 1);
      expect(spoken, hasLength(1));
      voice.stop();
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'score aliases share a cooldown and duplicate signal IDs never replay',
    (tester) async {
      final scores = await startScores();
      final voice = await startVoice(scores);
      await send('redBall');
      await tester.pump(const Duration(milliseconds: 1999));
      await send('red1');
      expect(scores.state.score.redScore, 1);
      await tester.pump(const Duration(milliseconds: 1));
      await send('red1', id: next);
      expect(scores.state.score.redScore, 1);
      await send('red1');
      expect(scores.state.score.redScore, 2);
      expect(spoken, hasLength(2));
      voice.stop();
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'a disconnected mic stops listening and old results cannot change the next session',
    (tester) async {
      final scores = await startScores();
      final first = await startVoice(scores);
      final old = session;
      await event('interrupted', {'session': old, 'error': 'route'});
      expect(first.issue, VoiceIssue.route);
      expect(first.active, isFalse);
      expect(calls.last, 'stop');
      await first.start();
      expect(first.active, isFalse);
      final second = await startVoice(scores);
      expect(session, isNot(old));
      await send('redBall', owner: old);
      await event('interrupted', {'session': old, 'error': 'route'});
      expect(second.active, isTrue);
      expect(spoken, isEmpty);
      await send('blue1');
      expect(scores.state.score.redScore, 0);
      expect(scores.state.score.blueScore, 1);
      second.stop();
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'backgrounding the scoring page releases audio and invalidates the previous session',
    (tester) async {
      final scores = await startScores();
      await tester.pumpWidget(
        MaterialApp(
          home: ScoringPage(
            controller: scores,
            input: const ScoreInput.voice(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final old = session;
      expect(old, isPositive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      try {
        expect(calls.last, 'stop');
        await send('red1');
        expect(spoken, isEmpty);
      } finally {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      await tester.pumpAndSettle();
      expect(session, isNot(old));
      await send('red1', owner: old);
      await send('blue1');
      expect(scores.state.score.redScore, 0);
      expect(scores.state.score.blueScore, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(calls.last, 'stop');
    },
  );
}

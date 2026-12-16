import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hoopito/voice_scoring');

  testWidgets('the packaged voice models load and ignore silence', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    final events = await channel.invokeListMethod<List<dynamic>>(
      'recognizeSamples',
      [Uint8List(32000)],
    );
    expect(events!.single, isEmpty);
  });

  // Only on a dedicated device with permission granted before the test.
  if (const bool.fromEnvironment('VOICE_TEST_INPUT')) {
    testWidgets('check actual microphone and offline Mandarin playback', (
      tester,
    ) async {
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      final ready = await channel.invokeMapMethod<String, dynamic>('prepare');
      expect(
        ready?['error'],
        isNull,
        reason: 'Offline Mandarin voice and microphone permission required',
      );
      final route = await channel.invokeMapMethod<String, dynamic>('start', {
        'session': 101,
        'test': true,
        'input': 'phone',
      });
      try {
        expect(route?['input'], 'phone', reason: '$route');
        expect(
          await channel.invokeMethod<bool>('speak', {
            'session': 101,
            'text': '红方加两分。当前比分，红方12，蓝方0。',
          }),
          isTrue,
        );
      } finally {
        await channel.invokeMethod<void>('stop', {'session': 101});
      }
    });
  }

  // Optional local fixtures are never part of an APK or production scoring.
  if (const bool.fromEnvironment('VOICE_TEST_PCM')) {
    testWidgets(
      'Mandarin commands and distractors on the Android CPU',
      (tester) async {
        final root = await getExternalStorageDirectory();
        final folder = Directory('${root!.path}/voice');
        debugPrint('Awaiting PCM test directory ${folder.path}');
        for (var t = 0; t < 60 && !folder.existsSync(); t++) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        final files = folder
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.pcm'))
            .toList();
        expect(files, isNotEmpty);
        final misses = <String>[];
        final wrong = <String>[];
        var positives = 0;
        for (var offset = 0; offset < files.length; offset += 16) {
          final batch = files.skip(offset).take(16).toList();
          final results = await channel.invokeListMethod<List<dynamic>>(
            'recognizeSamples',
            await Future.wait(batch.map((file) => file.readAsBytes())),
          );
          expect(results, hasLength(batch.length));
          for (final (i, file) in batch.indexed) {
            final name = file.uri.pathSegments.last;
            final expected = name.split('_').first;
            final hits = results![i].where((e) => e != 'rejected').toList();
            if (expected != 'ignore') positives++;
            if (hits.isEmpty) {
              if (expected != 'ignore') misses.add(name);
            } else if (hits.length != 1 || hits.single != expected) {
              wrong.add('$name -> $hits');
            }
          }
          debugPrint(
            'Ran ${offset + batch.length}/${files.length} fixtures, ${misses.length} missed, ${wrong.length} wrong',
          );
        }
        debugPrint(
          'Voice fixtures: ${files.length}, expected $positives, missed $misses, wrong $wrong',
        );
        expect(positives, greaterThan(0));
        expect(wrong, isEmpty);
        expect(misses.length / positives, lessThanOrEqualTo(0.05));
      },
      timeout: const Timeout(Duration(minutes: 10)),
    );
  }
}

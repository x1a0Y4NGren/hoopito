import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Run on an isolated Android device with Wi-Fi enabled.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Android duel room serves a verifiable TLS identity', (
    tester,
  ) async {
    const channel = MethodChannel(
      'io.github.x1a0y4ngren.hooptrace/duel_transport',
    );
    final connected = Completer<void>();
    final received = Completer<String>();
    addTearDown(() async {
      await channel.invokeMethod<void>('close');
      channel.setMethodCallHandler(null);
    });
    channel.setMethodCallHandler((call) async {
      if (call.method == 'connected' && !connected.isCompleted) {
        connected.complete();
      }
      if (call.method == 'message' && !received.isCompleted) {
        received.complete(call.arguments as String);
      }
    });

    await tester.runAsync(() async {
      final room = (await channel.invokeMapMethod<String, Object>('host'))!;
      final address = (room['addresses'] as List).first as String;
      final port = room['port'] as int;
      final fingerprint = room['fingerprint'] as String;
      final roots = SecurityContext(withTrustedRoots: false);
      const wait = Duration(seconds: 6);

      await expectLater(
        SecureSocket.connect(address, port, context: roots, timeout: wait),
        throwsA(isA<HandshakeException>()),
      );
      expect(connected.isCompleted, isFalse);

      final socket = await SecureSocket.connect(
        address,
        port,
        context: roots,
        timeout: wait,
        onBadCertificate: (certificate) =>
            sha256.convert(certificate.der).toString() == fingerprint,
      );
      try {
        await connected.future.timeout(wait);
        const message = '{"example":"红方"}';
        final bytes = utf8.encode(message);
        final header = ByteData(4)..setUint32(0, bytes.length);
        socket.add(header.buffer.asUint8List());
        socket.add(bytes);
        await socket.flush();
        expect(await received.future.timeout(wait), message);

        final response = socket.expand((chunk) => chunk).take(4 + bytes.length);
        final frame = response.toList();
        await channel.invokeMethod<void>('send', {'message': message});
        final reply = Uint8List.fromList(await frame.timeout(wait));
        expect(ByteData.sublistView(reply).getUint32(0), bytes.length);
        expect(utf8.decode(reply.sublist(4)), message);
      } finally {
        socket.destroy();
      }
    });
  });
}

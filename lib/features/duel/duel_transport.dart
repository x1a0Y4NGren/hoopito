import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'duel_protocol.dart';

sealed class DuelWireEvent {
  const DuelWireEvent();
}

class DuelWireConnected extends DuelWireEvent {
  const DuelWireConnected();
}

class DuelWireDisconnected extends DuelWireEvent {
  const DuelWireDisconnected();
}

class DuelWireMessage extends DuelWireEvent {
  const DuelWireMessage(this.data);

  final Map<String, dynamic> data;
}

abstract interface class DuelTransport {
  Stream<DuelWireEvent> get events;
  Future<DuelInvite> host();
  Future<void> connect(DuelInvite invite);
  Future<void> send(Map<String, Object?> message);
  Future<void> disconnect();
  Future<void> close();
}

class AndroidDuelTransport implements DuelTransport {
  AndroidDuelTransport() {
    _channel.setMethodCallHandler((call) async {
      if (_events.isClosed) return;
      switch (call.method) {
        case 'connected':
          _events.add(const DuelWireConnected());
        case 'disconnected':
          _events.add(const DuelWireDisconnected());
        case 'message':
          final raw = call.arguments;
          if (raw is! String || raw.length > 8192) return;
          try {
            final decoded = jsonDecode(raw);
            if (decoded is Map<String, dynamic>) {
              _events.add(DuelWireMessage(decoded));
            }
          } on FormatException {
            // The authenticated protocol accepts only JSON objects.
          }
      }
    });
  }

  static const _channel = MethodChannel(
    'io.github.x1a0y4ngren.hooptrace/duel_transport',
  );
  final _events = StreamController<DuelWireEvent>.broadcast();

  @override
  Stream<DuelWireEvent> get events => _events.stream;

  @override
  Future<DuelInvite> host() async {
    final result = await _channel.invokeMapMethod<String, Object?>('host');
    final invite = DuelInvite(
      addresses: (result!['addresses']! as List).cast<String>(),
      port: result['port']! as int,
      fingerprint: result['fingerprint']! as String,
      token: duelSecret(),
    );
    if (DuelInvite.parse(invite.encode()) == null) {
      await close();
      throw StateError('No supported local address');
    }
    return invite;
  }

  @override
  Future<void> connect(DuelInvite invite) async {
    for (final address in invite.addresses) {
      try {
        await _channel.invokeMethod<void>('connect', {
          'address': address,
          'port': invite.port,
          'fingerprint': invite.fingerprint,
        });
        return;
      } on PlatformException {
        // Try the next advertised interface, for example the hotspot gateway.
      }
    }
    throw StateError('Cannot reach host');
  }

  @override
  Future<void> send(Map<String, Object?> message) =>
      _channel.invokeMethod<void>('send', {'message': jsonEncode(message)});

  @override
  Future<void> disconnect() => _channel.invokeMethod<void>('disconnect');

  @override
  Future<void> close() => _channel.invokeMethod<void>('close');

  static Future<Uint8List?> qr(String text) =>
      _channel.invokeMethod<Uint8List>('qr', {'text': text});

  static Future<String?> scan(String prompt) =>
      _channel.invokeMethod<String>('scan', {'prompt': prompt});

  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _events.close();
  }
}

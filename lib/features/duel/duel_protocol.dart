import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:hoopito/core/domain/value_objects/team_side.dart';

const _invitePrefix = 'hoopito-duel:1:';
final _fingerprint = RegExp(r'^[a-f0-9]{64}$');
final _secret = RegExp(r'^[A-Za-z0-9_-]{43}$');
final _requestId = RegExp(
  r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
);

String duelSecret() {
  final random = Random.secure();
  return base64Url
      .encode(List.generate(32, (_) => random.nextInt(256)))
      .replaceFirst('=', '');
}

bool isDuelSecret(Object? value) => value is String && _secret.hasMatch(value);

bool _isLocalIPv4(String value) {
  final ip = InternetAddress.tryParse(value);
  if (ip == null ||
      ip.type != InternetAddressType.IPv4 ||
      ip.address != value) {
    return false;
  }
  final bytes = ip.rawAddress;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168);
}

class DuelInvite {
  const DuelInvite({
    required this.addresses,
    required this.port,
    required this.fingerprint,
    required this.token,
  });

  final List<String> addresses;
  final int port;
  final String fingerprint;
  final String token;

  String encode() =>
      '$_invitePrefix${addresses.join(',')}:$port:$fingerprint:$token';

  static DuelInvite? parse(String input) {
    if (!input.startsWith(_invitePrefix) || input.length > 256) return null;
    final fields = input.substring(_invitePrefix.length).split(':');
    if (fields.length != 4) return null;
    final addresses = fields[0].split(',');
    final port = int.tryParse(fields[1]);
    if (addresses.length > 4 ||
        addresses.toSet().length != addresses.length ||
        !addresses.every(_isLocalIPv4) ||
        port == null ||
        port < 1024 ||
        port > 65535 ||
        !_fingerprint.hasMatch(fields[2]) ||
        !isDuelSecret(fields[3])) {
      return null;
    }
    return DuelInvite(
      addresses: List.unmodifiable(addresses),
      port: port,
      fingerprint: fields[2],
      token: fields[3],
    );
  }
}

TeamSide duelRecipient(TeamSide inputSide, {required bool selfScore}) {
  if (selfScore) return inputSide;
  return inputSide == TeamSide.red ? TeamSide.blue : TeamSide.red;
}

class DuelAward {
  const DuelAward({required this.id, required this.points});

  final String id;
  final int points;

  Map<String, Object> toJson() => {'id': id, 'points': points};

  static DuelAward? parse(Object? input) {
    if (input is! Map || input.length != 2) return null;
    final id = input['id'];
    final points = input['points'];
    if (id is! String ||
        !_requestId.hasMatch(id) ||
        points is! int ||
        points < 1 ||
        points > 3) {
      return null;
    }
    return DuelAward(id: id, points: points);
  }
}

enum DuelPhase { lobby, playing, paused, targetReached, finished }

class DuelBoard {
  const DuelBoard({required this.red, required this.blue, required this.phase});

  const DuelBoard.lobby() : this(red: 0, blue: 0, phase: DuelPhase.lobby);

  final int red;
  final int blue;
  final DuelPhase phase;

  Map<String, Object> toJson() => {
    'red': red,
    'blue': blue,
    'phase': phase.name,
  };

  static DuelBoard? parse(Object? input) {
    if (input is! Map || input.length != 3) return null;
    final red = input['red'];
    final blue = input['blue'];
    final phase = DuelPhase.values
        .where((phase) => phase.name == input['phase'])
        .firstOrNull;
    if (red is! int || red < 0 || blue is! int || blue < 0 || phase == null) {
      return null;
    }
    return DuelBoard(red: red, blue: blue, phase: phase);
  }
}

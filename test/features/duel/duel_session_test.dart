import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';
import 'package:hoopito/features/duel/duel_protocol.dart';
import 'package:hoopito/features/duel/duel_session.dart';
import 'package:hoopito/features/duel/duel_transport.dart';

class _Wire implements DuelTransport {
  final _events = StreamController<DuelWireEvent>.broadcast();
  late _Wire other;
  bool attached = false;
  final messages = <Map<String, Object?>>[];

  @override
  Stream<DuelWireEvent> get events => _events.stream;

  @override
  Future<DuelInvite> host() async => DuelInvite(
    addresses: const ['192.168.1.2'],
    port: 53000,
    fingerprint: List.filled(64, 'a').join(),
    token: duelSecret(),
  );

  @override
  Future<void> connect(DuelInvite invite) async {
    attached = other.attached = true;
    other._events.add(const DuelWireConnected());
    _events.add(const DuelWireConnected());
  }

  @override
  Future<void> send(Map<String, Object?> message) async {
    if (!attached) throw StateError('offline');
    messages.add(message);
    other._events.add(DuelWireMessage(message));
  }

  @override
  Future<void> disconnect() async {
    if (!attached) return;
    attached = other.attached = false;
    _events.add(const DuelWireDisconnected());
    other._events.add(const DuelWireDisconnected());
  }

  @override
  Future<void> close() => disconnect();
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  test(
    'single phone scores both sides and restores without a transport',
    () async {
      final announcements = <DuelAnnouncement>[];
      late final DuelSession local;
      local = DuelSession.singlePhone(
        commit: (side, award) async => DuelBoard(
          red: local.board.red + (side == TeamSide.red ? award.points : 0),
          blue: local.board.blue + (side == TeamSide.blue ? award.points : 0),
          phase: DuelPhase.playing,
        ),
        announce: announcements.add,
      );
      addTearDown(local.dispose);
      expect(local.link, DuelLink.local);
      expect(local.isHost, isTrue);
      expect(local.canScore, isFalse);
      await local.openInvite();
      expect(local.invite, isNull);

      await local.hostAction(
        () async => const DuelBoard(red: 0, blue: 0, phase: DuelPhase.playing),
        requiresReady: true,
      );
      await Future.wait([
        local.addLocalPoints(TeamSide.red, 2),
        local.addLocalPoints(TeamSide.blue, 3),
      ]);
      expect((local.board.red, local.board.blue), (3, 2));
      expect(announcements, [
        (side: TeamSide.blue, points: 2),
        (side: TeamSide.red, points: 3),
      ]);

      local.setVisible(false);
      await local.addLocalPoints(TeamSide.red, 1);
      local.setVisible(true);
      expect((local.board.red, local.board.blue), (3, 2));

      local.restoreHost(local.board, selfScore: true);
      expect(local.canScore, isTrue);
      await local.addLocalPoints(TeamSide.red, 1);
      expect((local.board.red, local.board.blue), (4, 2));
      expect(announcements.last, (side: TeamSide.red, points: 1));
    },
  );

  test('explicit local awards use the selected recipient', () async {
    final announcements = <DuelAnnouncement>[];
    late final DuelSession local;
    local = DuelSession.singlePhone(
      commit: (side, award) async => DuelBoard(
        red: local.board.red + (side == TeamSide.red ? award.points : 0),
        blue: local.board.blue + (side == TeamSide.blue ? award.points : 0),
        phase: DuelPhase.playing,
      ),
      announce: announcements.add,
    );
    addTearDown(local.dispose);
    await local.addLocalRecipientPoints(TeamSide.red, 3);
    expect(announcements, isEmpty);

    const playing = DuelBoard(red: 0, blue: 0, phase: DuelPhase.playing);
    local.restoreHost(playing, selfScore: false);
    await Future.wait([
      local.addLocalRecipientPoints(TeamSide.red, 2),
      local.addLocalRecipientPoints(TeamSide.blue, 3),
    ]);
    expect((local.board.red, local.board.blue), (2, 3));
    expect(announcements, [
      (side: TeamSide.red, points: 2),
      (side: TeamSide.blue, points: 3),
    ]);

    local.restoreHost(local.board, selfScore: true);
    await local.addLocalRecipientPoints(TeamSide.blue, 1);
    await local.addLocalRecipientPoints(TeamSide.red, 0);
    await local.addLocalRecipientPoints(TeamSide.red, 4);
    local.setVisible(false);
    await local.addLocalRecipientPoints(TeamSide.red, 1);
    local.setVisible(true);
    expect((local.board.red, local.board.blue), (2, 4));
    expect(announcements, hasLength(3));
    expect(announcements.last, (side: TeamSide.blue, points: 1));
  });

  late _Wire hostWire;
  late _Wire guestWire;
  late DuelSession host;
  late DuelSession guest;
  late List<DuelAnnouncement> hostVoice;
  late List<DuelAnnouncement> guestVoice;
  late Set<String> applied;

  setUp(() {
    hostWire = _Wire();
    guestWire = _Wire();
    hostWire.other = guestWire;
    guestWire.other = hostWire;
    hostVoice = [];
    guestVoice = [];
    applied = {};
    host = DuelSession(
      hostWire,
      commit: (side, award) async {
        if (!applied.add(award.id)) return null;
        return DuelBoard(
          red: host.board.red + (side == TeamSide.red ? award.points : 0),
          blue: host.board.blue + (side == TeamSide.blue ? award.points : 0),
          phase: DuelPhase.playing,
        );
      },
      announce: hostVoice.add,
    );
    guest = DuelSession(
      guestWire,
      commit: (_, _) => throw StateError('Guest cannot commit'),
      announce: guestVoice.add,
    );
  });

  tearDown(() async {
    host.dispose();
    guest.dispose();
    await hostWire._events.close();
    await guestWire._events.close();
  });

  Future<void> start({bool selfScore = false}) async {
    await host.openInvite();
    await guest.join(host.invite!);
    await _settle();
    expect(host.link, DuelLink.approval);
    expect(guest.canScore, isFalse);
    host.selfScore = selfScore;
    await host.approve();
    await host.hostAction(
      () async => const DuelBoard(red: 0, blue: 0, phase: DuelPhase.playing),
      requiresReady: true,
    );
    await _settle();
    expect(guest.canScore, isTrue);
  }

  test('both players score together under the host rule', () async {
    await start();
    await host.addLocalRecipientPoints(TeamSide.red, 1);
    await guest.addLocalRecipientPoints(TeamSide.blue, 1);
    await Future.wait([host.addPoints(2), guest.addPoints(3)]);
    await _settle();
    expect((host.board.red, host.board.blue), (3, 2));
    expect((guest.board.red, guest.board.blue), (3, 2));
    expect(hostVoice, [
      (side: TeamSide.blue, points: 2),
      (side: TeamSide.red, points: 3),
    ]);
    expect(guestVoice, hostVoice);
    expect(guest.busy, isFalse);
  });

  test(
    'self score and retransmission both use the authenticated role',
    () async {
      await start(selfScore: true);
      await guest.addPoints(3);
      await _settle();
      final request = guestWire.messages.singleWhere(
        (message) => message['type'] == 'score',
      );
      await guestWire.send(request);
      await _settle();
      expect((guest.board.red, guest.board.blue), (0, 3));
      expect(applied, hasLength(1));
      expect(guestVoice, [(side: TeamSide.blue, points: 3)]);
    },
  );

  test('bad invite cannot authorize a score', () async {
    await host.openInvite();
    final expected = host.invite!;
    await guest.join(
      DuelInvite(
        addresses: expected.addresses,
        port: expected.port,
        fingerprint: expected.fingerprint,
        token: duelSecret(),
      ),
    );
    await _settle();
    expect(host.link, DuelLink.inviting);
    expect(guest.link, DuelLink.disconnected);
    expect(applied, isEmpty);
  });

  test(
    'an unauthenticated connection cannot keep the invite occupied',
    () async {
      await host.openInvite();
      final invite = host.invite!;
      // A transport connection alone cannot send a valid heartbeat.
      guestWire.attached = hostWire.attached = true;
      hostWire._events.add(const DuelWireConnected());
      await guestWire.send({'type': 'pong'});
      await _settle();
      expect(hostWire.attached, isFalse);
      expect(host.link, DuelLink.inviting);
      await guest.join(invite);
      await _settle();
      expect(host.link, DuelLink.approval);
    },
  );

  test(
    'background disconnects input and resume does not replay audio',
    () async {
      await start();
      await host.addPoints(2);
      await _settle();
      guest.setVisible(false);
      await _settle();
      await guest.addPoints(3);
      await host.addPoints(3);
      expect((host.board.red, host.board.blue), (0, 2));
      expect(guest.canScore, isFalse);
      guest.setVisible(true);
      await _settle();
      expect(guest.canScore, isTrue);
      expect(guestVoice, hasLength(1));
      await guest.addPoints(1);
      await _settle();
      expect((guest.board.red, guest.board.blue), (1, 2));
    },
  );
}

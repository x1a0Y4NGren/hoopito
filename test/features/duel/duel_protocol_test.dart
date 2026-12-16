import 'package:flutter_test/flutter_test.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';
import 'package:hoopito/features/duel/duel_protocol.dart';

void main() {
  test('round-trips a pinned invitation and rejects non-LAN endpoints', () {
    final invite = DuelInvite(
      addresses: ['192.168.1.23', '10.0.0.3'],
      port: 45321,
      fingerprint: List.filled(64, 'a').join(),
      token: duelSecret(),
    );
    expect(DuelInvite.parse(invite.encode())?.encode(), invite.encode());
    expect(
      DuelInvite.parse(invite.encode().replaceFirst('192.168.1.23', '1.1.1.1')),
      isNull,
    );
    expect(
      DuelInvite.parse(
        invite.encode().replaceFirst(invite.fingerprint, 'unknown'),
      ),
      isNull,
    );
  });

  test('the host assigns the recipient from the authenticated input side', () {
    expect(duelRecipient(TeamSide.red, selfScore: false), TeamSide.blue);
    expect(duelRecipient(TeamSide.blue, selfScore: false), TeamSide.red);
    expect(duelRecipient(TeamSide.blue, selfScore: true), TeamSide.blue);
  });

  test('score request has only a stable ID and a legal single award', () {
    const id = '1ca04d26-ea82-42a9-bd08-d03387635b5a';
    expect(DuelAward.parse({'id': id, 'points': 2})?.points, 2);
    expect(DuelAward.parse({'id': id, 'points': 4}), isNull);
    expect(DuelAward.parse({'id': 'repeat', 'points': 2}), isNull);
    expect(DuelAward.parse({'id': id, 'points': 2, 'side': 'red'}), isNull);
  });

  test('a scoreboard packet preserves scores and terminal state', () {
    const board = DuelBoard(red: 5, blue: 7, phase: DuelPhase.finished);
    expect(DuelBoard.parse(board.toJson())?.toJson(), board.toJson());
    expect(DuelBoard.parse({...board.toJson(), 'red': -1}), isNull);
  });
}

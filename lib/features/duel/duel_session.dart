import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';
import 'package:uuid/uuid.dart';

import 'duel_protocol.dart';
import 'duel_transport.dart';

typedef DuelCommit =
    Future<DuelBoard?> Function(TeamSide recipient, DuelAward award);
typedef DuelAnnouncement = ({TeamSide? side, int points});

enum DuelLink {
  local,
  idle,
  opening,
  inviting,
  approval,
  connected,
  disconnected,
}

/// The host owns the scoreboard. Transport events are untrusted until their
/// one-time invite or the in-memory reconnect token has been accepted.
class DuelSession extends ChangeNotifier {
  DuelSession(
    DuelTransport transport, {
    required this.commit,
    required this.announce,
  }) : _transport = transport,
       _link = DuelLink.idle {
    _subscription = transport.events.listen(_receive);
    _heartbeat = Timer.periodic(const Duration(seconds: 2), (_) => _tick());
  }

  DuelSession.singlePhone({required this.commit, required this.announce})
    : _transport = null,
      _link = DuelLink.local;

  final DuelTransport? _transport;
  final DuelCommit commit;
  final ValueChanged<DuelAnnouncement> announce;
  final _clock = Stopwatch()..start();
  StreamSubscription<DuelWireEvent>? _subscription;
  Timer? _heartbeat;
  Timer? _approveTimeout;
  Timer? _guestTimeout;
  DuelLink _link;
  DuelLink get link => _link;
  bool get isSinglePhone => _link == DuelLink.local;
  bool get ready => isSinglePhone || _link == DuelLink.connected;
  TeamSide? _side;
  TeamSide? get side => _side;
  bool get isHost => isSinglePhone || _side == TeamSide.red;
  DuelInvite? _invite;
  DuelInvite? get invite => _invite;
  bool _selfScore = false;
  bool get selfScore => _selfScore;
  set selfScore(bool value) {
    if (isHost && _board.phase == DuelPhase.lobby && _writes == 0) {
      _selfScore = value;
      _publishBoard();
      _notify();
    }
  }

  DuelBoard _board = const DuelBoard.lobby();
  DuelBoard get board => _board;
  bool _visible = true;
  bool _disposed = false;
  bool _peer = false;
  bool _attempting = false;
  bool _failed = false;
  bool get failed => _failed;
  bool get busy => _writes != 0 || _waitingFor != null;
  String? _waitingFor;
  String? _resumeToken;
  Duration _lastPacket = Duration.zero;
  Duration _inviteDeadline = Duration.zero;
  int _epoch = 0;
  int _writes = 0;
  Future<void> _queue = Future.value();

  bool get canScore => _visible && ready && _board.phase == DuelPhase.playing;

  /// An existing match brings back persisted scores and the original rule.
  void restoreHost(DuelBoard board, {required bool selfScore}) {
    if (_side == TeamSide.blue) return;
    if (!isSinglePhone) _side = TeamSide.red;
    _board = board;
    _selfScore = selfScore;
    _notify();
  }

  Future<void> openInvite() async {
    final transport = _transport;
    if (transport == null || !_visible || _attempting || ready) return;
    _side = TeamSide.red;
    _resumeToken = null;
    _invite = null;
    _peer = false;
    _approveTimeout?.cancel();
    _link = DuelLink.opening;
    _failed = false;
    _attempting = true;
    _notify();
    try {
      await transport.close();
      if (_disposed) return;
      final invite = await transport.host();
      if (_disposed) return;
      _invite = invite;
      _inviteDeadline = _clock.elapsed + const Duration(minutes: 3);
      _link = DuelLink.inviting;
    } on Object {
      if (!_disposed) {
        _failed = true;
        _link = DuelLink.idle;
      }
    } finally {
      _attempting = false;
      _notify();
    }
  }

  Future<void> join(DuelInvite invite) async {
    if (!_visible || _attempting || isHost || _link == DuelLink.connected) {
      return;
    }
    _side = TeamSide.blue;
    _invite = invite;
    _resumeToken = null;
    await _connect();
  }

  Future<void> _connect() async {
    final invite = _invite;
    final transport = _transport;
    if (transport == null ||
        _disposed ||
        !_visible ||
        _attempting ||
        invite == null ||
        _peer) {
      return;
    }
    _attempting = true;
    _failed = false;
    _link = DuelLink.opening;
    _notify();
    try {
      await transport.connect(invite);
    } on Object {
      if (!_disposed) {
        _failed = true;
        _link = DuelLink.disconnected;
      }
    } finally {
      _attempting = false;
      _notify();
    }
  }

  Future<void> approve() async {
    if (_link != DuelLink.approval || !_visible || !_peer || !isHost) return;
    if (_clock.elapsed >= _inviteDeadline) {
      await reject();
      return;
    }
    _invite = null;
    _resumeToken = duelSecret();
    _approveTimeout?.cancel();
    _link = DuelLink.connected;
    _notify();
    await _sendAccepted();
  }

  Future<void> reject() => _disconnect();

  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (!visible && isSinglePhone) _epoch++;
    if (!visible && (_peer || _attempting && !isHost)) {
      unawaited(_disconnect());
    }
    if (visible && _side == TeamSide.blue && _resumeToken != null) {
      unawaited(_connect());
    }
    _notify();
  }

  Future<void> addPoints(int points) async {
    if (isSinglePhone || !canScore || points < 1 || points > 3) return;
    final award = DuelAward(id: const Uuid().v4(), points: points);
    if (isHost) {
      await _score(duelRecipient(TeamSide.red, selfScore: _selfScore), award);
      return;
    }
    if (_waitingFor != null) return;
    _waitingFor = award.id;
    _guestTimeout = Timer(const Duration(seconds: 6), () {
      if (_waitingFor == award.id) unawaited(_disconnect());
    });
    _notify();
    await _send({'type': 'score', 'award': award.toJson()});
  }

  Future<void> addLocalPoints(TeamSide input, int points) =>
      addLocalRecipientPoints(
        duelRecipient(input, selfScore: _selfScore),
        points,
      );

  /// Awards the specified team directly in a single-phone duel.
  Future<void> addLocalRecipientPoints(TeamSide recipient, int points) async {
    if (!isSinglePhone || !canScore || points < 1 || points > 3) return;
    await _score(recipient, DuelAward(id: const Uuid().v4(), points: points));
  }

  /// Start, pause, undo and finish share the same host queue as scored shots.
  Future<void> hostAction(
    Future<DuelBoard?> Function() action, {
    bool requiresReady = false,
    bool announcesUndo = false,
  }) async {
    if (!isHost || !_visible || _writes != 0 || requiresReady && !ready) {
      return;
    }
    await _enqueue(() async {
      final next = await action();
      if (_disposed || next == null) return;
      _board = next;
      if (announcesUndo) {
        const announcement = (side: null, points: 0);
        announce(announcement);
        _publishBoard(announcement: announcement);
      } else {
        _publishBoard();
      }
    });
  }

  Future<void> _score(
    TeamSide recipient,
    DuelAward award, {
    bool fromPeer = false,
  }) async {
    final epoch = _epoch;
    if (canScore && _writes < 8) {
      await _enqueue(() async {
        if (_disposed || !canScore || epoch != _epoch) return;
        final next = await commit(recipient, award);
        if (_disposed || next == null) return;
        _board = next;
        final announcement = (side: recipient, points: award.points);
        if (_visible) announce(announcement);
        _publishBoard(announcement: announcement);
      });
    }
    if (!_disposed &&
        fromPeer &&
        epoch == _epoch &&
        _link == DuelLink.connected) {
      // Duplicate and rejected requests receive the current scoreboard too.
      // Only a newly committed event carries an announcement.
      await _send({'type': 'ack', 'id': award.id, 'board': _board.toJson()});
    }
  }

  Future<void> _enqueue(Future<void> Function() action) {
    if (_writes == 0) _failed = false;
    _writes++;
    _notify();
    _queue = _queue.then((_) async {
      try {
        await action();
      } on Object {
        _failed = true;
      } finally {
        _writes--;
        _notify();
      }
    });
    return _queue;
  }

  void _receive(DuelWireEvent event) {
    if (_disposed) return;
    switch (event) {
      case DuelWireConnected():
        _peer = true;
        _lastPacket = _clock.elapsed;
        _epoch++;
        if (!_visible || _side == null) {
          unawaited(_disconnect());
        } else if (!isHost) {
          _link = DuelLink.approval;
          unawaited(
            _send({
              'type': _resumeToken == null ? 'join' : 'resume',
              'token': _resumeToken ?? _invite!.token,
            }),
          );
        }
        _notify();
      case DuelWireDisconnected():
        _lostPeer();
      case DuelWireMessage(:final data):
        if (!_peer || !_visible) return;
        _lastPacket = _clock.elapsed;
        if (isHost) {
          _receiveAsHost(data);
        } else {
          _receiveAsGuest(data);
        }
    }
  }

  void _receiveAsHost(Map<String, dynamic> message) {
    if (_link != DuelLink.connected) {
      if (message['type'] == 'resume' &&
          _resumeToken != null &&
          message['token'] == _resumeToken) {
        _link = DuelLink.connected;
        _notify();
        unawaited(_sendAccepted());
        return;
      }
      if (_link == DuelLink.inviting &&
          message['type'] == 'join' &&
          _invite != null &&
          _clock.elapsed < _inviteDeadline &&
          message['token'] == _invite!.token) {
        _link = DuelLink.approval;
        _approveTimeout = Timer(const Duration(seconds: 30), () {
          if (_link == DuelLink.approval) unawaited(_disconnect());
        });
        _notify();
        return;
      }
      if (_link == DuelLink.approval && message['type'] == 'ping') {
        unawaited(_send({'type': 'pong'}));
        return;
      }
      if (_link == DuelLink.approval && message['type'] == 'pong') return;
      unawaited(_disconnect());
      return;
    }
    if (message['type'] == 'score') {
      final award = DuelAward.parse(message['award']);
      if (award != null) {
        unawaited(
          _score(
            duelRecipient(TeamSide.blue, selfScore: _selfScore),
            award,
            fromPeer: true,
          ),
        );
      }
    } else if (message['type'] == 'ping') {
      unawaited(_send({'type': 'pong'}));
    }
  }

  void _receiveAsGuest(Map<String, dynamic> message) {
    if (message['type'] == 'ping') {
      unawaited(_send({'type': 'pong'}));
      return;
    }
    final next = DuelBoard.parse(message['board']);
    if (next == null) return;
    switch (message['type']) {
      case 'accepted':
        final token = message['token'];
        final selfScore = message['selfScore'];
        if (_link != DuelLink.approval ||
            token is! String ||
            !isDuelSecret(token) ||
            selfScore is! bool) {
          return;
        }
        _resumeToken = token;
        _selfScore = selfScore;
        _board = next;
        _link = DuelLink.connected;
      case 'sync':
        final selfScore = message['selfScore'];
        if (_link != DuelLink.connected || selfScore is! bool) return;
        final previous = _board;
        _board = next;
        _selfScore = selfScore;
        final points = message['points'];
        final side = TeamSide.values
            .where((side) => side.name == message['side'])
            .firstOrNull;
        if (previous.red != next.red || previous.blue != next.blue) {
          if (points == 0) {
            announce((side: null, points: 0));
          } else if (points is int &&
              points >= 1 &&
              points <= 3 &&
              side != null) {
            announce((side: side, points: points));
          }
        }
      case 'ack':
        if (_link != DuelLink.connected || message['id'] != _waitingFor) return;
        _guestTimeout?.cancel();
        _waitingFor = null;
        _board = next;
      default:
        return;
    }
    _notify();
  }

  Future<void> _sendAccepted() => _send({
    'type': 'accepted',
    'token': _resumeToken,
    'selfScore': _selfScore,
    'board': _board.toJson(),
  });

  void _publishBoard({DuelAnnouncement? announcement}) {
    if (_link != DuelLink.connected) return;
    unawaited(
      _send({
        'type': 'sync',
        'selfScore': _selfScore,
        'board': _board.toJson(),
        if (announcement != null) ...{
          'side': announcement.side?.name,
          'points': announcement.points,
        },
      }),
    );
  }

  Future<void> _send(Map<String, Object?> data) async {
    final transport = _transport;
    if (_disposed || !_peer || transport == null) return;
    final epoch = _epoch;
    try {
      await transport.send(data);
    } on Object {
      if (!_disposed && epoch == _epoch) await _disconnect();
    }
  }

  void _tick() {
    if (_disposed || !_visible) return;
    if (_peer) {
      if (_clock.elapsed - _lastPacket > const Duration(seconds: 6)) {
        unawaited(_disconnect());
      } else if (_link == DuelLink.connected || _link == DuelLink.approval) {
        unawaited(_send({'type': 'ping'}));
      }
    } else if (!isHost && _resumeToken != null) {
      unawaited(_connect());
    } else if (isHost && _invite != null && _clock.elapsed >= _inviteDeadline) {
      _invite = null;
      _link = DuelLink.disconnected;
      _notify();
    }
  }

  Future<void> _disconnect() async {
    final transport = _transport;
    if (transport == null) return;
    _lostPeer();
    try {
      await transport.disconnect();
    } on Object {
      // The local state already disarmed both sending and awarding points.
    }
  }

  void _lostPeer() {
    if (_disposed) return;
    _epoch++;
    _peer = false;
    _approveTimeout?.cancel();
    _guestTimeout?.cancel();
    _waitingFor = null;
    _link = isHost && _invite != null
        ? DuelLink.inviting
        : DuelLink.disconnected;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _heartbeat?.cancel();
    _approveTimeout?.cancel();
    _guestTimeout?.cancel();
    unawaited(_subscription?.cancel());
    unawaited(_transport?.close().catchError((Object _) {}));
    super.dispose();
  }
}

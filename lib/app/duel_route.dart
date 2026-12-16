import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:hoopito/app/app_providers.dart';
import 'package:hoopito/app/design_system/design_system.dart';
import 'package:hoopito/app/duel_shared_calibration.dart';
import 'package:hoopito/app/l10n/app_localizations.dart';
import 'package:hoopito/core/data/commands/match_command_service.dart';
import 'package:hoopito/core/domain/domain_enums.dart';
import 'package:hoopito/core/domain/entities/match_detail.dart';
import 'package:hoopito/core/domain/entities/rule_template.dart';
import 'package:hoopito/core/domain/rules/duel_scoring.dart';
import 'package:hoopito/core/domain/value_objects/team_side.dart';
import 'package:hoopito/features/duel/duel_headset.dart';
import 'package:hoopito/features/duel/duel_protocol.dart';
import 'package:hoopito/features/duel/duel_session.dart';
import 'package:hoopito/features/duel/duel_transport.dart';
import 'package:hoopito/features/scoring/scoring_controller.dart';

class DuelModeRoute extends StatelessWidget {
  const DuelModeRoute({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.duelTitle)),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                ListTile(
                  key: const Key('duel-single-phone'),
                  leading: const Icon(Icons.headphones),
                  title: Text(l10n.duelSinglePhone),
                  subtitle: Text(l10n.duelSingleHelp),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => context.push('/duel/single-phone'),
                ),
                ListTile(
                  key: const Key('duel-two-phones'),
                  leading: const Icon(Icons.phonelink_ring),
                  title: Text(l10n.duelTwoPhones),
                  subtitle: Text(l10n.duelStartHelp),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => context.push('/duel/two-phones'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class DuelRoute extends ConsumerStatefulWidget {
  const DuelRoute({super.key, this.matchId, this.mode = DuelMode.twoPhones});

  final String? matchId;
  final DuelMode mode;

  @override
  ConsumerState<DuelRoute> createState() => _DuelRouteState();
}

enum _ScreenStartChoice { screen, calibrate }

class _DuelRouteState extends ConsumerState<DuelRoute>
    with WidgetsBindingObserver {
  final _target = TextEditingController();
  final _inviteField = TextEditingController();
  late final AndroidDuelTransport? _transport;
  late final DuelSession _session;
  late final DuelHeadset _headset;
  ScoringController? _controller;
  StartMatchCommand? _startIntent;
  FinishMatchCommand? _finishIntent;
  bool _restoring = false;
  bool _scanning = false;
  bool _editingInvite = false;
  bool _confirming = false;
  bool _targetError = false;
  bool _invalidInvite = false;
  bool _allowPop = false;
  bool _listeningTest = false;
  bool _diagnostic = false;
  bool _scopedVisible = true;
  bool _showHeadsetSetup = false;
  bool _wasSharedCalibrationActive = false;
  String? _language;
  String? _displayedInvite;
  Future<Uint8List?>? _qr;

  AppLocalizations get _l10n => AppLocalizations.of(context)!;
  bool get _singlePhone => widget.mode == DuelMode.singlePhone;
  bool get _canStart =>
      _scopedVisible &&
      !_confirming &&
      !_session.busy &&
      _session.isHost &&
      _session.ready &&
      _session.board.phase == DuelPhase.lobby &&
      !_showHeadsetSetup &&
      !_headset.sharedCalibrationActive &&
      _headset.step == null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _transport = _singlePhone ? null : AndroidDuelTransport();
    void announce(DuelAnnouncement value) =>
        unawaited(_headset.announce(value));
    final transport = _transport;
    _session = transport == null
        ? DuelSession.singlePhone(commit: _commitScore, announce: announce)
        : DuelSession(transport, commit: _commitScore, announce: announce);
    _session.addListener(_sessionChanged);
    _headset = DuelHeadset(
      sharedPair: _singlePhone,
      score: (points) {
        if (!_confirming) unawaited(_session.addPoints(points));
      },
      sharedScore: (recipient, points) {
        if (!_confirming && !_showHeadsetSetup) {
          unawaited(_session.addLocalRecipientPoints(recipient, points));
        }
      },
    )..addListener(_headsetChanged);
    unawaited(_headset.setVisible(true));
    final matchId = widget.matchId;
    if (matchId != null) {
      _restoring = true;
      unawaited(_restore(matchId));
    }
  }

  Future<void> _restore(String matchId) async {
    try {
      final detail = await ref
          .read(matchRepositoryProvider)
          .getMatchDetail(matchId);
      if (!mounted) return;
      if (detail == null ||
          !detail.match.isDuel ||
          detail.match.lifecycle != MatchLifecycle.active) {
        return;
      }
      _installController(detail);
      _session.restoreHost(
        _currentBoard(),
        selfScore: detail.match.duelSelfScore,
      );
      if (!_singlePhone && _scopedVisible) await _session.openInvite();
    } on Object {
      if (mounted) _showMessage(_l10n.actionFailedRetry);
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  void _installController(MatchDetail detail) {
    _controller = ScoringController.fromCommittedProjection(
      detail,
      ref.read(matchCommandServiceProvider),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final language = Localizations.localeOf(context).languageCode;
    if (language != _language) {
      _language = language;
      unawaited(_headset.refresh(language));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_allowPop) return;
    final visible = state == AppLifecycleState.resumed;
    if (visible == _scopedVisible) return;
    _scopedVisible = visible;
    if (!visible) {
      _listeningTest = false;
      _showHeadsetSetup = false;
    }
    unawaited(
      _headset.setVisible(
        visible && _session.board.phase != DuelPhase.finished,
      ),
    );
    // The native QR camera temporarily covers the lobby.
    if (!_scanning) _session.setVisible(visible);
    if (visible && _language != null) unawaited(_headset.refresh(_language!));
  }

  void _sessionChanged() {
    if (!mounted) return;
    final encoded = _session.invite?.encode();
    if (encoded != _displayedInvite) {
      _displayedInvite = encoded;
      _qr = _session.isHost && encoded != null
          ? AndroidDuelTransport.qr(encoded).catchError((Object _) => null)
          : null;
    }
    if (_session.board.phase == DuelPhase.finished) {
      _showHeadsetSetup = false;
      unawaited(_headset.setVisible(false));
    }
    setState(() {});
  }

  void _headsetChanged() {
    if (!mounted) return;
    final calibrating = _headset.sharedCalibrationActive;
    final calibrationEnded = _wasSharedCalibrationActive && !calibrating;
    setState(() {
      _wasSharedCalibrationActive = calibrating;
      if (calibrating) _showHeadsetSetup = false;
      if (!_headset.headphone ||
          !_headset.voiceReady ||
          (_diagnostic ? !_headset.diagnostics : !_headset.supported)) {
        _listeningTest = false;
      }
    });
    if (calibrationEnded && _scopedVisible) {
      final message = _headset.sharedSwipeFailed
          ? _l10n.duelSharedVolumeFailed
          : _headset.failed
          ? _l10n.duelSharedCalibrationFailed
          : _headset.diagnosticPassed
          ? _l10n.duelSharedDiagnosticPassed
          : null;
      if (message != null) _showMessage(message);
    }
  }

  DuelBoard _currentBoard({bool finished = false}) {
    final state = _controller!.state;
    return DuelBoard(
      red: state.score.redScore,
      blue: state.score.blueScore,
      phase: finished
          ? DuelPhase.finished
          : state.decision != null
          ? DuelPhase.targetReached
          : state.isManuallyPaused
          ? DuelPhase.paused
          : DuelPhase.playing,
    );
  }

  Future<DuelBoard?> _commitScore(TeamSide side, DuelAward award) async {
    final controller = _controller;
    if (controller == null || _confirming || !_scopedVisible) return null;
    final committed = await controller.recordDuelScoreCommitted(
      side: side,
      points: award.points,
      requestId:
          '${duelRecipient(side, selfScore: _session.selfScore).name}-${award.id}',
    );
    return committed && mounted ? _currentBoard() : null;
  }

  Future<void> _start() async {
    if (!_canStart) return;
    final raw = _target.text.trim();
    final target = int.tryParse(raw);
    if (raw.isNotEmpty && (target == null || target < 1 || target > 999)) {
      setState(() => _targetError = true);
      return;
    }
    setState(() => _targetError = false);
    FocusManager.instance.primaryFocus?.unfocus();
    if (_singlePhone && !_headset.enabled) {
      final choice = await _confirmScreenStart();
      if (!mounted || !_canStart) return;
      if (choice == _ScreenStartChoice.calibrate) {
        _openSharedHeadsetSetup();
        return;
      }
      if (choice != _ScreenStartChoice.screen) return;
    }
    await _session.hostAction(() async {
      final red = _l10n.duelRed;
      final blue = _l10n.duelBlue;
      final rule = RuleTemplate(
        id: 'duel',
        name: _l10n.duelTitle,
        scoreButtons: const [1, 2, 3],
        scoringConvention: ScoringConvention.standard,
        targetScore: target,
      );
      final intent = _startIntent ??= StartMatchCommand(
        redName: red,
        blueName: blue,
        ruleTemplate: rule,
        recordingMode: RecordingMode.simple,
        isDuel: true,
        duelSelfScore: _session.selfScore,
        duelMode: widget.mode,
      );
      final projection = await ref
          .read(matchCommandServiceProvider)
          .start(intent);
      if (!mounted) return null;
      _installController(projection);
      return _currentBoard();
    }, requiresReady: true);
  }

  Future<_ScreenStartChoice?> _confirmScreenStart() async {
    setState(() => _confirming = true);
    try {
      return await showDialog<_ScreenStartChoice>(
        context: context,
        builder: (context) => AlertDialog(
          key: const Key('duel-screen-start-dialog'),
          scrollable: true,
          title: Text(_l10n.duelScreenStartTitle),
          content: Text(_l10n.duelScreenStartBody),
          actions: [
            TextButton(
              key: const Key('duel-screen-start-calibrate'),
              onPressed: () =>
                  Navigator.of(context).pop(_ScreenStartChoice.calibrate),
              child: Text(_l10n.duelCalibrateShortcut),
            ),
            FilledButton(
              key: const Key('duel-screen-start-confirm'),
              onPressed: () =>
                  Navigator.of(context).pop(_ScreenStartChoice.screen),
              child: Text(_l10n.duelScreenStartAction),
            ),
          ],
        ),
      );
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  void _openSharedHeadsetSetup() {
    if (!_scopedVisible || _confirming || _session.busy) return;
    setState(() => _showHeadsetSetup = true);
    final language = _language;
    if (language != null) unawaited(_headset.refresh(language));
  }

  Future<void> _undo() async {
    await _session.hostAction(() async {
      final undo = _session.board.phase == DuelPhase.targetReached
          ? _controller!.undoTargetScoreCommitted
          : _controller!.undoLastScoringActionCommitted;
      return await undo() && mounted ? _currentBoard() : null;
    }, announcesUndo: true);
  }

  Future<void> _pauseOrResume() async {
    await _session.hostAction(() async {
      final controller = _controller!;
      final committed = controller.state.isManuallyPaused
          ? await controller.resumeCommitted()
          : await controller.pauseCommitted();
      return committed && mounted ? _currentBoard() : null;
    });
  }

  Future<void> _continue() async {
    await _session.hostAction(() async {
      final controller = _controller!;
      final detail = await ref
          .read(matchCommandServiceProvider)
          .continueMatch(
            ContinueMatchCommand(
              matchId: controller.state.matchId,
              occurredAt: DateTime.now().toUtc(),
            ),
          );
      if (!mounted) return null;
      controller.replaceCommittedProjection(detail);
      return _currentBoard();
    }, requiresReady: true);
  }

  Future<void> _finish() async {
    if (!await _confirm(_l10n.finishMatch) || !mounted) return;
    await _session.hostAction(() async {
      final controller = _controller!;
      final board = _currentBoard();
      final previous = _finishIntent;
      final intent =
          previous != null &&
              previous.expectedRedScore == board.red &&
              previous.expectedBlueScore == board.blue
          ? previous
          : FinishMatchCommand(
              matchId: controller.state.matchId,
              endedAt: DateTime.now().toUtc(),
              confirmFinalScore: true,
              expectedRedScore: board.red,
              expectedBlueScore: board.blue,
              trackingCoverage: TrackingCoverage.scoresOnly,
            );
      _finishIntent = intent;
      final backup = ref.read(automaticBackupServiceProvider);
      await ref.read(matchCommandServiceProvider).finish(intent);
      unawaited(backup.runAfterMatchFinish().catchError((Object _) => null));
      return mounted ? _currentBoard(finished: true) : null;
    });
  }

  Future<bool> _confirm(String title, {String? body}) async {
    if (_confirming) return false;
    setState(() => _confirming = true);
    try {
      return await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(title),
              content: body == null ? null : Text(body),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: Text(_l10n.cancelAction),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  child: Text(title),
                ),
              ],
            ),
          ) ??
          false;
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _leave() async {
    if (_headset.sharedCalibrationActive) {
      await _headset.stop();
      return;
    }
    if (_showHeadsetSetup) {
      setState(() {
        _showHeadsetSetup = false;
        _listeningTest = false;
      });
      return;
    }
    if (_session.link == DuelLink.idle ||
        _singlePhone && _session.board.phase == DuelPhase.lobby ||
        _session.board.phase == DuelPhase.finished ||
        await _confirm(
          _l10n.duelLeave,
          body: _singlePhone ? _l10n.duelLocalLeaveHelp : _l10n.duelLeaveHelp,
        )) {
      if (!mounted) return;
      setState(() => _allowPop = true);
      _scopedVisible = false;
      _session.setVisible(false);
      unawaited(_headset.setVisible(false));
      if (_session.board.phase == DuelPhase.lobby && context.canPop()) {
        context.pop();
      } else {
        context.go('/');
      }
    }
  }

  Future<void> _scan() async {
    setState(() => _scanning = true);
    String? code;
    try {
      code = await AndroidDuelTransport.scan(_l10n.duelInviteCode);
    } on PlatformException {
      if (mounted) _showMessage(_l10n.duelPairError);
    } on MissingPluginException {
      if (mounted) _showMessage(_l10n.duelPairError);
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
    if (mounted && code != null) await _join(code);
  }

  Future<void> _join(String code) async {
    final invite = DuelInvite.parse(code.trim());
    setState(() => _invalidInvite = invite == null);
    if (invite != null) await _session.join(invite);
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final board = _session.board;
    final hasMatch = board.phase != DuelPhase.lobby;
    final active = ref.watch(activeMatchProvider);
    final canEnter =
        active.hasValue && !active.hasError && active.valueOrNull == null;
    final calibrating = _headset.sharedCalibrationActive;
    final showHeadsetShortcut =
        _singlePhone &&
        !calibrating &&
        !_showHeadsetSetup &&
        hasMatch &&
        board.phase != DuelPhase.finished;
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) unawaited(_leave());
      },
      child: Scaffold(
        appBar: AppBar(
          leading: BackButton(onPressed: _leave),
          title: Text(
            calibrating
                ? _l10n.duelCalibrateShortcut
                : _showHeadsetSetup
                ? _l10n.duelHeadset
                : _l10n.duelTitle,
          ),
          actions: [if (showHeadsetShortcut) _sharedHeadsetShortcut()],
        ),
        body: SafeArea(
          child: calibrating
              ? _sharedHeadsetView(DuelSharedCalibration(headset: _headset))
              : _showHeadsetSetup
              ? _sharedHeadsetView(_headsetControls())
              : Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: ListView(
                      padding: const EdgeInsets.all(24),
                      children: [
                        if (_restoring || active.isLoading && !hasMatch)
                          const Center(child: CircularProgressIndicator())
                        else if (widget.matchId != null && _controller == null)
                          Text(_l10n.routeMatchNotActiveBody)
                        else if (!canEnter && !hasMatch)
                          Text(
                            active.hasError
                                ? _l10n.actionFailedRetry
                                : _l10n.duelActiveGate,
                          )
                        else ...[
                          if (hasMatch) _scoreboard(board),
                          if (!_singlePhone)
                            _connectionControls()
                          else if (_session.failed)
                            _connectionLabel(_l10n.duelMatchError),
                          if (_session.ready && board.phase == DuelPhase.lobby)
                            _lobbyControls(),
                          if (hasMatch) _matchControls(board),
                          if (!_singlePhone &&
                              _session.ready &&
                              board.phase != DuelPhase.finished)
                            _headsetControls(),
                        ],
                      ],
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  Widget _sharedHeadsetShortcut() {
    final enabled = _headset.enabled;
    final label = enabled
        ? _l10n.duelHeadsetEnabledShortcut
        : _l10n.duelCalibrateShortcut;
    final hint = enabled ? label : _l10n.duelCalibrateShortcutHint;
    final icon = Icon(enabled ? Icons.headphones : Icons.headphones_outlined);
    final onPressed = _session.busy || _confirming
        ? null
        : _openSharedHeadsetSetup;
    final width = MediaQuery.sizeOf(context).width;
    final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
    final shortLabel = Localizations.localeOf(context).languageCode == 'zh';
    const key = Key('duel-headset-shortcut');
    if (largeText || width < (shortLabel ? 360 : 480)) {
      return IconButton(
        key: key,
        tooltip: hint,
        icon: icon,
        onPressed: onPressed,
      );
    }
    return Tooltip(
      message: hint,
      excludeFromSemantics: enabled,
      child: TextButton.icon(
        key: key,
        style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
        onPressed: onPressed,
        icon: icon,
        label: Text(label),
      ),
    );
  }

  Widget _sharedHeadsetView(Widget content) => LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: math.max(0, constraints.maxHeight - 48),
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: content,
          ),
        ),
      ),
    ),
  );

  Widget _connectionControls() {
    if (_session.board.phase == DuelPhase.finished) return const SizedBox();
    final link = _session.link;
    final isHost = _session.isHost;
    final canJoin =
        !isHost && (link == DuelLink.idle || link == DuelLink.disconnected);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        if (link == DuelLink.idle) Text(_l10n.duelStartHelp),
        if (link == DuelLink.opening) _connectionLabel(_l10n.duelOpening),
        if (link == DuelLink.connected) _connectionLabel(_l10n.duelReady),
        if (link == DuelLink.disconnected)
          _connectionLabel(_l10n.duelReconnect),
        if (_session.failed)
          Text(
            _session.link == DuelLink.connected
                ? _l10n.duelMatchError
                : _l10n.duelPairError,
          ),
        if (link == DuelLink.inviting) ...[
          Text(_l10n.duelInviteHelp),
          FutureBuilder<Uint8List?>(
            future: _qr,
            builder: (context, data) => switch (data.data) {
              final bytes? => Center(
                child: Image.memory(bytes, width: 192, height: 192),
              ),
              null => const SizedBox(),
            },
          ),
          OutlinedButton.icon(
            onPressed: _displayedInvite == null
                ? null
                : () async {
                    await Clipboard.setData(
                      ClipboardData(text: _displayedInvite!),
                    );
                    if (mounted) _showMessage(_l10n.duelInviteCopied);
                  },
            icon: const Icon(Icons.copy),
            label: Text(_l10n.duelCopy),
          ),
        ],
        if (link == DuelLink.approval)
          _connectionLabel(isHost ? _l10n.duelHostApprove : _l10n.duelWaiting),
        if (link == DuelLink.approval && isHost)
          Wrap(
            spacing: 12,
            children: [
              FilledButton(
                onPressed: _session.approve,
                child: Text(_l10n.duelApprove),
              ),
              OutlinedButton(
                onPressed: _session.reject,
                child: Text(_l10n.duelReject),
              ),
            ],
          ),
        if ((link == DuelLink.idle && _session.side == null) ||
            isHost && (link == DuelLink.idle || link == DuelLink.disconnected))
          FilledButton.icon(
            key: const Key('duel-host'),
            onPressed: _session.openInvite,
            icon: const Icon(Icons.group_add_outlined),
            label: Text(isHost ? _l10n.duelNewInvite : _l10n.duelHost),
          ),
        if (canJoin) ...[
          OutlinedButton.icon(
            key: const Key('duel-join'),
            onPressed: _scanning ? null : _scan,
            icon: const Icon(Icons.qr_code_scanner),
            label: Text(_l10n.duelJoin),
          ),
          if (!_editingInvite)
            TextButton(
              onPressed: () => setState(() => _editingInvite = true),
              child: Text(_l10n.duelPaste),
            )
          else ...[
            TextField(
              controller: _inviteField,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: _l10n.duelInviteCode,
                errorText: _invalidInvite ? _l10n.duelPairError : null,
              ),
              onSubmitted: _join,
            ),
            FilledButton(
              onPressed: () => _join(_inviteField.text),
              child: Text(_l10n.duelPaste),
            ),
          ],
        ],
      ],
    );
  }

  Widget _connectionLabel(String text) =>
      Semantics(liveRegion: true, child: Text(text));

  String _team(TeamSide side) =>
      side == TeamSide.red ? _l10n.duelRed : _l10n.duelBlue;

  Widget _lobbyControls() {
    final side = _session.side;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        const SizedBox(height: 12),
        if (_singlePhone)
          Text(_l10n.duelSingleHelp)
        else if (side != null)
          Text(_l10n.duelYourSide(_team(side))),
        Text(_l10n.duelScoreOnly),
        if (!_session.isHost) Text(_l10n.duelGuestWait),
        if (_session.isHost) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final self in [false, true])
                ChoiceChip(
                  label: Text(self ? _l10n.duelSelf : _l10n.duelOpponent),
                  selected: _session.selfScore == self,
                  onSelected: _session.busy
                      ? null
                      : (selected) {
                          if (selected) {
                            _startIntent = null;
                            _session.selfScore = self;
                          }
                        },
                ),
            ],
          ),
          TextField(
            key: const Key('duel-target'),
            controller: _target,
            keyboardType: TextInputType.number,
            enabled: !_session.busy,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            onChanged: (_) => _startIntent = null,
            decoration: InputDecoration(
              labelText: _l10n.pregameTargetScore,
              helperText: _l10n.duelTargetHelp,
              errorText: _targetError ? _l10n.duelTargetError : null,
            ),
          ),
          FilledButton(
            key: const Key('duel-start'),
            onPressed: _canStart ? _start : null,
            child: Text(_l10n.startScoring),
          ),
          if (_singlePhone)
            OutlinedButton.icon(
              onPressed: _canStart ? _openSharedHeadsetSetup : null,
              icon: const Icon(Icons.headphones_outlined),
              label: Text(
                _headset.enabled
                    ? _l10n.duelHeadsetEnabledShortcut
                    : _l10n.duelCalibrateShortcut,
              ),
            ),
        ],
      ],
    );
  }

  Widget _scoreboard(DuelBoard board) {
    final editorial = editorialThemeOf(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Semantics(
        container: true,
        liveRegion: true,
        child: Row(
          children: [
            for (final side in TeamSide.values)
              Expanded(
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        Text(_team(side)),
                        FittedBox(
                          child: ScoreNumeral(
                            value: side == TeamSide.red
                                ? board.red
                                : board.blue,
                            color: side == TeamSide.red
                                ? editorial.teamRed
                                : editorial.teamBlue,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _matchControls(DuelBoard board) {
    final phase = board.phase;
    final side = _session.side;
    final enabled = !_confirming && !_session.busy && _headset.step == null;
    final controller = _controller;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        const SizedBox(height: 8),
        if (!_singlePhone && side != null)
          Text(_l10n.duelYourSide(_team(side))),
        if (phase == DuelPhase.paused) Text(_l10n.duelPaused),
        if (phase == DuelPhase.targetReached)
          Text(
            _singlePhone
                ? _l10n.duelLocalTargetReached
                : _l10n.duelTargetReached,
          ),
        if (phase == DuelPhase.finished) Text(_l10n.duelFinished),
        if (phase == DuelPhase.playing)
          for (final input in _singlePhone ? TeamSide.values : [side!])
            _scoreControls(input, enabled && _session.canScore),
        if (controller != null && phase != DuelPhase.finished)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton(
                key: const Key('duel-undo'),
                onPressed: enabled && (board.red != 0 || board.blue != 0)
                    ? _undo
                    : null,
                child: Text(_l10n.scoringUndo),
              ),
              if (phase == DuelPhase.targetReached &&
                  controller.state.decision?.canContinue == true)
                OutlinedButton(
                  onPressed: enabled && _session.ready ? _continue : null,
                  child: Text(_l10n.duelResume),
                ),
              if (phase == DuelPhase.playing || phase == DuelPhase.paused)
                OutlinedButton(
                  onPressed:
                      enabled && (phase == DuelPhase.playing || _session.ready)
                      ? _pauseOrResume
                      : null,
                  child: Text(
                    phase == DuelPhase.paused
                        ? _l10n.duelResume
                        : _l10n.duelPause,
                  ),
                ),
              OutlinedButton(
                key: const Key('duel-finish'),
                onPressed:
                    enabled && controller.state.decision?.canFinish != false
                    ? _finish
                    : null,
                child: Text(_l10n.finishMatch),
              ),
            ],
          ),
        if (controller != null && phase == DuelPhase.finished)
          FilledButton(
            onPressed: () =>
                context.replace('/matches/${controller.state.matchId}/summary'),
            child: Text(_l10n.duelDone),
          ),
      ],
    );
  }

  Widget _scoreControls(TeamSide input, bool enabled) {
    final recipient = duelRecipient(input, selfScore: _session.selfScore);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        if (_singlePhone)
          Text(
            _l10n.duelPlayerControls(_team(input)),
            style: Theme.of(context).textTheme.titleSmall,
          ),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (var points = 1; points <= 3; points++)
              FilledButton(
                key: ValueKey(
                  _singlePhone
                      ? 'duel-score-${input.name}-$points'
                      : 'duel-score-$points',
                ),
                style: FilledButton.styleFrom(minimumSize: const Size(96, 56)),
                onPressed: !enabled
                    ? null
                    : _singlePhone
                    ? () => _session.addLocalPoints(input, points)
                    : () => _session.addPoints(points),
                child: Text(_l10n.duelAward(_team(recipient), points)),
              ),
          ],
        ),
      ],
    );
  }

  String? get _headsetGesture => switch (_headset.expectedGesture) {
    1 => _l10n.duelSingle,
    2 => _l10n.duelDouble,
    3 => _l10n.duelTriple,
    _ => null,
  };

  Widget _headsetControls() {
    final headset = _headset;
    final label = headset.enabled
        ? (_singlePhone ? _l10n.duelSharedHeadsetOn : _l10n.duelHeadsetOn)
        : headset.failed
        ? (headset.sharedSwipeFailed
              ? _l10n.duelSharedVolumeFailed
              : _singlePhone
              ? _l10n.duelSharedCalibrationFailed
              : _l10n.duelCalibrationFailed)
        : headset.diagnosticPassed
        ? (_singlePhone
              ? _l10n.duelSharedDiagnosticPassed
              : _l10n.duelDiagnosticPassed)
        : _l10n.duelHeadsetOff;
    final gesture = _headsetGesture;
    return Padding(
      padding: const EdgeInsets.only(top: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          if (!_singlePhone)
            Text(
              _l10n.duelHeadset,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          if (gesture == null) Text(label),
          if (gesture != null)
            _connectionLabel(_l10n.duelGesture(headset.step! + 1, gesture))
          else if (!headset.headphone)
            Text(_l10n.duelHeadsetMissing)
          else if (!headset.voiceReady)
            Text(_l10n.duelVoiceUnavailable)
          else if (!headset.supported)
            Text(
              _singlePhone
                  ? _l10n.duelSharedHeadsetUnsupported
                  : _l10n.duelHeadsetUnsupported,
            ),
          if (_singlePhone && _listeningTest) Text(_l10n.duelListenTogether),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (headset.headphone && headset.voiceReady && gesture == null)
                OutlinedButton.icon(
                  onPressed: headset.hearTest,
                  icon: const Icon(Icons.volume_up_outlined),
                  label: Text(_l10n.duelTestAudio),
                ),
              if (headset.enabled || gesture != null)
                TextButton(
                  onPressed: _singlePhone
                      ? () {
                          unawaited(headset.stop());
                          setState(() => _showHeadsetSetup = false);
                        }
                      : headset.stop,
                  child: Text(_l10n.duelUseScreen),
                )
              else if (headset.headphone && headset.voiceReady) ...[
                if (!_listeningTest &&
                    (headset.supported || headset.diagnostics))
                  TextButton(
                    onPressed: () {
                      setState(() {
                        _diagnostic = !headset.supported;
                        _listeningTest = true;
                      });
                      unawaited(headset.hearTest());
                    },
                    child: Text(
                      headset.supported
                          ? _l10n.duelCalibrate
                          : _l10n.duelDiagnostic,
                    ),
                  ),
                if (_listeningTest)
                  FilledButton(
                    onPressed: () {
                      setState(() => _listeningTest = false);
                      unawaited(headset.calibrate(diagnostic: _diagnostic));
                    },
                    child: Text(
                      _singlePhone ? _l10n.duelBothHeard : _l10n.duelHeard,
                    ),
                  ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _session.removeListener(_sessionChanged);
    _headset.removeListener(_headsetChanged);
    _session.dispose();
    _headset.dispose();
    unawaited(_transport?.dispose());
    _controller?.dispose();
    _target.dispose();
    _inviteField.dispose();
    super.dispose();
  }
}

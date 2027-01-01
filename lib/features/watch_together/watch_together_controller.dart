// lib/features/watch_together/watch_together_controller.dart
import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import '../auth/auth_cubit.dart';
import '../../core/di/injector.dart';
import '../../core/ui/global_messenger.dart';
import 'chat_pop_sound.dart';
import 'model/room_state.dart';
import 'sync_math.dart';
import 'ui/party_player_route.dart';
import 'watch_room_service.dart';

class WatchTogetherController extends ChangeNotifier {
  static const bool isEnabled = true;

  WatchTogetherController(this._svc);
  final WatchRoomService _svc;

  RoomState? room;
  RoomRole role = RoomRole.none;
  List<RoomParticipant> participants = const [];
  List<RoomMessage> messages = const [];
  bool synced = true;

  // Provided by the player integration (Task 6).
  void Function(bool playing, Duration pos, double rate)? onApplyRemote;
  Duration Function()? localPosition;
  void Function(RoomState room)? onEpisodeChange; // client must (re)load episode

  /// Navigator key for M3 navigation from outside the widget tree.
  final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  /// Current room mode: 'lobby' when no player is attached, 'playing' when one is.
  String get mode => room?.mode ?? 'lobby';

  /// Bind the controller to the currently-active player. Replaces any prior
  /// binding (only one player is attached at a time). Host marks the room
  /// playing and broadcasts the full content descriptor so viewers know what
  /// to launch; the existing broadcast/heartbeat path takes over from there.
  void attachPlayer({
    required Duration Function() localPosition,
    required void Function(bool playing, Duration pos, double rate) onApplyRemote,
    required void Function(RoomState room) onEpisodeChange,
    Map<String, dynamic>? content,
  }) {
    if (!isEnabled) return;
    this.localPosition = localPosition;
    this.onApplyRemote = onApplyRemote;
    this.onEpisodeChange = onEpisodeChange;
    if (isHost) {
      // Opening a player means the host has started playback. Seed the room as
      // playing at the live position so viewers follow immediately and the 4s
      // heartbeat starts. Without this, `playing` stayed false until the host
      // tapped pause/play, so no heartbeat was sent and the viewer sat paused
      // at 0:00 even after the show opened.
      _writeHost(
        playing: true,
        positionMs: localPosition().inMilliseconds,
        extra: {'mode': 'playing', ...?content},
      );
    }
    _startBufferingCheck();
  }

  /// Unbind on player close. Host returns the room to the lobby (idle) state.
  void detachPlayer() {
    localPosition = null;
    onApplyRemote = null;
    onEpisodeChange = null;
    _bufferingCheck?.cancel();
    _bufferingCheck = null;
    _bufferingSince = null;
    _bufferingPeerName = null;
    _lastBufferingPeer = null;
    if (isHost && room != null) _writeHost(extra: {'mode': 'lobby'});
  }

  StreamSubscription<RoomState>? _roomSub;
  StreamSubscription<void>? _partSub;
  StreamSubscription<RoomMessage>? _msgSub;
  Timer? _hostBeat;
  String? _lastEpisodeId;
  int? _joinedAt;
  bool _wantsControl = false;
  bool _disposed = false;

  // Viewer follow-navigation state (unused for the host).
  String? _viewerStageKey;
  bool _viewerPlayerUp = false;

  // Network/buffering detection: while the room is playing, if this device's
  // position falls more than 5s behind the host's expected position for a
  // continuous 10s, this device is the one with the network issue. All
  // devices then pause (playing:false + bufferingPeer name) and show
  // "X facing network issue"; when the position catches up again, the flag
  // is cleared and playback resumes together.
  Timer? _bufferingCheck;
  DateTime? _bufferingSince;
  String? _bufferingPeerName;

  // Host-side buffering mirror: the last bufferingPeer value we applied to the
  // local player, so we pause/resume the host exactly once per incident.
  String? _lastBufferingPeer;

  // Join/leave sound tracking: participants seen on the previous refresh.
  Set<String> _knownParticipantIds = <String>{};
  bool _participantsSeeded = false;

  // Remote "host left" ending must only run once.
  bool _endingHandled = false;

  String get _meName {
    final n = sl<AuthCubit>().state.user?.name ?? '';
    return n.trim().isNotEmpty ? n.trim() : 'this device';
  }

  void _startBufferingCheck() {
    _bufferingCheck?.cancel();
    _bufferingCheck = Timer.periodic(const Duration(seconds: 2), (_) {
      _checkBuffering();
    });
  }

  void _checkBuffering() {
    final r = room;
    if (r == null) return;
    // Only look for a NEW network issue while the room is actually playing.
    // Once flagged (room paused at our anchor) we keep checking so we can
    // detect recovery and resume everyone together.
    if (!r.playing && _bufferingPeerName == null) {
      _bufferingSince = null;
      return;
    }
    final expected = expectedPosition(r, _now);
    final local = localPosition?.call();
    if (local == null) return;
    if (expected - local > const Duration(seconds: 5)) {
      if (_bufferingSince == null) _bufferingSince = DateTime.now();
      if (_bufferingSince != null &&
          DateTime.now().difference(_bufferingSince!) >
              const Duration(seconds: 10) &&
          _bufferingPeerName == null) {
        _bufferingPeerName = _meName;
        // Anchor the pause on the host's expected position (not the stale
        // room.positionMs) so every device freezes at the same spot.
        _writeHost(
          playing: false,
          positionMs: expected.inMilliseconds,
          extra: {'bufferingPeer': _bufferingPeerName},
        );
      }
    } else {
      _bufferingSince = null;
      if (_bufferingPeerName != null) {
        _bufferingPeerName = null;
        _writeHost(extra: {'bufferingPeer': null});
        _writeHost(playing: true);
      }
    }
  }

  // Every device gets its own Watch Party id. Never use the account id here:
  // host and viewer are often signed in to the SAME account (or different
  // profiles of it), and sharing an id makes the viewer overwrite the host's
  // roster entry and even promote itself to host when the room updates.
  static final String _partyUid = () {
    final r = Random.secure();
    final rand = List.generate(
      4,
      (_) => r.nextInt(1 << 16).toRadixString(16).padLeft(4, '0'),
    ).join();
    return 'u${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}$rand';
  }();

  String get _uid => _partyUid;

  String get _uname {
    final n = sl<AuthCubit>().state.user?.name ?? '';
    final base = n.trim().isNotEmpty ? n.trim() : 'Guest';
    final tail = _partyUid.substring(_partyUid.length - 4).toUpperCase();
    return '$base · $tail';
  }
  bool get isHost => role == RoomRole.host;
  bool get canControl => isHost;
  int get _now => DateTime.now().millisecondsSinceEpoch;

  Future<void> host(RoomState initial) async {
    if (!isEnabled) return;
    if (room != null) return;
    final created = await _svc.createRoom(initial.copyWith(
        hostId: _uid, hostName: _uname, updatedAt: _now, status: 'active'));
    room = created;
    role = RoomRole.host;
    _lastEpisodeId = created.episodeId;
    // Show the party bar immediately — don't wait for presence/message
    // round-trips in _enter (which can be slow or fail on flaky networks).
    notifyListeners();
    await _enter(created.code);
  }

  Future<bool> join(String rawCode) async {
    if (!isEnabled) return false;
    if (room != null) return false;
    final code = normalizeRoomCode(rawCode);
    if (code.isEmpty) return false;
    final r = await _svc.getRoom(code);
    if (r == null || r.status == 'ended') return false;
    room = r;
    role = RoomRole.client;
    _lastEpisodeId = r.episodeId;
    await _enter(code);
    // Apply the current state right away.
    onEpisodeChange?.call(r);
    _applyRoom(r);
    return true;
  }

  void _startHostBeat() {
    _wantsControl = false;
    _hostBeat ??= Timer.periodic(const Duration(seconds: 4), (_) {
      final r = room;
      final code = r?.code;
      final pos = localPosition?.call();
      if (r != null && code != null && r.playing && pos != null) {
        // Zero-write heartbeat: Broadcast only, never updateRoom.
        _svc.broadcastHostState(code,
            posMs: pos.inMilliseconds, rate: r.rate, playing: r.playing);
      }
    });
  }

  void _subscribeRoom(String code) {
    _roomSub?.cancel();
    _roomSub = _svc.watchRoom(code).listen(
      _onRoom,
      onError: (_) => _resyncRoom(code),
      onDone: () => _resyncRoom(code),
    );
  }

  Future<void> _resyncRoom(String code) async {
    if (room == null) return;                          // left — don't reconnect
    await Future.delayed(const Duration(seconds: 2));  // backoff — never a tight loop
    if (room == null) return;                          // left during the backoff
    try {
      final r = await _svc.getRoom(code);
      if (r == null || room == null) return;           // room deleted (404) or left — stop
      _onRoom(r);
      _subscribeRoom(code);                            // re-attach; further drops re-enter here (2s-paced)
    } catch (_) {
      // Transient error (e.g. network) — re-attach; if it errors again the
      // onError handler re-enters _resyncRoom, which re-applies the 2s backoff.
      if (room != null) _subscribeRoom(code);
    }
  }

  Future<void> _enter(String code) async {
    _joinedAt ??= _now;
    // Presence: track once on enter. No re-upsert beat — Supabase Realtime
    // maintains liveness automatically and drops us from the roster on
    // socket disconnect (crash/close), which _refreshParticipants below then
    // observes via watchParticipants ticks.
    await _svc.upsertParticipant(code, RoomParticipant(
        userId: _uid, name: _uname, avatar: '', state: 'watching',
        joinedAt: _joinedAt ?? _now, lastSeenAt: _now,
        wantsControl: _wantsControl));
    _subscribeRoom(code);
    _partSub = _svc.watchParticipants(code).listen((_) => _refreshParticipants(code));
    if (isHost) _startHostBeat();
    await _refreshParticipants(code);
    messages = await _svc.recentMessages(code);
    _msgSub = _svc.watchMessages(code).listen((m) {
      messages = [...messages, m];
      notifyListeners();
    });
    notifyListeners();
  }

  Future<void> _refreshParticipants(String code) async {
    final next = await _svc.listParticipants(code);
    final nextIds = next.map((p) => p.userId).toSet();
    if (_participantsSeeded) {
      var someoneJoined = false;
      var someoneLeft = false;
      for (final id in nextIds) {
        if (id != _uid && !_knownParticipantIds.contains(id)) {
          someoneJoined = true;
        }
      }
      for (final id in _knownParticipantIds) {
        if (id != _uid && !nextIds.contains(id)) {
          someoneLeft = true;
        }
      }
      if (someoneJoined) unawaited(playJoinSound());
      if (someoneLeft) unawaited(playLeaveSound());
    }
    _knownParticipantIds = nextIds;
    _participantsSeeded = true;
    participants = next;
    _maybePromoteSelf(); // crash-failover check — driven by presence ticks now
    notifyListeners();
  }

  void _onRoom(RoomState r) {
    // The host ended the party (host pressed Leave): stop playback, show the
    // 5s notice and send everyone back to the Zangetsu home screen.
    if (r.status == 'ended') {
      unawaited(_handleRemoteEnded());
      return;
    }
    final wasHost = isHost;
    room = r;
    // Host handoff: this client just became the named host.
    if (!wasHost && r.hostId == _uid) {
      role = RoomRole.host;
      _startHostBeat();
    }
    // Demotion: this client lost a host-election race — stop acting as host.
    if (wasHost && r.hostId != _uid) {
      role = RoomRole.client;
      _hostBeat?.cancel();
      _hostBeat = null;
    }
    if (r.episodeId != _lastEpisodeId) {
      _lastEpisodeId = r.episodeId;
      if (!isHost) onEpisodeChange?.call(r);
    }
    if (!isHost) {
      _applyRoom(r);
      _followHost(r);
    } else {
      // The host's own player must also freeze while a peer is flagged with a
      // network issue, and resume together once that peer recovers.
      if (r.bufferingPeer != null) {
        if (_lastBufferingPeer != r.bufferingPeer) {
          _lastBufferingPeer = r.bufferingPeer;
          final expected = expectedPosition(r, _now);
          onApplyRemote?.call(false, expected, r.rate);
        }
      } else if (_lastBufferingPeer != null) {
        _lastBufferingPeer = null;
        if (r.playing) {
          final expected = expectedPosition(r, _now);
          onApplyRemote?.call(true, expected, r.rate);
        }
      }
    }
    notifyListeners();
  }

  void _applyRoom(RoomState r) {
    final local = localPosition?.call();
    final expected = expectedPosition(r, _now);
    if (local != null) synced = !needsCorrection(local, expected);
    onApplyRemote?.call(r.playing, expected, r.rate);
  }

  // ---- host broadcast ----
  void broadcastPlay(Duration p) { if (isHost) _writeHost(playing: true, positionMs: p.inMilliseconds); }
  void broadcastPause(Duration p) { if (isHost) _writeHost(playing: false, positionMs: p.inMilliseconds); }
  void broadcastSeek(Duration p) { if (isHost) _writeHost(positionMs: p.inMilliseconds); }
  void broadcastEpisode({required String episodeId, required double? number,
      required String episodeUrl}) {
    if (!isHost) return;
    _lastEpisodeId = episodeId;
    _writeHost(extra: {'episodeId': episodeId, 'episodeNumber': number,
        'episodeUrl': episodeUrl, 'positionMs': 0});
  }

  /// Play/pause/seek/episode/mode/host-transfer anchor writes — these are
  /// discrete, user-driven events (not the 4s beat), so a `watch_rooms` row
  /// update here is the "pause-stop anchor" the design calls for: late
  /// joiners and reconnects seed off this row via getRoom/postgres_changes.
  /// The row's `content` column mirrors the full RoomState.toMap(), so we
  /// merge [extra] onto the current state's map wholesale (same shape [extra]
  /// always had pre-migration) rather than threading every field through
  /// copyWith — JSONB has no server-side partial merge without an RPC.
  void _writeHost({bool? playing, int? positionMs, Map<String, dynamic>? extra}) {
    final r = room;
    final code = r?.code;
    if (r == null || code == null) return;
    final map = <String, dynamic>{...r.toMap(), ...?extra, 'updatedAt': _now};
    if (playing != null) map['playing'] = playing;
    if (positionMs != null) map['positionMs'] = positionMs;
    final updated = RoomState.fromMap(map);
    room = updated;
    // Broadcast immediately for instant peer sync; the row write below is
    // the anchor for late joiners/reconnects (postgres_changes latency is
    // fine for that path — it's not what drives live playback sync).
    _svc.broadcastHostState(code,
        posMs: updated.positionMs, rate: updated.rate, playing: updated.playing);
    _svc.updateRoom(code, {
      'content': map,
      'host_key': updated.hostId,
      'host_pos_ms': updated.positionMs,
      'host_rate': updated.rate,
      'host_playing': updated.playing,
      'status': updated.status,
    });
  }

  // ---- migration ----
  void _maybePromoteSelf() {
    // Automatic host election is intentionally disabled. A viewer only has
    // the room's participant roster to go on, and a host whose phone briefly
    // backgrounds Zangetsu (switching to WhatsApp, screen off, etc.) stops
    // refreshing its roster entry. Electing a new host on that absence made
    // the viewer overwrite the room with itself as host and demote the real
    // host mid-session. Host changes now happen only explicitly: the host
    // leaving hands off via updateRoom, or the host taps "give remote".
  }

  // ---- control handoff ----
  Future<void> requestControl() async {
    if (isHost) return;
    final code = room?.code; if (code == null) return;
    _wantsControl = true;
    notifyListeners();
    await _svc.upsertParticipant(code, RoomParticipant(
        userId: _uid, name: _uname, avatar: '', state: 'watching',
        joinedAt: _joinedAt ?? _now, lastSeenAt: _now, wantsControl: true));
  }

  Future<void> transferHost(String uid) async {
    if (!isHost || uid.isEmpty || uid == _uid) return;
    final name = participants.firstWhere(
        (p) => p.userId == uid,
        orElse: () => const RoomParticipant(
            userId: '', name: '', avatar: '', state: '', joinedAt: 0, lastSeenAt: 0))
        .name;
    _writeHost(extra: {'hostId': uid, 'hostName': name});
  }

  Future<void> grantControl(String uid) async {
    await transferHost(uid);
    final code = room?.code; if (code == null) return;
    final existing = participants.firstWhere(
        (p) => p.userId == uid,
        orElse: () => const RoomParticipant(
            userId: '', name: '', avatar: '', state: 'watching', joinedAt: 0, lastSeenAt: 0));
    if (existing.userId.isEmpty) return;
    await _svc.upsertParticipant(code, existing.copyWith(
        wantsControl: false, lastSeenAt: _now));
  }

  Future<void> sendChat(String text) async {
    final code = room?.code;
    final t = text.trim();
    if (code == null || t.isEmpty) return;
    await _svc.sendMessage(code, RoomMessage(
        userId: _uid, name: _uname, avatar: '',
        text: t.length > 500 ? t.substring(0, 500) : t,
        createdAt: _now));
  }

  // ---- viewer follow-navigation ----

  /// Drives the viewer's navigator to follow the host's current stage:
  /// - host playing a show  → push (or replace) the content player
  /// - host goes idle       → pop back to the HostChoosingScreen base
  ///
  /// Keyed on the SHOW (sourceId|showUrl), not the episode, so that episode
  /// switches within the same loaded show are handled in-place by [onEpisodeChange]
  /// and do NOT cause an extra push here.
  void _followHost(RoomState r) {
    final target = (r.mode == 'playing' && r.sourceId.isNotEmpty)
        ? '${r.sourceId}|${r.showUrl}'
        : null;
    if (target == _viewerStageKey) return;
    final nav = rootNavigatorKey.currentState;
    if (nav == null) return;
    _viewerStageKey = target;
    if (target != null) {
      final route = buildPartyPlayerRoute(r);
      if (_viewerPlayerUp) {
        nav.pushReplacement(route);
      } else {
        nav.push(route);
        _viewerPlayerUp = true;
      }
    } else if (_viewerPlayerUp) {
      nav.pop(); // back to the HostChoosingScreen base
      _viewerPlayerUp = false;
    }
  }

  /// Re-run the viewer follow for the CURRENT room once (used right after the
  /// lobby pushes the HostChoosingScreen base, so the player lands ON TOP of it
  /// when the host is already playing). Resetting the stage key first defeats
  /// the dedup so the initial follow is not swallowed.
  void refollow() {
    _viewerStageKey = null;
    final r = room;
    if (r != null && !isHost) _followHost(r);
  }

  /// Re-applies the current room state to the bound player. Called by a
  /// viewer's player once its episode has actually opened: the state emitted
  /// while the viewer was still loading had no player to apply to, and a host
  /// sitting paused sends no heartbeats, so without this the viewer could
  /// stay at the pre-join position/playing state until the host touches play.
  void reapplyCurrent() {
    final r = room;
    if (r == null || isHost) return;
    _applyRoom(r);
  }

  Future<void> leave() async {
    final code = room?.code;
    if (code == null) {
      _teardown();
      return;
    }
    if (isHost) {
      // Host leaving ENDS the party for everyone: publish ended state, pause
      // our own player, show the 5s notice, then send everyone home.
      _endingHandled = true; // ignore our own echoed 'ended' state
      try {
        onApplyRemote?.call(false, localPosition?.call() ?? Duration.zero, 1.0);
      } catch (_) {}
      final r = room;
      final updated = r?.copyWith(status: 'ended', playing: false);
      await _svc.updateRoom(code, {
        if (updated != null) 'content': updated.toMap(),
        'status': 'ended',
        'host_playing': false,
      });
      // Give the broker a moment to deliver the retained ended state before
      // closing our channel/subscriptions.
      await Future.delayed(const Duration(milliseconds: 250));
      await _endWithNotice('Host left the party');
      return;
    }
    // Viewer leaving only removes themselves; the party continues.
    try {
      onApplyRemote?.call(false, localPosition?.call() ?? Duration.zero, 1.0);
    } catch (_) {}
    _teardown();
    await _svc.removeParticipant(code, _uid);
    _svc.closeChannel(code);
    rootNavigatorKey.currentState?.popUntil((route) => route.isFirst);
  }

  /// The host ended the party while we were still in it.
  Future<void> _handleRemoteEnded() async {
    if (_endingHandled) return;
    _endingHandled = true;
    await _endWithNotice('Host left the party');
  }

  /// Stops our playback, shows a full-screen notice for 5 seconds, tears the
  /// party down locally and returns to the Zangetsu home screen.
  Future<void> _endWithNotice(String text) async {
    final code = room?.code;
    try {
      onApplyRemote?.call(false, localPosition?.call() ?? Duration.zero, 1.0);
    } catch (_) {}
    final overlay = rootNavigatorKey.currentState?.overlay;
    OverlayEntry? entry;
    if (overlay != null) {
      entry = OverlayEntry(
        builder: (_) => Material(
          color: Colors.black87,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.group_off_rounded,
                    color: Colors.white70, size: 44),
                const SizedBox(height: 12),
                Text(
                  text,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      overlay.insert(entry);
    }
    _teardown();
    if (code != null) {
      await _svc.removeParticipant(code, _uid);
      _svc.closeChannel(code);
    }
    await Future.delayed(const Duration(seconds: 5));
    if (entry != null && entry.mounted) entry.remove();
    rootNavigatorKey.currentState?.popUntil((route) => route.isFirst);
  }

  void _teardown() {
    _roomSub?.cancel(); _partSub?.cancel(); _msgSub?.cancel();
    _roomSub = _partSub = _msgSub = null;
    _hostBeat?.cancel();
    _hostBeat = null;
    _bufferingCheck?.cancel();
    _bufferingCheck = null;
    _bufferingSince = null;
    _bufferingPeerName = null;
    _lastBufferingPeer = null;
    _knownParticipantIds = <String>{};
    _participantsSeeded = false;
    _endingHandled = false;
    room = null; role = RoomRole.none; participants = const []; messages = const [];
    _joinedAt = null; _wantsControl = false;
    _viewerStageKey = null; _viewerPlayerUp = false;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() { _disposed = true; _teardown(); super.dispose(); }
}

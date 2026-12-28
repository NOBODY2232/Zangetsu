import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

import '../../core/supabase/supabase_service.dart';
import '../../core/ui/global_messenger.dart';
import 'model/room_state.dart';
import 'sync_math.dart';

/// Watch Together data layer over plain MQTT-over-WebSocket (public broker).
///
/// No account, no database: everything a room needs travels on retained /
/// live MQTT topics under `zangetsu-party/v1/<CODE>/…`:
///
///   state   (retained)  the room row (content + host anchor) for late joiners
///   hb      (live)      4s host heartbeat {pos, rate, playing, at}
///   p/<uid> (retained)  each participant; cleared on leave, refreshed every 8s
///   chat    (live)      chat messages
///
/// The public surface mirrors the old Supabase implementation so the
/// controller and UI above it stay unchanged.
class WatchRoomService {
  // ignore: unused_element, unused_field
  WatchRoomService(SupabaseService _sb);

  static const String brokerUrl = 'wss://broker.hivemq.com:8884/mqtt';
  static const int _brokerPort = 8884;
  static const String _prefix = 'zangetsu-party/v1';
  static const Duration _partHeartbeat = Duration(seconds: 8);
  static const Duration _partStale = Duration(seconds: 45);
  static const Duration _tickEvery = Duration(seconds: 3);

  MqttServerClient? _client;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _updatesSub;
  Future<void>? _connecting;

  // Tiny diagnostics surfaced in the party bar so a screenshot shows whether
  // the MQTT socket is up and how many live/retained messages we received.
  int _rx = 0;
  int _tx = 0;
  int get rxCount => _rx;
  bool get isConnected =>
      _client?.connectionStatus?.state == MqttConnectionState.connected;
  String get diag {
    final st = _client?.connectionStatus?.state;
    final link = st == MqttConnectionState.connected
        ? 'on'
        : (st == null ? 'off' : 'x');
    return 'mqtt $link rx$_rx tx$_tx sub${_subscribed.length}';
  }

  // Room state, keyed by code.
  final Map<String, Map<String, dynamic>> _rows = {};
  final Map<String, RoomState> _lastRoom = {};
  final Map<String, int> _skewMs = {}; // localNow - hostNow, per room

  // Active channels (codes with live streams/timers).
  final Set<String> _watched = {};
  final Set<String> _subscribed = {};

  // Participants roster (live + retained), keyed by code then userId.
  final Map<String, Map<String, RoomParticipant>> _participants = {};
  final Map<String, Map<String, DateTime>> _partSeen = {};
  final Map<String, RoomParticipant> _me = {};

  // Streams handed out to the controller / UI.
  final Map<String, StreamController<RoomState>> _roomCtrl = {};
  final Map<String, StreamController<void>> _partCtrl = {};
  final Map<String, StreamController<RoomMessage>> _msgCtrl = {};

  // Timers per room.
  final Map<String, Timer> _partTimers = {};
  final Map<String, Timer> _tickTimers = {};

  // Completers waiting for the retained state of a room being fetched.
  final Map<String, List<Completer<void>>> _stateWaiters = {};

  // ── Topic helpers ────────────────────────────────────────────────────────

  String _base(String code) => '$_prefix/$code';

  // ── Connection ───────────────────────────────────────────────────────────

  Future<void> _ensureConnected() async {
    final c = _client;
    if (c != null && c.connectionStatus?.state == MqttConnectionState.connected) {
      return;
    }
    final pending = _connecting;
    if (pending != null) return pending;
    final f = _doConnect();
    _connecting = f;
    try {
      await f;
    } finally {
      if (identical(_connecting, f)) _connecting = null;
    }
  }

  /// Starts a reconnect attempt if the socket is down, without awaiting it.
  void _kickConnection() {
    if (_connecting != null) return;
    final c = _client;
    if (c != null && c.connectionStatus?.state == MqttConnectionState.connected) {
      return;
    }
    unawaited(_ensureConnected().catchError((_) {}));
  }

  Future<void> _doConnect() async {
    // Drop any half-dead client from a previous attempt.
    await _teardownClient();

    String rand(int bits) {
      final r = Random.secure();
      return List.generate((bits + 15) ~/ 16, (_) => r.nextInt(1 << 16).toRadixString(16).padLeft(4, '0')).join();
    }

    final clientId = 'zgp_${rand(32)}${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
    final client = MqttServerClient.withPort(brokerUrl, clientId, _brokerPort);
    client.useWebSocket = true;
    client.secure = false; // wss is handled by the wss:// server URI
    client.logging(on: false);
    client.keepAlivePeriod = 25;
    client.connectTimeoutPeriod = 6000;
    client.connectionTimeout = 9000;
    client.autoReconnect = false;
    client.resubscribeOnAutoReconnect = true;
    client.onAutoReconnect = () {
      debugPrint('[watch-party] mqtt reconnecting');
    };
    client.onAutoReconnected = () {
      debugPrint('[watch-party] mqtt reconnected');
    };
    _client = client;
    try {
      await client.connect().timeout(const Duration(seconds: 15));
      if (client.connectionStatus?.state != MqttConnectionState.connected) {
        throw StateError('not connected');
      }
    } catch (_) {
      await _teardownClient();
      throw StateError(
        'Watch Party server se connect nahi ho paya. Internet check karke dobara try karo.',
      );
    }
    client.autoReconnect = true;
    // Listening after connect: `updates` only exists once the subscriptions
    // manager is created by connect().
    _updatesSub = client.updates!.listen(_onMqttPackets);
    _subscribed.clear();
  }

  Future<void> _teardownClient() async {
    final sub = _updatesSub;
    _updatesSub = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    final c = _client;
    _client = null;
    if (c != null) {
      try {
        c.disconnect();
      } catch (_) {}
    }
  }

  void _onMqttPackets(List<MqttReceivedMessage<MqttMessage>> msgs) {
    for (final received in msgs) {
      final payload = received.payload;
      if (payload is! MqttPublishMessage) continue;
      _rx++;
      String text;
      try {
        // Decode ourselves with allowMalformed so a peer's legacy/broken
        // encoding can never silently blank a whole room state message
        // (mqtt_client's own decoder returns '' on invalid UTF-8).
        text = utf8.decode(payload.payload.message.toList(), allowMalformed: true);
      } catch (_) {
        continue;
      }
      _handleMessage(received.topic, text);
    }
  }

  bool _publish(String topic, String payload, {bool retain = false}) {
    final c = _client;
    if (c == null || c.connectionStatus?.state != MqttConnectionState.connected) {
      _kickConnection();
      return false;
    }
    try {
      // CRITICAL: addString() in mqtt_client writes raw UTF-16 code units (a
      // broken mix of Latin-1 bytes and 2-byte halves), NOT UTF-8. Any non-ASCII
      // character (our roster names contain "·", chat has emoji, show titles
      // have accents) produced invalid UTF-8 on the wire; every receiving app
      // then failed utf8.decode and silently dropped the message — which made
      // joins time out ("Room not found") and rosters stay empty. Always send
      // real UTF-8 bytes.
      final builder = MqttClientPayloadBuilder()..addUTF8String(payload);
      c.publishMessage(topic, MqttQos.atLeastOnce, builder.payload!, retain: retain);
      _tx++;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _subscribeCode(String code) async {
    try {
      await _ensureConnected();
    } catch (_) {
      return;
    }
    if (_subscribed.contains(code)) return;
    final c = _client;
    if (c == null) return;
    final base = _base(code);
    for (final t in [
      '$base/state',
      '$base/hb',
      '$base/p/+',
      '$base/chat',
      '$base/req',
    ]) {
      try {
        c.subscribe(t, MqttQos.atLeastOnce);
      } catch (_) {}
    }
    _subscribed.add(code);
  }

  void _ensureWatched(String code) {
    if (_watched.add(code)) {
      _partTimers[code] = Timer.periodic(_partHeartbeat, (_) {
        final p = _me[code];
        if (p == null) return;
        final fresh = p.copyWith(lastSeenAt: DateTime.now().millisecondsSinceEpoch);
        _publish('${_base(code)}/p/${p.userId}', jsonEncode(fresh.toMap()), retain: true);
      });
      _tickTimers[code] = Timer.periodic(_tickEvery, (_) {
        final c = _client;
        final connected =
            c != null && c.connectionStatus?.state == MqttConnectionState.connected;
        if (!connected) {
          // The socket died (backgrounded phone, network switch, broker idle
          // timeout). Drop every cached subscription mark so a fresh client
          // re-subscribes the whole room, and kick a reconnect now instead of
          // waiting for the next user action — otherwise the host silently
          // stops publishing and the viewer sits on "Host is choosing…".
          _subscribed.clear();
          _kickConnection();
        } else if (!_subscribed.contains(code)) {
          unawaited(_subscribeCode(code));
        }
        // Re-assert our roster entry (cheap retained publish) so a reconnect
        // or a lost retained message can never leave us invisible.
        final me = _me[code];
        if (me != null) {
          final fresh = me.copyWith(lastSeenAt: DateTime.now().millisecondsSinceEpoch);
          _publish('${_base(code)}/p/${me.userId}', jsonEncode(fresh.toMap()), retain: true);
        }
        _partCtrl[code]?.add(null);
      });
    }
    unawaited(_subscribeCode(code));
  }

  // ── Incoming messages ────────────────────────────────────────────────────

  void _handleMessage(String topic, String text) {
    final lead = '$_prefix/';
    if (!topic.startsWith(lead)) return;
    final rest = topic.substring(lead.length);
    final slash = rest.indexOf('/');
    if (slash <= 0 || slash == rest.length - 1) return;
    final code = rest.substring(0, slash);
    final suffix = rest.substring(slash + 1);
    if (suffix == 'state') {
      _onState(code, text);
    } else if (suffix == 'hb') {
      _onHb(code, text);
    } else if (suffix.startsWith('p/')) {
      _onParticipant(code, suffix.substring(2), text);
    } else if (suffix == 'chat') {
      _onChat(code, text);
    } else if (suffix == 'req') {
      _onReq(code);
    }
  }

  /// A joiner is asking for this room's state (and the host's roster entry).
  /// Only the host answers, by re-publishing the retained state row and its
  /// own participant entry. This gives joiners a live request/response path
  /// that does not depend on the broker delivering retained messages.
  void _onReq(String code) {
    final row = _rows[code];
    final me = _me[code];
    if (row == null || me == null) return;
    if ('${row['host_key'] ?? ''}' != me.userId) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _publish(
      '${_base(code)}/state',
      jsonEncode({'row': row, 'at': now}),
      retain: true,
    );
    final fresh = me.copyWith(lastSeenAt: now);
    _me[code] = fresh;
    _publish('${_base(code)}/p/${fresh.userId}', jsonEncode(fresh.toMap()), retain: true);
  }

  /// Estimates the host-to-local clock offset from a host timestamp and
  /// remembers it per room. Correcting `updatedAt` with it keeps expected
  /// playback positions right even when the two phones' clocks disagree.
  int _updateSkew(String code, dynamic hostAt) {
    if (hostAt is num) {
      final sample = DateTime.now().millisecondsSinceEpoch - hostAt.toInt();
      final cur = _skewMs[code];
      if (cur == null || (sample - cur).abs() > 1500) {
        _skewMs[code] = sample;
        return sample;
      }
    }
    return _skewMs[code] ?? 0;
  }

  void _onState(String code, String text) {
    if (text.trim().isEmpty) return;
    Map<String, dynamic> row;
    dynamic at;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return;
      final map = Map<String, dynamic>.from(decoded);
      if (map['row'] is Map) {
        row = Map<String, dynamic>.from(map['row'] as Map);
        at = map['at'];
      } else {
        row = map;
      }
    } catch (_) {
      return;
    }
    _rows[code] = row;
    final st = _fromRow(row);
    final skew = _updateSkew(code, at);
    final adjusted = skew == 0 ? st : st.copyWith(updatedAt: st.updatedAt + skew);
    _lastRoom[code] = adjusted;
    _emitRoom(code, adjusted);
    final waiters = _stateWaiters[code];
    if (waiters != null) {
      for (final w in List<Completer<void>>.from(waiters)) {
        if (!w.isCompleted) w.complete();
      }
    }
  }

  void _onHb(String code, String text) {
    if (text.trim().isEmpty) return;
    try {
      final m = jsonDecode(text);
      if (m is! Map) return;
      final cur = _lastRoom[code];
      if (cur == null) return;
      final skew = _updateSkew(code, m['at']);
      final at = (m['at'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch;
      final next = cur.copyWith(
        positionMs: (m['pos'] as num?)?.toInt(),
        playing: m['playing'] as bool?,
        rate: (m['rate'] as num?)?.toDouble(),
        updatedAt: at + skew,
      );
      _lastRoom[code] = next;
      _emitRoom(code, next);
    } catch (_) {}
  }

  void _onParticipant(String code, String userId, String text) {
    if (userId.isEmpty) return;
    final map = _participants.putIfAbsent(code, () => {});
    final seen = _partSeen.putIfAbsent(code, () => {});
    var changed = false;
    if (text.trim().isEmpty) {
      changed = map.remove(userId) != null;
      seen.remove(userId);
    } else {
      try {
        final decoded = jsonDecode(text);
        if (decoded is! Map) return;
        if (decoded['state'] == 'left') {
          changed = map.remove(userId) != null;
          seen.remove(userId);
        } else {
          final p = RoomParticipant.fromMap(decoded);
          if (p.userId.isEmpty) return;
          map[p.userId] = p;
          seen[p.userId] = DateTime.now();
          changed = true;
        }
      } catch (_) {
        return;
      }
    }
    if (changed) _partCtrl[code]?.add(null);
  }

  void _onChat(String code, String text) {
    if (text.trim().isEmpty) return;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return;
      _msgCtrl[code]?.add(RoomMessage.fromMap(decoded));
    } catch (_) {}
  }

  // ── Streams ──────────────────────────────────────────────────────────────

  StreamController<RoomState> _roomC(String code) =>
      _roomCtrl.putIfAbsent(code, () {
        late StreamController<RoomState> ctrl;
        ctrl = StreamController<RoomState>.broadcast(
          onListen: () {
            final cur = _lastRoom[code];
            if (cur != null) {
              scheduleMicrotask(() {
                if (!ctrl.isClosed) ctrl.add(cur);
              });
            }
          },
        );
        return ctrl;
      });

  void _emitRoom(String code, RoomState s) {
    final ctrl = _roomCtrl[code];
    if (ctrl != null && !ctrl.isClosed) ctrl.add(s);
  }

  // ── Room mapping (same row shape as the old watch_rooms table) ───────────

  Map<String, dynamic> _toRow(RoomState s) => {
        'code': s.code,
        'host_key': s.hostId,
        'status': s.status,
        'content': s.toMap(),
        'host_pos_ms': s.positionMs,
        'host_rate': s.rate,
        'host_playing': s.playing,
      };

  RoomState _fromRow(Map<String, dynamic> row) {
    final content = row['content'];
    final base = RoomState.fromMap({
      if (content is Map) ...content.cast<String, dynamic>(),
      'code': '${row['code'] ?? ''}',
    });
    return base.copyWith(
      status: '${row['status'] ?? base.status}',
      positionMs: (row['host_pos_ms'] as num?)?.toInt() ?? base.positionMs,
      rate: (row['host_rate'] as num?)?.toDouble() ?? base.rate,
      playing: row['host_playing'] as bool? ?? base.playing,
      hostId: '${row['host_key'] ?? base.hostId}',
    );
  }

  // ── Room CRUD ────────────────────────────────────────────────────────────

  /// Creates a room, retrying with a new code when the broker already has a
  /// retained state for that code (up to 5x).
  Future<RoomState> createRoom(RoomState initial) async {
    await _ensureConnected();
    final seedBase = DateTime.now().microsecondsSinceEpoch;
    for (var attempt = 0; attempt < 5; attempt++) {
      final code = generateRoomCode(
        seedBase + attempt * 7919 + Random().nextInt(1 << 30),
      );
      if (await _probeRoom(code, const Duration(milliseconds: 900)) != null) {
        _lastRoom.remove(code);
        _rows.remove(code);
        _skewMs.remove(code);
        continue; // code already in use — retry
      }
      final state = RoomState.fromMap({...initial.toMap(), 'code': code});
      final row = _toRow(state);
      final now = DateTime.now().millisecondsSinceEpoch;
      _rows[code] = row;
      _lastRoom[code] = state;
      _skewMs[code] = 0;
      _ensureWatched(code);
      await _ensureConnected();
      final ok = _publish(
        '${_base(code)}/state',
        jsonEncode({'row': row, 'at': now}),
        retain: true,
      );
      if (!ok) {
        throw StateError(
          'Watch Party server se connect nahi ho paya. Internet check karke dobara try karo.',
        );
      }
      return state;
    }
    throw StateError('could not allocate a room code after 5 attempts');
  }

  /// Returns the room for [code], or null if it does not exist.
  Future<RoomState?> getRoom(String rawCode) async {
    final code = normalizeRoomCode(rawCode);
    if (code.isEmpty) return null;
    await _ensureConnected();
    if (_watched.contains(code)) return _lastRoom[code];
    // One probe with several re-asks: retained state normally lands in a few
    // hundred ms, and if the broker's retained delivery fails the live `req`
    // handshake gets the host to re-publish.
    return _probeRoom(code, const Duration(milliseconds: 5000));
  }

  /// Subscribes to a room's retained state for [timeout] and returns it if the
  /// broker had one. Used by createRoom (collision probe) and getRoom.
  Future<RoomState?> _probeRoom(String code, Duration timeout) async {
    await _ensureConnected();
    if (_watched.contains(code)) return _lastRoom[code];
    final waiter = Completer<void>();
    final list = _stateWaiters.putIfAbsent(code, () => []);
    list.add(waiter);
    var got = false;
    try {
      final c = _client;
      if (c != null) {
        try {
          c.subscribe('${_base(code)}/state', MqttQos.atLeastOnce);
        } catch (_) {}
      }
      void ask() {
        _publish('${_base(code)}/req', '{"from":"probe"}');
      }
      ask();
      final reqTimer = Timer.periodic(const Duration(milliseconds: 1200), (t) {
        if (got || t.tick > 3) {
          t.cancel();
          return;
        }
        ask();
      });
      try {
        await waiter.future.timeout(timeout);
        got = true;
      } on TimeoutException {
        got = false;
      } finally {
        reqTimer.cancel();
      }
      return got ? _lastRoom[code] : null;
    } finally {
      list.remove(waiter);
      if (list.isEmpty && identical(_stateWaiters[code], list)) {
        _stateWaiters.remove(code);
      }
      if (!_watched.contains(code) && _client != null) {
        try {
          _client!.unsubscribe('${_base(code)}/state');
        } catch (_) {}
      }
    }
  }

  /// Applies a partial [patch] to the room row (best-effort; errors swallowed
  /// because the next heartbeat/action will retry). Publishes the merged row
  /// as the retained state so late joiners and reconnecting viewers see it.
  Future<void> updateRoom(String code, Map<String, dynamic> patch) async {
    try {
      final row = _rows[code] ??
          (_lastRoom[code] != null ? _toRow(_lastRoom[code]!) : null);
      if (row == null) return;
      final merged = <String, dynamic>{...row, ...patch};
      _rows[code] = merged;
      final st = _fromRow(merged);
      final skew = _skewMs[code] ?? 0;
      final adjusted = skew == 0 ? st : st.copyWith(updatedAt: st.updatedAt + skew);
      _lastRoom[code] = adjusted;
      _emitRoom(code, adjusted);
      await _ensureConnected();
      final now = DateTime.now().millisecondsSinceEpoch;
      _publish(
        '${_base(code)}/state',
        jsonEncode({'row': merged, 'at': now}),
        retain: true,
      );
    } catch (_) {
      /* best-effort; next write retries */
    }
  }

  /// The 4s host beat: broadcasts {pos, rate, playing} to room [code] with
  /// no retained write.
  Future<void> broadcastHostState(
    String code, {
    required int posMs,
    required double rate,
    required bool playing,
  }) async {
    _ensureWatched(code);
    try {
      await _ensureConnected();
    } catch (_) {
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    _publish(
      '${_base(code)}/hb',
      jsonEncode({'pos': posMs, 'rate': rate, 'playing': playing, 'at': now}),
    );
  }

  /// Emits a new [RoomState] whenever the host broadcasts a `hb` tick or the
  /// retained state row changes. Seeds with the last known state on listen.
  Stream<RoomState> watchRoom(String code) {
    _ensureWatched(code);
    return _roomC(code).stream;
  }

  // ── Participants ─────────────────────────────────────────────────────────

  /// Publishes [p] to room [code]'s roster (create-or-update) and remembers
  /// it so the service keeps refreshing it while we're in the room.
  Future<void> upsertParticipant(String code, RoomParticipant p) async {
    _me[code] = p;
    _ensureWatched(code);
    try {
      await _ensureConnected();
    } catch (_) {
      return;
    }
    final fresh = p.copyWith(lastSeenAt: DateTime.now().millisecondsSinceEpoch);
    _publish('${_base(code)}/p/${p.userId}', jsonEncode(fresh.toMap()), retain: true);
  }

  /// Self-removal from room [code]'s roster (clears the retained entry).
  Future<void> removeParticipant(String code, String userId) async {
    if (_me[code]?.userId == userId) _me.remove(code);
    _publish('${_base(code)}/p/$userId', '', retain: true);
    _participants[code]?.remove(userId);
    _partSeen[code]?.remove(userId);
    _partCtrl[code]?.add(null);
  }

  /// Returns the current roster for room [code] (recent participants only).
  Future<List<RoomParticipant>> listParticipants(String code) async {
    final now = DateTime.now();
    final map = _participants.putIfAbsent(code, () => {});
    final seen = _partSeen.putIfAbsent(code, () => {});
    // Always include ourselves, even if the broker never echoed our own
    // retained participant entry back to us (so the host never sees 0 watching).
    final self = _me[code];
    if (self != null && self.state != 'left') {
      map[self.userId] = self;
      seen[self.userId] = now;
    }
    return map.values.where((p) {
      final t = seen[p.userId];
      return t != null && now.difference(t) < _partStale && p.state != 'left';
    }).toList();
  }

  /// Emits a void tick whenever the roster may have changed (participant
  /// message or periodic liveness sweep). Caller re-calls [listParticipants].
  Stream<void> watchParticipants(String code) {
    _ensureWatched(code);
    final ctrl = _partCtrl.putIfAbsent(
      code,
      () => StreamController<void>.broadcast(
        onListen: () => scheduleMicrotask(() {
          _partCtrl[code]?.add(null);
        }),
      ),
    );
    return ctrl.stream;
  }

  // ── Messages (live-only) ─────────────────────────────────────────────────

  /// Broadcasts a chat message [m] to room [code]. No history is persisted.
  Future<void> sendMessage(String code, RoomMessage m) async {
    _ensureWatched(code);
    try {
      await _ensureConnected();
    } catch (_) {
      showGlobalSnack('Message not sent');
      return;
    }
    final ok = _publish('${_base(code)}/chat', jsonEncode(m.toMap()));
    if (!ok) showGlobalSnack('Message not sent');
  }

  /// Chat is live-only by design — always empty.
  Future<List<RoomMessage>> recentMessages(String code, {int limit = 50}) =>
      Future.value(const []);

  /// Emits each chat message broadcast to room [code] in real time.
  Stream<RoomMessage> watchMessages(String code) {
    _ensureWatched(code);
    final ctrl = _msgCtrl.putIfAbsent(
      code,
      () => StreamController<RoomMessage>.broadcast(),
    );
    return ctrl.stream;
  }

  // ── Leaving ──────────────────────────────────────────────────────────────

  /// Removes all local state and broker subscriptions for room [code]
  /// (idempotent). Also clears our retained participant entry if still set.
  void closeChannel(String code) {
    _watched.remove(code);
    _subscribed.remove(code);
    _partTimers.remove(code)?.cancel();
    _tickTimers.remove(code)?.cancel();
    final me = _me.remove(code);
    if (me != null) {
      _publish('${_base(code)}/p/${me.userId}', '', retain: true);
    }
    final c = _client;
    if (c != null) {
      final base = _base(code);
      for (final t in [
        '$base/state',
        '$base/hb',
        '$base/p/+',
        '$base/chat',
        '$base/req',
      ]) {
        try {
          c.unsubscribe(t);
        } catch (_) {}
      }
    }
    _rows.remove(code);
    _lastRoom.remove(code);
    _skewMs.remove(code);
    _participants.remove(code);
    _partSeen.remove(code);
    final rc = _roomCtrl.remove(code);
    if (rc != null && !rc.isClosed) rc.close();
    final pc = _partCtrl.remove(code);
    if (pc != null && !pc.isClosed) pc.close();
    final mc = _msgCtrl.remove(code);
    if (mc != null && !mc.isClosed) mc.close();
    final waiters = _stateWaiters.remove(code);
    if (waiters != null) {
      for (final w in waiters) {
        if (!w.isCompleted) w.complete();
      }
    }
  }
}

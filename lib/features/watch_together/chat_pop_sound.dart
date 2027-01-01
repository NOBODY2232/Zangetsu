// lib/features/watch_together/chat_pop_sound.dart
import 'dart:async';

import 'package:just_audio/just_audio.dart';

/// Plays a short in-party sound effect from [asset] (e.g.
/// `assets/sounds/chat_pop.wav`). Best-effort: audio failures never break
/// chat / presence handling.
Future<void> playPartySound(String asset) async {
  try {
    final player = AudioPlayer();
    await player.setAsset(asset);
    // Don't await play(): just_audio's play() future only completes when
    // playback stops, so awaiting it would pin this call for the whole clip.
    unawaited(player.play().catchError((_) {}));
    Timer(const Duration(seconds: 2), () {
      unawaited(player.dispose().catchError((_) {}));
    });
  } catch (_) {
    /* best-effort: a missing/blocked sound must never break the party */
  }
}

/// Snapchat-style two-tone pop for incoming chat messages.
Future<void> playChatPop() => playPartySound('assets/sounds/chat_pop.wav');

/// Rising two-tone chime when a new participant joins the party.
Future<void> playJoinSound() => playPartySound('assets/sounds/join.wav');

/// Falling two-tone chime when a participant leaves the party.
Future<void> playLeaveSound() => playPartySound('assets/sounds/leave.wav');

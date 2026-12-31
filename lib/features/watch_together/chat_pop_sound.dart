// lib/features/watch_together/chat_pop_sound.dart
import 'package:just_audio/just_audio.dart';

/// Plays the short "incoming chat" pop sound (assets/sounds/chat_pop.wav).
///
/// The file is a two-tone pop (~0.3 s). Created per call because the sound is
/// shorter than a second and messages are infrequent; creating a player per
/// message keeps the code simple and releases the native player right after.
Future<void> playChatPop() async {
  final player = AudioPlayer();
  await player.setAsset('assets/sounds/chat_pop.wav');
  await player.play();
  await player.dispose();
}

// lib/features/watch_together/ui/party_bar.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/di/injector.dart';
import '../../../core/ui/global_messenger.dart';
import '../model/room_state.dart';
import '../watch_room_service.dart';
import '../watch_together_controller.dart';
import 'room_panel.dart';
import '../chat_pop_sound.dart';
import '../../../l10n/l10n.dart';

/// App-wide party bar that overlays the top of every screen when a Watch Party
/// is active. Returns [SizedBox.shrink] when no party is running so it has
/// zero visual impact during normal use.
///
/// Also shows a short chat toast: when a new room message arrives, a small
/// card pops up over the video for a few seconds (Snapchat-style), so chat
/// doesn't need the chat sheet to be opened.
class PartyBar extends StatefulWidget {
  const PartyBar({super.key});

  @override
  State<PartyBar> createState() => _PartyBarState();
}

class _PartyBarState extends State<PartyBar> {
  int _seenCount = -1;
  RoomMessage? _toast;
  Timer? _toastTimer;

  @override
  void initState() {
    super.initState();
    _seenCount = sl<WatchTogetherController>().messages.length;
  }

  @override
  void dispose() {
    _toastTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = sl<WatchTogetherController>();
    final messages = controller.messages;
    if (messages.length > _seenCount) {
      _seenCount = messages.length;
      _toast = messages.last;
      unawaited(playChatPop());
      _toastTimer?.cancel();
      _toastTimer = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(() => _toast = null);
      });
    }
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final room = controller.room;
        if (room == null) return const SizedBox.shrink();

        // While a peer's network issue is flagged, the whole screen shows a
        // centered notice instead of the bar (playback is paused for all).
        if (room.bufferingPeer != null) {
          return Container(
            color: Colors.black54,
            child: Center(
              child: Material(
                color: Colors.black87,
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.wifi_off, size: 48, color: Colors.white70),
                      const SizedBox(height: 12),
                      Text(
                        '${room.bufferingPeer} facing network issue',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        final roleLabel = controller.isHost ? 'Hosting' : context.l10n.statusWatching;
        final code = room.code;
        final count = controller.participants.length;
        final modeLabel = controller.mode == 'playing' ? 'Playing' : 'Choosing…';
        final diag = sl<WatchRoomService>().diag;

        return Stack(
          children: [
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                bottom: false,
                child: Material(
                  color: Colors.black87,
                  child: InkWell(
                    onTap: () => _openSheet(showRoomParticipantsSheet),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      child: Row(
                        children: [
                          const Icon(Icons.people, color: Colors.white70, size: 16),
                          const SizedBox(width: 6),
                          // Flexible so the status text ELLIPSIZES instead of pushing the
                          // action buttons off the right edge in portrait (which hid the
                          // Leave button). The buttons keep a fixed, always-visible slot.
                          Expanded(
                            child: Text(
                              '$roleLabel · $code · $count watching · $modeLabel · $diag',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          _BarButton(
                            icon: Icons.link,
                            label: context.l10n.invite,
                            onTap: () => _copyInvite(code),
                          ),
                          _BarButton(
                            icon: Icons.chat_bubble_outline,
                            label: context.l10n.chat,
                            onTap: () => _openSheet(showRoomChatSheet),
                          ),
                          _BarButton(
                            icon: Icons.exit_to_app,
                            label: context.l10n.leave,
                            onTap: () => sl<WatchTogetherController>().leave(),
                            color: Colors.redAccent,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (_toast != null) _ChatToast(msg: _toast!),
            // Compact side icon (left edge, a little up from center). Tap
            // opens a popover with the party options.
            Positioned(
              left: 12,
              top: 300 + MediaQuery.paddingOf(context).top,
              child: _SideFab(onTap: _openSideMenu),
            ),
          ],
        );
      },
    );
  }

  void _openSideMenu() {
    final ctx = rootNavigatorKey.currentState?.overlay?.context;
    if (ctx == null) return;
    final controller = sl<WatchTogetherController>();
    final room = controller.room;
    showModalBottomSheet<void>(
      context: ctx,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.people),
                title: Text('Kitne watching: ${controller.participants.length}'),
              ),
              ListTile(
                leading: const Icon(Icons.link),
                title: const Text('Invite'),
                onTap: () async {
                  if (room != null) await _copyInvite(room.code);
                  Navigator.of(context).pop();
                },
              ),
              ListTile(
                leading: const Icon(Icons.chat_bubble_outline),
                title: const Text('Chat'),
                onTap: () {
                  _openSheet(showRoomChatSheet);
                  Navigator.of(context).pop();
                },
              ),
              ListTile(
                leading: const Icon(Icons.exit_to_app),
                title: const Text('Leave'),
                onTap: () {
                  Navigator.of(context).pop();
                  sl<WatchTogetherController>().leave();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  // The party bar lives in MaterialApp.builder, OUTSIDE the route Navigator, so
  // its own BuildContext has no Navigator ancestor and can't host a modal sheet.
  // Open sheets through the root navigator's overlay context instead.
  void _openSheet(void Function(BuildContext, WatchTogetherController) open) {
    final ctx = rootNavigatorKey.currentState?.overlay?.context;
    if (ctx != null) open(ctx, sl<WatchTogetherController>());
  }

  Future<void> _copyInvite(String code) async {
    // Copy the bare 6-character code: the join dialog takes a code, and older
    // builds can't parse a zangetsu:// link. Still readable as "code: ABC234".
    await Clipboard.setData(ClipboardData(text: code));
    rootMessengerKey.currentState?.showSnackBar(
      SnackBar(
        content: Text('Party code copied: $code'),
        duration: const Duration(seconds: 2),
      ),
    );
  }
}

/// A short chat toast that floats over the video, just under the party bar.
class _ChatToast extends StatelessWidget {
  const _ChatToast({required this.msg});

  final RoomMessage msg;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: 44 + MediaQuery.paddingOf(context).top,
      left: 0,
      right: 0,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 16),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.black87,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.chat_bubble_outline, color: Colors.white70, size: 16),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                '${msg.name}: ${msg.text}',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SideFab extends StatelessWidget {
  const _SideFab({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: Colors.black87.withValues(alpha: 0.85),
          shape: BoxShape.circle,
          boxShadow: const [
            BoxShadow(color: Colors.black54, blurRadius: 12, offset: Offset.zero),
          ],
        ),
        child: const Center(
          child: Icon(Icons.people, color: Colors.white70, size: 22),
        ),
      ),
    );
  }
}

class _BarButton extends StatelessWidget {
  const _BarButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.color = Colors.white70,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(4),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 14),
            const SizedBox(width: 3),
            Text(label, style: TextStyle(color: color, fontSize: 11)),
          ],
        ),
      ),
    );
  }
}

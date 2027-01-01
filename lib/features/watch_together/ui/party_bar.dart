// lib/features/watch_together/ui/party_bar.dart
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/di/injector.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/ui/global_messenger.dart';
import '../model/room_state.dart';
import '../watch_room_service.dart';
import '../watch_together_controller.dart';
import 'room_panel.dart';
import '../chat_pop_sound.dart';
import '../../../l10n/l10n.dart';

/// App-wide Watch Party overlay.
///
/// Instead of a full-width top bar it shows a single floating circular icon on
/// the left edge (game-mode style): draggable up/down along the edge, coloured
/// with the app accent, and it stays correctly positioned/sized on rotation.
/// Tapping it opens a side panel with the party options: watching count,
/// Invite, Chat and Leave.
///
/// Also shows a short chat toast with a pop sound for new messages, and a
/// centered "X facing network issue" notice while the room is buffering-paused.
class PartyBar extends StatefulWidget {
  const PartyBar({super.key});

  @override
  State<PartyBar> createState() => _PartyBarState();
}

class _PartyBarState extends State<PartyBar> {
  int _seenCount = -1;
  RoomMessage? _toast;
  Timer? _toastTimer;

  bool _menuOpen = false;

  // Vertical position along the left edge as a fraction (0 = top, 1 = bottom).
  // Stored as a fraction so rotation / safe-area changes keep the icon on the
  // edge at the same relative spot.
  double _topFraction = 0.12;

  WatchTogetherController get _controller => sl<WatchTogetherController>();

  @override
  void initState() {
    super.initState();
    final c = _controller;
    _seenCount = c.messages.length;
    c.addListener(_onControllerChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    _toastTimer?.cancel();
    super.dispose();
  }

  /// New-message detection MUST live in a controller listener (not in build):
  /// this widget sits in a const MaterialApp.builder overlay and is only
  /// rebuilt by its own setState/AnimatedBuilder, so doing it in build missed
  /// every message after the first frame (no toast, no pop sound).
  void _onControllerChanged() {
    if (!mounted) return;
    final c = _controller;
    final msgs = c.messages;
    if (msgs.length > _seenCount) {
      _seenCount = msgs.length;
      _toast = msgs.last;
      unawaited(playChatPop());
      _toastTimer?.cancel();
      _toastTimer = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(() => _toast = null);
      });
      setState(() {});
    } else if (msgs.length < _seenCount) {
      _seenCount = msgs.length;
      if (_toast != null) setState(() => _toast = null);
    }
    if (c.room == null && _menuOpen) {
      setState(() => _menuOpen = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final room = controller.room;
        if (room == null) return const SizedBox.shrink();

        // While a peer's network issue is flagged, the whole screen shows a
        // centered notice (playback is paused for all).
        if (room.bufferingPeer != null) {
          return Container(
            color: Colors.black54,
            child: SafeArea(
              child: Center(
                child: Material(
                  color: AppColors.surface.withValues(alpha: 0.96),
                  borderRadius: BorderRadius.circular(18),
                  child: Padding(
                    padding: const EdgeInsets.all(26),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.wifi_off_rounded,
                            size: 46, color: AppColors.accent),
                        const SizedBox(height: 12),
                        Text(
                          '${room.bufferingPeer} facing network issue',
                          textAlign: TextAlign.center,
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
            ),
          );
        }

        return LayoutBuilder(
          builder: (context, constraints) {
            final mq = MediaQuery.of(context);
            final topInset = mq.padding.top;
            final bottomInset = mq.padding.bottom;
            final h = constraints.maxHeight;
            final w = constraints.maxWidth;
            const fabSize = 46.0;
            final minTop = topInset + 72.0;
            final maxTop = math.max(minTop, h - bottomInset - fabSize - 24.0);
            final fabTop = (minTop + _topFraction * (maxTop - minTop))
                .clamp(minTop, maxTop)
                .toDouble();

            void onDrag(double dy) {
              if (maxTop <= minTop) return;
              final next = (fabTop + dy - minTop) / (maxTop - minTop);
              setState(() {
                _topFraction = next.clamp(0.0, 1.0).toDouble();
              });
            }

            return Stack(
              children: [
                if (_menuOpen)
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _closeMenu,
                      child: const ColoredBox(color: Colors.black54),
                    ),
                  ),
                Positioned(
                  left: 10,
                  top: fabTop,
                  child: _SideFab(
                    accent: AppColors.accent,
                    count: controller.participants.length,
                    onTap: () => setState(() => _menuOpen = !_menuOpen),
                    onDrag: onDrag,
                  ),
                ),
                if (_menuOpen)
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    child: _buildPanel(context, controller, w, h),
                  ),
                if (_toast != null)
                  Positioned(
                    top: topInset + 14,
                    left: 24,
                    right: 24,
                    child: Center(child: _ChatToast(msg: _toast!, accent: AppColors.accent)),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildPanel(
    BuildContext context,
    WatchTogetherController controller,
    double screenW,
    double screenH,
  ) {
    final landscape = screenW > screenH;
    final panelW = landscape
        ? math.min(340.0, screenW * 0.42)
        : math.min(300.0, screenW * 0.80);
    final itemH = landscape ? 56.0 : 50.0;
    final titleSize = landscape ? 16.0 : 15.0;
    final itemFont = landscape ? 15.0 : 14.0;
    final accent = AppColors.accent;
    final room = controller.room!;
    final code = room.code;
    final count = controller.participants.length;

    return Material(
      color: Colors.transparent,
      child: Container(
        width: panelW,
        decoration: BoxDecoration(
          color: AppColors.surface.withValues(alpha: 0.97),
          borderRadius: const BorderRadius.horizontal(right: Radius.circular(22)),
          border: Border(
            right: BorderSide(color: accent.withValues(alpha: 0.35), width: 1),
          ),
          boxShadow: const [
            BoxShadow(
              color: Colors.black54,
              blurRadius: 24,
              offset: Offset(4, 0),
            ),
          ],
        ),
        child: SafeArea(
          right: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 6, 0),
                child: Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: 0.16),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(Icons.groups_rounded, color: accent, size: 21),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Watch Party',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: titleSize,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            '${controller.isHost ? 'Hosting' : 'Watching'} · $code',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded,
                          color: Colors.white54, size: 20),
                      onPressed: _closeMenu,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              const Divider(color: Colors.white12, height: 1),
              const SizedBox(height: 8),
              _PanelItem(
                height: itemH,
                fontSize: itemFont,
                accent: accent,
                icon: Icons.people_alt_outlined,
                label: 'watching: $count',
                onTap: () {
                  _closeMenuThen(
                      () => _openSheet(showRoomParticipantsSheet));
                },
              ),
              _PanelItem(
                height: itemH,
                fontSize: itemFont,
                accent: accent,
                icon: Icons.link_rounded,
                label: context.l10n.invite,
                onTap: () {
                  _closeMenu();
                  unawaited(_copyInvite(code));
                },
              ),
              _PanelItem(
                height: itemH,
                fontSize: itemFont,
                accent: accent,
                icon: Icons.chat_bubble_outline_rounded,
                label: context.l10n.chat,
                onTap: () {
                  _closeMenuThen(() => _openSheet(showRoomChatSheet));
                },
              ),
              _PanelItem(
                height: itemH,
                fontSize: itemFont,
                accent: accent,
                icon: Icons.logout_rounded,
                label: context.l10n.leave,
                color: Colors.redAccent,
                onTap: () {
                  _closeMenu();
                  unawaited(_controller.leave());
                },
              ),
              const Spacer(),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Text(
                  sl<WatchRoomService>().diag,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white24, fontSize: 10),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _closeMenu() {
    if (_menuOpen && mounted) setState(() => _menuOpen = false);
  }

  void _closeMenuThen(VoidCallback action) {
    _closeMenu();
    WidgetsBinding.instance.addPostFrameCallback((_) => action());
  }

  // The party bar lives in MaterialApp.builder, OUTSIDE the route Navigator, so
  // its own BuildContext has no Navigator ancestor and can't host a modal sheet.
  // Open sheets through the root navigator's overlay context instead.
  void _openSheet(void Function(BuildContext, WatchTogetherController) open) {
    final ctx = rootNavigatorKey.currentState?.overlay?.context;
    if (ctx != null) open(ctx, _controller);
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

/// A short chat toast that floats at the top center of the screen.
class _ChatToast extends StatelessWidget {
  const _ChatToast({required this.msg, required this.accent});

  final RoomMessage msg;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 420),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: AppColors.surface.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: accent.withValues(alpha: 0.45), width: 1),
        boxShadow: const [
          BoxShadow(color: Colors.black54, blurRadius: 14, offset: Offset(0, 4)),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.chat_bubble_rounded, color: accent, size: 16),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              '${msg.name}: ${msg.text}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SideFab extends StatelessWidget {
  const _SideFab({
    required this.accent,
    required this.count,
    required this.onTap,
    required this.onDrag,
  });

  final Color accent;
  final int count;
  final VoidCallback onTap;
  final ValueChanged<double> onDrag;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      onVerticalDragUpdate: (d) => onDrag(d.delta.dy),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: 46,
            height: 46,
            decoration: BoxDecoration(
              color: AppColors.surface.withValues(alpha: 0.94),
              shape: BoxShape.circle,
              border: Border.all(
                color: accent.withValues(alpha: 0.55),
                width: 1.4,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Colors.black54,
                  blurRadius: 12,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            child: Icon(Icons.groups_rounded, color: accent, size: 24),
          ),
          if (count > 0)
            Positioned(
              right: -4,
              top: -4,
              child: Container(
                constraints: const BoxConstraints(minWidth: 18),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                decoration: BoxDecoration(
                  color: accent,
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: AppColors.bg, width: 1.5),
                ),
                child: Text(
                  '$count',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    height: 1.2,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _PanelItem extends StatelessWidget {
  const _PanelItem({
    required this.height,
    required this.fontSize,
    required this.accent,
    required this.icon,
    required this.label,
    required this.onTap,
    this.color,
  });

  final double height;
  final double fontSize;
  final Color accent;
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final fg = color ?? Colors.white;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: height,
          width: double.infinity,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Row(
              children: [
                Icon(icon, color: color ?? accent, size: 21),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: fg,
                      fontSize: fontSize,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

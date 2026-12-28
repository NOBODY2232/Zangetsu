// lib/features/watch_together/ui/party_player_route.dart
import 'package:flutter/material.dart';

import '../../../core/di/injector.dart';
import '../../../core/playback/resume_store.dart';
import '../../../core/playback/watch_history.dart';
import '../../../core/repository/catalogue_repository.dart';
import '../../player/player_screen.dart';
import '../model/room_state.dart';

/// Returns a [MaterialPageRoute] that opens [PlayerScreen] configured for a
/// Watch Party room.  Used both by [routeAfterJoin] (lobby screen) and by the
/// viewer follow-driver in [WatchTogetherController] so both code paths build
/// an identical player without a lobby↔controller import cycle.
///
/// `joinRoomCode` is passed so PlayerScreen treats this as a party launch
/// (in-app player + error screen instead of silently popping); its auto-join
/// is a no-op because the viewer is already in the room.
///
/// Every lookup goes through [CatalogueRepository] (the same router the Detail
/// screen uses), NOT the raw provider [SourceRepository]: the host is usually
/// watching from Z Mode (`sourceId == 'zm'`, `showUrl == 'zm://…'`), which only
/// the catalogue router can resolve into episodes and playable streams. The raw
/// provider repository has no provider named `zm`, so it used to hang forever
/// behind the "Loading…" screen.
MaterialPageRoute<dynamic> buildPartyPlayerRoute(RoomState room) {
  final repo = sl<CatalogueRepository>();
  return MaterialPageRoute(
    builder: (_) => PopScope(
      canPop: false,                          // viewer can't Back out of the synced player…
      onPopInvokedWithResult: (didPop, _) {}, // …they leave via the party bar's Leave
      child: PlayerScreen(
        sourceId: room.sourceId,
        episodesResolver: () => repo.episodes(
          room.showUrl,
          category: room.category,
          sourceId: room.sourceId,
        ),
        resumeEpisodeId: room.episodeId,
        resumeEpisodeNumber: room.episodeNumber,
        resumePosition: Duration(milliseconds: room.positionMs),
        resume: sl<ResumeStore>(),
        resolveSources: (u) =>
            repo.sources(u, sourceId: room.sourceId, fast: true),
        // Mirrors resolved after the first playable link keep landing in the
        // background so the Sources sheet fills in, same as a normal launch.
        pollSources: (u) => repo.polledSources(u, sourceId: room.sourceId),
        history: sl<WatchHistory>(),
        showTitle: room.showTitle,
        cover: room.cover,
        loadingBackdrop: room.cover,
        showUrl: room.showUrl,
        category: room.category,
        malId: room.malId,
        tmdbId: room.tmdbId,
        // Already joined, so PlayerScreen's auto-join is a no-op; passing the
        // code enables its "couldn't resolve the room's source" error screen
        // instead of silently popping back when the viewer lacks the source.
        joinRoomCode: room.code,
      ),
    ),
  );
}

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wetar/core/capabilities/platform_capabilities.dart';
import 'package:wetar/core/di/service_locator.dart';
import 'package:wetar/core/utils/numeral_formatter.dart';
import 'package:wetar/core/widgets/wetar_artwork_image.dart';
import 'package:wetar/core/widgets/wetar_brand_logo.dart';
import 'package:wetar/core/widgets/wetar_playing_bars_indicator.dart';
import 'package:wetar/core/widgets/wetar_responsive.dart';
import 'package:wetar/features/library/domain/library_models.dart';
import 'package:wetar/features/library/presentation/bloc/library_cubit.dart';
import 'package:wetar/features/library/presentation/screens/search_screen.dart';
import 'package:wetar/features/music_folders/presentation/bloc/music_folders_cubit.dart';
import 'package:wetar/features/music_folders/presentation/screens/folder_picker_screen.dart';
import 'package:wetar/features/personalization/domain/appearance_settings.dart';
import 'package:wetar/features/personalization/presentation/bloc/personalization_cubit.dart';
import 'package:wetar/features/personalization/presentation/theme/wetar_tokens.dart';
import 'package:wetar/features/personalization/presentation/widgets/wetar_background_renderer.dart';
import 'package:wetar/features/player/presentation/bloc/player_cubit.dart';
import 'package:wetar/features/playlists/presentation/bloc/playlists_cubit.dart';
import 'package:wetar/features/settings/presentation/bloc/settings_cubit.dart';
import 'package:wetar/l10n/app_localizations.dart';

/// Smart Home screen composed of reorderable & hideable user blocks.
class HomeScreen extends StatelessWidget {
  const HomeScreen({
    super.key,
    required this.onOpenNowPlaying,
    required this.onOpenFavorites,
    required this.onOpenPlaylists,
    required this.onOpenCarMode,
    required this.onOpenTrackDetails,
    required this.onAddToPlaylistRequested,
    this.onOpenRecentlyPlayed,
    this.onOpenRecentlyAdded,
    this.onOpenMostPlayed,
    this.onOpenFolders,
    this.onOpenStats,
  });

  final VoidCallback onOpenNowPlaying;
  final VoidCallback onOpenFavorites;
  final VoidCallback onOpenPlaylists;
  final VoidCallback onOpenCarMode;
  final ValueChanged<WetarTrack> onOpenTrackDetails;
  final ValueChanged<List<WetarTrack>> onAddToPlaylistRequested;
  final VoidCallback? onOpenRecentlyPlayed;
  final VoidCallback? onOpenRecentlyAdded;
  final VoidCallback? onOpenMostPlayed;
  final VoidCallback? onOpenFolders;
  final VoidCallback? onOpenStats;

  int _maybeWatchPlaylistsCount(BuildContext context) {
    try {
      return BlocProvider.of<PlaylistsCubit>(
        context,
        listen: true,
      ).state.playlists.length;
    } catch (_) {
      return 0;
    }
  }

  bool _hasBlockContent(
    HomeBlockKind block, {
    required LibraryState libState,
    required MusicFoldersState foldersState,
    required PlayerStateSnapshot playerState,
    required int playlistsCount,
  }) {
    return switch (block) {
      HomeBlockKind.continueListening => playerState.currentTrack != null,
      HomeBlockKind.quickActions => libState.allTracks.isNotEmpty,
      HomeBlockKind.recentlyAdded => libState.recentlyAddedTracks.isNotEmpty,
      HomeBlockKind.mostPlayed => libState.mostPlayedTracks.isNotEmpty,
      HomeBlockKind.folders => foldersState.selectedFolders.isNotEmpty,
      HomeBlockKind.playlists => playlistsCount > 0,
    };
  }

  String _homeBlockLabel(AppLocalizations l10n, HomeBlockKind kind) {
    return switch (kind) {
      HomeBlockKind.continueListening => l10n.homeContinueListening,
      HomeBlockKind.quickActions => l10n.homeQuickActions,
      HomeBlockKind.recentlyAdded => l10n.homeRecentlyAdded,
      HomeBlockKind.mostPlayed => l10n.homeMostPlayed,
      HomeBlockKind.folders => l10n.homeYourFolders,
      HomeBlockKind.playlists => l10n.homeYourPlaylists,
    };
  }

  void _showCustomizeHomeSheet(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tokens = context.wetarTokens;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: BlocBuilder<PersonalizationCubit, PersonalizationState>(
          builder: (ctx, pState) {
            final s = pState.settings;
            final cubit = ctx.read<PersonalizationCubit>();
            return SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                tokens.spacingMd,
                tokens.spacingSm,
                tokens.spacingMd,
                tokens.spacingLg,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: tokens.inkMuted.withValues(alpha: 0.4),
                      borderRadius: BorderRadius.circular(tokens.radiusPill),
                    ),
                  ),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          l10n.homeCustomizeBlocks,
                          style: Theme.of(ctx).textTheme.titleMedium,
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          const defaults = AppearanceSettings();
                          cubit.updateSettings(
                            s.copyWith(
                              homeBlocksOrder: defaults.homeBlocksOrder,
                              hiddenHomeBlocks: defaults.hiddenHomeBlocks,
                            ),
                          );
                        },
                        child: Text(l10n.actionReset),
                      ),
                    ],
                  ),
                  SizedBox(height: tokens.spacingXs),
                  ReorderableListView(
                    shrinkWrap: true,
                    buildDefaultDragHandles: false,
                    physics: const NeverScrollableScrollPhysics(),
                    onReorderItem: (oldIndex, newIndex) {
                      final list = List<HomeBlockKind>.from(s.homeBlocksOrder);
                      if (oldIndex < 0 || oldIndex >= list.length) return;
                      final moved = list.removeAt(oldIndex);
                      final safeNew = newIndex.clamp(0, list.length);
                      list.insert(safeNew, moved);
                      cubit.updateSettings(s.copyWith(homeBlocksOrder: list));
                    },
                    children: <Widget>[
                      for (var i = 0; i < s.homeBlocksOrder.length; i++)
                        Material(
                          key: ValueKey<HomeBlockKind>(s.homeBlocksOrder[i]),
                          color: Colors.transparent,
                          child: CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            value: !s.hiddenHomeBlocks.contains(
                              s.homeBlocksOrder[i],
                            ),
                            activeColor: tokens.accentPrimary,
                            title: Text(
                              _homeBlockLabel(l10n, s.homeBlocksOrder[i]),
                            ),
                            secondary: ReorderableDragStartListener(
                              index: i,
                              child: const Padding(
                                padding: EdgeInsets.all(4),
                                child: Icon(Icons.drag_handle_rounded),
                              ),
                            ),
                            onChanged: (show) {
                              final block = s.homeBlocksOrder[i];
                              final next = Set<HomeBlockKind>.from(
                                s.hiddenHomeBlocks,
                              );
                              if (show == true) {
                                next.remove(block);
                              } else {
                                next.add(block);
                              }
                              cubit.updateSettings(
                                s.copyWith(hiddenHomeBlocks: next.toList()),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tokens = context.wetarTokens;
    final appearance = context.select(
      (PersonalizationCubit c) => c.state.settings,
    );
    final numerals = context.select((SettingsCubit c) => c.state.numeralStyle);
    final minDurationSec = context.select(
      (SettingsCubit c) => c.state.minTrackDurationSec,
    );
    final libState = context.watch<LibraryCubit>().state;
    final foldersState = context.watch<MusicFoldersCubit>().state;
    final playerState = context.watch<PlayerCubit>().state;
    final playlistsCount = _maybeWatchPlaylistsCount(context);
    final thumbCache = sl<ThumbnailPathCache>();

    final visibleBlocks = appearance.homeBlocksOrder
        .where(
          (b) =>
              !appearance.hiddenHomeBlocks.contains(b) &&
              _hasBlockContent(
                b,
                libState: libState,
                foldersState: foldersState,
                playerState: playerState,
                playlistsCount: playlistsCount,
              ),
        )
        .toList();

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: WetarBackgroundRenderer(
        surfaceLocation: BackgroundScope.homeAndPlayer,
        activeTrack: playerState.currentTrack,
        isPlaying: playerState.isPlaying,
        child: SafeArea(
          top: false,
          child: CustomScrollView(
            slivers: <Widget>[
              SliverAppBar(
                pinned: true,
                backgroundColor: tokens.canvas.withValues(
                  alpha: appearance.backgroundScope == BackgroundScope.wholeApp
                      ? 0.36
                      : 0.72,
                ),
                surfaceTintColor: Colors.transparent,
                title: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    const WetarBrandLogo(size: 24),
                    SizedBox(width: tokens.spacingSm),
                    Flexible(
                      child: Text(
                        l10n.appName,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(1),
                  child: ColoredBox(
                    color: tokens.borderSubtle.withValues(alpha: 0.6),
                    child: const SizedBox(height: 1, width: double.infinity),
                  ),
                ),
                actions: <Widget>[
                  IconButton(
                    tooltip: l10n.actionSearch,
                    icon: const Icon(Icons.search_rounded),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => SearchScreen(
                          onOpenTrackDetails: onOpenTrackDetails,
                          onAddToPlaylistRequested: onAddToPlaylistRequested,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: l10n.playerCarMode,
                    icon: const Icon(Icons.directions_car_outlined),
                    onPressed: onOpenCarMode,
                  ),
                  IconButton(
                    tooltip: l10n.homeCustomizeBlocks,
                    icon: const Icon(Icons.tune_rounded),
                    onPressed: () => _showCustomizeHomeSheet(context),
                  ),
                ],
              ),
              if (foldersState.selectedFolders.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Padding(
                      padding: EdgeInsets.all(tokens.spacingLg),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            Icons.folder_open_rounded,
                            size: 62,
                            color: tokens.accentPrimary,
                          ),
                          SizedBox(height: tokens.spacingMd),
                          Text(
                            l10n.foldersEmptyTitle,
                            style: Theme.of(context).textTheme.titleLarge,
                            textAlign: TextAlign.center,
                          ),
                          SizedBox(height: tokens.spacingSm),
                          Text(
                            l10n.foldersEmptySubtitle,
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(color: tokens.inkMuted),
                            textAlign: TextAlign.center,
                          ),
                          SizedBox(height: tokens.spacingLg),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              backgroundColor: tokens.accentPrimary,
                            ),
                            onPressed: () async {
                              if (sl<PlatformCapabilities>()
                                  .supportsInAppFolderPicker) {
                                await Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => const FolderPickerScreen(),
                                  ),
                                );
                              } else {
                                await context
                                    .read<MusicFoldersCubit>()
                                    .pickSystemFolder();
                              }
                            },
                            icon: const Icon(Icons.add_rounded),
                            label: Text(l10n.foldersChooseCta),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              else if (visibleBlocks.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: _HomeFallbackState(
                    foldersState: foldersState,
                    libState: libState,
                    minDurationSec: minDurationSec,
                    onCustomizeHome: () => _showCustomizeHomeSheet(context),
                  ),
                )
              else
                SliverPadding(
                  padding: WetarResponsive.listPadding(
                    MediaQuery.sizeOf(context).width >= 760
                        ? (MediaQuery.sizeOf(context).width - 214)
                        : MediaQuery.sizeOf(context).width,
                    minHorizontal: tokens.spacingMd,
                    top: tokens.spacingMd,
                    bottom: tokens.spacingLg,
                    maxWidth: WetarResponsive.defaultDashboardMaxWidth,
                  ),
                  sliver: SliverList.separated(
                    itemCount: visibleBlocks.length,
                    separatorBuilder: (context, index) =>
                        SizedBox(height: tokens.spacingLg),
                    itemBuilder: (context, index) {
                      return _buildBlock(
                        context,
                        block: visibleBlocks[index],
                        libState: libState,
                        foldersState: foldersState,
                        playerState: playerState,
                        numerals: numerals,
                        thumbCache: thumbCache,
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBlock(
    BuildContext context, {
    required HomeBlockKind block,
    required LibraryState libState,
    required MusicFoldersState foldersState,
    required PlayerStateSnapshot playerState,
    required NumeralStyle numerals,
    required ThumbnailPathCache thumbCache,
  }) {
    final l10n = AppLocalizations.of(context);
    final tokens = context.wetarTokens;

    switch (block) {
      case HomeBlockKind.continueListening:
        final current = playerState.currentTrack;
        if (current == null) return const SizedBox.shrink();
        return Card(
          color: tokens.surface.withValues(alpha: 0.9),
          child: InkWell(
            borderRadius: BorderRadius.circular(tokens.radiusCard),
            onTap: onOpenNowPlaying,
            child: Padding(
              padding: EdgeInsets.all(tokens.spacingMd),
              child: Row(
                children: <Widget>[
                  WetarArtworkImage(
                    cacheKey: current.albumKey,
                    size: 64,
                    artworkUri: current.artworkUri,
                    filePath: current.filePath,
                    customArtPath: current.customArtPath,
                    thumbnailCache: thumbCache,
                  ),
                  SizedBox(width: tokens.spacingMd),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          l10n.homeContinueListening,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(color: tokens.accentPrimary),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          current.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        Text(
                          current.resolvedArtist(l10n.libraryUnknownArtist),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  IconButton.filled(
                    style: IconButton.styleFrom(
                      backgroundColor: tokens.accentPrimary,
                    ),
                    icon: Icon(
                      playerState.isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                    ),
                    onPressed: () =>
                        context.read<PlayerCubit>().togglePlayPause(),
                  ),
                ],
              ),
            ),
          ),
        );

      case HomeBlockKind.quickActions:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              l10n.homeQuickActions,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            SizedBox(height: tokens.spacingSm),
            Wrap(
              spacing: tokens.spacingSm,
              runSpacing: tokens.spacingSm,
              children: <Widget>[
                ActionChip(
                  avatar: Icon(
                    Icons.shuffle_rounded,
                    color: tokens.accentPrimary,
                  ),
                  label: Text(l10n.actionShuffleAll),
                  onPressed: () => context.read<PlayerCubit>().shuffleAll(
                    libState.allTracks,
                  ),
                ),
                ActionChip(
                  avatar: Icon(
                    Icons.favorite_rounded,
                    color: tokens.accentPrimary,
                  ),
                  label: Text(l10n.tabFavorites),
                  onPressed: onOpenFavorites,
                ),
                if (onOpenRecentlyPlayed != null)
                  ActionChip(
                    avatar: Icon(
                      Icons.history_rounded,
                      color: tokens.accentSecondary,
                    ),
                    label: Text(l10n.tabRecentlyPlayed),
                    onPressed: onOpenRecentlyPlayed,
                  ),
                if (onOpenStats != null)
                  ActionChip(
                    avatar: Icon(
                      Icons.insights_rounded,
                      color: tokens.accentSecondary,
                    ),
                    label: Text(l10n.homeListeningStats),
                    onPressed: onOpenStats,
                  ),
              ],
            ),
          ],
        );

      case HomeBlockKind.recentlyAdded:
        final recent = libState.recentlyAddedTracks;
        if (recent.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    l10n.homeRecentlyAdded,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (onOpenRecentlyAdded != null)
                  TextButton(
                    onPressed: onOpenRecentlyAdded,
                    child: Text(l10n.actionSeeAll),
                  ),
              ],
            ),
            SizedBox(height: tokens.spacingSm),
            SizedBox(
              height: 172,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: recent.length.clamp(0, 12),
                separatorBuilder: (context, index) =>
                    SizedBox(width: tokens.spacingMd),
                itemBuilder: (context, idx) {
                  final track = recent[idx];
                  final isCurrent =
                      track.stableKey == playerState.currentTrack?.stableKey;
                  return SizedBox(
                    width: 120,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(tokens.radiusCard),
                      onTap: () => context.read<PlayerCubit>().playTracks(
                        recent,
                        index: idx,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Stack(
                            children: <Widget>[
                              WetarArtworkImage(
                                cacheKey: track.albumKey,
                                size: 120,
                                artworkUri: track.artworkUri,
                                filePath: track.filePath,
                                customArtPath: track.customArtPath,
                                thumbnailCache: thumbCache,
                              ),
                              if (isCurrent)
                                Positioned(
                                  right: 8,
                                  bottom: 8,
                                  child: Container(
                                    padding: const EdgeInsets.all(5),
                                    decoration: BoxDecoration(
                                      color: Colors.black.withValues(
                                        alpha: 0.65,
                                      ),
                                      borderRadius: BorderRadius.circular(
                                        tokens.radiusPill,
                                      ),
                                      border: Border.all(
                                        color: tokens.accentInk,
                                      ),
                                    ),
                                    child: WetarPlayingBarsIndicator(
                                      isPlaying: playerState.isPlaying,
                                      color: tokens.accentInk,
                                      size: 13,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          SizedBox(height: tokens.spacingXs),
                          Text(
                            track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(
                                  color: isCurrent ? tokens.accentInk : null,
                                  fontWeight: isCurrent
                                      ? FontWeight.w700
                                      : null,
                                ),
                          ),
                          Text(
                            track.resolvedArtist(l10n.libraryUnknownArtist),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        );

      case HomeBlockKind.mostPlayed:
        final top = libState.mostPlayedTracks;
        if (top.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    l10n.homeMostPlayed,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (onOpenMostPlayed != null)
                  TextButton(
                    onPressed: onOpenMostPlayed,
                    child: Text(l10n.actionSeeAll),
                  ),
              ],
            ),
            SizedBox(height: tokens.spacingSm),
            Card(
              color: tokens.surface.withValues(alpha: 0.88),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  for (var i = 0; i < top.length.clamp(0, 5); i++)
                    ListTile(
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: tokens.spacingMd,
                      ),
                      leading: WetarArtworkImage(
                        cacheKey: top[i].albumKey,
                        size: 46,
                        artworkUri: top[i].artworkUri,
                        filePath: top[i].filePath,
                        customArtPath: top[i].customArtPath,
                        thumbnailCache: thumbCache,
                      ),
                      title: Text(
                        top[i].title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        top[i].resolvedArtist(l10n.libraryUnknownArtist),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Text(
                        NumeralFormatter.formatInt(top[i].playCount, numerals),
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(color: tokens.accentPrimary),
                      ),
                      onTap: () =>
                          context.read<PlayerCubit>().playTracks(top, index: i),
                    ),
                ],
              ),
            ),
          ],
        );

      case HomeBlockKind.folders:
        final previewFolders = foldersState.selectedFolders.take(6).toList();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    l10n.homeYourFolders,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (onOpenFolders != null)
                  TextButton(
                    onPressed: onOpenFolders,
                    child: Text(l10n.actionSeeAll),
                  ),
              ],
            ),
            SizedBox(height: tokens.spacingSm),
            Wrap(
              spacing: tokens.spacingSm,
              runSpacing: tokens.spacingSm,
              children: <Widget>[
                for (final f in previewFolders)
                  Builder(
                    builder: (context) {
                      final folderTracks = libState.allTracks
                          .where((t) => t.folderId == f.id)
                          .toList();
                      return InputChip(
                        avatar: const Icon(Icons.folder_rounded, size: 18),
                        label: Text(
                          '${f.displayName} (${NumeralFormatter.formatInt(f.trackCount, numerals)})',
                        ),
                        onPressed: () {
                          if (folderTracks.isNotEmpty) {
                            context.read<PlayerCubit>().playTracks(
                              folderTracks,
                            );
                          } else {
                            onOpenFolders?.call();
                          }
                        },
                      );
                    },
                  ),
                if (foldersState.selectedFolders.length > 6 &&
                    onOpenFolders != null)
                  ActionChip(
                    avatar: const Icon(Icons.chevron_right_rounded, size: 18),
                    label: Text(l10n.actionSeeAll),
                    onPressed: onOpenFolders,
                  ),
              ],
            ),
          ],
        );

      case HomeBlockKind.playlists:
        return Card(
          color: tokens.surface.withValues(alpha: 0.88),
          child: ListTile(
            leading: Icon(
              Icons.queue_music_rounded,
              color: tokens.accentPrimary,
            ),
            title: Text(l10n.homeYourPlaylists),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: onOpenPlaylists,
          ),
        );
    }
  }
}

class _HomeFallbackState extends StatelessWidget {
  const _HomeFallbackState({
    required this.foldersState,
    required this.libState,
    required this.minDurationSec,
    required this.onCustomizeHome,
  });

  final MusicFoldersState foldersState;
  final LibraryState libState;
  final int minDurationSec;
  final VoidCallback onCustomizeHome;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tokens = context.wetarTokens;

    if (foldersState.scanProgress.isScanning || libState.isLoading) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(tokens.spacingLg),
          child: Card(
            color: tokens.surface.withValues(alpha: 0.9),
            child: Padding(
              padding: EdgeInsets.all(tokens.spacingLg),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const CircularProgressIndicator(),
                  SizedBox(height: tokens.spacingMd),
                  if (foldersState.scanProgress.isScanning) ...<Widget>[
                    Text(
                      l10n.foldersScanProgress(
                        foldersState.scanProgress.currentFolderName,
                        foldersState.scanProgress.processedCount,
                        foldersState.scanProgress.totalCount,
                      ),
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                    SizedBox(height: tokens.spacingSm),
                    LinearProgressIndicator(
                      value: foldersState.scanProgress.fraction,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (libState.allTracks.isEmpty) {
      final hasFilteredShortTracks =
          foldersState.totalLibraryTracks > 0 && minDurationSec > 0;
      return Center(
        child: Padding(
          padding: EdgeInsets.all(tokens.spacingLg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.library_music_outlined,
                size: 56,
                color: tokens.accentPrimary,
              ),
              SizedBox(height: tokens.spacingMd),
              Text(
                l10n.libraryFilteredEmpty,
                style: Theme.of(context).textTheme.titleLarge,
                textAlign: TextAlign.center,
              ),
              SizedBox(height: tokens.spacingSm),
              Text(
                hasFilteredShortTracks
                    ? l10n.playbackMinDuration(minDurationSec)
                    : l10n.foldersSelectedSummary(
                        foldersState.selectedFolders.length,
                        foldersState.totalLibraryTracks,
                      ),
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: tokens.inkMuted),
                textAlign: TextAlign.center,
              ),
              SizedBox(height: tokens.spacingLg),
              Wrap(
                spacing: tokens.spacingSm,
                runSpacing: tokens.spacingSm,
                alignment: WrapAlignment.center,
                children: <Widget>[
                  if (hasFilteredShortTracks)
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: tokens.accentPrimary,
                      ),
                      onPressed: () {
                        final settings = context.read<SettingsCubit>();
                        settings.update(
                          settings.state.copyWith(minTrackDurationSec: 0),
                        );
                      },
                      icon: const Icon(Icons.timer_off_outlined),
                      label: Text(l10n.playbackMinDuration(0)),
                    ),
                  FilledButton.tonalIcon(
                    onPressed: () =>
                        context.read<MusicFoldersCubit>().rescanAll(),
                    icon: const Icon(Icons.refresh_rounded),
                    label: Text(l10n.actionRescan),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    return Center(
      child: Padding(
        padding: EdgeInsets.all(tokens.spacingLg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.tune_rounded, size: 48, color: tokens.accentPrimary),
            SizedBox(height: tokens.spacingMd),
            Text(
              l10n.homeCustomizeBlocks,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            SizedBox(height: tokens.spacingMd),
            FilledButton.tonalIcon(
              onPressed: onCustomizeHome,
              icon: const Icon(Icons.tune_rounded),
              label: Text(l10n.homeCustomizeBlocks),
            ),
          ],
        ),
      ),
    );
  }
}

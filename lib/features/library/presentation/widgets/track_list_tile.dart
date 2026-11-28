import 'package:material_ui/material_ui.dart';
import 'package:wetar/core/utils/numeral_formatter.dart';
import 'package:wetar/core/widgets/wetar_artwork_image.dart';
import 'package:wetar/core/widgets/wetar_playing_bars_indicator.dart';
import 'package:wetar/features/library/domain/library_models.dart';
import 'package:wetar/features/personalization/presentation/theme/wetar_tokens.dart';
import 'package:wetar/l10n/app_localizations.dart';

/// Fixed-extent track row engineered for 60/120fps scrolling across 20,000+ tracks.
class TrackListTile extends StatelessWidget {
  const TrackListTile({
    super.key,
    required this.track,
    required this.isPlayingTrack,
    this.isActivelyPlaying = false,
    required this.showArtwork,
    required this.numeralStyle,
    required this.thumbnailCache,
    required this.onTap,
    this.isSelected = false,
    this.isSelectionMode = false,
    this.onLongPress,
    this.onMorePressed,
    this.onCloudTap,
  });

  final WetarTrack track;
  final bool isPlayingTrack;
  final bool isActivelyPlaying;
  final bool showArtwork;
  final NumeralStyle numeralStyle;
  final ThumbnailPathCache? thumbnailCache;
  final VoidCallback onTap;
  final bool isSelected;
  final bool isSelectionMode;
  final VoidCallback? onLongPress;
  final VoidCallback? onMorePressed;
  final VoidCallback? onCloudTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.wetarTokens;
    final l10n = AppLocalizations.of(context);
    final textTheme = Theme.of(context).textTheme;
    final activeAccent = tokens.accentInk;

    final Color rowBg;
    if (isSelected) {
      rowBg = tokens.accentPrimary.withValues(alpha: 0.16);
    } else if (isPlayingTrack) {
      rowBg = Color.alphaBlend(
        tokens.accentPrimary.withValues(alpha: 0.18),
        tokens.surface.withValues(alpha: 0.55),
      );
    } else {
      rowBg = Colors.transparent;
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTapUp: (onMorePressed != null && !isSelectionMode)
          ? (_) => onMorePressed!()
          : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: tokens.listRowExtent),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: isPlayingTrack ? tokens.spacingSm : 0,
            vertical: isPlayingTrack ? 2 : 0,
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: rowBg,
              borderRadius: isPlayingTrack
                  ? BorderRadius.circular(tokens.radiusCard * 0.85)
                  : BorderRadius.zero,
              border: isPlayingTrack
                  ? Border.all(
                      color: activeAccent.withValues(alpha: 0.45),
                      width: 1.0,
                    )
                  : null,
            ),
            child: Material(
              color: Colors.transparent,
              borderRadius: isPlayingTrack
                  ? BorderRadius.circular(tokens.radiusCard * 0.85)
                  : BorderRadius.zero,
              child: InkWell(
                borderRadius: isPlayingTrack
                    ? BorderRadius.circular(tokens.radiusCard * 0.85)
                    : BorderRadius.zero,
                onTap: track.isCloudPending ? onCloudTap : onTap,
                onLongPress: onLongPress,
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: isPlayingTrack
                        ? tokens.spacingSm * 1.25
                        : tokens.spacingMd,
                    vertical: tokens.spacingXs,
                  ),
                  child: Row(
                    children: <Widget>[
                      if (isSelectionMode)
                        Padding(
                          padding: EdgeInsetsDirectional.only(
                            end: tokens.spacingSm,
                          ),
                          child: Checkbox(
                            value: isSelected,
                            activeColor: tokens.accentPrimary,
                            onChanged: (_) => onTap(),
                          ),
                        )
                      else if (showArtwork) ...<Widget>[
                        Stack(
                          alignment: Alignment.center,
                          children: <Widget>[
                            WetarArtworkImage(
                              cacheKey: track.albumKey,
                              size: tokens.listRowExtent - 18,
                              artworkUri: track.artworkUri,
                              filePath: track.filePath,
                              customArtPath: track.customArtPath,
                              thumbnailCache: thumbnailCache,
                              decodeSizePx: 144,
                            ),
                            if (isPlayingTrack)
                              Container(
                                width: tokens.listRowExtent - 18,
                                height: tokens.listRowExtent - 18,
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.48),
                                  borderRadius: BorderRadius.circular(
                                    tokens.radiusCard * 0.5,
                                  ),
                                ),
                                child: Center(
                                  child: WetarPlayingBarsIndicator(
                                    isPlaying: isActivelyPlaying,
                                    color: Colors.white,
                                    size: 18,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        SizedBox(width: tokens.spacingMd * 0.75),
                      ],
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodyLarge?.copyWith(
                                color: isPlayingTrack
                                    ? activeAccent
                                    : tokens.inkPrimary,
                                fontWeight: isPlayingTrack
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Row(
                              children: <Widget>[
                                if (track.isCloudPending)
                                  Padding(
                                    padding: EdgeInsetsDirectional.only(
                                      end: tokens.spacingXs,
                                    ),
                                    child: Icon(
                                      Icons.cloud_download_outlined,
                                      size: 14,
                                      color: tokens.accentSecondary,
                                    ),
                                  ),
                                Expanded(
                                  child: Text(
                                    _subtitleLabel(track, l10n),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.bodySmall,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      if (isPlayingTrack) ...<Widget>[
                        SizedBox(width: tokens.spacingSm),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: tokens.accentPrimary.withValues(alpha: 0.2),
                            borderRadius: BorderRadius.circular(
                              tokens.radiusPill,
                            ),
                          ),
                          child: WetarPlayingBarsIndicator(
                            isPlaying: isActivelyPlaying,
                            color: activeAccent,
                            size: 13,
                          ),
                        ),
                      ],
                      SizedBox(width: tokens.spacingSm),
                      Text(
                        NumeralFormatter.formatDuration(
                          track.duration,
                          numeralStyle,
                        ),
                        style: textTheme.labelMedium?.copyWith(
                          color: isPlayingTrack
                              ? activeAccent
                              : tokens.inkMuted,
                          fontWeight: isPlayingTrack
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                      if (onMorePressed != null && !isSelectionMode)
                        IconButton(
                          icon: const Icon(Icons.more_vert_rounded, size: 20),
                          color: isPlayingTrack
                              ? activeAccent
                              : tokens.inkMuted,
                          onPressed: onMorePressed,
                          tooltip: l10n.playerTrackDetails,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _subtitleLabel(WetarTrack track, AppLocalizations l10n) {
    if (track.hasKnownArtist && track.hasKnownAlbum) {
      return '${track.artist.trim()} • ${track.album.trim()}';
    }
    if (track.hasKnownArtist) {
      return track.artist.trim();
    }
    if (track.hasKnownAlbum) {
      return '${l10n.libraryUnknownArtist} • ${track.album.trim()}';
    }
    return l10n.libraryUnknownArtist;
  }
}

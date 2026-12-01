import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:wetar/core/database/wetar_database.dart';
import 'package:wetar/core/logging/app_logger.dart';
import 'package:wetar/features/personalization/domain/appearance_settings.dart';
import 'package:wetar/features/personalization/presentation/bloc/personalization_cubit.dart';
import 'package:wetar/features/settings/domain/playback_settings.dart';
import 'package:wetar/features/settings/presentation/bloc/settings_cubit.dart';

/// Local versioned JSON backup & restore of appearance, playback settings,
/// selected folders, playlists, user track meta, and equalizer presets.
class BackupService {
  BackupService(this._db, this._personalizationCubit, this._settingsCubit);

  final WetarDatabase _db;
  final PersonalizationCubit _personalizationCubit;
  final SettingsCubit _settingsCubit;

  static const int currentBackupVersion = 2;

  Future<String> exportToJson() => _db.transaction(() async {
    final folders = await (_db.select(_db.selectedFolders)).get();
    final playlists = await (_db.select(_db.playlists)).get();
    final entries = await (_db.select(_db.playlistEntries)).get();
    final meta = await (_db.select(_db.trackUserMeta)).get();
    final eqPresets = await (_db.select(_db.equalizerPresets)).get();
    final history = await _db.select(_db.playHistoryEvents).get();

    final payload = <String, dynamic>{
      'format': 'wetar.backup',
      'version': currentBackupVersion,
      'exportedAt': DateTime.now().toIso8601String(),
      'appearance': _personalizationCubit.state.settings.toJson(),
      'playback': _settingsCubit.state.toJson(),
      'selectedFolders': folders
          .map(
            (f) => <String, dynamic>{
              'rootPath': f.rootPath,
              'sourceKind': f.sourceKind,
              'displayName': f.displayName,
              'volumeLabel': f.volumeLabel,
              'includeSubfolders': f.includeSubfolders,
              'excludedSubfoldersJson': f.excludedSubfoldersJson,
            },
          )
          .toList(),
      'playlists': playlists
          .map(
            (p) => <String, dynamic>{
              'oldId': p.id,
              'name': p.name,
              'smartKind': p.smartKind,
              'createdAt': p.createdAt,
              'updatedAt': p.updatedAt,
            },
          )
          .toList(),
      'playlistEntries': entries
          .map(
            (e) => <String, dynamic>{
              'oldPlaylistId': e.playlistId,
              'trackStableKey': e.trackStableKey,
              'position': e.position,
              'addedAt': e.addedAt,
            },
          )
          .toList(),
      'trackUserMeta': meta
          .map(
            (m) => <String, dynamic>{
              'stableKey': m.stableKey,
              'isFavorite': m.isFavorite,
              'playCount': m.playCount,
              'lastPlayedAt': m.lastPlayedAt,
              'rememberedPositionMs': m.rememberedPositionMs,
              'lyricOffsetMs': m.lyricOffsetMs,
            },
          )
          .toList(),
      'listeningHistory': history
          .map(
            (event) => <String, dynamic>{
              'stableKey': event.trackStableKey,
              'title': event.trackTitle,
              'artist': event.artistName,
              'album': event.albumName,
              'playedAt': event.playedAt,
              'listenedMs': event.listenedMs,
            },
          )
          .toList(),
      'equalizerPresets': eqPresets
          .map(
            (e) => <String, dynamic>{
              'name': e.name,
              'bandGainsJson': e.bandGainsJson,
              'bassBoostStrength': e.bassBoostStrength,
              'virtualizerStrength': e.virtualizerStrength,
              'loudnessGainMb': e.loudnessGainMb,
            },
          )
          .toList(),
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  });

  Future<bool> importFromJson(String rawJson) async =>
      await restoreFromJson(rawJson) != null;

  Future<({int foldersToReselect})?> restoreFromJson(String rawJson) async {
    AppearanceSettings? previousAppearance;
    PlaybackSettings? previousPlayback;
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map<String, dynamic> ||
          decoded['format'] != 'wetar.backup') {
        return null;
      }
      final version = decoded['version'];
      if (version is! int || version < 1 || version > currentBackupVersion) {
        return null;
      }

      final appearance = decoded['appearance'] as Map<String, dynamic>?;
      final playback = decoded['playback'] as Map<String, dynamic>?;
      final nextAppearance = appearance == null
          ? null
          : AppearanceSettingsMigration.fromJsonSafe(appearance);
      final nextPlayback = playback == null
          ? null
          : PlaybackSettings.fromJsonSafe(playback);
      final folders = _records(decoded, 'selectedFolders');
      final playlists = _records(decoded, 'playlists');
      final entries = _records(decoded, 'playlistEntries');
      final meta = _records(decoded, 'trackUserMeta');
      final history = _records(decoded, 'listeningHistory');
      final presets = _records(decoded, 'equalizerPresets');

      return await _db.transaction(() async {
        final foldersToReselect = await _restoreFolders(folders);
        await _restorePlaylists(playlists, entries);
        await _restoreTrackMetadata(meta);
        await _restoreHistory(history);
        await _restorePresets(presets);

        if (nextAppearance != null) {
          previousAppearance = _personalizationCubit.state.settings;
          await _personalizationCubit.updateSettings(nextAppearance);
        }
        if (nextPlayback != null) {
          previousPlayback = _settingsCubit.state;
          await _settingsCubit.update(
            nextPlayback.copyWith(
              hasCompletedOnboarding:
                  _settingsCubit.state.hasCompletedOnboarding ||
                  nextPlayback.hasCompletedOnboarding,
            ),
          );
        }
        return (foldersToReselect: foldersToReselect);
      });
    } catch (error, stack) {
      try {
        final appearance = previousAppearance;
        if (appearance != null) {
          await _personalizationCubit.updateSettings(appearance);
        }
        final playback = previousPlayback;
        if (playback != null) await _settingsCubit.update(playback);
      } catch (rollbackError, rollbackStack) {
        AppLogger.error(
          'Backup',
          'Could not roll back restored preferences',
          errorObj: rollbackError,
          stackTrace: rollbackStack,
        );
      }
      AppLogger.error(
        'Backup',
        'Restore failed',
        errorObj: error,
        stackTrace: stack,
      );
      return null;
    }
  }

  static List<Map<String, dynamic>> _records(
    Map<String, dynamic> data,
    String key,
  ) {
    final values = data[key] as List<dynamic>?;
    return values == null ? [] : values.cast<Map<String, dynamic>>().toList();
  }

  static String _requiredText(Map<String, dynamic> row, String key) {
    final value = row[key] as String?;
    if (value == null || value.trim().isEmpty) {
      throw FormatException('Missing backup field: $key');
    }
    return value;
  }

  Future<int> _restoreFolders(List<Map<String, dynamic>> folders) async {
    final existing = {
      for (final folder in await _db.select(_db.selectedFolders).get())
        folder.rootPath: folder,
    };
    final needsAccess = <String>{};
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final folder in folders) {
      final path = _requiredText(folder, 'rootPath');
      final kind = folder['sourceKind'] as String? ?? 'mediastore';
      final includeSubfolders = folder['includeSubfolders'] as bool? ?? true;
      final exclusions = folder['excludedSubfoldersJson'] as String? ?? '[]';
      (jsonDecode(exclusions) as List<dynamic>).cast<String>().toList();
      final old = existing[path];
      if (old == null && kind != 'mediastore') {
        // File-provider permission must come from the system picker on this device.
        needsAccess.add(path);
        continue;
      }
      if (old != null) {
        if (!old.isAvailable &&
            (old.sourceKind == 'bookmark' || old.sourceKind == 'saf')) {
          needsAccess.add(path);
        }
        await (_db.update(
          _db.selectedFolders,
        )..where((row) => row.id.equals(old.id))).write(
          SelectedFoldersCompanion(
            includeSubfolders: Value(includeSubfolders),
            excludedSubfoldersJson: Value(exclusions),
          ),
        );
        continue;
      }
      await _db
          .into(_db.selectedFolders)
          .insert(
            SelectedFoldersCompanion.insert(
              rootPath: path,
              sourceKind: Value(kind),
              displayName: folder['displayName'] as String? ?? path,
              volumeLabel: Value(
                folder['volumeLabel'] as String? ?? 'Device Storage',
              ),
              includeSubfolders: Value(includeSubfolders),
              excludedSubfoldersJson: Value(exclusions),
              addedAt: now,
            ),
            mode: InsertMode.insertOrIgnore,
          );
    }
    return needsAccess.length;
  }

  Future<void> _restorePlaylists(
    List<Map<String, dynamic>> playlists,
    List<Map<String, dynamic>> entries,
  ) async {
    final existing = await _db.select(_db.playlists).get();
    final playlistIdMap = <int, int>{};
    final claimedIds = <int>{};
    for (final playlist in playlists) {
      final oldId = playlist['oldId'] as int;
      final name = _requiredText(playlist, 'name');
      final smartKind = playlist['smartKind'] as String?;
      final createdAt = playlist['createdAt'] as int;
      final updatedAt = playlist['updatedAt'] as int;
      if (playlistIdMap.containsKey(oldId)) {
        throw const FormatException('Duplicate playlist ID in backup');
      }
      final matches = existing.where(
        (row) =>
            !claimedIds.contains(row.id) &&
            row.name == name &&
            row.smartKind == smartKind &&
            row.createdAt == createdAt,
      );
      final existingId =
          matches.where((row) => row.id == oldId).firstOrNull?.id ??
          matches.firstOrNull?.id;
      final id =
          existingId ??
          await _db
              .into(_db.playlists)
              .insert(
                PlaylistsCompanion.insert(
                  name: name,
                  smartKind: Value(smartKind),
                  createdAt: createdAt,
                  updatedAt: updatedAt,
                ),
              );
      playlistIdMap[oldId] = id;
      claimedIds.add(id);
    }

    final additions = <int, List<PlaylistEntriesCompanion>>{};
    for (final entry in entries) {
      final playlistId = playlistIdMap[entry['oldPlaylistId'] as int];
      final key = _requiredText(entry, 'trackStableKey');
      final position = entry['position'] as int;
      final addedAt = entry['addedAt'] as int;
      if (playlistId == null) {
        throw const FormatException('Playlist entry has no parent');
      }
      additions
          .putIfAbsent(playlistId, () => [])
          .add(
            PlaylistEntriesCompanion.insert(
              playlistId: playlistId,
              trackStableKey: key,
              position: position,
              addedAt: addedAt,
            ),
          );
    }
    for (final MapEntry(key: id, value: items) in additions.entries) {
      final current =
          await (_db.select(_db.playlistEntries)
                ..where((row) => row.playlistId.equals(id))
                ..orderBy([(row) => OrderingTerm.desc(row.position)]))
              .get();
      final seen = current.map((row) => row.trackStableKey).toSet();
      var position = current.isEmpty ? 0 : current.first.position + 1;
      items.sort((a, b) => a.position.value.compareTo(b.position.value));
      await _db.batch((batch) {
        for (final item in items) {
          if (seen.add(item.trackStableKey.value)) {
            batch.insert(
              _db.playlistEntries,
              item.copyWith(position: Value(position++)),
            );
          }
        }
      });
    }
  }

  Future<void> _restoreTrackMetadata(List<Map<String, dynamic>> meta) async {
    await _db.batch((batch) {
      batch.insertAllOnConflictUpdate(
        _db.trackUserMeta,
        meta.map(
          (row) => TrackUserMetaCompanion.insert(
            stableKey: _requiredText(row, 'stableKey'),
            isFavorite: Value(row['isFavorite'] as bool? ?? false),
            playCount: Value((row['playCount'] as int? ?? 0).clamp(0, 1 << 31)),
            lastPlayedAt: Value(row['lastPlayedAt'] as int?),
            rememberedPositionMs: Value(row['rememberedPositionMs'] as int?),
            lyricOffsetMs: Value(row['lyricOffsetMs'] as int? ?? 0),
          ),
        ),
      );
    });
  }

  Future<void> _restoreHistory(List<Map<String, dynamic>> history) async {
    if (history.isEmpty) return;
    final existing = {
      for (final event in await _db.select(_db.playHistoryEvents).get())
        (event.trackStableKey, event.playedAt): event,
    };
    final seen = <(String, int)>{};
    await _db.batch((batch) {
      for (final row in history) {
        final key = _requiredText(row, 'stableKey');
        final playedAt = row['playedAt'] as int;
        final listenedMs = (row['listenedMs'] as int).clamp(0, 86400000);
        final title = row['title'] as String;
        final artist = row['artist'] as String;
        final album = row['album'] as String;
        if (!seen.add((key, playedAt))) continue;
        final old = existing[(key, playedAt)];
        if (old != null) {
          if (listenedMs > old.listenedMs) {
            batch.update(
              _db.playHistoryEvents,
              PlayHistoryEventsCompanion(listenedMs: Value(listenedMs)),
              where: (row) => row.id.equals(old.id),
            );
          }
          continue;
        }
        batch.insert(
          _db.playHistoryEvents,
          PlayHistoryEventsCompanion.insert(
            trackStableKey: key,
            trackTitle: title,
            artistName: artist,
            albumName: album,
            playedAt: playedAt,
            listenedMs: listenedMs,
          ),
        );
      }
    });
  }

  Future<void> _restorePresets(List<Map<String, dynamic>> presets) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.batch((batch) {
      for (final row in presets) {
        final name = _requiredText(row, 'name');
        final gains = _requiredText(row, 'bandGainsJson');
        (jsonDecode(gains) as List<dynamic>).cast<num>().toList();
        batch.insert(
          _db.equalizerPresets,
          EqualizerPresetsCompanion.insert(
            name: name,
            isCustom: const Value(true),
            bandGainsJson: gains,
            bassBoostStrength: Value(
              (row['bassBoostStrength'] as int? ?? 0).clamp(0, 1000),
            ),
            virtualizerStrength: Value(
              (row['virtualizerStrength'] as int? ?? 0).clamp(0, 1000),
            ),
            loudnessGainMb: Value(
              (row['loudnessGainMb'] as int? ?? 0).clamp(0, 1500),
            ),
            updatedAt: now,
          ),
          mode: InsertMode.insertOrIgnore,
        );
      }
    });
  }
}

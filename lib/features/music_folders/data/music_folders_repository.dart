import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../../../core/database/wetar_database.dart';
import '../../../core/logging/app_logger.dart';
import '../../../core/platform/platform_interfaces.dart';
import '../../../core/utils/arabic_normalizer.dart';
import '../domain/audio_format_policy.dart';
import '../domain/music_folder_models.dart';
import '../domain/scan_diff_engine.dart';

/// Owns the user-selected folder whitelist and incremental folder-scoped scanning.
/// Never triggers full-device scans and never modifies or deletes user audio files.
class MusicFoldersRepository {
  MusicFoldersRepository(
    this._db,
    this._librarySource,
    this._folderPickerService,
  );

  final WetarDatabase _db;
  final LibrarySource _librarySource;
  final FolderPickerService _folderPickerService;

  final StreamController<ScanProgress> _scanController =
      StreamController<ScanProgress>.broadcast();
  final StreamController<void> _scopeChanges =
      StreamController<void>.broadcast();
  bool _cancelRequested = false;
  Future<void> _scanChainTail = Future<void>.value();
  final Set<int> _pendingFolderIds = <int>{};
  Future<void>? _pendingScan;
  Future<void>? _initialAudioCleanup;

  Stream<ScanProgress> get scanProgressStream => _scanController.stream;
  Stream<void> get scopeChanges => _scopeChanges.stream;

  void cancelCurrentScan() {
    _cancelRequested = true;
    _pendingFolderIds.clear();
    _reportScanProgress(const ScanProgress.idle());
  }

  void _reportScanProgress(ScanProgress progress) {
    if (!_scanController.isClosed) _scanController.add(progress);
  }

  void _notifyScopeChanged() {
    if (!_scopeChanges.isClosed) _scopeChanges.add(null);
  }

  /// Watches all selected folders with live per-folder track counts.
  Stream<List<SelectedFolderEntity>> watchSelectedFolders() {
    const sql = '''
      SELECT sf.*,
             (SELECT COUNT(*) FROM tracks t WHERE t.folder_id = sf.id) AS track_count
      FROM selected_folders sf
      ORDER BY sf.display_name COLLATE NOCASE ASC
    ''';
    return _db
        .customSelect(
          sql,
          readsFrom: <ResultSetImplementation<dynamic, dynamic>>{
            _db.selectedFolders,
            _db.tracks,
          },
        )
        .watch()
        .map((rows) {
          return rows.map((r) {
            return SelectedFolderEntity(
              id: r.read<int>('id'),
              rootPath: r.read<String>('root_path'),
              sourceKind: r.read<String>('source_kind'),
              bookmarkData: r.readNullable<String>('bookmark_data'),
              displayName: r.read<String>('display_name'),
              volumeLabel: r.read<String>('volume_label'),
              includeSubfolders: r.read<bool>('include_subfolders'),
              excludedSubfolders: SelectedFolderEntity.decodeExcluded(
                r.read<String>('excluded_subfolders_json'),
              ),
              isAvailable: r.read<bool>('is_available'),
              addedAt: r.read<int>('added_at'),
              lastScannedAt: r.read<int>('last_scanned_at'),
              trackCount: r.read<int>('track_count'),
            );
          }).toList();
        });
  }

  Future<List<SelectedFolderEntity>> getSelectedFolders() async {
    return watchSelectedFolders().first;
  }

  Future<List<DiscoveredAudioFolder>> discoverDeviceAudioFolders() {
    return _librarySource.listAudioFolders();
  }

  /// Applies a chosen batch from the in-app picker incrementally:
  /// newly checked folders are persisted right away in one transaction while
  /// scanning runs in the background (unless [waitForScan] is true).
  Future<void> applyFolderSelection(
    List<DiscoveredAudioFolder> desiredFolders, {
    bool waitForScan = false,
  }) async {
    final existing = await (_db.select(_db.selectedFolders)).get();
    final existingByPath = <String, SelectedFolder>{
      for (final f in existing) f.rootPath: f,
    };
    final desiredPaths = desiredFolders.map((d) => d.rootPath).toSet();
    final idsToRemove = <int>[
      for (final folder in existing)
        if (folder.sourceKind == 'mediastore' &&
            !desiredPaths.contains(folder.rootPath))
          folder.id,
    ];
    final toInsert = <DiscoveredAudioFolder>[
      for (final candidate in desiredFolders)
        if (!existingByPath.containsKey(candidate.rootPath)) candidate,
    ];

    final affectedIds = <int>{
      for (final folder in existing)
        if (desiredPaths.contains(folder.rootPath) &&
            (folder.lastScannedAt == 0 || !folder.isAvailable))
          folder.id,
      ..._overlappingFolderIds(
        existing,
        existing.where((folder) => idsToRemove.contains(folder.id)),
      ),
    };
    if (idsToRemove.isNotEmpty || toInsert.isNotEmpty) {
      final now = DateTime.now().millisecondsSinceEpoch;
      await _db.transaction(() async {
        if (idsToRemove.isNotEmpty) {
          for (var i = 0; i < idsToRemove.length; i += 400) {
            final chunk = idsToRemove.sublist(
              i,
              (i + 400).clamp(0, idsToRemove.length),
            );
            await (_db.delete(
              _db.selectedFolders,
            )..where((t) => t.id.isIn(chunk))).go();
          }
        }
        if (toInsert.isNotEmpty) {
          await _db.batch((Batch batch) {
            for (final candidate in toInsert) {
              batch.insert(
                _db.selectedFolders,
                SelectedFoldersCompanion.insert(
                  rootPath: candidate.rootPath,
                  sourceKind: Value(candidate.sourceKind),
                  bookmarkData: Value(candidate.bookmarkData),
                  displayName: candidate.displayName,
                  volumeLabel: Value(candidate.volumeLabel),
                  addedAt: now,
                ),
                mode: InsertMode.insertOrIgnore,
              );
            }
          });
          final insertedPaths = toInsert.map((e) => e.rootPath).toList();
          for (var i = 0; i < insertedPaths.length; i += 400) {
            final chunk = insertedPaths.sublist(
              i,
              (i + 400).clamp(0, insertedPaths.length),
            );
            final rows = await (_db.select(
              _db.selectedFolders,
            )..where((t) => t.rootPath.isIn(chunk))).get();
            affectedIds.addAll(rows.map((r) => r.id));
          }
        }
      });
    }

    if (affectedIds.isNotEmpty) {
      final scan = scanFoldersByIds(affectedIds.toList());
      if (waitForScan) {
        await scan;
        await _refreshPlatformWatchers();
      } else {
        unawaited(
          scan.then((_) => _refreshPlatformWatchers()).catchError((
            Object e,
            StackTrace st,
          ) {
            AppLogger.error(
              'MusicFolders',
              'Background folder scan failed',
              errorObj: e,
              stackTrace: st,
            );
          }),
        );
      }
    } else {
      if (idsToRemove.isNotEmpty) _notifyScopeChanged();
      await _refreshPlatformWatchers();
    }
  }

  Future<SelectedFolderEntity?> addSystemPickedFolder() async {
    final picked = await _folderPickerService.pickSystemFolder();
    if (picked == null) return null;
    final folder = await addOrReactivateFolder(
      rootPath: picked.rootPath,
      displayName: picked.displayName,
      sourceKind: picked.sourceKind,
      bookmarkData: picked.bookmarkData,
    );
    return folder;
  }

  Future<SelectedFolderEntity> addOrReactivateFolder({
    required String rootPath,
    required String displayName,
    String sourceKind = 'mediastore',
    String volumeLabel = 'Device Storage',
    String? bookmarkData,
  }) async {
    final existing = await (_db.select(
      _db.selectedFolders,
    )..where((t) => t.rootPath.equals(rootPath))).getSingleOrNull();
    final now = DateTime.now().millisecondsSinceEpoch;
    final int id;
    if (existing != null) {
      id = existing.id;
      await (_db.update(
        _db.selectedFolders,
      )..where((t) => t.id.equals(id))).write(
        SelectedFoldersCompanion(
          isAvailable: const Value(true),
          bookmarkData: bookmarkData != null
              ? Value(bookmarkData)
              : const Value.absent(),
        ),
      );
    } else {
      id = await _db
          .into(_db.selectedFolders)
          .insert(
            SelectedFoldersCompanion.insert(
              rootPath: rootPath,
              sourceKind: Value(sourceKind),
              bookmarkData: Value(bookmarkData),
              displayName: displayName,
              volumeLabel: Value(volumeLabel),
              addedAt: now,
            ),
          );
    }

    await scanFoldersByIds(<int>[id]);
    await _refreshPlatformWatchers();
    final all = await getSelectedFolders();
    return all.firstWhere((f) => f.id == id);
  }

  Future<void> removeFolder(int folderId) async {
    final existing = await (_db.select(
      _db.selectedFolders,
    )..where((t) => t.id.equals(folderId))).getSingleOrNull();
    if (existing == null) return;
    await (_db.delete(
      _db.selectedFolders,
    )..where((t) => t.id.equals(folderId))).go();
    if (existing.bookmarkData != null) {
      await _folderPickerService.stopAccessingBookmark(existing.bookmarkData!);
    }
    final remaining = await _db.select(_db.selectedFolders).get();
    final overlapping = _overlappingFolderIds(remaining, [existing]);
    if (overlapping.isEmpty) {
      _notifyScopeChanged();
    } else {
      await scanFoldersByIds(overlapping.toList());
    }
    await _refreshPlatformWatchers();
  }

  Set<int> _overlappingFolderIds(
    Iterable<SelectedFolder> folders,
    Iterable<SelectedFolder> removed,
  ) {
    final removedIds = removed.map((folder) => folder.id).toSet();
    final removedPaths = removed
        .where((folder) => p.posix.isAbsolute(folder.rootPath))
        .map((folder) => p.posix.normalize(folder.rootPath))
        .toList();
    return {
      for (final folder in folders)
        if (!removedIds.contains(folder.id) &&
            p.posix.isAbsolute(folder.rootPath) &&
            removedPaths.any(
              (path) =>
                  p.posix.isWithin(p.posix.normalize(folder.rootPath), path) ||
                  p.posix.isWithin(path, p.posix.normalize(folder.rootPath)),
            ))
          folder.id,
    };
  }

  Future<void> setIncludeSubfolders(int folderId, bool include) async {
    await (_db.update(_db.selectedFolders)..where((t) => t.id.equals(folderId)))
        .write(SelectedFoldersCompanion(includeSubfolders: Value(include)));
    await scanFoldersByIds(<int>[folderId]);
  }

  Future<void> setExcludedSubfolders(
    int folderId,
    List<String> excludedPaths,
  ) async {
    await (_db.update(
      _db.selectedFolders,
    )..where((t) => t.id.equals(folderId))).write(
      SelectedFoldersCompanion(
        excludedSubfoldersJson: Value(
          SelectedFolderEntity.encodeExcluded(excludedPaths),
        ),
      ),
    );
    await scanFoldersByIds(<int>[folderId]);
  }

  /// Removes any previously indexed non-audio/video rows from the tracks table.
  Future<void> purgeNonAudioTracks() async {
    final rows = await _db
        .customSelect('SELECT stable_key, file_path, mime_type FROM tracks')
        .get();
    final invalidKeys = <String>[];
    for (final row in rows) {
      final key = row.read<String>('stable_key');
      final filePath = row.read<String>('file_path');
      final mimeType = row.read<String>('mime_type');
      final isVideo = AudioFormatPolicy.isVideoFile(
        pathOrName: filePath,
        mimeType: mimeType,
      );
      final isUnsupportedLocal =
          !filePath.startsWith('content://') &&
          !AudioFormatPolicy.isSupportedAudioFile(
            pathOrName: filePath,
            mimeType: mimeType,
          );
      if (isVideo || isUnsupportedLocal) {
        invalidKeys.add(key);
      }
    }
    if (invalidKeys.isEmpty) return;
    for (var i = 0; i < invalidKeys.length; i += 400) {
      final chunk = invalidKeys.sublist(
        i,
        (i + 400).clamp(0, invalidKeys.length),
      );
      await (_db.delete(
        _db.tracks,
      )..where((t) => t.stableKey.isIn(chunk))).go();
    }
  }

  /// Resolves bookmarks on Apple platforms and incrementally reconciles all selected folders.
  Future<void> reconcileAllSelectedFolders({
    bool includeMediaStore = true,
  }) async {
    if (!includeMediaStore) {
      await (_db.update(_db.selectedFolders)..where(
            (row) => row.sourceKind.equals('mediastore') & row.isAvailable,
          ))
          .write(const SelectedFoldersCompanion(isAvailable: Value(false)));
    }
    final folders =
        await (_db.select(_db.selectedFolders)..where(
              (row) => includeMediaStore
                  ? const Constant(true)
                  : row.sourceKind.equals('mediastore').not(),
            ))
            .get();
    if (folders.isEmpty) {
      await _ensureInitialAudioCleanup();
      _notifyScopeChanged();
      return;
    }
    await resolveSelectedBookmarks(folders);
    await scanFoldersByIds(folders.map((f) => f.id).toList());
    await _refreshPlatformWatchers();
  }

  Future<void> resolveSelectedBookmarks([
    List<SelectedFolder>? selected,
  ]) async {
    final folders = selected ?? await _db.select(_db.selectedFolders).get();
    for (final folder in folders) {
      if (folder.bookmarkData != null && folder.bookmarkData!.isNotEmpty) {
        await _folderPickerService.resolveBookmark(folder.bookmarkData!);
      }
    }
  }

  /// Scans ONLY the specified folder IDs, comparing modification times to minimize I/O.
  Future<void> scanFoldersByIds(List<int> folderIds) {
    if (folderIds.isEmpty) return Future<void>.value();
    _pendingFolderIds.addAll(folderIds);
    final pending = _pendingScan;
    if (pending != null) return pending;
    final next = _scanChainTail.catchError((_) {}).then((_) {
      final ids = _pendingFolderIds.toList();
      _pendingFolderIds.clear();
      _pendingScan = null;
      return _runScanFoldersByIds(ids);
    });
    _pendingScan = next;
    _scanChainTail = next;
    return next;
  }

  Future<void> _ensureInitialAudioCleanup() =>
      _initialAudioCleanup ??= purgeNonAudioTracks().catchError((Object error) {
        _initialAudioCleanup = null;
        throw error;
      });

  Future<void> _runScanFoldersByIds(List<int> folderIds) async {
    if (folderIds.isEmpty || _scanController.isClosed) return;
    _cancelRequested = false;
    _reportScanProgress(const ScanProgress(isScanning: true));
    try {
      await _ensureInitialAudioCleanup();
      final targetRows = await (_db.select(
        _db.selectedFolders,
      )..where((t) => t.id.isIn(folderIds))).get();
      if (_cancelRequested || targetRows.isEmpty) return;

      final tracks = _db.tracks;
      final existingTrackRows =
          await (_db.selectOnly(tracks)
                ..addColumns([
                  tracks.stableKey,
                  tracks.folderId,
                  tracks.dateModifiedSec,
                  tracks.sizeBytes,
                  tracks.durationMs,
                  tracks.isCloudPending,
                ])
                ..where(tracks.folderId.isIn(targetRows.map((row) => row.id))))
              .get();
      if (_cancelRequested) return;

      final existingModifiedMap = <String, int>{};
      final existingSignatures = <ExistingTrackSignature>[];
      for (final row in existingTrackRows) {
        final key = row.read(tracks.stableKey)!;
        final modified = row.read(tracks.dateModifiedSec)!;
        final duration = row.read(tracks.durationMs)!;
        if (duration > 0 && !row.read(tracks.isCloudPending)!) {
          existingModifiedMap[key] = modified;
        }
        existingSignatures.add(
          ExistingTrackSignature(
            stableKey: key,
            folderId: row.read(tracks.folderId)!,
            dateModifiedSec: modified,
            sizeBytes: row.read(tracks.sizeBytes)!,
            durationMs: duration,
          ),
        );
      }

      final requests = targetRows
          .map(
            (f) => FolderScanRequest(
              id: f.id,
              rootPath: f.rootPath,
              sourceKind: f.sourceKind,
              includeSubfolders: f.includeSubfolders,
              excludedSubfolders: SelectedFolderEntity.decodeExcluded(
                f.excludedSubfoldersJson,
              ),
              bookmarkData: f.bookmarkData,
            ),
          )
          .toList();

      final folderNames = {
        for (final row in targetRows) row.id: row.displayName,
      };
      final completedFolders = <int>{};
      final result = await _librarySource.scanSelectedFolders(
        folders: requests,
        existingModifiedByStableKey: existingModifiedMap,
        onFolderCompleted: (id) {
          final name = folderNames[id];
          if (_cancelRequested || name == null || !completedFolders.add(id)) {
            return;
          }
          _reportScanProgress(
            ScanProgress(
              isScanning: true,
              currentFolderName: name,
              processedCount: completedFolders.length,
              totalCount: targetRows.length,
            ),
          );
        },
      );

      if (_cancelRequested) {
        AppLogger.info('MusicFolders', 'Incremental scan cancelled by user');
        return;
      }

      _reportScanProgress(const ScanProgress(isScanning: true, isSaving: true));
      await _db.transaction(() async {
        if (_cancelRequested) return;
        final currentRows = {
          for (final row in await _db.select(_db.selectedFolders).get())
            row.id: row,
        };
        final activeTargets = targetRows.where((original) {
          final row = currentRows[original.id];
          return row != null &&
              row.rootPath == original.rootPath &&
              row.bookmarkData == original.bookmarkData &&
              row.includeSubfolders == original.includeSubfolders &&
              row.excludedSubfoldersJson == original.excludedSubfoldersJson;
        }).toList();
        final now = DateTime.now().millisecondsSinceEpoch;
        final availableFolderIds = <int>{};
        await _db.batch((batch) {
          for (final folder in activeTargets) {
            final isAvailable = result.availableFolderIds.contains(folder.id);
            if (isAvailable) availableFolderIds.add(folder.id);
            if (!isAvailable && !currentRows[folder.id]!.isAvailable) continue;
            batch.update(
              _db.selectedFolders,
              SelectedFoldersCompanion(
                isAvailable: Value(isAvailable),
                lastScannedAt: isAvailable ? Value(now) : const Value.absent(),
              ),
              where: (row) => row.id.equals(folder.id),
            );
          }
        });
        final diff = ScanDiffEngine.compute(
          scannedFolderIds: availableFolderIds,
          existing: existingSignatures,
          scannedResult: result,
        );
        if (diff.staleStableKeysToDelete.isNotEmpty) {
          for (var i = 0; i < diff.staleStableKeysToDelete.length; i += 400) {
            final chunk = diff.staleStableKeysToDelete.sublist(
              i,
              (i + 400).clamp(0, diff.staleStableKeysToDelete.length),
            );
            await (_db.delete(
              _db.tracks,
            )..where((t) => t.stableKey.isIn(chunk))).go();
          }
        }

        if (diff.tracksToUpsert.isNotEmpty) {
          const chunkSize = 200;
          for (var i = 0; i < diff.tracksToUpsert.length; i += chunkSize) {
            final chunk = diff.tracksToUpsert.sublist(
              i,
              (i + chunkSize).clamp(0, diff.tracksToUpsert.length),
            );
            await _db.batch((Batch batch) {
              for (final dto in chunk) {
                if (!availableFolderIds.contains(dto.folderId)) continue;
                batch.insert(
                  _db.tracks,
                  TracksCompanion.insert(
                    stableKey: dto.stableKey,
                    folderId: dto.folderId,
                    uri: dto.uri,
                    filePath: dto.filePath,
                    folderPath: dto.folderPath,
                    title: dto.title,
                    titleNormalized: ArabicNormalizer.normalize(dto.title),
                    artist: Value(dto.artist ?? ''),
                    artistNormalized: Value(
                      ArabicNormalizer.normalize(dto.artist ?? ''),
                    ),
                    album: Value(dto.album ?? ''),
                    albumNormalized: Value(
                      ArabicNormalizer.normalize(dto.album ?? ''),
                    ),
                    albumArtist: Value(dto.albumArtist ?? ''),
                    genre: Value(dto.genre ?? ''),
                    year: Value(dto.year),
                    trackNumber: Value(dto.trackNumber),
                    discNumber: Value(dto.discNumber),
                    durationMs: Value(dto.durationMs),
                    bitrateKbps: Value(dto.bitrateKbps),
                    sampleRateHz: Value(dto.sampleRateHz),
                    channels: Value(dto.channels),
                    sizeBytes: Value(dto.sizeBytes),
                    mimeType: Value(dto.mimeType),
                    dateModifiedSec: Value(dto.dateModifiedSec),
                    dateAddedSec: Value(dto.dateAddedSec),
                    artworkUri: Value(dto.artworkUri),
                    embeddedLyrics: Value(dto.embeddedLyrics),
                    replayGainTrackDb: Value(dto.replayGainTrackDb),
                    replayGainAlbumDb: Value(dto.replayGainAlbumDb),
                    isCloudPending: Value(dto.isCloudPending),
                    isCorruptOrMissing: const Value(false),
                  ),
                  mode: InsertMode.insertOrReplace,
                );
              }
            });
          }
        }
        if (_cancelRequested) throw const _ScanCancelled();
        AppLogger.info(
          'MusicFolders',
          'Scanned ${activeTargets.length} folder(s): upserted=${diff.tracksToUpsert.length}, deleted=${diff.staleStableKeysToDelete.length}',
        );
      });
    } on _ScanCancelled {
      AppLogger.info('MusicFolders', 'Incremental scan cancelled by user');
    } catch (e, st) {
      AppLogger.error(
        'MusicFolders',
        'scanFoldersByIds failed',
        errorObj: e,
        stackTrace: st,
      );
      rethrow;
    } finally {
      _reportScanProgress(const ScanProgress.idle());
      _notifyScopeChanged();
    }
  }

  Future<void> _refreshPlatformWatchers() async {
    if (!Platform.isMacOS) return;
    final available = await (_db.select(
      _db.selectedFolders,
    )..where((t) => t.isAvailable.equals(true))).get();
    await _folderPickerService.startWatchingFolders(
      available.map((e) => e.rootPath).toList(),
    );
  }

  Future<void> dispose() async {
    _cancelRequested = true;
    await _scanController.close();
    await _scopeChanges.close();
  }
}

class _ScanCancelled implements Exception {
  const _ScanCancelled();
}

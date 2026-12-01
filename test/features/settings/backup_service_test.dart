import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wetar/core/database/wetar_database.dart';
import 'package:wetar/features/library/data/library_repository.dart';
import 'package:wetar/features/playlists/data/playlists_repository.dart';
import 'package:wetar/features/personalization/domain/appearance_settings.dart';
import 'package:wetar/features/personalization/presentation/bloc/personalization_cubit.dart';
import 'package:wetar/features/settings/data/backup_service.dart';
import 'package:wetar/features/settings/data/settings_repository.dart';
import 'package:wetar/features/settings/presentation/bloc/settings_cubit.dart';

void main() {
  test(
    'BackupService exports and restores appearance, playback, and folders',
    () async {
      final settingsRepo = SettingsRepository.inMemory();
      final db = WetarDatabase(NativeDatabase.memory());
      final pCubit = PersonalizationCubit(settingsRepo);
      final sCubit = SettingsCubit(settingsRepo);
      final backup = BackupService(db, pCubit, sCubit);

      await pCubit.updateSettings(
        const AppearanceSettings(
          themeMode: WetarThemeMode.amoled,
          accentArgb: 0xFF2DD4BF,
        ),
      );
      await sCubit.setLocaleCode('en');

      await db
          .into(db.selectedFolders)
          .insert(
            SelectedFoldersCompanion.insert(
              rootPath: '/storage/emulated/0/OudMusic',
              displayName: 'OudMusic',
              addedAt: 1000,
            ),
          );

      final jsonText = await backup.exportToJson();

      // Mutate state and wipe folders before restoring.
      await pCubit.resetAll();
      await sCubit.setLocaleCode('ar');
      await db.delete(db.selectedFolders).go();

      final ok = await backup.importFromJson(jsonText);
      expect(ok, isTrue);
      expect(pCubit.state.settings.themeMode, WetarThemeMode.amoled);
      expect(pCubit.state.settings.accentArgb, 0xFF2DD4BF);
      expect(sCubit.state.localeCode, 'en');
      final folders = await db.select(db.selectedFolders).get();
      expect(folders, hasLength(1));
      expect(folders.first.displayName, 'OudMusic');

      await pCubit.close();
      await sCubit.close();
      await db.close();
    },
  );

  group('restore safeguards', () {
    late WetarDatabase db;
    late SettingsCubit settings;
    late PersonalizationCubit personalization;
    late BackupService backup;

    setUp(() async {
      db = WetarDatabase(NativeDatabase.memory());
      final repo = SettingsRepository.inMemory();
      settings = SettingsCubit(repo);
      personalization = PersonalizationCubit(repo);
      backup = BackupService(db, personalization, settings);
      await settings.setLocaleCode('en');
    });

    tearDown(() async {
      await settings.close();
      await personalization.close();
      await db.close();
    });

    test(
      'a malformed row rolls back earlier writes and leaves settings unchanged',
      () async {
        final restored = await backup.importFromJson(
          jsonEncode({
            'format': 'wetar.backup',
            'version': 1,
            'playback': {'localeCode': 'ar'},
            'selectedFolders': [
              {'rootPath': '/valid', 'displayName': 'Valid'},
              {'rootPath': '/invalid', 'includeSubfolders': 'wrong type'},
            ],
          }),
        );
        expect(restored, isFalse);
        expect(settings.state.localeCode, 'en');
        expect(await db.select(db.selectedFolders).get(), isEmpty);
      },
    );

    test(
      'restore merges playlists and history without clearing media attachments',
      () async {
        final library = LibraryRepository(db);
        final playlists = PlaylistsRepository(db, library);
        await playlists.createPlaylist('Evening');
        await library.setAttachedLrc('track', '/lyrics.lrc');
        await library.setCustomArtPath('track', '/art.png');
        await db
            .into(db.playHistoryEvents)
            .insert(
              PlayHistoryEventsCompanion.insert(
                trackStableKey: 'track',
                trackTitle: 'Song',
                artistName: 'Artist',
                albumName: 'Album',
                playedAt: 10,
                listenedMs: 40000,
              ),
            );
        final snapshot = await backup.exportToJson();
        await db.delete(db.playHistoryEvents).go();

        expect(await backup.importFromJson(snapshot), isTrue);
        expect(await backup.importFromJson(snapshot), isTrue);
        expect(await db.select(db.playlists).get(), hasLength(1));
        expect(
          (await db.select(db.playHistoryEvents).getSingle()).listenedMs,
          40000,
        );
        final meta = await db.select(db.trackUserMeta).getSingle();
        expect(meta.attachedLrcPath, '/lyrics.lrc');
        expect(meta.customArtPath, '/art.png');
      },
    );

    test('new scoped folders require a fresh selection', () async {
      final restored = await backup.restoreFromJson(
        jsonEncode({
          'format': 'wetar.backup',
          'version': 1,
          'selectedFolders': [
            {'rootPath': '/Volumes/music', 'sourceKind': 'bookmark'},
            {'rootPath': 'content://provider/tree/song', 'sourceKind': 'saf'},
          ],
        }),
      );
      expect(restored?.foldersToReselect, 2);
      expect(await db.select(db.selectedFolders).get(), isEmpty);
      expect(
        await backup.importFromJson('{"format":"wetar.backup","version":99}'),
        isFalse,
      );
    });
  });
}

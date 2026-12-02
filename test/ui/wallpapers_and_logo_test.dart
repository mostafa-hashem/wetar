import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wetar/core/capabilities/platform_capabilities.dart';
import 'package:wetar/core/database/wetar_database.dart';
import 'package:wetar/core/di/service_locator.dart';
import 'package:wetar/core/platform/platform_interfaces.dart';
import 'package:wetar/core/storage/cache_manager.dart';
import 'package:wetar/core/utils/numeral_formatter.dart';
import 'package:wetar/core/widgets/wetar_brand_logo.dart';
import 'package:wetar/core/widgets/wetar_playing_bars_indicator.dart';
import 'package:wetar/features/library/domain/library_models.dart';
import 'package:wetar/features/library/presentation/widgets/track_list_tile.dart';
import 'package:wetar/features/personalization/domain/appearance_settings.dart';
import 'package:wetar/features/personalization/domain/built_in_wallpapers.dart';
import 'package:wetar/features/personalization/presentation/bloc/personalization_cubit.dart';
import 'package:wetar/features/personalization/presentation/screens/appearance_studio_screen.dart';
import 'package:wetar/features/personalization/presentation/theme/wetar_tokens.dart';
import 'package:wetar/features/personalization/presentation/widgets/wetar_background_renderer.dart';
import 'package:wetar/features/settings/data/settings_repository.dart';
import 'package:wetar/features/settings/presentation/bloc/settings_cubit.dart';
import 'package:wetar/l10n/app_localizations.dart';

class _GalleryTrackingPlatform
    implements LibrarySource, FolderPickerService, SystemIntegrationService {
  int galleryPickCalls = 0;

  @override
  Stream<PlatformIncomingEvent> get incomingEvents => const Stream.empty();
  @override
  Future<WetarPermissionsStatus> checkPermissions() async =>
      const WetarPermissionsStatus(
        audioGranted: true,
        notificationsGranted: true,
      );
  @override
  Future<List<DiscoveredAudioFolder>> listAudioFolders() async => const [];
  @override
  Future<FolderScanResult> scanSelectedFolders({
    required List<FolderScanRequest> folders,
    required Map<String, int> existingModifiedByStableKey,
    void Function(int folderId)? onFolderCompleted,
  }) async => const FolderScanResult(
    availableFolderIds: <int>{},
    activeStableKeys: <String>{},
    changedTracks: <ScannedTrackDto>[],
  );
  @override
  Future<String?> loadAlbumArtThumbnail({
    required String? uri,
    required String? filePath,
    required String outputPath,
    int sizePx = 256,
  }) async => null;
  @override
  Future<bool> isIgnoringBatteryOptimizations() async => true;
  @override
  Future<bool> openAppSettings() async => true;
  @override
  Future<bool> openBatteryOptimizationSettings() async => true;
  @override
  Future<String?> pickFile({required List<String> mimeTypes}) async => null;
  @override
  Future<String?> pickGalleryImage() async {
    galleryPickCalls++;
    return null;
  }

  @override
  Future<PickedFolderResult?> pickSystemFolder() async => null;
  @override
  Future<WetarPermissionsStatus> requestPermissions({
    bool includeNotifications = true,
  }) async => checkPermissions();
  @override
  Future<bool> resolveBookmark(String bookmarkData) async => true;
  @override
  Future<bool> saveFile({
    required String fileName,
    required String mimeType,
    Uint8List? bytes,
    String? sourcePath,
  }) async => true;
  @override
  Future<bool> setCompactMiniPlayerMode(bool compact) async => true;
  @override
  Future<bool> setKeepScreenOn(bool keepOn) async => true;
  @override
  Future<bool> shareFiles({
    required List<String> paths,
    required String mimeType,
    String? subject,
  }) async => true;
  @override
  Future<void> startWatchingFolders(List<String> paths) async {}
  @override
  Future<void> stopAccessingBookmark(String bookmarkData) async {}
  @override
  Future<bool> triggerCloudDownload(String filePath) async => false;
  @override
  Future<void> updateHomeWidget({
    required String? title,
    required String? artist,
    required String? artworkPath,
    required bool isPlaying,
  }) async {}
}

void main() {
  testWidgets(
    'Backgrounds tab picks gallery images, applies nature wallpapers cleanly, and renders new logo',
    (tester) async {
      await sl.reset();
      final db = WetarDatabase(NativeDatabase.memory());
      final settingsRepo = SettingsRepository.inMemory();
      final platform = _GalleryTrackingPlatform();
      final settingsCubit = SettingsCubit(settingsRepo);
      await settingsCubit.setLocaleCode('en');
      final personalizationCubit = PersonalizationCubit(settingsRepo);
      const caps = PlatformCapabilities(
        supportsNativeEqualizer: false,
        supportsBassBoost: false,
        supportsVirtualizer: false,
        supportsLoudnessEnhancer: false,
        supportsSkipSilence: false,
        supportsPitchControl: false,
        supportsInAppFolderPicker: true,
        supportsSafFolderPicker: false,
        supportsSystemFolderBookmarks: false,
        supportsSystemDynamicColor: false,
        supportsHomeWidgets: false,
        supportsDesktopShell: false,
        supportsBatteryOptimizationGuide: false,
        supportsICloudStatus: false,
      );

      sl
        ..registerSingleton<WetarDatabase>(db)
        ..registerSingleton<CacheManager>(CacheManager())
        ..registerSingleton<FolderPickerService>(platform)
        ..registerSingleton<PlatformCapabilities>(caps);

      addTearDown(() async {
        await personalizationCubit.close();
        await settingsCubit.close();
        await db.close();
        await sl.reset();
      });

      final theme = WetarTokenResolver.buildThemeData(
        personalizationCubit.state.settings,
        platformBrightness: Brightness.dark,
        systemDisableAnimations: false,
        isArabicLocale: false,
      );

      await tester.pumpWidget(
        MultiBlocProvider(
          providers: <BlocProvider<dynamic>>[
            BlocProvider<SettingsCubit>.value(value: settingsCubit),
            BlocProvider<PersonalizationCubit>.value(
              value: personalizationCubit,
            ),
          ],
          child: MaterialApp(
            locale: const Locale('en'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: <LocalizationsDelegate<dynamic>>[
              AppLocalizations.delegate,
              ...GlobalMaterialLocalizations.delegates,
            ],
            theme: theme,
            home: const AppearanceStudioScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open Backgrounds tab.
      final bgTab = find.text('Backgrounds');
      await tester.ensureVisible(bgTab);
      await tester.tap(bgTab);
      await tester.pumpAndSettle();

      // Verify Choose from Gallery invokes pickGalleryImage().
      final galleryBtn = find.text('Choose from Gallery');
      await tester.ensureVisible(galleryBtn);
      await tester.tap(galleryBtn);
      await tester.pumpAndSettle();
      expect(platform.galleryPickCalls, 1);

      // Select bundled nature wallpaper and verify state + renderer.
      final firstWallpaper = BuiltInWallpapers.all.first;
      final wallpaperCard = find.text(firstWallpaper.nameEn);
      await tester.ensureVisible(wallpaperCard);
      await tester.tap(wallpaperCard);
      await tester.pumpAndSettle();

      expect(
        personalizationCubit.state.settings.backgroundMode,
        BackgroundMode.customImage,
      );
      expect(
        personalizationCubit.state.settings.customBackgroundImagePath,
        firstWallpaper.sourceRef,
      );
      expect(
        personalizationCubit.state.settings.backgroundScope,
        BackgroundScope.homeAndPlayer,
      );

      // Render WetarBackgroundRenderer + WetarBrandLogo sizes without errors.
      await tester.pumpWidget(
        MultiBlocProvider(
          providers: <BlocProvider<dynamic>>[
            BlocProvider<SettingsCubit>.value(value: settingsCubit),
            BlocProvider<PersonalizationCubit>.value(
              value: personalizationCubit,
            ),
          ],
          child: MaterialApp(
            theme: theme,
            home: const WetarBackgroundRenderer(
              surfaceLocation: BackgroundScope.homeAndPlayer,
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      WetarBrandLogo(size: 28),
                      WetarBrandLogo(size: 36, showTileBackground: false),
                      WetarBrandLogo(size: 86),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  test('WetarLookPreset preserves bundled nature wallpapers but clears local disk paths', () {
    final presetWithNature = WetarLookPreset(
      id: 'nature',
      nameEn: 'Nature',
      nameAr: 'طبيعة',
      isBuiltIn: false,
      settings: AppearanceSettings(
        backgroundMode: BackgroundMode.customImage,
        customBackgroundImagePath: BuiltInWallpapers.all.first.sourceRef,
      ),
    );
    final parsedNature = WetarLookPreset.tryParseExport(
      jsonEncode(presetWithNature.toExportJson()),
    );
    expect(parsedNature, isNotNull);
    expect(
      parsedNature!.settings.customBackgroundImagePath,
      BuiltInWallpapers.all.first.sourceRef,
    );

    const presetWithDiskFile = WetarLookPreset(
      id: 'disk',
      nameEn: 'Disk',
      nameAr: 'قرص',
      isBuiltIn: false,
      settings: AppearanceSettings(
        backgroundMode: BackgroundMode.customImage,
        customBackgroundImagePath: '/data/user/0/com.wetar/files/bg.png',
      ),
    );
    final parsedDisk = WetarLookPreset.tryParseExport(
      jsonEncode(presetWithDiskFile.toExportJson()),
    );
    expect(parsedDisk, isNotNull);
    expect(parsedDisk!.settings.customBackgroundImagePath, isNull);
  });

  testWidgets(
    'BackgroundScope.wholeApp makes Scaffold transparent and prevents nested duplicate background painting',
    (tester) async {
      final repo = SettingsRepository.inMemory();
      final personalizationCubit = PersonalizationCubit(repo);
      await personalizationCubit.updateSettings(
        AppearanceSettings(
          backgroundMode: BackgroundMode.customImage,
          customBackgroundImagePath: BuiltInWallpapers.all.first.sourceRef,
          backgroundScope: BackgroundScope.wholeApp,
        ),
      );
      addTearDown(personalizationCubit.close);

      final themeWholeApp = WetarTokenResolver.buildThemeData(
        personalizationCubit.state.settings,
        platformBrightness: Brightness.dark,
        systemDisableAnimations: false,
        isArabicLocale: false,
      );
      final themePlayerOnly = WetarTokenResolver.buildThemeData(
        personalizationCubit.state.settings.copyWith(
          backgroundScope: BackgroundScope.playerOnly,
        ),
        platformBrightness: Brightness.dark,
        systemDisableAnimations: false,
        isArabicLocale: false,
      );
      expect(themeWholeApp.scaffoldBackgroundColor, Colors.transparent);
      expect(
        themePlayerOnly.scaffoldBackgroundColor,
        isNot(Colors.transparent),
      );

      await tester.pumpWidget(
        BlocProvider<PersonalizationCubit>.value(
          value: personalizationCubit,
          child: MaterialApp(
            theme: themeWholeApp,
            builder: (ctx, child) => WetarBackgroundRenderer(
              surfaceLocation: BackgroundScope.wholeApp,
              isRootHost: true,
              child: child ?? const SizedBox.shrink(),
            ),
            home: const WetarBackgroundRenderer(
              surfaceLocation: BackgroundScope.homeAndPlayer,
              child: Scaffold(body: SizedBox.expand()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Only the root host renders the global background layer.
      expect(
        find.byKey(const ValueKey<String>('wetar_bg_layer')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  test('WetarTokens.accentInk maintains high WCAG contrast for dark accents in Dark mode', () {
    for (final look in BuiltInLooks.all) {
      for (final mode in const <WetarThemeMode>[
        WetarThemeMode.dark,
        WetarThemeMode.light,
        WetarThemeMode.amoled,
      ]) {
        final tokens = WetarTokenResolver.resolveTokens(
          look.settings.copyWith(themeMode: mode),
          platformBrightness: Brightness.dark,
          systemDisableAnimations: false,
          isArabicLocale: false,
        );
        final l1 = tokens.accentInk.computeLuminance();
        final l2 = tokens.surface.computeLuminance();
        final ratio = (l1 > l2 ? l1 : l2) + 0.05;
        final dark = (l1 > l2 ? l2 : l1) + 0.05;
        expect(ratio / dark, greaterThanOrEqualTo(4.4));
      }
    }
  });

  testWidgets(
    'TrackListTile displays WetarPlayingBarsIndicator when current track is loaded or playing',
    (tester) async {
      const track = WetarTrack(
        stableKey: '/music/active.mp3',
        folderId: 1,
        uri: 'file:///music/active.mp3',
        filePath: '/music/active.mp3',
        folderPath: '/music',
        title: 'Active Track',
        artist: 'Artist',
        album: 'Album',
        albumArtist: 'Artist',
        genre: 'Other',
        year: 2024,
        trackNumber: 1,
        discNumber: 1,
        durationMs: 120000,
        bitrateKbps: 320,
        sampleRateHz: 44100,
        channels: 2,
        sizeBytes: 4000000,
        mimeType: 'audio/mpeg',
        dateModifiedSec: 1000,
        dateAddedSec: 1000,
      );
      final theme = WetarTokenResolver.buildThemeData(
        const AppearanceSettings(),
        platformBrightness: Brightness.dark,
        systemDisableAnimations: false,
        isArabicLocale: false,
      );
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: <LocalizationsDelegate<dynamic>>[
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          theme: theme,
          home: Scaffold(
            body: TrackListTile(
              track: track,
              isPlayingTrack: true,
              isActivelyPlaying: true,
              showArtwork: true,
              numeralStyle: NumeralStyle.western,
              thumbnailCache: null,
              onTap: () {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(WetarPlayingBarsIndicator), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    },
  );
}

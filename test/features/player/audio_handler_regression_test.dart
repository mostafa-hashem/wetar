import 'dart:async';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:wetar/core/capabilities/platform_capabilities.dart';
import 'package:wetar/core/database/wetar_database.dart';
import 'package:wetar/core/platform/wetar_platform_channel.dart';
import 'package:wetar/core/widgets/wetar_artwork_image.dart';
import 'package:wetar/features/library/data/library_repository.dart';
import 'package:wetar/features/player/data/wetar_audio_handler.dart';
import 'package:wetar/features/player/domain/sleep_timer_config.dart';
import 'package:wetar/features/settings/data/settings_repository.dart';

class _Platform extends JustAudioPlatform {
  late _Player player;
  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      player = _Player(request.id);
  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) async => DisposeAllPlayersResponse();
  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async => DisposePlayerResponse();
}

class _Player extends AudioPlayerPlatform {
  _Player(super.id);
  final events = StreamController<PlaybackEventMessage>.broadcast();
  final playing = Completer<PlayResponse>();
  Duration duration = const Duration(minutes: 2);
  int index = 0;
  Duration position = Duration.zero;
  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => events.stream;
  @override
  Future<LoadResponse> load(LoadRequest request) async {
    index = request.initialIndex ?? 0;
    position = request.initialPosition ?? Duration.zero;
    emit();
    return LoadResponse(duration: duration);
  }

  void emit({
    int? errorCode,
    ProcessingStateMessage state = ProcessingStateMessage.ready,
  }) => events.add(
    PlaybackEventMessage(
      processingState: state,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition: duration,
      duration: duration,
      icyMetadata: null,
      currentIndex: index,
      androidAudioSessionId: null,
      errorCode: errorCode,
      errorMessage: errorCode == null ? null : 'Unreadable audio',
    ),
  );
  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async => SetShuffleModeResponse();
  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    index = request.index ?? index;
    position = request.position ?? Duration.zero;
    emit();
    return SeekResponse();
  }

  @override
  Future<PlayResponse> play(PlayRequest request) => playing.future;
  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    if (!playing.isCompleted) playing.complete(PlayResponse());
    return PauseResponse();
  }
}

class _Thumbnails implements ThumbnailPathCache {
  @override
  Future<String?> resolve({
    required String cacheKey,
    required String? customArtPath,
    required String? artworkUri,
    required String? filePath,
    int sizePx = 256,
  }) async => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final platform = _Platform();
  JustAudioPlatform.instance = platform;
  late WetarDatabase db;
  late WetarAudioHandler handler;
  late LibraryRepository library;
  late SettingsRepository settings;
  late StreamController<void> scopeChanges;

  setUp(() async {
    db = WetarDatabase(NativeDatabase.memory());
    library = LibraryRepository(db);
    settings = SettingsRepository.inMemory();
    scopeChanges = StreamController<void>.broadcast();
    final channel = WetarPlatformChannel();
    handler = WetarAudioHandler(
      db: db,
      libraryRepo: library,
      settingsRepo: settings,
      nativeEffects: channel,
      systemService: channel,
      thumbnailCache: _Thumbnails(),
      capabilities: PlatformCapabilities.detect(),
      libraryScopeChanges: scopeChanges.stream,
    );
    await Future<void>.delayed(const Duration(milliseconds: 25));
  });
  tearDown(() async {
    await handler.disposeHandler();
    await scopeChanges.close();
    await db.close();
  });

  Future<void> addTrack(
    String key, {
    bool available = true,
    int durationMs = 120000,
  }) async {
    final folder = await db
        .into(db.selectedFolders)
        .insert(
          SelectedFoldersCompanion.insert(
            rootPath: '/music/$key',
            displayName: key,
            addedAt: 1,
            isAvailable: Value(available),
          ),
        );
    await db
        .into(db.tracks)
        .insert(
          TracksCompanion.insert(
            stableKey: key,
            folderId: folder,
            uri: 'file:///music/$key/track.mp3',
            filePath: '/music/$key/track.mp3',
            folderPath: '/music/$key',
            title: key,
            titleNormalized: key,
            durationMs: Value(durationMs),
          ),
        );
  }

  test('restore keeps the active track and position when an earlier item is unavailable', () async {
    await addTrack('A', available: false);
    await addTrack('B');
    await addTrack('C');
    await db
        .into(db.queueSnapshots)
        .insert(
          QueueSnapshotsCompanion.insert(
            id: const Value(1),
            itemsJson: '["A","B","C"]',
            currentIndex: const Value(1),
            positionMs: const Value(55000),
            updatedAt: 1,
          ),
        );
    await handler.restorePersistedQueue();
    expect(handler.currentTrack?.stableKey, 'B');
    expect(handler.position, const Duration(seconds: 55));
  });

  test(
    'runtime decoder errors mark the failed source and select the next track',
    () async {
      await addTrack('A');
      await addTrack('B');
      await handler.setQueueAndPlay(
        await library.findTracksByStableKeys(['A', 'B']),
        autoPlay: false,
      );
      final skipped = <String>[];
      final sub = handler.corruptTrackSkippedStream.listen(
        (track) => skipped.add(track.stableKey),
      );
      addTearDown(sub.cancel);

      platform.player.emit(errorCode: 991, state: ProcessingStateMessage.idle);
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(skipped, ['A']);
      expect(handler.currentTrack?.stableKey, 'B');
      expect(
        (await library.findTrackByStableKey('A'))?.isCorruptOrMissing,
        isTrue,
      );
    },
  );

  test(
    'manual skip keeps the end-of-track timer armed until audio finishes',
    () async {
      await addTrack('A');
      await addTrack('B');
      final tracks = await library.findTracksByStableKeys(['A', 'B']);
      await handler.setQueueAndPlay(tracks, autoPlay: false);
      handler.setSleepTimerEndOfTrack();
      await handler.skipToQueueItem(1);
      final timer = await handler.sleepTimerStream.first;
      expect(timer.mode, SleepTimerMode.endOfTrack);
      platform.player.emit(state: ProcessingStateMessage.completed);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect((await handler.sleepTimerStream.first).mode, SleepTimerMode.off);
      expect(handler.isPlaying, isFalse);
      expect(handler.playbackState.value.playing, isFalse);
    },
  );
  test('restore resets the offset when the active track is missing', () async {
    await addTrack('A');
    await addTrack('B', available: false);
    await addTrack('C');
    await db
        .into(db.queueSnapshots)
        .insert(
          QueueSnapshotsCompanion.insert(
            id: const Value(1),
            itemsJson: '["A","B","C"]',
            currentIndex: const Value(1),
            positionMs: const Value(55000),
            updatedAt: 1,
          ),
        );
    await handler.restorePersistedQueue();
    expect(handler.currentTrack?.stableKey, 'C');
    expect(handler.position, Duration.zero);
  });

  test('uses the duration carried by the current native item event', () async {
    await addTrack('A', durationMs: 0);
    await addTrack('B', durationMs: 0);
    final tracks = await library.findTracksByStableKeys(['A', 'B']);
    await handler.setQueueAndPlay(tracks, autoPlay: false);
    platform.player.duration = const Duration(seconds: 37);
    await handler.skipToQueueItem(1);
    expect(handler.currentTrack?.stableKey, 'B');
    expect(handler.currentTrack?.durationMs, 37000);
    expect((await library.findTrackByStableKey('B'))?.durationMs, 37000);
  });

  test(
    'play without fading completes while the native player keeps playing',
    () async {
      await addTrack('A');
      await handler.applyPlaybackSettings(
        settings.loadPlayback().copyWith(fadeOnPlayPause: false),
      );
      await handler.setQueueAndPlay(
        await library.findTracksByStableKeys(['A']),
        autoPlay: false,
      );
      await handler.play().timeout(const Duration(seconds: 2));
      expect(handler.isPlaying, isTrue);
      expect(platform.player.playing.isCompleted, isFalse);
      await handler.pause();
    },
  );
  test(
    'removing the active folder evicts its source from a loaded queue',
    () async {
      await addTrack('A');
      await addTrack('B');
      await handler.setQueueAndPlay(
        await library.findTracksByStableKeys(['A', 'B']),
        autoPlay: false,
      );
      final update = handler.queueTracksStream.firstWhere(
        (queue) => queue.length == 1 && queue.single.stableKey == 'B',
      );
      await (db.delete(
        db.selectedFolders,
      )..where((folder) => folder.rootPath.equals('/music/A'))).go();
      scopeChanges.add(null);
      await update.timeout(const Duration(seconds: 2));
      expect(handler.currentTrack?.stableKey, 'B');
      expect(handler.isPlaying, isFalse);
    },
  );
}

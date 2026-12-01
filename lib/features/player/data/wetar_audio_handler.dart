import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:drift/drift.dart';
import 'package:just_audio/just_audio.dart';
import 'package:rxdart/rxdart.dart';

import '../../../core/capabilities/platform_capabilities.dart';
import '../../../core/database/wetar_database.dart';
import '../../../core/logging/app_logger.dart';
import '../../../core/platform/platform_interfaces.dart';
import '../../../core/widgets/wetar_artwork_image.dart';
import '../../library/data/library_repository.dart';
import '../../library/domain/library_models.dart';
import '../../settings/data/settings_repository.dart';
import '../../settings/domain/playback_settings.dart';
import '../domain/listening_session_tracker.dart';
import '../domain/queue_snapshot_codec.dart';
import '../domain/replay_gain_math.dart';
import '../domain/sleep_timer_config.dart';

/// Single source of truth for all audio playback, queue management,
/// audio focus, interruptions, ReplayGain, A–B loop, sleep timer, and state restoration.
class WetarAudioHandler extends BaseAudioHandler with SeekHandler {
  WetarAudioHandler({
    required WetarDatabase db,
    required LibraryRepository libraryRepo,
    required SettingsRepository settingsRepo,
    required NativeAudioEffectsService nativeEffects,
    required SystemIntegrationService systemService,
    required ThumbnailPathCache thumbnailCache,
    required PlatformCapabilities capabilities,
    Stream<void>? libraryScopeChanges,
  }) : _db = db,
       _libraryRepo = libraryRepo,
       _settingsRepo = settingsRepo,
       _nativeEffects = nativeEffects,
       _systemService = systemService,
       _thumbnailCache = thumbnailCache,
       _capabilities = capabilities {
    _androidEqualizer = Platform.isAndroid ? AndroidEqualizer() : null;
    _androidLoudness = Platform.isAndroid ? AndroidLoudnessEnhancer() : null;
    _player = AudioPlayer(
      handleInterruptions: false,
      audioPipeline: Platform.isAndroid
          ? AudioPipeline(
              androidAudioEffects: <AndroidAudioEffect>[
                _androidEqualizer!,
                _androidLoudness!,
              ],
            )
          : null,
    );
    _settings = _settingsRepo.loadPlayback();
    unawaited(_initAudioSessionAndListeners());
    _scopeSub = libraryScopeChanges?.listen((_) {
      unawaited(_reconcileLibraryQueue());
    });
  }

  final WetarDatabase _db;
  final LibraryRepository _libraryRepo;
  final SettingsRepository _settingsRepo;
  final NativeAudioEffectsService _nativeEffects;
  final SystemIntegrationService _systemService;
  final ThumbnailPathCache _thumbnailCache;
  final PlatformCapabilities _capabilities;

  late final AudioPlayer _player;
  AndroidEqualizer? _androidEqualizer;
  AndroidLoudnessEnhancer? _androidLoudness;
  late PlaybackSettings _settings;

  final BehaviorSubject<List<WetarTrack>> _queueTracksSubject =
      BehaviorSubject<List<WetarTrack>>.seeded(const <WetarTrack>[]);
  final BehaviorSubject<int> _currentIndexSubject = BehaviorSubject<int>.seeded(
    0,
  );
  final BehaviorSubject<SleepTimerState> _sleepTimerSubject =
      BehaviorSubject<SleepTimerState>.seeded(const SleepTimerState());
  final BehaviorSubject<AbLoopState> _abLoopSubject =
      BehaviorSubject<AbLoopState>.seeded(const AbLoopState());
  final BehaviorSubject<WetarRepeatMode> _repeatModeSubject =
      BehaviorSubject<WetarRepeatMode>.seeded(WetarRepeatMode.off);
  final BehaviorSubject<bool> _shuffleSubject = BehaviorSubject<bool>.seeded(
    false,
  );
  final PublishSubject<WetarTrack> _corruptSkippedSubject =
      PublishSubject<WetarTrack>();

  bool _resumeAfterInterruption = false;
  bool _isFading = false;
  bool _loadingQueue = false;
  bool _recoveringPlayback = false;
  bool _handlingCompletion = false;
  bool _scopeCheckPending = false;
  int _queueRequest = 0;
  final Set<int> _failedQueueIndices = <int>{};
  int _lastPersistMs = 0;
  int _lastHistoryCheckpointMs = 0;
  int _lastObservedPosMs = 0;
  int _lastManualSeekEpochMs = 0;
  String? _activeTrackKey;
  Duration? _pendingInitialPosition;
  final ListeningSessionTracker _listeningTracker = ListeningSessionTracker();
  final Map<int, int> _sessionHistoryRowIds = <int, int>{};
  Future<void> _listeningFlushTail = Future<void>.value();
  Timer? _sleepTimerTicker;
  StreamSubscription<PlaybackEvent>? _eventSub;
  StreamSubscription<void>? _scopeSub;
  StreamSubscription<PlayerException>? _errorSub;
  StreamSubscription<int?>? _indexSub;
  StreamSubscription<PositionDiscontinuity>? _discontinuitySub;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<int?>? _sessionIdSub;
  StreamSubscription<PlayerState>? _playerStateSub;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _noisySub;
  StreamSubscription<AudioDevicesChangedEvent>? _devicesSub;

  AndroidEqualizer? get androidEqualizer => _androidEqualizer;
  AndroidLoudnessEnhancer? get androidLoudness => _androidLoudness;

  Stream<List<WetarTrack>> get queueTracksStream => _queueTracksSubject.stream;
  List<WetarTrack> get queueTracks => _queueTracksSubject.value;

  Stream<int> get currentIndexStream => _currentIndexSubject.stream;
  int get currentIndex => _currentIndexSubject.value;

  WetarTrack? get currentTrack {
    final idx = _currentIndexSubject.value;
    final list = _queueTracksSubject.value;
    if (idx < 0 || idx >= list.length) return null;
    return list[idx];
  }

  Stream<Duration> get positionStream => _player.positionStream;
  Duration get position => _pendingInitialPosition ?? _player.position;
  Stream<bool> get playingStream => _player.playingStream;
  bool get isPlaying => _player.playing;
  Stream<double> get speedStream => _player.speedStream;
  Stream<double> get pitchStream => _player.pitchStream;
  Stream<bool> get shuffleStream => _shuffleSubject.stream;
  Stream<WetarRepeatMode> get repeatModeStream => _repeatModeSubject.stream;
  Stream<SleepTimerState> get sleepTimerStream => _sleepTimerSubject.stream;
  Stream<AbLoopState> get abLoopStream => _abLoopSubject.stream;
  Stream<WetarTrack> get corruptTrackSkippedStream =>
      _corruptSkippedSubject.stream;

  Future<void> _initAudioSessionAndListeners() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());

      _interruptionSub = session.interruptionEventStream.listen((event) {
        if (event.begin) {
          switch (event.type) {
            case AudioInterruptionType.duck:
              unawaited(_player.setVolume(_targetTrackVolume() * 0.3));
            case AudioInterruptionType.pause:
            case AudioInterruptionType.unknown:
              _resumeAfterInterruption = _player.playing;
              if (_player.playing) unawaited(_pausePlayback(fade: false));
          }
        } else {
          switch (event.type) {
            case AudioInterruptionType.duck:
              unawaited(_player.setVolume(_targetTrackVolume()));
            case AudioInterruptionType.pause:
              if (_resumeAfterInterruption) {
                _resumeAfterInterruption = false;
                unawaited(play());
              }
            case AudioInterruptionType.unknown:
              _resumeAfterInterruption = false;
          }
        }
      });

      _noisySub = session.becomingNoisyEventStream.listen((_) {
        if (_player.playing) {
          AppLogger.info('AudioHandler', 'Becoming noisy: pausing playback');
          unawaited(_pausePlayback(fade: false));
        }
      });

      _devicesSub = session.devicesChangedEventStream.listen((event) {
        if (_settings.autoPlayOnHeadsetConnect &&
            event.devicesAdded.any((d) => d.isOutput) &&
            !_player.playing &&
            currentTrack != null) {
          unawaited(play());
        }
      });
    } catch (e, st) {
      AppLogger.error(
        'AudioHandler',
        'AudioSession init failed',
        errorObj: e,
        stackTrace: st,
      );
    }

    _eventSub = _player.playbackEventStream.listen(
      (event) {
        if (!_loadingQueue) _updateTrackDuration(event);
        _broadcastPlaybackState(event);
      },
      onError: (Object e, StackTrace st) {
        AppLogger.warn('AudioHandler', 'Playback stream error: $e');
      },
    );
    _errorSub = _player.errorStream.listen(
      (error) {
        if (!_loadingQueue) {
          unawaited(_handlePlaybackFailure(error, autoPlay: _player.playing));
        }
      },
      onError: (Object e, StackTrace st) {
        AppLogger.warn('AudioHandler', 'Playback error stream failed: $e');
      },
    );

    _indexSub = _player.currentIndexStream.listen((idx) {
      if (idx == null || _loadingQueue) return;
      final list = _queueTracksSubject.value;
      if (idx < 0 || idx >= list.length) return;
      final previousIdx = _currentIndexSubject.value;
      final indexChanged = previousIdx != idx;
      if (indexChanged) {
        _currentIndexSubject.add(idx);
      }
      final track = list[idx];
      final trackChanged = _activeTrackKey != track.stableKey;
      if (!indexChanged && !trackChanged) return;
      _activeTrackKey = track.stableKey;
      unawaited(_onActiveTrackChanged(track, indexChanged || trackChanged));
    });

    _discontinuitySub = _player.positionDiscontinuityStream.listen((change) {
      if (change.reason == PositionDiscontinuityReason.autoAdvance &&
          !_loadingQueue &&
          !_recoveringPlayback &&
          _player.playing) {
        _onTrackFinished();
      }
    });

    _posSub = _player.positionStream.listen((pos) {
      _handlePositionTick(pos);
    });

    _playerStateSub = _player.playerStateStream.listen((state) {
      _broadcastPlaybackState(_player.playbackEvent);
      unawaited(
        _enqueueListeningFlush(
          _listeningTracker.onAudibleStateChanged(_isActivelyAudible),
        ),
      );
      if (state.processingState == ProcessingState.completed && state.playing) {
        unawaited(_handleQueueCompleted());
      }
    });

    if (Platform.isAndroid) {
      _sessionIdSub = _player.androidAudioSessionIdStream.listen((sessionId) {
        if (sessionId != null && sessionId > 0) {
          unawaited(_nativeEffects.attachSession(sessionId));
        }
      });
    }

    await applyPlaybackSettings(_settings);
  }

  void _updateTrackDuration(PlaybackEvent event) {
    final duration = event.duration;
    final index = event.currentIndex;
    final tracks = queueTracks;
    if (event.processingState != ProcessingState.ready ||
        duration == null ||
        duration <= Duration.zero ||
        index == null ||
        index < 0 ||
        index >= tracks.length) {
      return;
    }
    final track = tracks[index];
    if (track.durationMs > 0) return;
    final updated = track.copyWith(durationMs: duration.inMilliseconds);
    final next = List<WetarTrack>.of(tracks)..[index] = updated;
    _queueTracksSubject.add(List<WetarTrack>.unmodifiable(next));
    final existingMediaItem = mediaItem.value;
    if (currentIndex == index && existingMediaItem?.id == updated.stableKey) {
      mediaItem.add(_toMediaItem(updated, artUri: existingMediaItem?.artUri));
    }
    unawaited(_syncMediaQueue(next));
    if (!updated.isTemporaryExternal) {
      unawaited(
        _libraryRepo.updateTrackDurationMs(
          updated.stableKey,
          updated.durationMs,
        ),
      );
    }
  }

  Future<void> applyPlaybackSettings(PlaybackSettings next) async {
    _settings = next;
    try {
      await _player.setSpeed(next.playbackSpeed);
      if (_capabilities.supportsPitchControl) {
        await _player.setPitch(next.playbackPitch);
      }
      if (_capabilities.supportsSkipSilence) {
        await _player.setSkipSilenceEnabled(next.skipSilence);
      }
      if (!_isFading) {
        await _player.setVolume(_targetTrackVolume());
      }
    } catch (e) {
      AppLogger.warn('AudioHandler', 'Failed applying playback settings: $e');
    }
  }

  double _targetTrackVolume() {
    final track = currentTrack;
    if (track == null) return 1.0;
    return ReplayGainCalculator.computeLinearVolume(
      mode: _settings.replayGainMode,
      preampDb: _settings.replayGainPreampDb,
      trackGainDb: track.replayGainTrackDb,
      albumGainDb: track.replayGainAlbumDb,
    );
  }

  /// Restores the last persisted queue, active index, and millisecond offset lazily.
  Future<void> restorePersistedQueue() async {
    final request = _queueRequest;
    try {
      final snapshot = await (_db.select(
        _db.queueSnapshots,
      )..where((t) => t.id.equals(1))).getSingleOrNull();
      if (snapshot == null) return;
      final decoded = PersistedQueueState.decode(
        itemsJson: snapshot.itemsJson,
        currentIndex: snapshot.currentIndex,
        positionMs: snapshot.positionMs,
        shuffleEnabled: snapshot.shuffleEnabled,
        repeatModeName: snapshot.repeatMode,
      );
      if (decoded.trackStableKeys.isEmpty) return;
      final resolvedTracks = await _libraryRepo.findTracksByStableKeys(
        decoded.trackStableKeys,
      );
      if (resolvedTracks.isEmpty || request != _queueRequest) return;

      final availableKeys = resolvedTracks.map((t) => t.stableKey).toSet();
      final savedKeys = decoded.trackStableKeys;
      var originalIndex = decoded.currentIndex;
      if (!availableKeys.contains(savedKeys[originalIndex])) {
        final next = savedKeys.indexWhere(
          availableKeys.contains,
          originalIndex + 1,
        );
        originalIndex = next >= 0
            ? next
            : savedKeys.lastIndexWhere(availableKeys.contains);
      }
      // Count occurrences so repeated copies of the same track keep their place.
      final safeIndex = savedKeys
          .take(originalIndex)
          .where(availableKeys.contains)
          .length;
      await setQueueAndPlay(
        resolvedTracks,
        initialIndex: safeIndex,
        initialPosition: Duration(
          milliseconds: originalIndex == decoded.currentIndex
              ? decoded.positionMs
              : 0,
        ),
        autoPlay: false,
      );
      if (request + 1 != _queueRequest) return;
      await setShuffleMode(
        decoded.shuffleEnabled
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
      );
      if (request + 1 != _queueRequest) return;
      await setRepeatMode(switch (decoded.repeatMode) {
        WetarRepeatMode.off => AudioServiceRepeatMode.none,
        WetarRepeatMode.all => AudioServiceRepeatMode.all,
        WetarRepeatMode.one => AudioServiceRepeatMode.one,
      });
    } catch (e, st) {
      AppLogger.error(
        'AudioHandler',
        'restorePersistedQueue failed',
        errorObj: e,
        stackTrace: st,
      );
    }
  }

  Future<void> _reconcileLibraryQueue() async {
    if (_loadingQueue) {
      _scopeCheckPending = true;
      return;
    }
    final previous = queueTracks;
    if (previous.isEmpty) return;
    try {
      final keys = previous
          .where((track) => !track.isTemporaryExternal)
          .map((track) => track.stableKey)
          .toList();
      final visible = (await _libraryRepo.findTracksByStableKeys(keys))
          .map((track) => track.stableKey)
          .toSet();
      if (!identical(previous, queueTracks)) return;
      final retained = [
        for (var i = 0; i < previous.length; i++)
          if (previous[i].isTemporaryExternal ||
              visible.contains(previous[i].stableKey))
            i,
      ];
      if (retained.length == previous.length) return;
      if (retained.isEmpty) {
        await clearQueue();
        return;
      }

      final oldIndex = currentIndex;
      final nextIndex = retained.indexWhere((i) => i >= oldIndex);
      final queueIndex = nextIndex < 0 ? retained.length - 1 : nextIndex;
      await setQueueAndPlay(
        [for (final i in retained) previous[i]],
        initialIndex: queueIndex,
        initialPosition: retained[queueIndex] == oldIndex
            ? position
            : Duration.zero,
        autoPlay: isPlaying,
      );
    } catch (error, stack) {
      AppLogger.error(
        'AudioHandler',
        'Could not refresh the library queue',
        errorObj: error,
        stackTrace: stack,
      );
    }
  }

  Future<void> setQueueAndPlay(
    List<WetarTrack> tracks, {
    int initialIndex = 0,
    Duration? initialPosition,
    bool autoPlay = true,
  }) async {
    if (tracks.isEmpty) return;
    final request = ++_queueRequest;
    _loadingQueue = true;
    _failedQueueIndices.clear();
    final clampedIdx = initialIndex.clamp(0, tracks.length - 1);
    final selectedTrack = tracks[clampedIdx];
    final resumePos =
        initialPosition ??
        (_settings.rememberLongTrackPosition &&
                selectedTrack.durationMs >= 15 * 60 * 1000 &&
                (selectedTrack.rememberedPositionMs ?? 0) > 2000
            ? Duration(milliseconds: selectedTrack.rememberedPositionMs!)
            : Duration.zero);

    _activeTrackKey = selectedTrack.stableKey;
    _pendingInitialPosition = resumePos;
    if (_currentIndexSubject.value != clampedIdx) {
      _currentIndexSubject.add(clampedIdx);
    }
    _queueTracksSubject.add(List<WetarTrack>.unmodifiable(tracks));
    _abLoopSubject.add(const AbLoopState());
    await _syncMediaQueue(tracks);

    try {
      await _player.setAudioSources(
        tracks.map(_buildAudioSource).toList(),
        initialIndex: clampedIdx,
        initialPosition: resumePos,
        preload: true,
      );
      if (request != _queueRequest) return;
      if (resumePos > Duration.zero &&
          (_player.position - resumePos).abs() >
              const Duration(milliseconds: 500)) {
        await _player.seek(resumePos);
      }
      if (request != _queueRequest) return;
      _pendingInitialPosition = null;
      _loadingQueue = false;
      _updateTrackDuration(_player.playbackEvent);
      await _onActiveTrackChanged(currentTrack ?? selectedTrack, true);
      if (request != _queueRequest) return;
      if (autoPlay) {
        await play();
      } else {
        await _persistQueueSnapshot(force: true);
      }
    } on PlayerInterruptedException {
      // A later queue request interrupted this load.
    } on PlayerException catch (error) {
      if (request != _queueRequest) return;
      _pendingInitialPosition = null;
      _loadingQueue = false;
      await _handlePlaybackFailure(error, autoPlay: autoPlay);
    } catch (e, st) {
      if (request != _queueRequest) return;
      _pendingInitialPosition = null;
      AppLogger.error(
        'AudioHandler',
        'setQueueAndPlay failed',
        errorObj: e,
        stackTrace: st,
      );
    } finally {
      if (request == _queueRequest) {
        _loadingQueue = false;
        _pendingInitialPosition = null;
        if (_scopeCheckPending) {
          _scopeCheckPending = false;
          unawaited(_reconcileLibraryQueue());
        }
      }
    }
  }

  Future<void> playExternalTrack(WetarTrack tempTrack) async {
    await setQueueAndPlay(
      <WetarTrack>[tempTrack],
      initialIndex: 0,
      autoPlay: true,
    );
  }

  Future<void> playNext(WetarTrack track) async {
    final list = List<WetarTrack>.from(_queueTracksSubject.value);
    if (list.isEmpty) {
      await setQueueAndPlay(<WetarTrack>[track]);
      return;
    }
    final insertAt = (_currentIndexSubject.value + 1).clamp(0, list.length);
    list.insert(insertAt, track);
    _queueTracksSubject.add(List<WetarTrack>.unmodifiable(list));
    await _player.insertAudioSource(insertAt, _buildAudioSource(track));
    await _syncMediaQueue(list);
    await _persistQueueSnapshot(force: true);
  }

  Future<void> addToQueue(List<WetarTrack> tracks) async {
    if (tracks.isEmpty) return;
    final list = List<WetarTrack>.from(_queueTracksSubject.value);
    if (list.isEmpty) {
      await setQueueAndPlay(tracks);
      return;
    }
    list.addAll(tracks);
    _queueTracksSubject.add(List<WetarTrack>.unmodifiable(list));
    await _player.addAudioSources(tracks.map(_buildAudioSource).toList());
    await _syncMediaQueue(list);
    await _persistQueueSnapshot(force: true);
  }

  Future<void> removeFromQueueAt(int index) async {
    final list = List<WetarTrack>.from(_queueTracksSubject.value);
    if (index < 0 || index >= list.length) return;
    list.removeAt(index);
    if (list.isEmpty) {
      await clearQueue();
      return;
    }
    _queueTracksSubject.add(List<WetarTrack>.unmodifiable(list));
    await _player.removeAudioSourceAt(index);
    await _syncMediaQueue(list);
    await _persistQueueSnapshot(force: true);
  }

  Future<void> reorderQueue(int oldIndex, int newIndex) async {
    final list = List<WetarTrack>.from(_queueTracksSubject.value);
    if (oldIndex < 0 || oldIndex >= list.length) return;
    final targetIndex = newIndex.clamp(0, list.length - 1);
    if (targetIndex == oldIndex) return;
    final moved = list.removeAt(oldIndex);
    list.insert(targetIndex, moved);
    _queueTracksSubject.add(List<WetarTrack>.unmodifiable(list));
    await _player.moveAudioSource(oldIndex, targetIndex);
    await _syncMediaQueue(list);
    await _persistQueueSnapshot(force: true);
  }

  bool get _isActivelyAudible =>
      _player.playing && _player.processingState == ProcessingState.ready;

  /// Flushes accumulated listening time for the current track session to storage.
  Future<void> flushListeningSession({bool endSession = false}) {
    final flush = endSession
        ? _listeningTracker.endCurrentSession()
        : _listeningTracker.checkpoint();
    return _enqueueListeningFlush(flush);
  }

  Future<void> _enqueueListeningFlush(ListeningSessionFlush? flush) {
    if (flush == null) return _listeningFlushTail;
    _listeningFlushTail = _listeningFlushTail
        .catchError((_) {})
        .then((_) => _applyListeningFlush(flush));
    return _listeningFlushTail;
  }

  Future<void> _applyListeningFlush(ListeningSessionFlush flush) async {
    try {
      if (flush.shouldPersistHistory) {
        final existingId = _sessionHistoryRowIds[flush.sessionId];
        final rowId = await _libraryRepo.upsertPlayHistorySession(
          eventId: existingId,
          track: flush.track,
          playedAtMs: flush.startedAtEpochMs,
          listenedMs: flush.listenedMs,
        );
        if (rowId != null && !flush.isSessionEnded) {
          _sessionHistoryRowIds[flush.sessionId] = rowId;
        }
      }
      if (flush.recordPlayCountNow) {
        await _libraryRepo.incrementTrackPlayCount(
          flush.track,
          playedAtMs: flush.startedAtEpochMs,
        );
      }
    } catch (e, st) {
      AppLogger.warn('AudioHandler', 'Listening history flush failed: $e\n$st');
    } finally {
      if (flush.isSessionEnded) {
        _sessionHistoryRowIds.remove(flush.sessionId);
      }
    }
  }

  Future<void> clearQueue() async {
    _queueRequest++;
    _loadingQueue = false;
    _failedQueueIndices.clear();
    cancelSleepTimer();
    final current = currentTrack;
    final posMs = _player.position.inMilliseconds;
    if (current != null &&
        !current.isTemporaryExternal &&
        _settings.rememberLongTrackPosition &&
        current.durationMs >= 15 * 60 * 1000 &&
        posMs > 2000) {
      unawaited(_libraryRepo.setRememberedPosition(current.stableKey, posMs));
    }
    await flushListeningSession(endSession: true);
    await _player.stop();
    _activeTrackKey = null;
    _pendingInitialPosition = null;
    _queueTracksSubject.add(const <WetarTrack>[]);
    _currentIndexSubject.add(0);
    _abLoopSubject.add(const AbLoopState());
    mediaItem.add(null);
    queue.add(const <MediaItem>[]);
    playbackState.add(
      playbackState.value.copyWith(
        controls: const <MediaControl>[],
        androidCompactActionIndices: const <int>[],
        playing: false,
        processingState: AudioProcessingState.idle,
        updatePosition: Duration.zero,
      ),
    );
    await _db.delete(_db.queueSnapshots).go();
    await _systemService.updateHomeWidget(
      title: null,
      artist: null,
      artworkPath: null,
      isPlaying: false,
    );
  }

  AudioSource _buildAudioSource(WetarTrack track) {
    final Uri uri =
        track.uri.startsWith('content://') || track.uri.startsWith('file://')
        ? Uri.parse(track.uri)
        : Uri.file(track.filePath);
    return AudioSource.uri(uri, tag: _toMediaItem(track));
  }

  MediaItem _toMediaItem(WetarTrack track, {Uri? artUri}) {
    return MediaItem(
      id: track.stableKey,
      title: track.title,
      artist: track.displayArtist,
      album: track.displayAlbum,
      duration: track.duration,
      artUri: artUri,
      extras: <String, Object?>{
        'filePath': track.filePath,
        'isTemp': track.isTemporaryExternal,
      },
    );
  }

  Future<void> _syncMediaQueue(List<WetarTrack> tracks) async {
    queue.add(tracks.map(_toMediaItem).toList());
  }

  Future<void> _onActiveTrackChanged(
    WetarTrack track,
    bool indexChanged,
  ) async {
    final expectedIndex = currentIndex;
    if (indexChanged) _abLoopSubject.add(const AbLoopState());
    if (indexChanged ||
        _listeningTracker.activeTrack?.stableKey != track.stableKey) {
      unawaited(
        _enqueueListeningFlush(
          _listeningTracker.onTrackChanged(
            track,
            isActivelyAudible: _isActivelyAudible,
          ),
        ),
      );
      _lastObservedPosMs = _player.position.inMilliseconds;
    }
    if (!_isFading) {
      await _player.setVolume(_targetTrackVolume());
    }
    String? cachedArtPath;
    if (!track.isTemporaryExternal) {
      cachedArtPath = await _thumbnailCache.resolve(
        cacheKey: track.albumKey,
        customArtPath: track.customArtPath,
        artworkUri: track.artworkUri,
        filePath: track.filePath,
        sizePx: 320,
      );
    }
    final active = currentTrack;
    if (active == null ||
        active.stableKey != track.stableKey ||
        currentIndex != expectedIndex) {
      return;
    }
    final artUri = cachedArtPath != null ? Uri.file(cachedArtPath) : null;
    mediaItem.add(_toMediaItem(active, artUri: artUri));
    await _systemService.updateHomeWidget(
      title: track.title,
      artist: track.displayArtist,
      artworkPath: cachedArtPath,
      isPlaying: _player.playing,
    );

    if (indexChanged) {
      await _persistQueueSnapshot(force: true);
    }
  }

  void _onTrackFinished() {
    final timer = _sleepTimerSubject.value;
    if (timer.mode == SleepTimerMode.endOfTrack) {
      cancelSleepTimer();
      unawaited(_pausePlayback(fade: false));
    } else if (timer.mode == SleepTimerMode.afterTracks) {
      final nextCount = timer.remainingTracks - 1;
      if (nextCount <= 0) {
        cancelSleepTimer();
        unawaited(_pausePlayback(fade: false));
      } else {
        _sleepTimerSubject.add(
          SleepTimerState(
            mode: SleepTimerMode.afterTracks,
            remainingTracks: nextCount,
          ),
        );
      }
    }
  }

  void setSleepTimerMinutes(int minutes) {
    _sleepTimerTicker?.cancel();
    if (minutes <= 0) {
      cancelSleepTimer();
      return;
    }
    var remaining = Duration(minutes: minutes);
    final deadline = DateTime.now().add(remaining);
    _sleepTimerSubject.add(
      SleepTimerState(
        mode: SleepTimerMode.duration,
        remainingDuration: remaining,
      ),
    );
    _sleepTimerTicker = Timer.periodic(const Duration(seconds: 1), (t) {
      remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        t.cancel();
        unawaited(_fadeOutAndPauseTimer());
      } else {
        _sleepTimerSubject.add(
          SleepTimerState(
            mode: SleepTimerMode.duration,
            remainingDuration: remaining,
          ),
        );
      }
    });
  }

  void setSleepTimerEndOfTrack() {
    _sleepTimerTicker?.cancel();
    _sleepTimerSubject.add(
      const SleepTimerState(mode: SleepTimerMode.endOfTrack),
    );
  }

  void setSleepTimerAfterTracks(int count) {
    _sleepTimerTicker?.cancel();
    _sleepTimerSubject.add(
      SleepTimerState(
        mode: SleepTimerMode.afterTracks,
        remainingTracks: count.clamp(1, 50),
      ),
    );
  }

  void cancelSleepTimer() {
    _sleepTimerTicker?.cancel();
    _sleepTimerSubject.add(const SleepTimerState());
  }

  Future<void> _fadeOutAndPauseTimer() async {
    _sleepTimerTicker?.cancel();
    _sleepTimerSubject.add(const SleepTimerState());
    if (_player.playing) {
      await _rampVolume(_targetTrackVolume(), 0.0, const Duration(seconds: 3));
      await _pausePlayback(fade: false);
    }
  }

  void setAbLoopPointA() {
    final pos = _player.position;
    final current = _abLoopSubject.value;
    final clearB = current.pointB != null && current.pointB! <= pos;
    _abLoopSubject.add(
      AbLoopState(pointA: pos, pointB: clearB ? null : current.pointB),
    );
  }

  void setAbLoopPointB() {
    final pos = _player.position;
    final a = _abLoopSubject.value.pointA ?? Duration.zero;
    if (pos <= a) return;
    _abLoopSubject.add(AbLoopState(pointA: a, pointB: pos));
  }

  void clearAbLoop() {
    _abLoopSubject.add(const AbLoopState());
  }

  void _handlePositionTick(Duration pos) {
    final ab = _abLoopSubject.value;
    if (ab.isEnabled && pos >= ab.pointB!) {
      unawaited(_player.seek(ab.pointA!));
      return;
    }

    final posMs = pos.inMilliseconds;
    if (_isActivelyAudible && posMs >= 1000) _failedQueueIndices.clear();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final recentlySought = nowMs - _lastManualSeekEpochMs < 1500;
    if (!recentlySought &&
        _repeatModeSubject.value == WetarRepeatMode.one &&
        _lastObservedPosMs > 5000 &&
        posMs < 1500 &&
        _listeningTracker.currentSessionListenedMs() >= 3000) {
      unawaited(
        _enqueueListeningFlush(
          _listeningTracker.rotateLoopOneSession(
            isActivelyAudible: _isActivelyAudible,
          ),
        ),
      );
    }
    _lastObservedPosMs = posMs;

    if (_isActivelyAudible && nowMs - _lastHistoryCheckpointMs >= 5000) {
      _lastHistoryCheckpointMs = nowMs;
      unawaited(flushListeningSession());
    }

    if (_player.playing && nowMs - _lastPersistMs >= 10000) {
      unawaited(_persistQueueSnapshot());
    }
  }

  Future<void> _handleQueueCompleted() async {
    if (_handlingCompletion || _loadingQueue) return;
    _handlingCompletion = true;
    try {
      final timer = _sleepTimerSubject.value.mode;
      if (timer == SleepTimerMode.endOfTrack ||
          timer == SleepTimerMode.afterTracks) {
        cancelSleepTimer();
      }
      await _pausePlayback(fade: false);
    } finally {
      _handlingCompletion = false;
    }
  }

  Future<void> _handlePlaybackFailure(
    PlayerException error, {
    required bool autoPlay,
  }) async {
    if (_recoveringPlayback || queueTracks.isEmpty) return;
    final request = _queueRequest;
    final failedIndex = error.index ?? currentIndex;
    var index = failedIndex < 0 || failedIndex >= queueTracks.length
        ? currentIndex
        : failedIndex;
    _recoveringPlayback = true;
    try {
      while (request == _queueRequest &&
          index >= 0 &&
          index < queueTracks.length &&
          _failedQueueIndices.add(index)) {
        final failed = queueTracks[index];
        if (!failed.isTemporaryExternal && !failed.isCloudPending) {
          await _libraryRepo.markCorruptOrMissing(failed.stableKey, true);
        }
        if (request != _queueRequest) return;
        _corruptSkippedSubject.add(failed);
        final next = _player.nextIndex;
        if (next == null || _failedQueueIndices.contains(next)) break;
        try {
          await _player.seek(Duration.zero, index: next);
          if (request == _queueRequest && autoPlay && !_player.playing) {
            await play();
          }
          return;
        } on PlayerException catch (nextError) {
          index = nextError.index ?? next;
        }
      }
      if (request == _queueRequest) await _pausePlayback(fade: false);
    } finally {
      _recoveringPlayback = false;
    }
  }

  @override
  Future<void> play() async {
    if (_player.playing || queueTracks.isEmpty) return;
    if (_player.processingState == ProcessingState.completed) {
      await _player.seek(Duration.zero);
    }
    final targetVol = _targetTrackVolume();
    final fade = _settings.fadeOnPlayPause;
    await _player.setVolume(fade ? 0.05 : targetVol);
    final playback = _player.play();
    unawaited(
      playback.catchError((Object error, StackTrace stack) {
        AppLogger.error(
          'AudioHandler',
          'Could not play audio',
          errorObj: error,
          stackTrace: stack,
        );
        if (error is PlayerException) {
          return _handlePlaybackFailure(error, autoPlay: true);
        }
      }),
    );
    if (fade) {
      await _rampVolume(0.05, targetVol, const Duration(milliseconds: 180));
    }
    await _systemService.updateHomeWidget(
      title: currentTrack?.title,
      artist: currentTrack?.displayArtist,
      artworkPath: mediaItem.value?.artUri?.toFilePath(),
      isPlaying: _player.playing,
    );
  }

  @override
  Future<void> pause() {
    _resumeAfterInterruption = false;
    return _pausePlayback(fade: _settings.fadeOnPlayPause);
  }

  Future<void> _pausePlayback({required bool fade}) async {
    if (fade && _player.playing) {
      await _rampVolume(
        _targetTrackVolume(),
        0.05,
        const Duration(milliseconds: 160),
      );
    }
    await _player.pause();
    await flushListeningSession();
    await _player.setVolume(_targetTrackVolume());
    await _persistQueueSnapshot(force: true);
    await _systemService.updateHomeWidget(
      title: currentTrack?.title,
      artist: currentTrack?.displayArtist,
      artworkPath: mediaItem.value?.artUri?.toFilePath(),
      isPlaying: false,
    );
  }

  Future<void> _rampVolume(double from, double to, Duration duration) async {
    _isFading = true;
    const steps = 6;
    final stepDelay = Duration(
      milliseconds: (duration.inMilliseconds / steps).round().clamp(10, 500),
    );
    try {
      for (var i = 1; i <= steps; i++) {
        final vol = from + (to - from) * (i / steps);
        await _player.setVolume(vol.clamp(0.0, 1.0));
        await Future<void>.delayed(stepDelay);
      }
    } finally {
      _isFading = false;
    }
  }

  @override
  Future<void> seek(Duration position) async {
    _pendingInitialPosition = null;
    _lastManualSeekEpochMs = DateTime.now().millisecondsSinceEpoch;
    _lastObservedPosMs = position.inMilliseconds;
    await _player.seek(position);
    if (!_player.playing) await _persistQueueSnapshot(force: true);
  }

  @override
  Future<void> skipToNext() async {
    if (_player.hasNext) {
      await _player.seekToNext();
      if (!_player.playing) await play();
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (_player.position.inSeconds > 3) {
      await _player.seek(Duration.zero);
    } else if (_player.hasPrevious) {
      await _player.seekToPrevious();
    } else {
      await _player.seek(Duration.zero);
    }
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (index < 0 || index >= _queueTracksSubject.value.length) return;
    await _player.seek(Duration.zero, index: index);
    if (!_player.playing) await play();
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    final enabled = shuffleMode != AudioServiceShuffleMode.none;
    _shuffleSubject.add(enabled);
    await _player.setShuffleModeEnabled(enabled);
    await _persistQueueSnapshot(force: true);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    final WetarRepeatMode mode;
    final LoopMode loop;
    switch (repeatMode) {
      case AudioServiceRepeatMode.none:
        mode = WetarRepeatMode.off;
        loop = LoopMode.off;
      case AudioServiceRepeatMode.one:
        mode = WetarRepeatMode.one;
        loop = LoopMode.one;
      case AudioServiceRepeatMode.all:
      case AudioServiceRepeatMode.group:
        mode = WetarRepeatMode.all;
        loop = LoopMode.all;
    }
    _repeatModeSubject.add(mode);
    await _player.setLoopMode(loop);
    await _persistQueueSnapshot(force: true);
  }

  @override
  Future<void> setSpeed(double speed) async {
    final clamped = speed.clamp(0.5, 2.5);
    await _player.setSpeed(clamped);
    _settings = _settings.copyWith(playbackSpeed: clamped);
    await _settingsRepo.savePlayback(_settings);
  }

  Future<void> setPitch(double pitch) async {
    if (!_capabilities.supportsPitchControl) return;
    final clamped = pitch.clamp(0.5, 2.0);
    await _player.setPitch(clamped);
    _settings = _settings.copyWith(playbackPitch: clamped);
    await _settingsRepo.savePlayback(_settings);
  }

  Future<void> _persistQueueSnapshot({bool force = false}) async {
    final list = _queueTracksSubject.value;
    if (list.isEmpty) return;
    final persistedList = list.where((t) => !t.isTemporaryExternal).toList();
    if (persistedList.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && now - _lastPersistMs < 8000) return;
    _lastPersistMs = now;

    final posMs = _player.position.inMilliseconds;
    final current = currentTrack;
    if (current != null &&
        !current.isTemporaryExternal &&
        _settings.rememberLongTrackPosition &&
        current.durationMs >= 15 * 60 * 1000) {
      unawaited(_libraryRepo.setRememberedPosition(current.stableKey, posMs));
    }

    final activeIndex = currentIndex.clamp(0, list.length - 1);
    final activeIsTemporary = list[activeIndex].isTemporaryExternal;
    final persistedIndex = list
        .take(activeIndex)
        .where((track) => !track.isTemporaryExternal)
        .length;
    final snapshot = PersistedQueueState(
      trackStableKeys: persistedList.map((t) => t.stableKey).toList(),
      currentIndex: persistedIndex.clamp(0, persistedList.length - 1),
      positionMs: activeIsTemporary ? 0 : posMs,
      shuffleEnabled: _shuffleSubject.value,
      repeatMode: _repeatModeSubject.value,
    );

    await _db
        .into(_db.queueSnapshots)
        .insert(
          QueueSnapshotsCompanion.insert(
            id: const Value(1),
            itemsJson: snapshot.encodeItems(),
            currentIndex: Value(snapshot.currentIndex),
            positionMs: Value(snapshot.positionMs),
            shuffleEnabled: Value(snapshot.shuffleEnabled),
            repeatMode: Value(snapshot.repeatMode.name),
            updatedAt: now,
          ),
          mode: InsertMode.insertOrReplace,
        );
  }

  void _broadcastPlaybackState(PlaybackEvent event) {
    if (_queueTracksSubject.value.isEmpty) {
      playbackState.add(
        playbackState.value.copyWith(
          controls: const <MediaControl>[],
          androidCompactActionIndices: const <int>[],
          playing: false,
          processingState: AudioProcessingState.idle,
          updatePosition: Duration.zero,
        ),
      );
      return;
    }
    final playing = _player.playing;
    playbackState.add(
      playbackState.value.copyWith(
        controls: <MediaControl>[
          MediaControl.skipToPrevious,
          if (playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const <MediaAction>{
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const <int>[0, 1, 2],
        processingState: switch (_player.processingState) {
          ProcessingState.idle => AudioProcessingState.idle,
          ProcessingState.loading => AudioProcessingState.loading,
          ProcessingState.buffering => AudioProcessingState.buffering,
          ProcessingState.ready => AudioProcessingState.ready,
          ProcessingState.completed => AudioProcessingState.completed,
        },
        playing: playing,
        updatePosition: _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
        queueIndex: event.currentIndex,
        shuffleMode: _shuffleSubject.value
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
        repeatMode: switch (_repeatModeSubject.value) {
          WetarRepeatMode.off => AudioServiceRepeatMode.none,
          WetarRepeatMode.all => AudioServiceRepeatMode.all,
          WetarRepeatMode.one => AudioServiceRepeatMode.one,
        },
      ),
    );
  }

  @override
  Future<void> onTaskRemoved() async {
    await flushListeningSession(endSession: true);
    await _persistQueueSnapshot(force: true);
    await super.onTaskRemoved();
  }

  @override
  Future<void> stop() async {
    await flushListeningSession(endSession: true);
    await _persistQueueSnapshot(force: true);
    await _player.stop();
    await super.stop();
  }

  Future<void> disposeHandler() async {
    await flushListeningSession(endSession: true);
    _sleepTimerTicker?.cancel();
    await _scopeSub?.cancel();
    await _eventSub?.cancel();
    await _errorSub?.cancel();
    await _indexSub?.cancel();
    await _discontinuitySub?.cancel();
    await _posSub?.cancel();
    await _sessionIdSub?.cancel();
    await _playerStateSub?.cancel();
    await _interruptionSub?.cancel();
    await _noisySub?.cancel();
    await _devicesSub?.cancel();
    await _queueTracksSubject.close();
    await _currentIndexSubject.close();
    await _sleepTimerSubject.close();
    await _abLoopSubject.close();
    await _repeatModeSubject.close();
    await _shuffleSubject.close();
    await _corruptSkippedSubject.close();
    await _player.dispose();
  }
}

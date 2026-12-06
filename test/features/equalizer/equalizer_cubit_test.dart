import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:wetar/core/capabilities/platform_capabilities.dart';
import 'package:wetar/core/database/wetar_database.dart';
import 'package:wetar/core/platform/platform_interfaces.dart';
import 'package:wetar/features/equalizer/presentation/bloc/equalizer_cubit.dart';
import 'package:wetar/features/player/data/wetar_audio_handler.dart';

class _StubAudioHandler implements WetarAudioHandler {
  @override
  AndroidEqualizer? get androidEqualizer => null;

  @override
  AndroidLoudnessEnhancer? get androidLoudness => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RecordingNativeAudioEffects implements NativeAudioEffectsService {
  final List<bool> eqEnabledCalls = <bool>[];
  final Map<int, double> lastBandGains = <int, double>{};
  ({bool enabled, int strength})? lastBassBoost;
  ({bool enabled, int strength})? lastVirtualizer;
  ({bool enabled, double gainDb})? lastLoudness;

  @override
  Future<({bool bassBoost, bool virtualizer})> attachSession(
    int sessionId,
  ) async => (bassBoost: false, virtualizer: false);

  @override
  Future<bool> setEqualizerEnabled(bool enabled) async {
    eqEnabledCalls.add(enabled);
    return true;
  }

  @override
  Future<bool> setEqualizerBandGain({
    required int bandIndex,
    required double gainDb,
  }) async {
    lastBandGains[bandIndex] = gainDb;
    return true;
  }

  @override
  Future<bool> setBassBoost({
    required bool enabled,
    required int strength,
  }) async {
    lastBassBoost = (enabled: enabled, strength: strength);
    return true;
  }

  @override
  Future<bool> setVirtualizer({
    required bool enabled,
    required int strength,
  }) async {
    lastVirtualizer = (enabled: enabled, strength: strength);
    return true;
  }

  @override
  Future<bool> setLoudnessGain({
    required bool enabled,
    required double gainDb,
  }) async {
    lastLoudness = (enabled: enabled, gainDb: gainDb);
    return true;
  }
}

PlatformCapabilities _macCapabilities({bool supported = true}) {
  return PlatformCapabilities(
    supportsNativeEqualizer: supported,
    supportsBassBoost: supported,
    supportsVirtualizer: supported,
    supportsLoudnessEnhancer: supported,
    supportsSkipSilence: false,
    supportsPitchControl: false,
    supportsInAppFolderPicker: false,
    supportsSafFolderPicker: false,
    supportsSystemFolderBookmarks: true,
    supportsSystemDynamicColor: true,
    supportsHomeWidgets: false,
    supportsDesktopShell: true,
    supportsBatteryOptimizationGuide: false,
    supportsICloudStatus: false,
  );
}

void main() {
  late WetarDatabase db;
  late _StubAudioHandler handler;
  late _RecordingNativeAudioEffects effects;

  setUp(() {
    db = WetarDatabase(NativeDatabase.memory());
    handler = _StubAudioHandler();
    effects = _RecordingNativeAudioEffects();
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'initializes 5-band equalizer via NativeAudioEffectsService when androidEqualizer is null',
    () async {
      final cubit = EqualizerCubit(db, handler, effects, _macCapabilities());
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(cubit.state.isAvailable, isTrue);
      expect(cubit.state.isEnabled, isFalse);
      expect(cubit.state.minDb, -15.0);
      expect(cubit.state.maxDb, 15.0);
      expect(
        cubit.state.bands.map((b) => b.centerFreqHz).toList(),
        <double>[60, 230, 910, 3600, 14000],
      );
      expect(
        cubit.state.presets.map((p) => p.name).toList(),
        EqualizerCubit.builtInPresets.map((p) => p.name).toList(),
      );
      expect(effects.eqEnabledCalls, <bool>[false]);

      await cubit.close();
    },
  );

  test(
    'routes enabled, band gains, bass boost, virtualizer, loudness, and presets to native effects',
    () async {
      final cubit = EqualizerCubit(db, handler, effects, _macCapabilities());
      await Future<void>.delayed(const Duration(milliseconds: 50));

      await cubit.setEnabled(true);
      expect(cubit.state.isEnabled, isTrue);
      expect(effects.eqEnabledCalls.last, isTrue);

      await cubit.setBandGain(0, 22.0);
      expect(cubit.state.bands[0].gainDb, 15.0);
      expect(cubit.state.activePresetName, 'Custom');
      expect(effects.lastBandGains[0], 15.0);

      await cubit.setBassBoost(1500);
      expect(cubit.state.bassBoostStrength, 1000);
      expect(effects.lastBassBoost, (enabled: true, strength: 1000));

      await cubit.setVirtualizer(450);
      expect(cubit.state.virtualizerStrength, 450);
      expect(effects.lastVirtualizer, (enabled: true, strength: 450));

      await cubit.setLoudnessGain(0.05);
      expect(cubit.state.loudnessBoostEnabled, isFalse);
      expect(effects.lastLoudness, (enabled: false, gainDb: 0.05));

      await cubit.setLoudnessGain(18.0);
      expect(cubit.state.loudnessBoostEnabled, isTrue);
      expect(cubit.state.loudnessGainDb, 12.0);
      expect(effects.lastLoudness, (enabled: true, gainDb: 12.0));

      final oudPreset = EqualizerCubit.builtInPresets[1];
      await cubit.applyPreset(oudPreset);
      expect(cubit.state.activePresetName, oudPreset.name);
      expect(
        cubit.state.bands.map((b) => b.gainDb).toList(),
        oudPreset.bandGainsDb,
      );
      expect(cubit.state.bassBoostStrength, oudPreset.bassBoost);
      expect(cubit.state.virtualizerStrength, oudPreset.virtualizer);
      expect(effects.lastBandGains[1], oudPreset.bandGainsDb[1]);
      expect(effects.lastBassBoost, (
        enabled: true,
        strength: oudPreset.bassBoost,
      ));
      expect(effects.lastVirtualizer, (
        enabled: true,
        strength: oudPreset.virtualizer,
      ));

      await cubit.saveCustomPreset('Warm Oud');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(cubit.state.activePresetName, 'Warm Oud');
      expect(
        cubit.state.presets.any((p) => p.name == 'Warm Oud' && p.isCustom),
        isTrue,
      );

      await cubit.deleteCustomPreset('Warm Oud');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(cubit.state.presets.any((p) => p.name == 'Warm Oud'), isFalse);

      await cubit.close();
    },
  );

  test('marks equalizer unavailable when capability is disabled', () async {
    final cubit = EqualizerCubit(
      db,
      handler,
      effects,
      _macCapabilities(supported: false),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(cubit.state.isAvailable, isFalse);
    expect(effects.eqEnabledCalls, isEmpty);

    await cubit.close();
  });
}

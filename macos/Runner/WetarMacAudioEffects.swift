import AVFoundation
import CoreMedia
import Darwin
import Foundation
import MediaToolbox
import ObjectiveC

/// Immutable snapshot of all macOS audio effect parameters read lock-free-friendly on the audio thread.
struct WetarAudioEffectsSnapshot {
  var version: UInt64 = 0
  var eqEnabled: Bool = false
  var bandGainsDb: (Double, Double, Double, Double, Double) = (0, 0, 0, 0, 0)
  var bassBoostEnabled: Bool = false
  var bassBoostStrength: Int = 0
  var virtualizerEnabled: Bool = false
  var virtualizerStrength: Int = 0
  var loudnessEnabled: Bool = false
  var loudnessGainDb: Double = 0.0

  var isBypassed: Bool {
    !eqEnabled &&
      !(bassBoostEnabled && bassBoostStrength > 0) &&
      !(virtualizerEnabled && virtualizerStrength > 0) &&
      !(loudnessEnabled && loudnessGainDb > 0.05)
  }
}

private struct WetarBiquadCoeffs {
  var b0: Double = 1.0
  var b1: Double = 0.0
  var b2: Double = 0.0
  var a1: Double = 0.0
  var a2: Double = 0.0
  var isIdentity: Bool = true

  static let identity = WetarBiquadCoeffs()

  static func peaking(freqHz: Double, q: Double, gainDb: Double, sampleRate: Double) -> WetarBiquadCoeffs {
    if abs(gainDb) < 0.01 { return .identity }
    let f0 = min(max(freqHz, 10.0), sampleRate * 0.45)
    let a = pow(10.0, gainDb / 40.0)
    let w0 = 2.0 * Double.pi * f0 / sampleRate
    let cosw0 = cos(w0)
    let sinw0 = sin(w0)
    let alpha = sinw0 / (2.0 * q)

    let b0 = 1.0 + alpha * a
    let b1 = -2.0 * cosw0
    let b2 = 1.0 - alpha * a
    let a0 = 1.0 + alpha / a
    let a1 = -2.0 * cosw0
    let a2 = 1.0 - alpha / a

    return WetarBiquadCoeffs(
      b0: b0 / a0,
      b1: b1 / a0,
      b2: b2 / a0,
      a1: a1 / a0,
      a2: a2 / a0,
      isIdentity: false
    )
  }

  static func lowShelf(freqHz: Double, q: Double, gainDb: Double, sampleRate: Double) -> WetarBiquadCoeffs {
    if abs(gainDb) < 0.01 { return .identity }
    let f0 = min(max(freqHz, 10.0), sampleRate * 0.45)
    let a = pow(10.0, gainDb / 40.0)
    let w0 = 2.0 * Double.pi * f0 / sampleRate
    let cosw0 = cos(w0)
    let sinw0 = sin(w0)
    let alpha = sinw0 / (2.0 * q)
    let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha

    let b0 = a * ((a + 1.0) - (a - 1.0) * cosw0 + twoSqrtAAlpha)
    let b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cosw0)
    let b2 = a * ((a + 1.0) - (a - 1.0) * cosw0 - twoSqrtAAlpha)
    let a0 = (a + 1.0) + (a - 1.0) * cosw0 + twoSqrtAAlpha
    let a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cosw0)
    let a2 = (a + 1.0) + (a - 1.0) * cosw0 - twoSqrtAAlpha

    return WetarBiquadCoeffs(
      b0: b0 / a0,
      b1: b1 / a0,
      b2: b2 / a0,
      a1: a1 / a0,
      a2: a2 / a0,
      isIdentity: false
    )
  }

  static func highShelf(freqHz: Double, q: Double, gainDb: Double, sampleRate: Double) -> WetarBiquadCoeffs {
    if abs(gainDb) < 0.01 { return .identity }
    let f0 = min(max(freqHz, 10.0), sampleRate * 0.45)
    let a = pow(10.0, gainDb / 40.0)
    let w0 = 2.0 * Double.pi * f0 / sampleRate
    let cosw0 = cos(w0)
    let sinw0 = sin(w0)
    let alpha = sinw0 / (2.0 * q)
    let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha

    let b0 = a * ((a + 1.0) + (a - 1.0) * cosw0 + twoSqrtAAlpha)
    let b1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * cosw0)
    let b2 = a * ((a + 1.0) + (a - 1.0) * cosw0 - twoSqrtAAlpha)
    let a0 = (a + 1.0) - (a - 1.0) * cosw0 + twoSqrtAAlpha
    let a1 = 2.0 * ((a - 1.0) - (a + 1.0) * cosw0)
    let a2 = (a + 1.0) - (a - 1.0) * cosw0 - twoSqrtAAlpha

    return WetarBiquadCoeffs(
      b0: b0 / a0,
      b1: b1 / a0,
      b2: b2 / a0,
      a1: a1 / a0,
      a2: a2 / a0,
      isIdentity: false
    )
  }

  static func highPass(freqHz: Double, q: Double, sampleRate: Double) -> WetarBiquadCoeffs {
    let f0 = min(max(freqHz, 10.0), sampleRate * 0.45)
    let w0 = 2.0 * Double.pi * f0 / sampleRate
    let cosw0 = cos(w0)
    let sinw0 = sin(w0)
    let alpha = sinw0 / (2.0 * q)

    let b0 = (1.0 + cosw0) * 0.5
    let b1 = -(1.0 + cosw0)
    let b2 = (1.0 + cosw0) * 0.5
    let a0 = 1.0 + alpha
    let a1 = -2.0 * cosw0
    let a2 = 1.0 - alpha

    return WetarBiquadCoeffs(
      b0: b0 / a0,
      b1: b1 / a0,
      b2: b2 / a0,
      a1: a1 / a0,
      a2: a2 / a0,
      isIdentity: false
    )
  }
}

private struct WetarBiquadState {
  var z1: Double = 0.0
  var z2: Double = 0.0

  @inline(__always)
  mutating func process(_ x: Double, coeffs: WetarBiquadCoeffs) -> Double {
    if coeffs.isIdentity { return x }
    let y = coeffs.b0 * x + z1
    z1 = coeffs.b1 * x - coeffs.a1 * y + z2
    z2 = coeffs.b2 * x - coeffs.a2 * y
    return y
  }
}

/// Real-time double-precision audio DSP processor (5-band EQ, Bass Boost, Virtualizer, Loudness, soft limiter).
/// Zero heap allocations occur inside `process(...)`.
final class WetarAudioDSPProcessor {
  static let stageCount = 6 // 5 EQ bands + 1 Bass Boost low-shelf
  static let eqBandFrequenciesHz: (Double, Double, Double, Double, Double) = (60.0, 230.0, 910.0, 3600.0, 14000.0)

  let sampleRate: Double
  let channelCount: Int
  let isNonInterleaved: Bool

  private var coeffs: [WetarBiquadCoeffs]
  // Flat storage: [stage * channelCount + ch]
  private var states: [WetarBiquadState]
  private var sideHighPassCoeffs: WetarBiquadCoeffs
  private var sideHighPassState = WetarBiquadState()
  private var lastVersion: UInt64 = .max

  init(sampleRate: Double, channelCount: Int, isNonInterleaved: Bool) {
    self.sampleRate = max(sampleRate, 8000.0)
    self.channelCount = max(channelCount, 1)
    self.isNonInterleaved = isNonInterleaved
    self.coeffs = Array(repeating: .identity, count: WetarAudioDSPProcessor.stageCount)
    self.states = Array(
      repeating: WetarBiquadState(),
      count: WetarAudioDSPProcessor.stageCount * self.channelCount
    )
    self.sideHighPassCoeffs = WetarBiquadCoeffs.highPass(
      freqHz: 140.0,
      q: 0.7071067811865476,
      sampleRate: self.sampleRate
    )
  }

  func resetState() {
    for i in 0..<states.count {
      states[i].z1 = 0.0
      states[i].z2 = 0.0
    }
    sideHighPassState.z1 = 0.0
    sideHighPassState.z2 = 0.0
  }

  private func updateIfNeeded(snapshot: WetarAudioEffectsSnapshot) {
    if snapshot.version == lastVersion { return }
    lastVersion = snapshot.version

    if snapshot.eqEnabled {
      coeffs[0] = .peaking(freqHz: 60.0, q: 0.8, gainDb: snapshot.bandGainsDb.0, sampleRate: sampleRate)
      coeffs[1] = .peaking(freqHz: 230.0, q: 1.1, gainDb: snapshot.bandGainsDb.1, sampleRate: sampleRate)
      coeffs[2] = .peaking(freqHz: 910.0, q: 1.1, gainDb: snapshot.bandGainsDb.2, sampleRate: sampleRate)
      coeffs[3] = .peaking(freqHz: 3600.0, q: 1.1, gainDb: snapshot.bandGainsDb.3, sampleRate: sampleRate)
      coeffs[4] = .peaking(freqHz: 14000.0, q: 0.8, gainDb: snapshot.bandGainsDb.4, sampleRate: sampleRate)
    } else {
      for i in 0..<5 {
        coeffs[i] = .identity
      }
    }

    if snapshot.bassBoostEnabled && snapshot.bassBoostStrength > 0 {
      let bassDb = (Double(snapshot.bassBoostStrength) / 1000.0) * 10.0
      coeffs[5] = .lowShelf(freqHz: 115.0, q: 0.707, gainDb: bassDb, sampleRate: sampleRate)
    } else {
      coeffs[5] = .identity
    }
  }

  @inline(__always)
  private func applySoftLimiter(_ x: Double) -> Double {
    if !x.isFinite {
      return 0.0
    }
    let ax = abs(x)
    if ax <= 0.92 {
      return x
    }
    let limited = 0.92 + 0.075 * tanh((ax - 0.92) / 0.075)
    return copysign(limited, x)
  }

  func process(
    bufferList: UnsafeMutablePointer<AudioBufferList>,
    frameCount: Int,
    snapshot: WetarAudioEffectsSnapshot
  ) {
    if frameCount <= 0 || snapshot.isBypassed {
      return
    }
    updateIfNeeded(snapshot: snapshot)

    let abl = UnsafeMutableAudioBufferListPointer(bufferList)
    if abl.count == 0 { return }

    let applyVirt = channelCount >= 2 && snapshot.virtualizerEnabled && snapshot.virtualizerStrength > 0
    let widthBoost = applyVirt ? (Double(snapshot.virtualizerStrength) / 1000.0) * 1.15 : 0.0
    let virtComp = applyVirt ? 1.0 / (1.0 + 0.18 * widthBoost) : 1.0
    let loudnessLinear = (snapshot.loudnessEnabled && snapshot.loudnessGainDb > 0.05)
      ? pow(10.0, snapshot.loudnessGainDb / 20.0)
      : 1.0

    let runEq = snapshot.eqEnabled
    let runBass = snapshot.bassBoostEnabled && snapshot.bassBoostStrength > 0

    if isNonInterleaved {
      let activeChannels = min(channelCount, abl.count)
      if activeChannels <= 0 { return }

      if activeChannels == 2,
         let pL = abl[0].mData?.assumingMemoryBound(to: Float.self),
         let pR = abl[1].mData?.assumingMemoryBound(to: Float.self) {
        for frame in 0..<frameCount {
          var l = Double(pL[frame])
          var r = Double(pR[frame])

          if runEq {
            for stage in 0..<5 {
              let c = coeffs[stage]
              if !c.isIdentity {
                l = states[stage * channelCount].process(l, coeffs: c)
                r = states[stage * channelCount + 1].process(r, coeffs: c)
              }
            }
          }
          if runBass {
            let c = coeffs[5]
            if !c.isIdentity {
              l = states[5 * channelCount].process(l, coeffs: c)
              r = states[5 * channelCount + 1].process(r, coeffs: c)
            }
          }
          if applyVirt {
            let mid = 0.5 * (l + r)
            let side = 0.5 * (l - r)
            let sideHigh = sideHighPassState.process(side, coeffs: sideHighPassCoeffs)
            let sideLow = side - sideHigh
            let newSide = sideLow + sideHigh * (1.0 + widthBoost)
            l = (mid + newSide) * virtComp
            r = (mid - newSide) * virtComp
          }
          if loudnessLinear != 1.0 {
            l *= loudnessLinear
            r *= loudnessLinear
          }
          if !l.isFinite || !r.isFinite {
            resetState()
            pL[frame] = 0.0
            pR[frame] = 0.0
          } else {
            pL[frame] = Float(applySoftLimiter(l))
            pR[frame] = Float(applySoftLimiter(r))
          }
        }
        return
      }

      for ch in 0..<activeChannels {
        guard let ptr = abl[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
        for frame in 0..<frameCount {
          var x = Double(ptr[frame])
          if runEq {
            for stage in 0..<5 {
              let c = coeffs[stage]
              if !c.isIdentity {
                x = states[stage * channelCount + ch].process(x, coeffs: c)
              }
            }
          }
          if runBass {
            let c = coeffs[5]
            if !c.isIdentity {
              x = states[5 * channelCount + ch].process(x, coeffs: c)
            }
          }
          if loudnessLinear != 1.0 {
            x *= loudnessLinear
          }
          if !x.isFinite {
            resetState()
            ptr[frame] = 0.0
          } else {
            ptr[frame] = Float(applySoftLimiter(x))
          }
        }
      }
      if applyVirt && activeChannels >= 2,
         let pL = abl[0].mData?.assumingMemoryBound(to: Float.self),
         let pR = abl[1].mData?.assumingMemoryBound(to: Float.self) {
        for frame in 0..<frameCount {
          let l = Double(pL[frame])
          let r = Double(pR[frame])
          let mid = 0.5 * (l + r)
          let side = 0.5 * (l - r)
          let sideHigh = sideHighPassState.process(side, coeffs: sideHighPassCoeffs)
          let sideLow = side - sideHigh
          let newSide = sideLow + sideHigh * (1.0 + widthBoost)
          pL[frame] = Float(applySoftLimiter((mid + newSide) * virtComp))
          pR[frame] = Float(applySoftLimiter((mid - newSide) * virtComp))
        }
      }
    } else {
      guard let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
      for frame in 0..<frameCount {
        let base = frame * channelCount
        if channelCount >= 2 {
          var l = Double(ptr[base])
          var r = Double(ptr[base + 1])

          if runEq {
            for stage in 0..<5 {
              let c = coeffs[stage]
              if !c.isIdentity {
                l = states[stage * channelCount].process(l, coeffs: c)
                r = states[stage * channelCount + 1].process(r, coeffs: c)
              }
            }
          }
          if runBass {
            let c = coeffs[5]
            if !c.isIdentity {
              l = states[5 * channelCount].process(l, coeffs: c)
              r = states[5 * channelCount + 1].process(r, coeffs: c)
            }
          }
          if applyVirt {
            let mid = 0.5 * (l + r)
            let side = 0.5 * (l - r)
            let sideHigh = sideHighPassState.process(side, coeffs: sideHighPassCoeffs)
            let sideLow = side - sideHigh
            let newSide = sideLow + sideHigh * (1.0 + widthBoost)
            l = (mid + newSide) * virtComp
            r = (mid - newSide) * virtComp
          }
          if loudnessLinear != 1.0 {
            l *= loudnessLinear
            r *= loudnessLinear
          }
          if !l.isFinite || !r.isFinite {
            resetState()
            ptr[base] = 0.0
            ptr[base + 1] = 0.0
          } else {
            ptr[base] = Float(applySoftLimiter(l))
            ptr[base + 1] = Float(applySoftLimiter(r))
          }
        }

        let startCh = channelCount >= 2 ? 2 : 0
        for ch in startCh..<channelCount {
          var x = Double(ptr[base + ch])
          if runEq {
            for stage in 0..<5 {
              let c = coeffs[stage]
              if !c.isIdentity {
                x = states[stage * channelCount + ch].process(x, coeffs: c)
              }
            }
          }
          if runBass {
            let c = coeffs[5]
            if !c.isIdentity {
              x = states[5 * channelCount + ch].process(x, coeffs: c)
            }
          }
          if loudnessLinear != 1.0 {
            x *= loudnessLinear
          }
          if !x.isFinite {
            resetState()
            ptr[base + ch] = 0.0
          } else {
            ptr[base + ch] = Float(applySoftLimiter(x))
          }
        }
      }
    }
  }
}

private final class WetarAudioTapContext {
  let effects: WetarMacAudioEffects
  var processor: WetarAudioDSPProcessor?

  init(effects: WetarMacAudioEffects) {
    self.effects = effects
  }
}

private let wetarTapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
  tapStorageOut.pointee = clientInfo
}

private let wetarTapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
  let storage = MTAudioProcessingTapGetStorage(tap)
  Unmanaged<WetarAudioTapContext>.fromOpaque(storage).release()
}

private let wetarTapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, processingFormat in
  let ctx = Unmanaged<WetarAudioTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
  let asbd = processingFormat.pointee
  let isFloat32PCM =
    asbd.mFormatID == kAudioFormatLinearPCM &&
    (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
    asbd.mBitsPerChannel == 32 &&
    asbd.mSampleRate > 0 &&
    asbd.mChannelsPerFrame > 0
  if isFloat32PCM {
    let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
    ctx.processor = WetarAudioDSPProcessor(
      sampleRate: asbd.mSampleRate,
      channelCount: Int(asbd.mChannelsPerFrame),
      isNonInterleaved: isNonInterleaved
    )
  } else {
    ctx.processor = nil
  }
}

private let wetarTapUnprepare: MTAudioProcessingTapUnprepareCallback = { tap in
  let ctx = Unmanaged<WetarAudioTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
  ctx.processor?.resetState()
}

private let wetarTapProcess: MTAudioProcessingTapProcessCallback = {
  tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
  var sourceFlags: MTAudioProcessingTapFlags = 0
  let status = MTAudioProcessingTapGetSourceAudio(
    tap,
    numberFrames,
    bufferListInOut,
    &sourceFlags,
    nil,
    numberFramesOut
  )
  flagsOut.pointee = sourceFlags
  guard status == noErr else { return }

  let frames = Int(numberFramesOut.pointee)
  guard frames > 0 else { return }

  let ctx = Unmanaged<WetarAudioTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
  guard let processor = ctx.processor else { return }

  if (sourceFlags & kMTAudioProcessingTapFlag_StartOfStream) != 0 {
    processor.resetState()
  }

  let snapshot = ctx.effects.currentSnapshot()
  processor.process(bufferList: bufferListInOut, frameCount: frames, snapshot: snapshot)
}

private var wetarTapSentinelKey: UInt8 = 0

/// Manages macOS real-time audio effects and attaches MTAudioProcessingTap to AVQueuePlayer items.
final class WetarMacAudioEffects {
  static let shared = WetarMacAudioEffects()

  private static var hookInstalled = false

  private let lock: UnsafeMutablePointer<os_unfair_lock_s>
  private var snapshot = WetarAudioEffectsSnapshot()

  init() {
    lock = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
    lock.initialize(to: os_unfair_lock_s())
  }

  deinit {
    lock.deinitialize(count: 1)
    lock.deallocate()
  }

  func currentSnapshot() -> WetarAudioEffectsSnapshot {
    os_unfair_lock_lock(lock)
    let copy = snapshot
    os_unfair_lock_unlock(lock)
    return copy
  }

  func setEqualizerEnabled(_ enabled: Bool) {
    os_unfair_lock_lock(lock)
    snapshot.eqEnabled = enabled
    snapshot.version &+= 1
    os_unfair_lock_unlock(lock)
  }

  func setBandGain(index: Int, gainDb: Double) {
    guard (0..<5).contains(index) else { return }
    let clamped = min(max(gainDb, -15.0), 15.0)
    os_unfair_lock_lock(lock)
    switch index {
    case 0: snapshot.bandGainsDb.0 = clamped
    case 1: snapshot.bandGainsDb.1 = clamped
    case 2: snapshot.bandGainsDb.2 = clamped
    case 3: snapshot.bandGainsDb.3 = clamped
    case 4: snapshot.bandGainsDb.4 = clamped
    default: break
    }
    snapshot.version &+= 1
    os_unfair_lock_unlock(lock)
  }

  func setBassBoost(enabled: Bool, strength: Int) {
    let clamped = min(max(strength, 0), 1000)
    os_unfair_lock_lock(lock)
    snapshot.bassBoostEnabled = enabled
    snapshot.bassBoostStrength = clamped
    snapshot.version &+= 1
    os_unfair_lock_unlock(lock)
  }

  func setVirtualizer(enabled: Bool, strength: Int) {
    let clamped = min(max(strength, 0), 1000)
    os_unfair_lock_lock(lock)
    snapshot.virtualizerEnabled = enabled
    snapshot.virtualizerStrength = clamped
    snapshot.version &+= 1
    os_unfair_lock_unlock(lock)
  }

  func setLoudnessGain(enabled: Bool, gainDb: Double) {
    let clamped = min(max(gainDb, 0.0), 12.0)
    os_unfair_lock_lock(lock)
    snapshot.loudnessEnabled = enabled
    snapshot.loudnessGainDb = clamped
    snapshot.version &+= 1
    os_unfair_lock_unlock(lock)
  }

  func installPlayerHookIfNeeded() {
    guard !Self.hookInstalled else { return }
    Self.hookInstalled = true
    let originalSelector = #selector(AVQueuePlayer.insert(_:after:))
    let swizzledSelector = #selector(AVQueuePlayer.wetar_insertItem(_:after:))
    guard
      let originalMethod = class_getInstanceMethod(AVQueuePlayer.self, originalSelector),
      let swizzledMethod = class_getInstanceMethod(AVQueuePlayer.self, swizzledSelector)
    else {
      return
    }
    method_exchangeImplementations(originalMethod, swizzledMethod)
  }

  func attachTapIfNeeded(to item: AVPlayerItem) {
    if item.audioMix != nil { return }
    if objc_getAssociatedObject(item, &wetarTapSentinelKey) != nil { return }
    objc_setAssociatedObject(item, &wetarTapSentinelKey, NSNumber(value: true), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

    if let audioTrack = item.tracks.compactMap(\.assetTrack).first(where: { $0.mediaType == .audio }) {
      applyAudioMix(to: item, audioTrack: audioTrack)
      return
    }

    if #available(macOS 13.0, *) {
      Task(priority: .userInitiated) { [weak self, weak item] in
        guard let self, let item else { return }
        guard let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
              let audioTrack = tracks.first
        else { return }
        await MainActor.run {
          self.applyAudioMix(to: item, audioTrack: audioTrack)
        }
      }
    } else {
      item.asset.loadValuesAsynchronously(forKeys: ["tracks"]) { [weak self, weak item] in
        DispatchQueue.main.async {
          guard let self, let item else { return }
          guard let audioTrack = item.asset.tracks(withMediaType: .audio).first else { return }
          self.applyAudioMix(to: item, audioTrack: audioTrack)
        }
      }
    }
  }

  func createAudioProcessingTap() -> MTAudioProcessingTap? {
    let context = WetarAudioTapContext(effects: self)
    let retainedPtr = Unmanaged.passRetained(context).toOpaque()
    var callbacks = MTAudioProcessingTapCallbacks(
      version: kMTAudioProcessingTapCallbacksVersion_0,
      clientInfo: retainedPtr,
      init: wetarTapInit,
      finalize: wetarTapFinalize,
      prepare: wetarTapPrepare,
      unprepare: wetarTapUnprepare,
      process: wetarTapProcess
    )
    var tapOut: MTAudioProcessingTap?
    let status = MTAudioProcessingTapCreate(
      kCFAllocatorDefault,
      &callbacks,
      kMTAudioProcessingTapCreationFlag_PostEffects,
      &tapOut
    )
    if status != noErr {
      Unmanaged<WetarAudioTapContext>.fromOpaque(retainedPtr).release()
      return nil
    }
    return tapOut
  }

  private func applyAudioMix(to item: AVPlayerItem, audioTrack: AVAssetTrack) {
    guard item.audioMix == nil else { return }
    guard let tap = createAudioProcessingTap() else { return }
    let params = AVMutableAudioMixInputParameters(track: audioTrack)
    params.audioTapProcessor = tap
    let mix = AVMutableAudioMix()
    mix.inputParameters = [params]
    item.audioMix = mix
  }
}

private extension AVQueuePlayer {
  @objc func wetar_insertItem(_ item: AVPlayerItem, after afterItem: AVPlayerItem?) {
    WetarMacAudioEffects.shared.attachTapIfNeeded(to: item)
    wetar_insertItem(item, after: afterItem)
  }
}

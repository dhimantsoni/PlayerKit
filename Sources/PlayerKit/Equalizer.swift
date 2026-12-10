//
//  Equalizer.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/11/26.
//

import AVFoundation
import MediaToolbox
import os

/// A 10-band graphic equalizer with a preamp. Bands are peaking filters at
/// `Equalizer.frequencies`; gains are in decibels, -12…+12.
public struct Equalizer: Equatable, Sendable, Codable {
    public static let frequencies: [Float] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    public static let range: ClosedRange<Float> = -12...12

    public var isOn: Bool
    /// One gain per band, in dB.
    public var gains: [Float]
    /// Applied before the bands, in dB; lower it when boosted bands distort.
    public var preamp: Float

    public init(isOn: Bool = false, gains: [Float] = Array(repeating: 0, count: 10), preamp: Float = 0) {
        self.isOn = isOn
        self.gains = gains.count == 10 ? gains : Array(repeating: 0, count: 10)
        self.preamp = preamp
    }

    /// True when it would change the sound.
    var isActive: Bool { isOn && (preamp != 0 || gains.contains { $0 != 0 }) }
}

/// The settings every song's audio tap reads. Shared across items and players, so a
/// change applies at once, crossfades included.
final class EqualizerSettings: @unchecked Sendable {
    private struct Snapshot { var eq = Equalizer(); var version = 0 }
    private let lock = OSAllocatedUnfairLock(initialState: Snapshot())

    func set(_ eq: Equalizer) {
        lock.withLock { $0.eq = eq; $0.version += 1 }
    }

    func read() -> (Equalizer, Int) {
        lock.withLock { ($0.eq, $0.version) }
    }

    /// An audio mix that runs the equalizer on `track`'s audio.
    func audioMix(for track: AVAssetTrack) -> AVAudioMix? {
        let context = TapContext(settings: self)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(context).toOpaque()),
            init: tapInit, finalize: tapFinalize, prepare: tapPrepare, unprepare: nil, process: tapProcess)
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr,
              let tap else {
            Unmanaged.passUnretained(context).release()
            return nil
        }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }
}

/// One song's filter state. Touched only on the audio thread, after `prepare`.
final class TapContext {
    let settings: EqualizerSettings
    var sampleRate: Float = 44100
    var isFloat = false
    var isInterleaved = false
    var channels = 2
    var version = -1
    var active = false
    var preampGain: Float = 1
    /// Per band: b0, b1, b2, a1, a2 (normalized by a0).
    var coefficients: [(Float, Float, Float, Float, Float)] = []
    /// Per channel, per band: x1, x2, y1, y2.
    var state: [[(Float, Float, Float, Float)]] = []

    init(settings: EqualizerSettings) { self.settings = settings }

    func refreshIfChanged() {
        let (eq, v) = settings.read()
        guard v != version else { return }
        version = v
        active = eq.isActive
        preampGain = powf(10, eq.preamp / 20)
        let q: Float = 1.41
        coefficients = zip(Equalizer.frequencies, eq.gains).map { f, g in
            // RBJ audio EQ cookbook: peaking filter.
            let freq = min(f, sampleRate * 0.45)
            let a = powf(10, g / 40)
            let w0 = 2 * Float.pi * freq / sampleRate
            let alpha = sinf(w0) / (2 * q), c = cosf(w0)
            let a0 = 1 + alpha / a
            return ((1 + alpha * a) / a0, (-2 * c) / a0, (1 - alpha * a) / a0, (-2 * c) / a0, (1 - alpha / a) / a0)
        }
        if state.count != channels || state.first?.count != coefficients.count {
            state = Array(repeating: Array(repeating: (0, 0, 0, 0), count: coefficients.count), count: channels)
        }
    }

    /// Filters `count` samples starting at `samples`, `stride` apart, for one channel.
    func process(_ samples: UnsafeMutablePointer<Float>, count: Int, stride: Int, channel: Int) {
        guard channel < state.count else { return }
        var s = state[channel]
        let coeffs = coefficients
        let gain = preampGain
        for i in 0..<count {
            var x = samples[i * stride] * gain
            for b in 0..<coeffs.count {
                let (b0, b1, b2, a1, a2) = coeffs[b]
                let (x1, x2, y1, y2) = s[b]
                let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                s[b] = (x, x1, y, y1)
                x = y
            }
            samples[i * stride] = x
        }
        state[channel] = s
    }
}

private func context(_ tap: MTAudioProcessingTap) -> TapContext {
    Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
}

private let tapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, storageOut in
    storageOut.pointee = clientInfo
}

private let tapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
}

private let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, format in
    let ctx = context(tap)
    let asbd = format.pointee
    ctx.sampleRate = Float(asbd.mSampleRate)
    ctx.isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 && asbd.mBitsPerChannel == 32
    ctx.isInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    ctx.channels = Int(asbd.mChannelsPerFrame)
    ctx.version = -1
    ctx.state = []
    #if DEBUG
    print("equalizer: tap ready, \(Int(asbd.mSampleRate)) Hz, \(asbd.mChannelsPerFrame) channels, float \(ctx.isFloat)")
    #endif
}

private let tapProcess: MTAudioProcessingTapProcessCallback = { tap, frames, _, bufferList, framesOut, flagsOut in
    guard MTAudioProcessingTapGetSourceAudio(tap, frames, bufferList, flagsOut, nil, framesOut) == noErr else { return }
    let ctx = context(tap)
    guard ctx.isFloat else { return }
    ctx.refreshIfChanged()
    guard ctx.active else { return }
    let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
    let count = Int(framesOut.pointee)
    if ctx.isInterleaved {
        guard let data = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
        for ch in 0..<ctx.channels {
            ctx.process(data + ch, count: count, stride: ctx.channels, channel: ch)
        }
    } else {
        for (ch, buffer) in buffers.enumerated() {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            ctx.process(data, count: count, stride: 1, channel: ch)
        }
    }
}

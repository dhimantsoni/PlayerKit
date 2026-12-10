//
//  EqualizerTests.swift
//  PlayerKit
//
//  Created by Dhimant Soni on 12/11/26.
//

import Foundation
@testable import PlayerKit
import Testing

/// Runs a sine through the equalizer's filters and measures how loud it comes out.
private func outputLevel(_ eq: Equalizer, frequency: Float, sampleRate: Float = 44100) -> Float {
    let settings = EqualizerSettings()
    settings.set(eq)
    let ctx = TapContext(settings: settings)
    ctx.sampleRate = sampleRate
    ctx.channels = 1
    ctx.refreshIfChanged()
    let n = Int(sampleRate) // one second; measure the last half, after the filters settle
    var samples = (0..<n).map { 0.1 * sinf(2 * .pi * frequency * Float($0) / sampleRate) }
    if ctx.active {
        samples.withUnsafeMutableBufferPointer { ctx.process($0.baseAddress!, count: n, stride: 1, channel: 0) }
    }
    let tail = samples[(n / 2)...]
    return sqrtf(tail.map { $0 * $0 }.reduce(0, +) / Float(tail.count)) / (0.1 / sqrtf(2))
}

private func dB(_ ratio: Float) -> Float { 20 * log10f(ratio) }

@Test func flatEqualizerChangesNothing() {
    #expect(abs(dB(outputLevel(Equalizer(isOn: true), frequency: 1000))) < 0.1)
}

@Test func boostedBandIsLouderAtItsFrequency() {
    var gains = Array(repeating: Float(0), count: 10)
    gains[5] = 12 // 1 kHz
    let eq = Equalizer(isOn: true, gains: gains)
    #expect(abs(dB(outputLevel(eq, frequency: 1000)) - 12) < 0.5)
    #expect(abs(dB(outputLevel(eq, frequency: 125))) < 1) // three octaves away: barely touched
}

@Test func cutBandAndPreamp() {
    var gains = Array(repeating: Float(0), count: 10)
    gains[1] = -12 // 64 Hz
    #expect(abs(dB(outputLevel(Equalizer(isOn: true, gains: gains), frequency: 64)) + 12) < 0.5)
    #expect(abs(dB(outputLevel(Equalizer(isOn: true, preamp: -6), frequency: 440)) + 6) < 0.1)
}

@Test func offMeansUntouched() {
    var gains = Array(repeating: Float(0), count: 10)
    gains[5] = 12
    #expect(abs(dB(outputLevel(Equalizer(isOn: false, gains: gains), frequency: 1000))) < 0.01)
}

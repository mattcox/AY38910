//
//  AY38910.swift
//  AY38910
//
//  Created by Matt Cox on 07/12/2026.
//  Copyright © 2026 Matt Cox. All rights reserved.
//

import EmulatorKit

/// The General Instrument AY-3-8910 programmable sound generator, and its
/// AY-3-8912 and AY-3-8913 variants.
///
/// The variants are the same chip in different packages: the 8910 has both
/// I/O ports wired to pins, the 8912 only port A, and the 8913 neither. The
/// registers behave the same in all of them.
///
/// The chip has three square-wave tone channels, one noise generator shared
/// between them, and one envelope generator. This model steps each of them
/// deterministically, and gives the mixed output as one mono sample in the
/// range ±32,767. It uses whole numbers only, so it runs the same everywhere,
/// and fast on microcontrollers without a floating-point unit for doubles.
///
/// The host talks to it the way a CPU does: select a register, then read or
/// write it. Time moves on with ``advance(cycles:)``, counted in whatever
/// clock drives the chip; ``clockDivider`` turns that into the chip's own
/// master clock. On the Spectrum 128K, for example, the AY runs at half the
/// CPU clock, so the divider is 2 and the machine passes CPU cycles. Time is
/// moved on in batches, not one clock at a time, with exactly the same result.
///
public struct AY38910: Resettable, Sendable {
/// One of the chip's two general-purpose 8-bit I/O ports.
///
	public enum IOPort: Sendable {
/// Port A, register 14. Wired on the 8910 and 8912.
///
		case a

/// Port B, register 15. Wired on the 8910 only.
///
		case b
	}

/// The number of registers: three tone periods of two each, noise, mixer,
/// three volumes, the envelope period and shape, and the two I/O ports.
///
	public static let registerCount = 16

/// How many input clocks make one tick of the chip's master clock.
///
	public let clockDivider: Int

/// What the pins of port A read as while it is set to input. Nothing
/// connected reads as all ones, because of the pull-ups.
///
	public var portAInput: UInt8 = 0xFF

/// What the pins of port B read as while it is set to input.
///
	public var portBInput: UInt8 = 0xFF

// The tone generators count once every this many master clocks.
//
	private static let toneClockDivider = 8

// The noise generator counts once every this many master clocks.
//
	private static let noiseClockDivider = 16

// The envelope generator counts once every this many master clocks.
//
	private static let envelopeClockDivider = 256

/// The largest sample ``mixedSample()`` gives, in either direction.
///
	public static let maximumSample = 32_767

// What one channel adds to the mix at each of the 16 volume steps. The
// DAC is roughly logarithmic, about 3 dB a step. Each is a third of full
// scale times 0, 0.004, 0.008, 0.011, 0.016, 0.023, 0.033, 0.047, 0.067,
// 0.095, 0.135, 0.19, 0.27, 0.38, 0.54 and 0.76, so three channels at the
// loudest reach 0.76 of ``maximumSample``.
//
	private static let amplitudeTable: [Int] = [
		0, 44, 87, 120,
		175, 251, 360, 513,
		732, 1_038, 1_475, 2_075,
		2_949, 4_150, 5_898, 8_300
	]

// One square-wave tone channel.
//
	private struct Tone: Sendable {
/// Tone clocks left until the output flips.
///
		var counter = 1

/// Whether the square wave is in its high half.
///
		var outputHigh = false
	}

	private var registers: [UInt8]
	private var selectedRegister: UInt8
	private var inputDividerCounter: Int
	private var toneClockCounter: Int
	private var noiseClockCounter: Int
	private var envelopeClockCounter: Int
	private var toneA = Tone()
	private var toneB = Tone()
	private var toneC = Tone()
	private var noiseCounter: Int
	private var noiseLFSR: UInt32
	private var noiseOutputHigh: Bool
	private var envelopeCounter: Int
	private var envelopeVolume: Int
	private var envelopeDirection: Int
	private var envelopeHolding: Bool
	private var envelopeAlternatePhase: Bool

/// Creates a chip in its power-on state.
///
/// - Parameters:
///   - clockDivider: How many of the clocks passed to
///   ``advance(cycles:)`` make one tick of the chip's master clock.
///
	public init(clockDivider: Int = 1) {
		precondition(clockDivider > 0, "The AY clock divider must be at least 1")
		self.clockDivider = clockDivider
		registers = Array(repeating: 0, count: Self.registerCount)
		selectedRegister = 0
		inputDividerCounter = 0
		toneClockCounter = 0
		noiseClockCounter = 0
		envelopeClockCounter = 0
		noiseCounter = 1
		noiseLFSR = 0x1_FFFF
		noiseOutputHigh = false
		envelopeCounter = 1
		envelopeVolume = 0
		envelopeDirection = 1
		envelopeHolding = false
		envelopeAlternatePhase = false
		restartEnvelope()
	}

/// Puts the chip back in its power-on state. The clock divider and what
/// the I/O port pins read as stay as they are.
///
	public mutating func reset() {
		var fresh = Self(clockDivider: clockDivider)
		fresh.portAInput = portAInput
		fresh.portBInput = portBInput
		self = fresh
	}

/// Latches which register the next read or write goes to.
///
/// - Parameters:
///   - index: The register, 0 to 15. Higher values select nothing.
///
	public mutating func selectRegister(_ index: UInt8) {
		selectedRegister = index & 0x0F
	}

/// Writes the register latched by ``selectRegister(_:)``. Bits a register
/// doesn't have are dropped.
///
/// - Parameters:
///   - value: The value to write.
///
	public mutating func writeSelectedRegister(_ value: UInt8) {
		writeRegister(Int(selectedRegister), value: value)
	}

/// Reads the register latched by ``selectRegister(_:)``. An I/O port set to
/// input reads as its pins.
///
/// - Returns: The register's value.
///
	public func readSelectedRegister() -> UInt8 {
		readRegister(Int(selectedRegister))
	}

/// What the chip drives onto an I/O port's pins, or `nil` when the port is
/// set to input. Register 7's top two bits set each port's direction.
///
/// - Parameters:
///   - port: The port.
///
/// - Returns: The port's latch, or `nil` if it is an input.
///
	public func output(of port: IOPort) -> UInt8? {
		isOutput(port) ? registers[Self.registerIndex(of: port)] : nil
	}

/// Runs the chip for `cycles` input clocks.
///
/// - Parameters:
///   - cycles: The input clocks to run for.
///
	public mutating func advance(cycles: Int) {
		guard cycles > 0 else {
			return
		}
		let inputClocks = inputDividerCounter + cycles
		let chipClocks = inputClocks / clockDivider
		inputDividerCounter = inputClocks - (chipClocks * clockDivider)
		if chipClocks > 0 {
			runChipClocks(chipClocks)
		}
	}

/// Runs the chip for `cycles` input clocks, then mixes the three channels:
/// the same as ``advance(cycles:)`` followed by ``mixedSample()``, in one
/// call that works on the chip where it is. Called from another module,
/// ``mixedSample()`` is passed a copy of the chip, so a host that makes a
/// sample at a time, as on a microcontroller, saves a copy each sample.
///
/// - Parameters:
///   - cycles: The input clocks to run for.
///
/// - Returns: The sample, in the range ±``maximumSample``.
///
	public mutating func nextSample(advancingBy cycles: Int) -> Int {
		advance(cycles: cycles)
		return mixedSample()
	}

/// The three channels mixed together, in the range ±``maximumSample``.
///
/// - Returns: The sample.
///
	public func mixedSample() -> Int {
		let mixer = Int(registers[7])
		return channelSample(0, high: toneA.outputHigh, mixer: mixer)
			+ channelSample(1, high: toneB.outputHigh, mixer: mixer)
			+ channelSample(2, high: toneC.outputHigh, mixer: mixer)
	}
}

extension AY38910 {
// The register that holds an I/O port's latch.
//
// - Parameters:
//   - port: The port.
//
// - Returns: The register.
//
	private static func registerIndex(of port: IOPort) -> Int {
		switch port {
			case .a:
				return 14
			case .b:
				return 15
		}
	}

// Whether register 7 sets an I/O port to output.
//
// - Parameters:
//   - port: The port.
//
// - Returns: Whether it is an output.
//
	private func isOutput(_ port: IOPort) -> Bool {
		let mixer = registers[7]
		switch port {
			case .a:
				return (mixer & 0x40) != 0
			case .b:
				return (mixer & 0x80) != 0
		}
	}

// Writes a register, keeping only the bits it has. Writing the envelope
// shape restarts the envelope.
//
// - Parameters:
//   - index: The register.
//   - value: The value to write.
//
	private mutating func writeRegister(_ index: Int, value: UInt8) {
		switch index {
			case 0, 2, 4:
				registers[index] = value
			case 1, 3, 5:
				registers[index] = value & 0x0F
			case 6:
				registers[index] = value & 0x1F
			case 7:
				registers[index] = value
			case 8, 9, 10:
				registers[index] = value & 0x1F
			case 11, 12:
				registers[index] = value
			case 13:
				registers[index] = value & 0x0F
				restartEnvelope()
			case 14, 15:
				// The port latch keeps its value whichever way the port is set,
				// and drives the pins once the port is switched to output.
				//
				registers[index] = value
			default:
				break
		}
	}

// Reads a register. Bits it doesn't have read as 0, and an I/O port set to
// input reads as its pins.
//
// - Parameters:
//   - index: The register.
//
// - Returns: The register's value.
//
	private func readRegister(_ index: Int) -> UInt8 {
		switch index {
			case 1, 3, 5:
				return registers[index] & 0x0F
			case 6:
				return registers[index] & 0x1F
			case 8, 9, 10:
				return registers[index] & 0x1F
			case 13:
				return registers[index] & 0x0F
			case 14:
				return isOutput(.a) ? registers[index] : portAInput
			case 15:
				return isOutput(.b) ? registers[index] : portBInput
			default:
				return registers[index]
		}
	}
}

extension AY38910 {
// Runs every generator for `chipClocks` master clocks at once.
//
// Each generator's prescaler is worked out for the whole batch, then its
// counter is run down by that many ticks with ``countDown(_:ticks:period:)``.
// Registers can't change during a batch, so this ends in exactly the
// state stepping one clock at a time would.
//
// - Parameters:
//   - chipClocks: The master clocks to run for.
//
	private mutating func runChipClocks(_ chipClocks: Int) {
		let toneClocks = toneClockCounter + chipClocks
		toneClockCounter = toneClocks % Self.toneClockDivider
		let toneTicks = toneClocks / Self.toneClockDivider
		if toneTicks > 0 {
			runTone(&toneA, ticks: toneTicks, period: tonePeriod(channel: 0))
			runTone(&toneB, ticks: toneTicks, period: tonePeriod(channel: 1))
			runTone(&toneC, ticks: toneTicks, period: tonePeriod(channel: 2))
		}

		let noiseClocks = noiseClockCounter + chipClocks
		noiseClockCounter = noiseClocks % Self.noiseClockDivider
		let noiseTicks = noiseClocks / Self.noiseClockDivider
		if noiseTicks > 0 {
			let period = max(1, Int(registers[6] & 0x1F))
			for _ in 0..<Self.countDown(&noiseCounter, ticks: noiseTicks, period: period) {
				stepNoiseShiftRegister()
			}
		}

		let envelopeClocks = envelopeClockCounter + chipClocks
		envelopeClockCounter = envelopeClocks % Self.envelopeClockDivider
		let envelopeTicks = envelopeClocks / Self.envelopeClockDivider
		if envelopeTicks > 0 {
			let steps = Self.countDown(&envelopeCounter, ticks: envelopeTicks, period: envelopePeriod())
			for _ in 0..<steps where !envelopeHolding {
				stepEnvelope()
			}
		}
	}

// Runs a counter that counts down once a tick and, on reaching zero,
// reloads with `period`, for `ticks` ticks. Returns how many times it
// reached zero.
//
// The counter is at least 1, but can be above `period` if the period was
// lowered since it last reloaded: the old count runs out first.
//
// - Parameters:
//   - counter: The counter, left where it ends up.
//   - ticks: The ticks to run for.
//   - period: What the counter reloads with.
//
// - Returns: The times it reached zero.
//
	private static func countDown(_ counter: inout Int, ticks: Int, period: Int) -> Int {
		if ticks < counter {
			counter -= ticks
			return 0
		}
		let afterFirstReload = ticks - counter
		counter = period - (afterFirstReload % period)
		return 1 + (afterFirstReload / period)
	}

// Runs a tone channel for `ticks` tone clocks, flipping its output each
// time its counter runs out.
//
// - Parameters:
//   - tone: The channel's tone generator.
//   - ticks: The tone clocks to run for.
//   - period: The channel's period.
//
	private func runTone(_ tone: inout Tone, ticks: Int, period: Int) {
		let flips = Self.countDown(&tone.counter, ticks: ticks, period: period)
		if flips & 1 != 0 {
			tone.outputHigh.toggle()
		}
	}

// Steps the noise generator once.
//
	private mutating func stepNoiseShiftRegister() {
		// A 17-bit LFSR, tapped at bits 0 and 3.
		//
		let bit0 = noiseLFSR & 0x0001
		let bit3 = (noiseLFSR >> 3) & 0x0001
		let feedback = bit0 ^ bit3
		noiseLFSR = (noiseLFSR >> 1) | (feedback << 16)
		noiseOutputHigh = (noiseLFSR & 0x0001) != 0
	}

// Moves the envelope one step along its ramp.
//
	private mutating func stepEnvelope() {
		envelopeVolume += envelopeDirection
		if (0...15).contains(envelopeVolume) {
			return
		}

		// The ramp has run off one end: register 13's shape bits say what
		// happens next.
		//
		let shape = registers[13] & 0x0F
		let continueBit = (shape & 0b1000) != 0
		let alternateBit = (shape & 0b0010) != 0
		let holdBit = (shape & 0b0001) != 0

		if !continueBit {
			envelopeVolume = 0
			envelopeHolding = true
			return
		}

		if alternateBit {
			envelopeAlternatePhase.toggle()
			envelopeDirection = -envelopeDirection
		}

		if holdBit {
			envelopeHolding = true
			envelopeVolume = envelopeDirection > 0 ? 15 : 0
		}
		else {
			envelopeVolume = envelopeDirection > 0 ? 0 : 15
		}
	}

// Starts the envelope again from the beginning of the shape in register 13.
//
	private mutating func restartEnvelope() {
		let shape = registers[13] & 0x0F
		let attack = (shape & 0b0100) != 0
		envelopeDirection = attack ? 1 : -1
		envelopeVolume = attack ? 0 : 15
		envelopeHolding = false
		envelopeAlternatePhase = false
		envelopeCounter = envelopePeriod()
	}

// A tone channel's 12-bit period, from its two registers. 0 counts as 1.
//
// - Parameters:
//   - channel: The channel, 0 to 2.
//
// - Returns: The period.
//
	private func tonePeriod(channel: Int) -> Int {
		let low = Int(registers[channel * 2])
		let high = Int(registers[(channel * 2) + 1] & 0x0F)
		return max(1, (high << 8) | low)
	}

// The envelope's 16-bit period, from registers 11 and 12. 0 counts as 1.
//
// - Returns: The period.
//
	private func envelopePeriod() -> Int {
		let low = Int(registers[11])
		let high = Int(registers[12])
		return max(1, (high << 8) | low)
	}

// One channel's part of the mix: its volume, positive while the signal
// is high and negative while it's low, so the mix has no large DC offset.
//
// - Parameters:
//   - channel: The channel, 0 to 2.
//   - toneHigh: Whether the channel's tone is high.
//   - mixer: Register 7.
//
// - Returns: The channel's part of the mix.
//
// Always inlined: as a call, the chip would be copied to pass it.
//
	@inline(__always)
	private func channelSample(_ channel: Int, high toneHigh: Bool, mixer: Int) -> Int {
		let toneDisabled = ((mixer >> channel) & 0x01) != 0
		let noiseDisabled = ((mixer >> (channel + 3)) & 0x01) != 0
		let signalHigh = (toneDisabled || toneHigh) && (noiseDisabled || noiseOutputHigh)

		let volumeRegister = registers[8 + channel]
		let volume = (volumeRegister & 0x10) != 0 ? envelopeVolume : Int(volumeRegister & 0x0F)
		let amplitude = Self.amplitudeTable[volume]
		return signalHigh ? amplitude : -amplitude
	}
}

extension AY38910 {
/// Everything needed to put a chip back exactly as it was. The field names
/// match the snapshots ZXSwift saved before the chip moved here, so old
/// saved states still decode.
///
	public struct Snapshot: Sendable, Equatable {
/// The 16 registers.
///
		public let registers: [UInt8]

/// The register latched for the next read or write.
///
		public let selectedRegister: UInt8

/// Input clocks counted towards the next master clock.
///
		public let cpuDividerCounter: Int

/// Master clocks counted towards the next tone clock.
///
		public let toneClockCounter: Int

/// Master clocks counted towards the next noise clock.
///
		public let noiseClockCounter: Int

/// Master clocks counted towards the next envelope clock.
///
		public let envelopeClockCounter: Int

/// Each tone channel's clocks left until its output flips.
///
		public let toneCounters: [Int]

/// Whether each tone channel's output is high.
///
		public let toneOutputs: [Bool]

/// Noise clocks left until the shift register steps.
///
		public let noiseCounter: Int

/// The noise generator's 17-bit shift register.
///
		public let noiseLFSR: UInt32

/// Whether the noise output is high.
///
		public let noiseOutputHigh: Bool

/// Envelope clocks left until the envelope steps.
///
		public let envelopeCounter: Int

/// The envelope's volume, 0 to 15.
///
		public let envelopeVolume: Int

/// Which way the envelope ramps: 1 up, -1 down.
///
		public let envelopeDirection: Int

/// Whether the envelope has stopped at the end of its ramp.
///
		public let envelopeHolding: Bool

/// Whether an alternating envelope is on its reversed ramp.
///
		public let envelopeAlternatePhase: Bool
	}

/// Captures the chip's complete state.
///
/// - Returns: A snapshot that ``restore(snapshot:)`` puts back exactly.
///
	public func makeSnapshot() -> Snapshot {
		Snapshot(
			registers: registers,
			selectedRegister: selectedRegister,
			cpuDividerCounter: inputDividerCounter,
			toneClockCounter: toneClockCounter,
			noiseClockCounter: noiseClockCounter,
			envelopeClockCounter: envelopeClockCounter,
			toneCounters: [toneA.counter, toneB.counter, toneC.counter],
			toneOutputs: [toneA.outputHigh, toneB.outputHigh, toneC.outputHigh],
			noiseCounter: noiseCounter,
			noiseLFSR: noiseLFSR,
			noiseOutputHigh: noiseOutputHigh,
			envelopeCounter: envelopeCounter,
			envelopeVolume: envelopeVolume,
			envelopeDirection: envelopeDirection,
			envelopeHolding: envelopeHolding,
			envelopeAlternatePhase: envelopeAlternatePhase
		)
	}

/// Restores a snapshot. One that is malformed resets the chip instead, and
/// out-of-range counters are clamped, so a restored chip is always valid.
///
/// - Parameters:
///   - snapshot: A snapshot from ``makeSnapshot()``.
///
	public mutating func restore(snapshot: Snapshot) {
		guard snapshot.registers.count == Self.registerCount,
			snapshot.toneCounters.count == 3,
			snapshot.toneOutputs.count == 3
		else {
			reset()
			return
		}

		registers = snapshot.registers
		selectedRegister = snapshot.selectedRegister & 0x0F
		inputDividerCounter = max(0, snapshot.cpuDividerCounter % clockDivider)
		toneClockCounter = max(0, snapshot.toneClockCounter % Self.toneClockDivider)
		noiseClockCounter = max(0, snapshot.noiseClockCounter % Self.noiseClockDivider)
		envelopeClockCounter = max(0, snapshot.envelopeClockCounter % Self.envelopeClockDivider)
		toneA = Tone(counter: max(1, snapshot.toneCounters[0]), outputHigh: snapshot.toneOutputs[0])
		toneB = Tone(counter: max(1, snapshot.toneCounters[1]), outputHigh: snapshot.toneOutputs[1])
		toneC = Tone(counter: max(1, snapshot.toneCounters[2]), outputHigh: snapshot.toneOutputs[2])
		noiseCounter = max(1, snapshot.noiseCounter)
		noiseLFSR = snapshot.noiseLFSR == 0 ? 0x1_FFFF : snapshot.noiseLFSR
		noiseOutputHigh = snapshot.noiseOutputHigh
		envelopeCounter = max(1, snapshot.envelopeCounter)
		envelopeVolume = max(0, min(15, snapshot.envelopeVolume))
		envelopeDirection = snapshot.envelopeDirection >= 0 ? 1 : -1
		envelopeHolding = snapshot.envelopeHolding
		envelopeAlternatePhase = snapshot.envelopeAlternatePhase
	}
}

#if !hasFeature(Embedded)
// Codable isn't available in Embedded Swift, so only desktop builds can save
// snapshots to disk.
//
extension AY38910.Snapshot: Codable {
}
#endif

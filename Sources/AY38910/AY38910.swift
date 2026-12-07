//
//  AY38910.swift
//  AY38910
//
//  Copyright © 2026 Matt Cox. All rights reserved.
//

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
/// range -1...1.
///
/// The host talks to it the way a CPU does: select a register, then read or
/// write it. Time moves on with ``advance(cycles:)``, counted in whatever
/// clock drives the chip; ``clockDivider`` turns that into the chip's own
/// master clock. On the Spectrum 128K, for example, the AY runs at half the
/// CPU clock, so the divider is 2 and the machine passes CPU cycles.
public struct AY38910: Sendable {
	/// One of the chip's two general-purpose 8-bit I/O ports.
	public enum IOPort: Sendable {
		/// Port A, register 14. Wired on the 8910 and 8912.
		case a

		/// Port B, register 15. Wired on the 8910 only.
		case b
	}

	public static let registerCount = 16

	/// How many input clocks make one tick of the chip's master clock.
	public let clockDivider: Int

	/// What the pins of port A read as while it is set to input. Nothing
	/// connected reads as all ones, because of the pull-ups.
	public var portAInput: UInt8 = 0xFF

	/// What the pins of port B read as while it is set to input.
	public var portBInput: UInt8 = 0xFF

	/// The tone generators count once every this many master clocks.
	private static let toneClockDivider = 8

	/// The noise generator counts once every this many master clocks.
	private static let noiseClockDivider = 16

	/// The envelope generator counts once every this many master clocks.
	private static let envelopeClockDivider = 256

	/// The output level of each of the 16 volume steps. The DAC is roughly
	/// logarithmic, about 3 dB a step.
	private static let amplitudeTable: [Double] = [
		0.0000, 0.0040, 0.0080, 0.0110,
		0.0160, 0.0230, 0.0330, 0.0470,
		0.0670, 0.0950, 0.1350, 0.1900,
		0.2700, 0.3800, 0.5400, 0.7600
	]

	private var registers: [UInt8]
	private var selectedRegister: UInt8
	private var inputDividerCounter: Int
	private var toneClockCounter: Int
	private var noiseClockCounter: Int
	private var envelopeClockCounter: Int
	private var toneCounters: [Int]
	private var toneOutputs: [Bool]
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
	/// - Parameter clockDivider: How many of the clocks passed to
	///   ``advance(cycles:)`` make one tick of the chip's master clock.
	public init(clockDivider: Int = 1) {
		precondition(clockDivider > 0, "The AY clock divider must be at least 1")
		self.clockDivider = clockDivider
		registers = Array(repeating: 0, count: Self.registerCount)
		selectedRegister = 0
		inputDividerCounter = 0
		toneClockCounter = 0
		noiseClockCounter = 0
		envelopeClockCounter = 0
		toneCounters = [1, 1, 1]
		toneOutputs = [false, false, false]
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
	public mutating func reset() {
		var fresh = Self(clockDivider: clockDivider)
		fresh.portAInput = portAInput
		fresh.portBInput = portBInput
		self = fresh
	}

	// MARK: - Register access

	/// Latches which register the next read or write goes to.
	public mutating func selectRegister(_ index: UInt8) {
		selectedRegister = index & 0x0F
	}

	public mutating func writeSelectedRegister(_ value: UInt8) {
		writeRegister(Int(selectedRegister), value: value)
	}

	public func readSelectedRegister() -> UInt8 {
		readRegister(Int(selectedRegister))
	}

	/// What the chip drives onto an I/O port's pins, or `nil` when the port is
	/// set to input. Register 7's top two bits set each port's direction.
	public func output(of port: IOPort) -> UInt8? {
		isOutput(port) ? registers[Self.registerIndex(of: port)] : nil
	}

	// MARK: - Time

	/// Runs the chip for `cycles` input clocks.
	public mutating func advance(cycles: Int) {
		guard cycles > 0 else {
			return
		}
		let inputClocks = inputDividerCounter + cycles
		let chipClocks = inputClocks / clockDivider
		inputDividerCounter = inputClocks - (chipClocks * clockDivider)
		for _ in 0..<chipClocks {
			stepChipClock()
		}
	}

	/// The three channels mixed together, in the range -1...1.
	public func mixedSample() -> Double {
		let channelA = channelSample(channel: 0)
		let channelB = channelSample(channel: 1)
		let channelC = channelSample(channel: 2)
		return max(-1.0, min(1.0, (channelA + channelB + channelC) / 3.0))
	}
}

// MARK: - Registers

extension AY38910 {
	private static func registerIndex(of port: IOPort) -> Int {
		switch port {
			case .a:
				return 14
			case .b:
				return 15
		}
	}

	private func isOutput(_ port: IOPort) -> Bool {
		let mixer = registers[7]
		switch port {
			case .a:
				return (mixer & 0x40) != 0
			case .b:
				return (mixer & 0x80) != 0
		}
	}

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
				registers[index] = value
			default:
				break
		}
	}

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

// MARK: - Generators

extension AY38910 {
	private mutating func stepChipClock() {
		toneClockCounter += 1
		if toneClockCounter >= Self.toneClockDivider {
			toneClockCounter -= Self.toneClockDivider
			stepTone(channel: 0)
			stepTone(channel: 1)
			stepTone(channel: 2)
		}

		noiseClockCounter += 1
		if noiseClockCounter >= Self.noiseClockDivider {
			noiseClockCounter -= Self.noiseClockDivider
			stepNoise()
		}

		envelopeClockCounter += 1
		if envelopeClockCounter >= Self.envelopeClockDivider {
			envelopeClockCounter -= Self.envelopeClockDivider
			stepEnvelope()
		}
	}

	private mutating func stepTone(channel: Int) {
		let period = tonePeriod(channel: channel)
		toneCounters[channel] -= 1
		if toneCounters[channel] <= 0 {
			toneCounters[channel] = period
			toneOutputs[channel].toggle()
		}
	}

	private mutating func stepNoise() {
		let period = max(1, Int(registers[6] & 0x1F))
		noiseCounter -= 1
		if noiseCounter > 0 {
			return
		}
		noiseCounter = period

		// A 17-bit LFSR, tapped at bits 0 and 3.
		let bit0 = noiseLFSR & 0x0001
		let bit3 = (noiseLFSR >> 3) & 0x0001
		let feedback = bit0 ^ bit3
		noiseLFSR = (noiseLFSR >> 1) | (feedback << 16)
		noiseOutputHigh = (noiseLFSR & 0x0001) != 0
	}

	private mutating func stepEnvelope() {
		let period = envelopePeriod()
		envelopeCounter -= 1
		if envelopeCounter > 0 {
			return
		}
		envelopeCounter = period

		guard !envelopeHolding else {
			return
		}

		envelopeVolume += envelopeDirection
		if (0...15).contains(envelopeVolume) {
			return
		}

		// The ramp has run off one end: register 13's shape bits say what
		// happens next.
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

	private mutating func restartEnvelope() {
		let shape = registers[13] & 0x0F
		let attack = (shape & 0b0100) != 0
		envelopeDirection = attack ? 1 : -1
		envelopeVolume = attack ? 0 : 15
		envelopeHolding = false
		envelopeAlternatePhase = false
		envelopeCounter = envelopePeriod()
	}

	private func tonePeriod(channel: Int) -> Int {
		let low = Int(registers[channel * 2])
		let high = Int(registers[(channel * 2) + 1] & 0x0F)
		return max(1, (high << 8) | low)
	}

	private func envelopePeriod() -> Int {
		let low = Int(registers[11])
		let high = Int(registers[12])
		return max(1, (high << 8) | low)
	}

	private func channelSample(channel: Int) -> Double {
		let mixer = registers[7]
		let toneDisabled = ((mixer >> channel) & 0x01) != 0
		let noiseDisabled = ((mixer >> (channel + 3)) & 0x01) != 0

		let toneGate = toneDisabled || toneOutputs[channel]
		let noiseGate = noiseDisabled || noiseOutputHigh
		let signalHigh = toneGate && noiseGate

		let volumeRegister = registers[8 + channel]
		let useEnvelope = (volumeRegister & 0x10) != 0
		let volumeIndex = max(0, min(15, useEnvelope ? envelopeVolume : Int(volumeRegister & 0x0F)))
		let amplitude = Self.amplitudeTable[volumeIndex]

		// A centred waveform, so the mixed output carries no large DC offset.
		return signalHigh ? amplitude : -amplitude
	}
}

// MARK: - Snapshots

extension AY38910 {
	/// Everything needed to put a chip back exactly as it was. The field names
	/// match the snapshots ZXSwift saved before the chip moved here, so old
	/// saved states still decode.
	public struct Snapshot: Sendable, Equatable {
		public let registers: [UInt8]
		public let selectedRegister: UInt8
		public let cpuDividerCounter: Int
		public let toneClockCounter: Int
		public let noiseClockCounter: Int
		public let envelopeClockCounter: Int
		public let toneCounters: [Int]
		public let toneOutputs: [Bool]
		public let noiseCounter: Int
		public let noiseLFSR: UInt32
		public let noiseOutputHigh: Bool
		public let envelopeCounter: Int
		public let envelopeVolume: Int
		public let envelopeDirection: Int
		public let envelopeHolding: Bool
		public let envelopeAlternatePhase: Bool
	}

	public func makeSnapshot() -> Snapshot {
		Snapshot(
			registers: registers,
			selectedRegister: selectedRegister,
			cpuDividerCounter: inputDividerCounter,
			toneClockCounter: toneClockCounter,
			noiseClockCounter: noiseClockCounter,
			envelopeClockCounter: envelopeClockCounter,
			toneCounters: toneCounters,
			toneOutputs: toneOutputs,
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
		toneCounters = snapshot.toneCounters.map { max(1, $0) }
		toneOutputs = snapshot.toneOutputs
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
extension AY38910.Snapshot: Codable {
}
#endif

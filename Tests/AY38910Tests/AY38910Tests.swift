//
//  AY38910Tests.swift
//  AY38910Tests
//
//  Created by Matt Cox on 07/12/2026.
//  Copyright © 2026 Matt Cox. All rights reserved.
//

import XCTest
import AY38910

final class AY38910Tests: XCTestCase {
	func testToneGeneratorUsesEightCyclePrescaler() {
		var ay = AY38910(clockDivider: 2)
		configureToneAOnly(period: 1, volume: 0x0F, ay: &ay)

		var toggles = 0
		var previousHigh = ay.mixedSample() > 0
		for _ in 0..<64 {
			ay.advance(cycles: 2) // one AY master clock
			let high = ay.mixedSample() > 0
			if high != previousHigh {
				toggles += 1
				previousHigh = high
			}
		}

		XCTAssertEqual(toggles, 8)
	}

	func testNoiseGeneratorUsesSixteenCyclePrescaler() {
		var ay = AY38910(clockDivider: 2)
		configureNoiseAOnly(period: 1, volume: 0x0F, ay: &ay)

		let initial = ay.mixedSample()
		for _ in 0..<15 {
			ay.advance(cycles: 2)
		}
		let beforeTransition = ay.mixedSample()
		ay.advance(cycles: 2)
		let afterTransition = ay.mixedSample()

		XCTAssertEqual(beforeTransition, initial)
		XCTAssertLessThan(initial, 0)
		XCTAssertLessThan(beforeTransition, 0)
		XCTAssertGreaterThan(afterTransition, 0)
	}

	func testEnvelopeUses256CyclePrescaler() {
		var ay = AY38910(clockDivider: 2)
		configureEnvelopeAOnly(shape: 0x0C, period: 1, ay: &ay)

		let initial = ay.mixedSample()
		for _ in 0..<255 {
			ay.advance(cycles: 2)
		}
		let beforeStep = ay.mixedSample()
		ay.advance(cycles: 2)
		let afterStep = ay.mixedSample()

		XCTAssertEqual(beforeStep, initial)
		XCTAssertGreaterThan(afterStep, beforeStep)
	}

	func testAdvanceInOneCallMatchesAdvanceOneCycleAtATime() {
		var bulk = AY38910(clockDivider: 2)
		var stepped = AY38910(clockDivider: 2)
		configureToneAOnly(period: 3, volume: 0x0F, ay: &bulk)
		configureToneAOnly(period: 3, volume: 0x0F, ay: &stepped)

		for chunk in [1, 7, 2, 13, 0, 255, 3] {
			bulk.advance(cycles: chunk)
			for _ in 0..<chunk {
				stepped.advance(cycles: 1)
			}
			XCTAssertEqual(bulk.makeSnapshot(), stepped.makeSnapshot())
		}
	}

	func testNextSampleMatchesAdvanceThenMixedSample() {
		var combined = AY38910(clockDivider: 2)
		configureEverything(ay: &combined)
		var separate = combined

		for chunk in [0, 1, 80, 81, 79, 2_000, 3] {
			separate.advance(cycles: chunk)
			XCTAssertEqual(combined.nextSample(advancingBy: chunk), separate.mixedSample())
			XCTAssertEqual(combined.makeSnapshot(), separate.makeSnapshot())
		}
	}

	func testBatchesMatchSingleClocksWithEveryGeneratorRunning() {
		var bulk = AY38910(clockDivider: 2)
		configureEverything(ay: &bulk)
		var stepped = bulk

		// Long and short batches, and register writes between them, including
		// a lower tone period while a channel's counter is part way down.
		//
		let chunks = [1, 3, 37, 512, 79, 80, 6_000, 2, 1_023, 44_000]
		for (index, chunk) in chunks.enumerated() {
			bulk.advance(cycles: chunk)
			for _ in 0..<chunk {
				stepped.advance(cycles: 1)
			}
			XCTAssertEqual(bulk.makeSnapshot(), stepped.makeSnapshot(), "After chunk \(index)")
			XCTAssertEqual(bulk.mixedSample(), stepped.mixedSample())

			let tonePeriod = UInt8(1 + (index * 7) % 40)
			let noisePeriod = UInt8(index % 32)
			write([(0, tonePeriod), (6, noisePeriod)], to: &bulk)
			write([(0, tonePeriod), (6, noisePeriod)], to: &stepped)
		}
	}

	func testLoudestMixStaysInRange() {
		var ay = AY38910()
		ay.selectRegister(7)
		ay.writeSelectedRegister(0x3F) // all channels steady high
		for register: UInt8 in 8...10 {
			ay.selectRegister(register)
			ay.writeSelectedRegister(0x0F)
		}
		XCTAssertEqual(ay.mixedSample(), 24_900)
		XCTAssertLessThanOrEqual(ay.mixedSample(), AY38910.maximumSample)
	}

	func testClockDividerScalesTime() {
		var divideByOne = AY38910(clockDivider: 1)
		var divideByFour = AY38910(clockDivider: 4)
		configureToneAOnly(period: 1, volume: 0x0F, ay: &divideByOne)
		configureToneAOnly(period: 1, volume: 0x0F, ay: &divideByFour)

		divideByOne.advance(cycles: 40)
		divideByFour.advance(cycles: 160)

		XCTAssertEqual(divideByOne.mixedSample(), divideByFour.mixedSample())
	}

	func testIOPortReadsPinsWhenInputAndLatchWhenOutput() {
		var ay = AY38910()
		ay.portAInput = 0x5A
		ay.selectRegister(14)
		ay.writeSelectedRegister(0x21)

		ay.selectRegister(7)
		ay.writeSelectedRegister(0x00) // both ports input
		ay.selectRegister(14)
		XCTAssertEqual(ay.readSelectedRegister(), 0x5A)
		XCTAssertNil(ay.output(of: .a))

		ay.selectRegister(7)
		ay.writeSelectedRegister(0x40) // port A output
		ay.selectRegister(14)
		XCTAssertEqual(ay.readSelectedRegister(), 0x21)
		XCTAssertEqual(ay.output(of: .a), 0x21)
		XCTAssertNil(ay.output(of: .b))
	}

	func testSnapshotRestoresExactState() {
		var source = AY38910(clockDivider: 2)
		configureEnvelopeAOnly(shape: 0x0E, period: 2, ay: &source)
		source.advance(cycles: 1_001)

		var restored = AY38910(clockDivider: 2)
		restored.restore(snapshot: source.makeSnapshot())

		for _ in 0..<200 {
			source.advance(cycles: 9)
			restored.advance(cycles: 9)
			XCTAssertEqual(source.mixedSample(), restored.mixedSample())
		}
		XCTAssertEqual(source.makeSnapshot(), restored.makeSnapshot())
	}

	func testResetKeepsDividerAndPortPins() {
		var ay = AY38910(clockDivider: 2)
		ay.portBInput = 0x0F
		configureToneAOnly(period: 1, volume: 0x0F, ay: &ay)
		ay.reset()

		XCTAssertEqual(ay.clockDivider, 2)
		XCTAssertEqual(ay.portBInput, 0x0F)
		XCTAssertEqual(ay.makeSnapshot(), AY38910(clockDivider: 2).makeSnapshot())
	}

// Three tones, noise on B and C, and a repeating envelope on C.
//
// - Parameters:
//   - ay: The chip.
//
	private func configureEverything(ay: inout AY38910) {
		write([
			(0, 0x23), (1, 0x01), (2, 0x05), (3, 0x00), (4, 0x40), (5, 0x00),
			(6, 0x03), (7, 0x08), (8, 0x0F), (9, 0x0A), (10, 0x10),
			(11, 0x03), (12, 0x00), (13, 0x0E)
		], to: &ay)
	}

// Writes registers in order.
//
// - Parameters:
//   - writes: The registers and values, in order.
//   - ay: The chip.
//
	private func write(_ writes: [(register: UInt8, value: UInt8)], to ay: inout AY38910) {
		for (register, value) in writes {
			ay.selectRegister(register)
			ay.writeSelectedRegister(value)
		}
	}

// Sets channel A to a tone at a fixed volume, with every other sound off.
//
// - Parameters:
//   - period: The tone period.
//   - volume: The volume, 0 to 15.
//   - ay: The chip.
//
	private func configureToneAOnly(period: Int, volume: UInt8, ay: inout AY38910) {
		ay.selectRegister(0)
		ay.writeSelectedRegister(UInt8(period & 0xFF))
		ay.selectRegister(1)
		ay.writeSelectedRegister(UInt8((period >> 8) & 0x0F))
		ay.selectRegister(7)
		ay.writeSelectedRegister(0x3E) // enable tone A path only
		ay.selectRegister(8)
		ay.writeSelectedRegister(volume & 0x1F)
	}

// Sets channel A to noise at a fixed volume, with every other sound off.
//
// - Parameters:
//   - period: The noise period.
//   - volume: The volume, 0 to 15.
//   - ay: The chip.
//
	private func configureNoiseAOnly(period: Int, volume: UInt8, ay: inout AY38910) {
		ay.selectRegister(6)
		ay.writeSelectedRegister(UInt8(period & 0x1F))
		ay.selectRegister(7)
		ay.writeSelectedRegister(0x37) // enable noise A path only
		ay.selectRegister(8)
		ay.writeSelectedRegister(volume & 0x1F)
	}

// Sets channel A to the envelope's volume, with tone and noise off, and
// starts the envelope.
//
// - Parameters:
//   - shape: The envelope shape, register 13.
//   - period: The envelope period.
//   - ay: The chip.
//
	private func configureEnvelopeAOnly(shape: UInt8, period: Int, ay: inout AY38910) {
		ay.selectRegister(7)
		ay.writeSelectedRegister(0x3F) // disable tone/noise gating for all channels
		ay.selectRegister(8)
		ay.writeSelectedRegister(0x10) // channel A uses envelope
		ay.selectRegister(11)
		ay.writeSelectedRegister(UInt8(period & 0xFF))
		ay.selectRegister(12)
		ay.writeSelectedRegister(UInt8((period >> 8) & 0xFF))
		ay.selectRegister(13)
		ay.writeSelectedRegister(shape & 0x0F)
	}
}

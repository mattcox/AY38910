# AY38910

<p align="center">
    <img src="https://img.shields.io/badge/Swift-orange.svg" alt="Swift" />
    <a href="https://swift.org/package-manager">
        <img src="https://img.shields.io/badge/swiftpm-compatible-brightgreen.svg?style=flat" alt="Swift Package Manager" />
    </a>
</p>

Welcome to **AY38910**, a Swift package that emulates the General Instrument AY-3-8910 programmable sound generator, and its AY-3-8912 and AY-3-8913 variants.

The chip has three square-wave tone channels, a noise generator and an envelope generator. It's the sound of the ZX Spectrum 128K and later, the Amstrad CPC, the MSX (as the compatible Yamaha YM2149), the Atari ST and many arcade machines.

The model is deterministic and uses whole numbers only, so it gives the same samples everywhere and runs fast on microcontrollers without a floating-point unit. It has no dependency on Foundation and builds in Embedded Swift.

## Usage

The host talks to the chip the way a CPU does: select a register, then read or write it. Time moves on with `advance(cycles:)`, counted in whatever clock drives the chip. `clockDivider` turns that into the chip's own master clock: on the Spectrum 128K the AY runs at half the CPU's clock, so the divider is 2 and the machine passes CPU T-states.

```swift
import AY38910
import EmulatorKit

var ay = AY38910(clockDivider: 2)

// Channel A: tone on, everything else off, at full volume.
ay.selectRegister(7)
ay.writeSelectedRegister(0b0011_1110)
ay.selectRegister(0)
ay.writeSelectedRegister(0xFE)
ay.selectRegister(8)
ay.writeSelectedRegister(15)

// A second of sound at 44.1 kHz, from a 3.5469 MHz CPU clock.
var rate = RateConverter(sourceRate: 3_546_900, targetRate: 44_100)
var samples: [Int16] = []
for _ in 0..<44_100 {
	samples.append(Int16(ay.nextSample(advancingBy: rate.nextInterval())))
}
```

`nextSample(advancingBy:)` runs the chip on and gives the three channels mixed, in the range ±`AY38910.maximumSample`. It's the same as `advance(cycles:)` followed by `mixedSample()`, but changes the chip in place, where calling `mixedSample()` from another module copies it, which matters on a microcontroller. Time can move on in batches of any size, with exactly the same result as one clock at a time.

The two I/O ports are registers 14 and 15. The host sets what the chip reads from them with `portAInput` and `portBInput`, and reads what the chip drives with `output(of:)`. The 8912 wires only port A, and the 8913 neither.

`makeSnapshot()` and `restore(snapshot:)` save and restore the chip's whole state.

## Documentation

The documentation is at [mattcox.github.io/AY38910](https://mattcox.github.io/AY38910/).

## Installation

AY38910 is distributed using the [Swift Package Manager](https://swift.org/package-manager). To install it within another Swift package, add it as a dependency within your `Package.swift` manifest:

```swift
let package = Package(
    // . . .
    dependencies: [
        .package(url: "https://github.com/mattcox/AY38910.git", from: "0.1.0")
    ],
    // . . .
)
```

Import AY38910 wherever you'd like to use it:

```swift
import AY38910
```

AY38910 requires a Swift 6 toolchain. It depends on [EmulatorKit](https://github.com/mattcox/EmulatorKit).

## Acknowledgements

- General Instrument's AY-3-8910/8912 Programmable Sound Generator data manual, for the registers, the generators and the envelope shapes.

## License

AY38910 is available under the MIT License. See [LICENSE](LICENSE).

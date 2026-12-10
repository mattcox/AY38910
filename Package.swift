// swift-tools-version: 5.10

import PackageDescription

let package = Package(
	name: "AY38910",
	platforms: [
		.macOS(.v14),
		.iOS(.v17),
		.tvOS(.v17),
		.macCatalyst(.v17),
		.visionOS(.v1)
	],
	products: [
		.library(
			name: "AY38910",
			targets: [
				"AY38910"
			]
		)
	],
	dependencies: [
		.package(
			url: "https://github.com/mattcox/EmulatorKit",
			branch: "main"
		)
	],
	targets: [
		// No Foundation, so it builds in Embedded Swift.
		.target(
			name: "AY38910",
			dependencies: [
				"EmulatorKit"
			]
		),
		.testTarget(
			name: "AY38910Tests",
			dependencies: [
				"AY38910"
			]
		)
	]
)

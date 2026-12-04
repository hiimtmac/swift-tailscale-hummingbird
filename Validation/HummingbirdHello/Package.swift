// swift-tools-version: 6.4
import PackageDescription

let package = Package(
	name: "Hello",
	platforms: [.macOS(.v27), .iOS(.v27), .tvOS(.v27), .watchOS(.v27), .visionOS(.v27)],
	dependencies: [
		.package(path: "../.."),
		.package(path: "../../../swift-tailscale-service-lifecycle"),
		.package(name: "swift-tailscale", path: "../../../swift-tailscale"),
		.package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.29.0", traits: []),
		.package(url: "https://github.com/swift-server/swift-service-lifecycle.git", exact: "2.13.0"),
		.package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.0"),
	],
	targets: [
		.executableTarget(
			name: "Hello",
			dependencies: [
				.product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
				.product(name: "UnixSignals", package: "swift-service-lifecycle"),
				.product(name: "TailscaleServiceLifecycle", package: "swift-tailscale-service-lifecycle"),
				.product(name: "TailscaleHummingbird", package: "swift-tailscale-hummingbird"),
				.product(name: "PlatformFoundation", package: "swift-tailscale"),
				.product(name: "Tailscale", package: "swift-tailscale"),
				.product(name: "Hummingbird", package: "hummingbird"),
				.product(name: "NIOPosix", package: "swift-nio"),
				.product(name: "NIOCore", package: "swift-nio"),
			],
			resources: [.copy("www")],
			swiftSettings: [
				.strictMemorySafety(),
				.enableExperimentalFeature("Lifetimes"),
				.enableUpcomingFeature("ExistentialAny"),
				.enableUpcomingFeature("InternalImportsByDefault"),
				.enableUpcomingFeature("MemberImportVisibility"),
				.enableUpcomingFeature("ImmutableWeakCaptures"),
				.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
				.enableUpcomingFeature("InferIsolatedConformances"),
			]
		)
	],
	swiftLanguageModes: [.v6]
)

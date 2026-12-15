// swift-tools-version: 6.4
import PackageDescription

// Sibling swift-tailscale packages resolve from GitHub. The monorepo sets
// TAILSCALE_LOCAL_DEPS to build their working copies instead.
extension Package.Dependency {
	static func sibling(_ name: String) -> Package.Dependency {
		Context.environment["TAILSCALE_LOCAL_DEPS"] == nil
			? .package(url: "https://github.com/hiimtmac/\(name).git", branch: "main")
			: .package(path: "../../../\(name)")
	}
}

let package = Package(
	name: "Hello",
	platforms: [.macOS(.v27), .iOS(.v27), .tvOS(.v27), .watchOS(.v27), .visionOS(.v27)],
	dependencies: [
		.package(path: "../.."),
		.sibling("swift-tailscale-service-lifecycle"),
		.sibling("swift-tailscale"),
		// hummingbird#959 (custom `ServerChildChannel.server`) is on main but not yet tagged.
		.package(
			url: "https://github.com/hummingbird-project/hummingbird.git",
			revision: "3be50d9eb03d2e26baca360c30c768fe561daefa",
			traits: []
		),
		.package(url: "https://github.com/swift-server/swift-service-lifecycle.git", exact: "2.13.0"),
		.package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.0"),
	],
	targets: [
		.executableTarget(
			name: "Hello",
			dependencies: [
				.product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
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

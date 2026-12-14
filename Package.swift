// swift-tools-version: 6.4
// swift-format-ignore-file

import PackageDescription

// Platforms whose Swift runtime ships with the OS. Their package floor is 26, so
// Apple 27 standard-library APIs come from the Compatibility substitutes.
let applePlatforms: [Platform] = [.macOS, .macCatalyst, .iOS, .tvOS, .watchOS, .visionOS]

// APPLE_26_SUBSTITUTES selects Apple 26-compatible spellings where native Swift 6.4
// code needs Apple 27; other platforms compile the native code unchanged.
let languageSettings: [SwiftSetting] = [
	.strictMemorySafety(),
	.enableExperimentalFeature("Lifetimes"),
	.enableUpcomingFeature("ExistentialAny"),
	.enableUpcomingFeature("InternalImportsByDefault"),
	.enableUpcomingFeature("MemberImportVisibility"),
	.enableUpcomingFeature("ImmutableWeakCaptures"),
	.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
	.enableUpcomingFeature("InferIsolatedConformances"),
	.define("APPLE_26_SUBSTITUTES", .when(platforms: applePlatforms)),
]

// Sibling swift-tailscale packages resolve from GitHub. The monorepo sets
// TAILSCALE_LOCAL_DEPS to build their working copies instead.
extension Package.Dependency {
	static func sibling(_ name: String) -> Package.Dependency {
		Context.environment["TAILSCALE_LOCAL_DEPS"] == nil
			? .package(url: "https://github.com/hiimtmac/\(name).git", branch: "main")
			: .package(path: "../\(name)")
	}
}

let package = Package(
	name: "swift-tailscale-hummingbird",
	platforms: [
		.macOS(.v26),
		.iOS(.v26),
		.tvOS(.v26),
		.watchOS(.v26),
		.visionOS(.v26),
	],
	products: [
		.library(name: "TailscaleHummingbird", targets: ["TailscaleHummingbird"])
	],
	dependencies: [
		.sibling("swift-tailscale"),
		.sibling("swift-tailscale-async-http-client"),
		.sibling("swift-tailscale-service-lifecycle"),
		.package(url: "https://github.com/apple/swift-docc-plugin.git", from: "1.4.3"),
		.package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.10.0"),
		.package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.0"),
		.package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0", traits: []),
		.package(url: "https://github.com/apple/swift-http-types.git", from: "1.8.0", traits: []),
		.package(url: "https://github.com/apple/swift-log.git", from: "1.14.0"),
		.package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
		.package(url: "https://github.com/apple/swift-nio-extras.git", from: "1.35.2"),
		.package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.6"),
	],
	targets: [
		.target(
			name: "TailscaleHummingbird",
			dependencies: [
				.product(name: "HTTPTypes", package: "swift-http-types"),
				.product(name: "Hummingbird", package: "hummingbird"),
				.product(name: "HummingbirdCore", package: "hummingbird"),
				.product(name: "HummingbirdTLS", package: "hummingbird"),
				.product(name: "Logging", package: "swift-log"),
				.product(name: "NIOCore", package: "swift-nio"),
				.product(name: "NIOHTTP1", package: "swift-nio"),
				.product(name: "NIOSSL", package: "swift-nio-ssl"),
				.product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
				.product(name: "Tailscale", package: "swift-tailscale"),
				.product(name: "TailscaleHTTPS", package: "swift-tailscale"),
				.product(name: "TailscaleNIO", package: "swift-tailscale"),
				.product(name: "TailscaleServiceLifecycle", package: "swift-tailscale-service-lifecycle"),
			],
			swiftSettings: languageSettings
		),
		.testTarget(
			name: "TailscaleHummingbirdTests",
			dependencies: [
				.target(name: "TailscaleHummingbird"),
				.product(name: "NIOEmbedded", package: "swift-nio"),
				.product(name: "NIOHTTPTypes", package: "swift-nio-extras"),
				.product(name: "NIOPosix", package: "swift-nio"),
				.product(name: "PlatformFoundation", package: "swift-tailscale"),
				.product(name: "Tailscale", package: "swift-tailscale"),
				.product(name: "TailscaleAsyncHTTPClient", package: "swift-tailscale-async-http-client"),
				.product(name: "TailscaleHTTPS", package: "swift-tailscale"),
				.product(name: "TailscaleNIO", package: "swift-tailscale"),
				.product(name: "_TailscaleTestSupport", package: "swift-tailscale"),
				.product(name: "AsyncHTTPClient", package: "async-http-client"),
				.product(name: "HTTPTypes", package: "swift-http-types"),
				.product(name: "Hummingbird", package: "hummingbird"),
				.product(name: "HummingbirdCore", package: "hummingbird"),
				.product(name: "Logging", package: "swift-log"),
				.product(name: "NIOCore", package: "swift-nio"),
				.product(name: "NIOHTTP1", package: "swift-nio"),
				.product(name: "NIOSSL", package: "swift-nio-ssl"),
				.product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
				.product(name: "TailscaleServiceLifecycle", package: "swift-tailscale-service-lifecycle"),
			],
			resources: [
				.copy("Fixtures/www/index.html"),
				.copy("Fixtures/www/assets"),
				.copy("Fixtures/axum-responses.json"),
			],
			swiftSettings: languageSettings
		),
	],
	swiftLanguageModes: [.v6]
)

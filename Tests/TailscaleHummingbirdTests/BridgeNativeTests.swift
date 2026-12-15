// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import PlatformFoundation
import ServiceLifecycle
@_spi(AdapterSupport) import TailscaleHTTPS
import TailscaleHummingbird
@_spi(AdapterSupport) import TailscaleNIO
import TailscaleServiceLifecycle
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@testable @_spi(TestSupport) import Tailscale

private var bridgeRelayNeedsTSanRuntimeFix: Bool {
	#if SWIFT_TAILSCALE_TSAN && os(Linux) && arch(arm64) && compiler(>=6.4.1) && compiler(<6.4.4)
		ProcessInfo.processInfo.environment["SWIFT_TAILSCALE_BRIDGE_SCENARIO"] == "relay"
			&& ProcessInfo.processInfo.environment["SWIFT_TAILSCALE_BRIDGE_TSAN_RECHECK"] != "1"
	#else
		false
	#endif
}

private var sharedHTTPClientsNeedTSanMutexFix: Bool {
	#if SWIFT_TAILSCALE_TSAN && os(Linux) && arch(arm64) && compiler(>=6.4.1) && compiler(<6.4.4)
		ProcessInfo.processInfo.environment["SWIFT_TAILSCALE_BRIDGE_SHARED_CLIENTS_TSAN_RECHECK"] != "1"
	#else
		false
	#endif
}

@Suite("Hummingbird over encrypted Tailscale TCP", .timeLimit(.minutes(3)))
struct BridgeNativeTests {
	@Test(
		.enabled(if: ProcessInfo.processInfo.environment["SWIFT_TAILSCALE_BRIDGE_DIR"] != nil),
		.disabled(
			if: bridgeRelayNeedsTSanRuntimeFix,
			"swiftlang/swift#93179: live relay continuation-runtime exception; retain instrumentation and fixed-runtime recheck"
		)
	)
	func integration() async throws(any Error) {
		let env = ProcessInfo.processInfo.environment
		let directory = try #require(env["SWIFT_TAILSCALE_BRIDGE_DIR"])
		let control = try #require(env["SWIFT_TAILSCALE_BRIDGE_CONTROL"])
		let ca = try #require(env["SWIFT_TAILSCALE_BRIDGE_CA"])
		let authFile = try #require(env["SWIFT_TAILSCALE_BRIDGE_AUTH"])
		let auth = try String(contentsOf: URL(filePath: authFile), encoding: .utf8)
		let node = try TailscaleNode(
			configuration: .init(controlURL: control, hostname: "swift-bridge", ephemeral: true),
			authKey: auth
		)
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			try await withThrowingTaskGroup(of: Void.self) { group in
				defer { group.cancelAll() }
				group.addTask {
					try await node.runNativeForTesting(clock: ContinuousClock(), trustRoots: .file(ca))
				}
				#expect(try await node.authorization() == .authorized)
				try await serve(node: node, loop: loops.next(), directory: directory, clock: ContinuousClock())
				#expect(try await node.selfNode().hostname == "swift-bridge")
				await node.shutdown()
				try await group.waitForAll()
			}
		} catch {
			do {
				try await loops.shutdownGracefully()
			} catch {
				Issue.record(error)
			}
			throw error
		}
		try await loops.shutdownGracefully()
	}

	private func serve(
		node: TailscaleNode,
		loop: any EventLoop,
		directory: String,
		clock: some Clock<Duration>
	) async throws(any Error) {
		let router = Router(context: PeerRequestContext.self)
		router.get("/") { _, context in
			let ip = try #require(context.remoteAddress?.ipAddress)
			let peer = try await node.peer(tailnetIP: IPAddress(ip))
			#expect(peer?.hostname == "go-bridge")
			return "Hello world!"
		}
		router.post("/echo") { request, _ in
			let bytes = try await request.body.collect(upTo: 262_144)
			return Response(status: .ok, body: .init(byteBuffer: bytes))
		}
		router.get("/bytes") { _, _ in
			Response(
				status: .ok,
				body: .init(contentLength: 1_048_576) { writer in
					for index in 0..<64 {
						try await writer.write(ByteBuffer(repeating: UInt8(index), count: 16_384))
					}
					try await writer.finish(nil)
				}
			)
		}
		let responder = router.buildResponder()
		let logger = Logger(label: "bridge-native-proof")
		let environment = ProcessInfo.processInfo.environment
		let certificatePath = try #require(environment["SWIFT_TAILSCALE_BRIDGE_TLS_CERT"])
		let keyPath = try #require(environment["SWIFT_TAILSCALE_BRIDGE_TLS_KEY"])
		let certificates = try NIOSSLCertificate.fromPEMFile(certificatePath)
		let key = try NIOSSLPrivateKey(file: keyPath, format: .pem)
		let tls = TLSConfiguration.makeServerConfiguration(
			certificateChain: certificates.map { .certificate($0) },
			privateKey: .privateKey(key)
		)
		let application = environment["SWIFT_TAILSCALE_BRIDGE_APPLICATION"] == "1"
		let example = try ExampleHTTPFixture.routes().router().buildResponder()

		let addresses = try await [node.ipv4Address(), node.ipv6Address()]
		let ready = BridgeListenerReadiness()
		try await withThrowingTaskGroup(of: Void.self) { services in
			defer { services.cancelAll() }
			for address in addresses {
				for port: UInt16 in application ? [8091, 8092, 8093, 8094, 8095] : [8091, 8092, 8093, 8094] {
					services.addTask {
						let endpoint = SocketEndpoint(address: address, port: port)
						switch port {
						case 8095:
							try await serveApplication(
								responder: example,
								node: node,
								endpoint: endpoint,
								loop: loop,
								logger: logger,
								ready: ready
							)
						case 8091, 8094:
							try await serveApplication(
								responder: responder,
								node: node,
								endpoint: endpoint,
								transportSecurity: port == 8094 ? .custom(tls) : .plaintext,
								loop: loop,
								logger: logger,
								ready: ready
							)
						default:
							try await listen(node: node, endpoint: endpoint, loop: loop, logger: logger, ready: ready)
						}
					}
				}
			}
			while await ready.count != (application ? 10 : 8) { await Task.yield() }
			let json = "[" + addresses.map { "\"\($0)\"" }.joined(separator: ",") + "]"
			try json.write(toFile: directory + "/swift-ready.json", atomically: true, encoding: .utf8)
			while !FileManager.default.fileExists(atPath: directory + "/go-result.json") {
				try await clock.sleep(for: .milliseconds(20))
			}
			if application {
				try await sharedClients(
					endpoint: .init(address: addresses[0], port: 8095),
					loop: loop,
					directory: directory
				)
			}
			services.cancelAll()
			try await services.waitForAll()
		}
	}

	private func sharedClients(
		endpoint: SocketEndpoint,
		loop: any EventLoop,
		directory: String
	) async throws(any Error) {
		if sharedHTTPClientsNeedTSanMutexFix {
			// Only this live subscenario is withheld. The Go HTTP path and local
			// shared-client tests remain active; all code stays instrumented.
			print("Shared HTTP clients skipped: Linux arm64 Swift 6.4.1-6.4.3 proxy Mutex TSan report")
			try
				"{\"status\":\"skipped\",\"accepted\":false,\"reason\":\"Linux arm64 Swift 6.4.1-6.4.3 proxy Mutex TSan report\"}"
				.write(
					toFile: directory + "/swift-composition.json",
					atomically: true,
					encoding: .utf8
				)
			return
		}
		let env = ProcessInfo.processInfo.environment
		let auth = try String(
			contentsOf: URL(filePath: #require(env["SWIFT_TAILSCALE_BRIDGE_AUTH"])),
			encoding: .utf8
		)
		let node = try TailscaleNode(
			configuration: .init(
				controlURL: #require(env["SWIFT_TAILSCALE_BRIDGE_CONTROL"]),
				hostname: "swift-shared-clients",
				ephemeral: true
			),
			authKey: auth
		)
		let proxy = ProxyService(node: node)
		try await ServiceGroup.runUntilComplete(services: [
			NodeService(node), proxy,
			ClosureService {
				#expect(try await node.authorization() == .authorized)
				_ = try await node.ipv4Address()
				try await ExampleHTTPClients.run(endpoint: endpoint, proxy: proxy, on: loop, firstCount: 4)
				#expect(await node.state.phase == .running)
			},
		])
		#expect(await node.state.phase == .stopped)
		#expect(await node.state.failure == nil)
		try "{\"shared_clients\":true,\"joined_node_shutdown\":true}".write(
			toFile: directory + "/swift-composition.json",
			atomically: true,
			encoding: .utf8
		)
	}

	/// Runs an `Application` on the endpoint until cancellation.
	private func serveApplication<Responder: HTTPResponder>(
		responder: Responder,
		node: TailscaleNode,
		endpoint: SocketEndpoint,
		transportSecurity: TransportSecurity<TLSConfiguration> = .plaintext,
		loop: any EventLoop,
		logger: Logger,
		ready: BridgeListenerReadiness
	) async throws(any Error) where Responder.Context: InitializableFromSource<ApplicationRequestContextSource> {
		let application = try Application(
			responder: responder,
			server: .tailscale(
				node: node,
				at: endpoint,
				transportSecurity: transportSecurity,
				maximumConnections: 4,
				onListening: { _ in await ready.opened() }
			),
			eventLoopGroupProvider: .shared(loop),
			logger: logger
		)
		try await application.run()
	}

	private func listen(
		node: TailscaleNode,
		endpoint: SocketEndpoint,
		loop: any EventLoop,
		logger: Logger,
		ready: BridgeListenerReadiness
	) async throws(any Error) {
		let port = endpoint.port
		do {
			try await node.withTCPListener(at: endpoint) { listener in
				await ready.opened()
				let acceptor = listener.acceptor
				await withTaskGroup(of: Void.self) { workers in
					// Four workers per listener bound accepted connections. Pending
					// accepts remain in the core listener's bounded backlog.
					for _ in 0..<4 {
						workers.addTask {
							while !Task.isCancelled {
								do {
									try await acceptor.withConnection { stream in
										try await serveConnection(stream: stream, port: port, loop: loop)
									}
								} catch {
									// Report per-connection failures and continue accepting.
									if !Task.isCancelled { logger.notice("Connection ended: \(error)") }
								}
							}
						}
					}
				}
			}
		} catch {
			if !Task.isCancelled { throw error }
		}
	}

	private func serveConnection(
		stream: borrowing TCPStream,
		port: UInt16,
		loop: any EventLoop
	) async throws(any Error) {
		switch port {
		case 8092:
			while let bytes = try await stream.receive(maximumLength: 16_384) {
				try await stream.writeAll(bytes)
			}
			try await stream.finishSending()
		default:
			try await TCPChannelBridge().withChannel(
				stream: stream,
				on: loop,
				setup: BridgeConnectionFixture.setup,
				body: { connection in
					try await connection.executeThenClose { inbound, writer in
						for try await buffer in inbound { try await writer.write(buffer) }
						writer.finish()
						try await connection.channel.closeFuture.get()
					}
				}
			)
		}
	}
}

private actor BridgeListenerReadiness {
	var count = 0

	func opened() {
		count += 1
	}
}

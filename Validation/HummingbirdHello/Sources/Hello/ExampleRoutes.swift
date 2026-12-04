// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import NIOCore
import PlatformFoundation
import TailscaleHummingbird

/// Behavior port of tailscale-rs examples/axum/main.rs. Assets are loaded once,
/// from a fixed manifest, so request paths never become filesystem paths.
struct ExampleRoutes: Sendable {
	private let files: [String: ByteBuffer]
	private let counter = ExampleCounter()

	init(directory: URL) throws(any Error) {
		var files: [String: ByteBuffer] = [:]
		for path in ["index.html", "assets/index.css", "assets/Tailscale_icon_reversed.png"] {
			files[path] = try ByteBuffer(bytes: Data(contentsOf: directory.appending(path: path)))
		}
		self.files = files
	}

	func router() -> Router<PeerRequestContext> {
		let router = Router(context: PeerRequestContext.self, options: .autoGenerateHeadEndpoints)
		router.add(middleware: ExampleMethodPolicy())
		router.post("/count") { _, _ in
			"{\"count\": \(counter.next())}"
		}
		router.get("/count") { _, _ in Response(status: .methodNotAllowed, headers: [.allow: "POST"]) }
		router.get("/**") { request, _ in
			guard let path = Self.percentDecoded(request.uri.path.dropFirst()) else {
				return Response(
					status: .badRequest,
					headers: [.contentType: "text/plain; charset=utf-8"],
					body: .init(byteBuffer: .init(string: Self.invalidPath))
				)
			}
			let resolved = files[path] != nil ? path : "\(path)/index.html"
			guard let bytes = files[resolved] else {
				return Response(
					status: .notFound,
					headers: [.contentType: "text/plain; charset=utf-8"],
					body: .init(byteBuffer: .init(string: "not found"))
				)
			}
			let type: String
			switch resolved.split(separator: ".").last {
			case "html": type = "text/html"
			case "css": type = "text/css"
			case "png": type = "image/png"
			default: type = "application/octet-stream"
			}
			return Response(status: .ok, headers: [.contentType: type], body: .init(byteBuffer: bytes))
		}
		return router
	}

	/// Axum's `Path` rejection text, naming the `{*path}` capture.
	private static let invalidPath = "Invalid URL: Invalid UTF-8 in `path`"

	/// Decodes `%XX` escapes as axum's `Path` extractor does (`percent_decode`, then
	/// `decode_utf8`): a malformed escape stays literal and invalid UTF-8 fails.
	/// FoundationEssentials has no bare percent decoder, and `URL` parsing would
	/// read a leading `//` as an authority.
	private static func percentDecoded(_ text: Substring) -> String? {
		var bytes: [UInt8] = []
		bytes.reserveCapacity(text.utf8.count)
		var remaining = text.utf8
		while let byte = remaining.popFirst() {
			if byte == UInt8(ascii: "%"), let high = hexValue(remaining.first),
				let low = hexValue(remaining.dropFirst().first)
			{
				bytes.append(high << 4 | low)
				remaining = remaining.dropFirst(2)
			} else {
				bytes.append(byte)
			}
		}
		return String(validating: bytes, as: UTF8.self)
	}

	private static func hexValue(_ byte: UInt8?) -> UInt8? {
		guard let byte else { return nil }
		switch byte {
		case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
		case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
		case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
		default: return nil
		}
	}
}

// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import TailscaleHummingbird

/// Axum's method fallback differs from Hummingbird's default 404 error body.
struct ExampleMethodPolicy: RouterMiddleware {
	@concurrent
	func handle(
		_ request: Request,
		context: PeerRequestContext,
		next: @concurrent (Request, PeerRequestContext) async throws(any Error) -> Response
	) async throws(any Error) -> Response {
		if request.uri.path == "/" { return Response(status: .notFound) }
		if request.method != .get, request.method != .head,
			!(request.uri.path == "/count" && request.method == .post)
		{
			return Response(
				status: .methodNotAllowed,
				headers: [.allow: request.uri.path == "/count" ? "POST" : "GET,HEAD"]
			)
		}
		return try await next(request, context)
	}
}

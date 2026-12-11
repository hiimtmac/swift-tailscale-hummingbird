// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOHTTP1

enum ResponseBodyFailure: Error {
	case parseErrorAfterHead(HTTPParserError)
}

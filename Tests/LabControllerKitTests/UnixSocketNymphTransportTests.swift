//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

@testable import LabControllerKit
import Darwin
import Foundation
import Testing

private final class UnixSocketNymphTransportTests {

	/// 一來一回：請求補上換行送出、回應把換行去掉才交回來。
	@Test
	func `sends one line and reads one line back`() async throws {
		let server: LoopbackSocketServer = try .init(response: #"{"destroy":{"_0":{"id":"mfly-1"}}}"#)
		defer { server.stop() }
		let transport: UnixSocketNymphTransport = .init(socketPath: server.path)
		let response: Data = try await transport.exchange(.init(#"{"list":{"_0":{"all":true}}}"#.utf8))
		#expect(String(decoding: response, as: UTF8.self) == #"{"destroy":{"_0":{"id":"mfly-1"}}}"#)
		let received: Data = try #require(server.received.withLock { $0 })
		#expect(String(decoding: received, as: UTF8.self) == "{\"list\":{\"_0\":{\"all\":true}}}\n")
	}

	/// 回應比一次讀取還長時照樣拼得回來——分幀看的是換行，不是單次讀到多少。
	@Test
	func `reassembles a response longer than one read`() async throws {
		let long: String = String(repeating: "a", count: 12_000)
		let server: LoopbackSocketServer = try .init(response: long)
		defer { server.stop() }
		let transport: UnixSocketNymphTransport = .init(socketPath: server.path)
		let response: Data = try await transport.exchange(.init("{}".utf8))
		#expect(String(decoding: response, as: UTF8.self) == long)
	}

	/// daemon 沒起來時是「連不上」，帶著路徑——那是排查的第一個問題。
	@Test
	func `reports a missing daemon as a connect failure`() async throws {
		let path: String = "/tmp/labcontroller-nymph-absent-\(UUID().uuidString.prefix(8)).sock"
		let transport: UnixSocketNymphTransport = .init(socketPath: path)
		await #expect(throws: NymphTransportError.self) {
			_ = try await transport.exchange(.init("{}".utf8))
		}
	}

	/// 路徑太長是另一回事：daemon 起得再成功也連不上，訊息要說得出來。
	@Test
	func `separates an over long socket path from a missing daemon`() async throws {
		let path: String = "/tmp/" + String(repeating: "p", count: 120) + ".sock"
		let transport: UnixSocketNymphTransport = .init(socketPath: path)
		await #expect(throws: NymphTransportError.pathTooLong(path: path)) {
			_ = try await transport.exchange(.init("{}".utf8))
		}
	}

	/// 預設路徑跟著環境變數走；兩邊算出不同的地方時，症狀只會是「明明在跑卻連不上」。
	@Test
	func `resolves the default socket path from the environment`() async throws {
		#expect(
			UnixSocketNymphTransport.defaultSocketPath(environment: ["MAYFLY_STATE_DIR": "/tmp/mayfly-state"])
				== "/tmp/mayfly-state/nymph.sock"
		)
		let fallback: String = UnixSocketNymphTransport.defaultSocketPath(environment: [:])
		#expect(fallback.hasSuffix("/.mayfly/nymph.sock"))
	}

	/// 等回應的期間取消：整條連線關掉、不再等。
	@Test
	private func `closes the connection when canceled while waiting`() async throws {
		let server: LoopbackSocketServer = try .init(response: "{}", holding: true)
		defer { server.stop() }
		let transport: UnixSocketNymphTransport = .init(socketPath: server.path)
		let exchange: Task<Data, any Error> = .init { try await transport.exchangeClosingOnCancellation(.init("{}".utf8)) }
		try #require(await within { await server.untilReceived() } != nil)
		exchange.cancel()
		try #require(await within { await server.untilPeerClosed() } != nil)
		await #expect(throws: CancellationError.self) { _ = try await exchange.value }
	}

	/// 沒有取消時與一般的交換一樣，回應照常拿得到。
	@Test
	private func `reads the response when nothing cancels the wait`() async throws {
		let server: LoopbackSocketServer = try .init(response: "{\"ok\":true}", holding: true)
		defer { server.stop() }
		let transport: UnixSocketNymphTransport = .init(socketPath: server.path)
		let exchange: Task<Data, any Error> = .init { try await transport.exchangeClosingOnCancellation(.init("{}".utf8)) }
		try #require(await within { await server.untilReceived() } != nil)
		server.respond()
		let response: Data = try await exchange.value
		#expect(String(bytes: response, encoding: .utf8) == "{\"ok\":true}")
	}

	/// 送出去之前就取消了：連都不連，對面沒有東西要收。
	@Test
	private func `never connects when already canceled`() async throws {
		// 沒有人在聽這條路徑：真的去連的話，拿到的會是連不上，而不是取消。
		let path: String = "/tmp/labcontroller-nymph-absent-\(UUID().uuidString.prefix(8)).sock"
		let transport: UnixSocketNymphTransport = .init(socketPath: path)
		let start: TestGate = .init()
		let exchange: Task<Data, any Error> = .init {
			await start.wait()
			return try await transport.exchangeClosingOnCancellation(.init("{}".utf8))
		}
		exchange.cancel()
		start.open()
		await #expect(throws: CancellationError.self) { _ = try await exchange.value }
	}

	/// 一般的交換不吃取消：已經取消的 Task 照樣送得出請求、拿得到回應。焚毀與寫注入檔靠的就是這一點。
	@Test
	private func `completes a plain exchange in a canceled task`() async throws {
		let server: LoopbackSocketServer = try .init(response: "{\"ok\":true}")
		defer { server.stop() }
		let transport: UnixSocketNymphTransport = .init(socketPath: server.path)
		let start: TestGate = .init()
		// 先取消、再交換：順序固定，聽取消的寫法一定會在這裡拋錯。
		let exchange: Task<Data, any Error> = .init {
			await start.wait()
			return try await transport.exchange(.init("{}".utf8))
		}
		exchange.cancel()
		start.open()
		let response: Data = try await exchange.value
		#expect(String(bytes: response, encoding: .utf8) == "{\"ok\":true}")
	}

	/// 回應與取消都已經到了：交回回應。丟掉它，那台環境的識別碼就沒有人知道。
	@Test
	private func `prefers a response that already arrived over a cancellation`() throws {
		var ends: [Int32] = [-1, -1]
		try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
		defer {
			close(ends[0])
			close(ends[1])
		}
		let line: [UInt8] = .init("{\"ok\":true}\n".utf8)
		try #require(write(ends[1], line, line.count) == line.count)
		let cancellation: UnixSocketNymphTransport.CancellationPipe = try #require(.init())
		cancellation.signal()
		let response: Data = try UnixSocketNymphTransport.readLine(from: ends[0], closingOn: cancellation)
		#expect(String(bytes: response, encoding: .utf8) == "{\"ok\":true}")
	}
}

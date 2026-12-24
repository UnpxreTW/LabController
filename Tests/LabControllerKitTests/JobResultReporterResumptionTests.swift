//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
import LabControllerKit
import Synchronization
import Testing

/// 跑完之後的回報從站台已確認的位移往後接。
private final class JobResultReporterResumptionTests {

	/// 以指定的起始位移回報一件跑完的 job。
	///
	/// - Parameters:
	///   - trace: 完整的 log。
	///   - transport: 播放預錄回應的傳輸。
	///   - offset: 已確認的位移。
	/// - Returns: 站台收下的方式。
	private static func deliver(
		_ trace: String,
		over transport: QueuedTransport,
		resumingFrom offset: Int
	) async throws -> JobReportDelivery {
		let reporter: JobResultReporter = .init(client: .init(transport: transport), wait: { _ in })
		let report: JobRunReport = .init(outcome: .completed, exitCode: 0, trace: trace)
		return try await reporter.report(report, to: syntheticReportTarget, resumingFrom: offset)
	}

	/// 只送已確認位移之後的部分，再寫終態。
	@Test
	private func `sends only the part after the confirmed offset`() async throws {
		let transport: QueuedTransport = .init(
			[
				.init(statusCode: 202, headers: ["Range": "0-5"]),
				.init(statusCode: 200)
			]
		)
		let delivery: JobReportDelivery = try await Self.deliver("hello", over: transport, resumingFrom: 2)
		#expect(delivery == .init(acceptance: .written, traceIsComplete: true, updateAttempts: 1))
		let requests: [HTTPRequest] = transport.requests.withLock { $0 }
		#expect(requests.map(\.method) == ["PATCH", "PUT"])
		#expect(requests.first?.headers["Content-Range"] == "2-4")
		#expect(requests.first?.body == Data("llo".utf8))
	}

	/// 位移以 byte 計：前段含多位元組字元時，接續點不會被當成字元數。
	@Test
	private func `counts the offset in bytes`() async throws {
		let transport: QueuedTransport = .init([.init(statusCode: 202), .init(statusCode: 200)])
		let delivery: JobReportDelivery = try await Self.deliver("測試ok", over: transport, resumingFrom: 6)
		#expect(delivery.traceIsComplete)
		let requests: [HTTPRequest] = transport.requests.withLock { $0 }
		#expect(requests.first?.headers["Content-Range"] == "6-7")
		#expect(requests.first?.body == Data("ok".utf8))
	}

	/// 整份都已確認時不送 log，直接寫終態，並算作送完。
	@Test
	private func `writes only the state when everything is confirmed`() async throws {
		let transport: QueuedTransport = .init([.init(statusCode: 200)])
		let delivery: JobReportDelivery = try await Self.deliver("hello", over: transport, resumingFrom: 5)
		#expect(delivery == .init(acceptance: .written, traceIsComplete: true, updateAttempts: 1))
		#expect(transport.requests.withLock { $0.map(\.method) } == ["PUT"])
	}

	/// 站台收到的比已確認的多時（最後一段在飛時被取消），照 416 指的位置接。
	@Test
	private func `follows the server when it holds more than was confirmed`() async throws {
		let transport: QueuedTransport = .init(
			[
				.init(statusCode: 416, headers: ["Range": "0-4"]),
				.init(statusCode: 202, headers: ["Range": "0-5"]),
				.init(statusCode: 200)
			]
		)
		let delivery: JobReportDelivery = try await Self.deliver("hello", over: transport, resumingFrom: 2)
		#expect(delivery.traceIsComplete)
		let requests: [HTTPRequest] = transport.requests.withLock { $0 }
		#expect(requests.map { $0.headers["Content-Range"] } == ["2-4", "4-4", nil])
	}

	/// 位移落在內容之外時從頭送，由站台指回位置，不會越界取內容。
	@Test(arguments: [-1, 6])
	private func `starts over when the offset is out of range`(offset: Int) async throws {
		let transport: QueuedTransport = .init(
			[
				.init(statusCode: 416, headers: ["Range": "0-3"]),
				.init(statusCode: 202, headers: ["Range": "0-5"]),
				.init(statusCode: 200)
			]
		)
		let delivery: JobReportDelivery = try await Self.deliver("hello", over: transport, resumingFrom: offset)
		#expect(delivery.traceIsComplete)
		let requests: [HTTPRequest] = transport.requests.withLock { $0 }
		#expect(requests.map { $0.headers["Content-Range"] } == ["0-4", "3-4", nil])
	}
}

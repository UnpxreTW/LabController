//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LabControllerKit
import Synchronization
import Testing

// MARK: - JobTracePusherTests

/// 跑的期間逐段推送 trace：位移怎麼走、什麼時候停。
private final class JobTracePusherTests {

	/// 依站台確認的位置逐段往後送，`Content-Range` 起點等於先前送出的總量。
	@Test
	private func `sends each new part from the confirmed offset`() async {
		let live: JobLiveTrace = .init()
		live.append("abc")
		let transport: QueuedTransport = .init([
			.init(statusCode: 202, headers: ["Range": "0-3"]),
			.init(statusCode: 403, headers: ["Job-Status": "canceled"]),
		])
		let rounds: Mutex<Int> = .init(0)
		let pusher: JobTracePusher = .init(
			client: .init(transport: transport),
			target: syntheticReportTarget,
			wait: { _ in
				let round: Int = rounds.withLock { value in
					value += 1
					return value
				}
				if round == 2 { live.append("def") }
			}
		)
		let outcome: JobTracePusher.Outcome = await Self.outcome(of: pusher, from: live)
		#expect(outcome.confirmedOffset == 3)
		#expect(outcome.ending == .aborted(statusCode: 403, jobStatus: "canceled"))
		let requests: [HTTPRequest] = transport.requests.withLock { $0 }
		#expect(requests.map(\.method) == ["PATCH", "PATCH"])
		#expect(requests.map { $0.headers["Content-Range"] } == ["0-2", "3-5"])
		#expect(requests.map { $0.body ?? .init() } == [Data("abc".utf8), Data("def".utf8)])
	}

	/// 送出失敗不停手，下一輪從同一個位移再送。
	@Test
	private func `retries the same offset after a transport failure`() async {
		let live: JobLiveTrace = .init()
		live.append("abc")
		let transport: QueuedTransport = .init([
			.init(statusCode: 500),
			.init(statusCode: 202, headers: ["Range": "0-3"]),
		])
		let pusher: JobTracePusher = .init(
			client: .init(transport: transport),
			target: syntheticReportTarget,
			wait: Self.cancelling(onRound: 3)
		)
		let outcome: JobTracePusher.Outcome = await Self.outcome(of: pusher, from: live)
		#expect(outcome.confirmedOffset == 3)
		#expect(outcome.ending == .cancelled)
		let requests: [HTTPRequest] = transport.requests.withLock { $0 }
		#expect(requests.map { $0.headers["Content-Range"] } == ["0-2", "0-2"])
	}

	/// 416 時改從站台給的位置續送。
	@Test
	private func `resumes from the offset the server reports on a mismatch`() async {
		let live: JobLiveTrace = .init()
		live.append("abc")
		let transport: QueuedTransport = .init([
			.init(statusCode: 416, headers: ["Range": "0-1"]),
			.init(statusCode: 202, headers: ["Range": "0-3"]),
		])
		let pusher: JobTracePusher = .init(
			client: .init(transport: transport),
			target: syntheticReportTarget,
			wait: Self.cancelling(onRound: 3)
		)
		let outcome: JobTracePusher.Outcome = await Self.outcome(of: pusher, from: live)
		#expect(outcome.confirmedOffset == 3)
		#expect(outcome.ending == .cancelled)
		let requests: [HTTPRequest] = transport.requests.withLock { $0 }
		#expect(requests.map { $0.headers["Content-Range"] } == ["0-2", "1-2"])
		#expect(requests.last?.body == Data("bc".utf8))
	}

	/// 站台給的位置超出本側現有的長度時停手：照猜的位置再送只會把同一段重複寫進站台的 log。
	@Test
	private func `stops when the server offset runs past the local content`() async {
		let live: JobLiveTrace = .init()
		live.append("abc")
		let transport: QueuedTransport = .init([.init(statusCode: 416, headers: ["Range": "0-10"])])
		let pusher: JobTracePusher = .init(
			client: .init(transport: transport),
			target: syntheticReportTarget,
			wait: Self.cancelling(onRound: 3)
		)
		let outcome: JobTracePusher.Outcome = await Self.outcome(of: pusher, from: live)
		#expect(outcome.confirmedOffset == 0)
		#expect(outcome.ending == .diverged)
		#expect(transport.requests.withLock { $0.count } == 1)
	}

	/// 不帶 `Job-Status` 的 403 同樣停手，狀態碼原樣交回給呼叫端判斷。
	@Test
	private func `reports a forbidden answer without a job status`() async {
		let live: JobLiveTrace = .init()
		live.append("abc")
		let transport: QueuedTransport = .init([.init(statusCode: 403)])
		let pusher: JobTracePusher = .init(
			client: .init(transport: transport),
			target: syntheticReportTarget,
			wait: Self.cancelling(onRound: 3)
		)
		let outcome: JobTracePusher.Outcome = await Self.outcome(of: pusher, from: live)
		#expect(outcome.confirmedOffset == 0)
		#expect(outcome.ending == .aborted(statusCode: 403, jobStatus: nil))
	}

	/// 狀態碼照常、只靠 `Job-Status` 叫停時，這一段已被收下，回報的位移包含它。
	@Test
	private func `counts the accepted part when the job status stops the push`() async {
		let live: JobLiveTrace = .init()
		live.append("abc")
		let stopped: HTTPResponse = .init(statusCode: 202, headers: ["Range": "0-3", "Job-Status": "failed"])
		let transport: QueuedTransport = .init([stopped])
		let pusher: JobTracePusher = .init(
			client: .init(transport: transport),
			target: syntheticReportTarget,
			wait: Self.cancelling(onRound: 3)
		)
		let outcome: JobTracePusher.Outcome = await Self.outcome(of: pusher, from: live)
		#expect(outcome.confirmedOffset == 3)
		#expect(outcome.ending == .aborted(statusCode: 202, jobStatus: "failed"))
	}

	/// 沒有新內容時不送任何請求。
	@Test
	private func `sends nothing while there is nothing new`() async {
		let transport: QueuedTransport = .init([.init(statusCode: 202)])
		let pusher: JobTracePusher = .init(
			client: .init(transport: transport),
			target: syntheticReportTarget,
			wait: Self.cancelling(onRound: 3)
		)
		let outcome: JobTracePusher.Outcome = await Self.outcome(of: pusher, from: .init())
		#expect(outcome.confirmedOffset == 0)
		#expect(outcome.ending == .cancelled)
		#expect(transport.requests.withLock { $0.isEmpty })
	}

	/// 間隔收在一秒到上限之間。
	@Test
	private func `clamps the interval`() {
		let client: JobRequestClient = .init(transport: QueuedTransport([]))
		#expect(JobTracePusher(client: client, target: syntheticReportTarget, interval: 0).interval == 1)
		let capped: JobTracePusher = .init(client: client, target: syntheticReportTarget, interval: 3_600)
		#expect(capped.interval == JobTracePusher.maximumInterval)
		let unusable: JobTracePusher = .init(client: client, target: syntheticReportTarget, interval: .nan)
		#expect(unusable.interval == JobTracePusher.defaultInterval)
	}

	/// 在一支獨立的 task 裡跑推送器：等待方式會取消它所在的 task，不能讓它取消到測試本身。
	///
	/// - Parameters:
	///   - pusher: 要跑的推送器。
	///   - live: 已放行的內容。
	/// - Returns: 推送器的結果。
	private static func outcome(of pusher: JobTracePusher, from live: JobLiveTrace) async -> JobTracePusher.Outcome {
		await Task { await pusher.run(from: live, logger: .init(label: "test")) }.value
	}

	/// 第 `round` 次等待時取消自己所在的那支 task，讓迴圈在下一個檢查點結束。
	///
	/// - Parameter round: 第幾次等待時取消。
	/// - Returns: 注入給推送器的等待方式。
	private static func cancelling(onRound round: Int) -> @Sendable (TimeInterval) async -> Void {
		let rounds: Mutex<Int> = .init(0)
		return { _ in
			let current: Int = rounds.withLock { value in
				value += 1
				return value
			}
			if current >= round { withUnsafeCurrentTask { $0?.cancel() } }
		}
	}
}

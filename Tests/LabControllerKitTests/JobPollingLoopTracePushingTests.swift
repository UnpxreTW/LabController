//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

@testable import LabControllerKit
import Foundation
import Logging
import Synchronization
import Testing

// MARK: - JobPollingLoopTracePushingTests

/// 跑 job 的期間把 log 逐段送上站台：送到哪裡、跑完從哪裡接、站台叫停時 job 怎麼辦。
private final class JobPollingLoopTracePushingTests {

	/// 組一圈迴圈：第一個步驟的輸出到站台之前每 5 毫秒推一次，到了之後停住、等迴圈把推送線收掉。
	///
	/// - Parameters:
	///   - server: 假站台。
	///   - backend: 執行後端。
	/// - Returns: 組好的迴圈；定期回報照預設間隔，測試期間不會送出。
	private static func loop(on server: TraceServer, backend: any ExecutionBackend) -> JobPollingLoop {
		.init(
			client: .init(transport: server),
			backend: backend,
			reporter: .init(client: .init(transport: server), wait: { _ in }),
			configuration: pollingLoopConfiguration,
			resendWait: { _ in },
			traceWait: { _ in
				let pause: Duration = server.content.contains("first-output") ? .seconds(3600) : .milliseconds(5)
				// `try?`：睡眠只會因收線的取消而中斷，醒來就結束。
				try? await Task.sleep(for: pause)
			}
		)
	}

	/// 前一個步驟的 log 在下一個步驟還沒跑完時就到了站台；跑完的回報從確認過的位移接，重送那一次也是。
	///
	/// - Parameter failures: 跑完之後，假站台對前幾次送來的 log 回應 500。
	@Test(arguments: [0, 1])
	private func `pushes finished steps while the job runs and resumes from there`(failures: Int) async throws {
		let server: TraceServer = .init(failuresAfterFirstStep: failures)
		let loop: JobPollingLoop = Self.loop(
			on: server,
			backend: SecondStepGatedBackend(waitingFor: server.receivedFirstStep)
		)
		// `try?`：領件或回寫拋錯與逾時同樣算沒有結果，由下面的 `#require` 判失敗。
		let cycle: JobCycle? = await within { try? await loop.poll(cursor: nil) } ?? nil
		let disposition: JobCycle.Disposition = try #require(cycle).disposition
		guard case let .handled(_, outcome, delivery) = disposition else {
			Issue.record("這一輪應該收下並經手了那件 job")
			return
		}
		#expect(outcome == .completed)
		#expect(delivery.traceIsComplete)
		#expect(server.mismatches == 0)
		#expect(server.content.components(separatedBy: "first-output").count == 2)
		#expect(server.content.components(separatedBy: "second-output").count == 2)
		#expect(server.content.contains("stage=finish"))
	}

	/// 站台拒收 log 並說 job 已取消時，跑到一半的那件 job 隨即停下，不等下一次定期回報。
	@Test
	private func `stops the running job when the server says it is canceled`() async throws {
		let server: TraceServer = .init(refusal: .init(statusCode: 403, headers: ["Job-Status": "canceled"]))
		// 取碼與第一個步驟照常跑完，第二個步驟停住。
		let backend: BlockingExecutionBackend = .init(inner: twoStepBackend(), passingThrough: 2)
		let loop: JobPollingLoop = Self.loop(on: server, backend: backend)
		// `try?`：領件或回寫拋錯與逾時同樣算沒有結果，由下面的 `#require` 判失敗。
		let cycle: JobCycle? = await within { try? await loop.poll(cursor: nil) } ?? nil
		backend.release()
		let disposition: JobCycle.Disposition = try #require(cycle).disposition
		guard case let .handled(_, outcome, delivery) = disposition else {
			Issue.record("這一輪應該收下並經手了那件 job")
			return
		}
		#expect(outcome == .systemFailed)
		#expect(delivery.acceptance == .aborted)
		#expect(backend.inner.destroyCount >= 1)
	}

	/// 站台拒收 log 卻沒說 job 的狀態時只停止推送：不按停止訊號，留一行不帶 token 的紀錄。
	@Test
	private func `keeps the job running when the refusal carries no job status`() async {
		let server: TraceServer = .init(refusal: .init(statusCode: 403))
		let loop: JobPollingLoop = Self.loop(on: server, backend: twoStepBackend())
		let live: JobLiveTrace = .init()
		live.append("first-output")
		let cancellation: StopSignal = .init()
		let lines: Mutex<[String]> = .init([])
		let pushing: Task<Int, Never> = loop.pushTrace(
			from: live,
			to: syntheticReportTarget,
			signaling: cancellation,
			logger: CapturingLogHandler.logger { _, line in lines.withLock { $0.append(line) } }
		)
		let confirmed: Int? = await within { await pushing.value }
		#expect(confirmed == 0)
		#expect(!cancellation.isStopped)
		#expect(lines.withLock { $0 } == ["job 7 live trace refused by the server (status 403)"])
	}
}

// MARK: - 測試輔助

/// 站台指派一件兩個步驟的 job；全為合成值。
private let assignedTwoStepJob: HTTPResponse = .init(
	statusCode: 201,
	body: .init(
		#"""
			{"id":7,"token":"synthetic-job-token",
			 "steps":[{"name":"script","script":["swift build"],"allow_failure":false},
			          {"name":"after_script","script":["swift test"],"allow_failure":false}],
			 "git_info":{"repo_url":"https://example.invalid/g/a.git","ref":"main","sha":"deadbeef"}}
			"""#.utf8
	)
)

/// 兩個步驟各印一個字樣的後端。
private func twoStepBackend() -> InMemoryExecutionBackend {
	.init(
		script: .init(
			handler: { command in
				guard let script: String = command.last else { return nil }
				if script.hasSuffix("step-0.sh") {
					return .init(command: command, exitCode: 0, standardOutput: .init("first-output".utf8))
				}
				if script.hasSuffix("step-1.sh") {
					return .init(command: command, exitCode: 0, standardOutput: .init("second-output".utf8))
				}
				return nil
			}
		)
	)
}

// MARK: - TraceServer

/// 照真站台的規矩收 log 的假站台：起點與已收到的長度不符就回 416 並給出正確位置。
///
/// 給了 `refusal` 時，帶著第一個步驟輸出的那一段一律以它回應。
private final class TraceServer: HTTPTransport, Sendable {

	fileprivate init(refusal: HTTPResponse? = nil, failuresAfterFirstStep: Int = 0) {
		self.refusal = refusal
		self.state = .init(.init(remainingFailures: failuresAfterFirstStep))
	}

	fileprivate var content: String {
		state.withLock { $0.text }
	}

	fileprivate var mismatches: Int {
		state.withLock { $0.mismatches }
	}

	/// 第一個步驟的輸出到了就開。
	fileprivate let receivedFirstStep: TestGate = .init()

	fileprivate func send(_ request: HTTPRequest) async throws -> HTTPResponse {
		if request.url.path.hasSuffix("/jobs/request") { return assignedTwoStepJob }
		guard request.method == "PATCH" else { return .init(statusCode: 200) }
		let body: Data = request.body ?? .init()
		if let refusal, Self.text(of: body).contains("first-output") { return refusal }
		let start: Int? = request.headers["Content-Range"]?.split(separator: "-").first.flatMap { Int($0) }
		let response: HTTPResponse = state.withLock { state in
			if state.hasFirstStep, state.remainingFailures > 0 {
				state.remainingFailures -= 1
				return .init(statusCode: 500)
			}
			guard start == state.content.count else {
				state.mismatches += 1
				return .init(statusCode: 416, headers: ["Range": "0-\(state.content.count)"])
			}
			state.content.append(body)
			return .init(statusCode: 202, headers: ["Range": "0-\(state.content.count)"])
		}
		if content.contains("first-output") { receivedFirstStep.open() }
		return response
	}

	private struct State {

		fileprivate var text: String {
			TraceServer.text(of: content)
		}

		fileprivate var hasFirstStep: Bool {
			text.contains("first-output")
		}

		fileprivate var content: Data = .init()

		fileprivate var mismatches: Int = 0

		fileprivate var remainingFailures: Int
	}

	private static func text(of data: Data) -> String {
		.init(bytes: data, encoding: .utf8) ?? ""
	}

	private let refusal: HTTPResponse?

	private let state: Mutex<State>
}

// MARK: - SecondStepGatedBackend

/// 第二個步驟要等指定的閘開了才跑完的後端；其餘照兩步驟後端。
private final class SecondStepGatedBackend: ExecutionBackend {

	fileprivate init(waitingFor gate: TestGate) {
		self.gate = gate
	}

	fileprivate func spawn(_ specification: GuestSpecification) async throws -> GuestIdentifier {
		try await inner.spawn(specification)
	}

	fileprivate func exec(_ command: [String], in guest: GuestIdentifier) async throws -> CommandResult {
		if command.last?.hasSuffix("step-1.sh") == true { await gate.wait() }
		return try await inner.exec(command, in: guest)
	}

	fileprivate func ps() async throws -> [GuestSummary] {
		try await inner.ps()
	}

	fileprivate func status(of guest: GuestIdentifier) async throws -> GuestSummary {
		try await inner.status(of: guest)
	}

	fileprivate func destroy(_ guest: GuestIdentifier) async throws {
		try await inner.destroy(guest)
	}

	private let inner: InMemoryExecutionBackend = twoStepBackend()

	private let gate: TestGate
}

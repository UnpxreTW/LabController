//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

@testable import LabControllerKit
import Foundation
import Testing

// MARK: - Fixtures

/// 以 `run` 宣告步驟的 job：`run` 是內含 JSON 的字串，同一包不帶 `steps`。
private let runKeywordPayload: String = #"""
	{"id":11,"token":"synthetic-job-token",
	 "run":"[{\"name\":\"hello\",\"script\":\"echo hello\"},{\"name\":\"bye\",\"script\":\"echo bye\"}]",
	 "git_info":{"repo_url":"https://example.invalid/g/a.git","ref":"main","sha":"deadbeef"}}
	"""#

/// 一般 job：帶 `steps`、沒有 `run`。
private let scriptPayload: String = #"""
	{"id":12,"token":"synthetic-job-token",
	 "steps":[{"name":"script","script":["swift build"],"allow_failure":false}],
	 "git_info":{"repo_url":"https://example.invalid/g/a.git","ref":"main","sha":"deadbeef"}}
	"""#

// MARK: - JobRunKeywordRefusalTests

/// 以 `run` 宣告步驟的 job 從解碼、收件到回寫的行為。
private final class JobRunKeywordRefusalTests {

	/// 帶 `run` 的 job 回寫成失敗，trace 上說得出是哪個關鍵字、該改用什麼。
	@Test
	private func `reports a run job as failed with the reason`() async throws {
		let transport: QueuedTransport = assigning(runKeywordPayload)
		let loop: JobPollingLoop = .init(
			client: .init(transport: transport),
			backend: InMemoryExecutionBackend(),
			reporter: .init(client: .init(transport: transport), wait: { _ in }),
			configuration: pollingLoopConfiguration
		)
		let cycle: JobCycle = try await loop.poll(cursor: nil)
		#expect(
			cycle.disposition == .refused(
				jobIdentifier: 11,
				delivery: .init(
					acceptance: .written,
					traceIsComplete: true,
					updateAttempts: 1
				)
			)
		)
		let requests: [HTTPRequest] = transport.requests.withLock { $0 }
		let last: HTTPRequest = try #require(requests.last)
		let update: [String: Any] = try requestBody(of: last)
		#expect(update["state"] as? String == "failed")
		#expect(update["failure_reason"] as? String == "script_failure")
		let trace: HTTPRequest = try #require(requests.first { $0.method == "PATCH" })
		let body: Data = try #require(trace.body)
		let text: String = .init(decoding: body, as: UTF8.self)
		#expect(text.contains("不支援 run"))
		#expect(text.contains("2 個步驟"))
		#expect(text.contains("改用 `script`"))
	}

	/// 一般 job 照常跑完、回寫成功。
	@Test
	private func `still runs a script job`() async throws {
		let transport: QueuedTransport = assigning(scriptPayload)
		let loop: JobPollingLoop = .init(
			client: .init(transport: transport),
			backend: InMemoryExecutionBackend(),
			reporter: .init(client: .init(transport: transport), wait: { _ in }),
			configuration: pollingLoopConfiguration
		)
		let cycle: JobCycle = try await loop.poll(cursor: nil)
		#expect(
			cycle.disposition == .handled(
				jobIdentifier: 12,
				outcome: .completed,
				delivery: .init(
					acceptance: .written,
					traceIsComplete: true,
					updateAttempts: 1
				)
			)
		)
		let last: HTTPRequest = try #require(transport.requests.withLock { $0.last })
		let update: [String: Any] = try requestBody(of: last)
		#expect(update["state"] as? String == "success")
	}

	/// 帶 `run` 的 job 只有一項缺口，數得出它宣告了幾步。
	@Test
	private func `refuses a run job for the keyword alone`() throws {
		let job: JobResponse = try decode(runKeywordPayload)
		#expect(job.runStepCount == 2)
		#expect(job.unreadableFields.isEmpty)
		guard case let .rejected(rejection) = JobAdmission.review(job) else {
			Issue.record("預期 rejected")
			return
		}
		#expect(rejection.features == [.runKeyword(stepCount: 2)])
	}

	/// `run` 直接送成陣列、或與 `steps` 同時出現，一樣拒收。
	@Test(arguments: [
		#""run":[{"name":"a"}]"#,
		#""run":"[{\"name\":\"a\"}]","steps":[{"name":"script","script":["make"]}]"#
	])
	private func `refuses other payloads that declare run steps`(_ fields: String) throws {
		let job: JobResponse = try decode(#"{"id":15,"token":"t",\#(fields)}"#)
		guard case let .rejected(rejection) = JobAdmission.review(job) else {
			Issue.record("預期 rejected")
			return
		}
		#expect(rejection.features == [.runKeyword(stepCount: 1)])
	}

	/// `run` 在但沒有宣告任何步驟時照收，不得只因為鍵存在就拒收。
	@Test(arguments: ["null", "\"\"", "\" \"", "\"null\"", "\"[]\"", "[]"])
	private func `accepts a job whose run declares nothing`(_ run: String) throws {
		let job: JobResponse = try decode(
			#"{"id":13,"token":"t","steps":[{"name":"script","script":["make"]}],"run":\#(run)}"#
		)
		#expect(job.runStepCount == 0)
		#expect(job.unreadableFields.isEmpty)
		guard case let .accepted(plan) = JobAdmission.review(job) else {
			Issue.record("預期 accepted")
			return
		}
		#expect(plan.steps.map(\.name) == ["script"])
	}

	/// `run` 的形狀讀不懂時擋下並指名欄位，整包仍解得出來。
	@Test(arguments: ["\"not json\"", "\"{}\"", "42", "{}"])
	private func `refuses a job whose run is unreadable`(_ run: String) throws {
		let job: JobResponse = try decode(#"{"id":14,"token":"t","run":\#(run)}"#)
		#expect(job.unreadableFields == ["run"])
		guard case let .rejected(rejection) = JobAdmission.review(job) else {
			Issue.record("預期 rejected")
			return
		}
		#expect(rejection.features == [.unreadablePayloadField(name: "run")])
	}

	/// 解一份 job payload。
	///
	/// - Parameter json: payload 的 JSON 本體。
	/// - Returns: 解出的 job。
	/// - Throws: 解不出來時拋出。
	private func decode(_ json: String) throws -> JobResponse {
		try JSONDecoder().decode(JobResponse.self, from: Data(json.utf8))
	}

	/// 先指派一件 job、其餘請求一律回 200 的傳輸。
	///
	/// - Parameter payload: 指派那一次回應的 JSON 本體。
	/// - Returns: 排好回應的假傳輸。
	private func assigning(_ payload: String) -> QueuedTransport {
		.init([.init(statusCode: 201, body: .init(payload.utf8)), .init(statusCode: 200)])
	}
}

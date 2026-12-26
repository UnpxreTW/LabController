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

private final class JobMissingStepsRefusalTests {

	/// 沒有步驟的 job 回寫成失敗，trace 上說得出原因，而且沒有開過執行環境。
	@Test
	private func `reports a job without steps as failed with the reason`() async throws {
		let payload: String = #"""
			{"id":21,"token":"synthetic-job-token","steps":[],
			 "git_info":{"repo_url":"https://example.invalid/g/a.git","ref":"main","sha":"deadbeef"}}
			"""#
		let transport: QueuedTransport = .init(
			[.init(statusCode: 201, body: .init(payload.utf8)), .init(statusCode: 200)]
		)
		let backend: InMemoryExecutionBackend = .init()
		let loop: JobPollingLoop = .init(
			client: .init(transport: transport),
			backend: backend,
			reporter: .init(client: .init(transport: transport), wait: { _ in }),
			configuration: pollingLoopConfiguration
		)
		let cycle: JobCycle = try await loop.poll(cursor: nil)
		#expect(
			cycle.disposition == .refused(
				jobIdentifier: 21,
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
		#expect(text.contains("沒有任何步驟"))
		// 開過又焚毀的環境不會留在清單裡，兩個都要看。
		#expect(backend.destroyCount == 0)
		#expect(try await backend.ps().isEmpty)
	}

	/// `steps` 缺席、為 null、為空清單都算沒有步驟；`run` 在但沒宣告任何步驟時也一樣。
	@Test(
		arguments: [
			#"{"id":22,"token":"t"}"#,
			#"{"id":22,"token":"t","steps":null}"#,
			#"{"id":22,"token":"t","steps":[]}"#,
			#"{"id":22,"token":"t","steps":[],"run":"[]"}"#,
			#"{"id":22,"token":"t","run":null}"#
		]
	)
	private func `refuses a job that declares no steps`(_ payload: String) throws {
		#expect(try refusedFeatures(payload) == [.missingSteps])
	}

	/// `steps` 或 `run` 讀不懂時只報讀不懂的那個欄位，不另外說它沒有步驟。
	@Test(
		arguments: [
			(#""steps":"make""#, "steps"),
			(#""steps":[],"run":42"#, "run")
		]
	)
	private func `reports only the unreadable field`(_ fields: String, _ name: String) throws {
		let features: [UnsupportedJobFeature] = try refusedFeatures(#"{"id":23,"token":"t",\#(fields)}"#)
		#expect(features == [.unreadablePayloadField(name: name)])
	}

	/// 讀不懂的是別的欄位時，沒有步驟這件事照樣要列出來。
	@Test
	private func `reports missing steps next to an unrelated unreadable field`() throws {
		let features: [UnsupportedJobFeature] = try refusedFeatures(#"{"id":24,"token":"t","cache":{"key":"k"}}"#)
		#expect(features == [.unreadablePayloadField(name: "cache"), .missingSteps])
	}

	/// 解一份 job payload，取出它被拒收的原因。
	///
	/// - Parameter json: payload 的 JSON 本體。
	/// - Returns: 拒收的每一項缺口；照收時記一筆測試失敗並回空清單。
	/// - Throws: 解不出來時拋出。
	private func refusedFeatures(_ json: String) throws -> [UnsupportedJobFeature] {
		let job: JobResponse = try JSONDecoder().decode(JobResponse.self, from: Data(json.utf8))
		guard case let .rejected(rejection) = JobAdmission.review(job) else {
			Issue.record("預期 rejected")
			return []
		}
		return rejection.features
	}
}

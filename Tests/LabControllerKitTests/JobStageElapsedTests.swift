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

// MARK: - JobStageElapsedTests

/// 分段時間表從跑 job 那一層一路帶到紀錄那一行。
private final class JobStageElapsedTests {

	/// 一件跑成的 job 的處置。
	private let handled: JobCycle.Disposition = .handled(
		jobIdentifier: 7,
		outcome: .completed,
		delivery: .init(acceptance: .written, traceIsComplete: true, updateAttempts: 1)
	)

	/// 結果帶著每一段的段名與秒數，依發生順序，秒數從時間原點起算。
	@Test
	private func `carries the stage timeline in the report`() async {
		let plan: JobPlan = .init(
			jobIdentifier: 1,
			git: .init(repoURL: "https://gitlab.example/group/project.git", ref: "main", sha: "deadbeef"),
			steps: [.init(name: "build", script: ["swift build"])],
			timeoutSeconds: 600
		)
		let clock: SteppingClock = .init(step: 7)
		let report: JobRunReport = await JobRunner(backend: InMemoryExecutionBackend(), now: clock.now)
			.run(plan, on: pollingLoopConfiguration.image)
		#expect(report.stages == [
			.init(stage: "workspace", elapsed: 0),
			.init(stage: "guest", elapsed: 7),
			.init(stage: "checkout", elapsed: 14),
			.init(stage: "step[0]", elapsed: 21),
			.init(stage: "finish", elapsed: 28)
		])
	}

	/// 步驟之間發現已到時間上限而收掉的 job，時間表照樣帶出來。
	@Test
	private func `carries the stage timeline of a job that runs out of time`() async {
		let plan: JobPlan = .init(
			jobIdentifier: 1,
			steps: [.init(name: "build", script: ["swift build"])],
			timeoutSeconds: 60
		)
		let clock: SteppingClock = .init(step: 45)
		let report: JobRunReport = await JobRunner(backend: InMemoryExecutionBackend(), now: clock.now)
			.run(plan, on: pollingLoopConfiguration.image)
		#expect(report.outcome == .timeout)
		#expect(report.stages == [
			.init(stage: "workspace", elapsed: 0),
			.init(stage: "guest", elapsed: 45),
			.init(stage: "finish", elapsed: 135)
		])
	}

	/// 命令送不進環境而收掉的 job，時間表照樣帶出來。
	@Test
	private func `carries the stage timeline when the environment fails`() async {
		let plan: JobPlan = .init(
			jobIdentifier: 1,
			steps: [.init(name: "build", script: ["swift build"])],
			timeoutSeconds: 600
		)
		let report: JobRunReport = await JobRunner(backend: FailingExecutionBackend())
			.run(plan, on: pollingLoopConfiguration.image)
		#expect(report.outcome == .systemFailed)
		#expect(report.stages.map(\.stage) == ["workspace", "guest", "step[0]", "finish"])
	}

	/// job 跑完、環境卻焚毀不掉時，時間表照樣帶出來。
	@Test
	private func `carries the stage timeline when the guest cannot be destroyed`() async {
		let backend: InMemoryExecutionBackend = .init(script: .init(destroyError: .backendUnavailable(detail: "gone")))
		let plan: JobPlan = .init(
			jobIdentifier: 1,
			steps: [.init(name: "build", script: ["swift build"])],
			timeoutSeconds: 600
		)
		let report: JobRunReport = await JobRunner(backend: backend).run(plan, on: pollingLoopConfiguration.image)
		#expect(report.trace.contains("環境沒能焚毀"))
		#expect(report.stages.map(\.stage) == ["workspace", "guest", "step[0]", "finish"])
	}

	/// 併入上傳結果不會把時間表弄丟，上傳成功與失敗兩條路都是。
	@Test(arguments: [false, true])
	private func `keeps the stage timeline when merging the upload result`(hasFailed: Bool) {
		let stages: [JobStageTiming] = [.init(stage: "workspace", elapsed: 0), .init(stage: "finish", elapsed: 3)]
		let report: JobRunReport = .init(outcome: .completed, exitCode: 0, stages: stages)
		let merged: JobRunReport = JobArtifactUploadSummary(hasFailed: hasFailed).applied(to: report)
		#expect(merged.outcome == (hasFailed ? .jobFailed : .completed))
		#expect(merged.stages == stages)
	}

	/// 紀錄那一行在既有欄位之後接上各段的秒數，既有欄位的寫法與順序不變。
	@Test
	private func `appends the stage seconds to the outcome line`() {
		let cycle: JobCycle = .init(
			disposition: handled,
			cursor: nil,
			stages: [
				.init(stage: "workspace", elapsed: 0),
				.init(stage: "guest", elapsed: 41.2068),
				.init(stage: "step[0]", elapsed: 43.5),
				.init(stage: "finish", elapsed: 1098.004)
			]
		)
		#expect(
			JobPollingLoop.summary(of: cycle)
				== "job 7 outcome=completed acceptance=written traceComplete=true "
				+ "stageElapsed=workspace:0.000,guest:41.207,step[0]:43.500,finish:1098.004"
		)
	}

	/// 沒有任何一段可寫時整欄不寫，那一行與沒有這個欄位時一字不差。
	@Test
	private func `leaves the outcome line unchanged without stages`() {
		#expect(
			JobPollingLoop.summary(of: .init(disposition: handled, cursor: nil))
				== "job 7 outcome=completed acceptance=written traceComplete=true"
		)
	}

	/// 真的跑過一件 job 之後，迴圈寫出的那一行帶著它的每一段，秒數與 trace 上的相同。
	@Test
	private func `logs the stages of the job it just ran`() async throws {
		let transport: QueuedTransport = .init([assignedJob, .init(statusCode: 200)])
		let lines: Mutex<[String]> = .init([])
		let loop: JobPollingLoop = .init(
			client: .init(transport: transport),
			backend: InMemoryExecutionBackend(),
			reporter: .init(client: .init(transport: transport), wait: { _ in }),
			configuration: pollingLoopConfiguration
		)
		let logger: Logger = CapturingLogHandler.logger { _, line in lines.withLock { $0.append(line) } }
		await loop.run(stopAfterFirstJob: true, isStopped: { false }, logger: logger)
		let line: String = try #require(lines.withLock { $0.first { $0.contains("outcome=") } })
		let request: HTTPRequest = try #require(transport.requests.withLock { $0.first { $0.method == "PATCH" } })
		let body: Data = try #require(request.body)
		let trace: String = try #require(String(bytes: body, encoding: .utf8))
		let expected: [String] = trace.split(separator: "\n")
			.filter { $0.hasPrefix("[lab_controller] stage=") }
			.map { row in
				let fields: [Substring] = row.split(separator: " ")
				return "\(fields[1].dropFirst("stage=".count)):\(fields[3].dropFirst("elapsed=".count).dropLast())"
			}
		#expect(expected.count == 5)
		#expect(line.hasSuffix(" stageElapsed=\(expected.joined(separator: ","))"))
	}
}

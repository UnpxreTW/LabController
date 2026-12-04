//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
import Logging
import Synchronization
import Testing
@testable import LabControllerKit

/// 等一件可能永遠停住的工作，最多等 `limit`；逾時回 nil。
///
/// 工作跑在另一顆 Task 裡、與一段睡眠賽跑：停住的工作不吃取消，直接 `await` 它的話，測試時限
/// 到了也收不掉，整個測試行程跟著停住。逾時之後那顆 Task 留著不管，行程結束時一併收掉。
private func within<Value: Sendable>(
	_ limit: Duration = .seconds(30),
	_ work: @escaping @Sendable () async -> Value
) async -> Value? {
	let result: Mutex<Value?> = .init(nil)
	let done: TestGate = .init()
	Task {
		let value: Value = await work()
		result.withLock { $0 = value }
		done.open()
	}
	let timer: Task<Void, Never> = .init {
		// `try?`：睡眠只會因取消而中斷，那時工作已經先回來了，開閘也無害。
		try? await Task.sleep(for: limit)
		done.open()
	}
	await done.wait()
	timer.cancel()
	return result.withLock { $0 }
}

// MARK: - JobRunnerGuestStartTests

/// 開環境那一段卡住時的三條看門線；與等容量、執行中那幾條分檔，各自看得完。
///
/// 會停住的那幾步都經 ``within(_:_:)`` 等：放手那一段若沒做成，`run` 會停在開環境那一等裡、永遠
/// 回不來，這時要的是這一則轉紅，而不是整個測試行程卡住。
private final class JobRunnerGuestStartTests {

	/// 測試共用的基底。
	private let image: GuestImage = .alias("ci-linux")

	/// 測試共用的計畫；只有一個步驟，開環境卡住時一個都不會跑。
	private func plan(_ jobIdentifier: Int) -> JobPlan {
		.init(jobIdentifier: jobIdentifier, steps: [.init(name: "script", script: ["swift build"])], timeoutSeconds: 600)
	}

	/// 開環境卡住時收到停止訊號、寬限也用完：不再等它回來，以環境層失敗收場。
	@Test
	private func `gives up starting a guest once the stop grace runs out`() async throws {
		let backend: StallingSpawnBackend = .init()
		let lines: Mutex<[String]> = .init([])
		let levels: Mutex<[Logger.Level]> = .init([])
		// 寬限用完的時機由測試給：開環境的請求一送進來就算用完。
		let runner: JobRunner = .init(
			backend: backend,
			abortAfterStop: { await backend.untilSpawnStarted() },
			logger: CapturingLogHandler.logger { level, line in
				lines.withLock { $0.append(line) }
				levels.withLock { $0.append(level) }
			}
		)
		let job: JobPlan = plan(11)
		let base: GuestImage = image
		let report: JobRunReport = try #require(await within { await runner.run(job, on: base) })
		#expect(report.outcome == .systemFailed)
		#expect(report.failureReason == .runnerSystemFailure)
		#expect(report.trace.contains("開執行環境的期間收到停止訊號"))
		let warnings: [String] = messages(at: .warning, levels: levels.withLock { $0 }, lines: lines.withLock { $0 })
		#expect(warnings == ["job 11 gave up starting a guest after the stop grace"])
		// 一個步驟都沒跑：放手發生在環境交到手上之前。
		#expect(backend.inner.executedCommands.isEmpty)
		backend.release()
	}

	/// 開環境卡住時站台取消了這件 job：不再等它回來，以環境層失敗收場。
	@Test
	private func `gives up starting a guest once the server cancels the job`() async throws {
		let backend: StallingSpawnBackend = .init()
		let lines: Mutex<[String]> = .init([])
		let levels: Mutex<[Logger.Level]> = .init([])
		let runner: JobRunner = .init(
			backend: backend,
			abortWhenCanceled: { await backend.untilSpawnStarted() },
			logger: CapturingLogHandler.logger { level, line in
				lines.withLock { $0.append(line) }
				levels.withLock { $0.append(level) }
			}
		)
		let job: JobPlan = plan(12)
		let base: GuestImage = image
		let report: JobRunReport = try #require(await within { await runner.run(job, on: base) })
		#expect(report.outcome == .systemFailed)
		#expect(report.failureReason == .runnerSystemFailure)
		#expect(report.trace.contains("開執行環境的期間站台取消了這件 job"))
		// 與停止寬限那一行分得開：事後要查得出這件 job 是誰收掉的。
		#expect(!report.trace.contains("收到停止訊號"))
		let warnings: [String] = messages(at: .warning, levels: levels.withLock { $0 }, lines: lines.withLock { $0 })
		#expect(warnings == ["job 12 was canceled by the server while starting a guest"])
		#expect(backend.inner.executedCommands.isEmpty)
		backend.release()
	}

	/// 開環境卡住時這件 job 的時間預算用完：以逾時收場，而不是環境層失敗。
	@Test
	private func `times out while a guest is still starting`() async throws {
		let backend: StallingSpawnBackend = .init()
		let runner: JobRunner = .init(
			backend: backend,
			waitUntilDeadline: { _ in await backend.untilSpawnStarted() }
		)
		let job: JobPlan = plan(13)
		let base: GuestImage = image
		let report: JobRunReport = try #require(await within { await runner.run(job, on: base) })
		#expect(report.outcome == .timeout)
		#expect(report.failureReason == .jobExecutionTimeout)
		#expect(report.exitCode == nil)
		#expect(report.trace.contains("開執行環境的期間已達本次 job 的時間上限（600 秒）"))
		#expect(backend.inner.executedCommands.isEmpty)
		backend.release()
	}

	/// 放手之後那一次開環境仍把環境開了起來：它一回來就被焚毀，不留在後端上。
	///
	/// 對面不知道本側已經放手，請求照樣跑完；識別碼要等它回來才拿得到，所以收它的時機只能是
	/// 「回來的那一刻」。
	@Test
	private func `destroys a guest that comes up after the job gave up`() async throws {
		let backend: StallingSpawnBackend = .init()
		let runner: JobRunner = .init(
			backend: backend,
			abortWhenCanceled: { await backend.untilSpawnStarted() }
		)
		let job: JobPlan = plan(14)
		let base: GuestImage = image
		let report: JobRunReport = try #require(await within { await runner.run(job, on: base) })
		#expect(report.outcome == .systemFailed)
		// 放手的那一刻環境還沒交出來，也就還沒有東西可收。
		#expect(backend.inner.destroyCount == 0)
		backend.release()
		try #require(await within { await backend.untilDestroyed() } != nil)
		#expect(backend.inner.destroyCount == 1)
		#expect(try await backend.ps().isEmpty)
		#expect(backend.inner.executedCommands.isEmpty)
	}

	/// 開環境那一段的預算從這件 job 的時間原點算，給的是整份宣告值。
	///
	/// 數字寫死才擋得住「多問一次時鐘、從開環境那一刻算」這種寫法：每問一次走 20 秒的時鐘下，
	/// 那樣算會少掉一步。取消排在預算被問到之後，job 於是停在開環境那一段、看門線那一邊不會被問到。
	@Test
	private func `measures the start budget from the job start`() async throws {
		let backend: StallingSpawnBackend = .init()
		let budget: TestGate = .init()
		let asked: TestGate = .init()
		let waited: Mutex<[Duration]> = .init([])
		let clock: SteppingClock = .init(step: 20)
		let runner: JobRunner = .init(
			backend: backend,
			abortWhenCanceled: { await asked.wait() },
			waitUntilDeadline: { remaining in
				waited.withLock { $0.append(remaining) }
				asked.open()
				await budget.wait()
			},
			now: clock.now
		)
		let job: JobPlan = plan(15)
		let base: GuestImage = image
		let report: JobRunReport = try #require(await within { await runner.run(job, on: base) })
		#expect(report.outcome == .systemFailed)
		#expect(waited.withLock { $0 } == [.seconds(600)])
		backend.release()
		// 放掉停在等待裡的那一份，否則它會留到整個測試行程結束。
		budget.open()
	}

	/// 開環境那一段的預算等待全程只起一份：容量不足再開一次時，接的是同一份。
	///
	/// 每一次開環境各起一份的話，等容量用掉的時間不算數，卡在第二次開環境裡時又是一整份預算，
	/// 實際上限接近宣告值的兩倍。
	@Test
	private func `shares one start budget across every attempt`() async {
		let asked: Mutex<Int> = .init(0)
		let budget: TestGate = .init()
		let runner: JobRunner = .init(
			backend: InMemoryExecutionBackend(),
			waitUntilDeadline: { _ in
				asked.withLock { $0 += 1 }
				await budget.wait()
			}
		)
		let finished: JobRunner.FinishedRun = .init()
		let startedAt: Date = .init(timeIntervalSince1970: 1_800_000_000)
		let deadline: Date = startedAt.addingTimeInterval(600)
		let first: Task<Void, Never> = runner.deadlineWhileStarting(before: deadline, from: startedAt, progress: finished)
		let second: Task<Void, Never> = runner.deadlineWhileStarting(before: deadline, from: startedAt, progress: finished)
		#expect(first == second)
		budget.open()
		await second.value
		#expect(asked.withLock { $0 } == 1)
	}
}

// MARK: - 測試輔助

/// 開環境的請求送進去就停在那裡、直到測試放行才把環境交出來的後端。
///
/// 真實後端的開環境要等到環境可以收命令才回，後端忙或開機卡住時這一等可以很久，而它不吃 Task
/// 取消。請求停住之後再也不會自己回來，看門那一邊於是穩定地先到——測試不必靠時間長短分勝負。
/// 放行之後交出來的是一台真的登記在記帳後端裡的環境，對應「對面照樣把環境開了起來」。
///
/// - Important: 用完必須呼叫 ``release()``，否則那一顆停住的 Task 會留到整個測試行程結束。
private final class StallingSpawnBackend: ExecutionBackend {

	/// 以記帳用的後端建立。
	///
	/// - Parameter inner: 放行之後真正開環境、並記下其餘四個動作的後端。
	fileprivate init(inner: InMemoryExecutionBackend = .init()) {
		self.inner = inner
	}

	/// 記帳與其餘四個動作都交給它。
	fileprivate let inner: InMemoryExecutionBackend

	/// 等到開環境的請求真的送進來為止；放手的時機要落在開環境的期間，這是那個錨。
	fileprivate func untilSpawnStarted() async {
		await spawnStarted.wait()
	}

	/// 等到有一台環境被焚毀為止；放手之後晚到的那一台由背景收掉，測試靠它知道收完了沒。
	fileprivate func untilDestroyed() async {
		await destroyed.wait()
	}

	/// 放行停住的那一次開環境；它隨即交出一台環境。
	fileprivate func release() {
		released.open()
	}

	/// 通知「請求已經送進來了」，停住等測試放行，再交出一台環境。
	fileprivate func spawn(_ specification: GuestSpecification) async throws -> GuestIdentifier {
		spawnStarted.open()
		await released.wait()
		return try await inner.spawn(specification)
	}

	/// 照常跑命令，交給記帳用的後端。
	fileprivate func exec(_ command: [String], in guest: GuestIdentifier) async throws -> CommandResult {
		try await inner.exec(command, in: guest)
	}

	/// 照常列環境，交給記帳用的後端。
	fileprivate func ps() async throws -> [GuestSummary] {
		try await inner.ps()
	}

	/// 照常查環境狀態，交給記帳用的後端。
	fileprivate func status(of guest: GuestIdentifier) async throws -> GuestSummary {
		try await inner.status(of: guest)
	}

	/// 焚毀環境，交給記帳用的後端，完成後開「焚毀過了」那道閘。
	fileprivate func destroy(_ guest: GuestIdentifier) async throws {
		try await inner.destroy(guest)
		destroyed.open()
	}

	/// 開環境的請求送進來時開。
	private let spawnStarted: TestGate = .init()

	/// 測試放行停住的開環境時開。
	private let released: TestGate = .init()

	/// 有一台環境焚毀完成時開。
	private let destroyed: TestGate = .init()
}

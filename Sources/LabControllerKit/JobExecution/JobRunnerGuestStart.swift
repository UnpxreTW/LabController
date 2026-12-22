//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
import Logging

/// ``JobRunner`` 開環境的那一段：後端沒有餘裕時的重試，以及與停止寬限、站台取消、時間預算的賽跑。
///
/// 與 ``JobRunner`` 本體分開擺的理由同 ``JobRunner/RunRace``：本體已經很長，而這一段自成一場
/// 競賽，擺在一起時讀的人得在兩場競賽之間來回對照。
///
/// **為什麼這一段也要賽跑**：``ExecutionBackend/spawn(_:)`` 要等到環境可以收命令才回，後端忙或
/// 開機卡住時這一等可以很久，而且不是每個後端都能在取消時撤回它。開環境這一段若只在兩次開環境
/// 之間看停止訊號，卡在這一等裡的行程聽不到喊停、站台取消與時間預算，只能等後端自己回來，或被
/// 服務管理器強殺。
extension JobRunner {

	/// 開環境那一段的四種收法。
	internal enum GuestStart {

		/// 環境開起來了。
		case started(GuestIdentifier)

		/// 收到停止訊號、寬限也用完了。
		case stopped

		/// 站台取消了這件 job。
		case canceled

		/// 這件 job 的時間預算用完了。
		case outOfTime
	}

	/// 開一個環境把這件 job 跑完；後端說沒有餘裕時等一等再開一次。
	///
	/// 重試只在「環境還沒開起來」的那一段有效：進去過就表示步驟可能已經跑了（甚至已經推了東西
	/// 出去），那之後整件重來會做第二次。
	///
	/// - Parameters:
	///   - plan: 消化過的 payload。
	///   - workspace: 已鋪好的檔案樹。
	///   - specification: 環境規格。
	///   - deadline: 這件 job 的時間上限。
	///   - startedAt: 這件 job 的時間原點；開環境那一段據它算還剩多少預算。
	///   - trace: 抄本。
	/// - Returns: 這次的結果；開不起來也是一份結果、不拋。
	internal func runInGuest(
		_ plan: JobPlan,
		in workspace: JobWorkspace,
		as specification: GuestSpecification,
		before deadline: Date,
		from startedAt: Date,
		recording trace: TraceRecorder
	) async -> JobRunReport {
		// 跑完的結果先放在這裡，才不會被收拾階段的錯蓋掉：`withGuest` 在工作正常結束、焚毀卻失敗
		// 時拋的是焚毀那個錯，而那時 job 其實已經跑完了。把一件已經做完（甚至已經推了東西出去）的
		// job 回報成「環境錯、可重試」，站台端會整件重跑一次。
		let finished: FinishedRun = .init()
		// 離開這裡＝環境開起來了或已經放手，兩種情況都不再需要那份寬限與開環境那一段預算的等待。
		defer {
			finished.startDeadline?.cancel()
			finished.stopGrace?.cancel()
		}
		while true {
			do {
				return try await withGuestOrAbort(
					plan,
					as: specification,
					before: deadline,
					from: startedAt,
					recording: trace,
					progress: finished
				) { guest in
					// 進到這裡＝環境開起來了，容量那條重試線到此為止。
					finished.entered = true
					if finished.hasWaitedForCapacity { trace.write("已經等到容量，開始跑這件 job。") }
					// 這一刻取一次、兩處用：時間表上「環境開起來」那一段的起點，同時也是看門線算
					// 剩餘預算的基準。各取一次會讓兩者差一小段，而時鐘是注入的、多問一次就多走一步。
					let enteredAt: Date = now()
					trace.mark("guest", at: enteredAt)
					let report: JobRunReport = try await runOrAbort(
						plan,
						in: workspace,
						on: guest,
						before: deadline,
						from: enteredAt,
						recording: trace,
						progress: finished
					)
					finished.report = report
					return report
				}
			} catch {
				guard
					!finished.entered,
					Self.isCapacityUnavailable(error),
					await waitBeforeAnotherGuest(plan, before: deadline, recording: trace, progress: finished)
				else { return report(after: error, plan, recording: trace, progress: finished) }
			}
		}
	}

	/// 開一個環境、跑完給定的工作、無論結果如何都把它焚毀；開環境那一段等不下去時就地放手。
	///
	/// 開起來之後的收拾與錯誤取捨照 ``ExecutionBackend/withGuest(_:do:)``：工作拋出時拋工作的錯、
	/// 工作正常結束而焚毀失敗時拋焚毀的錯。
	///
	/// - Parameters:
	///   - plan: 消化過的 payload。
	///   - specification: 環境規格。
	///   - deadline: 這件 job 的時間上限。
	///   - startedAt: 這件 job 的時間原點；開環境那一段據它算預算。
	///   - trace: 抄本。
	///   - finished: 跑到哪裡了；停止寬限與開環境那一段的預算等待存在它身上。
	///   - body: 環境開起來之後要做的事。
	/// - Returns: `body` 的回傳值；開環境那一段放手時為就地收成的那一份結果。
	/// - Throws: 開環境拋出的錯（含「當下沒有餘裕」，由呼叫端決定要不要再開一次）、`body` 拋出
	///   的錯，以及 `body` 正常結束時焚毀的錯。
	internal func withGuestOrAbort(
		_ plan: JobPlan,
		as specification: GuestSpecification,
		before deadline: Date,
		from startedAt: Date,
		recording trace: TraceRecorder,
		progress finished: FinishedRun,
		do body: (GuestIdentifier) async throws -> JobRunReport
	) async throws -> JobRunReport {
		let guest: GuestIdentifier
		switch try await startGuest(plan, as: specification, before: deadline, from: startedAt, progress: finished) {
		case let .started(started):
			guest = started
		case .stopped:
			trace.write("開執行環境的期間收到停止訊號，寬限已用完，這件 job 不再開始。")
			logger.log(level: .warning, "job \(plan.jobIdentifier) gave up starting a guest after the stop grace")
			return report(plan, outcome: .systemFailed, reason: .runnerSystemFailure, exitCode: nil, trace: trace)
		case .canceled:
			trace.write("開執行環境的期間站台取消了這件 job，不再開始。")
			logger.log(level: .warning, "job \(plan.jobIdentifier) was canceled by the server while starting a guest")
			return report(plan, outcome: .systemFailed, reason: .runnerSystemFailure, exitCode: nil, trace: trace)
		case .outOfTime:
			trace.write("開執行環境的期間已達本次 job 的時間上限（\(plan.timeoutSeconds) 秒），這件 job 不再開始。")
			logger.log(level: .warning, "job \(plan.jobIdentifier) ran out of its time limit while starting a guest")
			// 收成逾時而不是環境層失敗：這件 job 的預算確實用完了，而站台端對兩者的重試政策不同。
			return report(plan, outcome: .timeout, reason: .jobExecutionTimeout, exitCode: nil, trace: trace)
		}
		let value: JobRunReport
		do {
			value = try await body(guest)
		} catch {
			// `try?` 的理由同 `ExecutionBackend.withGuest`：呼叫端當下要看的是工作自己的那個錯。
			try? await backend.destroy(guest)
			throw error
		}
		try await backend.destroy(guest)
		return value
	}

	/// 開一個環境，或在停止寬限、站台取消、時間預算任一邊先到時放手。
	///
	/// - Important: **放手不等於那一次開環境就此作廢**：請求多半已經送到後端，後端照樣可能把環境
	///   開起來，而識別碼要等它回來才拿得到。能撤回的後端就撤回，撤不回來的留著繼續等，回來的環境
	///   當場焚毀（見 ``giveUp(on:for:)``）。
	///
	/// - Parameters:
	///   - plan: 消化過的 payload。
	///   - specification: 環境規格。
	///   - deadline: 這件 job 的時間上限。
	///   - startedAt: 這件 job 的時間原點。
	///   - finished: 跑到哪裡了；停止寬限與預算等待都取它身上那一份。
	/// - Returns: 開起來的環境，或放手的原因。
	/// - Throws: 開環境拋出的錯。
	private func startGuest(
		_ plan: JobPlan,
		as specification: GuestSpecification,
		before deadline: Date,
		from startedAt: Date,
		progress finished: FinishedRun
	) async throws -> GuestStart {
		let backend: any ExecutionBackend = backend
		// 時間上限隨 task-local 交給後端：排隊等席位的後端要據它決定最多等多久（見
		// `GuestStartDeadline`）。這個 Task 是在設值期間建的，繼承得到這個值。
		let spawning: Task<GuestIdentifier, any Error> = GuestStartDeadline.$current.withValue(deadline) {
			.init { try await backend.spawn(specification) }
		}
		let race: RunRace = .init()
		let spawned: Task<Void, Never> = .init {
			// 成敗都算這一邊走完：結果在收場之後由 `spawning.value` 原樣取回。
			_ = try? await spawning.value
			race.settle(.ranToEnd)
		}
		// 寬限取全程共用的那一份（理由見 `grace(waiting:progress:)`）。
		let stopWatching: Task<Void, Never>? = abortAfterStop.map { abortAfterStop in
			let stopGrace: Task<Void, Never> = grace(waiting: abortAfterStop, progress: finished)
			return .init {
				await stopGrace.value
				guard !Task.isCancelled else { return }
				race.settle(.aborted)
			}
		}
		let cancelWatching: Task<Void, Never>? = abortWhenCanceled.map { abortWhenCanceled in
			.init {
				await abortWhenCanceled()
				guard !Task.isCancelled else { return }
				race.settle(.canceled)
			}
		}
		let startDeadline: Task<Void, Never> = deadlineWhileStarting(before: deadline, from: startedAt, progress: finished)
		let deadlineWatching: Task<Void, Never> = .init {
			await startDeadline.value
			guard !Task.isCancelled else { return }
			race.settle(.timedOut)
		}
		defer {
			deadlineWatching.cancel()
			cancelWatching?.cancel()
			stopWatching?.cancel()
			spawned.cancel()
		}
		switch await race.outcome() {
		case .ranToEnd:
			return .started(try await spawning.value)
		case .aborted:
			giveUp(on: spawning, for: plan)
			return .stopped
		case .canceled:
			giveUp(on: spawning, for: plan)
			return .canceled
		case .timedOut:
			giveUp(on: spawning, for: plan)
			return .outOfTime
		}
	}

	/// 取開環境那一段全程共用的預算等待；還沒起過才起。
	///
	/// 只起一份、從時間原點算：等容量的那幾輪吃的也是這份預算，每一次開環境各起一份就是每一次
	/// 從頭算起。不在這裡多問一次時鐘：時間原點與上限本來就是同一刻取的，差值即剩下的全部預算。
	///
	/// - Parameters:
	///   - deadline: 這件 job 的時間上限。
	///   - startedAt: 這件 job 的時間原點。
	///   - finished: 跑到哪裡了；那份等待存在它身上。
	/// - Returns: 共用的那一份。
	internal func deadlineWhileStarting(
		before deadline: Date,
		from startedAt: Date,
		progress finished: FinishedRun
	) -> Task<Void, Never> {
		if let existing: Task<Void, Never> = finished.startDeadline { return existing }
		let remaining: Duration = .seconds(max(deadline.timeIntervalSince(startedAt), 0))
		let untilDeadline: @Sendable (Duration) async -> Void = waitUntilDeadline
		let startDeadline: Task<Void, Never> = .init { await untilDeadline(remaining) }
		finished.startDeadline = startDeadline
		return startDeadline
	}

	/// 不再等那一次開環境：後端撤得回來就撤回，環境仍開了起來就焚毀。
	///
	/// 撤回與焚毀兩件都要做：取消可能與成功的回應同時到，那時環境已經交到本側手上。
	///
	/// - Parameters:
	///   - spawning: 放手時還在等的那一次開環境。
	///   - plan: 消化過的 payload。
	private func giveUp(on spawning: Task<GuestIdentifier, any Error>, for plan: JobPlan) {
		if backend.withdrawsSpawnOnCancellation { spawning.cancel() }
		destroyWhenItArrives(spawning, for: plan)
	}

	/// 放手之後，那一次開環境若仍把環境開了起來，就在它回來的那一刻焚毀。
	///
	/// 經同一個 ``backend`` 焚毀：包著登記簿那一層時，回來的環境先被登記、焚毀之後再劃掉，行程
	/// 在這中間結束的話，下一次啟動的回收仍收得到它。
	///
	/// - Warning: 這一條活不過行程：請求還沒回來時行程就結束了（喊停之後回寫完即退出），對面
	///   照樣開出來的那一台沒有任何識別碼留在本側，登記簿與回收都看不到它。後端能撤回
	///   （見 ``ExecutionBackend/withdrawsSpawnOnCancellation``）的話，還沒回來的那一台多半由對面收拾；已經
	///   回來、還沒登記的那一台，仍只靠這一條。
	///
	/// - Parameters:
	///   - spawning: 放手時還在等的那一次開環境。
	///   - plan: 消化過的 payload；只取 job 識別碼與遮蔽器寫紀錄。
	private func destroyWhenItArrives(_ spawning: Task<GuestIdentifier, any Error>, for plan: JobPlan) {
		let backend: any ExecutionBackend = backend
		let logger: Logger = logger
		let jobIdentifier: Int = plan.jobIdentifier
		let masker: TraceMasker = plan.masker
		Task {
			// `try?`：開環境拋錯＝沒有環境開起來，也就沒有東西要收。
			guard let guest: GuestIdentifier = try? await spawning.value else { return }
			do {
				try await backend.destroy(guest)
			} catch {
				logger.log(
					level: .error,
					"""
					job \(jobIdentifier) guest \(guest) came up after the job had given up and could not be \
					destroyed: \(masker.mask(GitLabAPIError.safeDescription(of: error)))
					"""
				)
				return
			}
			logger.log(level: .warning, "job \(jobIdentifier) destroyed guest \(guest) that came up after the job had given up")
		}
	}
}

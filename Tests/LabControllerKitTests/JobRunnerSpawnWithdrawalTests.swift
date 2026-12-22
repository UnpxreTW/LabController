//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

@testable import LabControllerKit
import Foundation
import Synchronization
import Testing

// MARK: - JobRunnerSpawnWithdrawalTests

private final class JobRunnerSpawnWithdrawalTests {

	// MARK: Lifecycle

	/// 建暫存目錄。
	private init() throws {
		self.directory = FileManager.default
			.temporaryDirectory
			.appendingPathComponent("JobRunnerSpawnWithdrawalTests-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
	}

	/// 收掉暫存目錄。
	deinit {
		// `try?`：清不掉也不讓測試失敗——清理不是被測行為。
		try? FileManager.default.removeItem(at: directory)
	}

	// MARK: Private

	/// 本次測試的暫存目錄；放登記簿。
	private let directory: URL

	/// 只有一個步驟的計畫；開環境的期間就放手，一個都不會跑。
	private let plan: JobPlan = .init(
		jobIdentifier: 21,
		steps: [.init(name: "script", script: ["swift build"])],
		timeoutSeconds: 600
	)

	/// 包上登記那一層，與實際執行時的組法相同。
	private func registering(_ backend: any ExecutionBackend) -> RegisteringExecutionBackend {
		.init(wrapping: backend, registry: .init(at: directory.appendingPathComponent("sessions.json")))
	}

	/// 組一個 runner：開環境的請求送到之後，由指定的那一邊要它放手。
	private func makeRunner(
		on backend: any ExecutionBackend,
		givingUpBy trigger: Trigger,
		once reached: @escaping @Sendable () async -> Void
	) -> JobRunner {
		switch trigger {
		case .stopGrace:
			.init(backend: backend, abortAfterStop: reached)
		case .canceledByServer:
			.init(backend: backend, abortWhenCanceled: reached)
		case .outOfTime:
			.init(backend: backend, waitUntilDeadline: { _ in await reached() })
		}
	}

	/// 經席位代理排隊的期間放手：連線立刻關掉，請求不再留在隊伍裡；三種放手的原因都一樣。
	@Test(arguments: Trigger.allCases)
	private func `closes the broker connection when the job gives up`(trigger: Trigger) async throws {
		let server: LoopbackSocketServer = try .init(response: readySpawn, holding: true)
		defer { server.stop() }
		let broker: BrokerExecutionBackend = .init(
			transport: UnixSocketNymphTransport(socketPath: server.path),
			configuration: .init(os: .mac)
		)
		let runner: JobRunner = makeRunner(on: registering(broker), givingUpBy: trigger) { await server.untilReceived() }
		let job: JobPlan = plan
		let report: JobRunReport = try #require(await within { await runner.run(job, on: .alias("golden-xcode")) })
		#expect(report.outcome == (trigger == .outOfTime ? .timeout : .systemFailed))
		try #require(await within(.seconds(10)) { await server.untilPeerClosed() } != nil)
	}

	/// 取消的同時成功的回應也到了：那台環境已經交到本側手上，照樣焚毀。
	@Test
	private func `destroys a broker guest that arrives together with the cancellation`() async throws {
		let transport: HeldSpawnTransport = .init()
		// 測試沒過時也要放行，否則停住的那一次交換會留到整個測試行程結束。
		defer { transport.release() }
		let broker: BrokerExecutionBackend = .init(transport: transport, configuration: .init(os: .mac))
		let runner: JobRunner = makeRunner(on: registering(broker), givingUpBy: .canceledByServer) {
			await transport.untilSpawnReceived()
		}
		let job: JobPlan = plan
		let report: JobRunReport = try #require(await within { await runner.run(job, on: .alias("golden-xcode")) })
		#expect(report.outcome == .systemFailed)
		try #require(await within(.seconds(10)) { await transport.untilDestroyed() } != nil)
		#expect(try transport.destroyedIdentifiers == ["mfly-1"])
	}

	/// 直連 nymph 時放手不關連線、也不取消那一次請求；環境回來之後焚毀。
	@Test
	private func `keeps waiting for a guest when connected to nymph directly`() async throws {
		let transport: HeldSpawnTransport = .init()
		defer { transport.release() }
		let nymph: NymphExecutionBackend = .init(transport: transport, configuration: .init(os: .mac))
		let runner: JobRunner = makeRunner(on: registering(nymph), givingUpBy: .canceledByServer) {
			await transport.untilSpawnReceived()
		}
		let job: JobPlan = plan
		let report: JobRunReport = try #require(await within { await runner.run(job, on: .alias("golden-xcode")) })
		#expect(report.outcome == .systemFailed)
		#expect(try transport.destroyedIdentifiers.isEmpty)
		transport.release()
		try #require(await within { await transport.untilDestroyed() } != nil)
		#expect(!transport.wasCanceled)
		#expect(try transport.destroyedIdentifiers == ["mfly-1"])
	}
}

// MARK: - Trigger

/// 開環境的期間要 job 放手的三邊。
private enum Trigger: CaseIterable {

	/// 停止寬限用完。
	case stopGrace

	/// 站台取消了這件 job。
	case canceledByServer

	/// 這件 job 的時間預算用完。
	case outOfTime
}

// MARK: - HeldSpawnTransport

/// 開環境那一則停住、直到放行才回成功的假傳輸。
///
/// 走會關線的那條路時，取消的當下就回成功，對應「回應與取消同時到」。
private final class HeldSpawnTransport: NymphTransport {

	/// 開環境那一則回來時，等它的 Task 是不是已經被取消。
	fileprivate var wasCanceled: Bool {
		canceled.withLock { $0 }
	}

	/// 被要求焚毀的識別碼，依序。
	fileprivate var destroyedIdentifiers: [String] {
		get throws {
			try requests.withLock { $0 }.map { try #require(parameters(of: $0, verb: "destroy")["id"] as? String) }
		}
	}

	/// 停住開環境那一則；焚毀的記下來，其餘（寫注入檔）照常回成功。
	fileprivate func exchange(_ requestLine: Data) async throws -> Data {
		let envelope: [String: Any] = try object(requestLine)
		if envelope["destroy"] != nil {
			requests.withLock { $0.append(requestLine) }
			destroyReceived.open()
			return .init(destroyed.utf8)
		}
		guard envelope["spawn"] != nil else { return .init(emptyExecute.utf8) }
		spawnReceived.open()
		await released.wait()
		canceled.withLock { $0 = Task.isCancelled }
		return .init(readySpawn.utf8)
	}

	/// 取消的當下放行，成功的回應照樣交出去。
	fileprivate func exchangeClosingOnCancellation(_ requestLine: Data) async throws -> Data {
		try await withTaskCancellationHandler {
			try await exchange(requestLine)
		} onCancel: {
			released.open()
		}
	}

	/// 等到開環境的請求送進來為止。
	fileprivate func untilSpawnReceived() async {
		await spawnReceived.wait()
	}

	/// 等到焚毀的請求送進來為止。
	fileprivate func untilDestroyed() async {
		await destroyReceived.wait()
	}

	/// 放行停住的那一次開環境。
	fileprivate func release() {
		released.open()
	}

	/// 每一行焚毀請求，依序累積。
	private let requests: Mutex<[Data]> = .init([])

	/// 開環境那一則回來時記下的取消狀態。
	private let canceled: Mutex<Bool> = .init(false)

	/// 開環境的請求送進來時開。
	private let spawnReceived: TestGate = .init()

	/// 放行停住的開環境時開。
	private let released: TestGate = .init()

	/// 焚毀的請求送進來時開。
	private let destroyReceived: TestGate = .init()
}

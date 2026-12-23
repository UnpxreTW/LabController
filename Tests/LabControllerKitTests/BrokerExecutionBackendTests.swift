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

/// 時限內沒輪到席位時對面回來的那一行。
private let seatWaitTimeout: String = #"{"toolError":{"_0":{"code":"seat_wait_timeout","message":"no seat"}}}"#

// MARK: - BrokerExecutionBackendTests

private final class BrokerExecutionBackendTests {

	// MARK: Lifecycle

	/// 建暫存目錄。
	private init() throws {
		self.directory = FileManager.default
			.temporaryDirectory
			.appendingPathComponent("BrokerExecutionBackendTests-\(UUID().uuidString)", isDirectory: true)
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

	/// 開環境那一行就是 nymph 的六欄，加上來源與等席秒數，不多也不少。
	@Test
	private func `sends the nymph spawn fields plus a tenant and a seat wait`() async throws {
		let transport: ScriptedNymphTransport = .init([readySpawn])
		let backend: BrokerExecutionBackend = .init(transport: transport, configuration: .init(os: .mac)) { fixedNow }
		_ = try await GuestStartDeadline.$current.withValue(fixedNow.addingTimeInterval(3600)) {
			try await backend.spawn(.init(image: .alias("golden-xcode")))
		}
		let line: Data = try #require(transport.requests.withLock { $0.first })
		// 3600 − 180（就緒等待）− 60（就緒之後留給這件 job 的）。
		let expected: [String: Any] = try object(.init(#"""
			{"golden":"golden-xcode","os":"mac","cpus":4,"memoryGiB":4,"wait":true,"readinessTimeoutSeconds":180,\#
			"tenant":"gitlab-ci","seatWaitSeconds":3360}
			"""#.utf8))
		#expect(try same(parameters(of: line, verb: "spawn"), expected))
	}

	/// 等席時間取剩餘預算扣掉就緒等待與保留的六十秒，捨去到整秒；不夠排隊時仍取下限。
	@Test
	private func `derives the seat wait from what is left of the job budget`() {
		let wait: (TimeInterval?) -> Duration = { remaining in
			BrokerExecutionBackend.seatWait(
				until: remaining.map { fixedNow.addingTimeInterval($0) },
				now: fixedNow,
				readinessTimeout: .seconds(180)
			)
		}
		#expect(wait(600) == .seconds(360))
		#expect(wait(600.9) == .seconds(360))
		// 剩下的不夠就緒等待加保留時仍取一秒：省略等於插隊，0 的意思協定沒有寫明。
		#expect(wait(241) == .seconds(1))
		#expect(wait(30) == .seconds(1))
		#expect(wait(-30) == .seconds(1))
		// 沒有時間上限可給（不在 job 裡開環境）時取下限。
		#expect(wait(nil) == .seconds(1))
		#expect(BrokerExecutionBackend.minimumSeatWait == .seconds(1))
		#expect(BrokerExecutionBackend.reservedAfterReady == .seconds(60))
		// 預算大到轉不成整數時不當掉。
		#expect(wait(.greatestFiniteMagnitude) == .seconds(Int64.max))
	}

	/// 時限內沒輪到席位、記憶體不夠、網路未備妥，都與 `admission_denied` 一樣收成「當下沒有餘裕」；其餘代碼照原本的分流。
	@Test
	private func `treats a seat wait timeout as capacity that may free up later`() async throws {
		for code: String in ["seat_wait_timeout", "insufficient_memory", "admission_denied", "network_not_ready"] {
			let transport: ScriptedNymphTransport = .init([#"{"toolError":{"_0":{"code":"\#(code)","message":"m"}}}"#])
			let backend: BrokerExecutionBackend = .init(transport: transport, configuration: .init(os: .mac)) { fixedNow }
			await #expect(throws: ExecutionBackendError.capacityUnavailable(detail: "\(code)：m")) {
				_ = try await backend.spawn(.init(image: .alias("golden-xcode")))
			}
		}
		let cancelled: ScriptedNymphTransport = .init([#"{"toolError":{"_0":{"code":"seat_wait_cancelled","message":"m"}}}"#])
		let backend: BrokerExecutionBackend = .init(transport: cancelled, configuration: .init(os: .mac)) { fixedNow }
		await #expect(throws: ExecutionBackendError.backendUnavailable(detail: "seat_wait_cancelled：m")) {
			_ = try await backend.spawn(.init(image: .alias("golden-xcode")))
		}
	}

	/// 開環境以外的四則照 nymph 的形狀送：同一份輸入，兩個後端送出去的每一行逐欄相同。
	///
	/// 比的是解開之後的 JSON、不是位元組：編碼器不保證鍵的順序。
	@Test
	private func `sends the other requests exactly as the nymph backend does`() async throws {
		let session: String = #"{"id":"mfly-1","state":"ready","golden":"g","cpus":4,"memoryGiB":4,"uptimeSeconds":5}"#
		let responses: [String] = [
			#"{"execute":{"_0":{"standardOutput":"","standardError":"","exit":0}}}"#,
			#"{"list":{"_0":{"sessions":[\#(session)]}}}"#,
			#"{"status":{"_0":{"summary":\#(session)}}}"#,
			#"{"destroy":{"_0":{"id":"mfly-1","destroyed":true}}}"#
		]
		let viaBroker: ScriptedNymphTransport = .init(responses)
		let direct: ScriptedNymphTransport = .init(responses)
		let broker: BrokerExecutionBackend = .init(transport: viaBroker, configuration: .init(os: .mac)) { fixedNow }
		let nymph: NymphExecutionBackend = .init(transport: direct, configuration: .init(os: .mac)) { fixedNow }
		let guest: GuestIdentifier = .init("mfly-1")
		_ = try await broker.exec(["true"], in: guest)
		_ = try await nymph.exec(["true"], in: guest)
		#expect(try await broker.ps() == nymph.ps())
		#expect(try await broker.status(of: guest) == nymph.status(of: guest))
		try await broker.destroy(guest)
		try await nymph.destroy(guest)
		let sentViaBroker: [Data] = viaBroker.requests.withLock { $0 }
		let sentDirect: [Data] = direct.requests.withLock { $0 }
		#expect(sentViaBroker.count == 4)
		#expect(sentDirect.count == 4)
		for (lhs, rhs) in zip(sentViaBroker, sentDirect) {
			#expect(try same(object(lhs), object(rhs)))
		}
	}

	/// 等席逾時進的是既有的重問迴圈：隔十五秒再開一次，這件 job 照常跑完、不會紅掉；每一次開環境
	/// 都帶著由這件 job 的時間上限算出來的等席秒數（中間包著登記那一層也一樣）。
	@Test
	private func `retries after a seat wait timeout instead of failing the job`() async throws {
		let transport: VerbScriptedTransport = .init(spawnResponses: [seatWaitTimeout, readySpawn])
		let broker: BrokerExecutionBackend = .init(transport: transport, configuration: .init(os: .linux)) { fixedNow }
		let backend: RegisteringExecutionBackend = .init(
			wrapping: broker,
			registry: .init(at: directory.appendingPathComponent("sessions.json"))
		)
		let waited: Mutex<[Duration]> = .init([])
		let runner: JobRunner = .init(
			backend: backend,
			waitBeforeRetry: { interval in waited.withLock { $0.append(interval) } },
			now: { fixedNow }
		)
		let plan: JobPlan = .init(
			jobIdentifier: 1,
			git: .init(repoURL: "https://gitlab.example/group/project.git", ref: "main", sha: "deadbeef"),
			steps: [.init(name: "script", script: ["swift build"])],
			timeoutSeconds: 600
		)
		let report: JobRunReport = await runner.run(plan, on: .alias("ci-linux"))
		#expect(report.outcome == .completed)
		#expect(waited.withLock { $0 } == [.seconds(15)])
		let spawns: [Data] = transport.spawnLines
		#expect(spawns.count == 2)
		for line: Data in spawns {
			let sent: [String: Any] = try parameters(of: line, verb: "spawn")
			#expect(sent["tenant"] as? String == "gitlab-ci")
			// 600 − 180 − 60；時鐘固定，兩次算出來的一樣。
			#expect(sent["seatWaitSeconds"] as? Int == 360)
		}
	}

	/// 經席位代理開的環境照樣登記、重啟之後照樣收得回來。
	@Test
	private func `reclaims guests left behind by a previous run`() async throws {
		let url: URL = directory.appendingPathComponent("sessions.json")
		let transport: VerbScriptedTransport = .init(spawnResponses: [readySpawn])
		let broker: BrokerExecutionBackend = .init(transport: transport, configuration: .init(os: .mac)) { fixedNow }
		// 開了就沒再收：行程在這裡當掉。
		let owned: GuestIdentifier = try await RegisteringExecutionBackend(wrapping: broker, registry: .init(at: url))
			.spawn(.init(image: .alias("golden-xcode")))
		let restarted: RegisteringExecutionBackend = .init(wrapping: broker, registry: .init(at: url))
		let reclamation: RegisteringExecutionBackend.Reclamation = await restarted.reclaimOrphans()
		#expect(reclamation.reclaimed == [owned])
		#expect(reclamation.failed.isEmpty)
		#expect(try await GuestRegistry(at: url).entries().isEmpty)
		let last: Data = try #require(transport.requests.withLock { $0.last })
		#expect(try parameters(of: last, verb: "destroy")["id"] as? String == owned.rawValue)
	}
}

// MARK: - VerbScriptedTransport

/// 依動詞回應的假傳輸：開環境照排定的序列回，其餘動詞一律回成功。
///
/// 跑一整件 job 時會送幾則 `execute` 由 job 的形狀決定，照順序排一長串回應的話，多一則注入檔
/// 就整串錯位；依動詞回應讓測試只需要排「開環境被回了什麼」。
private final class VerbScriptedTransport: NymphTransport, Sendable {

	/// 以開環境的回應序列建立；只剩一個時重複播放它。
	///
	/// - Parameter spawnResponses: 依序回給 `spawn` 的那幾行。
	internal init(spawnResponses: [String]) {
		self.spawnResponses = .init(spawnResponses)
	}

	/// 送出去的 `spawn` 那幾行。
	internal var spawnLines: [Data] {
		requests.withLock { $0 }.filter { line in
			(try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["spawn"] != nil
		}
	}

	/// 送出去的每一行請求，依序累積。
	internal let requests: Mutex<[Data]> = .init([])

	/// 記錄請求，依動詞回一行。
	///
	/// - Parameter requestLine: 送出的請求行。
	/// - Returns: 對應那個動詞的一行回應。
	internal func exchange(_ requestLine: Data) async throws -> Data {
		requests.withLock { $0.append(requestLine) }
		let verb: String = ((try? JSONSerialization.jsonObject(with: requestLine) as? [String: Any])?.keys.first) ?? ""
		let response: String = switch verb {
		case "spawn":
			spawnResponses.withLock { queue in
				queue.count > 1 ? queue.removeFirst() : (queue.first ?? "")
			}
		case "execute":
			emptyExecute
		case "destroy":
			destroyed
		default:
			#"{"list":{"_0":{"sessions":[]}}}"#
		}
		return .init(response.utf8)
	}

	/// 待回給 `spawn` 的序列。
	private let spawnResponses: Mutex<[String]>
}

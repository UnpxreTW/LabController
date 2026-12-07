//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import Foundation
import LabControllerKit
import Testing

/// 一組最小可解析的引數；個別測試在後面追加要驗的旗標。
private let minimalArguments: [String] = [
	"run",
	"--host", "https://gitlab.example.invalid",
	"--token-file", "/secrets/runner-token",
	"--golden", "golden-xcode",
	"--os", "mac"
]

// MARK: - RunCommandTests

private final class RunCommandTests {

	/// 給齊必填旗標時解析為 `run` 子命令，各欄對應正確、其餘欄取預設。
	@Test
	private func `run parses the required options`() throws {
		let parsed: any ParsableCommand = try LabControllerCommand.parseAsRoot(minimalArguments)
		let run: RunCommand = try #require(parsed as? RunCommand)
		#expect(run.host == "https://gitlab.example.invalid")
		#expect(run.tokenFile == "/secrets/runner-token")
		#expect(run.golden == "golden-xcode")
		#expect(run.os == .mac)
		#expect(run.socket == nil)
		#expect(!run.once)
		#expect(run.image == .alias("golden-xcode"))
	}

	/// 停止寬限未給時有預設值、給了就原樣收下。
	///
	/// 預設值不是零：零等於喊停當下就焚毀環境，那件本來再兩秒就跑完的 job 白白重跑一次。
	@Test
	private func `run takes a stop grace with a default`() throws {
		let fallback: RunCommand = try #require(
			try LabControllerCommand.parseAsRoot(minimalArguments) as? RunCommand
		)
		#expect(fallback.stopGrace == 30)
		let explicit: RunCommand = try #require(
			try LabControllerCommand.parseAsRoot(minimalArguments + ["--stop-grace", "5"]) as? RunCommand
		)
		#expect(explicit.stopGrace == 5)
	}

	/// 上傳整體時長未給時取上傳專用傳輸的預設值（2 小時）、給了就原樣收下。
	///
	/// 預設值與傳輸那一側同一個數字：兩邊各寫一份的話，改了一邊、命令列的預設就與文件說的不同。
	@Test
	private func `run takes an artifact upload timeout with a default`() throws {
		let fallback: RunCommand = try #require(
			try LabControllerCommand.parseAsRoot(minimalArguments) as? RunCommand
		)
		#expect(fallback.artifactUploadTimeout == 7200)
		#expect(fallback.artifactUploadTimeout == Int(URLSessionTransport.defaultArtifactUploadResourceTimeout))
		let explicit: RunCommand = try #require(
			try LabControllerCommand.parseAsRoot(minimalArguments + ["--artifact-upload-timeout", "900"]) as? RunCommand
		)
		#expect(explicit.artifactUploadTimeout == 900)
	}

	/// 資源旗標未給時回落 `NymphBackendConfiguration` 的預設值。
	@Test
	private func `run falls back to the backend defaults`() throws {
		let parsed: any ParsableCommand = try LabControllerCommand.parseAsRoot(minimalArguments)
		let run: RunCommand = try #require(parsed as? RunCommand)
		#expect(run.backendConfiguration == .init(os: .mac))
	}

	/// 資源旗標給了就原樣帶進開 guest 的參數。
	@Test
	private func `run carries the resource options into the backend configuration`() throws {
		let parsed: any ParsableCommand = try LabControllerCommand.parseAsRoot(minimalArguments + [
			"--cpus", "8", "--memory-gib", "16", "--readiness-timeout", "600", "--once"
		])
		let run: RunCommand = try #require(parsed as? RunCommand)
		#expect(run.backendConfiguration == .init(os: .mac, cpus: 8, memoryGiB: 16, readinessTimeoutSeconds: 600))
		#expect(run.once)
	}

	/// `--socket` 給了就用給的；沒給時算出來的那個至少是條絕對路徑。
	@Test
	private func `run resolves the socket path`() throws {
		let explicit: any ParsableCommand = try LabControllerCommand.parseAsRoot(
			minimalArguments + ["--socket", "/tmp/nymph.sock"]
		)
		#expect(try #require(explicit as? RunCommand).resolvedSocketPath == "/tmp/nymph.sock")
		let fallback: RunCommand = try #require(
			try LabControllerCommand.parseAsRoot(minimalArguments) as? RunCommand
		)
		#expect(fallback.resolvedSocketPath.hasPrefix("/"))
		#expect(fallback.resolvedSocketPath.hasSuffix("nymph.sock"))
	}

	/// `--registry` 給了就用給的；沒給時回落到家目錄下那一份。
	///
	/// 這個旗標是「同一台機器跑兩份」的唯一解法：忽略它的話，兩份仍共用同一份登記簿，而操作者
	/// 看到的只是第二份起不來。
	@Test
	private func `run resolves the registry path`() throws {
		let explicit: any ParsableCommand = try LabControllerCommand.parseAsRoot(
			minimalArguments + ["--registry", "/tmp/lab-controller-sessions.json"]
		)
		#expect(
			try #require(explicit as? RunCommand).resolvedRegistryURL.path
				== "/tmp/lab-controller-sessions.json"
		)
		let fallback: RunCommand = try #require(
			try LabControllerCommand.parseAsRoot(minimalArguments) as? RunCommand
		)
		#expect(fallback.resolvedRegistryURL == GuestRegistry.defaultURL())
	}

	/// `--os` 是必填、且只收 nymph 認得的兩種；猜一個預設值等於在同名別名上靜默選錯引擎。
	@Test
	private func `run requires a guest kind it recognises`() {
		#expect(throws: (any Error).self) {
			try LabControllerCommand.parseAsRoot([
				"run", "--host", "https://gitlab.example.invalid",
				"--token-file", "/secrets/runner-token", "--golden", "golden-xcode"
			])
		}
		#expect(throws: (any Error).self) {
			try LabControllerCommand.parseAsRoot([
				"run", "--host", "https://gitlab.example.invalid",
				"--token-file", "/secrets/runner-token", "--golden", "golden-xcode", "--os", "windows"
			])
		}
	}

	/// runner 認證 token 只從檔案讀：沒有這條旗標，token 才不會留在行程表與 shell 歷史裡。
	@Test
	private func `run has no option that takes the token itself`() {
		#expect(throws: (any Error).self) {
			try LabControllerCommand.parseAsRoot(minimalArguments + ["--token", "synthetic-runner-token"])
		}
	}

	/// 掛上第二個子命令後，`register` 與根命令的解析行為不變（回歸）。
	@Test
	private func `existing commands still parse`() throws {
		let register: any ParsableCommand = try LabControllerCommand.parseAsRoot(
			["register", "--host", "https://gitlab.example.invalid", "--registration-token", "synthetic"]
		)
		#expect(register is RegisterCommand)
		#expect(try LabControllerCommand.parseAsRoot([]) is LabControllerCommand)
	}

	/// `--backend` 未給時直連 nymph；席位代理要配 `--broker-socket`，兩邊的 socket 旗標給錯
	/// 後端時當場拒收。
	@Test
	private func `run picks a backend and checks its socket flag`() throws {
		let fallback: RunCommand = try #require(try LabControllerCommand.parseAsRoot(minimalArguments) as? RunCommand)
		#expect(fallback.backend == .nymph)
		#expect(fallback.brokerSocket == nil)
		let broker: RunCommand = try #require(
			try LabControllerCommand.parseAsRoot(
				minimalArguments + ["--backend", "broker", "--broker-socket", "/tmp/broker.sock"]
			) as? RunCommand
		)
		#expect(broker.backend == .broker)
		#expect(broker.brokerSocket == "/tmp/broker.sock")
		for arguments: [String] in [
			["--backend", "broker"],
			["--broker-socket", "/tmp/broker.sock"],
			["--backend", "broker", "--broker-socket", "/tmp/broker.sock", "--socket", "/tmp/nymph.sock"],
			["--backend", "elsewhere"]
		] {
			#expect(throws: (any Error).self) {
				try LabControllerCommand.parseAsRoot(minimalArguments + arguments)
			}
		}
	}

	/// 不給 `--backend` 時組出來的是 nymph 後端，開環境送出去的那一行逐欄照寫死的那一份——只六欄、
	/// 不帶來源與等席秒數。比的是解開之後的 JSON：編碼器不保證鍵的順序。
	@Test
	private func `run without a backend flag sends the spawn line it always has`() async throws {
		let run: RunCommand = try #require(
			try LabControllerCommand.parseAsRoot(minimalArguments + ["--cpus", "6"]) as? RunCommand
		)
		let chosen: ScriptedNymphTransport = .init([readySpawn])
		let backend: any ExecutionBackend = run.executionBackend(over: chosen)
		#expect(backend is NymphExecutionBackend)
		_ = try await backend.spawn(.init(image: run.image))
		let line: Data = try #require(chosen.requests.withLock { $0.first })
		let expected: [String: Any] = try object(.init(#"""
			{"golden":"golden-xcode","os":"mac","cpus":6,"memoryGiB":4,"wait":true,"readinessTimeoutSeconds":180}
			"""#.utf8))
		#expect(try same(parameters(of: line, verb: "spawn"), expected))
	}

	/// 選席位代理時，開環境那一行多出來源與等席秒數兩欄，其餘六欄照旗標原樣送出。
	@Test
	private func `run with the broker backend adds a tenant and a seat wait`() async throws {
		let run: RunCommand = try #require(
			try LabControllerCommand.parseAsRoot(
				minimalArguments + ["--backend", "broker", "--broker-socket", "/tmp/broker.sock", "--cpus", "6"]
			) as? RunCommand
		)
		let transport: ScriptedNymphTransport = .init([#"{"spawn":{"_0":{"id":"mfly-1","state":"ready"}}}"#])
		let backend: any ExecutionBackend = run.executionBackend(over: transport)
		#expect(backend is BrokerExecutionBackend)
		_ = try await backend.spawn(.init(image: run.image))
		let line: Data = try #require(transport.requests.withLock { $0.first })
		let sent: [String: Any] = try parameters(of: line, verb: "spawn")
		#expect(Set(sent.keys) == [
			"golden", "os", "cpus", "memoryGiB", "wait", "readinessTimeoutSeconds", "tenant", "seatWaitSeconds"
		])
		#expect(sent["golden"] as? String == "golden-xcode")
		#expect(sent["cpus"] as? Int == 6)
		#expect(sent["tenant"] as? String == "gitlab-ci")
		#expect(sent["seatWaitSeconds"] is Int)
	}
}

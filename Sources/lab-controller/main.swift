//
//  lab-controller
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import Dispatch
import Foundation
import LabControllerKit
import Logging
import Synchronization

// 紀錄一律走 stderr、且逐行送出：以檔案承接輸出時，stdout 是整塊緩衝的，行程被強制收工時
// 那一塊從來沒有機會寫出去，檔案於是恆為空。後端只在這裡裝一次，函式庫那一層只拿 `Logger`。
// 門檻另外經一層 `LogLevelGate`：後端只能裝一次、且要在第一行紀錄送出之前，而門檻要等引數
// 解析完才知道，兩件事的時序拆不到同一刻。下游那份門檻開到底，過濾一律由 gate 做、免得兩層
// 各擋各的。
LoggingSystem.bootstrap { label in
	var stream: StreamLogHandler = .standardError(label: label)
	stream.logLevel = .trace
	return LogLevelGate(downstream: stream)
}

/// 這個行程的紀錄出口；子命令共用同一個標籤。
private let logger: Logger = .init(label: "lab-controller")

/// 把子命令收到的 `--log-level`（或 `LOG_LEVEL`）套進這個行程的紀錄門檻。
///
/// 套用擺在解析之後的分派點、不擺在 `validate()`：解析本身於是不動任何行程狀態。
///
/// - Parameter options: 該子命令解析出來的紀錄選項。
private func applyLogLevel(_ options: LoggingOptions) {
	if let warning: String = options.apply() {
		logger.warning("\(warning)")
	}
}

/// 把一行給操作者看的資料寫進 stdout。
///
/// 註冊得到的 runner id 與 token 走這裡、與紀錄分流：它們是要被人複製走的內容，混進帶
/// 時間戳與標籤的紀錄行裡就不再是可直接取用的形狀。
///
/// 寫入失敗（例如接收端已關閉、broken pipe）時拋出而非中止行程：非拋出版的 `FileHandle.write(_:)`
/// 會把寫入錯誤轉成無法攔截的 Objective-C 例外、直接讓行程崩潰；改用拋出版讓呼叫端記錄後乾淨結束。
///
/// - Parameter line: 要寫出去的內容；換行由這裡補上。
/// - Throws: 寫入失敗時拋出底層檔案錯誤。
private func writeStandardOutput(_ line: String) throws {
	try FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
}

/// 以認證 token 註冊站台上已建好的 runner，印出它的識別碼後結束行程。
///
/// token 是操作者自己帶進來的，不再印一次。
///
/// - Parameters:
///   - host: GitLab 站台基底網址。
///   - authenticationToken: 建立 runner 時站台給的認證 token。
///   - client: 送出註冊請求的 client。
private func registerCreatedRunner(
	host: String,
	authenticationToken: String,
	client: RunnerRegistrationClient
) async -> Never {
	let identifier: Int
	do {
		identifier = try await client.register(host: host, authenticationToken: authenticationToken)
	} catch {
		logger.log(level: .error, "register failed: \(GitLabAPIError.safeDescription(of: error))")
		exit(1)
	}
	do {
		try writeStandardOutput("registered runner id=\(identifier)")
	} catch {
		logger.log(level: .error, "failed to write registration output: \(GitLabAPIError.safeDescription(of: error))")
		exit(1)
	}
	logger.log(level: .info, "token verified")
	exit(0)
}

/// SIGTERM／SIGINT：先關掉預設處置，改由 DispatchSource 轉成呼叫端給的停止動作。
/// 回傳的 source 必須由呼叫端持有到行程結束，放掉即失去訊號處理。
private func installStopHandlers(_ handler: @escaping @Sendable () -> Void) -> [any DispatchSourceSignal] {
	_ = signal(SIGINT, SIG_IGN)
	_ = signal(SIGTERM, SIG_IGN)
	let signalQueue: DispatchQueue = .init(label: "lab-controller.signal")
	return [SIGINT, SIGTERM].map { number in
		let source: any DispatchSourceSignal = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
		// 處理器在 signalQueue 上執行、非 MainActor；標 @Sendable 避免繼承頂層的 MainActor
		// 隔離，否則進入時的 executor 斷言會在非主佇列觸發 dispatch_assert_queue 崩潰。
		source.setEventHandler { @Sendable in handler() }
		source.resume()
		return source
	}
}

/// 所有參數皆於啟動時由 CLI 引數注入；不讀任何設定檔。未知旗標、缺值或格式不合法由
/// ArgumentParser 直接印出用法說明並以非零狀態結束行程。
let parsedCommand: any ParsableCommand
do {
	parsedCommand = try LabControllerCommand.parseAsRoot()
} catch {
	LabControllerCommand.exit(withError: error)
}

// `register` 子命令：一次性動作、完成即結束行程，不進心跳迴圈。
if let register: RegisterCommand = parsedCommand as? RegisterCommand {
	applyLogLevel(register.logging)
	let client: RunnerRegistrationClient = .init()
	let runner: RegisteredRunner
	do {
		switch try register.credential() {
		case let .authenticationToken(token):
			await registerCreatedRunner(host: register.host, authenticationToken: token, client: client)
		case let .registrationToken(token):
			runner = try await client.register(
				host: register.host,
				registrationToken: token,
				description: register.description
			)
		}
	} catch {
		logger.error("register failed: \(GitLabAPIError.safeDescription(of: error))")
		exit(1)
	}
	// 認證 token 僅於註冊回應揭露一次（one-shot reveal）；先印出再驗證，
	// 驗證失敗才不會讓 token 隨行程結束流失、留下拿不回 token 的孤兒 runner。
	do {
		try writeStandardOutput("registered runner id=\(runner.id)")
		try writeStandardOutput("authentication token follows on the next line")
		try writeStandardOutput(runner.token)
	} catch {
		logger.error("failed to write registration output: \(GitLabAPIError.safeDescription(of: error))")
		exit(1)
	}
	do {
		try await client.verify(host: register.host, token: runner.token)
	} catch {
		logger.error("token verification failed: \(GitLabAPIError.safeDescription(of: error))")
		exit(1)
	}
	logger.info("token verified")
	exit(0)
}

// `run` 子命令：領件迴圈，跑到收到停止訊號（或 `--once` 經手完一件）為止。
if let run: RunCommand = parsedCommand as? RunCommand {
	applyLogLevel(run.logging)
	let runnerToken: String
	do {
		runnerToken = try RunnerTokenFile.read(atPath: run.tokenFile)
	} catch {
		logger.error("token file unusable: \(GitLabAPIError.safeDescription(of: error))")
		exit(1)
	}
	// 登記簿先上鎖再用：取不到鎖表示另一份 lab-controller 正用著同一個檔，而那一份手上多半有
	// 正在跑的環境——照樣開工等於把它的環境當成上一輪的殘骸收掉。取鎖也會擋掉「那個位置根本
	// 建不起來」，但它證明不了往後寫得進去：那要等真的登記一筆時才看得到。
	let registry: GuestRegistry = .init(at: run.resolvedRegistryURL)
	do {
		try await registry.acquireExclusiveLock()
	} catch {
		logger.error("guest registry unusable: \(GitLabAPIError.safeDescription(of: error))")
		exit(1)
	}
	// 開環境一律經登記那一層：這個行程活不過它開出去的環境——當掉或被重啟時它們照樣在那裡佔著
	// 併發額度，而登記簿是新起來的行程唯一認得出「上一輪留下哪幾台」的東西（見
	// `RegisteringExecutionBackend`）。包在外面而不是各處自己記，是為了讓開與收的每一條路徑都
	// 經過它，沒有哪一條繞得過去。
	let backend: RegisteringExecutionBackend
	do {
		backend = try .init(wrapping: run.executionBackend(), registry: registry, logger: logger)
	} catch {
		logger.log(level: .error, "execution backend unusable: \(GitLabAPIError.safeDescription(of: error))")
		exit(1)
	}
	// 回收擺在領第一件之前：這一刻手上一件 job 都還沒有，登記在案的必定是上一輪留下來的。結果
	// 不看——收了幾台、哪幾台沒收成都已經逐行寫進紀錄，而一台都沒收成也不是不開工的理由。
	// 試幾輪而不是一輪：機器重開時服務管理器把兩邊同時拉起，lab-controller 先到的話第一輪
	// 必定連不上；只試一輪的話，上一輪留下的環境會一路佔到下一次重啟。
	//
	// ⚠ 這個窗是有界的（十二輪、每輪隔十秒，約兩分鐘）：後端比這更晚才起得來時，上一輪的
	// 殘骸仍會留在登記簿上、留到下一次啟動才再送一次焚毀。
	//
	// 不把它改成「丟到背景去無限重試」的理由不是延遲長短，是併發：回收擺在這裡時，手上還沒有
	// 任何環境，焚毀送錯對象也只會打到上一輪的殘骸；搬到背景之後，它會與本行程開出去的環境同
	// 時進行，後端若重用過識別碼，打到的就是自己正在跑的那一件 job。要走那條路得先確認識別碼
	// 不被重用，而那件事不在這一片裡。
	_ = await backend.reclaimOrphans(attempts: 12)
	// 停止訊號同時當旗標、等待的鬧鐘與在飛領件的取消閘：兩輪之間的退避有三十秒，在飛的領件更
	// 是 long-poll、hold 多久由站台端決定，只翻旗標的話喊停要等它們自己結束才被讀到，服務管理器
	// 的收工寬限比那段等待短時，閒著的行程每次停止都以逾時強殺收場。取消只落在退避與領件另開的
	// Task 上、不碰正在跑的 job。回寫重送前的等待是另一支、照樣睡滿，那一段提早醒等於對著仍在
	// 故障的站台立刻重送。
	let stopSignal: StopSignal = .init()
	// 執行中的 job 的寬限：喊停之後才起算，且這一段刻意叫不醒——它就是那段「再給你跑一下」的
	// 時間。睡滿還沒跑完就焚毀環境，那件 job 以環境層失敗回寫、站台端會另派一台重跑。
	let stopGrace: TimeInterval = .init(run.stopGrace)
	let loop: JobPollingLoop = .init(
		backend: backend,
		uploader: run.artifactUploader(logger: logger),
		configuration: .init(host: run.host, runnerToken: runnerToken, image: run.image),
		wait: { seconds in await stopSignal.wait(seconds) },
		requestScope: { request in try await stopSignal.cancelWhenStopped(request) },
		abortRunningJob: {
			await stopSignal.untilStopped()
			try? await Task.sleep(for: .seconds(stopGrace))
		}
	)
	// 訊號處理器裝在回收之後、不裝在它之前：回收那一段沒有在看停止旗標，提早裝上只會把
	// SIGTERM 變成「翻一個沒有人讀的旗標」，行程反而要跑滿整個回收窗才理會停止。裝在後面時，
	// 回收期間的 SIGTERM 走預設處置當場結束——此刻手上零環境，那正是想要的結果。
	let sources: [any DispatchSourceSignal] = installStopHandlers { stopSignal.stop() }
	// 站台位址只印 scheme／host／port：`--host` 收得下 `https://oauth2:<token>@…` 這種形狀，
	// 原樣印出等於把憑證寫進行程的第一行 stdout。
	let safeHost: String = GitLabAPIError.safeLocation(of: run.host)
	logger.info("polling \(safeHost) guest=\(run.os.rawValue) image=\(run.golden) stopGrace=\(run.stopGrace)")
	await loop.run(
		stopAfterFirstJob: run.once,
		isStopped: { stopSignal.isStopped },
		logger: logger
	)
	withExtendedLifetime(sources) {}
	logger.info("stopped")
	exit(0)
}

// 其他內建子命令（如 `help`、`--help` 解析出的 HelpCommand）：交回 ArgumentParser 執行後結束行程。
guard let command: LabControllerCommand = parsedCommand as? LabControllerCommand else {
	do {
		var builtin: any ParsableCommand = parsedCommand
		try builtin.run()
		exit(0)
	} catch {
		LabControllerCommand.exit(withError: error)
	}
}

applyLogLevel(command.logging)
let configuration: Config = command.resolvedConfig

logger.info("config version=\(configuration.version) intervalSeconds=\(configuration.poll.intervalSeconds)")

/// 停止旗標：訊號處理器設為 true，心跳迴圈據此結束。
let stopRequested: Atomic<Bool> = .init(false)

/// 空週期心跳：每個週期印一行、迴圈內不做其他事。
let heartbeat: Task<Void, Never> = Task {
	while !stopRequested.load(ordering: .relaxed) {
		logger.info("tick")
		// 取消會讓 sleep 立即拋錯、免等滿一個週期才反應停止訊號。
		do {
			try await Task.sleep(for: .seconds(configuration.poll.intervalSeconds))
		} catch {
			break
		}
	}
}

/// SIGTERM／SIGINT：轉成停止旗標＋取消心跳。
let signalSources: [any DispatchSourceSignal] = installStopHandlers {
	stopRequested.store(true, ordering: .relaxed)
	heartbeat.cancel()
}

await heartbeat.value
withExtendedLifetime(signalSources) {}
logger.info("stopped")
exit(0)

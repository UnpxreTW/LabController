//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import Foundation
import Logging

/// `run` 子命令的命令列引數；與根命令同一分層原則——本型別只負責解析與換算，
/// 領件迴圈由 ``JobPollingLoop`` 跑、行程生命週期（訊號處理）留在可執行檔目標。
///
/// runner 認證 token 只從檔案讀（``tokenFile``）、不開放旗標直接給：旗標會原樣留在
/// 行程表與 shell 歷史裡，而這把 token 換得到本站台所有派給這台 runner 的工作。
public struct RunCommand: ParsableCommand {

	public static let configuration: CommandConfiguration = .init(
		commandName: "run",
		abstract: "Poll GitLab for jobs and run each one in a disposable guest."
	)

	/// 由已解析的旗標值組出開 guest 用的參數。
	public var backendConfiguration: NymphBackendConfiguration {
		.init(os: os, cpus: cpus, memoryGiB: memoryGiB, readinessTimeoutSeconds: readinessTimeout)
	}

	/// 實際要連的 socket 路徑：有給就用給的，沒給就照對面那份規則自己算。
	public var resolvedSocketPath: String {
		socket ?? UnixSocketNymphTransport.defaultSocketPath()
	}

	/// 登記簿檔案位置：有給就用給的，沒給就走 ``GuestRegistry/defaultURL(homeDirectory:)``。
	public var resolvedRegistryURL: URL {
		registry.map { URL(fileURLWithPath: $0) } ?? GuestRegistry.defaultURL()
	}

	/// 要從哪一份基底開環境。
	///
	/// 一律是別名：主機絕對路徑那一形在 nymph 這個後端沒有對應的請求欄位，而且 CLI 收到的
	/// 是操作者當下打進來的字串——這條路徑上只給得出別名（見 ``GuestImage``）。
	public var image: GuestImage {
		.alias(golden)
	}

	/// GitLab 站台基底網址（例如 `https://gitlab.example.com`）。
	@Option(help: "Base URL of the GitLab instance, e.g. https://gitlab.example.com.")
	public var host: String

	/// 存放 runner 認證 token 的檔案路徑；內容前後的空白與換行會被去掉。
	@Option(help: "Path to the file holding the runner authentication token.")
	public var tokenFile: String

	/// 開執行環境要用的基底別名，由 nymph 自己解析成實際位置。
	@Option(help: "Name of the guest base image to clone for each job.")
	public var golden: String

	/// 要開哪一種 guest；**必填、無預設**，理由見 ``NymphGuestKind``。
	@Option(help: "Guest kind to spawn: mac or linux.")
	public var os: NymphGuestKind

	/// 記錄本行程開出去哪些執行環境的檔案路徑；未給時走家目錄下的預設位置。
	///
	/// - Important: 同一台機器上跑兩份時，兩份必須各自給一個檔。這份登記簿是回收殘骸的唯一
	///   依據，共用同一份時，後起來的那一份會把另一份正在跑的環境當成上一輪的殘骸收掉。行程
	///   啟動時會對它取一把獨佔鎖，取不到就當場結束——共用因此不會安靜地出錯。
	/// - Warning: 放在只有擁有者寫得進去的目錄下。登記簿上的識別碼會被原樣拿去焚毀，別人寫
	///   得進去就等於別人點得動這台機器上的環境。
	@Option(help: "Path to the file recording this process's guests; keep it owner-writable only.")
	public var registry: String?

	/// nymph 的 socket 檔路徑；未給時由 ``UnixSocketNymphTransport/defaultSocketPath(environment:)`` 解出。
	@Option(help: "Path to the nymph socket; defaults to the location nymph itself computes.")
	public var socket: String?

	/// 開環境要經哪一個後端；未給時直連 nymph。
	@Option(help: "Where guests come from: nymph (ask nymph directly) or broker (queue for a seat through a seat broker).")
	public var backend: ExecutionBackendKind = .nymph

	/// 席位代理的 socket 檔路徑；`--backend broker` 時必填，其餘時候不收。
	///
	/// 沒有預設值：席位代理的 socket 放在哪裡由部署決定，猜一個路徑出來，猜錯時看到的只是
	/// 「連不上」，而不是「這個旗標沒給」。
	@Option(help: "Path to the seat broker's socket; required with --backend broker.")
	public var brokerSocket: String?

	/// 每台 guest 要求的 vCPU 數。
	@Option(help: "vCPUs requested for each guest.")
	public var cpus: Int = 4

	/// 每台 guest 要求的記憶體，GiB。
	///
	/// 旗標名寫死成 `--memory-gib`：由屬性名自動推導會拆成 `--memory-gi-b`（縮寫詞全大寫的
	/// 命名慣例與自動推導對不上），而旗標名是對外介面、不該跟著內部命名慣例走。
	@Option(name: .customLong("memory-gib"), help: "Memory in GiB requested for each guest.")
	public var memoryGiB: Int = 4

	/// 等 guest 開到可以收命令的上限，秒。
	@Option(help: "Seconds to wait for a spawned guest to accept commands.")
	public var readinessTimeout: Int = 180

	/// 收下並跑完一件 job 之後就結束行程。
	///
	/// **判準是「處理完一件」而不是「敲過一次站台」**：領件走的是 long-poll，站台端沒有工作時
	/// 會把連線 hold 住再回「此刻沒有」，敲一次就退等於絕大多數情況下什麼都沒跑就結束。
	@Flag(help: "Exit after one job has been handled instead of polling forever.")
	public var once: Bool = false

	/// 收到停止訊號之後，還在跑的那件 job 有多久可以自己跑完，秒。
	///
	/// 寬限用完即焚毀那台 guest，該件 job 以環境層失敗回寫站台——站台端把它讀作可重試，於是
	/// 那件工作會被重新派給別人，而不是掛在執行中直到站台自己判死。
	///
	/// 服務管理器給的收工寬限要設得比這個值長：短於它的話，行程還在寬限之內就被強殺，回寫一樣
	/// 送不出去，這段寬限等於白給。
	@Option(help: "Seconds a running job may keep going after a stop signal before its guest is aborted.")
	public var stopGrace: Int = 30

	/// 一份產物從送出到收完站台回應的上限，秒。
	///
	/// 上傳在 job 跑完之後才開始，**不算進這件 job 的時間上限**；這是另一道只管上傳的保險絲，
	/// 防的是連線卡死，不是限制產物大小——一份產物送得多慢都可以，只要在這段時間內送完。每份
	/// 產物各算各的，重送時重新起算。不大於 0 時取 ``URLSessionTransport/defaultArtifactUploadResourceTimeout``。
	@Option(help: "Seconds one artifact upload may take from send to response; not counted in the job's time limit.")
	public var artifactUploadTimeout: Int = .init(URLSessionTransport.defaultArtifactUploadResourceTimeout)

	/// 紀錄門檻（`--log-level`；未給時看 `LOG_LEVEL`）。
	@OptionGroup
	public var logging: LoggingOptions

	/// 由已解析的旗標值組出送產物用的上傳器；行程內只建一次，理由見
	/// ``URLSessionTransport/init(artifactUploadResourceTimeout:)``。
	///
	/// - Parameter logger: 上傳器寫紀錄的出口。
	/// - Returns: 走上傳專用傳輸的上傳器。
	public func artifactUploader(logger: Logger) -> JobArtifactUploader {
		.init(
			client: .init(transport: URLSessionTransport(artifactUploadResourceTimeout: .init(artifactUploadTimeout))),
			logger: logger
		)
	}

	/// 檢查後端與 socket 旗標搭不搭得起來。
	///
	/// **搭錯一律拒收、不默默忽略**：`--backend broker` 卻只給了 `--socket` 時，照樣跑起來的話
	/// 那一份 socket 路徑根本沒被用到，而操作者以為自己接上了席位代理。
	///
	/// - Throws: `ValidationError`：選了席位代理卻沒給 `--broker-socket`，或兩邊的 socket 旗標
	///   給錯了後端。
	public func validate() throws {
		switch backend {
		case .nymph:
			guard brokerSocket == nil else { throw ValidationError("--broker-socket only applies with --backend broker.") }
		case .broker:
			guard brokerSocket != nil else { throw ValidationError("--backend broker requires --broker-socket.") }
			guard socket == nil else {
				throw ValidationError("--socket only applies with --backend nymph; use --broker-socket.")
			}
		}
	}

	/// 由已解析的旗標值組出開環境的後端，經 Unix socket 連過去。
	///
	/// - Returns: `--backend` 選的那一個後端。
	/// - Throws: `ValidationError`：選了席位代理卻沒給 `--broker-socket`（未經 ``validate()`` 時）。
	public func executionBackend() throws -> any ExecutionBackend {
		switch backend {
		case .nymph:
			return executionBackend(over: UnixSocketNymphTransport(socketPath: resolvedSocketPath))
		case .broker:
			guard let brokerSocket else { throw ValidationError("--backend broker requires --broker-socket.") }
			return executionBackend(over: UnixSocketNymphTransport(socketPath: brokerSocket))
		}
	}

	/// 由已解析的旗標值組出開環境的後端，走給定的傳輸。
	///
	/// - Parameter transport: 與後端之間的線；兩個後端都是一行請求換一行回應。
	/// - Returns: `--backend` 選的那一個後端。
	public func executionBackend(over transport: any NymphTransport) -> any ExecutionBackend {
		switch backend {
		case .nymph:
			NymphExecutionBackend(transport: transport, configuration: backendConfiguration)
		case .broker:
			BrokerExecutionBackend(transport: transport, configuration: backendConfiguration)
		}
	}

	public init() {}

}

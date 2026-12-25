//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
import Logging

/// 把「領一件、收不收、跑、回寫」串成一圈的迴圈。
///
/// 這一層自己不決定任何事：收不收由 ``JobAdmission`` 判、怎麼跑由 ``JobRunner`` 做、產物怎麼送
/// 由 ``JobArtifactUploader`` 管、回寫的重試與續傳由 ``JobResultReporter`` 管。它只負責把這幾者
/// 接起來，並且守住兩件接起來才會出現的事——**游標要一路帶著走**（連沒領到的那些輪次也要，
/// 否則站台端不 hold、long-poll 等於沒開），以及**兩把 token 各走各的**：領件用 runner 認證
/// token，回寫用站台隨該件 job 發的專屬 token，混用即為權限錯置。
///
/// 一次只經手一件 job：多開幾格是容量治理那一片的事，而那一片要先有逾時與殘骸回收才成立。
public struct JobPollingLoop: Sendable {

	// MARK: Public

	/// 這圈迴圈要往哪個站台領件、用哪把 token、開哪一份基底。
	///
	/// ⚠️ 本型別持有 runner 認證 token，故**不合成 `Equatable`**，並且把三條輸出路徑
	/// 一起收口：``description``（插值與 `String(describing:)`）、``debugDescription``
	/// （`String(reflecting:)`）與 ``customMirror``（`dump`）。三者缺一不可——只實作
	/// ``description`` 的話 `dump` 仍走 `Mirror`、把每個儲存屬性照印一遍，token 也在
	/// 其中；沉默更不等於印不出來。站台位址同樣經 ``GitLabAPIError/safeLocation(of:)``
	/// 收斂，因為憑證常被嵌在網址的 userinfo 段。
	public struct Configuration: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {

		/// 印出時一律遮掉 token，站台位址只留 scheme／host／port。
		public var description: String {
			"JobPollingLoop.Configuration(host: \(safeHost), image: \(image), "
				+ "retryInterval: \(retryInterval), keepaliveInterval: \(keepaliveInterval), runnerToken: <redacted>)"
		}

		/// 與 ``description`` 相同；debug 情境更需要這層保護，不是更不需要。
		public var debugDescription: String {
			description
		}

		/// `dump` 走 `Mirror`、繞過上面兩者，故一併收口。
		public var customMirror: Mirror {
			.init(
				self,
				children: [
					"host": safeHost,
					"image": image,
					"runner": runner,
					"retryInterval": retryInterval,
					"keepaliveInterval": keepaliveInterval,
					"runnerToken": "<redacted>"
				],
				displayStyle: .struct
			)
		}

		/// GitLab 站台基底網址。
		public let host: String

		/// runner 認證 token；只用於領件，絕不進回寫路徑，也絕不寫進 log。
		public let runnerToken: String

		/// 每件 job 要從哪一份基底開執行環境。
		public let image: GuestImage

		/// 本機執行面的設定（工作目錄根、shell）。
		public let runner: JobRunnerConfiguration

		/// 領件這一輪沒帶回工作時，隔多久再敲下一次；**失敗與「此刻沒有工作」共用這個秒數**。
		///
		/// 失敗多半是站台或網路暫時不在，退開一段再試即可。沒領到工作也要退：站台端的
		/// long-poll 是盡力而為——它沒把連線 hold 住時（該功能沒開、或連線被中間層提早收掉），
		/// 回應是立刻回來的，本側不退就成了一串緊迴圈，把本來只是閒著的情況變成兩邊都更忙。
		public let retryInterval: TimeInterval

		/// 跑 job 的期間，隔多久向站台報一次「還在跑」（秒）；上限與用途見 ``JobKeepalive``。
		public let keepaliveInterval: TimeInterval

		/// 逐欄建立。
		///
		/// - Parameters:
		///   - host: 站台基底網址。
		///   - runnerToken: runner 認證 token。
		///   - image: 開執行環境用的基底。
		///   - runner: 本機執行面設定；預設值見 ``JobRunnerConfiguration``。
		///   - retryInterval: 領不到件（失敗，或此刻沒有工作）後的退避秒數；預設 30。
		///   - keepaliveInterval: 跑 job 期間向站台回報的間隔秒數；預設
		///     ``JobKeepalive/defaultInterval``，大於 ``JobKeepalive/maximumInterval`` 時以上限計。
		public init(
			host: String,
			runnerToken: String,
			image: GuestImage,
			runner: JobRunnerConfiguration = .init(),
			retryInterval: TimeInterval = 30,
			keepaliveInterval: TimeInterval = JobKeepalive.defaultInterval
		) {
			self.host = host
			self.runnerToken = runnerToken
			self.image = image
			self.runner = runner
			self.retryInterval = retryInterval
			self.keepaliveInterval = keepaliveInterval
		}

		/// 收斂成可安全記錄的站台位址：憑證常被嵌在網址的 userinfo 段。
		private var safeHost: String {
			GitLabAPIError.safeLocation(of: host)
		}
	}

	/// 領件時向站台宣告的能力。
	///
	/// **只宣告這一層真的做得到的**：站台在指派前照這份自述篩，宣告不足會讓需要該能力的 job
	/// 被判死（見 ``RunnerFeatures``），宣告過頭則換成領到之後才失敗。目前為真的兩項：
	///
	/// - `refspecs`：取碼腳本已照站台指定的 refspec 抓（見 ``JobWorkspace``）。
	/// - `upload_multiple_artifacts`：`reports` 類的 `junit`、`codequality` 收得了（見
	///   ``JobArtifactPacking``）。這一項在站台端不分種類，宣告之後任何 `reports` 類的 job 都會派
	///   過來；其餘種類在收件時拒收，訊息指名是哪一項。不宣告的話，只寫了 `junit` 的 job 也會在
	///   站台端直接判死。
	///
	/// 其餘能力尚未實作。
	public static let declaredFeatures: RunnerFeatures = .init(refspecs: true, uploadMultipleArtifacts: true)

	/// 沒給上傳器時用的那一支：上傳專用傳輸、整體時長取
	/// ``URLSessionTransport/defaultArtifactUploadResourceTimeout``。
	///
	/// 做成共用的一份而不是每次建立迴圈各建一個：每建一次上傳專用傳輸就多一個不會釋放的 session。
	public static let defaultUploader: JobArtifactUploader = .init(
		client: .init(
			transport: URLSessionTransport(
				artifactUploadResourceTimeout: URLSessionTransport.defaultArtifactUploadResourceTimeout
			)
		)
	)

	/// 真的睡指定秒數；取消時直接回來，由呼叫端的停止旗標決定下一步。
	///
	/// **這一份叫不醒**：喊停翻的旗標要等睡滿才會被讀到。要讓喊停立刻結束等待，建立迴圈時把
	/// `wait` 換成一支 ``StopSignal`` 的 ``StopSignal/wait(_:)``。
	///
	/// - Parameter seconds: 要睡多久。
	public static func sleep(_ seconds: TimeInterval) async {
		try? await Task.sleep(for: .seconds(seconds))
	}

	/// 直接跑領件那一段，不在外面加任何打斷得了它的東西。
	///
	/// - Warning: 這一份打不斷——領件是 long-poll，連線 hold 多久由站台端決定，喊停要等回應自己
	///   回來才讀得到。要讓喊停立刻結束在飛的領件，建立迴圈時把 `requestScope` 換成一支
	///   ``StopSignal`` 的 ``StopSignal/cancelWhenStopped(_:)``。
	///
	/// - Parameter request: 領件那一段。
	/// - Returns: 領件的結果。
	/// - Throws: 領件自己拋的錯誤。
	public static func requestDirectly(
		_ request: @escaping @Sendable () async throws -> JobRequestResult
	) async throws -> JobRequestResult {
		try await request()
	}

	/// 協議層 client；領件與回寫共用同一個。
	public let client: JobRequestClient

	/// 用哪個後端開執行環境。
	public let backend: any ExecutionBackend

	/// 回寫用的回報器。
	public let reporter: JobResultReporter

	/// 送產物用的上傳器；只在 job 跑完、帶回了產物時才用到。
	public let uploader: JobArtifactUploader

	/// 這圈迴圈的設定。
	public let configuration: Configuration

	/// 領一件：領到就跑完並回寫，沒領到就只把游標帶回來。
	///
	/// - Parameters:
	///   - cursor: 上一輪帶回來的游標；第一輪給 nil。
	///   - logger: 往下交給 ``JobRunner`` 的紀錄出口；不給即取行程裝上的那一份。跑 job 那一層
	///     自己會寫的行見 ``JobRunner``，這一層不重寫一次。
	/// - Returns: 這一輪的處置與下一輪要帶的游標。
	/// - Throws: 領件的連線層錯誤原樣拋出；回寫送不出去時拋 ``JobDeliveryFailure``（已重送過
	///   一次），兩者分開才知道那件 job 有沒有被經手。**跑 job 本身不會拋**——跑不成也是一份
	///   結果，照樣回寫給站台（見 ``JobRunner/run(_:on:streaming:)``）。
	public func poll(cursor: String?, logger: Logger = .init(label: "lab-controller")) async throws -> JobCycle {
		// 只有領件這一段包在可取消的範圍裡：跑 job 與回寫都在後面，那兩段被取消等於把一件
		// 已經經手的 job 丟掉，站台端會看到它一路掛到自己判死。
		let result: JobRequestResult = try await requestScope {
			try await client.requestJob(
				host: configuration.host,
				token: configuration.runnerToken,
				lastUpdate: cursor,
				info: .init(features: Self.declaredFeatures)
			)
		}
		guard case let .assigned(job) = result.outcome else {
			return .init(disposition: .idle, cursor: result.lastUpdate)
		}
		// 回寫一律用站台隨這件 job 發的專屬 token；runner 認證 token 到上面那一行為止。
		let target: JobReportTarget = .init(host: configuration.host, identifier: job.id, token: job.token)
		switch JobAdmission.review(job) {
		case let .rejected(rejection):
			let delivery: JobReportDelivery = try await deliver(Self.report(of: rejection), to: target, of: job.id)
			return .init(disposition: .refused(jobIdentifier: job.id, delivery: delivery), cursor: result.lastUpdate)
		case let .accepted(plan):
			// 跑的期間一路向站台回報；站台說這件 job 已不在執行中時按下這支訊號，跑 job 那一層據此
			// 焚毀環境。回報在 job 跑完、回寫之前收掉並等它真的停下：晚到的一次「還在跑」與終態
			// 交錯送上去，站台端看到的順序就不保證了。
			let cancellation: StopSignal = .init()
			let keeping: Task<Void, Never> = keepAlive(target, signaling: cancellation, logger: logger)
			let live: JobLiveTrace = .init()
			let pushing: Task<Int, Never> = pushTrace(from: live, to: target, signaling: cancellation, logger: logger)
			let runner: JobRunner = .init(
				backend: backend,
				configuration: configuration.runner,
				abortAfterStop: abortRunningJob,
				abortWhenCanceled: { await cancellation.untilStopped() },
				logger: logger
			)
			let finished: JobRunReport = await runner.run(plan, on: configuration.image, streaming: live)
			// 產物在回報收掉之前送：一份大的產物要送很久，這段期間站台端仍要看得到這件 job 還在跑，
			// 而站台若在途中取消了它，也要靠回報那一支才看得到。
			let report: JobRunReport = await Self.uploadingArtifacts(
				of: finished,
				with: uploader,
				to: target,
				masker: plan.masker,
				canceled: cancellation.isStopped
			)
			// 推送線也要先停下才回寫：兩邊同時附 log，位移會互相踩到。
			keeping.cancel()
			pushing.cancel()
			await keeping.value
			let confirmedOffset: Int = await pushing.value
			let delivery: JobReportDelivery = try await deliver(report, to: target, of: job.id, resumingFrom: confirmedOffset)
			return .init(
				disposition: .handled(jobIdentifier: job.id, outcome: report.outcome, delivery: delivery),
				cursor: result.lastUpdate,
				stages: report.stages
			)
		}
	}

	/// 一直領到被喊停。
	///
	/// 領件那一步失敗不結束迴圈：站台不在、網路斷一下都屬於「等一下再試」，就地退出會讓這台
	/// runner 從此不再出現在站台的候選裡，而沒有任何人會發現。**回寫失敗則不同**：那件 job 已經
	/// 經手過，紀錄要指名是哪一件，而 `--once` 照樣在那裡收工。
	///
	/// **沒領到工作也要退開一段再敲**：站台端的 long-poll 是盡力而為，它沒把連線 hold 住時
	/// 回應立刻就回來，本側不退就會以每秒十幾次的速度重敲同一支端點——那既是對站台的無謂
	/// 壓力，也會把紀錄灌成一片同一行字。退避秒數與領件失敗共用 ``Configuration/retryInterval``。
	///
	/// - Important: 喊停打斷得了的只有兩處：兩輪之間的退避、以及在飛的領件。退避注入
	///   ``StopSignal/wait(_:)`` 當 `wait` 即叫得醒；領件注入
	///   ``StopSignal/cancelWhenStopped(_:)`` 當 `requestScope` 即打得斷——領件是 long-poll，
	///   連線 hold 多久由站台端決定，不打斷就得等回應自己回來。兩者沒注入時各自退回預設的
	///   ``sleep(_:)`` 與 ``requestDirectly(_:)``、只能等。
	///
	/// - Important: 跑到一半的 job 不被取消——從中間丟下會留下一台沒人收的 guest，以及站台端一件
	///   永遠停在執行中的 job，故取消的範圍收在領件那一段之內（見 ``poll(cursor:logger:)``）。給了
	///   `abortRunningJob` 時它有一段寬限可以自己跑完，逾時則焚毀環境、以環境層失敗回寫（見
	///   ``JobRunner``）。回寫重送前的等待走另一支 ``resendWait``、同樣不受喊停影響，理由見
	///   ``deliver(_:to:of:resumingFrom:)``。
	///
	/// - Note: 打斷領件拋回來的取消不記成故障——喊停後迴圈就地收工，不寫 `poll failed`、也不再
	///   退避一輪。
	///
	/// - Parameters:
	///   - cursor: 起始游標；預設 nil。
	///   - stopAfterFirstJob: 經手完一件 job（含拒收）就結束。
	///   - isStopped: 每一輪開始前問一次要不要停。
	///   - logger: 一行一件事的紀錄出口；**這條路徑不帶任何 token**。這一層只送出紀錄、不決定
	///     它們最後寫去哪裡，後端由組裝行程的那一端裝上。同一份會往下交給 ``JobRunner``，跑 job
	///     那一層的環境層事件因此與迴圈的行落在同一個出口。
	public func run(
		startingAt cursor: String? = nil,
		stopAfterFirstJob: Bool,
		isStopped: @Sendable () -> Bool,
		logger: Logger
	) async {
		var currentCursor: String? = cursor
		while !isStopped() {
			let cycle: JobCycle
			do {
				cycle = try await poll(cursor: currentCursor, logger: logger)
			} catch let failure as JobDeliveryFailure {
				// 回寫失敗與領件失敗的下一步相反：這件 job 已經被這台機器經手過，接著去領第二件
				// 等於在同一台機器上疊工作，`--once` 也會失去「經手一件即收工」的意思。站台端那件
				// 停在執行中已無從補救（重送在 ``deliver(_:to:of:resumingFrom:)`` 裡試過了），至少要留下座標。
				logger.error(
					"job \(failure.jobIdentifier) report failed: \(GitLabAPIError.safeDescription(of: failure.cause))"
				)
				if stopAfterFirstJob { return }
				await wait(configuration.retryInterval)
				continue
			} catch {
				// 喊停打斷在飛的領件時，回來的是取消類錯誤——那不是故障，就地收工：記成 `poll failed`
				// 會讓每次正常停止都在紀錄裡留一行假錯誤，再退避一輪更是白等。不分類錯誤型別、改問
				// 旗標，`URLError(.cancelled)` 與 `CancellationError` 兩種形狀都收得住。
				if isStopped() { return }
				// 錯誤一律經 ``GitLabAPIError/safeDescription(of:)`` 再印：協議層自己拋的錯誤確實
				// 已把站台網址收斂成 scheme／host／port，但傳輸層不是——`URLSession` 連不上時拋的
				// `URLError` 原樣往上傳，`userInfo` 裡帶著送出去的整條網址，`--host` 的 userinfo 段
				// 收得下憑證。這條路在站台不在時每個退避週期就走一次。
				logger.error("poll failed: \(GitLabAPIError.safeDescription(of: error))")
				await wait(configuration.retryInterval)
				continue
			}
			currentCursor = cycle.cursor
			logger.log(level: .info, "\(Self.summary(of: cycle))")
			if stopAfterFirstJob, cycle.didHandleJob { return }
			// 這一輪沒有工作：退開再敲。站台 hold 住時這段等待只是把下一次敲門往後挪一點，
			// 站台沒 hold 時它就是唯一擋住緊迴圈的東西——退避留在迴圈這一層，`poll(cursor:logger:)`
			// 維持「敲一次、把結果帶回來」不自己等待。
			if case .idle = cycle.disposition {
				await wait(configuration.retryInterval)
			}
		}
	}

	/// 逐欄建立。
	///
	/// - Parameters:
	///   - client: 協議層 client。
	///   - backend: 執行後端。
	///   - reporter: 回寫用的回報器。
	///   - uploader: 送產物用的上傳器；預設為 ``defaultUploader``。正式路徑給一支以
	///     ``URLSessionTransport/init(artifactUploadResourceTimeout:)`` 建的，行程內只建一次。
	///   - configuration: 迴圈設定。
	///   - wait: 兩輪之間退避時等待的方式；不給即真的睡指定秒數。
	///   - resendWait: 回寫重送前等待的方式；不給即真的睡指定秒數。
	///   - requestScope: 領件那一段跑在什麼範圍裡；不給即直接跑、打不斷。
	///   - abortRunningJob: 收到停止訊號、寬限也用完時才回來的等待；預設不給，執行中的 job 跑
	///     多久就等多久。
	///   - keepaliveWait: 跑 job 期間兩次回報之間等待的方式；不給即真的睡指定秒數。不吃喊停：喊停
	///     之後那段寬限裡 job 仍在跑，站台端照樣要看得到它。
	///   - traceWait: 跑 job 期間兩次推送 log 之間等待的方式；不給即真的睡指定秒數。同樣不吃喊停。
	public init(
		client: JobRequestClient = .init(),
		backend: any ExecutionBackend,
		reporter: JobResultReporter = .init(),
		uploader: JobArtifactUploader = JobPollingLoop.defaultUploader,
		configuration: Configuration,
		wait: (@Sendable (TimeInterval) async -> Void)? = nil,
		resendWait: (@Sendable (TimeInterval) async -> Void)? = nil,
		requestScope: (@Sendable (
			@escaping @Sendable () async throws -> JobRequestResult
		) async throws -> JobRequestResult)? = nil,
		abortRunningJob: (@Sendable () async -> Void)? = nil,
		keepaliveWait: (@Sendable (TimeInterval) async -> Void)? = nil,
		traceWait: (@Sendable (TimeInterval) async -> Void)? = nil
	) {
		self.client = client
		self.backend = backend
		self.reporter = reporter
		self.uploader = uploader
		self.configuration = configuration
		self.wait = wait ?? JobPollingLoop.sleep
		self.resendWait = resendWait ?? JobPollingLoop.sleep
		self.requestScope = requestScope ?? JobPollingLoop.requestDirectly
		self.abortRunningJob = abortRunningJob
		self.keepaliveWait = keepaliveWait ?? JobPollingLoop.sleep
		self.traceWait = traceWait ?? JobPollingLoop.sleep
	}

	// MARK: Internal

	/// 跑完之後把帶回來的產物送上站台，再把結果併進這件 job 的結果。
	///
	/// 沒有產物時不呼叫上傳器、結果原樣交回。站台已經取消這件 job 時**不送**：job token 在那一刻已
	/// 失效，送出去只會換回一串 403；只在 trace 留一行說明、終態不改——取消的這件 job 站台端已有
	/// 定論。job 本身失敗時照送：會在那時帶回來的，本來就是條件為 `on_failure` 或 `always` 的產物。
	///
	/// - Parameters:
	///   - report: 跑完的結果。
	///   - uploader: 送產物用的上傳器。
	///   - target: 回寫座標；上傳用的同樣是這件 job 的專屬 token。
	///   - masker: trace 行的遮蔽規則。
	///   - canceled: 站台是否已經取消這件 job。
	/// - Returns: 併入上傳結果之後的結果。
	internal static func uploadingArtifacts(
		of report: JobRunReport,
		with uploader: JobArtifactUploader,
		to target: JobReportTarget,
		masker: TraceMasker,
		canceled: Bool
	) async -> JobRunReport {
		guard !report.artifacts.isEmpty else { return report }
		guard !canceled else {
			return JobArtifactUploadSummary(traceLines: ["站台已取消這件 job，產物不上傳。"]).applied(to: report)
		}
		return await uploader.upload(report.artifacts, to: target, masker: masker).applied(to: report)
	}

	/// 把一輪的處置寫成一行紀錄。
	///
	/// 跑過 job 的那一行尾端帶分段時間表：`stageElapsed=<段名>:<秒>,<段名>:<秒>…`，數字與 trace 上
	/// 各段的 `elapsed` 相同。整張表不含空白，這一行因此仍以空白切得開欄位；一段都沒有時整欄不寫。
	///
	/// - Parameter cycle: 這一輪的結果。
	/// - Returns: 一行紀錄；不含任何 payload 衍生字串。
	internal static func summary(of cycle: JobCycle) -> String {
		switch cycle.disposition {
		case .idle:
			return "no job available"
		case let .handled(identifier, outcome, delivery):
			let line: String = "job \(identifier) outcome=\(outcome.rawValue) "
				+ "acceptance=\(delivery.acceptance.rawValue) traceComplete=\(delivery.traceIsComplete)"
			guard !cycle.stages.isEmpty else { return line }
			let stages: String = cycle.stages.map { "\($0.stage):\($0.formattedElapsed)" }.joined(separator: ",")
			return "\(line) stageElapsed=\(stages)"
		case let .refused(identifier, delivery):
			return "job \(identifier) refused acceptance=\(delivery.acceptance.rawValue)"
		}
	}

	/// 跑 job 期間兩次推送 log 之間等待的方式；測試靠它決定什麼時候送下一段、不真的睡。
	internal let traceWait: @Sendable (TimeInterval) async -> Void

	// MARK: Private

	/// 把一次拒收轉成要回寫給站台的那份結果。
	///
	/// 結果類別取「job 失敗」而不是「系統失敗」：拒收的失敗分類固定是「程式錯、不重試」
	/// （見 ``JobAdmission/Rejection/failureReason``），而本側的「系統失敗」在紀錄上讀作
	/// 可重試——兩者放在同一份結果裡會自相矛盾，事後查 log 與查站台會得到相反的結論。
	///
	/// - Parameter rejection: 拒收的內容。
	/// - Returns: 帶著拒收理由的結果；trace 已過遮蔽。
	private static func report(of rejection: JobAdmission.Rejection) -> JobRunReport {
		.init(outcome: .jobFailed, failureReason: rejection.failureReason, trace: rejection.traceMessage)
	}

	/// 兩輪之間退避時等待的方式；測試注入不真的睡的版本。
	///
	/// **只管迴圈自己的退避**：這幾處醒來後下一步都是回到 `while` 條件重問要不要停，提早醒
	/// 只會提早收工。回寫重送的等待走 ``resendWait``、不共用這一支。
	private let wait: @Sendable (TimeInterval) async -> Void

	/// 回寫重送前等待的方式；測試注入不真的睡的版本。
	///
	/// 與 ``wait`` 分開的理由見 ``deliver(_:to:of:resumingFrom:)``：那一段等完就直接往站台送
	/// 第二次，被提早叫醒等於對著同一個故障端點立刻重送。
	private let resendWait: @Sendable (TimeInterval) async -> Void

	/// 領件那一段跑在什麼範圍裡；注入 ``StopSignal/cancelWhenStopped(_:)`` 即可讓喊停把在飛的
	/// long-poll 直接打斷。
	///
	/// - Important: 範圍只框得住領件——跑 job 與回寫刻意留在外面，理由見 ``poll(cursor:logger:)`` 內的
	///   註解。
	private let requestScope: @Sendable (
		@escaping @Sendable () async throws -> JobRequestResult
	) async throws -> JobRequestResult

	/// 執行中的 job 在收到停止訊號之後還有多久可以自己跑完；等待回來即焚毀環境。
	///
	/// - Important: 與 ``requestScope`` 的取消互不相干——那一支打斷的是還沒領到東西的等待，
	///   這一支處理的是已經領到、跑到一半的 job：結果照樣回寫得出去（環境層失敗），只是不再等
	///   它自己跑完。nil ＝ 不設寬限。
	private let abortRunningJob: (@Sendable () async -> Void)?

	/// 跑 job 期間兩次回報之間等待的方式；測試注入不真的睡的版本。
	///
	/// 不與 ``wait`` 共用：那一支吃喊停、喊停後一秒都不等，而喊停之後的寬限裡 job 還在跑——
	/// 回報在那時停掉，站台端取消了這件 job 這一側也看不到。
	private let keepaliveWait: @Sendable (TimeInterval) async -> Void

	/// 起一條線，在跑 job 的期間定期向站台回報「還在跑」。
	///
	/// - Parameters:
	///   - target: 回寫座標。
	///   - cancellation: 站台說這件 job 已不在執行中時要按下的那支訊號。
	///   - logger: 紀錄出口；這條路徑不帶任何 token。
	/// - Returns: 回報的那支 task；取消它即收線。
	private func keepAlive(
		_ target: JobReportTarget,
		signaling cancellation: StopSignal,
		logger: Logger
	) -> Task<Void, Never> {
		let keepalive: JobKeepalive = .init(
			client: client,
			target: target,
			interval: configuration.keepaliveInterval,
			wait: keepaliveWait
		)
		return .init { await keepalive.run(signaling: cancellation, logger: logger) }
	}

	/// 把一份結果送回站台；第一次送不出去就退開一段再送一次。
	///
	/// 這件 job 已經在這台機器上經手完了，結果沒送到站台端就等於整趟白跑：站台看不到終態，
	/// 那件 job 會一路掛到它自己判死為止。重送不會把 log 寫重——trace 是帶偏移送的，站台
	/// 收過的部分會在回應裡把偏移指回來（見 ``JobResultReporter``）。
	///
	/// 兩次都送不出去才拋，且拋的是帶著 job 識別碼的 ``JobDeliveryFailure``，不是原始的連線
	/// 層錯誤：呼叫端要靠這個型別分辨「沒領到」與「領到跑完但送不回去」。
	///
	/// **中間那段等待喊停也不會縮短**：它走的是 ``resendWait``、不是迴圈那支叫得醒的 ``wait``。
	/// 等完就直接往站台送第二次，提早醒等於對著仍在故障的端點立刻重送——這件 job 的結果就這
	/// 一次機會，退避縮成零等於把它丟掉。
	///
	/// - Parameters:
	///   - report: 要送出的結果。
	///   - target: 回寫座標。
	///   - identifier: 這份結果屬於哪一件 job。
	///   - confirmedOffset: 跑的期間站台已經確認收到的 trace 位移；兩次都從這裡接，預設從頭送。
	/// - Returns: 站台收下的方式。
	/// - Throws: 兩次都失敗時拋 ``JobDeliveryFailure``。
	private func deliver(
		_ report: JobRunReport,
		to target: JobReportTarget,
		of identifier: Int,
		resumingFrom confirmedOffset: Int = 0
	) async throws -> JobReportDelivery {
		do {
			return try await reporter.report(report, to: target, resumingFrom: confirmedOffset)
		} catch {
			await resendWait(configuration.retryInterval)
		}
		do {
			return try await reporter.report(report, to: target, resumingFrom: confirmedOffset)
		} catch {
			throw JobDeliveryFailure(jobIdentifier: identifier, cause: error)
		}
	}

}

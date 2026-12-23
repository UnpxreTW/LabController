//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation

/// 經席位代理開環境的 ``ExecutionBackend``：開環境前先排隊等一個席位，輪到了才由席位代理向
/// nymph 開機。
///
/// **與 ``NymphExecutionBackend`` 只差開環境那一則**：席位代理在自己的 socket 上收的其餘四則
/// 與 nymph 同形、回應也同形，這一型因此只換掉 `spawn` 送出去的那一行，其餘原樣交給裡面那一份
/// ``NymphExecutionBackend``——兩邊對回應、錯誤碼與注入檔的處理不會各寫一份而慢慢分岔。
///
/// **等席逾時、記憶體不夠與網路未備妥都收成「當下沒有餘裕」**：`seat_wait_timeout`、
/// `insufficient_memory` 與 `network_not_ready` 都只表示這一刻開不起來、晚一點多半就開得起來，
/// 與 nymph 的 `admission_denied` 同一類，呼叫端照既有的重問迴圈等下去
/// （見 ``ExecutionBackendError/capacityUnavailable(detail:)``）。
public struct BrokerExecutionBackend: ExecutionBackend {

	// MARK: Public

	/// 送給席位代理的來源；席位代理依它決定這個請求排進哪一條隊。
	public static let tenant: String = "gitlab-ci"

	/// 開機就緒之後至少留給這件 job 的時間；算等席時間時與就緒等待一起從剩餘預算扣掉。
	///
	/// 不扣的話，席位可能在預算只剩開機那一段時才輪到：開出來的環境一到就碰上時間上限，什麼都
	/// 沒跑就被焚毀，佔掉的那一席卻是別件 job 等著要的。六十秒是取碼與收尾的量級，不是精算值。
	public static let reservedAfterReady: Duration = .seconds(60)

	/// 等席時間的下限。
	///
	/// **不送 0、也不省略**：照席位代理的協定，不帶等席秒數的請求不排隊、直接開機，等於插隊；
	/// 0 的意思協定沒有寫明。剩餘預算已經不夠排隊時仍送一秒——有空位就照席位規則拿到，沒有就
	/// 回逾時，交給呼叫端的時間上限收場。
	public static let minimumSeatWait: Duration = .seconds(1)

	/// 取消時撤回：席位代理看到連線關掉，就讓還在排隊的請求離隊；已經在開機的，開好之後由它焚毀。
	public var withdrawsSpawnOnCancellation: Bool {
		true
	}

	/// 排隊等一個席位、開一台 guest、等到可以收命令，再把注入檔逐份寫進去。
	///
	/// 等席時間取這件 job 剩下的時間預算，扣掉就緒等待與 ``reservedAfterReady``，一次長等待、
	/// 不切成短段重問（見 ``seatWait(until:now:readinessTimeout:)``）。等的期間 Task 被取消就關掉
	/// 那條連線、不再等（見 ``withdrawsSpawnOnCancellation``）。
	///
	/// - Parameter specification: 基底與注入檔。
	/// - Returns: 新 guest 的識別碼。
	/// - Throws: ``ExecutionBackendError``；時限內沒輪到席位時為
	///   ``ExecutionBackendError/capacityUnavailable(detail:)``。
	public func spawn(_ specification: GuestSpecification) async throws -> GuestIdentifier {
		let seatWait: Duration = Self.seatWait(
			until: GuestStartDeadline.current,
			now: now(),
			readinessTimeout: .seconds(configuration.readinessTimeoutSeconds)
		)
		// 線上欄位是整秒：`seatWait(until:now:readinessTimeout:)` 只回整秒，這裡不會捨掉任何東西。
		let seatWaitSeconds: Int = .init(seatWait.components.seconds)
		return try await core.spawn(specification, closingOnCancellation: true) { base in
			BrokerRequest.spawn(.init(base, tenant: Self.tenant, seatWaitSeconds: seatWaitSeconds))
		}
	}

	/// 在指定 guest 裡跑一道命令；同 ``NymphExecutionBackend/exec(_:in:)``。
	///
	/// - Parameters:
	///   - command: 可執行檔與其參數。
	///   - guest: 在哪台裡跑。
	/// - Returns: 結束碼與兩道輸出。
	/// - Throws: ``ExecutionBackendError``。
	public func exec(_ command: [String], in guest: GuestIdentifier) async throws -> CommandResult {
		try await core.exec(command, in: guest)
	}

	/// 當下有哪些 guest，含已停止的；同 ``NymphExecutionBackend/ps()``。
	///
	/// - Returns: 各 guest 的當下樣子。
	/// - Throws: ``ExecutionBackendError``。
	public func ps() async throws -> [GuestSummary] {
		try await core.ps()
	}

	/// 查單一 guest；同 ``NymphExecutionBackend/status(of:)``。
	///
	/// - Parameter guest: 識別碼。
	/// - Returns: 當下樣子。
	/// - Throws: ``ExecutionBackendError``。
	public func status(of guest: GuestIdentifier) async throws -> GuestSummary {
		try await core.status(of: guest)
	}

	/// 清掉一台 guest，並把它佔的那一席放掉；同 ``NymphExecutionBackend/destroy(_:)``。
	///
	/// - Parameter guest: 識別碼。
	/// - Throws: ``ExecutionBackendError``。
	public func destroy(_ guest: GuestIdentifier) async throws {
		try await core.destroy(guest)
	}

	/// 建立。
	///
	/// - Parameters:
	///   - transport: 與席位代理之間的線；一行請求換一行回應，與 nymph 的同形。
	///   - configuration: 開 guest 用的參數。
	///   - now: 取當下時刻；算等席秒數與回推開機時刻都用它，測試注入固定時鐘。
	public init(
		transport: any NymphTransport,
		configuration: NymphBackendConfiguration,
		now: @escaping @Sendable () -> Date = Date.init
	) {
		self.configuration = configuration
		self.now = now
		self.core = .init(transport: transport, configuration: configuration, now: now)
	}

	// MARK: Internal

	/// 由這件 job 的時間上限算出要排隊等多久。
	///
	/// - Parameters:
	///   - deadline: 這件 job 的時間上限；nil＝呼叫端沒有上限可給，取下限。
	///   - now: 當下時刻。
	///   - readinessTimeout: 輪到席位之後等開機就緒的上限；取整秒。
	/// - Returns: 剩餘預算扣掉就緒等待與 ``reservedAfterReady``，捨去到整秒，不小於 ``minimumSeatWait``。
	internal static func seatWait(until deadline: Date?, now: Date, readinessTimeout: Duration) -> Duration {
		guard let deadline else { return minimumSeatWait }
		let remaining: TimeInterval = deadline.timeIntervalSince(now)
			- TimeInterval((readinessTimeout + reservedAfterReady).components.seconds)
		guard remaining >= TimeInterval(minimumSeatWait.components.seconds) else { return minimumSeatWait }
		// 先比再轉：預算極大時直接轉整數會溢位。
		guard remaining < TimeInterval(Int64.max) else { return .seconds(Int64.max) }
		return .seconds(Int64(remaining.rounded(.down)))
	}

	// MARK: Private

	/// 開 guest 用的參數；就緒等待的秒數也從這裡取。
	private let configuration: NymphBackendConfiguration

	/// 取當下時刻。
	private let now: @Sendable () -> Date

	/// 實際送請求、解回應的那一份；除了開環境那一行之外，全部原樣交給它。
	private let core: NymphExecutionBackend
}

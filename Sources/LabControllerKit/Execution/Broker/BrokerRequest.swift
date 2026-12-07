//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

/// 送給席位代理的開環境請求，本側的線上形狀。
///
/// **只另外定義 `spawn` 這一則**：席位代理在同一條 socket 上收的其餘四則（`execute`、`list`、`status`、
/// `destroy`）與 nymph 的線上形狀相同，原樣走 ``NymphRequest``；回應也與 nymph 的相同，原樣以
/// ``NymphResponse`` 解。這一則多出來的兩欄是席位代理排隊發席位要的，nymph 本身不認得。
///
/// **線上形狀同 ``NymphRequest``**：帶關聯值的列舉經合成的 `Encodable` 編成
/// `{"spawn":{"_0":{…}}}`，由測試以逐欄 JSON 釘住（見 `BrokerExecutionBackendTests`）。
internal enum BrokerRequest: Encodable, Equatable {

	/// 排隊等一個席位，輪到了才開一個 guest。
	case spawn(SpawnParams)

	/// `spawn` 的參數：nymph 的六欄，加上來源與等席秒數。
	///
	/// **兩欄一律送出**：照席位代理的協定，不帶等席秒數的請求不排隊、直接開機，等於繞過席位的
	/// 先後順序；經席位代理開環境卻不排隊，就失去了走這條路的理由。
	internal struct SpawnParams: Encodable, Equatable {

		/// 以 nymph 那一份參數加上兩欄建立。
		///
		/// - Parameters:
		///   - base: nymph 的六欄。
		///   - tenant: 來源。
		///   - seatWaitSeconds: 等席秒數。
		internal init(_ base: NymphRequest.SpawnParams, tenant: String, seatWaitSeconds: Int) {
			self.golden = base.golden
			self.os = base.os
			self.cpus = base.cpus
			self.memoryGiB = base.memoryGiB
			self.wait = base.wait
			self.readinessTimeoutSeconds = base.readinessTimeoutSeconds
			self.tenant = tenant
			self.seatWaitSeconds = seatWaitSeconds
		}

		/// 基底別名。
		internal var golden: String

		/// 要開哪一種 guest。
		internal var os: NymphGuestKind

		/// 要求的 vCPU 數。
		internal var cpus: Int

		/// 要求的記憶體，GiB。
		internal var memoryGiB: Int

		/// 是否等到可以收命令才回。
		internal var wait: Bool

		/// 等開機就緒的上限，秒。
		internal var readinessTimeoutSeconds: Int

		/// 這個請求從哪裡來；席位代理依它決定排進哪一條隊。
		internal var tenant: String

		/// 最多排隊等幾秒；時限內沒輪到，席位代理回 `seat_wait_timeout`。
		internal var seatWaitSeconds: Int
	}
}

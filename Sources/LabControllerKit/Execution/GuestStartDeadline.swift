//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation

/// 正在開環境的那件 job 的時間上限。
///
/// **走 task-local、不走參數**：``ExecutionBackend/spawn(_:)`` 只收 ``GuestSpecification``，而
/// 這個時刻只有排隊等席位的後端用得到。改協議要動每一個實作與包在外面的每一層；塞進規格則
/// 讓每個後端都得先知道自己正在幫哪一件 job 開環境。task-local 由開環境的那一方（``JobRunner``）
/// 設、用得到的後端自己讀，中間包幾層都不必轉手。
///
/// 只在開環境那一次呼叫期間有值；沒有值＝呼叫端沒有時間上限可給。
internal enum GuestStartDeadline {

	/// 這件 job 的時間上限；不在 job 裡開環境時為 nil。
	@TaskLocal
	internal static var current: Date?
}

//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation

/// 分段時間表上的一段：段名，以及這一段開始時離時間原點多久。
///
/// 與 trace 上那張時間表（見 ``JobRunner``）是同一次標記的兩份呈現：trace 那一份隨 job 回寫給
/// 站台，這一份留在跑 job 的這一側。段名與秒數因此逐段相同，兩邊可以直接對照。
public struct JobStageTiming: Sendable, Equatable {

	// MARK: Public

	/// 段名；不含空白，步驟一律是 `step[<索引>]`、不帶 payload 給的名字。
	public let stage: String

	/// 這一段開始時，離時間原點多少秒。
	///
	/// - Important: 這不是這一段花了多久：一段的長度是下一段的值減去這一段的值。最後一段是收尾，
	///   它的值是從鋪好檔案樹到收尾的總長，正常跑完時不含之後的焚毀環境、上傳產物與回寫。
	public let elapsed: TimeInterval

	/// 逐欄建立。
	///
	/// - Parameters:
	///   - stage: 段名；不得含空白。
	///   - elapsed: 這一段開始時離時間原點多少秒。
	public init(stage: String, elapsed: TimeInterval) {
		self.stage = stage
		self.elapsed = elapsed
	}

	// MARK: Internal

	/// 固定印到毫秒的秒數；trace 與紀錄共用這一種寫法，同一段在兩邊才會是同一個字串。
	internal var formattedElapsed: String {
		.init(format: "%.3f", elapsed)
	}
}

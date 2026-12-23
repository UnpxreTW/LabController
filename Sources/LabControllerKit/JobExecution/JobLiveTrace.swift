//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
import Synchronization

/// 跑 job 的期間就可以送上站台的那一段 trace。
///
/// 內容只來自 ``JobRunner`` 的 trace 抄本已經放行（遮蔽過）的部分，位移因此是遮蔽之後的
/// byte 數，與站台端的位移同一把尺。抄本第一次收攏時這一份就凍結：收攏之後才補進抄本的行
/// （環境沒能焚毀的說明、被放手的工作線跑完後寫的幾行）一律留給跑完之後的那次回報送。
///
/// **凍結是為了讓站台上的內容永遠是最終 trace 的前綴**：送上站台的 bytes 收不回來，而終態回報
/// 是從這一份確認到的位置往後接。收攏之後若還接得進來，站台上會多出一段最終 trace 裡排在別處、
/// 甚至根本沒有的內容，續傳的位置從此與最終 trace 對不上。
public final class JobLiveTrace: Sendable {

	// MARK: Public

	/// 目前累積的 byte 數。
	public var byteCount: Int {
		state.withLock { $0.content.count }
	}

	/// 是否已凍結；凍結之後不再增加內容。
	public var isFrozen: Bool {
		state.withLock { $0.isFrozen }
	}

	/// 建立一份空的。
	public init() {}

	/// 取出自 `offset` 起、至多 `limit` 個 byte。
	///
	/// - Parameters:
	///   - offset: 起始位移；超出現有內容時回空。
	///   - limit: 最多取幾個 byte；不大於零時回空。
	/// - Returns: 這一段內容。
	public func bytes(from offset: Int, limit: Int) -> Data {
		state.withLock { state in
			guard
				offset >= 0,
				offset < state.content.count,
				limit > 0
			else { return .init() }
			let end: Int = offset + min(limit, state.content.count - offset)
			return state.content.subdata(in: offset ..< end)
		}
	}

	// MARK: Internal

	/// 接上一段已放行的內容；凍結之後什麼都不做。
	///
	/// - Parameter released: 抄本剛放行的那一段。
	internal func append(_ released: String) {
		state.withLock { state in
			guard !state.isFrozen else { return }
			state.content.append(contentsOf: released.utf8)
		}
	}

	/// 凍結；之後再接的內容一律不收。
	internal func freeze() {
		state.withLock { $0.isFrozen = true }
	}

	// MARK: Private

	/// 累積的內容與凍結旗標。
	private struct State {

		/// 已接上的內容。
		internal var content: Data = .init()

		/// 凍結了沒。
		internal var isFrozen: Bool = false
	}

	/// 受鎖保護的內部狀態。
	private let state: Mutex<State> = .init(.init())
}

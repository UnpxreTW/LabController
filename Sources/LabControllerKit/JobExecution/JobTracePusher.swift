//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
import Logging

/// 跑 job 的期間，把 trace 已放行的部分逐段附到站台上。
///
/// 每隔一段取 ``JobLiveTrace`` 裡還沒送過的內容，經 `PATCH /jobs/:id/trace` 附上去；站台說收到
/// 哪裡就從哪裡續。結束時回傳站台最後確認收到的位移，跑完之後的那次回報從那裡往後接。
///
/// 送出的只有 ``JobLiveTrace`` 凍結前的內容，因此站台上的 bytes 恆為最終 trace 的前綴。
///
/// - Important: **送出失敗不停手**（連線失敗或非預期的狀態碼）。站台或網路暫時不在時，這一段送不
///   出去不影響 job 本身；下一輪從同一個位移再送一次。
///
/// - Important: **站台叫停時只回報、不自己按停止訊號**。403 涵蓋好幾種來源：job 已不在執行中
///   （帶 `Job-Status`），也有 job token 失效與 trace 超限（不帶）。後兩種下 job 本身可能還好好在
///   跑，要不要因此結束它由持有這條線的那一層決定；這裡把狀態碼與 `Job-Status` 原樣交回去。
public struct JobTracePusher: Sendable {

	// MARK: Public

	/// 這條線怎麼結束的，連同站台最後確認收到的位移。
	public struct Outcome: Sendable, Equatable {

		/// 站台最後確認收到的 byte 位移。
		///
		/// 被取消時在飛的那一段可能已經被站台收下、這裡卻沒算進去，這時位移偏小；接續的回報要以
		/// 站台在 416 裡給的位置為準。
		public let confirmedOffset: Int

		/// 結束的原因。
		public let ending: Ending
	}

	/// 結束的原因。
	public enum Ending: Sendable, Equatable {

		/// 被呼叫端取消。
		case cancelled

		/// 站台回 403，或回應的 `Job-Status` 表示 job 已不在執行中（判準同 ``TraceAck/isAborted``）。
		///
		/// - Parameters:
		///   - statusCode: 回應的狀態碼。
		///   - jobStatus: 回應的 `Job-Status` 原值；沒帶為 nil。
		case aborted(statusCode: Int?, jobStatus: String?)

		/// 站台給的位置與本側的內容對不上：超出本側現有的長度、照常收下時沒有往前、要求重同步卻沒給
		/// 位置，或剛從那個位置送出又被要求回到同一個位置。
		///
		/// 位置對不上時沒有依據決定下一段從哪裡送，於是停手，交給跑完之後的那次回報處理。
		case diverged
	}

	/// 預設的推送間隔（秒）。
	public static let defaultInterval: TimeInterval = 3

	/// 間隔的上限（秒）。
	///
	/// 間隔就是站台上的 log 落後於實際執行的最長一段；再長就不算即時。
	public static let maximumInterval: TimeInterval = 60

	/// 單次推送的預設上限（byte）。
	public static let defaultChunkBytes: Int = 128 * 1024

	/// 協議層 client。
	public let client: JobRequestClient

	/// 回報座標；用的是站台隨這件 job 發的專屬 token。
	public let target: JobReportTarget

	/// 實際採用的推送間隔；已收在一秒到 ``maximumInterval`` 之間。
	public let interval: TimeInterval

	/// 單次推送的上限（byte）；至少一個 byte。
	public let chunkBytes: Int

	/// 每隔一段把還沒送過的內容附上去，直到被取消、站台叫停，或位置對不上。
	///
	/// 先等一段再送第一次：剛開始時抄本裡還沒有什麼可送。
	///
	/// - Parameters:
	///   - source: 已放行的內容。
	///   - logger: 紀錄出口；**這條路徑不帶任何 token**，錯誤一律經
	///     ``GitLabAPIError/safeDescription(of:)`` 收斂後才印。
	/// - Returns: 結束的原因與站台最後確認收到的位移。
	public func run(from source: JobLiveTrace, logger: Logger) async -> Outcome {
		var offset: Int = 0
		while !Task.isCancelled {
			await wait(interval)
			guard !Task.isCancelled else { break }
			let chunk: Data = source.bytes(from: offset, limit: chunkBytes)
			guard !chunk.isEmpty else { continue }
			let acknowledgement: TraceAck
			do {
				acknowledgement = try await client.appendTrace(
					host: target.host,
					jobID: target.identifier,
					jobToken: target.token,
					chunk: chunk,
					startOffset: offset
				)
			} catch {
				// 被取消而回來的那一次不是故障：job 已經跑完、上層正在收這一支。
				guard !Task.isCancelled else { break }
				logger.log(
					level: .warning,
					"job \(target.identifier) live trace failed: \(GitLabAPIError.safeDescription(of: error))"
				)
				continue
			}
			if acknowledgement.isAborted {
				// 狀態碼照常、只靠 `Job-Status` 叫停的那一種，這一段已經被站台收下：位移先推進再回報，
				// 接續的回報才不會從一個站台早已收過的位置重送。
				var confirmed: Int = offset
				if let statusCode: Int = acknowledgement.statusCode, (200 ... 202).contains(statusCode) {
					confirmed = Self.resumption(after: acknowledgement, of: chunk, at: offset, within: source) ?? offset
				}
				return .init(
					confirmedOffset: confirmed,
					ending: .aborted(statusCode: acknowledgement.statusCode, jobStatus: acknowledgement.jobStatus)
				)
			}
			guard let resumption: Int = Self.resumption(after: acknowledgement, of: chunk, at: offset, within: source)
			else {
				logger.log(
					level: .warning,
					"job \(target.identifier) live trace stopped: the server offset does not match"
				)
				return .init(confirmedOffset: offset, ending: .diverged)
			}
			offset = resumption
		}
		return .init(confirmedOffset: offset, ending: .cancelled)
	}

	/// 逐欄建立。
	///
	/// - Parameters:
	///   - client: 協議層 client。
	///   - target: 回報座標。
	///   - interval: 推送間隔（秒）；大於 ``maximumInterval`` 時以上限計，小於一秒時以一秒計，不是有限值時
	///     以 ``defaultInterval`` 計。
	///   - chunkBytes: 單次推送的上限；小於一時以一計。
	///   - wait: 兩次推送之間等待的方式；不給即真的睡指定秒數，被取消時立刻回來。
	public init(
		client: JobRequestClient,
		target: JobReportTarget,
		interval: TimeInterval = JobTracePusher.defaultInterval,
		chunkBytes: Int = JobTracePusher.defaultChunkBytes,
		wait: (@Sendable (TimeInterval) async -> Void)? = nil
	) {
		self.client = client
		self.target = target
		// NaN 經 `min`／`max` 會原樣穿過收斂；不是有限值時用預設值。
		let requested: TimeInterval = interval.isFinite ? interval : Self.defaultInterval
		self.interval = min(max(requested, 1), Self.maximumInterval)
		self.chunkBytes = max(1, chunkBytes)
		self.wait = wait ?? JobPollingLoop.sleep
	}

	// MARK: Private

	/// 兩次推送之間等待的方式；測試靠它決定什麼時候送下一次、不真的睡。
	private let wait: @Sendable (TimeInterval) async -> Void

	/// 依站台的回覆決定下一段從哪裡送；位置對不上時回 nil。
	///
	/// 416 時只認站台給的位置，且不得超出本側現有的長度：站台比本側多，代表兩邊已經岔開。剛從
	/// 那個位置送出就被要求回到同一個位置，同樣當成岔開——照辦只會每一輪都吃同一個 416。
	/// 照常收下時，站台說收到哪裡就從哪裡續、沒說就照本側送出的量推進；位置沒有往前走時停手，
	/// 那代表這一段沒被收下，照原位再送就是一個不會結束的迴圈。
	///
	/// - Parameters:
	///   - acknowledgement: 站台的回覆。
	///   - chunk: 剛送出的那一段。
	///   - offset: 那一段的起始位移。
	///   - source: 已放行的內容。
	/// - Returns: 下一段的起始位移。
	private static func resumption(
		after acknowledgement: TraceAck,
		of chunk: Data,
		at offset: Int,
		within source: JobLiveTrace
	) -> Int? {
		let available: Int = source.byteCount
		if acknowledgement.needsResync {
			guard
				let resumption: Int = acknowledgement.nextOffset,
				resumption >= 0,
				resumption <= available,
				resumption != offset
			else { return nil }
			return resumption
		}
		let resumption: Int = acknowledgement.nextOffset ?? offset + chunk.count
		guard
			resumption > offset,
			resumption <= available
		else { return nil }
		return resumption
	}
}

//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
import Logging

extension JobPollingLoop {

	/// 起一條線，在跑 job 的期間把已放行的 log 逐段附到站台上。
	///
	/// 站台回 403 或以 `Job-Status` 叫停時一律不再推，要不要連 job 一起停則看它有沒有給出 job 的狀態：
	///
	/// - 有給：站台說這件 job 已不在執行中，按下 `cancellation`，環境隨即焚毀。
	/// - 沒給：可能只是這份 log 超過站台的上限，或 job token 失效，單憑這一次沒有依據認定 job 已被取消，
	///   因此不在這裡停；``JobKeepalive`` 的下一次回報同樣被擋下時，job 才在那時停。
	///
	/// - Parameters:
	///   - live: 已放行的內容。
	///   - target: 回寫座標。
	///   - cancellation: 站台說這件 job 已不在執行中時要按下的那支訊號。
	///   - logger: 紀錄出口；這條路徑不帶任何 token。
	/// - Returns: 推送的那支 task；取消它即收線，值是站台最後確認收到的位移。
	internal func pushTrace(
		from live: JobLiveTrace,
		to target: JobReportTarget,
		signaling cancellation: StopSignal,
		logger: Logger
	) -> Task<Int, Never> {
		let pusher: JobTracePusher = .init(client: client, target: target, wait: traceWait)
		return .init {
			let outcome: JobTracePusher.Outcome = await pusher.run(from: live, logger: logger)
			guard case let .aborted(statusCode, jobStatus) = outcome.ending else { return outcome.confirmedOffset }
			let status: String = statusCode.map(String.init) ?? "-"
			guard let jobStatus else {
				logger.log(
					level: .warning,
					"job \(target.identifier) live trace refused by the server (status \(status))"
				)
				return outcome.confirmedOffset
			}
			logger.log(
				level: .warning,
				"job \(target.identifier) is no longer running on the server (status \(status), job \(jobStatus))"
			)
			cancellation.stop()
			return outcome.confirmedOffset
		}
	}
}

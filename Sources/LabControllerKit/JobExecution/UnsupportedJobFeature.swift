//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

/// payload 宣告了、但本 executor 尚未實作的能力。
///
/// 存在理由是「未及之處必須明確失敗、不得靜默」：站台把 job 交過來時，已假設 runner
/// 會照 CI 檔把每一件事做完。少做一件卻回綠，等於用一個假綠掩蓋沒發生的工作——最典型
/// 的是「綠了但產物沒存」，下游拿著空手的成功狀態往下走，錯誤要到很後面才浮出來。
public enum UnsupportedJobFeature: Sendable, Equatable {

	/// CI 檔以 `run` 關鍵字宣告步驟，而不是 `script`。
	case runKeyword(stepCount: Int)

	/// payload 沒有任何步驟，也沒有以 `run` 宣告步驟。
	case missingSteps

	/// CI 檔指定了 container image。
	case image(name: String)

	/// CI 檔宣告了 services。
	case services(count: Int)

	/// CI 檔宣告了一項本 runner 收不了的產物；一項一筆，附上檔名與原因。
	case artifact(filename: String, reason: String)

	/// 有上游 job 帶著要下載的產物。
	case dependencyArtifacts(jobNames: [String])

	/// CI 檔宣告了 cache。
	case cache(count: Int)

	/// payload 有這個欄位，但形狀不是本片認得的（協議已漂移）。
	case unreadablePayloadField(name: String)

	/// 有變數標了 masked、但值短到不列入遮蔽片語。
	case unmaskedShortValues(count: Int)

	/// 這項缺口該讓 job 紅、還是只警告。
	public enum Severity: Sendable, Equatable {

		/// job 直接紅，一個步驟都不跑。
		case fatal

		/// 只把訊息寫進 trace，照常執行。
		case warning
	}

	/// 本項的嚴重度。
	///
	/// **只有 cache 是警告**：它是加速器，缺席只會慢、不會讓結果變錯。其餘每一項缺席
	/// 都會讓「跑完」與「跑對」脫鉤，因此一律紅。
	///
	/// 讀不懂的欄位同樣是紅：形狀既然不認得，就無從判斷它宣告了什麼——降級執行等於拿
	/// 「我沒看懂」當「它沒要求」用。
	/// 短到不遮的 masked 值是警告：擋下整個 job 幫不了任何人（那個長度的字串本來也遮不出
	/// 意義），但**必須說出來**，否則設定寫錯時沒有人會發現自己以為遮了、其實沒遮。
	public var severity: Severity {
		switch self {
		case .cache, .unmaskedShortValues:
			return .warning
		case .runKeyword, .missingSteps, .image, .services, .artifact, .dependencyArtifacts, .unreadablePayloadField:
			return .fatal
		}
	}

	/// 寫進 trace 的說明。
	///
	/// 一律指名是哪個 keyword、缺的是什麼能力——寫成通用錯誤的話，讀 log 的人得回頭
	/// 翻 CI 檔猜是哪一行害的。
	public var traceMessage: String {
		switch self {
		case let .runKeyword(stepCount):
			return "executor 不支援 run：CI 檔以 `run` 關鍵字宣告了 \(stepCount) 個步驟，本 job 不執行；請改用 `script`。"
		case .missingSteps:
			return "站台送來的 job 沒有任何步驟：照收會什麼都沒跑就回報成功，本 job 不執行。"
		case let .image(name):
			// 站台送了 image 物件卻沒帶名字時，名字是空的、但「要求了容器」這件事仍然成立。
			let shown: String = name.isEmpty ? "未具名" : name
			return "executor 不支援 image：CI 檔指定了「\(shown)」，但本 runner 直接在既有環境執行、不拉 image。"
		case let .services(count):
			return "executor 不支援 services：CI 檔宣告了 \(count) 個 service。"
		case let .artifact(filename, reason):
			return "executor 收不了產物 \(filename)：\(reason)。照常跑完會變成「綠了但產物沒存」，本 job 不執行。"
		case let .dependencyArtifacts(jobNames):
			let names: String = jobNames.joined(separator: "、")
			return "executor 尚未實作產物下載：上游 job（\(names)）帶有本 job 依賴的產物。"
		case let .unmaskedShortValues(count):
			return "有 \(count) 個標為 masked 的變數短於遮蔽下限、本次未遮；請改用夠長的值，否則它會原樣出現在 log。"
		case let .cache(count):
			return "executor 尚未實作 cache：CI 檔宣告的 \(count) 項快取本次略過，僅影響速度、不影響結果。"
		case let .unreadablePayloadField(name):
			return "payload 欄位「\(name)」的形狀不是本 runner 認得的，無法判定它宣告了什麼；協議可能已變更，本 job 不執行。"
		}
	}
}

//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LabControllerKit
import Testing

// MARK: - JobLiveTraceTests

/// 跑的期間那一份 trace：取段、凍結，以及它與抄本的關係。
///
/// 測試資料全為合成字串，不含任何真實憑證。
private final class JobLiveTraceTests {

	/// 合成的遮蔽值；只為了驗它不會以原文出現。
	private static let secret: String = "synthetic-secret-value"

	/// 取段依 byte 位移：多位元組字元照 byte 算，超出範圍回空。
	@Test
	private func `slices by byte offset`() {
		let live: JobLiveTrace = .init()
		live.append("ab中")
		#expect(live.byteCount == 5)
		#expect(live.bytes(from: 1, limit: 2) == Data([0x62, 0xE4]))
		#expect(live.bytes(from: 2, limit: 99) == Data("中".utf8))
		#expect(live.bytes(from: 5, limit: 1).isEmpty)
		#expect(live.bytes(from: -1, limit: 1).isEmpty)
		#expect(live.bytes(from: 0, limit: 0).isEmpty)
	}

	/// 凍結之後不再收內容。
	@Test
	private func `takes nothing after freezing`() {
		let live: JobLiveTrace = .init()
		live.append("before\n")
		live.freeze()
		live.append("after\n")
		#expect(live.isFrozen)
		#expect(live.bytes(from: 0, limit: 99) == Data("before\n".utf8))
	}

	/// 抄本接上的是遮蔽過的內容，且恆為收攏結果的前綴。
	@Test
	private func `receives the masked lines the recorder releases`() {
		let live: JobLiveTrace = .init()
		let recorder: JobRunner.TraceRecorder = .init(masker: .init(maskedValues: [Self.secret]), live: live)
		recorder.write("token=\(Self.secret)")
		recorder.mark("guest", at: .init(timeIntervalSince1970: 0))
		recorder.write("last line")
		let trace: String = recorder.finish()
		let streamed: String = .init(decoding: live.bytes(from: 0, limit: .max), as: UTF8.self)
		#expect(!streamed.contains(Self.secret))
		#expect(streamed.contains(TraceMasker.maskToken))
		#expect(streamed.contains("[lab_controller] stage=guest"))
		#expect(streamed == trace)
	}

	/// 收攏之後才補進抄本的行不會出現在跑的期間那一份裡：站台上的內容必須是最終 trace 的前綴。
	@Test
	private func `freezes when the recorder is first collected`() {
		let live: JobLiveTrace = .init()
		let recorder: JobRunner.TraceRecorder = .init(masker: .init(maskedValues: []), live: live)
		recorder.write("running")
		let first: String = recorder.finish()
		recorder.write("環境沒能焚毀：unknown guest")
		let final: String = recorder.finish()
		let streamed: String = .init(decoding: live.bytes(from: 0, limit: .max), as: UTF8.self)
		#expect(streamed == first)
		#expect(final.hasPrefix(streamed))
		#expect(!streamed.contains("環境沒能焚毀"))
	}
}

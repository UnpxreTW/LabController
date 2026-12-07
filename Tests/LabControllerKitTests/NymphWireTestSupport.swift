//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing

/// 把一行請求解成 JSON 物件；解不出即測試失敗。
///
/// - Parameter line: 一行 JSON，不含換行。
/// - Returns: 解開之後的物件。
internal func object(_ line: Data) throws -> [String: Any] {
	try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
}

/// 取出某個動詞的參數物件；動詞不對即測試失敗。
///
/// - Parameters:
///   - line: 一行請求。
///   - verb: 預期的動詞。
/// - Returns: 該動詞底下 `_0` 那一層的物件。
internal func parameters(of line: Data, verb: String) throws -> [String: Any] {
	let envelope: [String: Any] = try #require(try object(line)[verb] as? [String: Any])
	return try #require(envelope["_0"] as? [String: Any])
}

/// 兩個 JSON 物件是否逐欄相同；鍵的順序不算差異。
///
/// - Parameters:
///   - lhs: 一邊。
///   - rhs: 另一邊。
/// - Returns: 逐欄相同時為 true。
internal func same(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
	NSDictionary(dictionary: lhs) == NSDictionary(dictionary: rhs)
}

/// 送 nymph 形狀請求的測試共用的固定時刻，測試不取系統時鐘。
internal let fixedNow: Date = .init(timeIntervalSince1970: 1_800_000_000)

/// 開一台 guest 之後、對面回來的那一行。
internal let readySpawn: String = #"{"spawn":{"_0":{"id":"mfly-1","state":"ready","ip":"192.0.2.10"}}}"#

/// 一行成功且無輸出的 execute 回應。
internal let emptyExecute: String = #"{"execute":{"_0":{"standardOutput":"","standardError":"","exit":0}}}"#

/// 一行成功的 destroy 回應。
internal let destroyed: String = #"{"destroy":{"_0":{"id":"mfly-1","destroyed":true}}}"#

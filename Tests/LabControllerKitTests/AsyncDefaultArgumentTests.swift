//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing

// MARK: - AsyncDefaultArgumentTests

/// 參數的預設值不得是 async 閉包。
///
/// 這種預設值會在宣告它的模組與每個省略該參數的模組各編出一份，debug 建置下兩份需要的記憶體大小
/// 不同，而連結器可能拿其中一份的大小去跑另一份的函式本體，行程便以
/// `freed pointer was not the last allocation` 中止（https://github.com/swiftlang/swift/issues/92017）。
/// 改成 Optional、預設 `nil`，在函式本體裡補上原本的值，就只會有一份。
///
/// 不分存取層級都查：測試以 `@testable` 匯入時，internal 的宣告一樣會在測試模組裡多編一份。
private final class AsyncDefaultArgumentTests {

	/// 產品原始碼裡沒有這種預設值。
	@Test
	private func `sources declare no async closure as a default argument`() throws {
		let sources: URL = .init(filePath: #filePath)
			.deletingLastPathComponent()
			.deletingLastPathComponent()
			.deletingLastPathComponent()
			.appending(path: "Sources")
		let files: FileManager.DirectoryEnumerator = try #require(
			FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
		)
		var defaultCount: Int = 0
		for case let file as URL in files where file.pathExtension == "swift" {
			let declared: [DeclaredParameter] = try parameters(in: .init(contentsOf: file, encoding: .utf8))
			defaultCount += declared.count { $0.defaultValue != nil }
			for parameter: DeclaredParameter in declared where hasAsyncDefault(parameter) {
				Issue.record("\(file.lastPathComponent)：\(parameter.declaration)")
			}
		}
		// 一個預設值都沒讀到，表示掃描沒有真的看到原始碼。
		#expect(defaultCount > 0)
	}

	/// 各種寫法的 async 預設值都認得出來。
	@Test(arguments: [
		"init(wait: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {}",
		"init(first: Int, wait: @escaping (Int) async throws -> Void = Self.sleep, last: Int = 0) {}",
		"func run<Value>(\n\tscope: @escaping (\n\t\t@escaping () async -> Value\n\t) async -> Value = Loop.direct\n) {}",
		"func `run now`(wait: () async -> Void = {}) {}",
		"init(reporter: Reporter = .init(wait: { _ in await pause() })) {}",
		"init(separator: String = \")\", wait: @escaping () async -> Void = pause) {}"
	])
	private func `recognizes an async default`(_ source: String) throws {
		#expect(try parameters(in: source).count(where: hasAsyncDefault) == 1)
	}

	/// 沒有這個問題的寫法不誤報。
	@Test(arguments: [
		"init(wait: (@Sendable (Duration) async -> Void)? = nil) {}",
		"init(wait: @escaping () async -> Void, count: Int = 1) {}",
		"init(now: @escaping @Sendable () -> Date = Date.init) {}",
		"// init(wait: @escaping () async -> Void = pause)",
		"func start() { let runner: Runner = .init(wait: { await pause() }) }"
	])
	private func `leaves other defaults alone`(_ source: String) throws {
		#expect(try !parameters(in: source).contains(where: hasAsyncDefault))
	}
}

// MARK: - 測試輔助

// MARK: - DeclaredParameter

/// 從原始碼讀出的一個參數。
private struct DeclaredParameter {

	/// 等號左邊：名稱與型別。
	fileprivate let declaration: String

	/// 等號右邊的預設值；沒有預設值時為 nil。
	fileprivate let defaultValue: String?
}

/// 這個參數的預設值是不是 async 閉包。
///
/// 型別帶 `async` 而預設值不是 `nil`，或預設值裡就寫著 async 閉包，都算。
///
/// - Parameter parameter: 要看的參數。
/// - Returns: 是即為真。
private func hasAsyncDefault(_ parameter: DeclaredParameter) -> Bool {
	guard
		let defaultValue: String = parameter.defaultValue,
		defaultValue != "nil"
	else {
		return false
	}
	return [parameter.declaration, defaultValue].contains { text in
		text.range(of: #"\b(async|await)\b"#, options: .regularExpression) != nil
	}
}

/// 讀出一份原始碼裡所有函式、建構式與 subscript 的參數。
///
/// 只看文字、不解析型別，有些寫法看不出來，例如：async 閉包型別藏在 `typealias` 後面；預設值裡再
/// 呼叫別的函式，並把 async 函式的名稱傳進去；enum case 關聯值的預設值。
///
/// - Parameter source: Swift 原始碼。
/// - Returns: 依出現順序排列的參數。
/// - Throws: 正規表示式建不起來時拋出。
private func parameters(in source: String) throws -> [DeclaredParameter] {
	// 先把字串與註解清空，裡面的括號、逗號與等號才不會被當成程式碼。
	let literals: String = #""""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*[\s\S]*?\*/"#
	let code: String = source.replacingOccurrences(of: literals, with: " ", options: .regularExpression)
	// 前面帶點的 `.init(` 是呼叫、不是宣告。
	let heads: NSRegularExpression = try .init(
		pattern: #"(?:\bfunc\s+(?:`[^`]+`|[^\s(<]+)|(?<![.\w])init[?!]?|(?<![.\w])subscript)\s*(?:<[^()]*>)?\s*\("#
	)
	return heads.matches(in: code, range: .init(code.startIndex..., in: code)).flatMap { match in
		Range(match.range, in: code).map { splitParameters(code[$0.upperBound...]) } ?? []
	}
}

/// 把左括號之後的文字切成一個個參數，到對應的右括號為止。
///
/// - Parameter text: 緊接在左括號之後的文字。
/// - Returns: 依宣告順序排列的參數。
private func splitParameters(_ text: Substring) -> [DeclaredParameter] {
	var found: [DeclaredParameter] = []
	var depth: Int = 0
	var declaration: String = ""
	var defaultValue: String?
	for character: Character in text {
		if depth == 0, character == "," || character == ")" {
			found.append(
				.init(
					declaration: declaration.trimmingCharacters(in: .whitespacesAndNewlines),
					defaultValue: defaultValue?.trimmingCharacters(in: .whitespacesAndNewlines)
				)
			)
			if character == ")" { break }
			declaration = ""
			defaultValue = nil
			continue
		}
		if depth == 0, character == "=", defaultValue == nil {
			defaultValue = ""
			continue
		}
		if "([{".contains(character) { depth += 1 }
		if ")]}".contains(character) { depth -= 1 }
		if defaultValue == nil {
			declaration.append(character)
		} else {
			defaultValue?.append(character)
		}
	}
	return found
}

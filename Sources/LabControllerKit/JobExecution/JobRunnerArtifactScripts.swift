//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Foundation

/// ``JobRunner`` 收產物時放進執行環境的兩份腳本，以及從它們的輸出讀回大小與內容的規則。
///
/// 與收集流程分開擺：腳本全文、腳本與打包檔的路徑、輸出裡的標記行，是一份要與執行環境那一側
/// 對得上的約定；收集流程只管依宣告逐項呼叫、決定這件 job 的結果。兩者混在同一個檔裡時，改其中
/// 一邊的人得先讀完另一邊。
extension JobRunner {

	// MARK: Internal

	/// 打包腳本印大小的那一行開頭；本側只認最後一個以它開頭的行。
	///
	/// 不取「最後一行」：登入 shell 結束時可能還會執行 `~/.bash_logout`，它印的東西會落在後面。
	internal static let packedMarker: String = "labcontroller-packed "

	/// 分塊讀取腳本在每一塊之前印的那一行；本側只取它之後的輸出。
	///
	/// 存在理由是登入 shell：跑腳本的命令預設走 `-l`，profile 印出來的任何文字都會先落在標準輸出，
	/// 而 base64 的字元集涵蓋一般文字——不切開的話，那幾個字會被當成檔案內容解進去。
	internal static let chunkMarker: String = "labcontroller-chunk"

	/// 分塊讀取腳本的全文；兩個位置參數依序是打包檔路徑與第幾塊（從 0 起）。
	///
	/// `dd` 的區塊大小寫成位元組數：`8m` 與 `8M` 兩種寫法各只有一種平台的 `dd` 認得。
	internal static var readingScript: String {
		"""
		# 由 LabController 產生；隨執行環境焚毀。
		set -e
		set -o pipefail
		echo \(chunkMarker)
		dd if="$1" bs=\(artifactChunkSize) skip="$2" count=1 2>/dev/null | base64

		"""
	}

	/// 一項宣告的打包腳本：在程式碼目錄裡展開每一條路徑、依格式打包，印出大小或 `none`。
	///
	/// `IFS` 清空之後，未加引號的 `$pattern` 只做路徑展開、不再斷詞；`nullglob` 讓沒有符合的
	/// pattern 展開成空，而不是原樣留下一個不存在的名字。不用 `**`：執行環境的 bash 可能是 3.2，
	/// 沒有 `globstar`。
	internal static func packingScript(
		patterns: [String],
		packing: JobArtifactPacking,
		from directory: String,
		into archive: String
	) -> String {
		"""
		# 由 LabController 產生；隨執行環境焚毀。
		set -e
		set -o pipefail
		shopt -s nullglob
		mkdir -p \(singleQuoted(directory))
		cd \(singleQuoted(directory))
		archive=\(singleQuoted(archive))
		patterns=(\(patterns.map(singleQuoted).joined(separator: " ")))
		rm -f "$archive"
		if ! command -v \(packing.tool) >/dev/null 2>&1; then
			echo "執行環境裡沒有 \(packing.tool)，產物無法打包。" >&2
			exit 1
		fi
		files=()
		IFS=
		for pattern in "${patterns[@]}"; do
			matched=0
			for file in $pattern; do
				if [ -e "$file" ] || [ -L "$file" ]; then
					matched=1
					for kept in "${files[@]}"; do [ "$kept" = "$file" ] && continue 2; done
					files+=("$file")
				fi
			done
			if [ "$matched" -eq 0 ]; then
				echo "沒有符合 $pattern 的檔案。" >&2
			fi
		done
		if [ "${#files[@]}" -eq 0 ]; then
			echo "\(packedMarker)none"
		else
			\(packing.command)
			echo "\(packedMarker)$(wc -c < "$archive" | tr -d ' ')"
		fi

		"""
	}

	/// 打包腳本說的大小；`none` 為 0，讀不懂時為 nil。
	internal static func packedSize(from output: String) -> Int? {
		let lines: [Substring] = output.split(whereSeparator: \.isNewline)
		guard let line: Substring = lines.last(where: { $0.hasPrefix(packedMarker) }) else { return nil }
		let value: Substring = line.dropFirst(packedMarker.count)
		guard value != "none" else { return 0 }
		guard let size: Int = .init(value), size > 0 else { return nil }
		return size
	}

	/// 一塊的內容：分隔行之後的 base64 解碼結果；找不到分隔行或解不開時為 nil。
	internal static func chunk(from output: String) -> Data? {
		let lines: [Substring] = output.split(separator: "\n", omittingEmptySubsequences: false)
		guard let marker: Int = lines.lastIndex(where: { $0 == chunkMarker }) else { return nil }
		let encoded: String = lines[(marker + 1)...].joined()
		return Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)
	}

	/// 第 `index` 項宣告的打包腳本路徑。
	internal static func packingScriptPath(at index: Int, in workspace: JobWorkspace) -> String {
		"\(workspace.root)/artifacts/pack-\(index).sh"
	}

	/// 第 `index` 項宣告的打包檔路徑；落在程式碼目錄之外，免得把自己也收進去。三種格式共用這個名字。
	internal static func archivePath(at index: Int, in workspace: JobWorkspace) -> String {
		"\(workspace.root)/artifacts/\(index).packed"
	}

	/// 分塊讀取腳本的路徑。
	internal static func readingScriptPath(in workspace: JobWorkspace) -> String {
		"\(workspace.root)/artifacts/read.sh"
	}

	/// 把字串包成 shell 的單引號字面；寫法與理由同 ``JobWorkspace`` 的變數檔。
	internal static func singleQuoted(_ value: String) -> String {
		"'" + value.replacing("'", with: "'\\''") + "'"
	}
}

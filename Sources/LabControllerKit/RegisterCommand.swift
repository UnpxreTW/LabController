//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import Foundation

/// `register` 子命令的命令列引數；與根命令同一分層原則——本型別只負責解析、
/// 網路呼叫與行程結束留在可執行檔目標。
///
/// 兩種註冊方式擇一，差別在認證 token 從哪裡來：`--token` 帶的是在站台上建好 runner 時就拿到的
/// 認證 token，這裡只向站台確認它可用；`--registration-token` 帶的是舊式的註冊 token，GitLab
/// 僅在當次回應揭露換到的認證 token，可執行檔會印出、由操作者自行保存（不落任何檔案）。
public struct RegisterCommand: ParsableCommand {

	/// 註冊要用的那一把 token；兩種 token 送往不同端點、不能互換。
	public enum Credential: Sendable, Equatable {

		/// 在站台上建好 runner 時拿到的認證 token。
		case authenticationToken(String)

		/// 用來換取認證 token 的舊式註冊 token。
		case registrationToken(String)
	}

	public static let configuration: CommandConfiguration = .init(
		commandName: "register",
		abstract: "Register this controller as a GitLab runner."
	)

	/// GitLab 站台基底網址（例如 `https://gitlab.example.com`）。
	@Option(help: "Base URL of the GitLab instance, e.g. https://gitlab.example.com.")
	public var host: String

	/// runner 認證 token；在站台上建好 runner 時取得，不落任何檔案。
	@Option(help: "Runner authentication token of a runner already created in GitLab.")
	public var token: String?

	/// runner registration token；僅用於換取認證 token、不落任何檔案。
	@Option(help: "Legacy runner registration token used to obtain an authentication token.")
	public var registrationToken: String?

	/// 顯示於 GitLab runner 清單的描述文字；未給時由站台端預設。只配 `--registration-token`。
	@Option(help: "Optional description shown in the GitLab runner list; only applies with --registration-token.")
	public var description: String?

	/// 紀錄門檻（`--log-level`；未給時看 `LOG_LEVEL`）。
	@OptionGroup public var logging: LoggingOptions

	public init() {}

	/// 檢查兩種 token 恰好給了一種，且其餘旗標搭得上。
	///
	/// **搭錯一律拒收、不默默忽略**：以認證 token 註冊時描述早在站台上建 runner 時就定了，照收
	/// `--description` 會讓操作者以為自己改到了它。
	///
	/// - Throws: `ValidationError`：兩種 token 都給或都沒給、認證 token 是空的，或 `--description` 搭了 `--token`。
	public func validate() throws {
		guard case .authenticationToken = try credential() else { return }
		guard description == nil else {
			throw ValidationError("--description only applies with --registration-token; set it in GitLab instead.")
		}
	}

	/// 由已解析的旗標值取出註冊要用的那一把 token。
	///
	/// 只看它從哪個旗標進來、不看 token 的前綴：旗標已經說明是哪一種，用前綴猜錯會把它送到另一個端點。
	///
	/// 認證 token 與 ``RunnerTokenFile`` 同樣去掉前後空白、去完是空的就拒收：它多半以 `$(cat …)` 從
	/// 同一個檔帶進來，路徑打錯時展開成空字串，照送出去只會換來一句看不出原因的認證失敗。
	///
	/// - Returns: 給了的那一把 token。
	/// - Throws: `ValidationError`：未經 ``validate()`` 時，兩種 token 都給或都沒給，或認證 token 是空的。
	public func credential() throws -> Credential {
		switch (token, registrationToken) {
		case let (token?, nil):
			let trimmed: String = token.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !trimmed.isEmpty else { throw ValidationError("--token is empty.") }
			return .authenticationToken(trimmed)
		case let (nil, registrationToken?):
			return .registrationToken(registrationToken)
		case (nil, nil):
			throw ValidationError("Either --token or --registration-token is required.")
		case (_?, _?):
			throw ValidationError("--token and --registration-token cannot be used together.")
		}
	}
}

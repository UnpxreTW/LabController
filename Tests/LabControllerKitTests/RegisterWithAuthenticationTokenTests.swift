//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import ArgumentParser
import Foundation
import LabControllerKit
import Testing

private final class RegisterWithAuthenticationTokenTests {

	/// `--token` 給的是認證 token，不必再給 `--registration-token`。
	@Test
	private func `register takes an authentication token on its own`() throws {
		let register: RegisterCommand = try parse(["--token", "synthetic-auth"])
		#expect(try register.credential() == .authenticationToken("synthetic-auth"))
	}

	/// 從檔案帶進來的認證 token 尾端常有換行或空白，去掉再用。
	@Test
	private func `register trims the authentication token`() throws {
		let register: RegisterCommand = try parse(["--token", " synthetic-auth\r\n"])
		#expect(try register.credential() == .authenticationToken("synthetic-auth"))
	}

	/// 認證 token 是空的（例如帶入的檔案讀不到）時拒收，不送出去。
	@Test(arguments: ["", " \r\n"])
	private func `register refuses an empty authentication token`(token: String) {
		#expect(refusal(of: ["--token", token]).contains("--token is empty."))
	}

	/// `--registration-token` 給的仍是註冊 token，照舊可以帶描述。
	@Test
	private func `register keeps the registration token apart`() throws {
		let register: RegisterCommand = try parse(
			["--registration-token", "synthetic-registration", "--description", "synthetic runner"]
		)
		#expect(try register.credential() == .registrationToken("synthetic-registration"))
		#expect(register.description == "synthetic runner")
	}

	/// 帶著認證 token 前綴的值經 `--registration-token` 進來時，仍照旗標當成註冊 token。
	@Test
	private func `register goes by the flag rather than the token prefix`() throws {
		let register: RegisterCommand = try parse(["--registration-token", "glrt-synthetic"])
		#expect(try register.credential() == .registrationToken("glrt-synthetic"))
	}

	/// 兩種 token 一起給時拒收，並指出是哪兩個旗標衝突。
	@Test
	private func `register refuses both kinds of token`() {
		let message: String = refusal(
			of: ["--token", "synthetic-auth", "--registration-token", "synthetic-registration"]
		)
		#expect(message.contains("--token and --registration-token cannot be used together."))
	}

	/// 兩種 token 都沒給時拒收，並說出兩個旗標擇一。
	@Test
	private func `register refuses a missing token`() {
		#expect(refusal(of: []).contains("Either --token or --registration-token is required."))
	}

	/// 認證 token 搭描述時拒收：描述改不到站台上已建好的 runner。
	@Test
	private func `register refuses a description next to an authentication token`() {
		let message: String = refusal(of: ["--token", "synthetic-auth", "--description", "synthetic runner"])
		#expect(message.contains("--description only applies with --registration-token"))
	}

	/// 以認證 token 註冊只打驗證端點、只送 token，並取回 runner 的識別碼。
	@Test
	private func `registering with an authentication token verifies it`() async throws {
		let body: Data = .init(#"{"id":42,"token":"synthetic-auth","token_expires_at":null}"#.utf8)
		let transport: QueuedTransport = .init([.init(statusCode: 200, body: body)])
		let client: RunnerRegistrationClient = .init(transport: transport)
		let identifier: Int = try await client.register(
			host: "https://gitlab.example.com",
			authenticationToken: "synthetic-auth"
		)
		#expect(identifier == 42)
		let requests: [HTTPRequest] = transport.requests.withLock { $0 }
		#expect(requests.map(\.method) == ["POST"])
		#expect(requests.map(\.url.absoluteString) == ["https://gitlab.example.com/api/v4/runners/verify"])
		let payload: Data = try #require(requests.first?.body)
		#expect(try JSONDecoder().decode([String: String].self, from: payload) == ["token": "synthetic-auth"])
	}

	/// 站台不認得那把 token 時以狀態碼錯誤結束，不當成註冊成功。
	@Test
	private func `registering with a rejected authentication token fails`() async {
		let body: Data = .init(#"{"id":42}"#.utf8)
		let client: RunnerRegistrationClient = .init(
			transport: QueuedTransport([.init(statusCode: 403, body: body)])
		)
		await #expect(throws: GitLabAPIError.unexpectedStatus(403)) {
			try await client.register(host: "https://gitlab.example.com", authenticationToken: "synthetic-auth")
		}
	}

	/// 回 200 但本體指不出 runner 時失敗：對方多半不是 GitLab。
	@Test
	private func `registering fails when the response names no runner`() async {
		let client: RunnerRegistrationClient = .init(
			transport: QueuedTransport([.init(statusCode: 200, body: .init("<html></html>".utf8))])
		)
		await #expect(throws: GitLabAPIError.undecodableBody(codingPath: "")) {
			try await client.register(host: "https://gitlab.example.com", authenticationToken: "synthetic-auth")
		}
	}

	/// 以固定站台加上給定旗標解析 `register`。
	private func parse(_ arguments: [String]) throws -> RegisterCommand {
		let parsed: any ParsableCommand = try LabControllerCommand.parseAsRoot(
			["register", "--host", "https://gitlab.example.com"] + arguments
		)
		return try #require(parsed as? RegisterCommand)
	}

	/// 解析被拒收時給操作者看的整段訊息；沒有被拒收則為空字串。
	private func refusal(of arguments: [String]) -> String {
		do {
			_ = try parse(arguments)
			return ""
		} catch {
			return LabControllerCommand.fullMessage(for: error)
		}
	}
}

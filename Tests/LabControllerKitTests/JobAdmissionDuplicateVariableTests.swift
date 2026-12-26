//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

@testable import LabControllerKit
import Testing

/// 收件時同名變數的去重（`JobAdmission`）。
private final class JobAdmissionDuplicateVariableTests {

	/// 同名兩份只留後出現的那一份：pipeline 變數覆寫 CI 檔同名變數時，站台兩份都會送來。
	@Test
	private func `later variable with the same name overrides the earlier one`() {
		let job: JobResponse = .init(
			id: 1,
			token: "t",
			variables: [
				.init(key: "CI_PROJECT_PATH", value: "group/app"),
				.init(key: "FORK_REF", value: "main"),
				.init(key: "FORK_REF", value: "feature")
			],
			steps: [.init(name: "script", script: ["make"])]
		)
		guard case let .accepted(plan) = JobAdmission.review(job) else {
			Issue.record("預期 accepted")
			return
		}
		#expect(plan.environment.map(\.key) == ["CI_PROJECT_PATH", "FORK_REF"])
		#expect(plan.environment.last?.value == "feature")
		#expect(plan.fileVariables.isEmpty)
	}

	/// 勝出的那份連同 `file` 旗標一起勝出：後者是檔案型就只落檔案那一堆，反之亦然。
	@Test
	private func `the overriding variable decides whether it is a file`() {
		let toFile: JobResponse = .init(
			id: 1,
			token: "t",
			variables: [
				.init(key: "DEPLOY_KEY", value: "literal"),
				.init(key: "DEPLOY_KEY", value: "key-material", file: true)
			],
			steps: [.init(name: "script", script: ["make"])]
		)
		guard case let .accepted(filePlan) = JobAdmission.review(toFile) else {
			Issue.record("預期 accepted")
			return
		}
		#expect(filePlan.environment.isEmpty)
		#expect(filePlan.fileVariables.map(\.value) == ["key-material"])

		let toLiteral: JobResponse = .init(
			id: 1,
			token: "t",
			variables: [
				.init(key: "DEPLOY_KEY", value: "key-material", file: true),
				.init(key: "DEPLOY_KEY", value: "literal")
			],
			steps: [.init(name: "script", script: ["make"])]
		)
		guard case let .accepted(literalPlan) = JobAdmission.review(toLiteral) else {
			Issue.record("預期 accepted")
			return
		}
		#expect(literalPlan.fileVariables.isEmpty)
		#expect(literalPlan.environment.map(\.value) == ["literal"])
	}

	/// 沒有同名時兩堆的內容與順序照舊。
	@Test
	private func `variables without duplicates keep their order`() {
		let job: JobResponse = .init(
			id: 1,
			token: "t",
			variables: [
				.init(key: "B", value: "2"),
				.init(key: "KEY_FILE", value: "k", file: true),
				.init(key: "A", value: "1"),
				.init(key: "C", value: "3")
			],
			steps: [.init(name: "script", script: ["make"])]
		)
		guard case let .accepted(plan) = JobAdmission.review(job) else {
			Issue.record("預期 accepted")
			return
		}
		#expect(plan.environment.map(\.key) == ["B", "A", "C"])
		#expect(plan.fileVariables.map(\.key) == ["KEY_FILE"])
	}

	/// 被蓋掉的那份若標了 `masked`，它的值仍要遮：它照樣可能出現在 trace 裡。
	@Test
	private func `an overridden masked value is still masked`() {
		let job: JobResponse = .init(
			id: 1,
			token: "synthetic-job-token",
			variables: [
				.init(key: "API_SECRET", value: "synthetic-old-secret", masked: true),
				.init(key: "API_SECRET", value: "synthetic-new-secret", masked: true)
			],
			steps: [.init(name: "script", script: ["make"])]
		)
		guard case let .accepted(plan) = JobAdmission.review(job) else {
			Issue.record("預期 accepted")
			return
		}
		#expect(plan.masker.phrases.sorted() == ["synthetic-job-token", "synthetic-new-secret", "synthetic-old-secret"])
	}

	/// 同名的 payload 一路鋪得成檔案樹，變數檔裡只有勝出那一份的 `export`。
	@Test
	private func `a payload with a duplicated name lays out its workspace`() throws {
		let job: JobResponse = .init(
			id: 1,
			token: "t",
			variables: [
				.init(key: "FORK_REF", value: "main"),
				.init(key: "FORK_REF", value: "feature")
			],
			steps: [.init(name: "script", script: ["make"])]
		)
		guard case let .accepted(plan) = JobAdmission.review(job) else {
			Issue.record("預期 accepted")
			return
		}
		let workspace: JobWorkspace = try .init(plan: plan, root: "/tmp/labcontroller")
		let file: InjectedFile = try #require(workspace.injectedFiles.first { $0.path == workspace.environmentFilePath })
		let text: String = .init(decoding: file.contents, as: UTF8.self)
		#expect(text.contains("export FORK_REF='feature'"))
		#expect(!text.contains("export FORK_REF='main'"))
	}
}

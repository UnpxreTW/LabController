//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import ArgumentParser

/// `run` 開環境要經哪一個後端（`--backend`）。
public enum ExecutionBackendKind: String, CaseIterable, ExpressibleByArgument, Sendable {

	/// 直連 nymph：有餘裕就開，沒有就回報當下沒有餘裕（見 ``NymphExecutionBackend``）。
	case nymph

	/// 經席位代理：先排隊等一個席位，輪到了才開；時限內沒輪到同樣回報當下沒有餘裕
	/// （見 ``BrokerExecutionBackend``）。
	case broker
}

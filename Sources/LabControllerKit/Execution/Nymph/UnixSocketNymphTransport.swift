//
//  LabControllerKit
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// 走 Unix domain socket 的 ``NymphTransport``：連上、寫一行、讀一行、關掉。
///
/// **每次呼叫都重開一條連線**：對面就是這樣收的，而且這條線的請求量以「開一台機器」為單位——
/// 重用連線省下的握手時間，換來的是要自己判斷一條放了很久的連線還活著沒有，而判斷錯的那一次
/// 是把一則請求寫進一個已經死掉的 socket、然後等一個永遠不會來的回應。
///
/// **阻塞的 syscall 丟到自己的佇列上跑**：`connect`／`read`／`write` 會把呼叫它的執行緒停住，
/// 而 Swift 並行的執行緒池只有幾條——直接在 async 函式裡呼叫，等於一次 spawn 就佔住其中一條
/// 十幾秒，整個行程的其他工作跟著停。
public struct UnixSocketNymphTransport: NymphTransport {

	// MARK: Public

	/// socket 檔的路徑。
	public let socketPath: String

	/// 以 socket 路徑建立。
	///
	/// - Parameter socketPath: nymph 的 socket 檔；預設走 ``defaultSocketPath(environment:)``。
	public init(socketPath: String = UnixSocketNymphTransport.defaultSocketPath()) {
		self.socketPath = socketPath
	}

	/// 依環境解出預設 socket 路徑：`MAYFLY_STATE_DIR` 指定的目錄，否則家目錄下的 `.mayfly`。
	///
	/// **這份規則抄自對面、且必須跟著它**：兩邊算出不同的路徑時不會有任何錯誤訊息說「你們算的
	/// 不是同一個地方」，只會表現成「daemon 明明在跑卻連不上」。路徑短也是規則的一部分——
	/// `sun_path` 只有一百出頭個位元組。
	///
	/// - Parameter environment: 讀環境變數用；預設取本行程的。
	/// - Returns: socket 檔的絕對路徑。
	public static func defaultSocketPath(
		environment: [String: String] = ProcessInfo.processInfo.environment
	) -> String {
		let stateDirectory: URL
		if let override: String = environment[stateDirectoryEnvironmentKey], !override.isEmpty {
			stateDirectory = .init(fileURLWithPath: override, isDirectory: true)
		} else {
			stateDirectory = FileManager.default.homeDirectoryForCurrentUser.appending(component: ".mayfly")
		}
		return stateDirectory.appending(component: "nymph.sock").path
	}

	/// 送出一行請求、讀回一行回應。
	///
	/// - Parameter requestLine: 請求 JSON，不含換行。
	/// - Returns: 回應 JSON，不含換行。
	/// - Throws: ``NymphTransportError``。
	public func exchange(_ requestLine: Data) async throws -> Data {
		let path: String = socketPath
		return try await withCheckedThrowingContinuation { continuation in
			Self.queue.async {
				continuation.resume(with: Result { try Self.roundTrip(requestLine, socketPath: path) })
			}
		}
	}

	/// 送出一行請求、讀回一行回應；等的期間 Task 被取消就關掉連線、不再等。
	///
	/// **關的是整條連線、不是只關寫入端**：只關寫入端表示「請求送完了、還在等回應」，不是離開。
	///
	/// **回應與取消同時到時以回應為準**：已經讀得到的回應照常交回去，呼叫端才拿得到識別碼去收
	/// 那台環境。
	///
	/// - Note: 回應若剛好在最後一次查看之後、連線關掉之前抵達，就不會被讀到，那台環境的識別碼也跟著
	///   遺失。這個空隙在本側消不掉。
	///
	/// - Parameter requestLine: 請求 JSON，不含換行。
	/// - Returns: 回應 JSON，不含換行。
	/// - Throws: ``NymphTransportError``；因取消而關線時為 `CancellationError`。
	public func exchangeClosingOnCancellation(_ requestLine: Data) async throws -> Data {
		let path: String = socketPath
		guard let cancellation: CancellationPipe = CancellationPipe() else {
			throw NymphTransportError.connectFailed(path: path, detail: Self.errnoDetail())
		}
		return try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { continuation in
				Self.queue.async {
					continuation.resume(
						with: Result { try Self.roundTrip(requestLine, socketPath: path, closingOn: cancellation) }
					)
				}
			}
		} onCancel: {
			cancellation.signal()
		}
	}

	// MARK: Internal

	/// 叫醒停在等待裡的那條執行緒用的管線：取消時寫一個位元組，等的那一邊就讀得到。
	///
	/// 不從外面直接關掉 socket：關掉的同時另一條執行緒還停在上面，那個描述子的號碼隨即可能被別人
	/// 重用。改成只叫醒，由持有連線的那一條自己關。
	internal final class CancellationPipe: Sendable {

		// MARK: Lifecycle

		/// 開一條管線；開不出來時為 nil，原因在 `errno`。
		internal init?() {
			var ends: [Int32] = [-1, -1]
			guard pipe(&ends) == 0 else { return nil }
			self.readEnd = ends[0]
			self.writeEnd = ends[1]
		}

		/// 兩端都關掉；等的那一邊與取消那一邊都放手之後才會走到這裡。
		deinit {
			close(readEnd)
			close(writeEnd)
		}

		// MARK: Internal

		/// 取消過了沒；不等。
		internal var isSignaled: Bool {
			var watched: pollfd = .init(fd: readEnd, events: Int16(POLLIN), revents: 0)
			return poll(&watched, 1, 0) > 0
		}

		/// 取消之後就讀得到東西的那一端。
		internal let readEnd: Int32

		/// 記下取消，叫醒等的那一邊。
		internal func signal() {
			var byte: UInt8 = 1
			_ = Darwin.write(writeEnd, &byte, 1)
		}

		// MARK: Private

		/// 取消時寫進去的那一端。
		private let writeEnd: Int32
	}

	/// 讀到第一個換行為止；回傳不含換行的那一段。
	///
	/// - Parameters:
	///   - descriptor: 已經送出請求的那條連線。
	///   - cancellation: 給了就在每次讀之前同時等它；取消先到時不再讀。
	/// - Returns: 一行回應。
	/// - Throws: ``NymphTransportError``；取消先到時為 `CancellationError`。
	internal static func readLine(
		from descriptor: Int32,
		closingOn cancellation: CancellationPipe? = nil
	) throws -> Data {
		var accumulated: Data = .init()
		var buffer: [UInt8] = .init(repeating: 0, count: readChunkSize)
		while true {
			if let cancellation { try waitUntilReadable(descriptor, closingOn: cancellation) }
			let count: Int = buffer.withUnsafeMutableBytes { destination in
				Darwin.read(descriptor, destination.baseAddress, destination.count)
			}
			guard count > 0 else { throw NymphTransportError.connectionClosed }
			let chunk: ArraySlice<UInt8> = buffer[0 ..< count]
			guard let index: Int = chunk.firstIndex(of: newline) else {
				accumulated.append(contentsOf: chunk)
				continue
			}
			accumulated.append(contentsOf: buffer[0 ..< index])
			return accumulated
		}
	}

	// MARK: Private

	/// 覆寫 state 目錄的環境變數名，與對面同名。
	private static let stateDirectoryEnvironmentKey: String = "MAYFLY_STATE_DIR"

	/// 一次讀取的緩衝大小。
	private static let readChunkSize: Int = 4096

	/// 換行的位元組值，即協議的分幀符。
	private static let newline: UInt8 = 0x0A

	/// 跑阻塞 syscall 的佇列；並行、每個請求各自佔一條執行緒。
	private static let queue: DispatchQueue = .init(
		label: "me.unpxre.labcontroller.nymph-transport", attributes: .concurrent
	)

	/// 連線、寫請求、讀回應、關閉；全程阻塞，只在 ``queue`` 上跑。
	///
	/// - Parameters:
	///   - requestLine: 請求 JSON，不含換行。
	///   - socketPath: socket 檔的路徑。
	///   - cancellation: 給了就在取消時提早關線；沒給就等到回應為止。
	/// - Returns: 回應 JSON，不含換行。
	/// - Throws: ``NymphTransportError``；因取消而提早結束時為 `CancellationError`。
	private static func roundTrip(
		_ requestLine: Data,
		socketPath: String,
		closingOn cancellation: CancellationPipe? = nil
	) throws -> Data {
		// 還沒連上就取消了：請求不送出去，對面也就沒有東西要收。
		if let cancellation, cancellation.isSignaled { throw CancellationError() }
		let descriptor: Int32 = try connect(to: socketPath)
		defer { close(descriptor) }
		var payload: Data = requestLine
		payload.append(newline)
		try writeAll(payload, to: descriptor)
		return try readLine(from: descriptor, closingOn: cancellation)
	}

	/// 開一個 `AF_UNIX` socket 並連上指定路徑。
	private static func connect(to socketPath: String) throws -> Int32 {
		var address: sockaddr_un = .init()
		address.sun_family = sa_family_t(AF_UNIX)
		let pathBytes: [UInt8] = .init(socketPath.utf8)
		// 結尾的 NUL 也要放得下，故是嚴格小於。
		guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
			throw NymphTransportError.pathTooLong(path: socketPath)
		}
		withUnsafeMutableBytes(of: &address.sun_path) { destination in
			pathBytes.withUnsafeBytes { destination.copyMemory(from: $0) }
		}
		let descriptor: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)
		guard descriptor >= 0 else {
			throw NymphTransportError.connectFailed(path: socketPath, detail: errnoDetail())
		}
		// 對面先關掉連線時，寫入預設會以 SIGPIPE 殺掉整個行程；改成讓 `write` 回 -1，錯誤才
		// 回得到呼叫端。
		var enabled: Int32 = 1
		setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
		let outcome: Int32 = withUnsafePointer(to: &address) { pointer in
			pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
				Darwin.connect(descriptor, rebound, socklen_t(MemoryLayout<sockaddr_un>.size))
			}
		}
		guard outcome == 0 else {
			let detail: String = errnoDetail()
			close(descriptor)
			throw NymphTransportError.connectFailed(path: socketPath, detail: detail)
		}
		return descriptor
	}

	/// 把整份資料寫出去；一次寫不完就接著寫。
	private static func writeAll(_ payload: Data, to descriptor: Int32) throws {
		var remaining: Data = payload
		while !remaining.isEmpty {
			let written: Int = remaining.withUnsafeBytes { buffer in
				Darwin.write(descriptor, buffer.baseAddress, buffer.count)
			}
			guard written > 0 else { throw NymphTransportError.writeFailed(detail: errnoDetail()) }
			remaining = remaining.dropFirst(written)
		}
	}

	/// 等到連線讀得到東西，或取消先到。
	///
	/// 對面關線也算讀得到：接下來那一次讀取會讀到結尾，由讀的那一邊收成 ``NymphTransportError/connectionClosed``。
	///
	/// - Parameters:
	///   - descriptor: 等回應的那條連線。
	///   - cancellation: 同時等的取消。
	/// - Throws: 取消先到時為 `CancellationError`；等不下去時為 ``NymphTransportError/connectionClosed``。
	private static func waitUntilReadable(_ descriptor: Int32, closingOn cancellation: CancellationPipe) throws {
		var watched: [pollfd] = [
			.init(fd: descriptor, events: Int16(POLLIN), revents: 0),
			.init(fd: cancellation.readEnd, events: Int16(POLLIN), revents: 0)
		]
		while true {
			guard poll(&watched, nfds_t(watched.count), -1) >= 0 else {
				guard errno == EINTR else { throw NymphTransportError.connectionClosed }
				continue
			}
			// 先看回應、再看取消：兩者同時到時丟掉回應，等於丟掉那台環境的識別碼。
			if watched[0].revents != 0 { return }
			if watched[1].revents != 0 { throw CancellationError() }
		}
	}

	/// 取當下 `errno` 的人讀說明，供錯誤 `detail` 用。
	private static func errnoDetail() -> String {
		.init(cString: strerror(errno))
	}
}

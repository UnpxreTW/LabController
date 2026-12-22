//
//  LabControllerKitTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import Synchronization

/// 在本行程裡起一個 Unix domain socket，收一條連線、讀一行、回一行、關掉。
///
/// **傳輸層要對著真的 socket 測**：這一段的內容全是 POSIX 呼叫與分幀，換成假的介面等於把要驗
/// 的東西整個拿掉——寫了幾個位元組、換行有沒有補上、對方關線時會不會卡住，都只有真的接上另一端
/// 才看得到。
///
/// 要測「等回應的期間」時以 `holding` 建立：讀到請求之後停住，直到測試叫它回應，或看到對方把整條
/// 連線關掉。
internal final class LoopbackSocketServer: Sendable {

	/// socket 檔的路徑。
	///
	/// 落在 `/tmp` 而不是測試專用暫存目錄：`sun_path` 只有一百出頭個位元組，而暫存目錄的路徑
	/// 本身就可能吃掉大半。
	internal let path: String

	/// 收到的那一行請求，含結尾換行；還沒收到時為 nil。
	internal let received: Mutex<Data?> = .init(nil)

	/// 以要回覆的內容建立並開始聽。
	///
	/// - Parameters:
	///   - response: 收到請求後回的那一行，不含換行；由本型別補上。
	///   - holding: 收到請求後先停住，等 ``respond()`` 才回。
	/// - Throws: 綁不起來時拋 `POSIXError`。
	internal init(response: String, holding: Bool = false) throws {
		path = "/tmp/labcontroller-nymph-\(UUID().uuidString.prefix(8)).sock"
		unlink(path)
		let listener: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)
		guard listener >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
		var address: sockaddr_un = .init()
		address.sun_family = sa_family_t(AF_UNIX)
		let bytes: [UInt8] = .init(path.utf8)
		withUnsafeMutableBytes(of: &address.sun_path) { destination in
			bytes.withUnsafeBytes { destination.copyMemory(from: $0) }
		}
		let bound: Int32 = withUnsafePointer(to: &address) { pointer in
			pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
				bind(listener, rebound, socklen_t(MemoryLayout<sockaddr_un>.size))
			}
		}
		guard
			bound == 0,
			listen(listener, 1) == 0
		else {
			let code: Int32 = errno
			close(listener)
			throw POSIXError(.init(rawValue: code) ?? .EIO)
		}
		self.listener = listener
		serve(response: response, holding: holding)
	}

	/// 等到請求整行讀進來為止。
	internal func untilReceived() async {
		await requestReceived.wait()
	}

	/// 等到停住的期間對方把整條連線關掉為止。
	internal func untilPeerClosed() async {
		await peerClosed.wait()
	}

	/// 放行停住的那一則回應。
	internal func respond() {
		hold.withLock { $0 = .responding }
	}

	/// 關掉 socket 並清掉 socket 檔；還停住的那條連線不回應就關掉。
	internal func stop() {
		hold.withLock { $0 = .stopped }
		close(listener)
		unlink(path)
	}

	/// 停住的那一則接下來要做什麼。
	private enum Hold {

		/// 繼續停住。
		case waiting

		/// 照常回應。
		case responding

		/// 不回應、直接關線。
		case stopped
	}

	/// listen 用的檔案描述子。
	private let listener: Int32

	/// 測試對停住的那一則下的指示。
	private let hold: Mutex<Hold> = .init(.waiting)

	/// 請求整行讀進來時開。
	private let requestReceived: TestGate = .init()

	/// 停住的期間看到對方關掉整條連線時開。
	private let peerClosed: TestGate = .init()

	/// 在另一條執行緒上等一條連線、讀一行、回一行。
	///
	/// 用 `Thread` 而不是 `Task`：`accept` 與 `read` 會把執行緒停住，而 Swift 並行的執行緒池
	/// 只有幾條——停住其中一條，同一個測試裡的另一半就跑不動了。
	private func serve(response: String, holding: Bool) {
		let thread: Thread = .init { [self] in
			let connection: Int32 = accept(listener, nil, nil)
			guard connection >= 0 else { return }
			var line: Data = .init()
			var buffer: [UInt8] = .init(repeating: 0, count: 1024)
			while !line.contains(0x0A) {
				let count: Int = buffer.withUnsafeMutableBytes { destination in
					Darwin.read(connection, destination.baseAddress, destination.count)
				}
				guard count > 0 else { break }
				line.append(contentsOf: buffer[0 ..< count])
			}
			received.withLock { $0 = line }
			requestReceived.open()
			if holding, !waitForInstruction(on: connection) {
				close(connection)
				return
			}
			var payload: Data = .init(response.utf8)
			payload.append(0x0A)
			payload.withUnsafeBytes { source in
				_ = Darwin.write(connection, source.baseAddress, source.count)
			}
			close(connection)
		}
		thread.start()
	}

	/// 停在一條連線上，直到測試下指示或對方整條關掉。
	///
	/// 判斷「關掉」看的是寫入端的 `POLLHUP`：對方只關寫入端時它不會出現。
	///
	/// - Parameter connection: 停住的那條連線。
	/// - Returns: 要不要照常回應。
	private func waitForInstruction(on connection: Int32) -> Bool {
		while true {
			switch hold.withLock({ $0 }) {
			case .waiting:
				break
			case .responding:
				return true
			case .stopped:
				return false
			}
			var watched: pollfd = .init(fd: connection, events: Int16(POLLOUT), revents: 0)
			if poll(&watched, 1, 0) > 0, watched.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
				peerClosed.open()
				return false
			}
			usleep(5000)
		}
	}
}

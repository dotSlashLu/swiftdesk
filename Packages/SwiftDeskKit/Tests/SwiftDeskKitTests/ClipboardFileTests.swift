import Foundation
import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskClient
@testable import SwiftDeskHostCore
@testable import SwiftDeskKit

private let fixture = Data(repeating: 0x5A, count: 1_300_001)

func testFileHandlers(copy: (@MainActor @Sendable () -> Task<[URL], Never>)? = nil) -> FileTransferHandlers {
    .init(allowed: { true }, receive: { urls in
        guard urls.count == 2 else { return false }
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        XCTAssertEqual(urls.map(\.lastPathComponent), ["文件.txt", "empty"])
        return (try? Data(contentsOf: urls[0])) == fixture && (try? Data(contentsOf: urls[1])) == Data()
    }, copiedFiles: copy)
}

func checkFileUpload(_ client: SwiftDeskClient) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let urls = ["文件.txt", "empty"].map { dir.appendingPathComponent($0) }
    try fixture.write(to: urls[0])
    try Data().write(to: urls[1])
    async let upload: Void = client.sendFiles(urls)
    let delay = try await client.ping()
    XCTAssertLessThan(delay, 1000)
    try await upload
}

final class ClipboardFileTests: XCTestCase {
    func testRemoteCopyReturnsFilesOverQUIC() async throws {
        let received = expectation(description: "Viewer received host file")
        let original = URL(fileURLWithPath: #filePath)
        let host = SwiftDeskHost(configuration: .init(
            files: testFileHandlers(copy: { Task { [original] } }),
            identity: DeviceIdentity(), hostName: "Mac", port: 0, frameSource: SyntheticFrameSource(),
            onInputEvent: { _ in }))
        let port = try await host.start()
        let viewer = SwiftDeskClient(configuration: .init(
            files: .init(allowed: { true }, receive: { urls in
                guard let url = urls.first else { return false }
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                XCTAssertEqual(try? Data(contentsOf: url), try? Data(contentsOf: original))
                received.fulfill()
                return true
            }), identity: DeviceIdentity(), clientName: "Viewer"))
        viewer.setCallbacks(onVideoFrame: { _ in })
        _ = try await viewer.connect(host: "127.0.0.1", port: port)
        try await viewer.sendInput(.keyDown(keyCode: 8, modifiers: .command, characters: nil))
        await fulfillment(of: [received], timeout: 5)
        await viewer.disconnect()
        await host.stop()
    }

    func testInvalidManifests() {
        for name in ["..", "../secret", "a/b", "a:b", "", "a\u{0}b"] {
            XCTAssertThrowsError(try FileEntry.validate([FileEntry(name: name, size: 1)]))
        }
        XCTAssertThrowsError(try FileEntry.validate([FileEntry(name: "a", size: Int64.max)]))
        XCTAssertThrowsError(try FileEntry.validate([FileEntry(name: "a", size: -1)]))
        XCTAssertThrowsError(try FileEntry.validate([FileEntry(name: "a", size: 1), FileEntry(name: "A", size: 1)]))
    }

    func testCorruptDigestNeverPublishes() async throws {
        let rejected = expectation(description: "rejected")
        let receiver = FileTransfer(handlers: .init(allowed: { true }, receive: { _ in
            XCTFail("Published unverified data")
            return false
        })) { data in
            let frame = try PropertyListDecoder().decode(FileEnvelope.self, from: data)
            if case .reject = frame.message { rejected.fulfill() }
        }
        let id = UUID()
        for message in [FileMessage.offer([.init(name: "file", size: 1)]), .chunk(Data([1])), .digest(Data([0]))] {
            await receiver.receive(try FileEnvelope(id: id, message: message).encode())
        }
        await fulfillment(of: [rejected], timeout: 1)
    }

    func testCancelBeforeAcknowledgment() async throws {
        let offered = expectation(description: "offered")
        let canceled = expectation(description: "canceled")
        let sender = FileTransfer(handlers: testFileHandlers()) { data in
            let frame = try PropertyListDecoder().decode(FileEnvelope.self, from: data)
            if case .offer = frame.message { offered.fulfill() }
            if case .cancel = frame.message { canceled.fulfill() }
        }
        let task = Task { try await sender.upload([URL(fileURLWithPath: #filePath)]) }
        await fulfillment(of: [offered], timeout: 1)
        await sender.cancel()
        do { try await task.value; XCTFail("Canceled upload succeeded") } catch is CancellationError {}
        await fulfillment(of: [canceled], timeout: 1)
    }
}

// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation
import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskKit

final class WireProtocolTests: XCTestCase {
    func testVideoPacketRoundTrip() throws {
        let packet = VideoPacket(
            codec: .hevc,
            isKeyframe: true,
            width: 2560,
            height: 1440,
            scaleFactorPercent: 200,
            frameIndex: 42,
            presentationTimeMicros: 1_234_567,
            parameterSets: Data([1, 0, 3, 0xAA, 0xBB, 0xCC]),
            payload: Data([0, 0, 0, 4, 0xDE, 0xAD, 0xBE, 0xEF])
        )
        let encoded = WireCodec.encodeVideo(packet)
        let decoded = try WireCodec.decodeVideo(encoded)
        XCTAssertEqual(decoded, packet)
    }

    func testAudioPacketRoundTrip() throws {
        let packet = AudioPacket(
            codec: .aacELD,
            channels: 2,
            sampleRate: 48_000,
            frameCount: 512,
            presentationTimeMicros: 987_654,
            sequence: 7,
            payload: Data([0x11, 0x22, 0x33, 0x44])
        )
        let encoded = WireCodec.encodeAudio(packet)
        let decoded = try WireCodec.decodeAudio(encoded)
        XCTAssertEqual(decoded, packet)
    }

    func testControlMessageRoundTrip() throws {
        let msg = ControlMessage.viewportResize(
            ViewportResizeRequest(requestID: 99, widthPoints: 1512, heightPoints: 982, scaleFactor: 2.0)
        )
        let encoded = try WireCodec.encodeControl(msg)
        let decoded = try WireCodec.decodeControl(encoded)
        XCTAssertEqual(decoded, msg)
    }

    func testTruncatedPacketThrows() {
        XCTAssertThrowsError(try WireCodec.decodeVideo(Data([1, 2, 3])))
        XCTAssertThrowsError(try WireCodec.decodeAudio(Data([1, 2, 3])))
    }

    func testLockScreenDisplayAndKeyboardEventsRoundTrip() throws {
        let display = DisplayDescriptor(id: 2, name: "Display 1", width: 1920, height: 1080,
                                        scaleFactor: 1, isVirtual: false, isPrimary: true,
                                        isActive: true, showsLockScreen: true)
        let messages: [ControlMessage] = [
            .displayList([display]),
            .input(.lockScreenText(text: "test")),
            .input(.lockScreenKey(keyCode: 36, down: true, modifiers: [])),
            .input(.lockScreenFlagsChanged(modifiers: .shift)),
            .input(.focusLoginField),
        ]

        for message in messages {
            XCTAssertEqual(try WireCodec.decodeControl(WireCodec.encodeControl(message)), message)
        }

        let oldDisplay = Data(#"{"id":2,"name":"Display 1","width":1920,"height":1080,"scaleFactor":1,"isVirtual":false,"isPrimary":true}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(DisplayDescriptor.self, from: oldDisplay).showsLockScreen)
    }
}

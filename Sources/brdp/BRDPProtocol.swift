import Foundation

enum BRDPConstants {
    static let magic: [UInt8] = [0xBD, 0x01]
    static let version: UInt8 = 1
    static let headerSize = 16
    static let maxPayload = 1300
    static let defaultTCPPort: UInt16 = 9870
    static let defaultUDPPort: UInt16 = 9871
}

enum BRDPMessageType: UInt8 {
    case handshakeReq = 0x01
    case handshakeRsp = 0x02
    case input = 0x03
    case quality = 0x04
    case ping = 0x05
    case pong = 0x06
    case disconnect = 0x07
    case keyframeReq = 0x08
}

enum BRDPInputType: UInt8 {
    case mouseMove = 0x01
    case mouseButton = 0x02
    case mouseScroll = 0x03
    case keyDown = 0x04
    case keyUp = 0x05
}

struct BRDPVideoPacket {
    let flags: UInt8
    let frameId: UInt32
    let fragmentIndex: UInt16
    let fragmentCount: UInt16
    let timestamp: UInt32
    let payload: Data

    var isKeyframe: Bool { flags & 0x01 != 0 }
    var isEndOfFrame: Bool { flags & 0x02 != 0 }

    init?(from data: Data) {
        guard data.count >= BRDPConstants.headerSize,
              data[0] == 0xBD, data[1] == 0x01 else { return nil }
        flags = data[2]
        _ = data[3]
        frameId = data.loadBigEndian(at: 4, as: UInt32.self)
        fragmentIndex = data.loadBigEndian(at: 8, as: UInt16.self)
        fragmentCount = data.loadBigEndian(at: 10, as: UInt16.self)
        timestamp = data.loadBigEndian(at: 12, as: UInt32.self)
        payload = data.subdata(in: BRDPConstants.headerSize..<data.count)
    }
}

struct BRDPServerInfo {
    let width: Int
    let height: Int
    let fps: Int
    let udpPort: UInt16
    let codec: String
}

extension Data {
    func loadBigEndian<T: FixedWidthInteger>(at offset: Int, as type: T.Type) -> T {
        var value: T = 0
        let size = MemoryLayout<T>.size
        guard offset + size <= count else { return 0 }
        _ = Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst.bindMemory(to: UInt8.self), from: offset..<offset + size)
        }
        return T(bigEndian: value)
    }
}

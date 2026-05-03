import Foundation

struct ConnectionProfile: Codable {
    let name: String
    var wireguard: WireGuardConfig
    var rdp: RDPConfig
    var brdp: BRDPStreamConfig?
}

struct BRDPStreamConfig: Codable {
    var host: String
    var port: Int
    var videoPort: Int

    static let defaults = BRDPStreamConfig(
        host: "",
        port: 9870,
        videoPort: 9871
    )
}

struct WireGuardConfig: Codable {
    var privateKey: String
    var address: String
    var dns: String
    var mtu: Int
    var peerPublicKey: String
    var peerEndpoint: String
    var allowedIPs: String
    var persistentKeepalive: Int

    static let defaults = WireGuardConfig(
        privateKey: "",
        address: "10.0.0.2/32",
        dns: "1.1.1.1",
        mtu: 1420,
        peerPublicKey: "",
        peerEndpoint: "",
        allowedIPs: "0.0.0.0/0",
        persistentKeepalive: 25
    )
}

struct RDPConfig: Codable {
    var host: String
    var port: Int
    var username: String
    var domain: String?
    var width: Int?
    var height: Int?
    var fullscreen: Bool
    var codec: RDPCodec
    var performance: PerformanceLevel
    var audio: Bool
    var clipboard: Bool
    var fps: Int

    static let defaults = RDPConfig(
        host: "",
        port: 3389,
        username: "",
        domain: nil,
        width: nil,
        height: nil,
        fullscreen: true,
        codec: .h264,
        performance: .ultra,
        audio: false,
        clipboard: true,
        fps: 60
    )
}

enum RDPCodec: String, Codable, CaseIterable {
    case h264, rfx, auto
}

enum PerformanceLevel: String, Codable, CaseIterable {
    case ultra, high, balanced, quality
}

enum ProfileStore {
    static var configDir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/brdp")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var profilesDir: URL {
        let dir = configDir.appendingPathComponent("profiles")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var wgDir: URL {
        let dir = configDir.appendingPathComponent("wg")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func save(_ profile: ConnectionProfile) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profile)
        let url = profilesDir.appendingPathComponent("\(profile.name).json")
        try data.write(to: url)
    }

    static func load(_ name: String) throws -> ConnectionProfile {
        let url = profilesDir.appendingPathComponent("\(name).json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ProfileError.notFound(name)
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(ConnectionProfile.self, from: data)
    }

    static func list() -> [String] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: profilesDir, includingPropertiesForKeys: nil
        ) else { return [] }
        return files
            .filter { $0.pathExtension == "json" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }

    static func delete(_ name: String) throws {
        let url = profilesDir.appendingPathComponent("\(name).json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ProfileError.notFound(name)
        }
        try FileManager.default.removeItem(at: url)
    }
}

enum ProfileError: LocalizedError {
    case notFound(String)
    var errorDescription: String? {
        switch self {
        case .notFound(let name):
            return "Profile '\(name)' not found. Run: brdp profile list"
        }
    }
}

import Foundation

struct WireGuardManager {
    let config: WireGuardConfig
    let profileName: String

    var configPath: URL {
        ProfileStore.wgDir.appendingPathComponent("brdp-\(profileName).conf")
    }

    var interfaceName: String { "brdp-\(profileName)" }

    func generateConfigFile() -> String {
        """
        [Interface]
        PrivateKey = \(config.privateKey)
        Address = \(config.address)
        DNS = \(config.dns)
        MTU = \(config.mtu)

        [Peer]
        PublicKey = \(config.peerPublicKey)
        Endpoint = \(config.peerEndpoint)
        AllowedIPs = \(config.allowedIPs)
        PersistentKeepalive = \(config.persistentKeepalive)
        """
    }

    func writeConfig() throws {
        let content = generateConfigFile()
        try content.write(to: configPath, atomically: true, encoding: .utf8)
        try Shell.run("chmod 600 '\(configPath.path)'")
    }

    /// Returns `true` if tunnel was freshly started (sudo creds cached), `false` if reused.
    @discardableResult
    func up() throws -> Bool {
        try writeConfig()
        if isUp() {
            print("  Tunnel already active, reusing")
            return false
        }
        print("  WireGuard tunnel starting...")
        try Shell.spawn("sudo wg-quick up '\(configPath.path)'")
        print("  WireGuard tunnel is UP")
        return true
    }

    func isUp() -> Bool {
        FileManager.default.fileExists(atPath: "/var/run/wireguard/\(interfaceName).name")
    }

    func down() throws {
        print("  WireGuard tunnel stopping...")
        try Shell.spawn("sudo wg-quick down '\(configPath.path)'")
        print("  WireGuard tunnel is DOWN")
        try? FileManager.default.removeItem(at: configPath)
    }

    func status() throws -> String {
        try Shell.run("wg show", sudo: true)
    }

    func waitForHandshake(timeout: Int = 10) throws {
        print("  Waiting for WireGuard handshake...")
        for i in 1...timeout {
            if let status = try? Shell.run("wg show", sudo: true),
               status.contains("latest handshake") {
                print("  Handshake established")
                return
            }
            if i < timeout {
                Thread.sleep(forTimeInterval: 1)
            }
        }
        print("  Warning: No handshake detected (connection may still work)")
    }

    static func generateKeyPair() throws -> (privateKey: String, publicKey: String) {
        let privKey = try Shell.run("wg genkey")
        let pubKey = try Shell.run("echo '\(privKey)' | wg pubkey")
        return (privKey, pubKey)
    }
}

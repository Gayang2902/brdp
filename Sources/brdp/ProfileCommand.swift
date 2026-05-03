import ArgumentParser
import Foundation

struct ProfileCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "profile",
        abstract: "Manage connection profiles",
        subcommands: [Add.self, List.self, Show.self, Remove.self, Import.self]
    )

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a new profile (interactive)")

        @Argument(help: "Profile name")
        var name: String

        func run() throws {
            let existing = ProfileStore.list()
            if existing.contains(name) {
                guard Shell.confirm("Profile '\(name)' exists. Overwrite?") else {
                    throw ExitCode.failure
                }
            }

            print("=== BRDP Profile Setup: \(name) ===\n")

            let wg = try promptWireGuard()
            let rdp = promptRDP()
            let brdpCfg = promptBRDP(defaultHost: rdp.host)

            let profile = ConnectionProfile(name: name, wireguard: wg, rdp: rdp, brdp: brdpCfg)
            try ProfileStore.save(profile)

            print("\nProfile '\(name)' saved!")
            if brdpCfg != nil {
                print("Connect with: brdp connect \(name)          (custom BRDP protocol)")
                print("         or:  brdp connect \(name) --rdp    (standard RDP)")
            } else {
                print("Connect with: brdp connect \(name)")
            }
        }

        private func promptWireGuard() throws -> WireGuardConfig {
            print("-- WireGuard --")

            var privateKey: String
            var publicKey: String

            if Shell.which("wg") && Shell.confirm("Generate new WireGuard keys?") {
                let keys = try WireGuardManager.generateKeyPair()
                privateKey = keys.privateKey
                publicKey = keys.publicKey
                print("  Public key (share with peer): \(publicKey)")
            } else {
                privateKey = Shell.prompt("Private key")
                publicKey = "(derived at runtime)"
            }

            let peerPubKey = Shell.prompt("Peer public key")
            let peerEndpoint = Shell.prompt("Peer endpoint (host:port)")
            let address = Shell.prompt("Interface address (CIDR)", defaultValue: "10.0.0.2/32")
            let dns = Shell.prompt("DNS server", defaultValue: "1.1.1.1")
            let mtu = Int(Shell.prompt("MTU", defaultValue: "1420")) ?? 1420
            let allowedIPs = Shell.prompt("Allowed IPs", defaultValue: "0.0.0.0/0")
            let keepalive = Int(Shell.prompt("Persistent keepalive (sec)", defaultValue: "25")) ?? 25

            return WireGuardConfig(
                privateKey: privateKey,
                address: address,
                dns: dns,
                mtu: mtu,
                peerPublicKey: peerPubKey,
                peerEndpoint: peerEndpoint,
                allowedIPs: allowedIPs,
                persistentKeepalive: keepalive
            )
        }

        private func promptRDP() -> RDPConfig {
            print("\n-- RDP --")

            let host = Shell.prompt("Remote host IP")
            let port = Int(Shell.prompt("RDP port", defaultValue: "3389")) ?? 3389
            let username = Shell.prompt("Username")
            let domain = Shell.prompt("Domain (optional, enter to skip)")

            let resInput = Shell.prompt("Resolution (WxH or 'fullscreen')", defaultValue: "fullscreen")
            var width: Int? = nil
            var height: Int? = nil
            var fullscreen = true
            if resInput != "fullscreen", let x = resInput.range(of: "x", options: .caseInsensitive) {
                width = Int(resInput[resInput.startIndex..<x.lowerBound])
                height = Int(resInput[x.upperBound...])
                fullscreen = false
            }

            let perfInput = Shell.prompt("Performance (ultra/high/balanced/quality)", defaultValue: "ultra")
            let performance = PerformanceLevel(rawValue: perfInput) ?? .ultra

            let codecInput = Shell.prompt("Video codec (h264/rfx/auto)", defaultValue: "h264")
            let codec = RDPCodec(rawValue: codecInput) ?? .h264

            let fps = Int(Shell.prompt("Max FPS", defaultValue: "60")) ?? 60
            let audio = Shell.confirm("Enable audio redirection?")
            let clipboard = Shell.confirm("Enable clipboard sharing?")

            return RDPConfig(
                host: host,
                port: port,
                username: username,
                domain: domain.isEmpty ? nil : domain,
                width: width,
                height: height,
                fullscreen: fullscreen,
                codec: codec,
                performance: performance,
                audio: audio,
                clipboard: clipboard,
                fps: fps
            )
        }

        private func promptBRDP(defaultHost: String) -> BRDPStreamConfig? {
            print("\n-- BRDP Custom Protocol --")
            guard Shell.confirm("Enable BRDP custom protocol? (requires brdp_server on Windows)") else {
                return nil
            }
            let host = Shell.prompt("BRDP server host", defaultValue: defaultHost)
            let port = Int(Shell.prompt("TCP control port", defaultValue: "9870")) ?? 9870
            let videoPort = Int(Shell.prompt("UDP video port", defaultValue: "9871")) ?? 9871
            return BRDPStreamConfig(host: host, port: port, videoPort: videoPort)
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List saved profiles")

        func run() {
            let profiles = ProfileStore.list()
            if profiles.isEmpty {
                print("No profiles found. Create one with: brdp profile add <name>")
                return
            }
            print("Profiles:")
            for name in profiles {
                if let prof = try? ProfileStore.load(name) {
                    let wgPeer = String(prof.wireguard.peerEndpoint.prefix(30))
                    print("  \(name)  →  \(prof.rdp.username)@\(prof.rdp.host):\(prof.rdp.port)  via \(wgPeer)")
                } else {
                    print("  \(name)  (error reading)")
                }
            }
        }
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show profile details")

        @Argument(help: "Profile name")
        var name: String

        func run() throws {
            let prof = try ProfileStore.load(name)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(prof)
            print(String(data: data, encoding: .utf8) ?? "")
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a profile")

        @Argument(help: "Profile name")
        var name: String

        func run() throws {
            guard Shell.confirm("Delete profile '\(name)'?") else { return }
            try ProfileStore.delete(name)
            print("Profile '\(name)' deleted.")
        }
    }

    struct Import: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Import a WireGuard config file into a new profile")

        @Argument(help: "Profile name")
        var name: String

        @Option(name: .long, help: "Path to WireGuard .conf file")
        var wgConfig: String

        @Option(name: .long, help: "RDP host (remote IP over tunnel)")
        var host: String

        @Option(name: .shortAndLong, help: "RDP username")
        var username: String

        @Option(name: .long, help: "RDP port")
        var port: Int = 3389

        func run() throws {
            let content = try String(contentsOfFile: wgConfig, encoding: .utf8)
            let wg = try parseWireGuardConfig(content)

            let rdp = RDPConfig(
                host: host, port: port, username: username,
                domain: nil, width: nil, height: nil,
                fullscreen: true, codec: .h264, performance: .ultra,
                audio: false, clipboard: true, fps: 60
            )

            let profile = ConnectionProfile(name: name, wireguard: wg, rdp: rdp, brdp: nil)
            try ProfileStore.save(profile)
            print("Profile '\(name)' created from WireGuard config.")
            print("Connect with: brdp connect \(name)")
        }

        private func parseWireGuardConfig(_ content: String) throws -> WireGuardConfig {
            var wg = WireGuardConfig.defaults

            for line in content.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard let eq = trimmed.firstIndex(of: "=") else { continue }
                let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
                let val = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)

                switch key {
                case "PrivateKey": wg.privateKey = val
                case "Address": wg.address = val
                case "DNS": wg.dns = val
                case "MTU": wg.mtu = Int(val) ?? 1420
                case "PublicKey": wg.peerPublicKey = val
                case "Endpoint": wg.peerEndpoint = val
                case "AllowedIPs": wg.allowedIPs = val
                case "PersistentKeepalive": wg.persistentKeepalive = Int(val) ?? 25
                default: break
                }
            }

            guard !wg.privateKey.isEmpty else {
                throw ValidationError("WireGuard config missing PrivateKey")
            }
            guard !wg.peerPublicKey.isEmpty else {
                throw ValidationError("WireGuard config missing peer PublicKey")
            }
            return wg
        }
    }
}

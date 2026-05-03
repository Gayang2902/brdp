import ArgumentParser
import Foundation

struct ConnectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "connect",
        abstract: "Connect to a remote Windows host"
    )

    @Argument(help: "Profile name")
    var profile: String

    @Option(name: .shortAndLong, help: "Override password (prompted if omitted)")
    var password: String?

    @Flag(name: .long, help: "Keep WireGuard tunnel up after disconnect")
    var keepTunnel: Bool = false

    @Flag(name: .long, help: "Show commands without executing")
    var dryRun: Bool = false

    @Flag(name: .long, help: "Skip WireGuard tunnel (direct connection)")
    var noTunnel: Bool = false

    @Flag(name: .long, help: "Force RDP mode (FreeRDP) instead of BRDP")
    var rdp: Bool = false

    func run() throws {
        let prof = try ProfileStore.load(profile)
        let useBRDP = !rdp && prof.brdp != nil

        if !useBRDP {
            guard RDPClient.isInstalled() else {
                print("Error: FreeRDP not found. Run: brdp setup")
                throw ExitCode.failure
            }
        }

        let wg = WireGuardManager(config: prof.wireguard, profileName: profile)
        let targetHost = useBRDP ? (prof.brdp?.host ?? prof.rdp.host) : prof.rdp.host

        if dryRun {
            if !noTunnel {
                print("[dry-run] WireGuard config:")
                print(wg.generateConfigFile())
                print()
            }
            if useBRDP {
                let b = prof.brdp!
                print("[dry-run] BRDP → \(b.host):\(b.port) (video: \(b.videoPort))")
            } else {
                let rdpClient = RDPClient(config: prof.rdp)
                print("[dry-run] RDP command:")
                print(rdpClient.commandLine(password: "***"))
            }
            return
        }

        // WireGuard tunnel
        var tunnelFreshlyStarted = false
        if !noTunnel {
            print("[1/3] Starting WireGuard tunnel...")
            do {
                tunnelFreshlyStarted = try wg.up()
                if tunnelFreshlyStarted {
                    try wg.waitForHandshake(timeout: 8)
                } else {
                    print("  Handshake assumed OK (tunnel was already active)")
                }
            } catch {
                print("Error: WireGuard tunnel failed: \(error.localizedDescription)")
                throw ExitCode.failure
            }
        }

        defer {
            if !noTunnel && !keepTunnel && tunnelFreshlyStarted {
                print("[3/3] Tearing down WireGuard tunnel...")
                try? wg.down()
            }
        }

        // Connectivity check (non-fatal — Windows often blocks ICMP)
        if !noTunnel {
            print("[2/3] Checking connectivity to \(targetHost)...")
            if !checkHost(targetHost, timeout: 5) {
                print("  Warning: ping failed (Windows firewall may block ICMP)")
                print("  Proceeding anyway — WireGuard handshake was OK")
            }
        }

        // Launch
        if useBRDP {
            let b = prof.brdp!
            print("[2/3] BRDP → \(b.host):\(b.port)")
            let session = BRDPSession(
                host: b.host,
                tcpPort: UInt16(b.port),
                udpPort: UInt16(b.videoPort)
            )
            do { try session.start() }
            catch { print("BRDP session ended: \(error.localizedDescription)") }
        } else {
            let pw = password ?? Shell.promptSecret("Password for \(prof.rdp.username)@\(prof.rdp.host)")
            print("[2/3] RDP → \(prof.rdp.host):\(prof.rdp.port)")
            printRDPInfo(prof)
            let rdpClient = RDPClient(config: prof.rdp)
            do { try rdpClient.launch(password: pw) }
            catch { print("RDP session ended: \(error.localizedDescription)") }
        }

        print("Session ended.")
    }

    private func checkHost(_ host: String, timeout: Int) -> Bool {
        for _ in 1...timeout {
            if (try? Shell.run("ping -c 1 -W 1 \(host)")) != nil {
                let latency = measureLatency(host)
                print("  Host reachable (\(latency))")
                return true
            }
        }
        return false
    }

    private func measureLatency(_ host: String) -> String {
        guard let output = try? Shell.run("ping -c 3 -W 1 \(host)") else { return "N/A" }
        if let range = output.range(of: #"avg = [\d.]+"#, options: .regularExpression) ??
                        output.range(of: #"[\d.]+/[\d.]+/([\d.]+)"#, options: .regularExpression) {
            return String(output[range])
        }
        return "OK"
    }

    private func printRDPInfo(_ prof: ConnectionProfile) {
        let r = prof.rdp
        let res = r.fullscreen ? "fullscreen" : "\(r.width ?? 1920)x\(r.height ?? 1080)"
        print("  \(res) | \(r.codec.rawValue) | \(r.fps)fps | \(r.performance.rawValue)")
    }
}

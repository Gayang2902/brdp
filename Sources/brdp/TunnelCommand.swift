import ArgumentParser

struct TunnelCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tunnel",
        abstract: "Manage WireGuard tunnels",
        subcommands: [Up.self, Down.self, Status.self]
    )

    struct Up: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Bring up a WireGuard tunnel")

        @Argument(help: "Profile name")
        var profile: String

        func run() throws {
            guard Shell.which("wg-quick") else {
                print("Error: wireguard-tools not found. Run: brdp setup")
                throw ExitCode.failure
            }
            let prof = try ProfileStore.load(profile)
            let wg = WireGuardManager(config: prof.wireguard, profileName: profile)
            try wg.up()
            try wg.waitForHandshake()
        }
    }

    struct Down: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Tear down a WireGuard tunnel")

        @Argument(help: "Profile name")
        var profile: String

        func run() throws {
            let prof = try ProfileStore.load(profile)
            let wg = WireGuardManager(config: prof.wireguard, profileName: profile)
            try wg.down()
        }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show WireGuard tunnel status")

        func run() throws {
            guard Shell.which("wg") else {
                print("Error: wireguard-tools not found. Run: brdp setup")
                throw ExitCode.failure
            }

            do {
                let status = try Shell.run("wg show", sudo: true)
                if status.isEmpty {
                    print("No active WireGuard tunnels.")
                } else {
                    print(status)
                }
            } catch {
                print("No active WireGuard tunnels.")
            }
        }
    }
}

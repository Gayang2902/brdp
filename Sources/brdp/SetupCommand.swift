import ArgumentParser

struct SetupCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Check and install dependencies"
    )

    @Flag(name: .long, help: "Install missing dependencies automatically")
    var install: Bool = false

    func run() throws {
        print("=== BRDP Dependency Check ===\n")

        var allGood = true

        allGood = checkDep("brew", "Homebrew", "https://brew.sh") && allGood
        allGood = checkDep("wg", "wireguard-tools", "brew install wireguard-tools") && allGood
        allGood = checkDep("wg-quick", "wireguard-tools", "brew install wireguard-tools") && allGood
        allGood = checkDepAny(["xfreerdp3", "xfreerdp"], "FreeRDP", "brew install freerdp") && allGood

        print()
        if allGood {
            print("All dependencies satisfied!")
            print("\nGet started:")
            print("  brdp profile add <name>    Create a connection profile")
            print("  brdp connect <name>        Connect to remote host")
        } else if install && Shell.which("brew") {
            print("Installing missing dependencies...\n")
            try installMissing()
        } else {
            print("Some dependencies are missing.")
            print("Run with --install to install automatically, or install manually.")
        }
    }

    private func checkDep(_ binary: String, _ name: String, _ hint: String) -> Bool {
        let found = Shell.which(binary)
        let icon = found ? "+" : "-"
        print("  [\(icon)] \(name) (\(binary))" + (found ? "" : " — \(hint)"))
        return found
    }

    private func checkDepAny(_ binaries: [String], _ name: String, _ hint: String) -> Bool {
        let found = binaries.first(where: Shell.which)
        let status = found != nil
        let icon = status ? "+" : "-"
        let detail = found.map { "(\($0))" } ?? "(missing)"
        print("  [\(icon)] \(name) \(detail)" + (status ? "" : " — \(hint)"))
        return status
    }

    private func installMissing() throws {
        if !Shell.which("wg") {
            print("Installing wireguard-tools...")
            try Shell.spawn("brew install wireguard-tools")
        }
        if !Shell.which("xfreerdp3") && !Shell.which("xfreerdp") {
            print("Installing FreeRDP...")
            try Shell.spawn("brew install freerdp")
        }
        print("\nDone! Run 'brdp setup' again to verify.")
    }
}

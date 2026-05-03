import ArgumentParser

@main
struct BRDP: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "brdp",
        abstract: "Blazing Remote Desktop — Ultra-fast macOS → Windows remote access over WireGuard",
        version: "0.1.0",
        subcommands: [
            ConnectCommand.self,
            ProfileCommand.self,
            TunnelCommand.self,
            SetupCommand.self,
        ]
    )
}

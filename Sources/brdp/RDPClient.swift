import Foundation

struct RDPClient {
    let config: RDPConfig

    func buildArgs(password: String?) -> [String] {
        var args: [String] = []

        args.append("/v:\(config.host):\(config.port)")
        args.append("/u:\(config.username)")
        if let pw = password {
            args.append("/p:\(pw)")
        }
        if let domain = config.domain, !domain.isEmpty {
            args.append("/d:\(domain)")
        }

        if config.fullscreen {
            args.append("/f")
            args.append("/dynamic-resolution")
        } else if let w = config.width, let h = config.height {
            args.append("/w:\(w)")
            args.append("/h:\(h)")
        }

        args += performanceArgs()
        args += codecArgs()
        args += transportArgs()

        if config.clipboard {
            args.append("+clipboard")
        } else {
            args.append("-clipboard")
        }

        if config.audio {
            args.append("/sound:sys:coreaudio")
        } else {
            args.append("-sound")
        }

        return args
    }

    func commandLine(password: String?) -> String {
        let binary = Self.findBinary()
        let args = buildArgs(password: password)
        return "\(binary) \(args.joined(separator: " "))"
    }

    func launch(password: String?) throws {
        let binary = Self.findBinary()
        let args = buildArgs(password: password)
        let cmd = "\(binary) \(args.joined(separator: " "))"
        try Shell.spawn(cmd)
    }

    private func performanceArgs() -> [String] {
        var args: [String] = []
        args.append("/fps:\(config.fps)")
        args.append("+glyph-cache")
        args.append("+async-update")
        args.append("+async-channels")
        args.append("/network:lan")
        args.append("/bpp:32")

        switch config.performance {
        case .ultra:
            args += [
                "-wallpaper", "-themes", "-decorations",
                "-menu-anims", "-font-smoothing", "-aero",
                "+compression", "/compression-level:2",
            ]
        case .high:
            args += [
                "-wallpaper", "-themes", "-decorations",
                "-menu-anims", "+font-smoothing",
                "+compression",
            ]
        case .balanced:
            args += [
                "-wallpaper", "+themes",
                "+font-smoothing", "+compression",
            ]
        case .quality:
            args += [
                "+wallpaper", "+themes", "+font-smoothing",
                "+decorations", "+compression",
            ]
        }
        return args
    }

    private func codecArgs() -> [String] {
        switch config.codec {
        case .h264:
            return ["/gfx:AVC444", "+gfx-thin-client"]
        case .rfx:
            return ["/rfx"]
        case .auto:
            return ["/gfx"]
        }
    }

    private func transportArgs() -> [String] {
        ["+multitransport"]
    }

    static func findBinary() -> String {
        if Shell.which("xfreerdp3") { return "xfreerdp3" }
        if Shell.which("xfreerdp") { return "xfreerdp" }
        return "xfreerdp"
    }

    static func isInstalled() -> Bool {
        Shell.which("xfreerdp3") || Shell.which("xfreerdp")
    }
}

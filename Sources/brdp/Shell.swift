import Foundation

enum Shell {
    @discardableResult
    static func run(_ command: String, sudo: Bool = false) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-c", sudo ? "sudo \(command)" : command]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard proc.terminationStatus == 0 else {
            throw ShellError(command: command, output: output, code: proc.terminationStatus)
        }
        return output
    }

    static func spawn(_ command: String) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-c", command]
        proc.standardOutput = FileHandle.standardOutput
        proc.standardError = FileHandle.standardError
        proc.standardInput = FileHandle.standardInput
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw ShellError(command: command, output: "", code: proc.terminationStatus)
        }
    }

    static func which(_ name: String) -> Bool {
        (try? run("which \(name)")) != nil
    }

    static func prompt(_ message: String, defaultValue: String? = nil) -> String {
        if let d = defaultValue {
            print("\(message) [\(d)]: ", terminator: "")
        } else {
            print("\(message): ", terminator: "")
        }
        fflush(stdout)
        let input = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
        return input.isEmpty ? (defaultValue ?? "") : input
    }

    static func promptSecret(_ message: String) -> String {
        print("\(message): ", terminator: "")
        fflush(stdout)
        var oldt = termios()
        tcgetattr(STDIN_FILENO, &oldt)
        var newt = oldt
        newt.c_lflag &= ~tcflag_t(ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &newt)
        let input = readLine() ?? ""
        tcsetattr(STDIN_FILENO, TCSANOW, &oldt)
        print()
        return input
    }

    static func confirm(_ message: String) -> Bool {
        print("\(message) [y/N]: ", terminator: "")
        fflush(stdout)
        return readLine()?.lowercased().hasPrefix("y") ?? false
    }
}

struct ShellError: LocalizedError {
    let command: String
    let output: String
    let code: Int32
    var errorDescription: String? { "Command failed (\(code)): \(output)" }
}

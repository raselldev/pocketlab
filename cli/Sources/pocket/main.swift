import Foundation
import Network

// pocket — command line client for Pocket Server.
//
//   pocket login [--host 192.168.1.20:9000]   discover the iPhone (Bonjour) and pair with a code
//   pocket deploy [dir] [--name app] [--label v1]
//   pocket ls
//   pocket rollback <name> [--to <deployment-id>]
//   pocket rm <name>
//   pocket logs [name] [-f]
//   pocket env ls <name> | set <name> KEY=VALUE… [--secret] | rm <name> KEY…
//   pocket github <name> owner/repo [--asset pocket.zip] [--every 5] [--token …] | sync <name>
//   pocket metrics

// MARK: - Config

struct CLIConfig: Codable {
    var host: String
    var token: String
}

let configURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/pocket/config.json")

func loadConfig() -> CLIConfig? {
    if let host = ProcessInfo.processInfo.environment["POCKET_HOST"],
       let token = ProcessInfo.processInfo.environment["POCKET_TOKEN"] {
        return CLIConfig(host: host, token: token)
    }
    return try? JSONDecoder().decode(CLIConfig.self, from: Data(contentsOf: configURL))
}

func saveConfig(_ config: CLIConfig) throws {
    try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted]
    try encoder.encode(config).write(to: configURL, options: .atomic)
    // The token grants full control of the server.
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
}

// MARK: - Output helpers

struct CLIError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

func requireConfig() -> CLIConfig {
    guard let config = loadConfig() else { fail("not logged in; run `pocket login` (or set POCKET_HOST and POCKET_TOKEN)") }
    return config
}

// MARK: - Arguments

struct Arguments {
    var positional: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []

    init(_ raw: [String], flags known: Set<String> = []) {
        var iterator = raw.makeIterator()
        while let arg = iterator.next() {
            if arg.hasPrefix("-") {
                let key = arg.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                if known.contains(key) { flags.insert(key) } else { options[key] = iterator.next() ?? "" }
            } else {
                positional.append(arg)
            }
        }
    }
}

// MARK: - HTTP

func api(_ method: String, _ path: String, body: Data? = nil, contentType: String = "application/json",
         config: CLIConfig? = nil, timeout: TimeInterval = 120) async throws -> (Int, Data) {
    let config = config ?? requireConfig()
    guard let url = URL(string: "http://\(config.host)\(path)") else { throw CLIError("invalid host \(config.host)") }
    var request = URLRequest(url: url, timeoutInterval: timeout)
    request.httpMethod = method
    request.httpBody = body
    if body != nil { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
    if !config.token.isEmpty { request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization") }
    let (data, response) = try await URLSession.shared.data(for: request)
    return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
}

func expectOK(_ result: (Int, Data)) throws -> Data {
    let (status, data) = result
    guard (200..<300).contains(status) else {
        let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        throw CLIError("server returned \(status): \(message ?? String(decoding: data, as: UTF8.self))")
    }
    return data
}

func printJSON(_ data: Data) {
    if let object = try? JSONSerialization.jsonObject(with: data),
       let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
        print(String(decoding: pretty, as: UTF8.self))
    } else {
        print(String(decoding: data, as: UTF8.self))
    }
}

// MARK: - Bonjour discovery

/// Finds Pocket Server instances advertising `_pocket._tcp` and resolves them to host:port.
func discover(timeout: TimeInterval = 3) async -> [(name: String, host: String)] {
    final class Box: @unchecked Sendable {
        var results: [(name: String, host: String)] = []
        let lock = NSLock()
    }
    let box = Box()
    let browser = NWBrowser(for: .bonjour(type: "_pocket._tcp", domain: nil), using: .tcp)
    browser.browseResultsChangedHandler = { results, _ in
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            let connection = NWConnection(to: result.endpoint, using: .tcp)
            connection.stateUpdateHandler = { state in
                if case .ready = state, case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                    var text = "\(host)"
                    if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
                    if text.contains(":") { text = "[\(text)]" }
                    box.lock.withLock {
                        if !box.results.contains(where: { $0.name == name }) { box.results.append((name, "\(text):\(port)")) }
                    }
                    connection.cancel()
                }
            }
            connection.start(queue: .global())
        }
    }
    browser.start(queue: .global())
    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
    browser.cancel()
    return box.lock.withLock { box.results }
}

// MARK: - Commands

func login(_ args: Arguments) async throws {
    var host = args.options["host"]
    if host == nil {
        print("Looking for Pocket Server on the local network…")
        let found = await discover()
        if found.isEmpty { throw CLIError("no server found; pass --host <iphone-ip>:9000") }
        for (index, server) in found.enumerated() { print("  [\(index + 1)] \(server.name)  \(server.host)") }
        var choice = 0
        if found.count > 1 {
            print("Choose a server: ", terminator: "")
            choice = max(0, (Int(readLine() ?? "") ?? 1) - 1)
        }
        host = found[min(choice, found.count - 1)].host
    }
    guard let host else { return }
    if host.hasPrefix("[") == false, host.contains(":") == false {
        throw CLIError("host must include the management port, e.g. \(host):9000")
    }
    let token: String
    if let given = args.options["token"] {
        token = given
    } else {
        print("Open Pocket Server → Server → “Pair a computer”, then enter it: ", terminator: "")
        let code = (readLine() ?? "").trimmingCharacters(in: .whitespaces)
        let body = try JSONSerialization.data(withJSONObject: ["code": code])
        let data = try expectOK(try await api("POST", "/pair", body: body, config: CLIConfig(host: host, token: "")))
        guard let value = (try JSONSerialization.jsonObject(with: data) as? [String: String])?["token"] else {
            throw CLIError("unexpected pairing response")
        }
        token = value
    }
    // Verify before saving.
    _ = try expectOK(try await api("GET", "/deployments", config: CLIConfig(host: host, token: token)))
    try saveConfig(CLIConfig(host: host, token: token))
    print("Logged in to \(host). Credentials saved to \(configURL.path)")
}

/// `pocket.json` in the project directory:
/// `{ "name": "blog", "build": "npm run build", "output": "dist" }`
struct ProjectFile: Codable {
    var name: String?
    var build: String?
    var output: String?
}

func deploy(_ args: Arguments) async throws {
    let directory = URL(fileURLWithPath: args.positional.first ?? ".", isDirectory: true).standardizedFileURL
    let projectFile = (try? JSONDecoder().decode(ProjectFile.self, from: Data(contentsOf: directory.appendingPathComponent("pocket.json"))))
    let name = args.options["name"] ?? projectFile?.name ?? directory.lastPathComponent.lowercased()
        .replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: " ", with: "-")

    if let build = projectFile?.build, !args.flags.contains("skip-build") {
        print("› \(build)")
        try run("/bin/sh", ["-c", build], in: directory)
    }
    let output = projectFile?.output.map { directory.appendingPathComponent($0, isDirectory: true) } ?? directory
    guard FileManager.default.fileExists(atPath: output.path) else { throw CLIError("output directory \(output.path) not found") }

    let zip = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-\(UUID().uuidString).zip")
    defer { try? FileManager.default.removeItem(at: zip) }
    try makeZip(of: output, to: zip, extraManifestFrom: directory, output: output)
    let data = try Data(contentsOf: zip)
    print("Uploading \(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)) as “\(name)”…")

    var path = "/deploy?name=\(name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name)"
    if let label = args.options["label"] ?? gitRevision(in: directory) {
        path += "&label=\(label.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? label)"
    }
    let result = try expectOK(try await api("POST", path, body: data, contentType: "application/zip", timeout: 600))
    let info = try JSONSerialization.jsonObject(with: result) as? [String: Any]
    let config = requireConfig()
    let ip = config.host.split(separator: ":").dropLast().joined(separator: ":")
    print("✓ Deployed \(info?["id"] ?? "") (\(info?["kind"] ?? "static"))")
    print("  http://\(ip):8080/\(name)/")
    print("  http://\(name).lan:8080/   (with local DNS)")
}

/// Zips the *contents* of `directory`. A `manifest.json` next to `pocket.json` is included
/// when the output directory does not have one.
func makeZip(of directory: URL, to zip: URL, extraManifestFrom projectDir: URL, output: URL) throws {
    var source = directory
    let manifest = projectDir.appendingPathComponent("manifest.json")
    var staging: URL?
    if output != projectDir, FileManager.default.fileExists(atPath: manifest.path),
       !FileManager.default.fileExists(atPath: output.appendingPathComponent("manifest.json").path) {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-stage-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: output, to: temp)
        try FileManager.default.copyItem(at: manifest, to: temp.appendingPathComponent("manifest.json"))
        source = temp
        staging = temp
    }
    defer { if let staging { try? FileManager.default.removeItem(at: staging) } }
    #if os(macOS)
    try run("/usr/bin/ditto", ["-c", "-k", "--norsrc", source.path, zip.path])
    #else
    try run("/usr/bin/env", ["zip", "-qr", zip.path, ".", "-x", "node_modules/*", ".git/*"], in: source)
    #endif
}

func gitRevision(in directory: URL) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git", "rev-parse", "--short", "HEAD"]
    process.currentDirectoryURL = directory
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    let sha = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return sha.isEmpty ? nil : sha
}

func run(_ executable: String, _ arguments: [String], in directory: URL? = nil) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let directory { process.currentDirectoryURL = directory }
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw CLIError("\(([executable] + arguments).joined(separator: " ")) exited with \(process.terminationStatus)")
    }
}

func list() async throws {
    let data = try expectOK(try await api("GET", "/deployments"))
    guard let projects = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return printJSON(data) }
    if projects.isEmpty { print("No projects deployed yet."); return }
    for project in projects {
        let active = project["active"] as? [String: Any]
        let count = (project["deployments"] as? [Any])?.count ?? 0
        let name = (project["name"] as? String ?? "").padding(toLength: 20, withPad: " ", startingAt: 0)
        let kind = (active?["kind"] as? String ?? "-").padding(toLength: 14, withPad: " ", startingAt: 0)
        print("\(name) \(kind) \(active?["id"] as? String ?? "-")  (\(count) deployments)")
    }
}

func logs(_ args: Arguments) async throws {
    var after: UInt64 = 0
    let name = args.positional.first
    repeat {
        var path = "/logs?after=\(after)"
        if let name { path += "&name=\(name)" }
        let data = try expectOK(try await api("GET", path))
        if let lines = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for line in lines {
                let level = (line["level"] as? String ?? "").uppercased()
                print("[\(line["project"] as? String ?? "")] \(level) \(line["message"] as? String ?? "")")
                if let id = line["id"] as? UInt64 { after = max(after, id) } else if let id = line["id"] as? Int { after = max(after, UInt64(id)) }
            }
        }
        if args.flags.contains("f") || args.flags.contains("follow") {
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    } while args.flags.contains("f") || args.flags.contains("follow")
}

func env(_ args: Arguments) async throws {
    let sub = args.positional.first ?? "ls"
    guard args.positional.count >= 2 else { throw CLIError("usage: pocket env ls|set|rm <project> …") }
    let project = args.positional[1]
    let rest = Array(args.positional.dropFirst(2))
    switch sub {
    case "ls":
        printJSON(try expectOK(try await api("GET", "/projects/\(project)/env")))
    case "set":
        var values: [String: String] = [:]
        for pair in rest {
            guard let eq = pair.firstIndex(of: "=") else { throw CLIError("expected KEY=VALUE, got \(pair)") }
            values[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
        }
        let key = args.flags.contains("secret") ? "secrets" : "vars"
        let body = try JSONSerialization.data(withJSONObject: [key: values])
        printJSON(try expectOK(try await api("PUT", "/projects/\(project)/env", body: body)))
    case "rm":
        let body = try JSONSerialization.data(withJSONObject: ["remove": rest])
        printJSON(try expectOK(try await api("PUT", "/projects/\(project)/env", body: body)))
    default:
        throw CLIError("unknown env command \(sub)")
    }
}

func github(_ args: Arguments) async throws {
    guard let first = args.positional.first else {
        throw CLIError("usage: pocket github <project> owner/repo [--asset pocket.zip] [--every 5] [--token …] | pocket github sync <project>")
    }
    if first == "sync" {
        guard args.positional.count >= 2 else { throw CLIError("usage: pocket github sync <project>") }
        printJSON(try expectOK(try await api("POST", "/projects/\(args.positional[1])/github/sync", timeout: 600)))
        return
    }
    guard args.positional.count >= 2 else { throw CLIError("missing owner/repo") }
    var body: [String: Any] = ["repo": args.positional[1]]
    if let asset = args.options["asset"] { body["asset"] = asset }
    if let every = args.options["every"], let minutes = Int(every) { body["intervalMinutes"] = minutes }
    if let token = args.options["token"] { body["token"] = token }
    printJSON(try expectOK(try await api("PUT", "/projects/\(first)/github", body: try JSONSerialization.data(withJSONObject: body))))
}

let usage = """
pocket — deploy to Pocket Server running on an iPhone

  pocket login [--host <ip>:9000] [--token <token>]
  pocket deploy [dir] [--name <project>] [--label <text>] [--skip-build]
  pocket ls
  pocket rollback <project> [--to <deployment-id>]
  pocket rm <project>
  pocket logs [project] [-f]
  pocket env ls <project>
  pocket env set <project> KEY=VALUE… [--secret]
  pocket env rm <project> KEY…
  pocket github <project> owner/repo [--asset pocket.zip] [--every <minutes>] [--token <gh-token>]
  pocket github sync <project>
  pocket metrics

Environment: POCKET_HOST / POCKET_TOKEN override ~/.config/pocket/config.json
"""

// MARK: - Entry point

let raw = Array(CommandLine.arguments.dropFirst())
let command = raw.first ?? "help"
let args = Arguments(Array(raw.dropFirst()), flags: ["f", "follow", "secret", "skip-build"])

do {
    switch command {
    case "login": try await login(args)
    case "deploy": try await deploy(args)
    case "ls", "list": try await list()
    case "rollback":
        guard let name = args.positional.first else { throw CLIError("usage: pocket rollback <project> [--to <id>]") }
        var path = "/rollback?name=\(name)"
        if let to = args.options["to"] { path += "&to=\(to)" }
        printJSON(try expectOK(try await api("POST", path)))
    case "rm":
        guard let name = args.positional.first else { throw CLIError("usage: pocket rm <project>") }
        _ = try expectOK(try await api("DELETE", "/projects/\(name)"))
        print("Removed \(name)")
    case "logs": try await logs(args)
    case "env": try await env(args)
    case "github": try await github(args)
    case "metrics": printJSON(try expectOK(try await api("GET", "/metrics")))
    case "help", "--help", "-h": print(usage)
    default:
        print(usage)
        exit(2)
    }
} catch {
    fail(String(describing: error))
}

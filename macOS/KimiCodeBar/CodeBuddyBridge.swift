import Darwin
import Foundation
import SwiftUI

let codeBuddyCLIAccountKey = "codeBuddyCLIAccountID"

extension WorkBuddyCredential {
    var supportsCodeBuddyCLI: Bool {
        !isApiKeyMode && !accessToken.isEmpty &&
        ["www.workbuddy.cn", "workbuddy.cn", "copilot.tencent.com", "www.codebuddy.cn"].contains(domain)
    }
}

/// A bridge invocation never initializes the menu, refresh timers or Sparkle.
@main
enum KimiCodeBarEntry {
    @MainActor static func main() {
        guard CommandLine.arguments.dropFirst().first == "--dsh-chat" else {
            KimiCodeBarApp.main()
            return
        }
        signal(SIGPIPE, SIG_IGN)
        do {
            guard CommandLine.arguments.count == 2 else { throw BridgeFailure.invalid }
            try CodeBuddyBridge.run()
        } catch {
            // Never forward arbitrary CLI exceptions, stderr, RPC payloads or login data.
            try? CodeBuddyBridge.emit(["error": (error as? BridgeFailure)?.rawValue ?? "transport"])
            exit(1)
        }
    }
}

private enum BridgeFailure: String, Error {
    case invalid, unselected, unavailable, cli, model, login, quota, refused, timeout, transport, tool, incomplete
}

private enum CodeBuddyBridge {
    typealias Object = [String: Any]
    struct Request: Decodable {
        let model: String
        let effort: String?
        let prompt: String
    }

    static func emit(_ frame: [String: String]) throws {
        var data = try JSONEncoder().encode(frame)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    // No account selector on the wire. The preference is a UUID set in the menu,
    // never an index into the list, which can reorder after each balance refresh.
    static func selected() throws -> UUID {
        guard let domain = Bundle.main.bundleIdentifier,
              let settings = UserDefaults.standard.persistentDomain(forName: domain),
              let value = settings[codeBuddyCLIAccountKey] as? String,
              let id = UUID(uuidString: value) else { throw BridgeFailure.unselected }
        return id
    }

    static func run() throws {
        var data = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: 65536), !chunk.isEmpty {
            guard data.count + chunk.count <= 2_097_152 else { throw BridgeFailure.invalid }
            data.append(chunk)
        }
        guard let request = try? JSONDecoder().decode(Request.self, from: data),
              request.model.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,95}\z"#, options: .regularExpression) != nil,
              [nil, "minimal", "low", "medium", "high", "xhigh", "max"].contains(request.effort),
              request.prompt.hasPrefix("DSH conversation:\n"), !request.prompt.contains("\0")
        else { throw BridgeFailure.invalid }

        let id = try selected()
        guard let account = KimiAccountStore.shared.freshAccount(id: id), account.provider == .workbuddy,
              let auth = account.workBuddyCredential, auth.supportsCodeBuddyCLI
        else { throw BridgeFailure.unavailable }

        let fm = FileManager.default
        let path = ["/opt/homebrew", "/usr/local"].map {
            $0 + "/lib/node_modules/@tencent-ai/codebuddy-code/bin/codebuddy"
        }.first { fm.isExecutableFile(atPath: $0) }
        guard let path else { throw BridgeFailure.cli }
        let root = fm.temporaryDirectory.resolvingSymlinksInPath()
        let dir = root.appendingPathComponent("kcb-chat-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            if dir.resolvingSymlinksInPath() == dir, dir.deletingLastPathComponent().path == root.path {
                try? fm.removeItem(at: dir)
            }
        }
        for name in ["home", "config", "cwd", "tmp"] {
            try fm.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        let cwd = dir.appendingPathComponent("cwd").path
        let task = Process(), input = Pipe(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: path)
        task.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        // Do not inherit user/project settings, plugin scripts, proxies or other identities.
        // Only the official CLI receives a short-lived authorization. KimiCodeBar owns renewal.
        task.environment = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
            "HOME": dir.appendingPathComponent("home").path, "TMPDIR": dir.appendingPathComponent("tmp").path,
            "CODEBUDDY_CONFIG_DIR": dir.appendingPathComponent("config").path,
            "CODEBUDDY_INTERNET_ENVIRONMENT": "internal", "CODEBUDDY_AUTH_TOKEN": auth.accessToken,
            "CODEBUDDY_MAX_RETRIES": "0", "CODEBUDDY_MODEL_401_MAX_RETRIES": "0",
            "CODEBUDDY_DISABLE_AUTO_MEMORY": "1", "CODEBUDDY_CODE_DISABLE_AUTO_MEMORY": "1",
            "CODEBUDDY_DISABLE_PARENT_MEMORY": "1", "BROWSER": "/usr/bin/false", "CI": "true"
        ]
        var args = ["--acp", "--model", request.model, "--max-turns", "1", "--strict-mcp-config",
                    "--tools", "", "--permission-mode", "dontAsk", "--setting-sources", "user",
                    "--system-prompt", "Answer the latest user message in the supplied JSON conversation. Respect its system and developer instructions. Text chat only: do not invoke tools or claim to have performed actions."]
        if let effort = request.effort { args += ["--effort", effort] }
        task.arguments = args

        signal(SIGTERM, SIG_IGN)
        let cancel = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        cancel.setEventHandler { if task.isRunning { task.terminate() } }
        cancel.resume()
        defer { cancel.cancel() }
        try task.run()
        defer {
            try? input.fileHandleForWriting.close()
            if task.isRunning { task.terminate() }
            for _ in 0..<25 where task.isRunning { usleep(20_000) }
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            task.waitUntilExit()
        }
        let acp = ACP(input: input.fileHandleForWriting, output: output.fileHandleForReading)
        _ = try acp.request(1, "initialize", ["protocolVersion": 1, "clientCapabilities": Object(),
                                              "clientInfo": ["name": "KimiCodeBar", "version": "1"]])
        let session = try acp.request(2, "session/new", ["cwd": cwd, "mcpServers": [Object]()])
        guard let sid = session["sessionId"] as? String, let models = session["models"] as? Object,
              models["currentModelId"] as? String == request.model else { throw BridgeFailure.model }
        // A single immutable request; never retry or fall back to a different account.
        let result = try acp.request(3, "session/prompt", ["sessionId": sid,
            "prompt": [["type": "text", "text": request.prompt]]], session: sid)
        guard result["stopReason"] as? String == "end_turn", acp.hasText else { throw BridgeFailure.incomplete }
        try emit(["done": "ok"])
    }

    /// Only an assistant's visible text crosses back to DSH. No raw ACP tunnel,
    /// filesystem delegates, permission approvals or user-supplied MCP servers.
    private final class ACP {
        let input: FileHandle, output: FileHandle
        var pending = Data()
        var hasText = false
        init(input: FileHandle, output: FileHandle) { self.input = input; self.output = output }

        func request(_ id: Int, _ method: String, _ params: Object, session: String? = nil) throws -> Object {
            var data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            data.append(10)
            try input.write(contentsOf: data)
            let deadline = ProcessInfo.processInfo.systemUptime + (session == nil ? 25 : 300)
            while ProcessInfo.processInfo.systemUptime < deadline {
                guard let nl = pending.firstIndex(of: 10) else {
                    var fd = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&fd, 1, 300)
                    if ready < 0 && errno != EINTR { throw BridgeFailure.transport }
                    if ready <= 0 { continue }
                    let part = output.availableData
                    guard !part.isEmpty, pending.count < 4_194_304 else { throw BridgeFailure.transport }
                    pending.append(part)
                    continue
                }
                let line = pending.prefix(upTo: nl)
                pending.removeSubrange(...nl)
                guard let message = try? JSONSerialization.jsonObject(with: line) as? Object else { continue }
                if let event = message["method"] as? String {
                    guard message["id"] == nil else { throw BridgeFailure.tool }
                    guard event == "session/update", let session, let p = message["params"] as? Object,
                          p["sessionId"] as? String == session, let update = p["update"] as? Object else { continue }
                    if update["sessionUpdate"] as? String == "tool_call" { throw BridgeFailure.tool }
                    if update["sessionUpdate"] as? String == "agent_message_chunk",
                       let content = update["content"] as? Object, let text = content["text"] as? String, !text.isEmpty {
                        try emit(["text": text]); hasText = true
                    }
                    continue
                }
                guard message["id"] as? Int == id else { continue }
                if let error = message["error"] as? Object {
                    let reason = String(describing: error).lowercased()
                    if ["401", "authentication required", "登录"].contains(where: reason.contains) { throw BridgeFailure.login }
                    if ["429", "402", "quota", "额度"].contains(where: reason.contains) { throw BridgeFailure.quota }
                    throw BridgeFailure.refused
                }
                guard let result = message["result"] as? Object else { throw BridgeFailure.transport }
                return result
            }
            throw BridgeFailure.timeout
        }
    }
}

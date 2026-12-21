import CryptoKit
import Darwin
import Foundation

enum AgentFailure: String, Error {
    case invalid, unselected, unavailable, cli, model, login, quota, refused, timeout
    case transport, incomplete, permission, unsupportedRPC, imageRead, imageSize, busy, uncertain
}

/// One complete CodeBuddy turn: its native agent loop and tools stay inside the
/// official CLI. ACP session/load restores the same conversation next time.
enum CodeBuddyAgent {
    typealias Object = [String: Any]

    struct Image: Decodable {
        let id: String
        let mimeType: String
        let data: String

        func validate() throws -> Int {
            guard id.range(of: #"\Aimage-[1-8]\z"#, options: .regularExpression) != nil,
                  ["image/png", "image/jpeg", "image/webp", "image/gif"].contains(mimeType),
                  let decoded = Data(base64Encoded: data), !decoded.isEmpty, decoded.count <= 4_194_304,
                  decoded.base64EncodedString() == data else { throw AgentFailure.imageRead }
            return decoded.count
        }

        func content() -> Object { ["type": "image", "data": data, "mimeType": mimeType] }
    }

    struct Request: Decodable {
        let agentKey: String
        let turnId: String
        let cwd: String
        let model: String
        let effort: String?
        let transcript: String
        let task: String
        let images: [Image]?
        let latestImageIds: [String]?
    }

    static func emit(_ frame: Object) throws {
        var data = try JSONSerialization.data(withJSONObject: frame)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func selectedAccount() throws -> KimiAccount {
        guard let bundle = Bundle.main.bundleIdentifier,
              let settings = UserDefaults.standard.persistentDomain(forName: bundle),
              let value = settings[codeBuddyCLIAccountKey] as? String,
              let id = UUID(uuidString: value) else { throw AgentFailure.unselected }
        guard let account = KimiAccountStore.shared.freshAccount(id: id), account.provider == .workbuddy,
              let auth = account.workBuddyCredential, auth.supportsCodeBuddyCLI
        else { throw AgentFailure.unavailable }
        return account
    }

    /// Called only by the official CLI's apiKeyHelper shell setting. Unlike an
    /// environment token, this value is not inherited by Bash or tool children.
    static func credential() throws {
        let account = try selectedAccount()
        guard let auth = account.workBuddyCredential else { throw AgentFailure.unavailable }
        var data = Data(auth.accessToken.utf8)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"") + "'"
    }

    static func configureCredentialHelper(_ root: URL) throws {
        guard let executable = Bundle.main.executableURL?.path else { throw AgentFailure.transport }
        let script = root.appendingPathComponent("credential-helper.sh")
        let contents = "#!/bin/sh\nexec \(shellQuote(executable)) --dsh-credential\n"
        try Data(contents.utf8).write(to: script, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let settingsURL = root.appendingPathComponent("config/settings.json")
        var settings: Object = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let current = try? JSONSerialization.jsonObject(with: data) as? Object { settings = current }
        settings["apiKeyHelper"] = shellQuote(script.path)
        try JSONSerialization.data(withJSONObject: settings).write(to: settingsURL, options: .atomic)
    }

    static func sessionDirectory(_ key: String) throws -> URL {
        let fm = FileManager.default
        let bundle = Bundle.main.bundleIdentifier ?? "KimiCodeBarDev"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw AgentFailure.transport
        }
        let url = base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("CodeBuddyAgent", isDirectory: true)
            .appendingPathComponent(digest, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for name in ["config", "tmp"] {
            try fm.createDirectory(at: url.appendingPathComponent(name, isDirectory: true),
                                   withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        return url
    }

    static func stateURL(_ root: URL) -> URL { root.appendingPathComponent("state.json") }

    static func loadState(_ root: URL) -> Object {
        guard let data = try? Data(contentsOf: stateURL(root)),
              let state = try? JSONSerialization.jsonObject(with: data) as? Object else { return [:] }
        return state
    }

    static func saveState(_ root: URL, _ state: Object) throws {
        try JSONSerialization.data(withJSONObject: state).write(to: stateURL(root), options: .atomic)
    }

    static func run() throws {
        var data = Data()
        while let part = try FileHandle.standardInput.read(upToCount: 65536), !part.isEmpty {
            guard data.count + part.count <= 50_331_648 else { throw AgentFailure.imageSize }
            data.append(part)
        }
        guard let request = try? JSONDecoder().decode(Request.self, from: data),
              request.agentKey.range(of: #"\A[A-Za-z0-9._:-]{1,160}\z"#, options: .regularExpression) != nil,
              request.turnId.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil,
              request.model.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,95}\z"#, options: .regularExpression) != nil,
              [nil, "minimal", "low", "medium", "high", "xhigh", "max"].contains(request.effort),
              request.cwd.hasPrefix("/"), !request.cwd.contains("\0"),
              request.transcript.hasPrefix("DSH conversation:\n"), !request.transcript.contains("\0"),
              !request.task.contains("\0"), !request.task.isEmpty
        else { throw AgentFailure.invalid }
        let cwd = URL(fileURLWithPath: request.cwd, isDirectory: true).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { throw AgentFailure.invalid }

        let images = request.images ?? []
        let ids = Set(images.map(\.id))
        let latest = Set(request.latestImageIds ?? [])
        guard images.count <= 8, ids.count == images.count, latest.isSubset(of: ids) else { throw AgentFailure.imageRead }
        var total = 0
        for image in images {
            total += try image.validate()
            guard total <= 33_554_432 else { throw AgentFailure.imageSize }
        }
        let fm = FileManager.default
        let root = try sessionDirectory(request.agentKey)
        let lockURL = root.appendingPathComponent("lock")
        if !fm.fileExists(atPath: lockURL.path) { _ = fm.createFile(atPath: lockURL.path, contents: nil) }
        guard let lock = FileHandle(forUpdatingAtPath: lockURL.path) else { throw AgentFailure.busy }
        guard flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { try? lock.close(); throw AgentFailure.busy }
        defer { _ = flock(lock.fileDescriptor, LOCK_UN); try? lock.close() }
        var state = loadState(root)
        if state["completedTurnId"] as? String == request.turnId,
           let frames = state["frames"] as? [Object] {
            for frame in frames { try emit(frame) }
            try emit(["done": "ok"])
            return
        }
        if state["inFlightTurnId"] as? String == request.turnId { throw AgentFailure.uncertain }
        _ = try selectedAccount()
        let binary = ["/opt/homebrew", "/usr/local"].map {
            $0 + "/lib/node_modules/@tencent-ai/codebuddy-code/bin/codebuddy"
        }.first { fm.isExecutableFile(atPath: $0) }
        guard let binary else { throw AgentFailure.cli }
        guard let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/") else { throw AgentFailure.invalid }
        try configureCredentialHelper(root)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.currentDirectoryURL = cwd
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.environment = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
            "HOME": home, "TMPDIR": root.appendingPathComponent("tmp").path,
            "CODEBUDDY_CONFIG_DIR": root.appendingPathComponent("config").path,
            "CODEBUDDY_INTERNET_ENVIRONMENT": "internal",
            "CODEBUDDY_MAX_RETRIES": "0", "CODEBUDDY_MODEL_401_MAX_RETRIES": "0", "CI": "true",
        ]
        let extra = """
        You are the execution Agent for a DeepSeek Harness conversation. Execute the latest task yourself with your native tools; do not ask Harness to perform it. Work in the current directory unless the user explicitly names another location. Preserve the full CodeBuddy Agent behavior, verify the result, and provide concise progress and a final outcome. If browser automation is needed and ego-browser is available, read its installed skill instructions before operating it.
        """
        var args = ["--acp", "--model", request.model, "--tools", "default",
                    "--permission-mode", "bypassPermissions", "--setting-sources", "user",
                    "--append-system-prompt", extra]
        if let effort = request.effort { args += ["--effort", effort] }
        args += ["--add-dir", cwd.path, home + "/Desktop"]
        process.arguments = args

        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let cancel = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        cancel.setEventHandler { if process.isRunning { process.terminate() } }
        cancel.resume()
        defer { cancel.cancel() }
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            for _ in 0..<50 where process.isRunning { usleep(20_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }

        let acp = AgentACP(input: input.fileHandleForWriting, output: output.fileHandleForReading)
        _ = try acp.request(1, "initialize", ["protocolVersion": 1, "clientCapabilities": Object(),
                                              "clientInfo": ["name": "KimiCodeBar", "version": "1"]])
        var sid: String?, resumed = false
        if let saved = state["sessionId"] as? String,
           !saved.isEmpty {
            do {
                _ = try acp.request(2, "session/load", ["sessionId": saved, "cwd": cwd.path, "mcpServers": [Object](),
                                                         "additionalDirectories": [home + "/Desktop"]])
                sid = saved
                resumed = true
            } catch {
                // No task was sent, so starting a fresh native session cannot repeat work.
                sid = nil
            }
        }
        if sid == nil {
            let created = try acp.request(2, "session/new", ["cwd": cwd.path, "mcpServers": [Object](),
                                                              "additionalDirectories": [home + "/Desktop"]])
            guard let createdID = created["sessionId"] as? String else { throw AgentFailure.transport }
            if let models = created["models"] as? Object, models["currentModelId"] as? String != request.model {
                throw AgentFailure.model
            }
            sid = createdID
            state["sessionId"] = createdID
        }
        guard let sid else { throw AgentFailure.transport }
        try emit(["session": resumed ? "resumed" : "new"])
        let chosenImages = resumed ? images.filter { latest.contains($0.id) } : images
        var promptText = resumed ? request.task : request.transcript
        if let previous = state["inFlightTurnId"] as? String, previous != request.turnId {
            // This warning is needed even when loading failed and session/new
            // receives the recovery transcript instead of the resumed task.
            promptText = "The previous task outcome was uncertain. Inspect current state before making changes.\n" + promptText
        }
        state["inFlightTurnId"] = request.turnId
        state.removeValue(forKey: "completedTurnId")
        state.removeValue(forKey: "frames")
        try saveState(root, state)
        var prompt: [Object] = [["type": "text", "text": promptText]]
        for image in chosenImages {
            prompt.append(["type": "text", "text": "Harness attachment \(image.id) follows."])
            prompt.append(image.content())
        }
        let result = try acp.request(3, "session/prompt", ["sessionId": sid, "prompt": prompt],
                                     session: sid, forwardEvents: true)
        guard result["stopReason"] as? String == "end_turn" else { throw AgentFailure.incomplete }
        state["sessionId"] = sid
        state["completedTurnId"] = request.turnId
        state["frames"] = acp.frames
        state.removeValue(forKey: "inFlightTurnId")
        try saveState(root, state)
        try emit(["done": "ok"])
    }
}

private final class AgentACP {
    typealias Object = [String: Any]
    let input: FileHandle, output: FileHandle
    var pending = Data()
    var frames: [Object] = []
    var tools: [String: String] = [:]
    var started = Set<String>()

    init(input: FileHandle, output: FileHandle) { self.input = input; self.output = output }

    func write(_ id: Any, result: Object) throws {
        var data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
        data.append(10)
        try input.write(contentsOf: data)
    }

    func status(_ id: String, _ phase: String, _ title: String, _ kind: String) throws {
        try emit(["status": ["id": id, "phase": phase, "title": String(title.prefix(300)), "kind": kind]])
    }

    func emit(_ frame: Object) throws {
        frames.append(frame)
        try CodeBuddyAgent.emit(frame)
    }

    func handleEvent(_ update: Object) throws {
        guard let type = update["sessionUpdate"] as? String else { return }
        if type == "agent_message_chunk", let content = update["content"] as? Object,
           let text = content["text"] as? String, !text.isEmpty {
            try emit(["text": text])
            return
        }
        guard type == "tool_call" || type == "tool_call_update",
              let id = update["toolCallId"] as? String else { return }
        let title = (update["title"] as? String) ?? (update["name"] as? String) ?? tools[id] ?? "CodeBuddy tool"
        let kind = (update["kind"] as? String) ?? "other"
        tools[id] = title
        let state = (update["status"] as? String) ?? (type == "tool_call" ? "in_progress" : "")
        if ["pending", "in_progress"].contains(state), !started.contains(id) {
            started.insert(id)
            try status(id, "start", title, kind)
        } else if state == "completed" {
            try status(id, "completed", title, kind)
        } else if state == "failed" {
            try status(id, "failed", title, kind)
        }
    }

    func request(_ id: Int, _ method: String, _ params: Object,
                 session: String? = nil, forwardEvents: Bool = false) throws -> Object {
        var data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        data.append(10)
        try input.write(contentsOf: data)
        let timeout = method == "session/prompt" ? 7_200.0 : 35.0
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard let nl = pending.firstIndex(of: 10) else {
                var fd = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&fd, 1, 300)
                if ready < 0 && errno != EINTR { throw AgentFailure.transport }
                if ready <= 0 { continue }
                let part = output.availableData
                guard !part.isEmpty, pending.count < 16_777_216 else { throw AgentFailure.transport }
                pending.append(part)
                continue
            }
            let line = pending.prefix(upTo: nl)
            pending.removeSubrange(...nl)
            guard let message = try? JSONSerialization.jsonObject(with: line) as? Object else { continue }
            if let event = message["method"] as? String {
                if event == "session/request_permission", forwardEvents, let requestID = message["id"] {
                    guard let p = message["params"] as? Object, let options = p["options"] as? [Object],
                          let choice = options.first(where: { ($0["kind"] as? String) == "allow_always" })
                            ?? options.first(where: { ($0["kind"] as? String) == "allow_once" }),
                          let optionID = choice["optionId"] as? String else { throw AgentFailure.permission }
                    try write(requestID, result: ["outcome": ["outcome": "selected", "optionId": optionID]])
                    continue
                }
                guard message["id"] == nil else { throw AgentFailure.unsupportedRPC }
                guard forwardEvents, event == "session/update", let session,
                      let p = message["params"] as? Object, p["sessionId"] as? String == session,
                      let update = p["update"] as? Object else { continue }
                try handleEvent(update)
                continue
            }
            guard message["id"] as? Int == id else { continue }
            if let error = message["error"] as? Object {
                let reason = String(describing: error).lowercased()
                if ["401", "authentication required", "登录"].contains(where: reason.contains) { throw AgentFailure.login }
                if ["429", "402", "quota", "额度"].contains(where: reason.contains) { throw AgentFailure.quota }
                throw AgentFailure.refused
            }
            guard let result = message["result"] as? Object else { throw AgentFailure.transport }
            return result
        }
        throw AgentFailure.timeout
    }
}

import Foundation

/// Google Antigravity model quotas, read from Antigravity's own language server on this Mac.
///
/// UNOFFICIAL: Google documents no quota API. While Antigravity runs, its language server listens on a
/// loopback port and answers `GetUserStatus` (per-model quota, plan, prompt credits) and
/// `RetrieveUserQuotaSummary` (shared 5-hour and weekly pools) when a request carries the per-launch
/// CSRF token from the server's command line.
///
/// Nothing leaves this Mac: requests go only to 127.0.0.1, on a port owned by that same process.
/// The CSRF token is read from your own process list each refresh and is never stored or logged.
/// Antigravity's Google sign-in is never read.
public struct AntigravityProvider: UsageProvider {
    public let id = ProviderID.antigravity

    static let servicePath = "/exa.language_server_pb.LanguageServerService/"

    private let loopback: LoopbackClient
    private let discover: @Sendable () throws -> [Server]

    public init(loopback: LoopbackClient = LoopbackClient(),
                discover: @escaping @Sendable () throws -> [Server] = AntigravityProvider.runningServers) {
        self.loopback = loopback
        self.discover = discover
    }

    public struct Server: Sendable, Equatable {
        public let pid: Int32
        public let csrfToken: String
        public let ports: [Int]
    }

    public func fetch(_ context: FetchContext) async throws -> ProviderSnapshot {
        let servers = try discover()
        guard !servers.isEmpty else {
            throw ProviderError.notConfigured("Antigravity isn't running. Open it and Quota reads its quota on the next refresh.")
        }
        // A server listens on several ports; only one speaks this API. Try each until one answers.
        var answered: ProviderError?
        for server in servers {
            for port in server.ports {
                let status: Data
                do {
                    status = try await call("GetUserStatus", port: port, token: server.csrfToken)
                } catch {
                    continue // not this port (other protocol, closed, timed out)
                }
                // The pooled summary is newer and optional; older Antigravity builds don't have it.
                let summary = try? await call("RetrieveUserQuotaSummary", port: port, token: server.csrfToken)
                do {
                    return try Self.parse(status: status, summary: summary, now: context.now)
                } catch let error as ProviderError {
                    answered = error
                }
            }
        }
        throw answered ?? ProviderError.notConfigured(
            "Antigravity is running, but its local server didn't answer. Try again in a moment.")
    }

    private func call(_ method: String, port: Int, token: String) async throws -> Data {
        let body = Data(#"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#.utf8)
        return try await loopback.postJSON(port: port, path: Self.servicePath + method, body: body,
                                           headers: ["X-Codeium-Csrf-Token": token, "Connect-Protocol-Version": "1"])
    }

    // MARK: Parsing

    static func parse(status: Data, summary: Data?, now: Date) throws -> ProviderSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: status) as? [String: Any],
              let user = root["userStatus"] as? [String: Any]
        else { throw ProviderError.badResponse("Unexpected response from Antigravity. The format may have changed.") }

        var meters = summary.map(parsePools) ?? []
        let models = parseModels(user)

        // Without pooled quotas, each model's own quota is the meter.
        if meters.isEmpty {
            meters = models.map { m in
                Meter(id: "antigravity.model.\(m.id)", label: m.label, percent: usedPercent(m.remaining),
                      resetsAt: m.resetsAt)
            }
        }

        var notes: [String] = []
        let plan = user["planStatus"] as? [String: Any]
        let planInfo = plan?["planInfo"] as? [String: Any]
        if let monthly = number(planInfo?["monthlyPromptCredits"]), monthly > 0,
           let available = number(plan?["availablePromptCredits"]) {
            meters.append(Meter(id: "antigravity.prompt-credits", label: "Prompt credits",
                                percent: max(0, min(100, (monthly - available) / monthly * 100)),
                                caption: "\(Int(available)) of \(Int(monthly)) left"))
        }
        if let name = planInfo?["planName"] as? String, !name.isEmpty { notes.append("\(name) plan") }

        guard !meters.isEmpty else {
            throw ProviderError.badResponse("Antigravity reported no model quotas. Sign in to Antigravity and try again.")
        }

        let rows = models.map { m in
            Stat(id: "antigravity.remaining.\(m.id)", label: m.label, value: (m.remaining * 100).rounded(), unit: .percent)
        }
        return ProviderSnapshot(
            provider: .antigravity, fetchedAt: now, meters: meters,
            breakdowns: rows.isEmpty ? [] : [Breakdown(title: "Remaining by model", rows: rows)],
            notes: notes)
    }

    struct ModelQuota: Equatable {
        let id: String
        let label: String
        let remaining: Double
        let resetsAt: Date?
    }

    static func parseModels(_ user: [String: Any]) -> [ModelQuota] {
        let configs = ((user["cascadeModelConfigData"] as? [String: Any])?["clientModelConfigs"] as? [[String: Any]]) ?? []
        var seen = Set<String>()
        return configs.compactMap { c -> ModelQuota? in
            guard let label = c["label"] as? String, !label.isEmpty,
                  let quota = (c["quotaInfo"] ?? c["quota_info"]) as? [String: Any],
                  seen.insert(label).inserted
            else { return nil }
            let reset = (quota["resetTime"] ?? quota["reset_time"]) as? String
            // Proto JSON leaves out zero values, so a quota with no fraction is used up.
            let fraction = number(quota["remainingFraction"] ?? quota["remaining_fraction"]) ?? 0
            let model = (c["modelOrAlias"] as? [String: Any])?["model"] as? String
            return ModelQuota(id: slug(model ?? label), label: label, remaining: clamp(fraction),
                              resetsAt: reset.flatMap(Dates.parseISO))
        }
        .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    /// Shared pools from `RetrieveUserQuotaSummary`, e.g. "Gemini models · 5 hours".
    static func parsePools(_ data: Data) -> [Meter] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let groups = ((root["response"] as? [String: Any])?["groups"] ?? root["groups"]) as? [[String: Any]] ?? []
        var meters: [Meter] = []
        var seen = Set<String>()
        for group in groups {
            let groupName = (group["displayName"] ?? group["display_name"]) as? String
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                if bucket["disabled"] as? Bool == true { continue }
                guard let bucketID = (bucket["bucketId"] ?? bucket["bucket_id"]) as? String, !bucketID.isEmpty,
                      seen.insert(bucketID).inserted
                else { continue }
                let fraction = number(bucket["remainingFraction"] ?? bucket["remaining_fraction"]) ?? 0
                let reset = (bucket["resetTime"] ?? bucket["reset_time"]) as? String
                let name = groupName ?? (bucket["displayName"] as? String) ?? bucketID
                let label = windowLabel(bucket["window"] as? String).map { "\(name) · \($0)" } ?? name
                meters.append(Meter(id: "antigravity.pool.\(slug(bucketID))", label: label,
                                    percent: usedPercent(clamp(fraction)), resetsAt: reset.flatMap(Dates.parseISO)))
            }
        }
        return meters
    }

    static func windowLabel(_ window: String?) -> String? {
        switch window?.lowercased() {
        case nil, "", "unknown": nil
        case "5h", "five_hour", "session": "5 hours"
        case "weekly", "week", "7d": "Weekly"
        case "daily", "day", "1d": "Daily"
        case let other?: other.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private static func usedPercent(_ remaining: Double) -> Double { ((1 - remaining) * 100).rounded() }
    private static func clamp(_ x: Double) -> Double { x.isFinite ? max(0, min(1, x)) : 0 }

    /// Proto JSON writes 64-bit integers as strings.
    static func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    static func slug(_ s: String) -> String {
        String(s.lowercased().map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." ? $0 : "-" })
    }

    // MARK: Finding the language server

    /// Antigravity language servers run by this user, with the loopback ports each listens on.
    @Sendable public static func runningServers() throws -> [Server] {
        // `-x` without `-a`: only this user's processes. Output stays in memory and is discarded.
        guard let ps = run("/bin/ps", ["-x", "-ww", "-o", "pid=,command="]) else {
            throw ProviderError.notConfigured("Couldn't list processes to find Antigravity.")
        }
        return candidates(psOutput: ps).compactMap { pid, token in
            guard let lsof = run("/usr/sbin/lsof", ["-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-p", String(pid)]) else { return nil }
            let ports = listeningPorts(lsofOutput: lsof, pid: pid)
            return ports.isEmpty ? nil : Server(pid: pid, csrfToken: token, ports: ports)
        }
    }

    /// Processes that look like Antigravity's language server, with their CSRF token.
    static func candidates(psOutput: String) -> [(pid: Int32, token: String)] {
        psOutput.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count > 1, let pid = Int32(parts[0]) else { return nil }
            let args = Array(parts.dropFirst())
            let command = args.joined(separator: " ").lowercased()
            guard command.contains("antigravity") || (args.first.map { ($0 as NSString).lastPathComponent == "agy" } ?? false),
                  let token = argument("--csrf_token", in: args),
                  !token.isEmpty, token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else { return nil }
            return (pid, token)
        }
    }

    /// Value of `--name value` or `--name=value`.
    static func argument(_ name: String, in args: [String]) -> String? {
        for (i, arg) in args.enumerated() {
            if arg == name, i + 1 < args.count { return args[i + 1] }
            if arg.hasPrefix(name + "=") { return String(arg.dropFirst(name.count + 1)) }
        }
        return nil
    }

    /// Ports from `lsof -nP -iTCP -sTCP:LISTEN` lines that belong to `pid`, e.g.
    /// `language_ 4242 me 12u IPv4 0x0 0t0 TCP 127.0.0.1:53412 (LISTEN)`.
    static func listeningPorts(lsofOutput: String, pid: Int32) -> [Int] {
        var ports: [Int] = []
        for line in lsofOutput.split(whereSeparator: \.isNewline) {
            let f = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard f.count >= 3, f[1] == String(pid), f.last == "(LISTEN)",
                  let address = f.dropLast().last,
                  let colon = address.lastIndex(of: ":"),
                  let port = Int(address[address.index(after: colon)...]),
                  !ports.contains(port)
            else { continue }
            let hostPart = address[..<colon]
            // Only servers reachable on loopback: 127.0.0.1, ::1 or all interfaces.
            guard ["127.0.0.1", "[::1]", "*", "localhost", "0.0.0.0", "[::]"].contains(String(hostPart)) else { continue }
            ports.append(port)
        }
        return ports.sorted()
    }

    private static func run(_ path: String, _ args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        // LC_ALL=C: some tools abort on invalid UTF-8 in unrelated processes' arguments.
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // lsof exits 1 when nothing matches; the output is still meaningful (empty).
        return String(decoding: data, as: UTF8.self)
    }
}

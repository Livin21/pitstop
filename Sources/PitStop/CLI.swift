import Foundation

/// Command-line modes for shells and scripts (`pitstop --check --json`,
/// `pitstop --switch <email|soonest-reset>`). Parsing and the soonest-reset
/// choice are pure so they can be tested without a keychain.
enum CLI {
    /// Posted (distributed) after a CLI switch so a running menu bar app
    /// refreshes and shows the new active account.
    static let refreshNotification = Notification.Name("dev.livin.pitstop.refresh")

    enum Command: Equatable {
        case checkJSON
        case switchTo(String)          // an email, or "soonest-reset"
        case usageError(String)
    }

    /// nil = not a CLI command handled here (plain `--check`, `--preview`, or
    /// no flags: the existing paths take over).
    static func parse(_ args: [String]) -> Command? {
        let rest = Array(args.dropFirst())
        if let i = rest.firstIndex(of: "--switch") {
            guard i + 1 < rest.count, !rest[i + 1].hasPrefix("--") else {
                return .usageError("--switch needs an email or 'soonest-reset'")
            }
            return .switchTo(rest[i + 1])
        }
        if rest.contains("--check") && rest.contains("--json") { return .checkJSON }
        if rest.contains("--json") { return .usageError("--json only works with --check") }
        return nil
    }

    static let soonestReset = "soonest-reset"

    // MARK: - soonest-reset

    struct Candidate: Equatable {
        var email: String
        var isActive: Bool
        var fiveHourUsed: Double?      // nil = no 5-hour limit or unknown
        var weeklyUsed: Double?
        var weeklyResetsAt: Date?
        var error: String?
    }

    /// The saved account whose weekly limit resets soonest, among those that
    /// are not at their 5-hour or weekly limit (>= 100%), have usable data and
    /// a known weekly reset. Ties go to the active account (no switch needed),
    /// then the alphabetically first email. nil when nothing qualifies.
    static func chooseSoonestReset(_ accounts: [Candidate]) -> Candidate? {
        accounts
            .filter { c in
                c.error == nil
                    && (c.fiveHourUsed ?? 0) < 100
                    && (c.weeklyUsed ?? 0) < 100
                    && c.weeklyResetsAt != nil
            }
            .min { a, b in
                if a.weeklyResetsAt! != b.weeklyResetsAt! { return a.weeklyResetsAt! < b.weeklyResetsAt! }
                if a.isActive != b.isActive { return a.isActive }
                return a.email.lowercased() < b.email.lowercased()
            }
    }

    // MARK: - Usage fetch (shared by --check --json and soonest-reset)

    struct Row {
        var profile: Profile
        var isActive: Bool
        var report: UsageReport?
        var error: String?
    }

    static func fetchRows(_ store: ProfileStore, active: String?) async -> [Row] {
        var rows: [Row] = []
        for profile in store.profiles {
            let isActive = profile.email == active
            do {
                guard let stored = try await store.blob(for: profile.email, isActive: isActive) else {
                    rows.append(Row(profile: profile, isActive: isActive, report: nil,
                                    error: "no stored credentials"))
                    continue
                }
                var creds = try CredentialBlob.parse(stored.data)
                if creds.isExpired, let rt = creds.refreshToken {
                    let fresh = try await UsageAPI.refresh(refreshToken: rt)
                    let patched = try CredentialBlob.patching(
                        stored.data, accessToken: fresh.accessToken,
                        refreshToken: fresh.refreshToken, expiresAtMs: fresh.expiresAtMs)
                    try await store.storeRefreshedBlob(patched, email: profile.email,
                                                       source: stored.source)
                    creds.accessToken = fresh.accessToken
                }
                let report = try await UsageAPI.fetchUsage(accessToken: creds.accessToken)
                rows.append(Row(profile: profile, isActive: isActive, report: report, error: nil))
            } catch {
                rows.append(Row(profile: profile, isActive: isActive, report: nil,
                                error: error.localizedDescription))
            }
        }
        return rows
    }

    static func candidates(_ rows: [Row]) -> [Candidate] {
        rows.map {
            Candidate(email: $0.profile.email, isActive: $0.isActive,
                      fiveHourUsed: $0.report?.noFiveHourLimit == true ? nil : $0.report?.fiveHour?.utilization,
                      weeklyUsed: $0.report?.sevenDay?.utilization,
                      weeklyResetsAt: $0.report?.sevenDay?.resetsAt,
                      error: $0.error)
        }
    }

    // MARK: - --check --json

    static func iso(_ d: Date?) -> Any {
        guard let d else { return NSNull() }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    static func window(_ w: UsageWindow?, noLimit: Bool = false) -> Any {
        if noLimit { return ["no_limit": true] as [String: Any] }
        guard let w else { return NSNull() }
        return ["used_percent": w.utilization as Any? ?? NSNull(),
                "resets_at": iso(w.resetsAt)] as [String: Any]
    }

    static func json(rows: [Row], active: String?) throws -> String {
        let accounts: [[String: Any]] = rows.map { r in
            [
                "email": r.profile.email,
                "active": r.isActive,
                "plan": r.profile.planLabel,
                "five_hour": window(r.report?.fiveHour, noLimit: r.report?.noFiveHourLimit == true),
                "weekly": window(r.report?.sevenDay),
                "error": r.error as Any? ?? NSNull(),
            ]
        }
        let root: [String: Any] = ["active": active as Any? ?? NSNull(), "accounts": accounts]
        let data = try JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Runner

    static func fail(_ msg: String, code: Int32 = 1) -> Never {
        FileHandle.standardError.write(Data((msg.replacingOccurrences(of: "\n", with: " ") + "\n").utf8))
        exit(code)
    }

    /// Runs the command and exits the process.
    static func run(_ command: Command) -> Never {
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            switch command {
            case .usageError(let m): fail(m)
            case .checkJSON: await runCheckJSON()
            case .switchTo(let target): await runSwitch(target)
            }
        }
        semaphore.wait()
        exit(0)
    }

    private static func runCheckJSON() async {
        let store = ProfileStore()
        do { try await store.captureCurrent() } catch {
            FileHandle.standardError.write(Data("capture failed: \(error.localizedDescription)\n".utf8))
        }
        store.load()
        let active = ClaudeConfig.activeEmail()
        let rows = await fetchRows(store, active: active)
        do { print(try json(rows: rows, active: active)) } catch {
            fail("couldn't encode JSON: \(error.localizedDescription)")
        }
    }

    private static func runSwitch(_ target: String) async {
        let store = ProfileStore()
        store.load()
        let active = ClaudeConfig.activeEmail()
        var email = target

        if target.lowercased() == soonestReset {
            do { try await store.captureCurrent() } catch {
                fail("capture failed: \(error.localizedDescription)")
            }
            store.load()
            let rows = await fetchRows(store, active: active)
            guard let pick = chooseSoonestReset(candidates(rows)) else {
                fail("no saved account is below its 5-hour and weekly limits with a known weekly reset")
            }
            let reset = pick.weeklyResetsAt.map { Format.reset($0) } ?? ""
            print("chose \(pick.email): weekly \(Format.percent(pick.weeklyUsed)) used, \(reset) "
                  + "— the soonest weekly reset among accounts below their limits, so its headroom is lost first")
            email = pick.email
        } else if let match = store.profiles.first(where: { $0.email.lowercased() == target.lowercased() }) {
            email = match.email
        } else if active?.lowercased() != target.lowercased() {
            fail("unknown account: \(target)", code: 2)
        } else {
            email = active!
        }

        if active?.lowercased() == email.lowercased() {
            print("\(email) is already the active Claude Code account")
            return
        }
        do {
            try await store.switchTo(email: email)
        } catch {
            fail("couldn't switch to \(email): \(error.localizedDescription)")
        }
        DistributedNotificationCenter.default().postNotificationName(
            refreshNotification, object: nil, userInfo: nil, deliverImmediately: true)
        Thread.sleep(forTimeInterval: 0.3)
        print("switched to \(email)")
    }
}

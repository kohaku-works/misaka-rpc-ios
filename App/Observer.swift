import Foundation
import Network
import UIKit
import UserNotifications
import CryptoKit
import Darwin

// v10 observer role (50061): LAN-side independent observation point.
// Allowlist-only probes. No arbitrary URL/host/port from requests,
// no proxying, no LAN scanning. Inference tasks are untouched.
// Default disabled (50060 stays a generation worker); enable per device
// via {"task":"observer_enable","enabled":true} or observer_config.json.

struct ObserverTarget: Codable {
    var id: String
    var kind: String          // tcp | http_get | dns | https
    var host: String
    var port: Int? = nil
    var path: String? = nil
    var marker: String? = nil
}

struct ObserverConfig: Codable {
    var enabled: Bool = false
    var intervalSec: Int = 600
    var allowlistVersion: String = "lan-20261224-1"
    var targets: [ObserverTarget] = ObserverConfig.defaultTargets

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        intervalSec = try c.decodeIfPresent(Int.self, forKey: .intervalSec) ?? 600
        allowlistVersion = try c.decodeIfPresent(String.self, forKey: .allowlistVersion)
            ?? "lan-20261224-1"
        targets = try c.decodeIfPresent([ObserverTarget].self, forKey: .targets)
            ?? ObserverConfig.defaultTargets
    }

    // Measured 2026-12-24: desktop 192.168.0.7, notebook 192.168.0.5,
    // gateway/DNS 192.168.0.1 (DHCP; override via Documents/observer_config.json
    // if addresses move). Notebook Ollama listens on 0.0.0.0:11434 but its
    // firewall currently admits Tailscale range only, so the LAN probe is
    // expected to fail until a rule scoped to this phone's LAN address exists.
    static let defaultTargets: [ObserverTarget] = [
        ObserverTarget(id: "router", kind: "tcp", host: "192.168.0.1", port: 80),
        ObserverTarget(id: "desktop_ssh", kind: "tcp", host: "192.168.0.7", port: 22),
        ObserverTarget(id: "notebook_ollama", kind: "http_get",
                       host: "192.168.0.5", port: 11434, path: "/api/version"),
        ObserverTarget(id: "dns_official", kind: "dns",
                       host: "kohaku-works.pages.dev"),
        ObserverTarget(id: "https_official", kind: "https",
                       host: "https://kohaku-works.pages.dev/",
                       marker: "KOHAKU"),
        ObserverTarget(id: "https_hanshin", kind: "https",
                       host: "https://hanshin-local.pages.dev/"),
    ]
}

final class Observer {
    static let shared = Observer()
    // Serial queue only for lightweight state callbacks (NWPathMonitor).
    // Probe work and NWConnection callbacks must never run on it: tcpProbe
    // blocks its caller on a semaphore, so sharing this queue would starve
    // stateUpdateHandler and make every LAN target time out (build 10 bug).
    private let queue = DispatchQueue(label: "misaka.observer")
    private let probeQueue = DispatchQueue(label: "misaka.observer.probes",
                                           attributes: .concurrent)
    private let connectionQueue = DispatchQueue(label: "misaka.observer.connections",
                                                attributes: .concurrent)
    private var timer: DispatchSourceTimer?
    private var running = false
    private let lock = NSLock()
    private let ringLock = NSLock()
    private var pathMonitor: NWPathMonitor?
    private var lastPath: NWPath?
    private(set) var config: ObserverConfig
    private(set) var lastRunAt: Date?
    private(set) var lastSummaryText: String = "observer: not run yet"
    private var indirectSummary: [String: Any]?
    private var indirectReceivedAt: Date?

    private var documentsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var ringURL: URL { documentsDir.appendingPathComponent("probe_ring.jsonl") }
    private var configURL: URL { documentsDir.appendingPathComponent("observer_config.json") }

    private init() {
        var cfg = ObserverConfig()
        let url = FileManager.default.urls(for: .documentDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("observer_config.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(ObserverConfig.self, from: data) {
            cfg = decoded
        }
        // Persisted per-device toggle wins over file default.
        if UserDefaults.standard.object(forKey: "observer_enabled") != nil {
            cfg.enabled = UserDefaults.standard.bool(forKey: "observer_enabled")
        }
        cfg.intervalSec = min(900, max(300, cfg.intervalSec))
        config = cfg
        UIDevice.current.isBatteryMonitoringEnabled = true
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in self?.lastPath = path }
        monitor.start(queue: queue)
        pathMonitor = monitor
        if cfg.enabled { startTimer() }
    }

    // MARK: - enable / timer

    func setEnabled(_ enabled: Bool) {
        config.enabled = enabled
        UserDefaults.standard.set(enabled, forKey: "observer_enabled")
        if enabled {
            requestNotificationPermission()
            startTimer()
        } else {
            timer?.cancel(); timer = nil
        }
    }

    private func startTimer() {
        timer?.cancel()
        // runProbe blocks until the run finishes (up to 8s); keep that off
        // the serial state queue so path updates are not starved.
        let t = DispatchSource.makeTimerSource(queue: probeQueue)
        t.schedule(deadline: .now() + 10,
                   repeating: .seconds(config.intervalSec), leeway: .seconds(30))
        t.setEventHandler { [weak self] in _ = self?.runProbe(profile: "lan_core+internet_core", runId: nil) }
        t.resume()
        timer = t
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: - telemetry

    func telemetry() -> [String: Any] {
        let device = UIDevice.current
        let battery = device.batteryLevel
        let state: String
        switch device.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "unplugged"
        default: state = "unknown"
        }
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        var network = "unknown"
        var expensive = false
        var constrained = false
        if let path = lastPath {
            network = path.status == .satisfied
                ? (path.usesInterfaceType(.wifi) ? "wifi"
                   : path.usesInterfaceType(.cellular) ? "cellular" : "other")
                : "unsatisfied"
            expensive = path.isExpensive
            constrained = path.isConstrained
        }
        var freeBytes: Int64 = -1
        if let values = try? documentsDir.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            freeBytes = capacity
        }
        return [
            "battery_level": battery >= 0 ? Double(battery) : NSNull(),
            "battery_state": state,
            "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "thermal_state": thermal,
            "network": network,
            "expensive_network": expensive,
            "constrained_network": constrained,
            "free_bytes": freeBytes,
            "uptime_sec": Int(ProcessInfo.processInfo.systemUptime),
            "os_version": device.systemVersion,
        ]
    }

    private func guardReason(_ tele: [String: Any]) -> String? {
        let thermal = tele["thermal_state"] as? String ?? ""
        if thermal == "serious" || thermal == "critical" { return "thermal_\(thermal)" }
        if tele["low_power_mode"] as? Bool == true { return "low_power_mode" }
        let level = tele["battery_level"] as? Double ?? 1.0
        let charging = ["charging", "full"].contains(tele["battery_state"] as? String ?? "")
        if level < 0.30 && !charging { return "battery_low_unplugged" }
        return nil
    }

    // MARK: - probes (each capped at 2s)

    private func tcpProbe(_ target: ObserverTarget) -> [String: Any] {
        let started = Date()
        let conn = NWConnection(host: NWEndpoint.Host(target.host),
                                port: NWEndpoint.Port(rawValue: UInt16(target.port ?? 80))!,
                                using: .tcp)
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any] = ["id": target.id, "kind": target.kind]
        var finished = false
        let finishLock = NSLock()
        let finish: ([String: Any]) -> Void = { extra in
            finishLock.lock()
            if finished { finishLock.unlock(); return }
            finished = true
            for (k, v) in extra { result[k] = v }
            result["elapsed_ms"] = Int(Date().timeIntervalSince(started) * 1000)
            finishLock.unlock()
            conn.cancel()
            sem.signal()
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if target.kind == "http_get" {
                    let req = "GET \(target.path ?? "/") HTTP/1.0\r\nHost: \(target.host)\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(req.utf8), completion: .contentProcessed { _ in
                        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                            let status = text.split(separator: " ").dropFirst().first
                                .flatMap { Int($0) } ?? 0
                            finish(["state": status == 200 ? "ok" : "degraded",
                                    "http_status": status,
                                    "version_present": text.contains("version")])
                        }
                    })
                } else if target.id == "desktop_ssh" {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { data, _, _, _ in
                        let banner = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        finish(["state": "ok", "ssh_banner": banner.hasPrefix("SSH-")])
                    }
                } else {
                    finish(["state": "ok"])
                }
            case .failed(let error):
                finish(["state": Self.isPermissionError(error) ? "permission_denied" : "down",
                        "error": "\(error)"])
            case .waiting(let error):
                finish(["state": Self.isPermissionError(error) ? "permission_denied" : "down",
                        "error": "\(error)"])
            default:
                break
            }
        }
        // Callbacks run on connectionQueue, never on the queue this caller
        // blocks; otherwise stateUpdateHandler cannot fire before timeout.
        conn.start(queue: connectionQueue)
        if sem.wait(timeout: .now() + 2) == .timedOut {
            finishLock.lock()
            if !finished {
                finished = true
                result["state"] = "down"
                result["error"] = "timeout_2s"
                result["elapsed_ms"] = Int(Date().timeIntervalSince(started) * 1000)
            }
            finishLock.unlock()
            conn.cancel()
        }
        if (result["state"] as? String) == "ok",
           (result["elapsed_ms"] as? Int ?? 0) > 1500 {
            result["state"] = "degraded"
        }
        return result
    }

    private static func isPermissionError(_ error: NWError) -> Bool {
        if case .posix(let code) = error { return code == .EPERM || code == .EACCES }
        return false
    }

    private func dnsProbe(_ target: ObserverTarget) -> [String: Any] {
        let started = Date()
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(target.host, nil, &hints, &info)
        if let info { freeaddrinfo(info) }
        return ["id": target.id, "kind": target.kind,
                "state": rc == 0 ? "ok" : "down",
                "elapsed_ms": Int(Date().timeIntervalSince(started) * 1000)]
    }

    private final class MetricsDelegate: NSObject, URLSessionTaskDelegate {
        var metrics: URLSessionTaskMetrics?
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didFinishCollecting metrics: URLSessionTaskMetrics) {
            self.metrics = metrics
        }
    }

    private func httpsProbe(_ target: ObserverTarget) -> [String: Any] {
        let started = Date()
        guard let url = URL(string: target.host) else {
            return ["id": target.id, "kind": target.kind, "state": "unknown",
                    "error": "bad_allowlist_url", "elapsed_ms": 0]
        }
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.setValue("MisakaObserver/10", forHTTPHeaderField: "User-Agent")
        let delegate = MetricsDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate,
                                 delegateQueue: nil)
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any] = ["id": target.id, "kind": target.kind]
        var finished = false
        let finishLock = NSLock()
        let task = session.dataTask(with: request) { data, response, error in
            finishLock.lock()
            if finished { finishLock.unlock(); return }
            finished = true
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            result["http_status"] = status
            result["bytes"] = data?.count ?? 0
            if let data, !data.isEmpty {
                let digest = SHA256.hash(data: data.prefix(65536))
                result["body_hash_prefix"] = digest.prefix(8)
                    .map { String(format: "%02x", $0) }.joined()
                if let marker = target.marker {
                    result["marker_present"] =
                        String(data: data.prefix(262144), encoding: .utf8)?
                            .contains(marker) ?? false
                }
            }
            if let error {
                result["state"] = "down"
                result["error"] = "\(error.localizedDescription)"
            } else {
                result["state"] = (200..<400).contains(status) ? "ok" : "degraded"
            }
            finishLock.unlock()
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 2.5) == .timedOut {
            finishLock.lock()
            if !finished {
                finished = true
                result["state"] = "down"
                result["error"] = "timeout"
            }
            finishLock.unlock()
            task.cancel()
        }
        if let m = delegate.metrics?.transactionMetrics.first {
            func ms(_ a: Date?, _ b: Date?) -> Any {
                guard let a, let b else { return NSNull() }
                return Int(b.timeIntervalSince(a) * 1000)
            }
            result["dns_ms"] = ms(m.domainLookupStartDate, m.domainLookupEndDate)
            result["connect_ms"] = ms(m.connectStartDate, m.connectEndDate)
            result["tls_ms"] = ms(m.secureConnectionStartDate, m.secureConnectionEndDate)
            result["ttfb_ms"] = ms(m.requestEndDate, m.responseStartDate)
        }
        result["elapsed_ms"] = Int(Date().timeIntervalSince(started) * 1000)
        session.invalidateAndCancel()
        return result
    }

    // MARK: - run

    func runProbe(profile: String, runId: String?) -> [String: Any] {
        lock.lock()
        if running {
            lock.unlock()
            return ["ok": false, "error": "probe_already_running"]
        }
        running = true
        lock.unlock()
        defer { lock.lock(); running = false; lock.unlock() }

        let started = Date()
        let tele = telemetry()
        var record: [String: Any] = [
            "run_id": runId ?? UUID().uuidString,
            "profile": profile,
            "allowlist_version": config.allowlistVersion,
            "time": ISO8601DateFormatter().string(from: started),
            "telemetry": tele,
        ]
        if let reason = guardReason(tele) {
            record["state"] = "skipped_guard"
            record["guard_reason"] = reason
            record["targets"] = []
            appendRing(record)
            lastRunAt = started
            lastSummaryText = "observer: skipped (\(reason))"
            return ["ok": true, "state": "skipped_guard", "guard_reason": reason,
                    "telemetry": tele]
        }

        // Max 4 concurrent, each target capped at 2s, whole run under 8s.
        var results: [[String: Any]] = []
        var collectionClosed = false
        let resultsLock = NSLock()
        let group = DispatchGroup()
        let slots = DispatchSemaphore(value: 4)
        for target in config.targets {
            group.enter()
            probeQueue.async {
                slots.wait()
                let r: [String: Any]
                switch target.kind {
                case "dns": r = self.dnsProbe(target)
                case "https": r = self.httpsProbe(target)
                default: r = self.tcpProbe(target)
                }
                // After the 8s deadline the collection is closed under the
                // same lock, so a late probe (e.g. blocking getaddrinfo)
                // discards its result instead of racing the snapshot below.
                resultsLock.lock()
                if !collectionClosed { results.append(r) }
                resultsLock.unlock()
                slots.signal()
                group.leave()
            }
        }
        let waitResult = group.wait(timeout: .now() + 8)
        // Snapshot under the lock; sorting/reading the shared array after a
        // timeout without the lock raced late appends (build 11 bug).
        resultsLock.lock()
        collectionClosed = true
        var collectedResults = results
        resultsLock.unlock()
        collectedResults.sort {
            ($0["id"] as? String ?? "") < ($1["id"] as? String ?? "")
        }
        record["targets"] = collectedResults
        record["expected_target_count"] = config.targets.count
        record["collected_target_count"] = collectedResults.count
        record["probe_timed_out"] = waitResult == .timedOut
        record["elapsed_ms"] = Int(Date().timeIntervalSince(started) * 1000)
        record["classification"] = classify(collectedResults,
                                            expectedCount: config.targets.count)
        if let summary = indirectSummary, let at = indirectReceivedAt {
            let age = Int(Date().timeIntervalSince(at))
            record["indirect_summary"] = summary
            record["indirect_age_sec"] = age
            record["indirect_state"] = age > 1800 ? "summary_stale" : "fresh"
        }
        appendRing(record)
        lastRunAt = started
        let okCount = collectedResults.filter {
            ($0["state"] as? String) == "ok"
        }.count
        lastSummaryText = "observer: \(okCount)/\(collectedResults.count) ok, "
            + "\(record["classification"] as? String ?? "?")"
        updateFailureStreaks(collectedResults)
        return ["ok": true, "state": "done", "record": record]
    }

    private func classify(_ results: [[String: Any]],
                          expectedCount: Int? = nil) -> String {
        // An empty result set is a failed probe, never all_ok (build 11
        // recorded targets=[] with classification all_ok).
        if results.isEmpty { return "probe_empty" }
        func state(_ id: String) -> String {
            results.first { ($0["id"] as? String) == id }?["state"] as? String ?? "unknown"
        }
        let lanDown = ["router", "desktop_ssh", "notebook_ollama"]
            .allSatisfy { state($0) == "down" }
        let internetDown = state("https_official") == "down"
        if lanDown && internetDown { return "local_wifi_or_phone_path" }
        if state("router") == "ok" && state("dns_official") == "down" && internetDown {
            return "upstream_or_dns"
        }
        let downIds = results.filter { ($0["state"] as? String) == "down" }
            .compactMap { $0["id"] as? String }
        if !downIds.isEmpty {
            return "target_down:" + downIds.joined(separator: ",")
        }
        // Timed out before every target reported: not all_ok either.
        if let expectedCount, results.count < expectedCount {
            return "probe_incomplete"
        }
        return "all_ok"
    }

    private func updateFailureStreaks(_ results: [[String: Any]]) {
        let defaults = UserDefaults.standard
        var streaks: [String: Int] = [:]
        for (k, v) in defaults.dictionary(forKey: "observer_streaks") ?? [:] {
            streaks[k] = (v as? NSNumber)?.intValue ?? 0
        }
        let classification = classify(results)
        for r in results {
            guard let id = r["id"] as? String else { continue }
            if (r["state"] as? String) == "down" {
                streaks[id, default: 0] += 1
            } else if (r["state"] as? String) == "ok" {
                streaks[id] = 0
            }
        }
        defaults.set(streaks, forKey: "observer_streaks")
        // Local notification: auxiliary only, 6h cooldown per key.
        if classification == "local_wifi_or_phone_path" {
            notifyLocal(key: "parent", title: "Sisters observer",
                        body: "Local Wi-Fi path failure suspected")
        } else {
            for (id, count) in streaks where count == 3 {
                notifyLocal(key: "down_\(id)", title: "Sisters observer",
                            body: "\(id) unreachable (3 consecutive)")
            }
        }
        if (telemetry()["thermal_state"] as? String) == "critical" {
            notifyLocal(key: "thermal", title: "Sisters observer",
                        body: "Thermal state critical")
        }
    }

    func notifyLocal(key: String, title: String, body: String) {
        let defaults = UserDefaults.standard
        let last = defaults.double(forKey: "observer_notify_\(key)")
        let now = Date().timeIntervalSince1970
        if now - last < 6 * 3600 { return }
        defaults.set(now, forKey: "observer_notify_\(key)")
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: "observer-\(key)-\(Int(now))",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - ring buffer (2000 records / 5MB)

    private func appendRing(_ recordIn: [String: Any]) {
        ringLock.lock()
        defer { ringLock.unlock() }
        var record = recordIn
        let defaults = UserDefaults.standard
        let seq = defaults.integer(forKey: "observer_seq") + 1
        defaults.set(seq, forKey: "observer_seq")
        record["seq"] = seq
        record["dropped_count"] = defaults.integer(forKey: "observer_dropped")
        guard let line = try? JSONSerialization.data(withJSONObject: record) else { return }
        var lines = readRingLines()
        lines.append(line)
        var total = lines.reduce(0) { $0 + $1.count + 1 }
        var dropped = defaults.integer(forKey: "observer_dropped")
        while lines.count > 2000 || total > 5 * 1024 * 1024 {
            total -= lines[0].count + 1
            lines.removeFirst()
            dropped += 1
        }
        defaults.set(dropped, forKey: "observer_dropped")
        let joined = lines.map { $0 + Data([0x0A]) }.reduce(Data(), +)
        try? joined.write(to: ringURL, options: .atomic)
    }

    private func readRingLines() -> [Data] {
        guard let data = try? Data(contentsOf: ringURL), !data.isEmpty else { return [] }
        return data.split(separator: 0x0A).map { Data($0) }
    }

    func probePull(fromSeq: Int, limit: Int) -> [String: Any] {
        ringLock.lock()
        defer { ringLock.unlock() }
        var records: [[String: Any]] = []
        var bytes = 0
        for line in readRingLines() {
            guard let obj = (try? JSONSerialization.jsonObject(with: line))
                    as? [String: Any],
                  let seq = obj["seq"] as? Int, seq > fromSeq else { continue }
            if records.count >= max(1, min(limit, 100)) { break }
            if bytes + line.count > 60_000, !records.isEmpty { break }
            records.append(obj)
            bytes += line.count
        }
        return ["ok": true, "records": records,
                "dropped_count": UserDefaults.standard.integer(forKey: "observer_dropped"),
                "latest_seq": UserDefaults.standard.integer(forKey: "observer_seq")]
    }

    func probeAck(ackedSeq: Int) -> [String: Any] {
        ringLock.lock()
        defer { ringLock.unlock() }
        let kept = readRingLines().filter { line in
            guard let obj = (try? JSONSerialization.jsonObject(with: line))
                    as? [String: Any], let seq = obj["seq"] as? Int else { return false }
            return seq > ackedSeq
        }
        let joined = kept.map { $0 + Data([0x0A]) }.reduce(Data(), +)
        try? joined.write(to: ringURL, options: .atomic)
        UserDefaults.standard.set(ackedSeq, forKey: "observer_acked_seq")
        return ["ok": true, "remaining": kept.count]
    }

    func pushIndirectSummary(_ summary: [String: Any]) {
        // Keep only known keys; summary generation is the desktop's job.
        var clean: [String: Any] = ["source": "desktop_summary"]
        for key in ["xs50060", "home", "vm", "desktop", "checked_at"] {
            if let value = summary[key] { clean[key] = value }
        }
        indirectSummary = clean
        indirectReceivedAt = Date()
    }

    func statusFields() -> [String: Any] {
        var fields: [String: Any] = [
            "observer_enabled": config.enabled,
            "observer_interval_sec": config.intervalSec,
            "allowlist_version": config.allowlistVersion,
            "telemetry": telemetry(),
            "ring_latest_seq": UserDefaults.standard.integer(forKey: "observer_seq"),
            "ring_dropped_count": UserDefaults.standard.integer(forKey: "observer_dropped"),
            "last_summary": lastSummaryText,
        ]
        if let lastRunAt {
            fields["last_probe_at"] = ISO8601DateFormatter().string(from: lastRunAt)
        }
        if let at = indirectReceivedAt {
            let age = Int(Date().timeIntervalSince(at))
            fields["indirect_age_sec"] = age
            fields["indirect_state"] = age > 1800 ? "summary_stale" : "fresh"
        }
        return fields
    }
}

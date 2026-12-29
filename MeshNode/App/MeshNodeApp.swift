import SwiftUI
import UIKit
import Foundation
import MeshLLM

// MeshNode: serve-only mesh node for iPhone XS units.
//
// Config auto-fetch (no manual typing in normal use):
//   On launch the app looks for a config server on the home LAN first via
//   Bonjour (_meshnode._tcp), then falls back to fixed LAN / Tailscale
//   addresses of the desktop and notebook. It GETs /meshnode-config.json,
//   fills model ref / invite token / capacity claim / node name, and starts
//   serving automatically when the config says autostart (default true).
//   Fetching retries while the node is not running, so the config can be
//   published after the app is already open. The invite token is kept in
//   memory only and never logged. Manual fields remain as a fallback.
//
// Config JSON example:
//   {
//     "enabled": true,
//     "autostart": true,
//     "model": "hf://meshllm/local-model-a-layers@<40hex>",
//     "invite_token": "<short-lived invite>",
//     "max_vram_gb": 2.0,
//     "node_name": "xs-node",
//     "disable_iroh_relays": true,
//     "seed_base_url": "http://192.168.0.7:8765/seed"
//   }
// disable_iroh_relays defaults to true when omitted. When seed_base_url
// is present, missing model-package.json / shared/metadata.gguf seed
// files are fetched from <seed_base_url>/<relative path> into the HF
// cache snapshot dir before starting; when omitted, behavior is as
// before (runtime resolves the model itself).
// node_name gets a per-device suffix appended (or "{device}" replaced),
// so both XS units can share one config file.

@main
struct MeshNodeApp: App {
    init() {
        // Artifact transfer must be open before any runtime init so layer
        // artifacts can move between nodes (IQ3_XXS production prep).
        setenv("MESH_LLM_ARTIFACT_TRANSFER", "open", 1)
        // Must run before the first FFI call, on the main thread, once.
        // The embedded runtime writes ~/.mesh-llm (identity key etc.);
        // the iOS data-container root is not writable, so point HOME and
        // related dirs at short Library paths (sandbox deny confirmed
        // file-write-create on <container>/.mesh-llm, 2026-12-29).
        signal(SIGPIPE, SIG_IGN)
        let fm = FileManager.default
        if let support = try? fm.url(for: .applicationSupportDirectory,
                                     in: .userDomainMask,
                                     appropriateFor: nil, create: true) {
            var home = support.appendingPathComponent("mh", isDirectory: true)
            try? fm.createDirectory(at: home, withIntermediateDirectories: true)
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? home.setResourceValues(rv)
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            let hf = caches?.appendingPathComponent("hf", isDirectory: true)
            if let hf { try? fm.createDirectory(at: hf, withIntermediateDirectories: true) }
            setenv("HOME", home.path, 1)
            setenv("MESH_LLM_DATA_DIR",
                   home.appendingPathComponent(".mesh-llm").path, 1)
            if let hf {
                setenv("HF_HOME", hf.path, 1)
                setenv("HF_HUB_CACHE", hf.appendingPathComponent("hub").path, 1)
            }
            setenv("RUST_BACKTRACE", "1", 1)
            setenv("RUST_LOG", "debug", 1)
            // Capture Rust stderr for diagnosis; read back on error.
            let errPath = home.appendingPathComponent("stderr.log").path
            freopen(errPath, "a", stderr)
            setvbuf(stderr, nil, _IONBF, 0)
            MeshNodeEnv.homePath = home.path
            MeshNodeEnv.stderrPath = errPath
        }
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// Paths resolved at launch (never persisted; container UUID can change).
enum MeshNodeEnv {
    static var homePath = ""
    static var stderrPath = ""

    static func stderrTail(lines: Int = 30) -> String {
        guard !stderrPath.isEmpty,
              let text = try? String(contentsOfFile: stderrPath, encoding: .utf8)
        else { return "" }
        let tail = text.split(separator: "\n").suffix(lines)
        return tail.joined(separator: "\n")
    }
}

// MARK: - Remote config

struct RemoteConfig: Decodable {
    var enabled: Bool
    var autostart: Bool
    var model: String
    var inviteToken: String
    var maxVramGB: Double?
    var nodeName: String?
    var disableIrohRelays: Bool?
    var seedBaseURL: String?
    var seedFiles: [String]?

    /// Relays stay disabled unless the config explicitly enables them.
    var relaysDisabled: Bool { disableIrohRelays ?? true }

    private enum CodingKeys: String, CodingKey {
        case enabled, autostart, model, modelRef = "model_ref"
        case inviteToken = "invite_token", token, joinToken = "join_token"
        case maxVramGB = "max_vram_gb", nodeName = "node_name"
        case disableIrohRelays = "disable_iroh_relays"
        case seedBaseURL = "seed_base_url"
        case seedFiles = "seed_files"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        autostart = try c.decodeIfPresent(Bool.self, forKey: .autostart) ?? true
        let modelValue = try c.decodeIfPresent(String.self, forKey: .model)
        let modelRefValue = try c.decodeIfPresent(String.self, forKey: .modelRef)
        model = modelValue ?? modelRefValue ?? ""
        let inviteValue = try c.decodeIfPresent(String.self, forKey: .inviteToken)
        let tokenValue = try c.decodeIfPresent(String.self, forKey: .token)
        let joinTokenValue = try c.decodeIfPresent(String.self, forKey: .joinToken)
        inviteToken = inviteValue ?? tokenValue ?? joinTokenValue ?? ""
        maxVramGB = try c.decodeIfPresent(Double.self, forKey: .maxVramGB)
        nodeName = try c.decodeIfPresent(String.self, forKey: .nodeName)
        disableIrohRelays = try c.decodeIfPresent(Bool.self, forKey: .disableIrohRelays)
        seedBaseURL = try c.decodeIfPresent(String.self, forKey: .seedBaseURL)
        seedFiles = try c.decodeIfPresent([String].self, forKey: .seedFiles)
    }

    var isUsable: Bool {
        enabled && !model.trimmingCharacters(in: .whitespaces).isEmpty
            && !inviteToken.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Stable fingerprint (no token text) to avoid restarting on the same
    /// config after a failed start.
    var fingerprint: String {
        var hash: UInt64 = 5381
        let material = model + "|" + inviteToken + "|" + String(maxVramGB ?? 0)
            + "|" + String(relaysDisabled) + "|" + (seedBaseURL ?? "")
            + "|" + (seedFiles ?? []).joined(separator: ",")
        for byte in material.utf8 {
            hash = hash &* 33 &+ UInt64(byte)
        }
        return String(hash, radix: 16)
    }
}

// MARK: - Bonjour discovery (_meshnode._tcp)

final class BonjourFinder: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private var browser: NetServiceBrowser?
    private var pending: [NetService] = []
    private var results: [String] = []
    private var continuation: CheckedContinuation<[String], Never>?
    private var finished = false
    private let lock = NSLock()

    func search(timeout: TimeInterval = 4) async -> [String] {
        await withCheckedContinuation { cont in
            lock.lock()
            continuation = cont
            results = []
            pending = []
            finished = false
            lock.unlock()
            let b = NetServiceBrowser()
            b.delegate = self
            browser = b
            b.searchForServices(ofType: "_meshnode._tcp.", inDomain: "local.")
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish()
            }
        }
    }

    private func finish() {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        let found = results
        lock.unlock()
        browser?.stop()
        browser = nil
        pending.forEach { $0.stop() }
        pending = []
        cont?.resume(returning: found)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        pending.append(service)
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let host = sender.hostName, sender.port > 0 else { return }
        let clean = host.hasSuffix(".") ? String(host.dropLast()) : host
        let base = "http://\(clean):\(sender.port)"
        lock.lock()
        if !results.contains(base) { results.append(base) }
        lock.unlock()
        finish()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        // Keep waiting for other services until timeout.
    }
}

// MARK: - Model seed fetch + HF cache cleanup

/// Prepares the HF cache before node start:
///  - When seed_base_url is configured, fetches any missing seed files
///    (model-package.json, shared/metadata.gguf) from
///    <seed_base_url>/<relative path> into
///    <HF_HUB_CACHE>/models--<org>--<name>/snapshots/<rev>/ via a temp
///    file, and writes refs/main with the rev. A fetch failure aborts
///    the start (caller waits for a new config; force retries).
///  - Removes every other models--* directory under the hub cache
///    (leftover test models). Cleanup failures only log.
/// With no seed_base_url the seed step is skipped entirely (previous
/// behavior); cleanup still runs when the model ref parses.
enum ModelSeed {
    struct Result {
        var ok: Bool
        var lines: [String]
    }

    private static let seedFiles = ["model-package.json", "shared/metadata.gguf"]

    /// Parses hf://<org>/<name>@<rev> into (cache dir name, rev).
    static func parseModelRef(_ model: String) -> (dirName: String, rev: String)? {
        let ref = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ref.hasPrefix("hf://") else { return nil }
        let rest = String(ref.dropFirst("hf://".count))
        guard let at = rest.lastIndex(of: "@") else { return nil }
        let repo = String(rest[..<at])
        let rev = String(rest[rest.index(after: at)...])
        let parts = repo.split(separator: "/")
        guard parts.count >= 2, !rev.isEmpty,
              !rev.contains("/"), !repo.contains("..") else { return nil }
        return ("models--" + repo.replacingOccurrences(of: "/", with: "--"), rev)
    }

    static func hubDir() -> URL? {
        if let env = ProcessInfo.processInfo.environment["HF_HUB_CACHE"],
           !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        let caches = FileManager.default.urls(for: .cachesDirectory,
                                              in: .userDomainMask).first
        return caches?.appendingPathComponent("hf/hub", isDirectory: true)
    }

    static func prepare(model: String, seedBaseURL: String?, extraSeedFiles: [String] = []) async -> Result {
        var lines: [String] = []
        let seed = seedBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSeed = !(seed ?? "").isEmpty
        guard let parsed = parseModelRef(model) else {
            if hasSeed {
                lines.append("seed: cannot parse model ref \(model); not starting")
                return Result(ok: false, lines: lines)
            }
            lines.append("seed: model ref not hf://...@rev; skipping seed/cleanup")
            return Result(ok: true, lines: lines)
        }
        guard let hub = hubDir() else {
            if hasSeed {
                lines.append("seed: HF hub cache dir unresolved; not starting")
                return Result(ok: false, lines: lines)
            }
            lines.append("seed: HF hub cache dir unresolved; skipping cleanup")
            return Result(ok: true, lines: lines)
        }
        let fm = FileManager.default
        let modelDir = hub.appendingPathComponent(parsed.dirName, isDirectory: true)
        let snapshotDir = modelDir
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(parsed.rev, isDirectory: true)

        if hasSeed, let seed {
            let base = seed.hasSuffix("/") ? String(seed.dropLast()) : seed
            let allSeedFiles = seedFiles + extraSeedFiles.filter { !$0.contains("..") && !$0.hasPrefix("/") && !seedFiles.contains($0) }
            for rel in allSeedFiles {
                let dest = snapshotDir.appendingPathComponent(rel)
                if fm.fileExists(atPath: dest.path) {
                    lines.append("seed: \(rel) already present")
                    continue
                }
                guard let url = URL(string: base + "/" + rel) else {
                    lines.append("seed: bad URL for \(rel) from \(base); not starting")
                    return Result(ok: false, lines: lines)
                }
                do {
                    try fm.createDirectory(at: dest.deletingLastPathComponent(),
                                           withIntermediateDirectories: true)
                    let cfg = URLSessionConfiguration.ephemeral
                    cfg.timeoutIntervalForRequest = 30
                    cfg.timeoutIntervalForResource = 3600
                    let session = URLSession(configuration: cfg)
                    lines.append("seed: fetching \(rel) from \(url.absoluteString)")
                    let (tmp, response) = try await session.download(from: url)
                    if let http = response as? HTTPURLResponse,
                       http.statusCode != 200 {
                        try? fm.removeItem(at: tmp)
                        lines.append("seed: \(rel) HTTP \(http.statusCode); not starting")
                        return Result(ok: false, lines: lines)
                    }
                    // Stage beside the destination, then move into place
                    // so a partial file never sits at the final path.
                    let staging = dest.deletingLastPathComponent()
                        .appendingPathComponent(".seed-tmp-\(UUID().uuidString)")
                    try fm.moveItem(at: tmp, to: staging)
                    do {
                        try fm.moveItem(at: staging, to: dest)
                    } catch {
                        try? fm.removeItem(at: staging)
                        throw error
                    }
                    var size: Int64 = -1
                    if let attrs = try? fm.attributesOfItem(atPath: dest.path),
                       let num = attrs[.size] as? NSNumber {
                        size = num.int64Value
                    }
                    lines.append("seed: \(rel) placed (\(size) bytes)")
                } catch {
                    lines.append("seed: \(rel) failed: \(error.localizedDescription); not starting")
                    return Result(ok: false, lines: lines)
                }
            }
            // refs/main -> rev, matching the HF cache layout.
            do {
                let refsDir = modelDir.appendingPathComponent("refs", isDirectory: true)
                try fm.createDirectory(at: refsDir, withIntermediateDirectories: true)
                try parsed.rev.write(to: refsDir.appendingPathComponent("main"),
                                     atomically: true, encoding: .utf8)
                lines.append("seed: refs/main = \(parsed.rev)")
            } catch {
                lines.append("seed: writing refs/main failed: \(error.localizedDescription); not starting")
                return Result(ok: false, lines: lines)
            }
        }

        // Cleanup: drop every other models--* (leftover test models).
        // Failures log only and never block the start.
        do {
            let entries = try fm.contentsOfDirectory(atPath: hub.path)
            for entry in entries
            where entry.hasPrefix("models--") && entry != parsed.dirName {
                do {
                    try fm.removeItem(at: hub.appendingPathComponent(entry))
                    lines.append("cleanup: removed \(entry)")
                } catch {
                    lines.append("cleanup: could not remove \(entry): \(error.localizedDescription)")
                }
            }
        } catch {
            lines.append("cleanup: listing hub cache failed: \(error.localizedDescription)")
        }
        return Result(ok: true, lines: lines)
    }
}

// MARK: - Node controller

@MainActor
final class NodeController: ObservableObject {
    @Published var status = "stopped"
    @Published var log = ""
    private var node: Node?

    var isBusy: Bool { status == "running" || status == "starting" }

    /// Jetsam headroom in MB (os_proc_available_memory). The capacity
    /// survey credits this figure, so log it beside the claim to see
    /// whether the claim or the OS limit is the binding constraint.
    func availableMemoryMB() -> Int {
        Int(os_proc_available_memory() / 1024 / 1024)
    }

    func append(_ s: String) {
        let ts = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        log += "[\(ts)] \(s)\n"
        if log.count > 20000 { log = String(log.suffix(20000)) }
    }

    func start(token: String, model: String, maxVramGB: Double, nodeName: String,
               disableIrohRelays: Bool = true, seedBaseURL: String? = nil,
               seedFiles: [String] = []) {
        guard node == nil else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        status = "starting"
        let config: [String: ModelJSONValue] = [
            "mode": .string("serve_only"),
            "serving": .object([
                "models": .array([.string(model)]),
                "max_vram_gb": .number(maxVramGB),
            ]),
            "network": .object([
                "join_tokens": .array([.string(token)]),
                "auto_join": .bool(false),
                "publish": .bool(false),
                "node_name": .string(nodeName),
                "disable_iroh_relays": .bool(disableIrohRelays),
                "enumerate_host": .bool(true),
            ]),
            // mesh-llm 0.81.0 schema: storage accepts only
            // config_path / isolated_config (state_dir is rejected).
            "storage": .object([
                "isolated_config": .bool(true),
            ]),
            "startup_timeout": .object(["secs": .number(120), "nanos": .number(0)]),
        ]
        Task {
            // Seed fetch + cache cleanup run after config fetch, right
            // before start. A seed failure leaves status=error so the
            // auto loop waits for a new config (force button retries).
            let prep = await ModelSeed.prepare(model: model, seedBaseURL: seedBaseURL,
                                               extraSeedFiles: seedFiles)
            prep.lines.forEach { append($0) }
            guard prep.ok else {
                status = "error"
                append("seed preparation failed; not starting, waiting for new config")
                UIApplication.shared.isIdleTimerDisabled = false
                return
            }
            do {
                // Static-link build: the Skippy/llama.cpp archives are
                // linked into the app binary, so there is no native
                // runtime to install and nothing to dlopen.
                append("available memory before start: \(availableMemoryMB()) MB")
                append("creating node name=\(nodeName) model=\(model) max_vram=\(maxVramGB)GB disable_iroh_relays=\(disableIrohRelays)")
                let n = try Node.fromConfig(config)
                self.node = n
                try await n.start()
                status = "running"
                append("node started")
                append("available memory after start: \(availableMemoryMB()) MB")
                if let st = try? await n.status() {
                    append("status running=\(st.running) mode=\(st.mode.rawValue)")
                    append(st.payloadJSON)
                }
            } catch {
                status = "error"
                append("ERROR: \(error)")
                append("ERROR detail: \(String(reflecting: error))")
                let tail = MeshNodeEnv.stderrTail()
                if !tail.isEmpty { append("stderr tail:\n\(tail)") }
                self.node = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }

    func stop() {
        guard let n = node else { return }
        node = nil
        Task {
            try? await n.stop()
            status = "stopped"
            append("node stopped")
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func refreshStatus() {
        guard let n = node else { append("no node"); return }
        Task {
            do {
                let st = try await n.status()
                append("status running=\(st.running) mode=\(st.mode.rawValue)")
                append(st.payloadJSON)
            } catch { append("status ERROR: \(error)") }
        }
    }
}

// MARK: - View

struct ContentView: View {
    @StateObject private var ctl = NodeController()
    @AppStorage("modelRef") private var modelRef = "hf://meshllm/local-model-a-layers@REPLACE_WITH_40HEX_REV"
    @AppStorage("nodeName") private var nodeName = "xs-node"
    @AppStorage("maxVram") private var maxVram = 2.0
    @AppStorage("autoFetch") private var autoFetch = true
    @State private var token = ""
    // Last fetched config values, also used by manual start.
    @State private var disableIrohRelays = true
    @State private var seedBaseURL: String? = nil
    @State private var seedFiles: [String] = []
    @State private var configStatus = "not fetched yet"
    @State private var fetching = false
    @State private var failedFingerprint = ""
    @State private var finder = BonjourFinder()

    /// Fallback config servers: home LAN first, then Tailscale.
    /// Desktop 192.168.0.7 / 100.114.210.16, notebook 192.168.0.5 / 100.96.235.84.
    private let fallbackBases = [
        "http://192.168.0.7:8765",
        "http://192.168.0.5:8765",
        "http://100.114.210.16:8765",
        "http://100.96.235.84:8765",
    ]

    private var deviceSuffix: String {
        if let id = UIDevice.current.identifierForVendor?.uuidString {
            return String(id.replacingOccurrences(of: "-", with: "").prefix(4)).lowercased()
        }
        return "xs"
    }

    private func resolvedNodeName(_ base: String) -> String {
        if base.contains("{device}") {
            return base.replacingOccurrences(of: "{device}", with: deviceSuffix)
        }
        if base.hasSuffix("-\(deviceSuffix)") { return base }
        return "\(base)-\(deviceSuffix)"
    }

    var body: some View {
        NavigationView {
            Form {
                Section("Node") {
                    HStack { Text("Status"); Spacer(); Text(ctl.status).bold() }
                    HStack { Text("Config"); Spacer(); Text(configStatus).font(.footnote) }
                    Toggle("Auto-fetch config on launch", isOn: $autoFetch)
                    Button(fetching ? "Fetching config..." : "Fetch config & start") {
                        Task { await fetchAndMaybeStart(force: true) }
                    }.disabled(fetching || ctl.isBusy)
                }
                Section("Settings (auto-filled; manual fallback)") {
                    TextField("Node name", text: $nodeName)
                        .autocapitalization(.none).disableAutocorrection(true)
                    Stepper(value: $maxVram, in: 0.5...2.0, step: 0.1) {
                        Text("Max VRAM claim: \(maxVram, specifier: "%.2f") GB")
                    }
                    TextField("Model ref", text: $modelRef)
                        .autocapitalization(.none).disableAutocorrection(true)
                        .font(.system(.footnote, design: .monospaced))
                    SecureField("Invite token (not saved)", text: $token)
                        .autocapitalization(.none).disableAutocorrection(true)
                }
                Section {
                    Button("Start serve node (manual)") {
                        ctl.start(token: token.trimmingCharacters(in: .whitespacesAndNewlines),
                                  model: modelRef.trimmingCharacters(in: .whitespacesAndNewlines),
                                  maxVramGB: maxVram,
                                  nodeName: resolvedNodeName(nodeName.trimmingCharacters(in: .whitespaces)),
                                  disableIrohRelays: disableIrohRelays,
                                  seedBaseURL: seedBaseURL, seedFiles: seedFiles)
                    }.disabled(ctl.isBusy || token.isEmpty)
                    Button("Refresh status") { ctl.refreshStatus() }
                    Button("Stop", role: .destructive) { ctl.stop() }
                }
                Section("Log") {
                    Text(ctl.log.isEmpty ? "(empty)" : ctl.log)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                }
                Section("Notes") {
                    Text("Normal use: just open this app and keep it in the foreground, screen on, charging. Config (model, invite, capacity, name) is fetched from the home LAN / Tailscale config server automatically. The invite token is kept in memory only.")
                        .font(.footnote)
                }
            }
            .navigationTitle("MeshNode")
        }
        .navigationViewStyle(.stack)
        .task { await autoLoop() }
    }

    // MARK: Auto fetch loop

    private func autoLoop() async {
        guard autoFetch else { return }
        ctl.append("auto-fetch: looking for config server (Bonjour _meshnode._tcp + LAN/Tailscale fallback)")
        while !Task.isCancelled {
            if ctl.isBusy {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                continue
            }
            let started = await fetchAndMaybeStart(force: false)
            if started {
                // Wait until running or error before deciding to retry.
                var waited = 0
                while ctl.status == "starting" && waited < 180 && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    waited += 2
                }
                if ctl.status == "running" {
                    ctl.append("auto-fetch: node running, config polling paused")
                }
            }
            try? await Task.sleep(nanoseconds: 15_000_000_000)
        }
    }

    /// Returns true if a start was initiated.
    @discardableResult
    private func fetchAndMaybeStart(force: Bool) async -> Bool {
        if fetching || ctl.isBusy { return false }
        fetching = true
        defer { fetching = false }

        var bases = await finder.search(timeout: 4)
        if !bases.isEmpty {
            ctl.append("bonjour: found \(bases.joined(separator: ", "))")
        }
        for b in fallbackBases where !bases.contains(b) { bases.append(b) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 3
        sessionConfig.timeoutIntervalForResource = 5
        let session = URLSession(configuration: sessionConfig)

        for base in bases {
            guard let url = URL(string: base + "/meshnode-config.json") else { continue }
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            req.setValue("MeshNode-iOS", forHTTPHeaderField: "User-Agent")
            req.setValue(deviceSuffix, forHTTPHeaderField: "X-MeshNode-Device")
            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else { continue }
                if http.statusCode != 200 {
                    ctl.append("config \(base): HTTP \(http.statusCode)")
                    continue
                }
                let cfg = try JSONDecoder().decode(RemoteConfig.self, from: data)
                guard cfg.isUsable else {
                    ctl.append("config \(base): disabled or incomplete, trying next")
                    continue
                }
                apply(cfg, source: base)
                if !cfg.autostart && !force {
                    ctl.append("config applied; autostart=false, waiting for manual start")
                    return false
                }
                if !force && cfg.fingerprint == failedFingerprint {
                    ctl.append("config unchanged since last failed start; waiting for new config")
                    return false
                }
                let name = resolvedNodeName(nodeName)
                ctl.append("config applied from \(base); starting as \(name)")
                ctl.start(token: token, model: modelRef, maxVramGB: maxVram, nodeName: name,
                          disableIrohRelays: disableIrohRelays, seedBaseURL: seedBaseURL, seedFiles: seedFiles)
                // Remember fingerprint; cleared if the node reaches running.
                let fp = cfg.fingerprint
                Task {
                    var waited = 0
                    while ctl.status == "starting" && waited < 180 {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        waited += 2
                    }
                    if ctl.status == "error" {
                        failedFingerprint = fp
                    } else if ctl.status == "running" {
                        failedFingerprint = ""
                    }
                }
                return true
            } catch {
                ctl.append("config \(base): \(error.localizedDescription)")
                continue
            }
        }
        configStatus = "no config server reachable; retrying"
        return false
    }

    private func apply(_ cfg: RemoteConfig, source: String) {
        modelRef = cfg.model.trimmingCharacters(in: .whitespacesAndNewlines)
        token = cfg.inviteToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if let v = cfg.maxVramGB { maxVram = min(2.0, max(0.5, v)) }
        if let n = cfg.nodeName, !n.trimmingCharacters(in: .whitespaces).isEmpty {
            nodeName = n.trimmingCharacters(in: .whitespaces)
        }
        disableIrohRelays = cfg.relaysDisabled
        let seed = cfg.seedBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        seedBaseURL = (seed?.isEmpty == false) ? seed : nil
        seedFiles = cfg.seedFiles ?? []
        let ts = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        configStatus = "fetched \(ts) from \(source)"
        ctl.append("config fetched from \(source): model=\(modelRef) max_vram=\(maxVram)GB name=\(resolvedNodeName(nodeName)) disable_iroh_relays=\(disableIrohRelays) seed_base_url=\(seedBaseURL ?? "(none)") token=(\(token.count) chars, hidden)")
    }
}

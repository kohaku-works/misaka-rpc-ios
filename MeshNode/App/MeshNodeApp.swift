import SwiftUI
import UIKit
import MeshLLM

@main
struct MeshNodeApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

@MainActor
final class NodeController: ObservableObject {
    @Published var status = "stopped"
    @Published var log = ""
    private var node: Node?

    func append(_ s: String) {
        log += s + "\n"
        if log.count > 20000 { log = String(log.suffix(20000)) }
    }

    func start(token: String, model: String, maxVramGB: Double, nodeName: String) {
        guard node == nil else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        status = "starting"
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let stateDir = docs.appendingPathComponent("mesh-state").path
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
                "disable_iroh_relays": .bool(false),
                "enumerate_host": .bool(true),
            ]),
            "storage": .object([
                "isolated_config": .bool(true),
                "state_dir": .string(stateDir),
            ]),
            "startup_timeout": .object(["secs": .number(120), "nanos": .number(0)]),
        ]
        Task {
            do {
                append("creating node model=\(model) max_vram=\(maxVramGB)GB")
                let n = try Node.fromConfig(config)
                self.node = n
                try await n.start()
                status = "running"
                append("node started")
                if let st = try? await n.status() {
                    append("status running=\(st.running) mode=\(st.mode.rawValue)")
                    append(st.payloadJSON)
                }
            } catch {
                status = "error"
                append("ERROR: \(error)")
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

struct ContentView: View {
    @StateObject private var ctl = NodeController()
    @AppStorage("modelRef") private var modelRef = "hf://meshllm/local-model-a-layers@REPLACE_WITH_40HEX_REV"
    @AppStorage("nodeName") private var nodeName = "xs-node"
    @AppStorage("maxVram") private var maxVram = 2.0
    @State private var token = ""

    var body: some View {
        NavigationView {
            Form {
                Section("Node") {
                    HStack { Text("Status"); Spacer(); Text(ctl.status).bold() }
                    TextField("Node name", text: $nodeName)
                    Stepper(value: $maxVram, in: 0.5...3.5, step: 0.25) {
                        Text("Max VRAM claim: \(maxVram, specifier: "%.2f") GB")
                    }
                }
                Section("Model") {
                    TextField("Model ref", text: $modelRef)
                        .autocapitalization(.none).disableAutocorrection(true)
                        .font(.system(.footnote, design: .monospaced))
                }
                Section("Invite token (not saved)") {
                    SecureField("Paste invite token", text: $token)
                        .autocapitalization(.none).disableAutocorrection(true)
                }
                Section {
                    Button("Start serve node") {
                        ctl.start(token: token.trimmingCharacters(in: .whitespacesAndNewlines),
                                  model: modelRef.trimmingCharacters(in: .whitespacesAndNewlines),
                                  maxVramGB: maxVram, nodeName: nodeName)
                    }.disabled(ctl.status == "running" || ctl.status == "starting" || token.isEmpty)
                    Button("Refresh status") { ctl.refreshStatus() }
                    Button("Stop", role: .destructive) { ctl.stop() }
                }
                Section("Log") {
                    Text(ctl.log.isEmpty ? "(empty)" : ctl.log)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                }
                Section("Notes") {
                    Text("Keep this app in the foreground, screen on, and charging while serving. The invite token is kept in memory only.")
                        .font(.footnote)
                }
            }
            .navigationTitle("MeshNode")
        }
        .navigationViewStyle(.stack)
    }
}

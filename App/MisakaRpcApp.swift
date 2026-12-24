import SwiftUI
import Combine
@main
struct MisakaRpcApp: App {
    init() {
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].path
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        documents.withCString { misaka_task_init($0) }
        DispatchQueue.global(qos: .userInitiated).async {
            cache.withCString { misaka_start_rpc($0) }
        }
        MisakaTaskServer.start()
        _ = Observer.shared // telemetry + optional observer timer (default off)
        UIApplication.shared.isIdleTimerDisabled = true
    }
    var body: some Scene {
        WindowGroup {
            ObserverStandbyView()
        }
    }
}

// Dark standby screen: minimal state, low light cost while foregrounded.
struct ObserverStandbyView: View {
    @State private var summary = "observer: starting"
    @State private var enabled = false
    private let ticker = Timer.publish(every: 10, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 10) {
                Text("Misaka RPC + Task").font(.headline)
                    .foregroundStyle(.gray)
                Text("RPC 50052 / Task 50060")
                    .font(.caption).foregroundStyle(.gray)
                Text(enabled ? "observer: ON" : "observer: OFF")
                    .font(.caption).foregroundStyle(enabled ? .green : .gray)
                Text(summary)
                    .font(.caption2).foregroundStyle(.gray)
                    .multilineTextAlignment(.center)
                Text("Keep this app in foreground.")
                    .font(.caption2).foregroundStyle(.gray)
            }.padding()
        }
        .onAppear { refresh() }
        .onReceive(ticker) { _ in refresh() }
    }

    private func refresh() {
        enabled = Observer.shared.config.enabled
        summary = Observer.shared.lastSummaryText
    }
}

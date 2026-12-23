import SwiftUI
@main
struct MisakaRpcApp: App {
    init() {
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].path
        DispatchQueue.global(qos: .userInitiated).async {
            cache.withCString { misaka_start_rpc($0) }
        }
        UIApplication.shared.isIdleTimerDisabled = true
    }
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Text("Misaka RPC").font(.title)
                Text("127.0.0.1:50052 listening")
                Text("Keep this app in foreground.").foregroundStyle(.secondary)
            }.padding()
        }
    }
}

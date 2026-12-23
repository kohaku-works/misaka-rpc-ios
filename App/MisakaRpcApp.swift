import SwiftUI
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
        UIApplication.shared.isIdleTimerDisabled = true
    }
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Text("Misaka RPC + Task").font(.title)
                Text("RPC 127.0.0.1:50052 / Task 127.0.0.1:50060")
                Text("Model: Documents/model.gguf").foregroundStyle(.secondary)
                Text("Keep this app in foreground.").foregroundStyle(.secondary)
            }.padding()
        }
    }
}

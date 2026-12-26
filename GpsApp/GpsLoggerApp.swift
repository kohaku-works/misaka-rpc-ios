import SwiftUI
import CoreLocation
import WebKit

struct CommanderView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        if let url = URL(string: "https://desktop-htj1s45.tail920d2f.ts.net:18767/") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// GPS logger for the Uber commander.
// Records location every ~10s while running, batches points, and POSTs them
// to the family-home commander over Tailscale. Points are queued on disk
// when the network is unavailable and sent on the next success.
final class LocationLogger: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var status = "停止中"
    @Published var sentCount = 0
    @Published var queuedCount = 0

    private let manager = CLLocationManager()
    private var queue: [[String: Any]] = []
    private var lastRecorded = Date.distantPast
    private let endpoint = URL(string: "https://desktop-htj1s45.tail920d2f.ts.net:18767/points")!
    private let queueURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("points_queue.json")
    }()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        loadQueue()
    }

    func start() {
        manager.requestAlwaysAuthorization()
        manager.startUpdatingLocation()
        status = "記録中"
    }

    func stop() {
        manager.stopUpdatingLocation()
        status = "停止中"
        flush()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let now = Date()
        guard now.timeIntervalSince(lastRecorded) >= 10 else { return }
        lastRecorded = now
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        queue.append([
            "ts": formatter.string(from: loc.timestamp),
            "lat": loc.coordinate.latitude,
            "lon": loc.coordinate.longitude,
            "acc": loc.horizontalAccuracy,
        ])
        queuedCount = queue.count
        saveQueue()
        if queue.count >= 6 { flush() }
    }

    private func flush() {
        guard !queue.isEmpty else { return }
        let batch = queue
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: batch)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { [weak self] _, response, _ in
            guard let self else { return }
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                DispatchQueue.main.async {
                    self.sentCount += batch.count
                    self.queue.removeFirst(min(batch.count, self.queue.count))
                    self.queuedCount = self.queue.count
                    self.saveQueue()
                }
            }
        }.resume()
    }

    private func saveQueue() {
        if let data = try? JSONSerialization.data(withJSONObject: queue) {
            try? data.write(to: queueURL)
        }
    }

    private func loadQueue() {
        guard let data = try? Data(contentsOf: queueURL),
              let loaded = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return }
        queue = loaded
        queuedCount = queue.count
    }
}

struct ContentView: View {
    @StateObject private var logger = LocationLogger()

    var body: some View {
        TabView {
            CommanderView()
                .tabItem { Label("司令塔", systemImage: "gauge") }
            VStack(spacing: 24) {
                Text("GPS記録").font(.title)
                Text(logger.status)
                Text("送信済み \(logger.sentCount)点 / 待ち \(logger.queuedCount)点")
                HStack(spacing: 16) {
                    Button("開始") { logger.start() }
                        .buttonStyle(.borderedProminent)
                    Button("停止") { logger.stop() }
                        .buttonStyle(.bordered)
                }
            }
            .padding()
            .tabItem { Label("記録", systemImage: "location") }
        }
    }
}

@main
struct GpsLoggerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

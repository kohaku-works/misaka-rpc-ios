import SwiftUI
import CoreLocation
import WebKit

struct CommanderView: UIViewRepresentable {
    var reloadID: Int

    final class Coordinator {
        var lastReloadID = -1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        if let url = URL(string: "https://desktop-lv377pi.tail920d2f.ts.net:18767/") {
            webView.load(URLRequest(url: url))
        }
        context.coordinator.lastReloadID = reloadID
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // タブを開くたび／再読み込みボタンで最新の司令塔を取り直す。
        if context.coordinator.lastReloadID != reloadID {
            context.coordinator.lastReloadID = reloadID
            // 初回読み込み中に reload() すると読み込みが止まって白画面になるため、
            // まだ何も表示していない時は読み込み直す。
            if uiView.url == nil {
                if let url = URL(string: "https://desktop-lv377pi.tail920d2f.ts.net:18767/") {
                    uiView.load(URLRequest(url: url))
                }
            } else {
                uiView.reload()
            }
        }
    }
}

// GPS logger for the Uber commander.
// Records location every ~10s while running, batches points, and POSTs them
// to the family-home commander over Tailscale. Points are queued on disk
// when the network is unavailable and sent on the next success.
final class LocationLogger: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var status = "停止中"
    @Published var sentCount = UserDefaults.standard.integer(forKey: "sentCount")
    @Published var queuedCount = 0

    private let manager = CLLocationManager()
    private var queue: [[String: Any]] = []
    private var lastRecorded = Date.distantPast
    private var isFlushing = false
    private var wantsRecording = false
    private let endpoint = URL(string: "https://desktop-lv377pi.tail920d2f.ts.net:18767/points")!
    private let queueURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("points_queue.json")
    }()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        // 停車中（調理待ち）も点を残すため距離フィルタは付けない。
        manager.distanceFilter = kCLDistanceFilterNone
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        loadQueue()
        flush()  // 前回送れなかった分を起動時に送る
    }

    func start() {
        wantsRecording = true
        switch manager.authorizationStatus {
        case .notDetermined:
            status = "位置情報の許可待ち"
            manager.requestAlwaysAuthorization()
        case .denied, .restricted:
            status = "位置情報が許可されていません（設定で許可してください）"
        case .authorizedAlways:
            beginUpdates()
        case .authorizedWhenInUse:
            status = "記録中（「常に許可」でないと背景では止まります）"
            manager.requestAlwaysAuthorization()
            manager.startUpdatingLocation()
        @unknown default:
            status = "位置情報の状態が不明です"
        }
        flush()
    }

    private func beginUpdates() {
        manager.startUpdatingLocation()
        status = "記録中"
    }

    func stop() {
        wantsRecording = false
        manager.stopUpdatingLocation()
        status = "停止中"
        flush()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard wantsRecording else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways:
            beginUpdates()
        case .authorizedWhenInUse:
            status = "記録中（「常に許可」でないと背景では止まります）"
            manager.startUpdatingLocation()
        case .denied, .restricted:
            status = "位置情報が許可されていません（設定で許可してください）"
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager,
                         didFailWithError error: Error) {
        if wantsRecording {
            status = "位置取得エラー: \(error.localizedDescription)"
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        // 古いキャッシュ位置は記録しない。
        guard abs(loc.timestamp.timeIntervalSinceNow) < 30 else { return }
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
        // 同時送信を1本に絞る。重なると未送信の点を消してしまうため。
        guard !isFlushing, !queue.isEmpty else { return }
        isFlushing = true
        let batch = queue
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: batch)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { [weak self] _, response, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                self.isFlushing = false
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    self.sentCount += batch.count
                    UserDefaults.standard.set(self.sentCount, forKey: "sentCount")
                    // 送信中に増えた分は末尾に残る。先頭batch分だけ落とす。
                    self.queue.removeFirst(min(batch.count, self.queue.count))
                    self.queuedCount = self.queue.count
                    self.saveQueue()
                    if self.queue.count >= 6 { self.flush() }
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

// ロケットナウ／出前館の受託開始・終了を司令塔へ記録する。
// 状態はUserDefaults、未送信イベントはファイルにキューして
// 次回起動・次回操作時に順番どおり再送する。
final class SessionLogger: ObservableObject {
    @Published var rocketStartedAt: Date?
    @Published var demaecanStartedAt: Date?
    @Published var queuedCount = 0
    @Published var syncStatus = ""

    private var queue: [[String: String]] = []
    private var isFlushing = false
    private let endpoint = URL(string: "https://desktop-lv377pi.tail920d2f.ts.net:18767/session")!
    private let queueURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("session_queue.json")
    }()

    init() {
        rocketStartedAt = Self.loadStartedAt(source: "rocket")
        demaecanStartedAt = Self.loadStartedAt(source: "demaecan")
        loadQueue()
        flush()  // 前回送れなかった分を起動時に送る
    }

    func startedAt(source: String) -> Date? {
        source == "rocket" ? rocketStartedAt : demaecanStartedAt
    }

    func start(source: String) {
        // 二重押しでは新しい開始イベントを作らない（サーバー側も冪等）。
        guard startedAt(source: source) == nil else { flush(); return }
        let now = Date()
        setStartedAt(now, source: source)
        enqueue(source: source, action: "start", at: now)
    }

    func stop(source: String) {
        guard startedAt(source: source) != nil else { flush(); return }
        let now = Date()
        setStartedAt(nil, source: source)
        enqueue(source: source, action: "stop", at: now)
    }

    private func setStartedAt(_ date: Date?, source: String) {
        if source == "rocket" { rocketStartedAt = date } else { demaecanStartedAt = date }
        let key = "session_\(source)_started_at"
        if let date {
            UserDefaults.standard.set(date.timeIntervalSince1970, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func loadStartedAt(source: String) -> Date? {
        let t = UserDefaults.standard.double(forKey: "session_\(source)_started_at")
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private func enqueue(source: String, action: String, at date: Date) {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        queue.append(["source": source, "action": action,
                      "ts": formatter.string(from: date)])
        queuedCount = queue.count
        saveQueue()
        flush()
    }

    private func flush() {
        // 開始→終了の順序を崩さないよう1件ずつ順に送る。
        guard !isFlushing, let event = queue.first else { return }
        isFlushing = true
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: event)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { [weak self] _, response, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                self.isFlushing = false
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    if !self.queue.isEmpty { self.queue.removeFirst() }
                    self.queuedCount = self.queue.count
                    self.saveQueue()
                    self.syncStatus = self.queue.isEmpty ? "" : "送信待ち \(self.queue.count)件"
                    self.flush()
                } else {
                    // 失敗分はキューに残し、次回起動・次回操作時に再送する。
                    self.syncStatus = "送信待ち \(self.queue.count)件（次回操作・起動時に再送）"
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
              let loaded = try? JSONSerialization.jsonObject(with: data) as? [[String: String]]
        else { return }
        queue = loaded
        queuedCount = queue.count
        if !queue.isEmpty { syncStatus = "送信待ち \(queue.count)件" }
    }
}

struct SessionView: View {
    @ObservedObject var sessions: SessionLogger

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Text("他社受託").font(.title)
                platformCard(source: "rocket", label: "ロケットナウ")
                platformCard(source: "demaecan", label: "出前館")
                if !sessions.syncStatus.isEmpty {
                    Text(sessions.syncStatus)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .padding()
        }
    }

    private func platformCard(source: String, label: String) -> some View {
        let startedAt = sessions.startedAt(source: source)
        return VStack(spacing: 14) {
            Text(label).font(.title2).bold()
            if let startedAt {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    let minutes = max(0, Int(context.date.timeIntervalSince(startedAt) / 60))
                    Text("受託中（\(timeText(startedAt))開始・経過\(minutes)分）")
                        .font(.headline)
                        .foregroundColor(.green)
                }
            } else {
                Text("停止中").font(.headline).foregroundColor(.secondary)
            }
            HStack(spacing: 16) {
                Button("受託開始") { sessions.start(source: source) }
                    .font(.title3)
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .buttonStyle(.borderedProminent)
                    .disabled(startedAt != nil)
                Button("受託終了") { sessions.stop(source: source) }
                    .font(.title3)
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .buttonStyle(.bordered)
                    .disabled(startedAt == nil)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

struct ContentView: View {
    @StateObject private var logger = LocationLogger()
    @StateObject private var sessions = SessionLogger()
    @State private var commanderReloadID = 0

    var body: some View {
        TabView {
            ZStack(alignment: .topTrailing) {
                CommanderView(reloadID: commanderReloadID)
                Button("再読み込み") { commanderReloadID += 1 }
                    .buttonStyle(.bordered)
                    .padding(8)
            }
            .onAppear { commanderReloadID += 1 }
            .tabItem { Label("司令塔", systemImage: "gauge") }
            VStack(spacing: 24) {
                Text("GPS記録").font(.title)
                Text(logger.status)
                    .multilineTextAlignment(.center)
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
            SessionView(sessions: sessions)
                .tabItem { Label("受託", systemImage: "briefcase") }
        }
    }
}

@main
struct GpsLoggerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

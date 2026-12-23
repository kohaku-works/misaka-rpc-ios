import Foundation
import Darwin

// Resident-AI task server: JSON Lines over TCP 127.0.0.1:50060.
// Reached from Last Order via USB port forwarding. No chat UI.
// Request:  {"id":"1","task":"generate","prompt":"...","max_tokens":128,"temperature":0}
//           {"id":"2","task":"ping"} / {"id":"3","task":"status"}
// Response: {"id":"1","ok":true,"text":"..."}
//           {"id":"1","ok":false,"error":"model_not_found: place model.gguf in Documents"}

enum MisakaTaskServer {
    static func start() {
        DispatchQueue.global(qos: .userInitiated).async { serve() }
    }

    private static func serve() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes,
                   socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(50060).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else { close(fd); return }
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            handle(client)
            close(client)
        }
    }

    private static func handle(_ client: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = recv(client, &chunk, chunk.count, 0)
            if n <= 0 { return }
            buffer.append(contentsOf: chunk[0..<n])
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                if line.isEmpty { continue }
                let response = process(line)
                var out = response
                out.append(0x0A)
                out.withUnsafeBytes { raw in
                    _ = send(client, raw.baseAddress, raw.count, 0)
                }
            }
            if buffer.count > 1_048_576 { return } // 1MB request cap
        }
    }

    private static func json(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    private static func process(_ line: Data) -> Data {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return json(["ok": false, "error": "invalid_json"])
        }
        let id = obj["id"] ?? NSNull()
        let task = obj["task"] as? String ?? "generate"
        switch task {
        case "ping", "status":
            let state = misaka_task_model_state()
            let name = state == 2 ? "loaded" : (state == 1 ? "present" : "missing")
            return json(["id": id, "ok": true, "task": task,
                         "model_state": name, "port": 50060])
        case "generate", "classify", "extract", "summarize", "verify":
            guard let prompt = obj["prompt"] as? String, !prompt.isEmpty else {
                return json(["id": id, "ok": false, "error": "missing_prompt"])
            }
            let maxTokens = (obj["max_tokens"] as? NSNumber)?.int32Value ?? 128
            let temperature = (obj["temperature"] as? NSNumber)?.floatValue ?? 0
            let started = Date()
            guard let cstr = prompt.withCString({
                misaka_task_infer($0, maxTokens, temperature)
            }) else {
                let err = String(cString: misaka_task_last_error())
                return json(["id": id, "ok": false,
                             "error": err.isEmpty ? "inference_failed" : err])
            }
            let text = String(cString: cstr)
            misaka_task_free_string(cstr)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return json(["id": id, "ok": true, "task": task,
                         "text": text, "elapsed_ms": ms])
        default:
            return json(["id": id, "ok": false, "error": "unknown_task"])
        }
    }
}

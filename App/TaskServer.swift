import Foundation
import Darwin

// Resident-AI task server: JSON Lines over TCP 127.0.0.1:50060.
// Reached from Last Order via USB port forwarding. No chat UI.
// Request:  {"id":"1","task":"generate","prompt":"...","max_tokens":128,"temperature":0}
//           {"id":"2","task":"ping"} / {"id":"3","task":"status"}
// Response: {"id":"1","ok":true,"text":"..."}
//           {"id":"1","ok":false,"error":"model_not_found: place model.gguf in Documents"}
// Model upload (sequential chunks, base64, offset-checked):
//   {"task":"upload_begin","size":382156480}
//   {"task":"upload_chunk","offset":0,"data":"<base64, <=512KB decoded>"}
//   {"task":"upload_end","size":382156480}  -> Documents/model.gguf
//   {"task":"upload_abort"} / {"task":"upload_status"}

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

    // Upload state. The server handles one client at a time, so no locking.
    private static var uploadHandle: FileHandle?
    private static var uploadExpected: Int64 = 0
    private static var uploadReceived: Int64 = 0

    private static var documentsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private static var tempURL: URL {
        documentsDir.appendingPathComponent("model.gguf.uploading")
    }
    private static var modelURL: URL {
        documentsDir.appendingPathComponent("model.gguf")
    }

    private static func uploadBegin(id: Any, obj: [String: Any]) -> Data {
        guard let size = (obj["size"] as? NSNumber)?.int64Value,
              size > 0, size <= 4_294_967_296 else {
            return json(["id": id, "ok": false, "error": "invalid_size"])
        }
        try? uploadHandle?.close()
        uploadHandle = nil
        try? FileManager.default.removeItem(at: tempURL)
        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: tempURL) else {
            return json(["id": id, "ok": false, "error": "temp_create_failed"])
        }
        uploadHandle = handle
        uploadExpected = size
        uploadReceived = 0
        return json(["id": id, "ok": true, "task": "upload_begin",
                     "expected": size, "received": 0])
    }

    private static func uploadChunk(id: Any, obj: [String: Any]) -> Data {
        guard let handle = uploadHandle else {
            return json(["id": id, "ok": false, "error": "no_upload_in_progress"])
        }
        guard let offset = (obj["offset"] as? NSNumber)?.int64Value,
              let b64 = obj["data"] as? String,
              let data = Data(base64Encoded: b64) else {
            return json(["id": id, "ok": false, "error": "invalid_chunk"])
        }
        guard offset == uploadReceived else {
            return json(["id": id, "ok": false, "error": "offset_mismatch",
                         "expected_offset": uploadReceived])
        }
        guard data.count <= 524_288,
              uploadReceived + Int64(data.count) <= uploadExpected else {
            return json(["id": id, "ok": false, "error": "chunk_too_large"])
        }
        try? handle.write(contentsOf: data)
        uploadReceived += Int64(data.count)
        return json(["id": id, "ok": true, "task": "upload_chunk",
                     "received": uploadReceived, "expected": uploadExpected])
    }

    private static func uploadEnd(id: Any, obj: [String: Any]) -> Data {
        guard let handle = uploadHandle else {
            return json(["id": id, "ok": false, "error": "no_upload_in_progress"])
        }
        let declared = (obj["size"] as? NSNumber)?.int64Value ?? uploadExpected
        guard uploadReceived == uploadExpected, declared == uploadExpected else {
            return json(["id": id, "ok": false, "error": "size_mismatch",
                         "received": uploadReceived, "expected": uploadExpected])
        }
        try? handle.synchronize()
        try? handle.close()
        uploadHandle = nil
        do {
            if FileManager.default.fileExists(atPath: modelURL.path) {
                try FileManager.default.removeItem(at: modelURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: modelURL)
        } catch {
            return json(["id": id, "ok": false, "error": "finalize_failed"])
        }
        let size = uploadExpected
        uploadExpected = 0
        uploadReceived = 0
        misaka_task_unload() // next inference reloads the new model
        return json(["id": id, "ok": true, "task": "upload_end",
                     "model_size": size, "model_state": "present"])
    }

    private static func uploadAbort(id: Any) -> Data {
        try? uploadHandle?.close()
        uploadHandle = nil
        try? FileManager.default.removeItem(at: tempURL)
        uploadExpected = 0
        uploadReceived = 0
        return json(["id": id, "ok": true, "task": "upload_abort"])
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
            var fields: [String: Any] = ["id": id, "ok": true, "task": task,
                         "version": "v12-pickup",
                         "model_state": name, "port": 50060,
                         "upload_received": uploadReceived,
                         "upload_expected": uploadExpected]
            for (k, v) in Observer.shared.statusFields() { fields[k] = v }
            return json(fields)
        case "observer_enable":
            let enabled = obj["enabled"] as? Bool ?? false
            Observer.shared.setEnabled(enabled)
            return json(["id": id, "ok": true, "task": task,
                         "observer_enabled": enabled])
        case "probe_network":
            // Allowlist-only; request may name a profile, never hosts/URLs.
            let profile = obj["profile"] as? String ?? "lan_core+internet_core"
            var result = Observer.shared.runProbe(profile: profile,
                                                  runId: obj["run_id"] as? String)
            result["id"] = id
            result["task"] = task
            return json(result)
        case "probe_pull":
            let fromSeq = (obj["from_seq"] as? NSNumber)?.intValue ?? 0
            let limit = (obj["limit"] as? NSNumber)?.intValue ?? 50
            var result = Observer.shared.probePull(fromSeq: fromSeq, limit: limit)
            result["id"] = id
            result["task"] = task
            return json(result)
        case "probe_ack":
            let acked = (obj["acked_seq"] as? NSNumber)?.intValue ?? 0
            var result = Observer.shared.probeAck(ackedSeq: acked)
            result["id"] = id
            result["task"] = task
            return json(result)
        case "summary_push":
            guard let summary = obj["summary"] as? [String: Any] else {
                return json(["id": id, "ok": false, "error": "missing_summary"])
            }
            Observer.shared.pushIndirectSummary(summary)
            return json(["id": id, "ok": true, "task": task])
        case "notify_local":
            // Auxiliary only. Fixed text; no caller-supplied body.
            Observer.shared.notifyLocal(key: "manual", title: "Sisters observer",
                                        body: "Observer check requested")
            return json(["id": id, "ok": true, "task": task])
        case "upload_begin":
            return uploadBegin(id: id, obj: obj)
        case "upload_chunk":
            return uploadChunk(id: id, obj: obj)
        case "upload_end":
            return uploadEnd(id: id, obj: obj)
        case "upload_abort":
            return uploadAbort(id: id)
        case "upload_status":
            return json(["id": id, "ok": true, "task": task,
                         "uploading": uploadHandle != nil,
                         "received": uploadReceived,
                         "expected": uploadExpected])
        case "web_search":
            guard let query = obj["query"] as? String, !query.isEmpty,
                  query.count <= 500 else {
                return json(["id": id, "ok": false, "error": "missing_query"])
            }
            let engine = obj["engine"] as? String ?? "bing"
            var result = WebSearchProbe.run(query: query, engine: engine)
            result["id"] = id
            result["task"] = task
            result["version"] = "v12-pickup"
            return json(result)
        case "pick_up":
            guard let candidates = obj["candidates"] as? [[String: Any]],
                  !candidates.isEmpty, candidates.count <= 50 else {
                return json(["id": id, "ok": false,
                             "error": "missing_candidates"])
            }
            let facility = obj["facility"] as? String ?? ""
            let top = (obj["top"] as? NSNumber)?.intValue ?? 5
            var result = PickUp.run(facility: facility,
                                    candidates: candidates, top: top)
            result["id"] = id
            result["task"] = task
            return json(result)
        case "generate", "classify", "extract", "summarize", "verify":
            guard let prompt = obj["prompt"] as? String, !prompt.isEmpty else {
                return json(["id": id, "ok": false, "error": "missing_prompt"])
            }
            let maxTokens = (obj["max_tokens"] as? NSNumber)?.int32Value ?? 128
            let temperature = (obj["temperature"] as? NSNumber)?.floatValue ?? 0
            // Optional GBNF grammar (root rule) constraining output shape.
            let grammar = obj["grammar"] as? String
            if let grammar, grammar.count > 8192 {
                return json(["id": id, "ok": false, "error": "grammar_too_large"])
            }
            let started = Date()
            let infer: () -> UnsafeMutablePointer<CChar>? = {
                if let grammar, !grammar.isEmpty {
                    return prompt.withCString { p in
                        grammar.withCString { g in
                            misaka_task_infer_grammar(p, maxTokens,
                                                      temperature, g)
                        }
                    }
                }
                return prompt.withCString {
                    misaka_task_infer($0, maxTokens, temperature)
                }
            }
            guard let cstr = infer() else {
                let err = String(cString: misaka_task_last_error())
                return json(["id": id, "ok": false,
                             "error": err.isEmpty ? "inference_failed" : err])
            }
            let text = String(cString: cstr)
            misaka_task_free_string(cstr)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return json(["id": id, "ok": true, "task": task,
                         "version": "v12-pickup",
                         "grammar_applied": grammar != nil && !(grammar!.isEmpty),
                         "text": text, "elapsed_ms": ms])
        default:
            return json(["id": id, "ok": false, "error": "unknown_task"])
        }
    }
}

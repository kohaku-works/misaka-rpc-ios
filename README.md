# Misaka RPC + Task (iPhone XS)

CPU-only worker for the Misaka network. A12 Metal init fails, so no GPU.

## Ports (127.0.0.1 only, reached via USB forwarding)

- `50052` — ggml RPC layer-split worker (llama.cpp b13598)
- `50060` — resident-AI task server, JSON Lines over TCP

## Task protocol

One JSON object per line, English + structured format. No chat UI.

```json
{"id":"1","task":"ping"}
{"id":"2","task":"generate","prompt":"Classify: ...","max_tokens":128,"temperature":0}
```

Tasks: `ping`, `status`, `generate`, `classify`, `extract`, `summarize`, `verify`
(the latter five all run inference on `prompt` as given).

Response:

```json
{"id":"2","ok":true,"task":"generate","text":"...","elapsed_ms":1234}
{"id":"2","ok":false,"error":"model_not_found: place model.gguf in Documents"}
```

## Model

Not bundled. Place a GGUF at `Documents/model.gguf` in the app container
(e.g. via Finder file sharing / pymobiledevice3 house-arrest). Context 2048,
4 threads, CPU only. Intended size class: 1-2B Q4.

Keep the app in the foreground. Free Apple ID signing expires in 7 days.

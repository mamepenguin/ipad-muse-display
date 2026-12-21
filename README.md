# Muse Smart Display for iPad mini 2

An experimental native iOS 12.2+ smart display client that brings the Muse gadget protocol to an **iPad mini 2** (`iPad4,4`, Apple A7, 1 GB RAM, iOS `12.5.7`).

See [ios-ble-probe/README.md](ios-ble-probe/README.md) for architecture, implemented features, build instructions, and iOS 12 compatibility notes.

## Highlights

- BLE discovery & Community Pairing v5 (works even though iOS omits `0xFFFF` ManufacturerData)
- Zero-dependency C99 `X25519` / `AES-256-GCM` Noise XX link and ~2h50m token rotation
- Local **"Hey Muse"** wake word (`libmuse_wakeword.a`, ExecuTorch + ESP-NN, ~0.4–0.9 ms/inference on A7)
- Prewarmed 24 kHz bidirectional realtime voice calls with live captions, barge-in, and chimes
- StandBy-style landscape UI with circular aura avatar (official MP4/still sync), clock, amber night mode, and 2-column settings/diagnostics sheet
- Main chat subscription (`POST /chat/subscribe`) with live spontaneous messages, activity state, and JPEG image thumbnail cards + fullscreen lightbox

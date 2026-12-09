# Changelog

## 1.0.1 (2026-12-08)

- Renamed the app to **AU NAM Capture** (and the repository to AUNamCapture). Settings and
  microphone permission carry over from 1.0.
- Release files are now named `AUNamCapture-<version>-macOS-arm64.zip` / `.dmg`.
- Copyright: Collin Meyer.

## 1.0 (2026-12-08)

First release.

- Host any third-party Audio Unit effect (AUv2/AUv3) and open its own window to dial in a sound.
- Monitor your guitar live through the plugin: choose the input device, input jack and output
  device, with an input level meter and a low-latency 128-frame buffer.
- One-button capture: renders NAM's v3 test signal through the plugin offline, runs NAM's data
  checks, trains an A2 model (3- and 8-channel WaveNets) for 100 epochs on the GPU with MLX,
  and saves `<Name>.nam` with output.wav, the plugin preset and a log.
- Progress with stages and time left; stop early and keep the best model.
- Optional .nam info (modeled by, gear, tone, levels), blank by default.
- `nam-train` command-line trainer for existing input/output pairs.
- Training matches NAM's Python simplified trainer; tests compare against PyTorch fixtures.

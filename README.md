# NAM Capture

A native macOS app that captures an Audio Unit plugin as a Neural Amp Modeler profile:

1. Pick an Audio Unit effect. Its window opens so you can dial in the sound, and you can audition it with a looping DI file or your interface input.
2. Render NAM's capture signal (`input.wav`, v3, 48 kHz) through the plugin offline. The app warms the plugin up with silence, removes its reported latency, and writes `output.wav` plus the plugin's state (`plugin-state.aupreset`).
3. Train an **A2** model natively on the GPU with MLX and export a `.nam` file.

## What "A2" means here

It's the configuration that NAM's simplified GUI and Colab trainers use today (`nam/train/_resources/config_model_packed.json` in neural-amp-modeler): two WaveNets with 3 and 8 channels (23 layers, LeakyReLU, head kernel 16, receptive field 6347) trained together, exported as a `SlimmableContainer` with `max_value` 0.5 and 1.0. NAMKit ports the whole simplified-trainer path:

| Step | Python source | Swift |
| --- | --- | --- |
| Input version detection (strong/weak MD5) | `core._detect_input_version` | `InputVersion.swift` |
| Blip latency calibration, v3 replicate-ESR check | `core._calibrate_latency_v_all`, `_check_v3` | `Latency.swift`, `DataPrep.swift` |
| Train/validation split, pre-silence and clip checks, delay, -18 dBFS normalization | `core._get_data_config`, `data.Dataset`, `NormalizeJointDatasetOutput` | `DataPrep.swift` |
| WaveNet forward | `models/wavenet/_layer_array.py` | `WaveNet.swift` (MLX) |
| Loss: MSE + 0.0005 × multi-resolution STFT (auraloss defaults); val ESR | `lightning_module.py`, `losses.py` | `Losses.swift` |
| Adam (lr 0.004, wd 3.17e-7), ExponentialLR 0.994, batch 16, ny 8192, best checkpoint per submodel | `config_model_packed.json`, `PackedBestCheckpoint` | `Trainer.swift` |
| Export, loudness/gain metadata, output-scale hook, weights hash | `exportable.py`, `base.py`, `_packed_wavenet.py`, `content_hash.py` | `NamExport.swift` |

Packed training sums the submodels' losses over the same batches with block-diagonal weights, so the submodels are independent; NAMKit trains them side by side with a summed loss, which is the same optimization.

## Build

Requires Xcode 16+ on Apple Silicon. MLX's Metal shaders are only compiled by Xcode's build system, so use `xcodebuild` rather than `swift build`:

```sh
cp /path/to/input.wav Support/input.wav   # optional: bundle NAM's capture signal in the app
scripts/build_app.sh                      # -> build/NAM Capture.app and build/bin/nam-train
scripts/test.sh                           # NAMKit tests against PyTorch fixtures
```

`nam-train` trains from an existing pair of files (for hardware reamps or comparing with the Python trainer):

```sh
build/bin/nam-train Support/input.wav output.wav --out ~/Desktop --name "My Amp" --epochs 100
```

## Tests

`Tests/NAMKitTests/Fixtures` were produced by `scripts/make_fixtures.py` with neural-amp-modeler c3eadd2 (random A2 submodels, their outputs, MSE/ESR/MRSTFT values, loudness, gain and weights hash). The tests check the Swift forward pass, losses, loudness/gain, hash, export layout and (with `NAM_INPUT_WAV` set) the data pipeline against them.

## Notes

- AUv2 and AUv3 effects are supported. VST3 hosting isn't implemented yet.
- If the plugin's output reaches 0 dBFS the trainer refuses the data, like the Python trainer. Turn the plugin's output down and render again.
- The replicate check compares the two validation passes at the start and end of the signal. Plugins with modulation, randomness or time-based effects fail it; turn those off or tick "Ignore data checks".

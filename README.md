<p align="center">
  <img src="Support/AppIcon-1024.png" width="128" alt="AU NAM Capture icon">
</p>

<h1 align="center">AU NAM Capture</h1>

<p align="center">
  Capture any Audio Unit plugin as a <a href="https://github.com/sdatkinson/neural-amp-modeler">Neural Amp Modeler</a> (.nam) profile, on your Mac, in one window.
</p>

<p align="center">
  <a href="../../releases/latest"><b>Download the latest release</b></a>
</p>

---

AU NAM Capture loads an amp, pedal or preamp plugin, lets you play your guitar through it while you dial in the sound, and then turns that sound into an A2 `.nam` model. It records the plugin with NAM's standard test signal and trains the model on your Mac's GPU. You don't need Python, a reamp box or a cloud notebook.

## Download

Get **`AUNamCapture-<version>-macOS-arm64.zip`** from the [Releases page](../../releases/latest), unzip it, and drag **AU NAM Capture.app** to your Applications folder. The zip also contains `nam-train`, a command-line trainer (see [below](#command-line-trainer)).

**Requirements:** macOS 14 Sonoma or later on an Apple Silicon Mac (M1 or newer).

**First launch:** release builds are not notarized by Apple, so macOS will block the first launch. To allow it:

1. Double-click the app. When macOS says it can't verify it, click **Done**.
2. Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to AU NAM Capture.

Or, from Terminal: `xattr -dr com.apple.quarantine "/Applications/AU NAM Capture.app"`.

The first time you turn on monitoring, macOS asks for microphone access. That's your audio interface input, so click **Allow**.

## How to use it

The window has three steps:

1. **Plugin.** Search the list of your installed Audio Units and pick one. Its own window opens so you can dial it in. (Apple's built-in utility effects are hidden.)
2. **Play.** Click **Monitor** to hear your guitar through the plugin, and watch the input meter. The gear button chooses the input device, the input jack your guitar is plugged into, and the output device. Your choices are remembered.
3. **Capture.** Type a name, choose where to save (default `~/Music/NAM Captures`), and click **Capture**. The app stops monitoring, renders NAM's test signal through the plugin, checks the recording, trains for 100 epochs and saves the model. A progress card shows each stage and the time left. **Stop and Save Best** ends early and keeps the best model so far.

Each capture gets its own folder:

```
NAM Captures/
  My Pedal/
    My Pedal.nam          the model
    output.wav            the plugin's recording of the test signal
    <Plugin>.aupreset     the exact plugin settings you captured
    capture-log.txt       what happened, step by step
```

**Edit Info…** next to the name adds optional details to the `.nam` file, such as who modeled it, gear make and model, gear type, tone type and levels. Everything starts blank, and blank fields are saved as empty, like the Python trainer does.

## Tips for good captures

- **Pedals, preamps, amps and amp + cab all work.** A pedal capture is just the pedal, so play it in front of an amp model and cab, like the real thing.
- **Turn off anything that changes over time:** modulation, delay, reverb, noise gates, auto-gain, random or "analog drift" features. The capture checks that the plugin sounds the same at the start and end of the test signal, and stops if it doesn't.
- **Keep the plugin's output below 0 dBFS.** If it clips, the app asks you to turn it down and try again.
- **One setting per capture.** Save each drive or tone setting you want as its own capture.
- **Plugins with oversampling or "HQ" modes:** use the setting you'd play with. Latency is measured and removed automatically.

## What "A2" means

A2 is the model that NAM's current simplified trainers (the GUI and Colab) produce. It is two WaveNets, with 3 and 8 channels, trained together: 23 layers, LeakyReLU, head kernel 16, receptive field 6347 samples. They're exported as one `SlimmableContainer` `.nam` file, so NAM players can choose the lighter or the fuller model.

AU NAM Capture's training library, **NAMKit**, is a Swift port of the Python trainer's simplified path, running on [MLX Swift](https://github.com/ml-explore/mlx-swift):

| Step | Python source (neural-amp-modeler) | Swift |
| --- | --- | --- |
| Input version detection (strong/weak MD5) | `core._detect_input_version` | `InputVersion.swift` |
| Blip latency calibration, v3 replicate-ESR check | `core._calibrate_latency_v_all`, `_check_v3` | `Latency.swift`, `DataPrep.swift` |
| Train/validation split, pre-silence and clip checks, delay, −18 dBFS normalization | `core._get_data_config`, `data.Dataset`, `NormalizeJointDatasetOutput` | `DataPrep.swift` |
| WaveNet forward pass | `models/wavenet/_layer_array.py` | `WaveNet.swift` |
| Loss: MSE + 0.0005 × multi-resolution STFT (auraloss defaults); validation ESR | `lightning_module.py`, `losses.py` | `Losses.swift` |
| Adam (lr 0.004, weight decay 3.17e-7), ExponentialLR 0.994, batch 16, ny 8192, best checkpoint per submodel | `config_model_packed.json`, `PackedBestCheckpoint` | `Trainer.swift` |
| Export, loudness/gain metadata, output-scale hook, weights hash | `exportable.py`, `base.py`, `_packed_wavenet.py`, `content_hash.py` | `NamExport.swift` |

The Python trainer packs both submodels into one network with block-diagonal weights, so they never interact. NAMKit trains them side by side on a summed loss, which is the same optimization.

### How it's checked

`Tests/NAMKitTests` compares NAMKit against fixtures produced by the Python trainer (`scripts/make_fixtures.py`, neural-amp-modeler `c3eadd2`):

- forward pass of random A2 submodels vs PyTorch, with both convolution implementations (max error about 1e-7 on the GPU)
- MSE, ESR and multi-resolution STFT loss values, and finite gradients
- loudness and gain metadata, weights hash and `.nam` export layout
- WAV reading and writing, and the full data-preparation pipeline on NAM's v3 input file

NAMKit turns off MLX's TF32 matrix multiplies so GPU results match PyTorch's float32. Without this, Apple M5 GPUs run them at reduced precision.

## Command-line trainer

`nam-train` trains from an existing input/output pair, for example a hardware reamp, or to compare with the Python trainer:

```sh
nam-train input.wav output.wav --out ~/Desktop --name "My Amp"
```

| Option | Meaning |
| --- | --- |
| `--out DIR` | where to write the `.nam` (default: current folder) |
| `--name NAME` | model name and file name |
| `--epochs N` | training epochs (default 100) |
| `--latency N` | set the latency in samples instead of measuring it |
| `--ignore-checks` | train even if the data checks fail |
| `--conv unfold\|conv1d` | convolution implementation (both give the same results) |
| `--no-compile` | don't compile the training step with MLX |
| `--seed N` | random seed for initialization and batch order |

Keep `nam-train` next to the `mlx.metallib` file and the `.bundle` folders it ships with.

## Build from source

You need macOS 14+ on Apple Silicon and Xcode 16 or newer, with the Metal Toolchain installed (`xcodebuild -downloadComponent MetalToolchain`). MLX's Metal shaders are compiled by Xcode's build system, so build with the scripts rather than `swift build`:

```sh
scripts/build_app.sh          # -> build/AU NAM Capture.app and build/bin/nam-train
scripts/test.sh               # runs NAMKit's tests on the GPU
scripts/package_release.sh    # -> dist/AUNamCapture-<version>-macOS-arm64.zip (+ .sha256)
```

`Support/input.wav` is NAM's standard v3 capture signal, which the app bundles and renders through the plugin. It comes from the Neural Amp Modeler project, unmodified. `scripts/make_icon.sh` redraws the app icon from `scripts/make_icon.swift`.

### Project layout

```
Sources/
  NAMKit/          data prep, WaveNet, losses, trainer and .nam export (MLX)
  NAMCaptureApp/   the SwiftUI app: plugin hosting, monitoring, capture
  nam-train/       command-line trainer
Tests/NAMKitTests/ tests against Python-trainer fixtures
scripts/           build, test, packaging, icon and fixture scripts
Support/           Info.plist, app icon, NAM's input.wav
```

## Limitations

- Audio Units (AUv2 and AUv3) only; VST3 plugins aren't supported yet.
- Training takes about 50 minutes for 100 epochs on an Apple M5; older chips are slower.
- Two identical captures won't be bit-for-bit identical: GPU reductions vary slightly from run to run, as with PyTorch on a GPU.
- Plugins with time-based or random behavior fail the repeatability check (this is intended; see the tips above).

## Acknowledgements

- [Neural Amp Modeler](https://github.com/sdatkinson/neural-amp-modeler) by Steven Atkinson: the model, training recipe, data checks and `.nam` format that AU NAM Capture ports. AU NAM Capture is an independent project, not affiliated with or endorsed by NAM.
- [MLX Swift](https://github.com/ml-explore/mlx-swift) by Apple, for GPU training.

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for their licenses.

## License

MIT. See [LICENSE](LICENSE).

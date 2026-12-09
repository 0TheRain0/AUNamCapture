# Third-party notices

## neural-amp-modeler
NAMKit ports the A2 training recipe, data checks, latency calibration, loudness metadata,
weights hash and .nam export format from https://github.com/sdatkinson/neural-amp-modeler
(commit c3eadd2). `Sources/NAMKit/Resources/loudness_input.wav` is copied from that project.

MIT License, Copyright (c) 2019-2025 Steven Atkinson

Permission is hereby granted, free of charge, to any person obtaining a copy of this software
and associated documentation files (the "Software"), to deal in the Software without
restriction, including without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or
substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING
BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## MLX Swift
https://github.com/ml-explore/mlx-swift, MIT License, Copyright © 2024 Apple Inc.

## NAM capture signal (input.wav)
`Support/input.wav` is NAM's standardized v3 capture signal (48 kHz), created and distributed
by the Neural Amp Modeler project (Steven Atkinson) for training, from
https://neural-amp-modeler.readthedocs.io/en/latest/tutorials/colab.html. It is included
unmodified so the app can render it through plugins; all credit to the NAM project.

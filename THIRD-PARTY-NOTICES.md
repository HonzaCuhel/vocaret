# Third-party notices

Vocaret is licensed under the Apache License 2.0 (see `LICENSE`). It builds on the
following third-party components. Each remains under its own license and
copyright.

## Statically linked into the Vocaret binary

| Component | Copyright | License |
|---|---|---|
| [FluidAudio](https://github.com/FluidInference/FluidAudio) | © FluidInference | Apache-2.0 |

Apache-2.0 components are used unmodified; a copy of the Apache License 2.0 is
included as `LICENSE`. MIT components require their copyright notice to be
preserved, which this file does.

## Downloaded at runtime (not distributed with Vocaret)

**Nemotron Unified ASR 0.6B (default speech engine)** — © NVIDIA Corporation.
The [original model weights](https://huggingface.co/nvidia/nemotron-labs-unified-asr-0.6b)
are provided under OpenMDW 1.1. Fluid Inference provides the
[Core ML conversion](https://huggingface.co/FluidInference/nemotron-labs-unified-asr-0.6b-coreml)
downloaded on demand when first used for local transcription or recovery.

**Parakeet TDT 0.6B v3 (optional speech engine)** — © NVIDIA Corporation,
[CC-BY-4.0](https://creativecommons.org/licenses/by/4.0/). Original model:
[nvidia/parakeet-tdt-0.6b-v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3);
the Core ML conversion Vocaret downloads when Parakeet is used (~500 MB) is hosted at
[FluidInference/parakeet-tdt-0.6b-v3-coreml](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml)
and stored in `~/Library/Application Support/Vocaret/Models/parakeet-tdt-0.6b-v3`. Not
redistributed by Vocaret.

## Optional, installed by the user (not distributed with Vocaret)

**llama.cpp** — © 2023 The ggml authors, MIT licensed. Installed by the user via
Homebrew (`brew install llama.cpp`). Vocaret launches `llama-server` as a separate
process and talks to it over localhost HTTP; it does not link against or
redistribute llama.cpp.

**Qwen3-4B-Instruct-2507 (GGUF)** — © Alibaba Cloud, Apache-2.0 licensed.
Downloaded by `scripts/setup_llm.sh` from
[unsloth/Qwen3-4B-Instruct-2507-GGUF](https://huggingface.co/unsloth/Qwen3-4B-Instruct-2507-GGUF)
into `~/Library/Application Support/Vocaret/Models`. Not redistributed by Vocaret.

## Apple frameworks

Vocaret uses AppKit, AVFoundation, CoreAudio, CoreML, Carbon (HIToolbox),
ApplicationServices and ServiceManagement from the macOS SDK under the Apple
SDK license terms.

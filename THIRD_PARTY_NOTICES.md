# Third-party notices

The [Apache License 2.0](LICENSE) covers Open Scribe’s own source, text and images. It does not cover the material below, which keeps its own terms.

## Speaker models

`FBank.mlmodelc` and `Embedding.mlmodelc` are Core ML conversions of parts of pyannote’s Community-1 speaker diarization pipeline, made by Fluid Inference. They are licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). They are not stored in this repository. `Scripts/models.sh` downloads them from a pinned release, checks them against `Scripts/Models.sha256`, and the build copies them into the app.

- Original pipeline: [pyannote/speaker-diarization-community-1](https://huggingface.co/pyannote/speaker-diarization-community-1) by pyannote
- Embedding model: a [WeSpeaker](https://github.com/wenet-e2e/wespeaker) ResNet34
- Conversion: [FluidInference/speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml/tree/7eab74f3463c736418d0eb10296261ae581146c9) at `7eab74f3463c736418d0eb10296261ae581146c9`
- Changes: Fluid Inference converted the PyTorch components to Core ML with fixed and enumerated input shapes, separated the FBank step from the embedding model and compiled both for Apple platforms. Open Scribe makes no further changes.

Fluid Inference’s own notice and the full CC BY 4.0 text ship beside the models, as `NOTICE.md` and `LICENSE` in `Open Scribe.app/Contents/Resources/Models`. That notice also describes models Open Scribe does not include, such as the segmentation and PLDA files.

The conversion’s authors ask that this paper be cited for the embedding model:

> Hongji Wang, Chengdong Liang, Shuai Wang, Zhengyang Chen, Binbin Zhang, Xu Xiang, Yanlei Deng and Yanmin Qian. “Wespeaker: A research and production oriented speaker embedding learning toolkit.” ICASSP 2023.

## Supplied by macOS

Apple’s speech and language models, system fonts and symbols come from macOS under Apple’s terms. They are not part of this repository or the app bundle.

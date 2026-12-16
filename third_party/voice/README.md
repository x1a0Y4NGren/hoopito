# Android 离线语音计分

Android 构建直接读取本目录的 AAR 与 `assets/hoopito_voice`。Gradle 的
`verifyVoiceInputs` 在构建前按 [SHA256SUMS](SHA256SUMS) 核验文件。
应用运行时无需下载模型。更新版本时应重新确认来源、许可和摘要，并在真机复测。

## 上游文件

- [sherpa-onnx v2.0.4 的 Android 静态链接 AAR](https://github.com/k2-fsa/sherpa-onnx/releases/expanded_assets/v2.0.4) 使用同名原件，其中包含 ONNX Runtime。Android 原生库和 Kotlin API 使用同一版本。保留应用支持的 arm64-v8a、armeabi-v7a 和 x86_64。
- [Silero VAD](https://github.com/snakers4/silero-vad) 使用 sherpa-onnx [asr-models](https://github.com/k2-fsa/sherpa-onnx/releases/expanded_assets/asr-models) 中的 `silero_vad.onnx` 原件。
- [中英 Zipformer 关键词模型](https://github.com/k2-fsa/sherpa-onnx/releases/expanded_assets/kws-models) 取自 `sherpa-onnx-kws-zipformer-zh-en-3M-2025-12-20.tar.bz2`，原包 SHA-256 为 `68447f4fbc67e70eee3a93961f36e81e98f47aef73ce7e7ca00885c6cd3616a6`。解包后只取 SHA256SUMS 中列出的 chunk-16 量化 encoder、量化 joiner、浮点 decoder 和 tokens.txt，保留原始字节。上游维护者在 [#3802](https://github.com/k2-fsa/sherpa-onnx/issues/3802) 确认此模型采用 Apache-2.0。

许可说明见 [第三方声明](../../docs/legal/THIRD_PARTY_NOTICES.md)。

## 口令与验证

`keywords.txt` 是球豆的普通话词表。按下面顺序生成整句，不带标点和空格。使用
`sherpa-onnx==2.0.4`、`pypinyin==0.55.0`、`sentencepiece==0.2.3`
和上述 `tokens.txt`，对每句调用 `sherpa_onnx.utils.text2token([phrase], "tokens.txt", "ppinyin")[0]`。
以一个空格连接音素，追加一个空格、`@`、标签及 LF，使用 UTF-8 无 BOM 编码。

1. 先红方后蓝方，分别以「球豆红方加」「球豆蓝方加」为前缀，依次接「一分」「两分」「二分」「三分」「一球」。标签依次为 `red1`、`red2`、`red2`、`red3`、`redBall`，蓝方把前缀替换为 `blue`。
2. 「球豆撤销」标为 `undo`，「球豆报比分」标为 `report`。
3. 按同样顺序遍历红蓝两方的加分前缀，依次接四、五、六、七、八、九、十、零和「分」。这些相似音均标为 `rejected`，避免强制匹配到合法分值。

升级词表时，须同时核对 Kotlin 的整句音素校验。用 16 kHz 单声道音频分别测试连读和唤醒词后的短停顿，再测日常对话、缺省唤醒词、额外字词、队色和分值混淆、连说两条命令。合成音频用于开发调参。正式验收还需在球场上核对漏记、误记、重复记分和播报回声。

## 备用普通话播报

手机缺少离线普通话语音或系统合成失败时，`VoicePhrases` 用 [24 个固定片段](assets/hoopito_voice/phrases) 拼出得分与比分。各片段为 16 kHz 单声道、16 位有符号小端 PCM，无文件头，共 515,924 字节。片段由 [Kokoro-82M-v1.1-zh](https://huggingface.co/hexgrad/Kokoro-82M-v1.1-zh) 在开发机上合成，APK 只包含片段。合成模型与上游分发包的许可证为 Apache-2.0。

复现合成流程时，从 [sherpa-onnx 的 tts-models](https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-multi-lang-v1_1.tar.bz2) 下载 `kokoro-multi-lang-v1_1.tar.bz2`，核对 SHA-256 为 `b78e1ac42b852e839cceaafbe88f66806bf5860992d1d7b9a3f2ad1198427aed`。在仓库外解压，在解压目录的父目录运行下方脚本。原环境为 Windows x64、Python 3.13.13、`sherpa-onnx==2.0.4`、`numpy==2.4.6` 和 `soxr==1.2.0`。

模型每次合成的音频可能有细微差异。普通构建直接使用校验过的片段。重新生成时，先试听每项和拼接后的比分，特别检查一、二、十、百、千的发音与尾音。`lengths` 以 10 毫秒为单位，针对本组数字裁去尾部停顿。替换片段后重新计算其 SHA-256，更新本目录的 `SHA256SUMS`。

```python
from pathlib import Path

import numpy as np
import sherpa_onnx as so
import soxr

model = Path("kokoro-multi-lang-v1_1")
kokoro = so.OfflineTtsKokoroModelConfig(
    model=str(model / "model.onnx"),
    voices=str(model / "voices.bin"),
    tokens=str(model / "tokens.txt"),
    lexicon=str(model / "lexicon-zh.txt"),
)
tts = so.OfflineTts(so.OfflineTtsConfig(
    model=so.OfflineTtsModelConfig(kokoro=kokoro, num_threads=2)
))
texts = {
    "red1": "红方加一分", "red2": "红方加两分", "red3": "红方加三分",
    "blue1": "蓝方加一分", "blue2": "蓝方加两分", "blue3": "蓝方加三分",
    "score": "当前比分", "red": "红方", "blue": "蓝方",
    "undo": "已撤销", "trialUndo": "已识别撤销口令",
    **{str(i): c for i, c in enumerate("零一二三四五六七八九十")},
    "100": "百", "1000": "千",
}
lengths = {
    "0": 32, "1": 29, "2": 31, "3": 37, "4": 36, "5": 31, "6": 31,
    "7": 31, "8": 28, "9": 28, "10": 32, "100": 30, "1000": 33,
}
out = Path("phrases")
out.mkdir(exist_ok=True)
for name, text in texts.items():
    speech = tts.generate(text=text + "。", sid=3, speed=1.06 if len(text) > 1 else 1.15)
    a = soxr.resample(np.array(speech.samples, dtype=np.float32),
                      speech.sample_rate, 16000, quality="HQ")
    active = np.flatnonzero(abs(a) > 0.005 * abs(a).max())
    a = a[max(0, active[0] - 240):active[-1] + 241].copy()
    a[:96] *= np.linspace(0, 1, 96)
    a[-96:] *= np.linspace(1, 0, 96)
    a *= min(0.88 / abs(a).max(), 0.14 / np.sqrt(np.mean(a * a)))
    pcm = np.rint(a * 32767).astype("<i2")
    if name in lengths:
        data = pcm[:lengths[name] * 160].astype(np.float32)
        data *= 0.80
        data[-320:] *= np.linspace(1, 0, 320)
        pcm = np.rint(data).astype("<i2")
    (out / (name + ".pcm")).write_bytes(pcm.tobytes())
```

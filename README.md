<p align="center">
  <img src="https://raw.githubusercontent.com/NeiroProjectX/.github/main/neiro-banner.png" width="540" alt="Neiro">
</p>

<h1 align="center">为 iOS 而生的原生 ASMR 播放器</h1>

<p align="center">
  Neiro 是一款非托管、只读的 <strong>iOS 原生 ASMR 客户端</strong>，<br>
  支持连接 ASMR.ONE、外部音源与自建服务器。
</p>

<p align="center">
  它将作品发现、全屏音视频与底层 C11 音效、本地字幕归档、<br>
  多账号离线缓存及听觉档案，自然地收拢在同一套流畅体验之中。
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Swift-5.9-FA7343?logo=swift&logoColor=white&labelColor=1F1F23" alt="Swift 5.9">
  <img src="https://img.shields.io/badge/iOS-17.0%2B-1F1F23?logo=apple&logoColor=white" alt="iOS 17.0+">
  <img src="https://img.shields.io/badge/SwiftUI-BE4041?logo=swift&logoColor=white" alt="SwiftUI">
  <img src="https://img.shields.io/badge/Audio_DSP-C11-BE4041?logo=c&logoColor=white&labelColor=1F1F23" alt="C11 Audio DSP">
</p>

<p align="center">
  <a href="https://github.com/NeiroProjectX/Neiro/releases"><img src="https://img.shields.io/github/v/release/NeiroProjectX/Neiro?label=Release&logo=github&logoColor=white&labelColor=1F1F23&color=BE4041" alt="Release"></a>
  <a href="https://github.com/NeiroProjectX/Neiro/issues"><img src="https://img.shields.io/github/issues/NeiroProjectX/Neiro?label=Issues&logo=github&logoColor=white&labelColor=1F1F23&color=BE4041" alt="Issues"></a><br>
  <a href="https://t.me/+kwwQcfxFvU9kZjhi"><img src="https://img.shields.io/badge/Telegram-交流群-26A5E4?logo=telegram&logoColor=white&labelColor=1F1F23" alt="Telegram 交流群"></a>
  <a href="https://afdian.com/a/yuunagi"><img src="https://img.shields.io/badge/爱发电-支持作者-946CE6?logo=afdian&logoColor=white&labelColor=1F1F23" alt="爱发电支持作者"></a>
</p>

---

## 界面预览

### 浏览与快捷交互

双列卡片与单列列表随心切换，长按即可预览作品并唤起快捷菜单。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/NeiroProjectX/.github/main/showcase/showcase-browse-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/NeiroProjectX/.github/main/showcase/showcase-browse-light.png">
    <img src="https://raw.githubusercontent.com/NeiroProjectX/.github/main/showcase/showcase-browse-dark.png" width="720" alt="Neiro 主页卡片、列表与长按快捷菜单">
  </picture>
</p>

### 详情与沉浸播放

详情页清晰呈现目录树与作品关联；播放时可无缝衔接音视频画中画、本地归档字幕、C11 音效调节与锁屏伪装。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/NeiroProjectX/.github/main/showcase/showcase-player-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/NeiroProjectX/.github/main/showcase/showcase-player-light.png">
    <img src="https://raw.githubusercontent.com/NeiroProjectX/.github/main/showcase/showcase-player-dark.png" width="720" alt="Neiro 作品详情、全屏播放器与锁屏伪装">
  </picture>
</p>

### 多账号、多源与听觉档案

不同账户与本地记录相互隔离，可随处切换外源或自建服务测速节点，并在本地生成昼夜节律与收听热力图。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/NeiroProjectX/.github/main/showcase/showcase-ecosystem-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/NeiroProjectX/.github/main/showcase/showcase-ecosystem-light.png">
    <img src="https://raw.githubusercontent.com/NeiroProjectX/.github/main/showcase/showcase-ecosystem-dark.png" width="720" alt="Neiro 多账号切换、网络节点测速与收听统计">
  </picture>
</p>

---

## 获取与构建

前往 [Releases](https://github.com/NeiroProjectX/Neiro/releases) 获取无签名 IPA（支持 AltStore / SideStore 订阅 `altstore-source.json` 与 `SHA-256` 校验）。

<details>
<summary>macOS 本地源码构建与目录结构</summary>

```bash
brew install xcodegen
./tools/build_archive_dependencies.sh
xcodegen generate && open Neiro.xcodeproj
./tools/build_unsigned_ipa.sh
```

```text
NeiroApp/
├─ Sources/         App · DesignSystem · Features · Models · Services (C11 DSP)
├─ NativeArchive/   C++ 归档解码桥接（ZIP / RAR / 7z）
├─ Resources/       图标 · 三语本地化 · 许可声明
└─ Tests/           单元、DSP 与 UI 回归测试
```

</details>

<p align="center">
  <img src="https://raw.githubusercontent.com/NeiroProjectX/.github/main/divider.png" width="280" height="6" alt="">
</p>

<p align="center">
  <a href="https://afdian.com/a/yuunagi"><img src="https://img.shields.io/badge/爱发电-支持作者-946CE6?logo=afdian&logoColor=white&labelColor=1F1F23" alt="爱发电支持作者"></a>
  <a href="https://t.me/+kwwQcfxFvU9kZjhi"><img src="https://img.shields.io/badge/Telegram-交流群-26A5E4?logo=telegram&logoColor=white&labelColor=1F1F23" alt="Telegram 交流群"></a>
  <a href="https://github.com/NeiroProjectX/Neiro/issues"><img src="https://img.shields.io/badge/GitHub-Issues-BE4041?logo=github&logoColor=white&labelColor=1F1F23" alt="GitHub Issues"></a>
</p>

<p align="center">
  <sub>非托管只读客户端 · 仅按需读取公开及自配置接口 · 凭据由系统 Keychain 保护</sub>
</p>

<p align="center">
  <sub>源代码按 <a href="LICENSE">GNU GPL v3</a> 或更新版本发布，第三方声明见 <a href="NOTICE">NOTICE</a></sub><br>
  <sub><code>Neiro</code> 名称、应用图标与视觉资产保留版权</sub>
</p>

<p align="center">
  <sub>Copyright © 2026 Aizawa</sub>
</p>

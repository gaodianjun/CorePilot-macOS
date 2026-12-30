# 芯控 · CorePilot

让 Mac 上的后台应用少抢资源，而不用把它们一个个关掉。芯控是我为自己的 Mac 写的工具，也是我第一个公开源码的个人项目。—— [gaodianjun](https://github.com/gaodianjun)

[![下载 macOS 安装包](https://img.shields.io/badge/下载_macOS_安装包-DMG_v1.4.1-28765A?style=for-the-badge)](https://github.com/gaodianjun/CorePilot-macOS/releases/download/v1.4.1/CorePilot-1.4.1-arm64.dmg)

**[直接下载 DMG（Apple 芯片）](https://github.com/gaodianjun/CorePilot-macOS/releases/download/v1.4.1/CorePilot-1.4.1-arm64.dmg)** · [版本说明](https://github.com/gaodianjun/CorePilot-macOS/releases/tag/v1.4.1) · [本机编译安装](#本机编译安装) · [使用许可](LICENSE)

**预览版，未经 Apple 公证。** 打开 DMG，将「芯控」拖入「应用程序」。此版本为临时签名，macOS 可能阻止首次打开；不建议关闭系统安全保护。不接受此分发方式时，可以审阅源码并在本机编译。仅在需要启用后台规则且信任应用时，才授予管理员权限。

安装包 SHA-256：`6f855af08b7da58819ba6fa91bfa586ac967600c3bebfe118c32ce89ce665490`。

## 它能做什么？

- **仅后台降速**：切到别的应用时降低目标进程的调度优先级，切回时恢复。适合希望虚拟机后台继续工作、又不想它抢占前台资源的情形。
- **始终降速 / 后台暂停**：前者让应用在前后台都以较低优先级运行，后者让它在后台停止、回到前台再继续。直播、音频、正在写盘的应用不宜随意暂停。
- **可选 CPU 时间配额（1%–70%）**：间歇放行受管进程。50% 指长期约一半时间允许运行，并非只能用半颗核，也不是整机省电 50%。不设配额也能单独降低优先级。
- 查看受管应用的 CPU、内存与近期历史，按需要开启菜单栏指标；规则和采样数据保存在本机。芯控不能给应用设置内存硬上限，也不会把进程绑定到指定核心。

## 哪些 Mac 可以用？

| 项目 | 范围 |
| --- | --- |
| 已验证设备 | Apple M5 Pro Mac。未逐一测试其他芯片或 macOS 版本。 |
| 构建目标 | Apple 芯片（arm64），最低部署目标 macOS 14.0；部署目标不是所有系统版本均已验收的保证。 |
| 其他 M 系列 | 不按芯片代数限制。M1 至 M4、其他 M5 型号以及 M6，如满足架构与系统要求，预计可运行，但不标为已验证。温度、功率与核心簇统计取决于硬件和系统提供的数据。 |
| Intel Mac | 本次不提供 Intel 构建或兼容性承诺。 |

## 本机编译安装

需要 Apple 芯片 Mac 和 Swift 6 工具链（Xcode 或匹配的 Command Line Tools）。在源码目录执行：

```sh
zsh Scripts/build-app.sh
```

将生成的 `dist/芯控.app` 拖到「应用程序」后打开。构建脚本使用本机临时签名，不是 Apple Developer ID 签名和公证。需要后台规则时，在芯控内安装后台服务，并在系统对话框中完成管理员授权。后台服务独立于主窗口；不用时可从应用内选择「停止并移除后台服务」。

开发者可运行 `swift run CorePilotSelfTests`；完整 Xcode 环境下可运行 `swift test`。自行生成磁盘镜像可运行 `zsh Scripts/build-dmg.sh`，请在专用构建目录操作，该脚本会替换 `dist/` 下旧的芯控镜像。

## 版权与反馈

© 2026 gaodianjun。**源码公开，个人及日常办公自用免费，不授权拿芯控本身赚钱。** 你可以用它管理工作 Mac；未经许可，不能转卖、收费分发或集成进收费产品。完整条款见 [LICENSE](LICENSE)。这不是 MIT 或 GPL 许可。

反馈兼容性时，请注明芯片型号、macOS 版本、芯控版本及具体现象。不必上传完整进程清单、个人路径或规则文件。

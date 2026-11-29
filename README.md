<div align="center">

# 近传 · NearTransfer

让文件、文字和图片，在 iPhone 与 Windows 之间流动。

[下载最新版](https://github.com/yc2334756386-tech/NearTransfer-Clipboard-Public/releases/latest) · [自签安装](docs/SELF_SIGNING.md)

</div>

![近传双端界面](docs/images/neartransfer-hero.png)

同一局域网自动发现，配对后记住设备。照片、视频和文件保持原始内容，支持断点续传；Windows 可自定义接收位置，也可以从文件右键菜单直接发送。

## 剪贴板接力

![剪贴板接力](docs/images/clipboard-relay.png)

首页的“发送本机 / 使用电脑（手机）”按钮支持文字和图片，收到对方回执后显示成功。复制内容不会自动覆盖另一台设备。

**iPhone 后台发送：** 在快捷指令 App 新建快捷指令，按顺序添加：

1. 系统动作 **获取剪贴板**。
2. 近传动作 **发送手机剪贴板到电脑**，把“剪贴板内容”连接到上一步结果。

“电脑”参数可选，默认使用近传上次选择的电脑。复制文字或图片后运行，无需切换到近传。第一次先打开近传完成配对，并允许系统要求的局域网/内容访问；电脑端保持运行。后台执行仍受系统运行时间和锁屏权限限制，不能承诺无限后台运行。

新版图片接力支持 **128 MB、1 亿像素**，iPhone 主动发送图片使用二进制上传，避免 Base64 额外占用。超过旧版 32 MB 限制需更新 Windows 至 **0.7.3.1**。超过新版上限的图片可使用原文件传输。

## 安装

| 平台 | 下载 | 使用方式 |
| --- | --- | --- |
| Windows x64 | `.msi` | 安装后从桌面或开始菜单打开 |
| Windows x64 | `.zip` | 完整解压，运行 `NearTransfer.exe` |
| iOS 26+ | `full-self-sign.ipa` | 用自己的证书同时签主 App 和分享扩展 |

主 App 与分享扩展自动查找自签后**实际授权且可访问**的共同 App Group，支持签名工具改写组名。原默认组为 `group.dev.neartransfer.app`。如果签名未授予共同容器，会保留独立分享模式；App 本身不能创建签名未授权的权限。

普通文件使用局域网直传；配对和剪贴板使用证书固定的 HTTPS。请在可信局域网使用。

## 源码与构建

iOS 基于原 0.7.4 SwiftUI 工程，当前构建号 14；Windows 基于原 0.7.3 桌面端增加本次剪贴板协议。

Actions 手动编译 iPhone arm64 主应用和分享扩展。Windows 由 `tools/build_windows.py` 构建，再用 Python 3.12 的 `tools/package_windows.py` 打包 MSI/ZIP。发布页只提供一个 IPA、一个 Windows ZIP 和一个 MSI；GitHub 自动提供源码 ZIP/tar.gz。

按本次交付要求仅编译打包，未运行设备、模拟器或单元测试。

# MusicFree iOS IPA 构建壳仓库

本仓库**不存放 MusicFree 源码**，只保存云端编译所需的脚本与 GitHub Actions 工作流。
每次构建时从官方 [`maotoumao/MusicFree`](https://github.com/maotoumao/MusicFree) 拉取指定 tag 的源码，注入本地定制后编译出未签名 IPA。

## 仓库内容

| 文件 | 用途 |
|---|---|
| `.github/workflows/build-ios-ipa.yml` | 云端编译工作流（手动触发，可选上游 tag，默认 `v1.0.1`） |
| `scripts/build-ios-ipa.sh` | 幂等注入定制 + Archive + 打包 + 验证；支持 `SOURCE_DIR` / `IPA_OUTPUT_DIR` |
| `Gemfile` / `Gemfile.lock` | 锁定 CocoaPods 1.15.2（与本机验证一致，避免新版破坏 Xcode 工程） |

## 如何出包

1. 打开本仓库 **Actions** → **Build iOS IPA** → **Run workflow**。
2. `upstream_ref` 填官方 tag（默认 `v1.0.1`），运行。
3. 构建完成后在本次 run 页面下载 Artifact **`musicfree-ios-unsigned`**。

产物特征：`arm64` 真机包、未签名、**未加密（`cryptid=0`，可被第三方工具重签）**、`main.jsbundle` 已内嵌（脱离 Metro 独立运行）、版本对齐上游 `package.json`、`MinimumOSVersion = 16.4`。

## 签名与安装

IPA **未签名**，必须用第三方工具（Sideloadly / AltStore / ESign）以个人 Apple ID 重签后安装到真机；免费证书通常 7 天有效。手机需开启开发者模式。

> 最低 iOS 16.4：这是 Expo SDK 58 / RN 0.88 的硬性要求，与打包方式无关。iOS 16.1 等更低系统无法运行。

## 注入的定制（脚本幂等完成，上游更新不会丢）

1. `expo-modules-jsi` 的 Swift 6 兼容补丁（[expo/expo#52754](https://github.com/expo/expo/issues/52754)）
2. 三语作者栏：`猫头猫(道宏专用)` / `貓頭貓(道宏專用)` / `maotoumao (Daohong's build)`
3. 启动页 logo 下方：`道宏专用版`
4. `MARKETING_VERSION` 对齐 `package.json` 版本

## 合规

上游为 AGPL-3.0。本仓库仅用于个人自编译/研究，产物不分发、不商业化、不上架商店。

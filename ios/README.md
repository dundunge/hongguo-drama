# 红果短剧 iPad 版（TrollStore）

iPadOS 16+ 原生壳：WKWebView 复用桌面版界面与来源逻辑，Swift 负责网络、存储、加解密、CENC 落盘解密与本机媒体服务。
产物为未经 Apple 签名、ad-hoc 签名的 `.ipa`，**只能用巨魔（TrollStore）安装**。

## 一、远端打包（推荐）

1. 把本仓库 Fork / 推送到你自己的 GitHub 仓库，在仓库的 **Actions** 页面启用工作流。
2. 触发方式任选其一：
   - 推送任何 `ios/**` 或 `.github/workflows/ios-ipa.yml` 的改动，自动构建；
   - Actions → **iPad IPA (TrollStore)** → **Run workflow**，可填写 `ipa_version`（默认 `8.5`，只能是数字和点）。
3. 约 10～20 分钟后，在本次运行页面的 **Artifacts** 下载 `Hongguo-<版本>-ipad-trollstore.ipa`（zip 包内含 `.ipa` 与 `SHA256SUMS.txt`）。
4. 可选校验：`shasum -a 256 -c SHA256SUMS.txt`。

工作流（`macos-15`）依次执行：Node 单测 → Swift Core 实跑单测 → 生成图标 → XcodeGen 生成工程 → `xcodebuild` 无签名编译 arm64 →
`codesign --sign -` 写入 `App/HongguoIPad.entitlements` → 打包 `Payload/HongguoIPad.app` → 产物门禁（arm64、Info.plist、
`web-assets` 六个文件非空、zip 顶层结构、entitlements）→ 上传 Artifact 并在运行摘要中给出 SHA-256。

## 二、安装

1. 把 `.ipa` 传到 iPad（隔空投送、文件 App、网盘均可）。
2. 用「分享 → TrollStore」或在 TrollStore 内点 `+` → **Install IPA File** 安装。
3. 设备系统必须在 TrollStore 支持范围内（以 TrollStore 官方说明为准），且不低于 iPadOS 16.0。

## 三、已支持能力

- 官网目录、搜索、详情、全集分集和多来源切换。在线打开一集时，App 先将整集下载到磁盘，CENC 加密片会自动在磁盘上使用硬件加速解密。准备完成后，通过本机 HTTP Range 流式播放，支持拖动进度。
- 保存到「已下载」的剧集可离线播放。
- 红果官网账号登录（独立无痕登录页，关闭即清空），凭据经 Keychain 主密钥 AES-GCM 加密保存。
- 后台音频、画中画、元素全屏、播放时屏幕常亮；横竖屏、分屏 / 台前调度，任意尺寸 iPad 全分辨率无黑边。

## 四、本机开发与验证

需要 macOS + Node 22（远端编译 `.ipa` 才需要 Xcode）：

```bash
npm ci && npm --prefix ios ci
node ios/bundle.cjs && npm --prefix ios test   # Web 层打包 + Node 单测
bash ios/scripts/test-swift-core.sh            # 全部 Swift 语法检查 + iOS 16 macabi 类型检查 + Core 实跑单测
bash ios/scripts/generate-appicon.sh           # 由 build/icon.png 生成 ios/build/Assets.xcassets
cd ios && xcodegen generate                    # 需要 Xcode 与 xcodegen，生成 HongguoIPad.xcodeproj
```

`test-swift-core.sh` 会自动跳过与当前 `swiftc` 不兼容的 SDK（例如由更新 Swift 构建的 `MacOSX27.0.sdk`），也可用
`HG_MACOS_SDK=/path/to/MacOSX.sdk` 显式指定。

目录速览：

| 路径 | 内容 |
| --- | --- |
| `web/native-protocol.js` | JS ⇄ Swift 桥协议（唯一契约来源） |
| `App/Core/` | 纯 Foundation 核心：协议常量、HostGuard、加解密、存储、CENC 解密、网络、本机 HTTP 服务、桥分发、登录 Cookie |
| `App/*.swift` | UIKit / WebKit 宿主：AppDelegate、SceneDelegate、MainViewController、LoginWebViewController |
| `tests/` | Node 单测、Swift Core 实跑单测及其 Node 夹具生成器 |
| `project.yml` | XcodeGen 工程定义（`build/` 与 `*.xcodeproj` 均为生成物，不入库） |

## 五、已知边界

- **只支持 TrollStore**：未做开发者证书签名，侧载工具（AltStore、爱思等重签）不保证可用，也无法上架。
- **Keychain**：entitlements 使用固定的占位 Team ID `HGIPAD0001` 以获得钥匙串访问组。若登录时安全存储不可用，
  账号页会显示警告，登录态仅在本次应用会话的内存中保留。退出应用后需要重新登录。
- **兼容片源**：iPad 播放标明 H.264 或 HEVC 的 MP4 片源。仅提供 HLS、ByteVC2 或未标明编码的来源会被跳过，App 会按设置中的取源顺序尝试下一个来源。
- **本机服务**：只监听 `127.0.0.1`，同一设备上的其他 App 理论上可以连到该端口，但 WASM 与媒体都需要每次启动随机生成的
  `sid`，静态资源本身就是安装包内的公开文件。
- **后台**：仅在播放音频 / 画中画时保持后台运行；长时间挂起后系统可能回收监听端口，回到前台会自动重绑原端口，
  极少数情况下端口被占用会换端口并重新加载页面（当前播放会中断，需要重新点开）。
- 媒体单文件上限 256MB、非媒体响应上限 8MB（与协议 `LIMITS` 一致）。

## 六、常见问题

- **Actions 没有自动运行**：Fork 后需先在 Actions 页面手动启用；只改了 `ios/` 以外的文件不会触发，可手动 Run workflow。
- **打开后黑屏 / 提示无法启动**：多为安装包缺少 `web-assets`，请重新下载最新 Artifact 安装；工作流门禁会拦截此类产物。
- **登录后仍显示未登录**：在登录页确认已进入官网个人页后再点「完成登录」；若提示安全存储不可用，见上方 Keychain 说明。
- **视频无法拖动或播放失败**：先在「设置 → 清理在线播放缓存」后重试；已下载剧集位于 App 自身目录，卸载 App 会一并删除。

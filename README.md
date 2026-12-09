# iPhone 双语听力阅读 App (`BilingualReader`)

这是专门为 **iPhone 竖屏触控 + 锁屏后台连播 + AltStore 免插线续签** 打造的原生 iOS 项目。

## 目录结构
- `Web/`：适配 iPhone 手机屏幕的阅读界面、底部大拇指控制条、点词底部抽屉与单词复习本。
- `Sources/`：iOS 原生 Swift 底层：
  - `SpeechManager.swift`：调用苹果 `AVSpeechSynthesizer`（优先选用您下载的增强/优质语音），支持锁屏后台播放与耳机线控。
  - `StorageManager.swift`：文档保存在 `Documents/上传文档/`（可在 iPhone 自带「文件」App 中直接看到），缓存单词存在 `缓存单词库.json`。
  - `YoudaoService.swift`：本地代理请求网易有道词典，提取音标、词性中文解析与 2 个双语例句并缓存。
  - `ViewController.swift`：网页与原生桥接，并支持一键弹出苹果内置牛津词典。
- `.github/workflows/build.yml`：GitHub Actions 云端 macOS 自动编译生成 `BilingualReader.ipa`。

## 编译与安装到 iPhone 步骤（AltStore Wi-Fi 免插线版）
1. 在 GitHub 免费注册账号并新建一个仓库（Public 或 Private 均可）。
2. 将本文件夹内所有文件上传到该仓库的 `main` 分支。
3. 打开仓库网页的 **Actions** → 等待 `Build Unsigned iOS IPA` 跑完（约 3~5 分钟）→ 下载底部的 **`BilingualReader-ipa`** 并解压得到 `BilingualReader.ipa`。
4. 在 Windows 电脑安装苹果官网独立版 **iTunes**、**iCloud** 与 **AltServer**，插线安装 AltStore 到 iPhone，并在 iTunes 勾选“通过 Wi-Fi 与此 iPhone 同步”。
5. 把 `BilingualReader.ipa` 传到 iPhone 的「文件」App，用 **AltStore** 打开即可安装；以后同一 Wi-Fi 下点 AltStore 的 **Refresh All** 即可免插线续签。

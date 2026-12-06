# 手动构建与发布

本仓库从 [Predidit/Kazumi 的 1059fd0 内容快照](https://github.com/Predidit/Kazumi/tree/1059fd0) 导入，保留 GPL-3.0 许可。唯一工作流是 [manual-build.yml](../.github/workflows/manual-build.yml)，只有 `workflow_dispatch` 手动入口。提交、PR 和标签都不会自动启动构建。

## 在 GitHub 上怎么操作

1. 打开 [本仓库 Actions](https://github.com/suma-bot/kazumi-onedrive/actions)。
2. 左侧点 **Manual build**。
3. 点 **Run workflow**，选择分支；需要 Android 签名或发版时必须选 `main`。
4. 按下面的表勾选需要的项目，再点绿色的 **Run workflow**。
5. 完成后进入这次运行，在 **Artifacts** 下载成品。若勾选发版，也会出现在 [本仓库 Releases](https://github.com/suma-bot/kazumi-onedrive/releases)。

| 输入 | 默认 | 用途 |
| --- | --- | --- |
| `windows` | 勾选 | 只构建 Windows x64 便携 ZIP |
| `android` | 不勾选 | 只构建 Android ARM64，并用固定密钥签名 |
| `test` | 勾选 | 执行 `flutter test` |
| `analyze` | 勾选 | 执行 `flutter analyze --no-fatal-infos --fatal-warnings` |
| `release` | 不勾选 | 将本次所选平台的成品发布到本仓库 Releases |

- 只做检查：取消两个平台，保留所需的 `test` / `analyze`。
- 只构建 Android：取消 `windows`，勾选 `android`。
- 只做某项检查：只保留该检查，不要求另一项也运行。
- 勾选的检查失败会阻止构建。两项检查都不勾选时，可以单独构建。
- 平台都不勾选时不会偷偷构建全平台。五项都不勾选会明确报错。
- `release` 必须同时选至少一个平台；所选平台必须全部成功才发版。
- Android 和发版只允许 `suma-bot/kazumi-onedrive` 的 `main`，其它分支可做 Windows 构建和检查。

工作流必须先由负责人提交到仓库默认分支，GitHub 才会显示手动按钮。这份本地配置没有启动远程构建。

## 成品

下面以 `2.4.8.1` 为例。

| Artifact | 内容 | 保留时间 |
| --- | --- | --- |
| `windows-x64-2.4.8.1` | `Kazumi_windows_x64_2.4.8.1.zip` 和文件 SHA-256 | 14 天 |
| `android-arm64-2.4.8.1` | `Kazumi_android_arm64_2.4.8.1.apk`、文件 SHA-256、公开证书指纹 | 14 天 |
| `android-unsigned-2.4.8.1-<attempt>` | 内部签名前 APK 与同次运行来源记录，不可当安装包使用 | 1 天 |

Windows ZIP 包含完整 Release 目录，包括 EXE、Flutter 运行库、原生媒体库、资源和许可文件；解压后运行 `kazumi.exe`。它没有 Windows Authenticode 签名，系统可能提示未知发布者。本流程不生成 MSIX，不调用 SignPath。

Android APK 可与官方 Kazumi 同时安装。包名是 `com.sumabot.kazumi`，原 namespace 保留 `com.example.kazumi`。只有固定证书签过且验证通过的 APK 才进入正式产物和 Releases。

## 固定 Android 签名

仓库 **Settings → Secrets and variables → Actions → Repository secrets** 使用已有的两个机密：

- `ANDROID_RELEASE_KEYSTORE_B64`：已有 PKCS#12 密钥库的 Base64。
- `ANDROID_RELEASE_KEYSTORE_PASSWORD`：该密钥库和私钥的同一个密码。

别名固定为 `kazumi-release`。公开证书 SHA-256 固定为：

```text
c841e22ce9863814007e46745472f60f6543d5220ad11cb5c669162ace74d555
```

同一公开值保存在 [release-cert.sha256](../android/release-cert.sha256)。它不是密码或私钥。工作流中的校验值也固定写入，不能让构建产物自报证书来决定信任。

签名过程：

1. Gradle 和 Dart 原生构建钩子只产出 **unsigned release APK**。它们没有签名机密；[build.gradle](../android/app/build.gradle) 不使用 debug signing。
2. 独立的 `android-sign` job 使用全新的 GitHub 托管运行机，不检出仓库，不运行 Flutter、Gradle 或第三方构建钩子。
3. 下载上个 job 传来的精确 artifact ID。下载不指定其它 run，限定为本次运行。验证文件集合、APK SHA-256、仓库、提交、run ID、attempt、版号，并用 `aapt` 验证包名、ARM64 和 versionCode。
4. 工具安装和产物检查完成后，只有签名步骤从仓库机密解码密钥到 `RUNNER_TEMP`，用 `zipalign -P 16` 对齐、用 `apksigner` 签名。
5. `apksigner verify --verbose --print-certs` 必须确认只有一个签名证书，且指纹精确匹配上面的固定值；再次检查包名、ABI、版本码和对齐，再上传正式 APK。
6. 退出签名步骤时删除临时密钥目录。缺机密、密码错误、证书不同、产物不符都立即失败，没有临时密钥或 debug signing 回退。

机密保存在 GitHub 仓库，不依赖这台电脑上的密钥文件；本机文件丢失不会影响继续构建。不要替换机密里的密钥，否则已安装版本不能覆盖升级。GitHub 无法把机密下载回来，仓库机密是继续签名的存储位置，不是可导出的密钥备份。

默认 token 只读 `contents`；签名 job 额外只读 `actions`，只有显式选中的发版 job 获得 `contents: write`。签名所用 Actions 固定到完整 commit SHA。签名步骤之外不注入签名机密。仓库管理员能修改工作流和机密，应限制写权限并保护 `main`。

## 版号与覆盖升级

- 页面显示和 Flutter `--build-name` 保持上游三段版本，如 `2.4.8`。
- 本仓库 Releases 标签、文件名和 `KAZUMI_RELEASE_VERSION` 使用 `<上游三段版本>.<GITHUB_RUN_NUMBER>`，如 `2.4.8.1`。没有 `v` 前缀，全部是点分数字，供客户端比较更新。
- Android Flutter `--build-number` 固定为 `1000000 + GITHUB_RUN_NUMBER`。
- Windows VERSIONINFO 每段只能是 16 位，故其 `--build-number` 使用 `GITHUB_RUN_NUMBER % 65536`，不套用 Android 的百万基数。Windows 更新比较仍以完整 `KAZUMI_RELEASE_VERSION` 为准。
- ARM64 split APK 最终 `versionCode = 10 × build-number + 2`。第一次运行得到 `10000012`；第二次得到 `10000022`。末位 `2` 是保留的 ARM64 ABI 编号。
- 即使上游版本号不变，新一次 **Run workflow** 的 Android 版本码仍然增长，固定包名、固定证书使安装覆盖升级成为可能。
- **Re-run jobs** 属于同一次 run，不增长版本码。新迭代和新发布应重新点 **Run workflow**；现有 Releases 不覆盖。已经发过的旧版号不能再次设成最新版。
- 不要降低固定基数，不要改 ABI 编号，不要删除再新建工作流以重置 run counter，也不要把同一密钥/包名拿到其它仓库另起计数。编号超过 Android `2100000000` 上限时工作流会失败，需先规划迁移。

## 构建工具与上游资源

- Flutter `3.50.2` Git tag 已核对，对应 `7ba05ddf9b7af365a5d690bd7c42718d74a17a75`。工作流检出固定 SHA，再取得版本标签并断言仍指向该 SHA，移动到运行机临时目录后 bootstrap，避免 SDK 本身进入项目分析。
- 本环境访问完整 Windows Flutter SDK 的 GCS 官方直链得到过 404；Git 来源的 SDK bootstrap 可避开该完整压缩包，但仍需要官方下载 Dart/引擎缓存。负责人已核对该引擎的 Dart ZIP 和 Linux/Windows/Android ARM64 artifacts 官方资源返回 200，GitHub runner 的实际下载结果以首次运行日志为准。
- Windows 使用 `windows-2022` 的 Visual Studio C++ 工具链、Java 21 和原生 `System32/tar.exe`（bsdtar）。不能把 Git 自带的 GNU tar 排在前面：媒体库的 `.7z` 构建钩子需要 Windows bsdtar。ZIP 打包用 PowerShell `Compress-Archive`。
- Windows 依赖 `ech_http 0.2.4` 会把证书包生成成超过 MSVC 限制的原始字符串。流水线在 `flutter pub get` 后运行 [兼容脚本](../tool/prepare_ech_http_windows.py)，将完全相同的证书字节改成数组；本机 Windows 构建也需在解依赖后运行该脚本一次。
- Android 使用 Java 21、固定 NDK `28.2.13676358`、Android build-tools `35.0.0`。只传 `--target-platform=android-arm64 --split-per-abi`，不顺便构建 ARMv7/x64。Flutter/Gradle 可能下载项目要求的 compile/target SDK。
- 内容快照的 `.gitmodules` 有 fastlane 声明，但 Git 索引里没有对应的 `160000` gitlink；本工作流不依赖 fastlane 或初始化这些子模块。
- `media_kit` 固定到 `7b5dd6cd72cf7f98def6ad8a71f67f9817b296be`。其 [构建钩子](https://github.com/Predidit/media-kit/blob/7b5dd6cd72cf7f98def6ad8a71f67f9817b296be/media_kit/hook/build.dart) 按 [原生资源目录](https://github.com/Predidit/media-kit/blob/7b5dd6cd72cf7f98def6ad8a71f67f9817b296be/media_kit/hook/native_bundles.json) 下载并校验哈希。Android ARM64 使用 `libmpv-android-video-build v1.3.1` 的 JAR；Windows x64 使用 `202611230430` 的 `mpv-dev-x86_64-20261123-git-1eb941f.7z`。所需 libmpv/FFmpeg 随该资源提供，不再下载旧工作流中的另一套 FFmpeg 进行覆盖。
- 包含测试的 Linux job 也会运行原生钩子，因此安装 C++/CMake/Ninja，并需要访问目录指定的 Linux libmpv 资源。
- 没有上游 DANDANAPI/KAZUMI API 机密依赖，没有上游签名器或 SignPath。只注入本版公开发布版本号，非签名构建步骤不使用任何仓库机密。

## 本地验证与第一次远程构建

本地只验证工作流/YAML/脚本配置，不触发远程 Actions。Flutter test/analyze 和平台编译结果要由第一次手动运行取得；配置检查通过不等于安装包已经编译成功。

本次本地验证结果：

| 检查 | 结果 |
| --- | --- |
| actionlint 1.7.7、PyYAML 6.0.3、差异空白检查 | 通过 |
| 13 个 Bash 脚本语法、5 段内嵌 Python 解析、Windows PowerShell 脚本解析 | 通过 |
| 96 组输入与本仓库/main/其它分支/其它仓库限制 | 通过 |
| 24 组所选平台与检查成功/跳过/失败条件（96 条断言） | 通过 |
| 固定单一证书接受；错证书、多证书拒绝 | 合成测试通过 |
| 同 run/commit/文件摘要接受；跨 run、错 commit、内容被改拒绝 | 合成测试通过 |
| 新版发布接受；重复 tag、不递增发布拒绝 | 合成测试通过 |
| Windows 单独、Android 单独、两平台合并的发版文件清单 | 合成测试通过 |
| 机密末尾 CR/LF 兼容处理，保留其它空格 | 合成测试通过 |

首次建议取消两个平台，只保留 `test` 与 `analyze`，确认依赖可下载、检查可通过。然后分别试 Windows 和 Android，先不勾选 `release`。若全部通过，再手动勾选所需平台和 `release`。

已知仍需首次运行确认的点：Flutter 引擎缓存和固定媒体资源在 GitHub runner 上的下载可用性、pub.dev/Git/Maven/Android SDK 依赖、项目当前 Gradle/Kotlin 插件与 Flutter 的兼容性、Visual Studio 原生编译及两平台实际运行。下载或编译失败会保留失败日志，不能绕过固定签名校验来交付 APK。

发版说明链接到本仓库该提交的完整源代码，保留 GPL 和上游来源；Windows 包内也带项目许可及资源目录。分发修改版时，完整对应源码与构建说明必须继续公开可取得。

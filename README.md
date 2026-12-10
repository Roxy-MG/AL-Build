<div align="center">
  <img src="https://count.getloli.com/@azurlanejmbq?name=azurlanejmbq&theme=moebooru&padding=7&offset=0&align=top&scale=1&pixelated=1&darkmode=auto" alt="访问计数" />
  <h3 align="center">AL Build</h3>

  ![forks](https://img.shields.io/github/forks/Chtholly344/AL-Build.svg?style=flat&label=Forks)
  ![stars](https://img.shields.io/github/stars/Chtholly344/AL-Build?style=flat&label=Stars)
  ![issues](https://img.shields.io/github/issues/Chtholly344/AL-Build?label=Issues)
  
  <p align="center">
    使用 Github Workflow 一键构建对应区服的 APK/XAPK 安装包
    <br />
    <br />
    <a>发现问题？提交</a>
    <a href="https://github.com/Chtholly344/AL-Build/issues">Issue</a>
  </p>
</div>

---

## B 服 APK 自动打包（当前维护版本）

本 Fork 的 B 服入口是 GitHub Actions 中的 **Bilibili APK Build**。工作流只需要官方 B 服 APK 的 HTTPS 直链；区服在内部固定为 `Bilibili`，不需要手动选择。工作流只构建并上传 Actions Artifact，不会自动创建或更新公开 Release。

构建流程：

1. 从手动输入中读取 `Bilibili` 和官方 APK 的 HTTPS 直链。
2. 使用 `curl` 下载 APK，检查 HTTP 结果、ZIP 完整性、`AndroidManifest.xml`、DEX、包名、版本号。
3. 自动读取 `JMBQ01/azurlan` 的最新 Release，优先接受 ZIP，其次 RAR，并校验附件大小；GitHub API 返回 `digest` 时会核对 SHA-256，否则重新计算并在日志与 `build-info.txt` 中记录 SHA-256。当前代码固定使用 Apktool `2.12.1` 和 Android Build Tools `36.0.0`。
4. 检查 Mod 是否包含 `assets/arch/{arm64_v8a,x86,x86_64}` 与 `smali_classes*`；支持资源直接位于压缩包根目录或单个包装目录内。最新版不兼容时最多回退最近 10 个公开版本。
5. 使用 `apktool` 解包和重建，沿用 `assets/merge_build.sh` 的 Mod 资源复制、Smali 注入和启动入口逻辑。
6. 使用 Android Build Tools 执行 `zipalign`，再使用 Actions Secrets 中的固定 keystore 签名并运行 `apksigner verify`。
7. 重新读取最终 APK 的包名、`versionName`、`versionCode`，确认没有被 Apktool 改变。
8. 输出 `Bilibili-V.<游戏版本>.7z.*` 和 `build-info.txt` 到 Actions Artifact。

### GitHub Variables

在仓库的 **Settings → Secrets and variables → Actions → Variables** 中添加：

| 名称 | 必填 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `BILIBILI_PACKAGE_NAME` | 否 | 自动识别并记录 | 官方 B 服 APK 的实际包名；首次构建后由 APK 自动识别，并由维护者写回此 Variable |
| `JMBQ_REPO_OWNER` | 否 | `JMBQ01` | JMBQ Release 仓库所有者 |
| `JMBQ_REPO_NAME` | 否 | `azurlan` | JMBQ Release 仓库名称 |

`BILIBILI_PACKAGE_NAME` 不要凭经验猜测。脚本会从官方 APK 自动读取实际包名；首次构建日志会显示识别结果。把首次识别值写入此 Variable 后，后续构建会自动做包名一致性校验。如果官方换包名，工作流会明确失败并停止打包，需人工确认。

```bash
aapt dump badging official-bilibili.apk | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1
```

如果下载到的是分包 APK/AAB/XAPK 或不含 `classes*.dex` 的文件，工作流会直接失败，不会静默继续。

### 必须配置的 GitHub Secrets

在 **Settings → Secrets and variables → Actions → Secrets** 中添加以下四个 Secret：

| 名称 | 格式 | 说明 |
| --- | --- | --- |
| `ANDROID_KEYSTORE_BASE64` | 单行 Base64 | 固定签名 keystore 的 Base64 内容 |
| `ANDROID_KEYSTORE_PASSWORD` | 字符串 | keystore 密码 |
| `ANDROID_KEY_ALIAS` | 字符串 | 签名 key alias |
| `ANDROID_KEY_PASSWORD` | 字符串 | key 密码 |

示例仅用于说明如何在本地生成自己的固定签名密钥，不要执行后把文件提交到仓库：

```bash
keytool -genkeypair -v \
  -keystore release.keystore \
  -alias al-build \
  -keyalg RSA \
  -keysize 4096 \
  -validity 36500

base64 -w0 release.keystore > release.keystore.b64
```

Windows PowerShell 可这样得到单行 Base64：

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("release.keystore")) | Set-Clipboard
```

同一正式版本体系必须始终使用同一份 keystore。密钥一旦更换，新旧 APK 不能直接覆盖安装，也可能影响登录状态。不要把 `release.keystore`、密码或个人私钥提交到 Git。

工作流在下载 keystore 后会以 `keystore` 模式调用 `merge_build.sh`，脚本使用 `apksigner sign` 并随后执行 `apksigner verify`。如果 Secrets 缺失、keystore 无法解码、密码错误或签名校验失败，构建会失败，不会上传未签名 APK。

### 手动运行

1. 打开仓库的 **Actions** 页面。
2. 选择 **Bilibili APK Build**。
3. 点击 **Run workflow**。
4. `download_url` 填入官方 B 服 APK 的合法 HTTPS 直链。
5. 启动后查看构建日志。日志会显示实际下载的 JMBQ 版本、Release ID、附件名、附件大小、SHA-256、游戏包名和游戏版本。

工作流会在真正打包前先验证签名 keystore 与 alias，避免下载和解包完成后才因密码或 alias 错误失败。

### 获取构建结果

构建成功后，在本次 Actions 运行页面底部下载 `bilibili-apk-jmbq-<run_number>` Artifact。解压后得到：

- `Bilibili-V.<游戏版本>.7z.001`（文件较大时可能有 `.002`、`.003` 等分卷）
- `build-info.txt`

下载所有分卷，从 `.7z.001` 开始解压，即可得到签名后的 APK。当前工作流没有自动发布 Release，也不创建 Tag；正式对外发布前应由人工检查 Artifact、版本号、签名和测试结果。`generate-release.yml` 仍是旧的标签触发流程，只有在手动创建 `v*` Tag 后才会运行，并且不会与当前 B 服手动工作流共享 Artifact 或发布结果。

### 签名安全说明

仓库现有的 `assets/key/testkey.pk8` 和 `assets/key/testkey.x509.pem` 是 Android AOSP 公开测试密钥（证书 SHA-256 为 `a40da80a59d170caa950cf15c18c454d47a39b26989d8b640ecd745ba71bf5dc`）。B 服工作流不会使用这两个文件，而是要求上述 Secrets。其他旧工作流仍保留原有测试签名行为，以避免破坏现有区服支持。

---

## 免责声明
！本项目仅供学习、研究与交流之用。请在遵守当地相关法律法规的前提下使用。

**使用者在下载、运行或获取本项目相关内容后，请务必在 24 小时内将其从计算机或存储介质中完全删除。**

使用者因违反法律法规、未按提示删除或违反本声明规定，从而触犯法律或造成任何直接/间接损失的，其后果均由使用者本人自行承担，本项目开发者/维护者不承担任何明示或暗示的法律责任。一旦开始使用或下载本项目，即视为您已完全知晓并同意本声明的所有条款。

---

## 风险及注意事项
- **账号风险**：使用本项目（及相关修改后的应用程序）可能涉及不可预测的潜在风险。若您选择继续使用，须自行承担由此引发的一切后果，包括但不限于账号被限制登录、功能封禁或永久注销。
- **签名&登录**：由于重新打包后的应用程序签名与官方原版不一致，可能导致第三方快捷授权登录失效。遇到此类情况，请优先采用二维码扫码或手机验证码的方式进行登录。

---

## 预览
<div align="center" >
  <img src="./assets/images/preview.png" width="500" alt="截图">
</div>

---

## 项目目录
```

├── 📁 .github
│    └── 📁 workflows
│         ├── ⚙️ main.yml  # APK 构建流
│         ├── ⚙️ xapk.yml  # XAPK 构建流
│         └── ⚙️ generate-release.yml  # 标签触发，多区服矩阵构建并发布 Release
├── 📁 assets
│    ├── 📁 images  # 图片
│    ├── 📁 key  # 签名文件
│    │    ├── 📄 testkey.pk8
│    │    └── 📄 testkey.x509.pem
│    └── 📄 merge_build.sh  # 构建脚本 
├── 📝 config.json.example  # 区服配置示例（配合 generate-release.yml）
└── 📝 README.md

```

---

## 已知且不会解决的问题
- **KR服**：启动无响应，可能触发反作弊机制。
- **HW服**：启动界面卡顿，已确认是由于 HMS Core 的签名验证问题导致。

---

## 相关仓库
1. ~~[JMBQ/azurlane](https://github.com/JMBQ/azurlane) (被封禁)~~
2. [JMBQ01/azurlan](https://github.com/JMBQ01/azurlan)
2. [n0k0m3/PerseusCI](https://github.com/n0k0m3/PerseusCI)

---

## Star历史
[![Star History Chart](https://api.star-history.com/svg?repos=Chtholly344/AL-Build&type=Date)](https://star-history.com/#Chtholly344/AL-Build&Date)

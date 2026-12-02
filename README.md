# 云声助播 · iOS 壳工程（脚手架）

> 完整说明见 [`../_iOS打包准备.md`](../_iOS打包准备.md)。这里只放"能进云构建"的最小骨架。

## 现在有什么

```
package.json          Capacitor 依赖
capacitor.config.ts   App 名 / Bundle ID / 远程 URL（**要改这两处 TODO**）
www/index.html        占位页（Capacitor 要求 webDir 存在）
codemagic.yaml        云构建流程（含自动写 Info.plist 的后台音频/ATS/麦克风配置）
ExportOptions.plist   ipa 导出参数
```

## 为什么本机不能打包

iOS 必须 macOS + Xcode。本机是 Windows，`npx cap add ios` 都跑不了，
所以这些步骤全部放到 **Codemagic 的 macOS 机器**上做——配置已经写在 `codemagic.yaml` 里。

## 你需要做的三步

1. 把整个 `_ios-app` 目录推到 GitHub（私有仓库即可）；
2. Codemagic 里添加这个仓库（用 GitHub 登录，免费额度 500 分钟/月）；
3. 在 Codemagic 的 Environment variables 里加三个变量（**App Store Connect API 密钥**）：
   - `APP_STORE_CONNECT_ISSUER_ID`
   - `APP_STORE_CONNECT_KEY_IDENTIFIER`
   - `APP_STORE_CONNECT_PRIVATE_KEY`（`.p8` 文件全文）
   然后在 Codemagic 里连一次 Apple 账号，让它自动管签名证书。

## 这一版能到什么程度

- ✅ 能装进 iPhone、能登录、前台正常使用
- ✅ 静音拨片不影响声音（原生播放）
- ❌ **锁屏/后台仍会停**（网页 JS 被冻结，取不到下一段）

后台不断要靠"阶段 2"：把播放改成原生 AVPlayer 拉服务端的持续音频流。那部分代码等第一版跑通再加。

## 要改的地方

- `capacitor.config.ts` 里的 `appId` / `appName`
- `codemagic.yaml` 里的 `bundle_identifier`（要和 appId 一致）

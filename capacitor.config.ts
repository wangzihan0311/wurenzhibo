import type { CapacitorConfig } from '@capacitor/cli'

// 阶段 1：先用远程 URL 套壳，站点更新不用重发 App。
// 阶段 2：把播放交给原生 AVPlayer，这里会改成加载本地页面 + 原生桥。
const config: CapacitorConfig = {
  appId: 'top.jwzt.xingchen',      // TODO: 换成你的 Bundle ID（一旦上架不能改）
  appName: '云声助播',              // TODO: 桌面显示的名字
  webDir: 'www',
  server: {
    url: 'http://47.104.107.102/xingchen/login',
    cleartext: true,               // 允许 http（配合 Info.plist 的 ATS 例外）
  },
  ios: {
    contentInset: 'never',
    limitsNavigationsToAppBoundDomains: false,
    backgroundColor: '#0b1220',
  },
}

export default config

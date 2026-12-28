<div align="center">

# MacGPS（Mac 位置修改）

**让 Mac 的落点，由你选择，目的是为了防止各大APP定位用户位置，侵犯用户隐私，窃取钱财，进行个性化的定位骚扰。**

在地图上选一个地点，点「应用位置」，Mac 的系统定位就会变成那里；用完点「恢复定位」即可还原。

免费开源 · macOS 13 及以上 · 支持 Apple 芯片与 Intel 芯片

[下载最新版本](https://github.com/SienFeng/macgps/releases) · [反馈问题](https://github.com/SienFeng/macgps/issues) · [从源码构建](#从源码构建)

<img src="Docs/screenshot.jpg" alt="MacGPS 主界面：左侧选择地点并应用，右侧是地图" width="880" />

</div>

> [!IMPORTANT]
> **第一次打开会被系统拦截，这是正常的。** 本软件没有购买苹果的开发者签名。请先尝试打开一次，再到「系统设置 → 隐私与安全性」，在页面下方点「仍要打开」（部分系统显示为「允许」），只需要做一次。如果系统提示文件已损坏或含有恶意软件，请不要打开，重新从上面的链接下载。

## 主要功能

- **选点方便**：点击地图、拖动图钉、搜索地名（边输入边联想）、输入经纬度，或者直接粘贴高德、Apple、Google 地图的链接。
- **通常不用重启**：应用后自动刷新系统定位服务，界面会告诉你是否已经生效。只有刷新没有成功，或同时改了系统地区时，才需要重启。
- **海外地区同步**：应用海外地点时，同时把系统的国家码锁定为目标国家，并清理苹果地图缓存。中国大陆的地点只修改定位。
- **跟随出口 IP**：把地点选在 VPN 出口所在的城市。用三个来源互相核对，结果不一致时由你决定；没有检测到 VPN 时会先警告。
- **核对与提醒**：点「核对定位是否生效」，可以当场确认系统现在返回的位置。打开「偏离提醒」后，App 运行期间每 5 分钟检查一次，偏离了会提醒你。
- **环境诊断**：检查系统地区、国家码、苹果地图、代理和 Siri 是否与所选国家一致，并给出处理办法。
- **收藏与记录**：常用地点固定在面板顶部，可以在地图上显示图钉；误删可以撤销。
- **多种地图**：Google 卫星（默认）、Google 地图、Apple 地图、高德地图、OpenStreetMap、Esri 卫星，也可以填写自己的地图源。
- **一键更新**：有新版本时，点右上角 ⓘ 即可更新，安装前会校验文件。旧版本会移到废纸篓。

## 怎么用

1. 到 [发布页](https://github.com/SienFeng/macgps/releases) 下载压缩包，解压后把 **Mac位置修改.app** 拖进「应用程序」并打开。
2. 在地图上选好地点。
3. 点「应用位置」，核对坐标，输入 Mac 的管理员密码。
4. 界面提示已更新后，点「核对定位是否生效」确认。如果提示需要重启，先保存工作，再点「立即重启 Mac」。
5. 已经打开的 App 要退出再打开，才会读到新位置。

**想恢复真实定位**：打开 App，点「恢复定位」，再按界面提示决定是否重启。

> [!WARNING]
> 卸载前请先点「恢复定位」。直接删除 App 不会还原定位。原始设置备份在 `/var/db/mac-location-preferences-probe/`，请不要手动删除。

## 它管不到的地方

- **IP 地址**：App 和网站也会根据 IP 判断你在哪里。本软件不修改 IP，请同时使用 VPN。
- **附近的 Wi-Fi**：拿到定位权限的 App 还能看到周围的 Wi-Fi，可以据此另行推算位置。不需要定位的 App，请在「系统设置 → 隐私与安全性 → 定位服务」里直接关掉它的权限。
- **其他设备**：只修改这台 Mac 的设置，iPhone 和 iPad 的定位不受影响。
- **IP 选点的精度**：IP 只能对应到城市，不会精确到街道。需要准确的位置时，请在地图上选点。
- **系统更新**：macOS 更新可能改变系统的行为。更新后请重新核对一次；大版本升级前建议先恢复定位。

## 常见问题

<details>
<summary><b>国家码是什么，为什么要锁定？</b></summary>

Mac 会根据附近 Wi-Fi 路由器广播的国家代码，判断自己在哪个国家，并据此决定苹果地图等服务使用哪个地区的版本。如果附近有一台从其他国家带来的路由器，判断就可能出错，或者与你选的地点对不上。开启「海外地区同步」后，App 会把它锁定为目标国家；点「恢复定位」时会解锁并还原。

</details>

<details>
<summary><b>应用之后，App 里还是原来的位置？</b></summary>

先退出那个 App 再打开。仍然不对时，点「核对定位是否生效」：核对通过，说明系统定位已经改好，那个 App 用的可能是 IP 地址或自己保存的旧位置；核对不通过，请重新应用一次，或按提示重启 Mac。

</details>

<details>
<summary><b>地图是空白的？</b></summary>

默认使用 Google 地图，需要网络能够访问 Google。可以点右上角的地图名称换一个来源。地图能不能显示，不影响已经应用的定位。

</details>

<details>
<summary><b>粘贴链接后提示读不到坐标？</b></summary>

Google 和 Apple 地图的短链接里没有坐标。请先在浏览器中打开，再复制地址栏里的完整链接。高德的短链接可以直接粘贴。

</details>

<details>
<summary><b>恢复定位失败怎么办？</b></summary>

原始备份会一直保留，再点一次「恢复定位」即可重试。仍然失败时，请保留错误提示，到 <a href="https://github.com/SienFeng/macgps/issues">Issues</a> 反馈，不要手动修改或删除备份。反馈时不需要提供住址、精确坐标或密码。

</details>

## 隐私

- 地点、收藏和记录只保存在这台 Mac 上，可以在「位置记录」中一次清除。
- 只有点「核对定位」或打开「偏离提醒」时，才会读取系统现在返回的位置，只在本机比较，不保存、不上传。
- 界面以普通权限运行。需要管理员权限的写入由单独的小组件完成，它只能执行固定的几个动作，启动前会校验文件是否被改动。

以下情况会联网。对方都能看到你的出口 IP，建议一直开着 VPN：

| 什么时候 | 连接谁 | 会发送什么 |
| --- | --- | --- |
| 浏览地图 | 你选择的地图来源，默认 Google | 正在查看的地图区域 |
| 选点、搜索地名 | Apple；改用 OpenStreetMap 搜索时为 Nominatim | 所选坐标，或输入的文字 |
| 粘贴高德短链接 | 高德 | 这个链接 |
| 应用海外地点、环境诊断 | Apple（包括它设在 Cloudflare、Fastly 的中继）、OpenAI | 只检测能否连通，以及出口在哪个国家 |
| 跟随出口 IP | ipapi.co、ipwho.is、ipinfo.io、Apple | 只有出口 IP |
| 检查更新 | GitHub | 只查询版本，一天最多自动查一次 |

## 快捷键

| 按键 | 作用 | 按键 | 作用 |
| --- | --- | --- | --- |
| `⌘F` | 搜索地点或粘贴链接 | `⌘+` / `⌘-` | 放大 / 缩小地图 |
| `⌘0` | 回到选定位置 | `⌘D` | 环境诊断 |
| `⌘I` | 跟随出口 IP 选点 | `⇧⌘P` | 复制 AI 排障提示词 |
| `⌘Z` | 撤销删除 | `⌘W` / `⌘Q` | 关闭窗口 / 退出 |

## 从源码构建

需要 macOS 和 Xcode Command Line Tools，没有第三方依赖。

```sh
bash build.sh                 # 运行 111 项测试，生成 arm64 + x86_64 通用 App
Tools/preview.sh              # 打开隔离的预览版：不会修改系统，适合调整界面
bash Tools/package.sh ../dist # 打包 App 与源码，并生成 SHA-256 校验文件
```

| 文件 | 内容 |
| --- | --- |
| `main.swift` | 界面与操作流程 |
| `UILogic.swift` | 坐标换算、链接解析、国家判断、结果提示等可以单独测试的逻辑 |
| `GlassComponents.swift` | 按钮、面板等控件和地图图层 |
| `LocationCore.swift`、`Helper/` | 备份、写入、回滚和刷新系统服务（管理员组件） |
| `PrivilegedAction.swift` | 校验并启动管理员组件 |
| `SystemActions.swift`、`Updater.swift` | 切换系统地区、重启、更新安装 |

<details>
<summary><b>发布新版本</b></summary>

1. 提高 `Info.plist` 中的 `CFBundleShortVersionString` 和 `CFBundleVersion`。新版本号必须比已发布的高，否则旧版本不会提示更新。
2. 按 [真机验收表](Docs/真机验收.txt) 在自己的 Mac 上测试。
3. 运行 `bash Tools/package.sh ../dist`。
4. 在 GitHub 新建 Release，标签与版本号一致，例如 `v1.4.0`。压缩包只上传 App 那一个 `.zip`；不要上传源码包，GitHub 会自动附带。

App 会从 `SienFeng/macgps` 的 Release 检查更新。测试版只会提示给正在使用测试版的人。

</details>

## 致谢与许可

- 本项目由 [chuupiAye/macgps](https://github.com/chuupiAye/macgps) 继续开发而来。
- 模拟定位的配置与备份格式来自 [FOJGF/macos-simulated-location](https://github.com/FOJGF/macos-simulated-location)（MIT）。
- 免重启刷新定位服务的步骤参考了 [Oldleeo/OldLocal](https://github.com/Oldleeo/OldLocal)（MIT）。
- 截图中的地图数据 © [OpenStreetMap](https://www.openstreetmap.org/copyright) 贡献者。

本项目以 MIT 许可证开源，见 [LICENSE](LICENSE) 与 [ORIGINAL-LICENSE](ORIGINAL-LICENSE)。

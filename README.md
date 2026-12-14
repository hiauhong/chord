# Chord

![vibe coded](https://img.shields.io/badge/vibe-coded-ff69b4) ![macOS 13+](https://img.shields.io/badge/macOS-13%2B-blue) ![MIT](https://img.shields.io/badge/license-MIT-green)

**给 Mac 上同时开着一堆 app 的人：把常一起用的 app 编成组，一个快捷键在组内轮着切。**

不用再靠 Cmd+Tab 在十几二十个窗口里翻——按住一个键，常用的那组就排在你眼前。

![切换浮层](docs/images/hud.png)

## 怎么用
1. 按住修饰键（比如 `⌘`），按一下这一组的组键——这一组排成一行浮在屏幕中央，高亮第 1 个（还没切）。
2. 还按着修饰键，继续按同一个组键——往后走一个，走到头绕回开头。按错了数字也别松手：直接按对的那个数字，就换到那一组。
3. 松开修饰键——切到现在高亮的那个。

想取消就按 `Esc`；想直接进某个 app 的窗口，按 `↓` 展开它的窗口，`↑` 回到 app 那一层。

> 组里只有一个 app 时，按一下就列出它的窗口；那个 app 只有一个窗口时，连浮层都不出现，直接切过去。
> 不只是当前桌面：别的桌面上的窗口、甚至窗口全关只剩菜单栏图标的 app，也会列出来。

![窗口层与其它桌面上的窗口](docs/images/hud-windows.png)

## 和 Cmd+Tab 有什么不一样
- **位置固定**：组里的顺序由你拖动决定，按一下是第一个、按两下是第二个，不会像 Cmd+Tab 那样按「最近用过」乱动。
- **按活儿分组**：一个组 = 一类活儿，`⌘1` 浏览器、`⌘2` 聊天、`⌘3` 笔记……每组有自己的键，不用先呼出总列表再挑。
- **窗口不用反复按**：`↓` 一下就能看到这个 app 的所有窗口，直接选。

## 安装
### 下载现成的（推荐）
到 [Releases](https://github.com/hiauhong/chord/releases/latest) 下载最新的 `Chord-v*.zip`，解压出 `Chord.app`，拖进「应用程序」文件夹。

**第一次打开要右键（或按住 Control）点它 → 选「打开」**，再在弹窗里点一次「打开」——目前还没有 Apple 的开发者签名与公证，直接双击会被 Gatekeeper 拦下。**只需要做这一次**，之后就正常双击。

> 要放进「应用程序」就一次放好：**之后别再挪它**——「开机自启」记的是它的位置。

> **自动更新**：从 0.1.1 起，Chord 每天在后台查一次新版；有更新会弹窗，点「安装并重启应用」就完成，不用再手动下载。菜单栏里也有「检查更新…」可以立刻查。更新只替换 app 本体，配置和辅助功能授权都留在原处。
>
> 0.1.0 及更早的版本没有更新通道，需要手动装一次 0.1.1；之后就能自动更新了。

### 自己构建
前提是装好 Xcode 命令行工具（终端里跑 `xcode-select --install`）。首次构建会由 SwiftPM 下载 Sparkle（约 10 MB），需要联网：

```sh
git clone https://github.com/hiauhong/chord.git
cd chord
Scripts/build-app.sh && open build/Chord.app
```

## 第一次运行：授权
macOS 不允许任何 app 在背后偷听键盘，所以第一次要你手动点一下：

1. 启动后，窗口里点「打开辅助功能设置」
2. 在列表里把 **Chord** 勾上（不在列表里就点 `+`，从「应用程序」里加进来）
3. 回到 Chord 的窗口——它会自己发现授权好了，然后切到配置界面

没授权也能打开，但**录不了快捷键**；这时菜单栏图标会带一个 ⚠️。

> 授权过还是没反应？把系统设置列表里的 Chord **删掉（−）再加一次**——重新编译后系统记住的旧签名会失效。

## 配置
![配置窗](docs/images/config-window.png)

**每行是一组。** 左边点一下开始录快捷键：按下你想用的组合就录上了；松手之前按错了还能改（再按一个就替换）。
右边点 `+` 挑 app（可以一次多选），**拖动图标**调整顺序，**拖到别的行**就是换组；左下角的 `−` / `+` 删掉或新建一组。录到一半不想录了，按 `Esc` 或直接关掉配置窗。

- 快捷键建议带上 `⌘`，别用光秃秃的单键——那会把普通打字吃掉。
- 一个组合只能属于一组。撞上了它会告诉你是第几组；**在同一个组合上连按两次，两组就对调了**。

配置存在 `~/Library/Application Support/Chord/groups.json`，就是普通 JSON，可以手写、放进 dotfiles、或者直接备份。格式：

```json
{
  "schemaVersion": 1,
  "groups": [{
    "id": "11111111-1111-1111-1111-111111111111",
    "shortcut": "cmd+4",
    "apps": [{ "displayName": "Google Chrome", "path": "/Applications/Google Chrome.app" }]
  }]
}
```

`shortcut` 写成 `cmd+4` 这样：修饰键 `ctrl` / `alt` / `shift` / `cmd`（顺序无所谓），最后跟一个键名——普通字符直接写（`4`、`k`、`/`），特殊键用 `space`、`tab`、`return`、`escape`、`left`/`right`/`up`/`down`、`delete`，功能键用 `f1`–`f20`。空字符串 `""` 表示还没绑。

> 非字母数字的键（小键盘、ISO 键之类）在配置里写成 `key<数字>` 的逃生名，例如 `cmd+key86`。
> 想知道某个键确切的写法，录一次然后看 `--dump-config`——写错名字只会让那一组变未绑定，不会毁掉整个文件。

## 开机自启
菜单栏图标 → 勾上「开机自启」。登录之后它会安静地待在菜单栏，**不会**弹窗口。

## 已知限制 / 常见问题
- **按了没反应**：先看菜单栏图标有没有 ⚠️——有就是权限还没给（见上面「授权」）；没有多半是组合键被别的 app 占了，或和某一组撞了，换一个。
- **怎么彻底卸载**：先取消「开机自启」，退出 Chord，删掉 `Chord.app`；想清干净就连 `~/Library/Application Support/Chord/` 一起删（配置和日志都在那儿）。
- **签名变了**：自动更新用的是同一条签名链，不会让授权失效；但手动重新编译、或换成另一份不同签名的 `Chord.app`，系统里的旧授权会失效——按上面「授权」再来一次。

## 许可
MIT，见 [LICENSE](LICENSE)。内置的自动更新框架 [Sparkle](https://sparkle-project.org) 以 MIT 发布，许可见 [assets/Sparkle-LICENSE.txt](assets/Sparkle-LICENSE.txt)。

## 给开发者
- 设计参考 [Thor](https://github.com/gbammc/Thor)（MIT, Alvin Zhu）：配置字段的形状、快捷键字符串的写法、拖动排序的索引算法。本项目不 fork Thor，代码自行实现。
- 「这次是不是登录项拉起来的」用的是 Apple [Launch Apple Event Constants] 里的 `keyAELaunchedAsLogInItem`。
- 排查：`build/Chord.app/Contents/MacOS/Chord --status` 会打印 Chord 眼里的运行状态（权限、最后一次切换走了哪条路）。
- 这个项目是 **vibe coding** 出来的：架构、取舍与验收由人定，代码由人和 AI 结对写。上面几张截图也是它自己渲染的（`--render-window --light` / `--render-hud`）。

[Launch Apple Event Constants]: https://developer.apple.com/documentation/coreservices/apple_events/1556410-launch_apple_event_constants

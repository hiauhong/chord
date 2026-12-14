import Cocoa
import Sparkle

/// 应用装配：菜单栏、全 app 唯一的 CGEventTap、窗口管理、事件路由。
///
/// 事件路由是全项目最需要小心的地方，因为它同时承担三件事：
/// 录制、组切换、放行。任何一条判错的后果都是"前台 app 收不到按键"
/// 或"热键时灵时不灵"。
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem?
    private var statusWarningOverlay: StatusWarningOverlay?
    /// 菜单里的「开机自启」，用来反映/切换状态（勾选态跟系统实际状态走）。
    private var launchAtLoginItem: NSMenuItem?
    private var settings: SettingsWindowController?
    /// 自动更新。必须强引用：控制器释放了，定时检查也就停了。
    /// 检查开关与频率由 Info.plist 的 SUEnableAutomaticChecks 控制（默认每天一次）。
    private var updaterController: SPUStandardUpdaterController?
    /// 未授权期间每秒回查一次；授权一到就启动 tap、收起提示条。
    private var permissionPoll: Timer?
    /// 系统授权弹窗每个进程只会出现一次，之后「去授权」改为直接打开设置面板。

    /// 全 app 唯一的 CGEventTap：录制与组切换共用它，
    /// 因此「能录进去的组合」和「能触发的组合」语义天然一致。
    private var tap: HotkeyTap?

    // 切换
    /// 最近一次窗口枚举的分段耗时。热键路径的诊断，只在 `enterGroup` 里读。
    private var lastEnumerationStages: WindowEnumerator.StageTimings?

    /// 注入 windowProvider 而不是用默认值，为了把分段耗时带出来——
    /// 否则只知道"这一下 17ms"，不知道这 17ms 花在哪一段。
    private lazy var switcher: GroupSwitcher = GroupSwitcher { [weak self] app in
        var stages = WindowEnumerator.StageTimings()
        let windows = withUnsafeMutablePointer(to: &stages) { pointer in
            WindowEnumerator.windowsIfAvailable(of: app, timings: pointer) ?? []
        }
        self?.lastEnumerationStages = stages
        return windows
    }
    private let hud = SwitcherHUD()
    /// 这一轮切换所属的修饰键，用于判断"和弦是否被打破"。
    private var activeModifiers: NSEvent.ModifierFlags = []
    /// 这一轮的组键 keyCode（循环键就是它自己）。
    private var activeKeyCode: UInt16 = 0
    /// 浮层的延迟显示：快速点一下（按一次就松手）不该让浮层闪一下。
    private var hudShowTimer: Timer?
    /// 窗口缓存巡检（见 startWindowWarming）。
    private var windowWarmTimer: Timer?
    private var spaceObserver: NSObjectProtocol?

    // MARK: 生命周期

    /// 装 `kAEOpenApplication` 的处理器。
    ///
    /// 用户每次"打开"这个 app（Finder 双击、`open`、登录项拉起）都会派发这个事件，
    /// 登录项那一次带着 `keyAELaunchedAsLogInItem`。这是判定"这次是不是开机自启"的
    /// **权威信号**，比按开机时长猜可靠得多（见 `LaunchContext`）。
    ///
    /// 必须在 `applicationWillFinishLaunching` 里装：实测该事件在
    /// `applicationDidFinishLaunching` **之前**就派发完了，装晚了就永远收不到
    /// （而 `NSAppleEventManager.currentAppleEvent` 在 didFinishLaunching 里是 nil）。
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleOpenApplication(_:reply:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEOpenApplication))
    }

    @objc private func handleOpenApplication(_ event: NSAppleEventDescriptor,
                                            reply: NSAppleEventDescriptor) {
        let launchedAsLoginItem = event
            .paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem))?
            .booleanValue ?? false
        LaunchContext.noteOpenApplication(launchedAsLoginItem: launchedAsLoginItem)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppStatus.log(AppStatus.environmentSummary())
        // 菜单栏 app 没有设置项入口，自动更新就走 Sparkle 标准流程：
        // 后台按 SUEnableAutomaticChecks 定时查，查到后弹窗让用户确认安装。
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil)
        buildMenuBar()
        startHotkeyTap()
        refreshMenuBar()
        startWindowWarming()

        // 别人又启动了一次（双击、脚本、两份拷贝…）：把配置窗弹出来当作回应 ——
        // 菜单栏 app 没有 Dock 图标，不给点反馈的话看着就像"启动失败了"。
        DistributedNotificationCenter.default().addObserver(
            forName: SingleInstance.showSettingsNotification, object: nil, queue: .main) { [weak self] _ in
            AppStatus.log("有第二个实例被启动 → 把配置窗弹出来")
            self?.showSettings()
        }

        // 启动后自动写一次窗口顺序诊断：让"多屏排序对不对"不依赖人工点菜单。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.writeWindowOrderDump()
        }

        // 权限提示就在配置窗顶部，不再单独弹自检窗。
        // 只有**开机自启那一次**不弹窗：登录时自己冒一个窗口出来是打扰。
        // 手动 open / 双击照旧弹窗——那是"我要配置"的明确信号；
        // 别的实例启动时发来的通知也照旧弹（见上面的 observer）。
        //
        // 判据在 `applicationWillFinishLaunching` 装的那个 open-application 事件处理器里
        // 已经落定（登录项拉起时事件带 lgit 标记），时序只是兜底 —— 见 `LaunchContext`。
        //
        // 注意这里**不按授权状态分流**（曾经写成"未授权才安静"，是错的）：
        // 权限是持久的，白天授权过、晚上开机自启那次照样会弹。登录那次一律安静。
        // 代价是少了状态反馈，所以菜单栏图标兼当状态灯（见 refreshMenuBar），
        // 缺权限时它就是那个 `⚠️`。
        if LaunchContext.launchedByLoginItem {
            AppStatus.log("开机自启启动 → 不弹配置窗，只留菜单栏图标"
                          + "（辅助功能=\(tap != nil ? "已授权" : "未授权，图标带 ⚠️")）")
        } else {
            showSettings()
        }
        watchForPermissionIfNeeded()
    }

    // MARK: 窗口缓存巡检

    /// 让"别的桌面上的窗口"也能被列出来。
    ///
    /// AX 的 `kAXWindowsAttribute` **只返回当前 Space 的窗口**，所以窗口一旦切到别的桌面，
    /// 就再也查不到它了 —— 症状是"在桌面 1 开着的窗口，切到桌面 2 按热键看不见、也切不过去"。
    /// 唯一的绕法是趁看得见它的时候把 AX 元素记下来（详见 `WindowEnumerator.seen`）。
    ///
    /// 两个时机：
    ///   ① 空间切换 —— 通知到达时旧桌面的窗口可能还在 AX 列表里，立刻记一遍；
    ///      0.8 秒后再记一遍，那时新桌面的窗口才在列表里。两遍合起来两头都收进缓存。
    ///   ② 每 5 秒巡一遍配置里的 app —— 谁在某个桌面停留超过 5 秒，窗口就进了缓存。
    ///      （只在空间切换时记是不够的：用户可能一直待在某个桌面，从没触发过切换。）
    ///
    /// 巡检走后台队列：AX 是跨进程调用，卡住的 app 会拖住调用方，而主线程上跑着热键 tap。
    private func startWindowWarming() {
        // ConfigStore 在主线程读，读到的快照再交给后台。
        let configuredApps: () -> [AppRef] = { ConfigStore.shared.groups.flatMap(\.apps) }

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in
                // 桌面变了 → 窗口的桌面归属可能变了，缓存作废（这是唯一的失效时机）。
                SpaceBridge.invalidateSpaceCache()
                let now = configuredApps()
                DispatchQueue.global(qos: .utility).async {
                    WindowEnumerator.refreshSeenWindows(for: now)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    let later = configuredApps()
                    DispatchQueue.global(qos: .utility).async {
                        WindowEnumerator.refreshSeenWindows(for: later)
                    }
                }
            }

        let timer = Timer(timeInterval: 5, repeats: true) { _ in
            let snapshot = configuredApps()
            DispatchQueue.global(qos: .utility).async {
                WindowEnumerator.refreshSeenWindows(for: snapshot)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        windowWarmTimer = timer

        // 启动时先记一遍，别等第一个 5 秒。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let first = configuredApps()
            DispatchQueue.global(qos: .utility).async {
                WindowEnumerator.refreshSeenWindows(for: first)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 用户"重新打开"了这个 app（Finder 里双击、Dock 里点图标）。
    ///
    /// 这一步不是可选的：开机自启那一次不弹窗，于是"已经有一份在跑"成了常态。
    /// 此时 `open` 不会起第二个进程（LaunchServices 直接复用），
    /// 单实例那条分布式通知也就**轮不到触发**——不接这个回调的话，
    /// 双击 Chord 会像什么都没发生。配置窗是全 app 唯一的入口，所以这里就是把它弹出来。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        AppStatus.log("用户重新打开了 app（可见窗口=\(hasVisibleWindows)）→ 弹配置窗")
        showSettings()
        return true
    }

    // MARK: 菜单栏

    /// 菜单栏图标的字号与基线微调。系统默认走菜单栏字体（约 13pt），夹在一排 18~20pt 的
    /// 第三方图标里偏小；但直接放大又会**偏高**，因为状态栏按钮是**按基线**摆字的：
    /// 实测字号变大时墨迹底边纹丝不动、只往上长（13pt 时 ⌘ 的中心在正中上方 0.5pt，
    /// 18pt 时已经偏上 2.25pt），所以放大多少就得往下压回多少。
    ///
    /// 16pt / −1.5pt 是在本机菜单栏（30pt 高）上量出来的：⌘ 墨迹 12×11.5pt，
    /// 中心正好落在正中（18pt 时墨迹 13.5pt、顶出 22pt 画布，也太满）。
    private func buildMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // 图标由 refreshMenuBar() 统一上（文字渲成位图 + 未授权时的 ⚠️ 角标）
        let menu = NSMenu()
        // 菜单只放用户用得上的东西。自检、窗口顺序诊断是开发工具：
        // 前者走命令行 `--self-test`，后者启动时自动写文件，都不占菜单。
        menu.addItem(NSMenuItem(title: "配置…", action: #selector(showSettings), keyEquivalent: ","))
        menu.addItem(.separator())

        let launchAtLogin = NSMenuItem(title: "开机自启", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLogin.state = LaunchAtLogin.isEnabled ? .on : .off
        launchAtLoginItem = launchAtLogin
        menu.addItem(launchAtLogin)

        menu.addItem(.separator())
        let checkUpdates = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "")
        checkUpdates.target = self
        menu.addItem(checkUpdates)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        item.menu = menu
        statusItem = item
        refreshMenuBar()
    }

    /// 菜单栏图标兼当**权限状态灯**。
    ///
    /// 以前它不用承担这个：启动就弹配置窗，未授权时窗口顶上那条提示一定看得见。
    /// 现在开机自启那一次不弹窗了，没授权又没人告诉你的话，症状就是
    /// "开机的确启动了，按热键却什么都没发生"——只能靠图标自己说出来。
    private func refreshMenuBar() {
        guard let button = statusItem?.button else { return }
        let authorized = tap != nil
        // 主图标交给系统上色，权限警告作为独立彩色角标。
        button.attributedTitle = NSAttributedString(string: "")
        let image = MenuBarIcon.template()
        button.image = image
        button.imagePosition = .imageOnly
        if !authorized {
            let overlay = statusWarningOverlay ?? StatusWarningOverlay(frame: button.bounds)
            overlay.iconSize = image.size
            overlay.frame = button.bounds
            overlay.autoresizingMask = [.width, .height]
            if overlay.superview == nil { button.addSubview(overlay) }
            overlay.needsDisplay = true
            statusWarningOverlay = overlay
        } else {
            statusWarningOverlay?.removeFromSuperview()
            statusWarningOverlay = nil
        }
        // 有意**不设** toolTip：菜单栏图标的悬浮提示在 macOS 上会残留——点开菜单后
        // 它还挂在那排图标下面。⚠️ 本身就是要说的那句话，细节在「配置…」窗顶部。
    }

    // MARK: 权限

    /// 「去授权」：流程与另外两个菜单栏 app（midpaste / TextSync）一致，见 `PermissionGuide`。
    /// 先解释（弹窗写清三步），再触发系统弹窗（顺带把 Chord 登记进列表），
    /// 最后打开系统设置、并在访达里选中 Chord.app——用户拖进去即可。
    private func requestAccessibility() {
        guard PermissionGuide.confirm(
            appName: "Chord",
            reason: "它要替你把按键切到别的 app，必须先被允许「控制这台电脑」。"
        ) else { return }

        // 有意**不**触发系统那个「…想要控制这台电脑」的弹窗。登记本来就不靠它：把 .app 拖进辅助功能列表，系统会当场登记。
        // 想加回系统引导的话，调 `Accessibility.requestPrompt()` 即可——那会多一个弹窗。
        Accessibility.openSettingsPane()
        PermissionGuide.reveal()
        watchForPermissionIfNeeded()
    }

    /// tap 没起来就一直轮询，直到授权。授权发生在「系统设置」里，我们只能回查。
    ///
    /// 不设超时：用户可能过很久才去授权，那时提示条应该照样自己消失。
    /// 每秒一次 AXIsProcessTrusted 的开销可以忽略。
    private func watchForPermissionIfNeeded() {
        guard tap == nil, permissionPoll == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, Accessibility.isTrusted else { return }
            timer.invalidate()
            self.permissionPoll = nil
            AppStatus.log("检测到授权，启动 tap")
            self.startHotkeyTap()
            self.refreshMenuBar()
            self.settings?.refreshPermissionBanner()
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionPoll = timer
    }

    /// 切换开机自启。
    ///
    /// 关键点：**调用没抛错不等于已生效** —— 系统可能把它挂成"等待批准"。
    /// 所以切换后一律回读 `status`，让菜单勾选态反映真实状态，而不是意图。
    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        let enable = sender.state != .on
        switch LaunchAtLogin.setEnabled(enable) {
        case .success:
            AppStatus.log("开机自启 → 请求\(enable ? "开启" : "关闭")，结果：\(LaunchAtLogin.description)")
        case .failure(let error):
            AppStatus.log("开机自启切换失败：\(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "\(enable ? "开启" : "关闭")开机自启失败"
            alert.informativeText = """
                \(error.localizedDescription)

                注意：登录项记的是这个 .app 的路径。开发构建在 build/ 下，
                把它移走会让登录项失效。
                """
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
        // 回读真实状态
        sender.state = LaunchAtLogin.isEnabled ? .on : .off
        if LaunchAtLogin.status == .requiresApproval {
            AppStatus.log("开机自启需要用户在「系统设置 → 通用 → 登录项」里批准")
        }
    }

    /// 手动检查更新。自动检查由 Sparkle 按 Info.plist 的 SUEnableAutomaticChecks
    /// 在后台做；这里只是给用户一个「现在就看」的入口。
    @objc private func checkForUpdates() {
        guard let updater = updaterController?.updater else {
            AppStatus.log("更新器还没初始化，忽略检查更新")
            return
        }
        AppStatus.log("手动检查更新")
        updater.checkForUpdates()
    }

    /// 把每个组里每个 app 的窗口顺序（含屏号/坐标/焦点）写到文件。
    ///
    /// 调用点：**启动后自动跑一次**（菜单项已移除）。为什么必须让 app 自己写：
    /// 读窗口需要辅助功能权限，而只有通过 open 启动的 app 有（TCC 按进程身份判定）。
    /// 自动跑意味着不必人工去点菜单——依赖人操作会把诊断卡在别人手上。
    private func writeWindowOrderDump() {
        var lines = [AppStatus.environmentSummary(), ""]
        // 顺手量一遍枚举耗时：这条路径和热键走的是同一个 `windows(of:)`，
        // 而热键那边每按一次就会跑一到两遍。启动时量一次，不用等人按键。
        // 每个 app 量 3 次：第一次是"冷"的（AX 元素还没进本地缓存），后两次是稳定值。
        // 只看单次会被 10ms 级的抖动骗到——热键那条路更像"冷"的那次。
        let repetitions = 3
        var samples: [(app: AppRef, cold: Double, warm: Double)] = []
        for group in ConfigStore.shared.groups {
            lines.append("组 \(group.shortcutLabel)（\(group.apps.count) 个 app）")
            for app in group.apps {
                lines.append("  \(app.displayName)  运行中=\(app.isRunning)")
                var order: [String] = []
                var timings: [Double] = []
                for _ in 0..<repetitions {
                    let startedAt = DispatchTime.now().uptimeNanoseconds
                    order = WindowEnumerator.describeOrder(of: app)
                    timings.append(Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000)
                }
                if app.isRunning, let cold = timings.first {
                    let warm = timings.sorted()[timings.count / 2]
                    samples.append((app, cold, warm))
                }
                for line in order {
                    lines.append("    " + line)
                }
            }
            lines.append("")
        }
        AppStatus.writeWindowOrder(lines.joined(separator: "\n") + "\n")
        AppStatus.log("已写入窗口顺序诊断（\(ConfigStore.shared.groups.count) 个组）")
        if let slowestCold = samples.max(by: { $0.cold < $1.cold }) {
            let coldTotal = samples.reduce(0) { $0 + $1.cold }
            let warmTotal = samples.reduce(0) { $0 + $1.warm }
            AppStatus.log(String(
                format: "窗口枚举（各 %d 次）：%d 个在跑的 app 冷 %.1fms / 稳 %.1fms，"
                    + "平均 %.1f/%.1fms，最慢 %@ 冷 %.1fms",
                repetitions, samples.count, coldTotal, warmTotal,
                coldTotal / Double(samples.count), warmTotal / Double(samples.count),
                slowestCold.app.displayName, slowestCold.cold))

            // 分项：把同一份枚举再跑一遍，这次让它把每段的耗时填出来。
            var stages = WindowEnumerator.StageTimings()
            withUnsafeMutablePointer(to: &stages) { pointer in
                _ = WindowEnumerator.windowsIfAvailable(of: slowestCold.app, timings: pointer)
            }
            AppStatus.log(String(
                format: "  分项（%@，缓存 %d 个）：AX列表 %.1f / 存活检查 %.1f / 桌面映射 %.1f"
                    + " / 逐窗口 %.1f / 占位行 %.1f / 排序 %.1f ms",
                slowestCold.app.displayName, stages.cacheCount,
                stages.axList, stages.cacheAlive, stages.desktopMap,
                stages.perWindow, stages.placeholders, stages.sort))
        }
    }

    // MARK: 窗口

    @objc private func showSettings() {
        // 记一笔"窗真的被弹出来了"：开机自启不弹窗这条行为在屏幕上看不见，
        // 只能靠日志区分"没弹"和"弹了但没注意到"。
        AppStatus.log("弹配置窗（这次启动来源=\(LaunchContext.origin.rawValue)）")
        if settings == nil {
            let controller = SettingsWindowController()
            controller.isHotkeyTapAvailable = { [weak self] in self?.tap != nil }
            controller.onAuthorize = { [weak self] in self?.requestAccessibility() }
            settings = controller
        }
        settings?.showWindow(nil)
        settings?.window?.makeKeyAndOrderFront(nil)
        settings?.reload()
        NSApp.activate(ignoringOtherApps: true)
    }


    // MARK: tap

    private func startHotkeyTap() {
        guard tap == nil else { return }
        let created = HotkeyTap(level: .session, placement: .head, listenOnly: false)
        created.onReenabled = { reason in
            NSLog("Chord: tap 被系统禁用（\(reason)）→ 已重新启用")
        }
        created.onEvent = { [weak self] event in
            self?.route(event) ?? false
        }
        guard created.start() else {
            NSLog("Chord: CGEventTap 创建失败（辅助功能未授权？）")
            AppStatus.log("CGEventTap 创建失败 —— tapCreate 返回 nil")
            return
        }
        tap = created
        NSLog("Chord: CGEventTap 已启用")
        AppStatus.log("CGEventTap 已启用")
    }

    // MARK: 事件路由

    /// 返回 true = 吞掉该事件。
    private func route(_ event: HotkeyTap.KeyEvent) -> Bool {
        // 1. 录制期：配置窗优先，且把所有按键都吃掉（你在按键，不该同时打字）
        if let settings, settings.consumeWhileRecording(event) { return true }

        // 2. 正在切换
        if switcher.isActive { return routeWhileSwitching(event) }

        // 3. 空闲：看是不是某个组的热键
        guard event.type == .keyDown, !event.isRepeat else { return false }
        guard let group = matchingGroup(for: event) else { return false }

        enterGroup(group)
        return true
    }

    private func matchingGroup(for event: HotkeyTap.KeyEvent) -> GroupConfig? {
        GroupConfig.matching(ConfigStore.shared.groups,
                             keyCode: UInt16(truncatingIfNeeded: event.keycode),
                             flags: event.nsFlags)
    }

    // MARK: 切换

    /// `switchingFrom` 只在「按住修饰键换组」时传：日志里要说清是从哪一组换过来的，
    /// 否则热键路径的日志会把一次纠错看成两次独立的进入。
    private func enterGroup(_ group: GroupConfig, switchingFrom previous: String? = nil) {
        // 埋点：这一段**跑在 CGEventTap 回调里**，单 app 组还会在这里同步做一次 AX 枚举。
        // 它有多长，就代表热键被阻塞了多久——所以每次进组都记下来，别靠感觉。
        let startedAt = DispatchTime.now().uptimeNanoseconds
        enterStartedAt = startedAt
        lastEnumerationStages = nil

        guard let state = switcher.enter(group: group) else {
            NSSound.beep()          // 空组：按了什么都不会发生，给个声音
            return
        }
        activeModifiers = group.modifierFlags
        activeKeyCode = group.keyCode
        scheduleHUD(state)
        // 记一笔进入状态：我看不见 HUD，但可以从日志判断交互走到哪一步了。
        var detail = "耗时=\(Self.milliseconds(since: startedAt))ms"
        if let stages = lastEnumerationStages {
            detail += String(
                format: "（AX列表 %.1f / 存活 %.1f / 桌面 %.1f / 逐窗口 %.1f / 占位 %.1f / 排序 %.1f）",
                stages.axList, stages.cacheAlive, stages.desktopMap,
                stages.perWindow, stages.placeholders, stages.sort)
        }
        AppStatus.log((previous.map { "换组 \($0) → \(group.shortcutLabel)" }
                       ?? "进入组 \(group.shortcutLabel)")
                      + " apps=\(state.apps.count) "
                      + "层=\(state.layer == .windows ? "windows" : "apps") "
                      + "窗口=\(state.windows.count) 高亮=\(state.layerIndex + 1)/\(state.layerCount) "
                      + detail)
    }

    /// 热键路径的耗时埋点。`--status` 里直接能看到真实数字。
    ///
    /// 量的是**按键回调里同步花掉的时间**：这才是"手速跟不上"的来源
    /// （AX 是跨进程 IPC，慢的 app 会把它拖到几十上百毫秒）。
    private var enterStartedAt: UInt64?

    private static func milliseconds(since start: UInt64) -> String {
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        return String(format: "%.1f", elapsed)
    }

    /// 延迟显示浮层。
    ///
    /// 按下就渲染的话，"按一下立刻松手打开默认 app"这条最常用的路径会闪一下浮层。
    /// 延迟 150ms：松手提交时把定时器取消，浮层从头到尾没出现过。
    /// 但**没有任何可选项**时（单 app 且它没有多窗口）不显示浮层，也不必延迟。
    private func scheduleHUD(_ state: GroupSwitcher.State) {
        hudShowTimer?.invalidate()
        hudShowTimer = nil

        // 单 app 组：`enter` 内部**已经** drillDown 枚举过一次了。
        // `layer == .apps` 就说明那次枚举发现窗口 ≤1（drillDown 只在 >1 时才切到窗口层），
        // 所以这里不必再查一遍——以前每按一次键都会因此多跑一次完整 AX 枚举
        // （实测最慢的 app 一次 19ms，等于把按键阻塞时间翻倍）。
        if state.apps.count == 1, state.layer == .apps {
            return
        }

        let expected: TimeInterval = 0.15
        let timer = Timer(timeInterval: expected, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.hudShowTimer = nil
            if let current = self.switcher.state { self.hud.show(current) }
            // 只记异常：150ms 是设计值，超出的部分才是"主线程被别的活占住了"。
            if let start = self.enterStartedAt {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                let late = elapsed - expected * 1000
                if late > 50 {
                    AppStatus.log("浮层比设计值晚了 \(String(format: "%.0f", late))ms —— 主线程被占")
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hudShowTimer = timer
    }

    /// 立即渲染（用户已经在选，需要反馈，不能再等）。
    private func showHUDNow() {
        hudShowTimer?.invalidate()
        hudShowTimer = nil
        if let state = switcher.state { hud.show(state) }
    }

    private func dismissHUD() {
        hudShowTimer?.invalidate()
        hudShowTimer = nil
        hud.hide()
    }

    private func commitSwitching() {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        dismissHUD()
        let action = switcher.commit()
        activeModifiers = []
        activeKeyCode = 0
        enterStartedAt = nil
        guard let action else { return }

        // 记下**实际走了哪条路**：「切过去跟没切一样」是屏幕上看不见的症状，
        // 有这一行就能从日志分辨是提了窗口、只激活，还是补了 reopen（`--status`）。
        let outcome: WindowEnumerator.ActivationOutcome
        switch action {
        case .activate(let app):
            outcome = WindowEnumerator.activate(app)
        case .raiseWindow(let app, let window):
            outcome = WindowEnumerator.activate(app, raising: window)
        }
        AppStatus.log("提交切换 action=\(action) 结果=\(outcome.rawValue) "
                      + "耗时=\(Self.milliseconds(since: startedAt))ms")
    }

    private func cancelSwitching() {
        dismissHUD()
        switcher.cancel()
        enterStartedAt = nil
        activeModifiers = []
        activeKeyCode = 0
    }

    /// 切换进行中的事件。
    ///
    /// 不变量：**循环键自身的抬起不提交**；提交只发生在和弦被打破时
    /// （任一修饰键抬起）。这条同时覆盖"先按组键再按修饰键"和"两键同时松开"。
    ///
    /// 按键语义全部由 `SwitchRouting` 决定（纯函数，`--switch-test` 覆盖），
    /// 这里只执行副作用。
    private func routeWhileSwitching(_ event: HotkeyTap.KeyEvent) -> Bool {
        let decision = SwitchRouting.decide(event: event,
                                            activeModifiers: activeModifiers,
                                            activeKeyCode: activeKeyCode,
                                            groups: ConfigStore.shared.groups)
        switch decision {
        case .pass:
            return false
        case .commitAndPass:
            commitSwitching()
            return false
        case .swallow:
            return true
        case .cancel:
            AppStatus.log("Esc 取消切换")
            cancelSwitching()
            return true
        case .drillDown:
            let startedAt = DispatchTime.now().uptimeNanoseconds
            if switcher.drillDown() != nil {
                showHUDNow()
                AppStatus.log("下钻 窗口=\(switcher.state?.windows.count ?? 0) "
                              + "耗时=\(Self.milliseconds(since: startedAt))ms")
            }
            return true
        case .drillUp:
            if switcher.drillUp() != nil { showHUDNow() }
            return true
        case .advance:
            switcher.advance()
            showHUDNow()
            return true
        case .switchGroup(let group):
            switchToGroup(group)
            return true
        }
    }

    /// 按住修饰键时改按了另一组的键：丢掉当前环，按「全新进入」处理。
    ///
    /// 空组没有可去的地方，和空闲时按它一样只响一声，并**保留当前环**——
    /// 换组途中再因为一个空组把整次切换弄没，比不换更糟。
    private func switchToGroup(_ group: GroupConfig) {
        guard !group.apps.isEmpty else {
            NSSound.beep()
            AppStatus.log("换组 \(group.shortcutLabel) 是空组，保持当前组")
            return
        }
        let previous = switcher.state?.shortcut
        enterGroup(group, switchingFrom: previous)
        // 已经是这次选择的第二下按键了，反馈不能再等 150ms。
        showHUDNow()
    }
}

extension AppDelegate {
    /// 菜单要弹出来时刷新一次勾选态：用户可能在「系统设置」里改过，
    /// 只靠我们自己的切换动作去更新会显示成过期状态。
    func menuWillOpen(_ menu: NSMenu) {
        launchAtLoginItem?.state = LaunchAtLogin.isEnabled ? .on : .off
    }
}

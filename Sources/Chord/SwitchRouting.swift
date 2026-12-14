import Cocoa

/// 切换进行中的按键语义。
///
/// 从 `AppDelegate` 的事件路由里抽出来的**纯决策**：喂进一个 tap 事件和当前和弦，
/// 回答「这一下算什么」，副作用由调用方执行。抽出来是为了能脱开辅助功能权限
/// 用 `--switch-test` 断言——尤其是「⌘N 按错数字、⌘ 没松直接换一个数字」这条。
enum SwitchRouting {

    enum Decision: Equatable {
        /// 和弦被打破：提交当前高亮，并把这一下放给前台 app。
        case commitAndPass
        /// 放行，不吞。
        case pass
        /// 吞掉，什么都不做。
        case swallow
        /// Esc：取消这一轮。
        case cancel
        /// ↓：下钻到窗口层。
        case drillDown
        /// ↑：回到 app 层。
        case drillUp
        /// 再按一次组键：在当前层前进。
        case advance
        /// 按的是**另一组**的组键：丢掉当前环，换成那一组。
        case switchGroup(GroupConfig)
    }

    static func decide(event: HotkeyTap.KeyEvent,
                       activeModifiers: NSEvent.ModifierFlags,
                       activeKeyCode: UInt16,
                       groups: [GroupConfig]) -> Decision {
        let flags = event.nsFlags

        // 修饰键状态变化：和弦没破就放行（修饰键的真实状态该让系统知道），破了就提交。
        if event.type == .flagsChanged {
            return flags.isSuperset(of: activeModifiers) ? .pass : .commitAndPass
        }

        // 兜底：tap 被禁用过导致漏掉 flagsChanged 时，靠按键事件里的修饰键状态纠正。
        if event.type == .keyDown, !flags.isSuperset(of: activeModifiers) {
            return .commitAndPass
        }

        let keyCode = UInt16(truncatingIfNeeded: event.keycode)

        // 循环键自身的抬起不提交。其它抬起也放行——前台 app 没收到对应的 keyDown
        // （被我们吞了），一个孤立的 keyUp 无害。
        guard event.type == .keyDown else {
            return keyCode == activeKeyCode ? .swallow : .pass
        }

        // 按住不放产生的 autorepeat 不前进；但组键的 repeat 要吞掉，否则前台 app
        // 会收到一串 ⌘1（在 Chrome 里就是连着切标签）。
        if event.isRepeat {
            return GroupConfig.matching(groups, keyCode: keyCode, flags: flags) == nil ? .pass : .swallow
        }

        switch keyCode {
        case 53:  return .cancel                 // Esc
        case 125: return .drillDown              // ↓
        case 126: return .drillUp                // ↑
        default:  break
        }

        if keyCode == activeKeyCode, GroupConfig.normalized(flags) == activeModifiers {
            return .advance
        }

        // 「按错数字了，⌘ 没松，直接换一个数字」：就地换到那一组。
        // 以前这一下会被放行给前台 app，松手却提交了错的那一组。
        if let group = GroupConfig.matching(groups, keyCode: keyCode, flags: flags) {
            return .switchGroup(group)
        }

        return .pass                             // 别的键放行
    }
}

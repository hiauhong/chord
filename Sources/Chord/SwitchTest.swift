import Carbon.HIToolbox
import Cocoa

/// `--switch-test`：切换过程中的按键语义自测。
///
/// 覆盖用户提出的场景：「⌘N 按错数字了，⌘ 没松，直接换一个数字」
/// ——这一下应该**就地换组**，而不是放给前台 app、松手却提交错的那一组。
/// 决策是纯函数（`SwitchRouting`），不需要辅助功能权限。
func runSwitchTestAndExit() -> Never {
    exit(runSwitchTest())
}

private func runSwitchTest() -> Int32 {
    var failures = 0
    var passed = 0
    func check(_ name: String, _ condition: Bool, _ detail: String = "") {
        if condition {
            passed += 1
            print("✅ \(name)")
        } else {
            failures += 1
            print("❌ \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
        }
    }

    func app(_ name: String) -> AppRef {
        AppRef(path: "/tmp/\(name).app", displayName: name)
    }

    // 真实用户就是这样绑的：⌘1…⌘5，一组一个数字。
    let cmd1 = GroupConfig(keyCode: UInt16(kVK_ANSI_1), modifiers: [.command],
                           apps: [app("A"), app("B")])
    let cmd2 = GroupConfig(keyCode: UInt16(kVK_ANSI_2), modifiers: [.command],
                           apps: [app("C")])
    let optionCmd3 = GroupConfig(keyCode: UInt16(kVK_ANSI_3), modifiers: [.option, .command],
                                 apps: [app("D")])
    let shiftCmd1 = GroupConfig(keyCode: UInt16(kVK_ANSI_1), modifiers: [.shift, .command],
                                apps: [app("E")])
    let empty4 = GroupConfig(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command], apps: [])
    let bare5 = GroupConfig(keyCode: UInt16(kVK_ANSI_5), modifiers: [], apps: [app("F")])
    let groups = [cmd1, cmd2, optionCmd3, shiftCmd1, empty4, bare5]

    let activeModifiers: NSEvent.ModifierFlags = [.command]
    let activeKeyCode = UInt16(kVK_ANSI_1)

    func event(_ type: CGEventType, _ code: Int,
               _ flags: NSEvent.ModifierFlags, repeat isRepeat: Bool = false) -> HotkeyTap.KeyEvent {
        HotkeyTap.KeyEvent(type: type,
                           keycode: Int64(code),
                           flags: CGEventFlags(rawValue: UInt64(flags.rawValue)),
                           isRepeat: isRepeat)
    }

    func decide(_ type: CGEventType, _ code: Int,
                _ flags: NSEvent.ModifierFlags, repeat isRepeat: Bool = false) -> SwitchRouting.Decision {
        SwitchRouting.decide(event: event(type, code, flags, repeat: isRepeat),
                             activeModifiers: activeModifiers,
                             activeKeyCode: activeKeyCode,
                             groups: groups)
    }

    func description(_ decision: SwitchRouting.Decision) -> String {
        switch decision {
        case .switchGroup(let group): return "switchGroup(\(group.shortcutLabel))"
        default: return String(describing: decision)
        }
    }

    print("Chord · 切换期按键语义自测")
    print(String(repeating: "─", count: 56))

    // 1. 用户场景：⌘1 按错 → ⌘ 不松换 ⌘2
    let switched = decide(.keyDown, kVK_ANSI_2, [.command])
    check("按住 ⌘ 再按 2 = 换到 ⌘2 那组，而不是放行", switched == .switchGroup(cmd2),
          "实际 \(description(switched))")
    check("换组后可以直接提交新组", {
        let switcher = GroupSwitcher { _ in [] }
        _ = switcher.enter(group: cmd1)
        switcher.advance()                      // 旧组已经选到第 2 个
        _ = switcher.enter(group: cmd2)         // AppDelegate 收到 switchGroup 后做的事
        let state = switcher.state
        let action = switcher.commit()
        if case .activate(let target)? = action {
            return state?.shortcut == "⌘2" && state?.appIndex == 0
                && target.displayName == "C"
        }
        return false
    }(), "换组必须从新组第 1 个重新开始，不能沿用旧组的下标")

    // 2. 换到一个没绑定的数字：照旧放行，行为不变
    check("⌘9 没绑定 → 放行", decide(.keyDown, kVK_ANSI_9, [.command]) == .pass)
    check("⌘6 没绑定 → 放行", decide(.keyDown, kVK_ANSI_6, [.command]) == .pass)

    // 3. 修饰键要完全相等：⌘3 没绑定，⌥⌘3 才绑定
    check("只按 ⌘3（组是 ⌥⌘3）→ 放行", decide(.keyDown, kVK_ANSI_3, [.command]) == .pass)
    let full = decide(.keyDown, kVK_ANSI_3, [.option, .command])
    check("⌥⌘3 → 换到 ⌥⌘3 那组", full == .switchGroup(optionCmd3), "实际 \(description(full))")

    // 4. 同一个键、不同修饰键：不是「前进」，是换到另一组
    let shiftSameKey = decide(.keyDown, kVK_ANSI_1, [.shift, .command])
    check("⇧⌘1 在 ⌘1 切换中 = 换组（不是前进）",
          shiftSameKey == .switchGroup(shiftCmd1), "实际 \(description(shiftSameKey))")
    check("⌘1 再按一次 = 在当前层前进", decide(.keyDown, kVK_ANSI_1, [.command]) == .advance)

    // 5. 导航键与取消保持原语义
    check("Esc 取消", decide(.keyDown, kVK_Escape, [.command]) == .cancel)
    check("↓ 下钻", decide(.keyDown, kVK_DownArrow, [.command]) == .drillDown)
    check("↑ 回上层", decide(.keyDown, kVK_UpArrow, [.command]) == .drillUp)

    // 6. 抬起：循环键自身的 keyUp 吞掉；别的 keyUp 放行
    check("抬起 ⌘1 不提交且吞掉", decide(.keyUp, kVK_ANSI_1, [.command]) == .swallow)
    check("抬起别的键放行", decide(.keyUp, kVK_ANSI_2, [.command]) == .pass)
    let afterSwitchKeyUp = SwitchRouting.decide(event: event(.keyUp, kVK_ANSI_1, [.command]),
                                                activeModifiers: activeModifiers,
                                                activeKeyCode: UInt16(kVK_ANSI_2),
                                                groups: groups)
    check("换组后抬起旧组键放行（孤立 keyUp 无害）", afterSwitchKeyUp == .pass)

    // 7. 和弦被打破：提交并把这一下交给前台 app
    check("松开 ⌘ 的 flagsChanged → 提交", decide(.flagsChanged, kVK_Command, []) == .commitAndPass)
    check("还按着 ⌘ 的 flagsChanged → 放行", decide(.flagsChanged, kVK_Command, [.command]) == .pass)
    check("多按住 ⇧ 的 flagsChanged → 放行",
          decide(.flagsChanged, kVK_Shift, [.shift, .command]) == .pass)
    check("松开 ⌘ 后再按数字 → 提交并放行",
          decide(.keyDown, kVK_ANSI_2, []) == .commitAndPass)

    // 8. autorepeat 不前进，也不能漏给前台 app
    check("按住 ⌘1 的 repeat 不前进且吞掉",
          decide(.keyDown, kVK_ANSI_1, [.command], repeat: true) == .swallow)
    check("按住 ⌘2 的 repeat 吞掉（别在 Chrome 里连着切标签）",
          decide(.keyDown, kVK_ANSI_2, [.command], repeat: true) == .swallow)
    check("按住 ⌘9 的 repeat 照旧放行",
          decide(.keyDown, kVK_ANSI_9, [.command], repeat: true) == .pass)

    // 9. 匹配规则本身
    check("匹配：⌘2 → ⌘2 组", GroupConfig.matching(groups, keyCode: UInt16(kVK_ANSI_2),
                                                    flags: [.command])?.id == cmd2.id)
    check("匹配：多按 ⇧ 不会误匹配 ⌘2",
          GroupConfig.matching(groups, keyCode: UInt16(kVK_ANSI_2),
                               flags: [.shift, .command]) == nil)
    check("匹配：capsLock 等无关位不影响 ⌘2",
          GroupConfig.matching(groups, keyCode: UInt16(kVK_ANSI_2),
                               flags: [.command, .capsLock])?.id == cmd2.id)
    check("匹配：没有真修饰键的组不生效",
          GroupConfig.matching(groups, keyCode: UInt16(kVK_ANSI_5), flags: []) == nil)
    check("匹配：同键不同修饰键各归各组",
          GroupConfig.matching(groups, keyCode: UInt16(kVK_ANSI_1),
                               flags: [.shift, .command])?.id == shiftCmd1.id)

    // 10. 空组：决策层照实给出目标组，AppDelegate 只响一声并保留当前环
    //     （状态机对空组的判据已在 --state-test / --property-test 里）
    let empty = decide(.keyDown, kVK_ANSI_4, [.command])
    check("⌘4 是空组：决策仍指向那一组（交给调用方处理）",
          empty == .switchGroup(empty4), "实际 \(description(empty))")

    print("")
    print(failures == 0 ? "全部通过：\(passed) 项" : "有 \(failures) 项未通过（通过 \(passed) 项）")
    exit(failures == 0 ? 0 : 1)
}

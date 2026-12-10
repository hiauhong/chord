import ApplicationServices
import Carbon.HIToolbox
import Cocoa

// MARK: - 属性测试的基建

/// 定种子的 PRNG（SplitMix64）。
///
/// 为什么自己写：失败的性质要能**复现**。打印种子 + 用同一个种子重跑，就能拿回同一条
/// 反例；用系统随机源做不到这一点，而"偶尔红一次"的测试等于没有测试。
private struct PropertyRNG {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(next() % span)
    }

    mutating func bool() -> Bool { next() & 1 == 1 }

    mutating func element<T>(_ items: [T]) -> T { items[int(0...(items.count - 1))] }

    mutating func shuffled<T>(_ items: [T]) -> [T] {
        var copy = items
        guard copy.count > 1 else { return copy }
        for index in stride(from: copy.count - 1, to: 0, by: -1) {
            copy.swapAt(index, int(0...index))
        }
        return copy
    }
}

/// 一组检查：`check` 是单个断言，`forAll` 是「∀ 输入 → 结论」。
private final class PropertySuite {
    private(set) var passed = 0
    private(set) var failed = 0

    func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        if condition {
            passed += 1
            print("✅ \(name)")
        } else {
            failed += 1
            let extra = detail()
            print("❌ \(name)\(extra.isEmpty ? "" : " — \(extra)")")
        }
    }

    /// 跑 `count` 组随机输入；第一个反例就停（不刷屏），并打印种子与输入。
    func forAll<T>(_ name: String, count: Int, seed: UInt64,
                   gen: (inout PropertyRNG) -> T,
                   describe: (T) -> String = { String(describing: $0) },
                   property: (T) -> Bool) {
        var rng = PropertyRNG(seed: seed)
        for index in 0..<count {
            let value = gen(&rng)
            if !property(value) {
                failed += 1
                print("❌ \(name) — 反例 #\(index)（seed=\(seed)）")
                print("     \(describe(value))")
                return
            }
        }
        passed += 1
        print("✅ \(name)（\(count) 例，seed=\(seed)）")
    }
}

// MARK: - 共享的生成素材

/// 16 种修饰键组合（⌃⌥⇧⌘ 的幂集）。
private let allModifierSets: [NSEvent.ModifierFlags] = (0..<16).map { bits in
    var flags: NSEvent.ModifierFlags = []
    if bits & 1 != 0 { flags.insert(.control) }
    if bits & 2 != 0 { flags.insert(.option) }
    if bits & 4 != 0 { flags.insert(.shift) }
    if bits & 8 != 0 { flags.insert(.command) }
    return flags
}

/// 随机部分用的键：可打印 ASCII 与具名键，反例读起来是人话。
/// 完整的 0..<128 由穷举覆盖。
private let plainKeyCodes: [UInt16] = [0, 1, 8, 18, 21, 29, 36, 48, 49, 51, 53, 96, 117, 122]

private let aliasTable: [String: [String]] = [
    "cmd": ["cmd", "command", "⌘"],
    "ctrl": ["ctrl", "control", "⌃"],
    "alt": ["alt", "opt", "option", "⌥"],
    "shift": ["shift", "⇧"],
]

private let appPool: [AppRef] = [
    AppRef(path: "/Applications/Alpha.app", displayName: "Alpha"),
    AppRef(path: "/Applications/Beta.app", displayName: "Beta"),
    AppRef(path: "/Applications/Gamma.app", displayName: "Gamma"),
    AppRef(path: "/Applications/Delta.app", displayName: "Delta"),
    AppRef(path: "/Applications/Epsilon.app", displayName: "Epsilon"),
    AppRef(path: "/Applications/Zeta.app", displayName: "Zeta"),
    AppRef(path: "/Applications/Eta.app", displayName: "Eta"),
]

private let sharedElement = AXUIElementCreateSystemWide()

private let digitKeyCodes: [UInt16] = [
    UInt16(kVK_ANSI_1), UInt16(kVK_ANSI_2), UInt16(kVK_ANSI_3),
    UInt16(kVK_ANSI_4), UInt16(kVK_ANSI_5), UInt16(kVK_ANSI_6),
    UInt16(kVK_ANSI_7), UInt16(kVK_ANSI_8), UInt16(kVK_ANSI_9),
    UInt16(kVK_ANSI_0),
]

private func makeWindow(_ title: String, x: CGFloat, y: CGFloat,
                        screen: Int? = 0, desktop: Int? = 1) -> WindowInfo {
    WindowInfo(title: title,
               element: sharedElement,
               isMinimized: false,
               isFocused: false,
               frame: NSRect(x: x, y: y, width: 100, height: 80),
               screenIndex: screen,
               isOnOtherSpace: false,
               desktopIndex: desktop,
               hidden: nil)
}

private func makeTempStore() -> (store: ConfigStore, url: URL, directory: URL) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("chord-property-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("groups.json")
    return (ConfigStore(fileURL: url), url, directory)
}

// MARK: - 入口

/// `--property-test`：把「隐式不变量」跑成可复现的性质检查。
///
/// 和 `--state-test` / `--cache-test` 的分工：那几组是手写场景（一条断言一个例子），
/// 这里是「∀ 输入 → 结论」——穷举或随机几百到几千组，失败时打印种子与反例。
///
/// 为什么不引入 XCTest / SwiftCheck：这个 target 是 SwiftPM 的可执行文件，验证入口
/// 一直是一条命令行（`--self-test` 那套在没有测试宿主时也能跑）。加框架会把
/// 「一个二进制、一条命令」拆成两套，而这里需要的是前者。
func runPropertyTestAndExit() -> Never {
    let started = Date()
    let suite = PropertySuite()

    print("Chord · 属性测试（定种子，失败可复现）")
    print(String(repeating: "─", count: 56))

    // MARK: 1. 编解码：全部 keyCode × 全部修饰键组合

    do {
        var roundTripFailures: [String] = []
        var idempotenceFailures: [String] = []
        for keyCode in UInt16(0)..<128 {
            for modifiers in allModifierSets where !(keyCode == 0 && modifiers.isEmpty) {
                guard let text = ShortcutCodec.string(keyCode: keyCode, modifiers: modifiers) else {
                    roundTripFailures.append("keyCode \(keyCode) + \(modifiers.rawValue) 写不出字符串")
                    continue
                }
                let parsed = ShortcutCodec.parse(text)
                let sameKey = parsed?.keyCode == keyCode
                let sameModifiers = parsed.map {
                    GroupConfig.normalized($0.modifiers) == GroupConfig.normalized(modifiers)
                } ?? false
                if !(sameKey && sameModifiers) {
                    roundTripFailures.append("keyCode \(keyCode) → \"\(text)\" → "
                        + (parsed.map { "\($0.keyCode)" } ?? "nil"))
                }
                if let reparsed = ShortcutCodec.parse(text),
                   ShortcutCodec.string(keyCode: reparsed.keyCode, modifiers: reparsed.modifiers) != text {
                    idempotenceFailures.append(text)
                }
            }
        }
        suite.check("codec 往返：128 个 keyCode × 16 种修饰键组合",
                    roundTripFailures.isEmpty,
                    roundTripFailures.prefix(4).joined(separator: "；")
                        + (roundTripFailures.count > 4 ? "…（共 \(roundTripFailures.count) 例）" : ""))
        suite.check("codec 幂等：string(parse(s)) == s",
                    idempotenceFailures.isEmpty,
                    idempotenceFailures.prefix(4).joined(separator: "；"))
    }

    // 未绑定的判据：两个都空。keyCode 0 是 A 键，不是哨兵。
    do {
        let unbound = ShortcutCodec.string(keyCode: 0, modifiers: [])
        let keyA = ShortcutCodec.string(keyCode: 0, modifiers: [.command])
        let label = KeyLabel.describe(keyCode: 0, modifiers: [.command])
        suite.check("codec 未绑定判据：只有「两个都空」才算未绑定",
                    unbound == nil && keyA == "cmd+a"
                        && ShortcutCodec.parse("cmd+a")?.keyCode == 0
                        && label == "⌘A",
                    "unbound=\(String(describing: unbound)) keyA=\(String(describing: keyA)) label=\(label)")
    }

    // 顺序不敏感 + 别名等价。
    suite.forAll("codec 顺序/别名不敏感", count: 400, seed: 0xC0DE_0001, gen: { rng in
        let keyCode = rng.element(plainKeyCodes)
        let bits = rng.int(1...15)
        var tokens: [String] = []
        if bits & 1 != 0 { tokens.append(rng.element(aliasTable["ctrl"]!)) }
        if bits & 2 != 0 { tokens.append(rng.element(aliasTable["alt"]!)) }
        if bits & 4 != 0 { tokens.append(rng.element(aliasTable["shift"]!)) }
        if bits & 8 != 0 { tokens.append(rng.element(aliasTable["cmd"]!)) }
        var shuffled = rng.shuffled(tokens)
        shuffled.append(ShortcutCodec.keyName(for: keyCode))
        return (keyCode: keyCode,
                modifiers: allModifierSets[bits],
                text: shuffled.joined(separator: "+"))
    }, describe: { $0.text }, property: { input in
        guard let parsed = ShortcutCodec.parse(input.text) else { return false }
        return parsed.keyCode == input.keyCode
            && GroupConfig.normalized(parsed.modifiers) == GroupConfig.normalized(input.modifiers)
    })

    // 非法输入必须拒绝，而不是猜。
    do {
        let invalid = ["", "   ", "cmd", "cmd+cmd+4", "cmd+4+5", "cmd+notakey",
                       "key", "key-1", "key99999", "cmd+shift"]
        let accepted = invalid.filter { ShortcutCodec.parse($0) != nil }
        suite.check("codec 拒绝非法串", accepted.isEmpty, "被误收：\(accepted)")
    }

    // 键名要可手写（写进 JSON 得是人能读的）；显示名不能为空。
    //
    // 不断言「每个 ASCII 标点都在主字体里有字形」：`.AppleSystemUIFont` 对 `[` `]`
    // 返回 glyph 0，但 AppKit 渲染时会走字体级联，照样画得出来——那条断言量的是
    // 主字体的覆盖，不是能不能看。特殊符号（⌘⇥↩⇞⇟…）才是真会变方框的那批，
    // 由 `missingDisplayGlyphs()` 负责，它已经是运行时兜底的一部分。
    do {
        var unreadable: [String] = []
        var emptyDisplays: [String] = []
        for keyCode in UInt16(1)..<128 {
            let name = ShortcutCodec.keyName(for: keyCode)
            if name.unicodeScalars.contains(where: { !$0.isASCII || $0.value < 33 }) {
                unreadable.append("\(keyCode)→\(name.debugDescription)")
            }
            if ShortcutCodec.displayName(for: keyCode).isEmpty {
                emptyDisplays.append("\(keyCode)")
            }
        }
        suite.check("codec 键名可手写（全可见 ASCII）", unreadable.isEmpty,
                    unreadable.prefix(4).joined(separator: "；"))
        suite.check("codec 显示名非空 + 特殊符号都有字形",
                    emptyDisplays.isEmpty && ShortcutCodec.missingDisplayGlyphs().isEmpty,
                    "空显示名：\(emptyDisplays.prefix(4))；缺字形：\(ShortcutCodec.missingDisplayGlyphs())")
    }

    // MARK: 2. 配置：落盘往返、排序、移动

    suite.forAll("store save→load 往返（id / keyCode / modifiers / apps）",
                 count: 120, seed: 0x51A7_0001,
                 gen: { rng in
                     var spec: [(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, apps: [AppRef])] = []
                     let groupCount = rng.int(0...5)
                     for _ in 0..<groupCount {
                         var apps: [AppRef] = []
                         let appCount = rng.int(0...3)
                         for _ in 0..<appCount {
                             let app = rng.element(appPool)
                             if !apps.contains(app) { apps.append(app) }
                         }
                         spec.append((UInt16(rng.int(0...127)),
                                      allModifierSets[rng.int(0...15)],
                                      apps))
                     }
                     return spec
                 },
                 describe: { spec in
                     spec.map { "\($0.keyCode)/\($0.modifiers.rawValue)/\($0.apps.count)app" }
                         .joined(separator: " ")
                 },
                 property: { spec in
                     let (store, url, directory) = makeTempStore()
                     defer { try? FileManager.default.removeItem(at: directory) }
                     var expected: [(id: UUID, keyCode: UInt16, modifiers: UInt, apps: [String])] = []
                     for item in spec {
                         let group = store.addGroup(keyCode: item.keyCode, modifiers: item.modifiers)
                         for app in item.apps {
                             guard let index = store.groups.firstIndex(where: { $0.id == group.id }) else { return false }
                             _ = store.appendApp(app, groupAt: index)
                         }
                         expected.append((group.id, item.keyCode,
                                          GroupConfig.normalized(item.modifiers).rawValue,
                                          item.apps.map(\.path)))
                     }
                     guard store.save() else { return false }
                     let reloaded = ConfigStore(fileURL: url)
                     guard reloaded.groups.count == expected.count else { return false }
                     for item in expected {
                         guard let actual = reloaded.groups.first(where: { $0.id == item.id }),
                               actual.keyCode == item.keyCode,
                               actual.modifiers == item.modifiers,
                               actual.apps.map(\.path) == item.apps else { return false }
                     }
                     return true
                 })

    // 写回幂等：`--normalize-config` 声称的幂等，得是机器断言的。
    do {
        let (store, _, directory) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        store.addGroup(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command])
        store.addGroup(keyCode: UInt16(kVK_ANSI_R), modifiers: [.command, .shift])
        _ = store.appendApp(appPool[0], groupAt: 0)
        let first = store.save() ? (try? Data(contentsOf: store.fileURL)) : nil
        let second = store.save() ? (try? Data(contentsOf: store.fileURL)) : nil
        suite.check("store 写回幂等：连续两次 save 字节相同", first != nil && first == second)
    }

    suite.forAll("ordered 保置换 + 幂等 + 已绑定在前", count: 300, seed: 0x0DDE_0001,
                 gen: { rng in
                     var groups: [GroupConfig] = []
                     let count = rng.int(0...8)
                     for _ in 0..<count {
                         groups.append(GroupConfig(keyCode: UInt16(rng.int(0...127)),
                                                   modifiers: rng.element(allModifierSets)))
                     }
                     return groups
                 },
                 describe: { "\($0.count) 组" },
                 property: { groups in
                     let once = ConfigStore.ordered(groups)
                     let twice = ConfigStore.ordered(once)
                     let sameMultiset = Set(once.map(\.id)) == Set(groups.map(\.id))
                     let idempotent = once.map(\.id) == twice.map(\.id)
                     let boundCount = once.filter(\.hasRequiredModifier).count
                     let boundFirst = once.prefix(boundCount).allSatisfy(\.hasRequiredModifier)
                     return sameMultiset && idempotent && boundFirst
                 })

    // 快捷键互不相同时，排序结果与输入顺序无关。
    suite.forAll("ordered 输入无关（快捷键互异）", count: 200, seed: 0x0DDE_0002,
                 gen: { rng in
                     var used: Set<String> = []
                     var groups: [GroupConfig] = []
                     let count = rng.int(0...8)
                     for _ in 0..<count {
                         var keyCode = UInt16(rng.int(0...127))
                         var flags = rng.element(allModifierSets)
                         // 必须有 ⌘/⌥/⌃：未绑定组共享同一个排序键（并列保持输入序），
                         // 它们之间的相对顺序**按设计**就依赖输入，不在这一条里断言。
                         while flags.intersection([.command, .option, .control]).isEmpty {
                             flags = rng.element(allModifierSets)
                         }
                         var tries = 0
                         while used.contains("\(keyCode)|\(flags.rawValue)"), tries < 32 {
                             keyCode = UInt16(rng.int(0...127))
                             flags = rng.element(allModifierSets)
                             tries += 1
                         }
                         guard !used.contains("\(keyCode)|\(flags.rawValue)") else { continue }
                         used.insert("\(keyCode)|\(flags.rawValue)")
                         groups.append(GroupConfig(keyCode: keyCode, modifiers: flags))
                     }
                     return (groups, rng.shuffled(groups))
                 },
                 describe: { "\($0.0.count) 组" },
                 property: { input in
                     ConfigStore.ordered(input.0).map(\.id) == ConfigStore.ordered(input.1).map(\.id)
                 })

    // 并列组（未绑定 / 仅 shift）保持输入顺序：这是「表格行号 == 数组下标」的另一半。
    suite.forAll("ordered 并列时保持输入顺序", count: 200, seed: 0x0DDE_0003,
                 gen: { rng in
                     var groups: [GroupConfig] = []
                     let count = rng.int(1...8)
                     for _ in 0..<count {
                         // 只留不足以当热键的修饰键组合：⌘/⌥/⌃ 一个都没有。
                         var flags = rng.element(allModifierSets)
                         while !flags.intersection([.command, .option, .control]).isEmpty {
                             flags = rng.element(allModifierSets)
                         }
                         groups.append(GroupConfig(keyCode: UInt16(rng.int(0...127)), modifiers: flags))
                     }
                     return rng.shuffled(groups)
                 },
                 describe: { "\($0.count) 组" },
                 property: { shuffled in
                     ConfigStore.ordered(shuffled).map(\.id) == shuffled.map(\.id)
                 })

    // 「按键盘阅读顺序」：1..9 之后才是 0。
    do {
        let input = [digitKeyCodes[3], digitKeyCodes[9], digitKeyCodes[0], digitKeyCodes[8]]
        let sorted = ConfigStore.ordered(input.map { GroupConfig(keyCode: $0, modifiers: [.command]) })
        let names = sorted.map { ShortcutCodec.keyName(for: $0.keyCode) }
        suite.check("ordered 数字键按阅读顺序（0 在 9 之后）",
                    names == ["1", "4", "9", "0"], "实际 \(names)")
    }

    // 组内移动：置换 + 落点语义（含方向修正）。
    suite.forAll("组内移动：置换 + 落点夹取", count: 200, seed: 0x3091_0001,
                 gen: { rng in
                     (count: rng.int(1...5), from: rng.int(0...5), to: rng.int(0...6))
                 },
                 describe: { "n=\($0.count) from=\($0.from) to=\($0.to)" },
                 property: { input in
                     let n = input.count
                     guard input.from < n else { return true }   // 越界由另一条性质覆盖
                     let (store, _, directory) = makeTempStore()
                     defer { try? FileManager.default.removeItem(at: directory) }
                     store.addGroup(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command])
                     for index in 0..<n {
                         _ = store.appendApp(appPool[index], groupAt: 0)
                     }
                     let before = store.groups[0].apps
                     store.moveAppWithinGroup(0, from: input.from, to: input.to)
                     let after = store.groups[0].apps
                     let expectedTarget = max(0, min(n - 1, input.to > input.from ? input.to - 1 : input.to))
                     var expected = before
                     expected.remove(at: input.from)
                     expected.insert(before[input.from], at: expectedTarget)
                     return after.map(\.path) == expected.map(\.path)
                 })

    // 跨组移动：落点直接用，不做方向修正。
    suite.forAll("跨组移动：落点按目标组下标", count: 200, seed: 0x3091_0002,
                 gen: { rng in
                     (left: rng.int(1...4), right: rng.int(0...3),
                      from: rng.int(0...4), to: rng.int(0...5))
                 },
                 describe: { "左\($0.left) 右\($0.right) from=\($0.from) to=\($0.to)" },
                 property: { input in
                     guard input.from < input.left else { return true }
                     let (store, _, directory) = makeTempStore()
                     defer { try? FileManager.default.removeItem(at: directory) }
                     store.addGroup(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command])
                     store.addGroup(keyCode: UInt16(kVK_ANSI_5), modifiers: [.command])
                     for index in 0..<input.left {
                         _ = store.appendApp(appPool[index], groupAt: 0)
                     }
                     for index in 0..<input.right {
                         _ = store.appendApp(appPool[index + 3], groupAt: 1)
                     }
                     let moved = store.groups[0].apps[input.from]
                     let rightBefore = store.groups[1].apps
                     store.moveApp(fromGroup: 0, appAt: input.from, toGroup: 1, at: input.to)
                     let target = max(0, min(rightBefore.count, input.to))
                     var expected = rightBefore
                     expected.insert(moved, at: target)
                     return store.groups[0].apps.count == input.left - 1
                         && store.groups[1].apps.map(\.path) == expected.map(\.path)
                 })

    // 越界调用必须是 no-op（不能悄悄改一半）。
    do {
        let (store, _, directory) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        store.addGroup(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command])
        _ = store.appendApp(appPool[0], groupAt: 0)
        let before = store.groups.map { ($0.id, $0.keyCode, $0.apps.map(\.path)) }
        store.removeGroup(at: 9)
        store.removeApp(groupAt: 0, appAt: 9)
        store.setShortcut(99, modifiers: [.command], groupAt: 9)
        store.clearShortcut(groupAt: 9)
        store.moveAppWithinGroup(0, from: 9, to: 0)
        store.moveApp(fromGroup: 0, appAt: 9, toGroup: 0, at: 0)
        let after = store.groups.map { ($0.id, $0.keyCode, $0.apps.map(\.path)) }
        suite.check("越界变更全是 no-op",
                    before.count == after.count
                        && zip(before, after).allSatisfy {
                            $0.0 == $1.0 && $0.1 == $1.1 && $0.2 == $1.2
                        })
    }

    do {
        let (store, _, directory) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        store.addGroup(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command])
        let first = store.appendApp(appPool[0], groupAt: 0)
        let duplicate = store.appendApp(AppRef(path: "/Applications/./Alpha.app", displayName: "Alpha 别名"),
                                        groupAt: 0)
        let second = store.appendApp(appPool[1], groupAt: 0)
        suite.check("appendApp 去重（按规范化路径）",
                    first && !duplicate && second && store.groups[0].apps.count == 2)
    }

    // 坏配置：先备份、再清空；绝不能把原文件覆盖掉。
    do {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("chord-property-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("groups.json")
        let garbage = Data("{ \"schemaVersion\": 1, \"groups\": [ oops".utf8)
        try? garbage.write(to: url)
        let store = ConfigStore(fileURL: url)
        let backup = store.loadFailureBackupURL
        let backupBytes = backup.flatMap { try? Data(contentsOf: $0) }
        suite.check("坏配置：清空内存 + 备份原文件",
                    store.groups.isEmpty && backup != nil && backupBytes == garbage,
                    "backup=\(backup?.lastPathComponent ?? "nil")")
    }

    // MARK: 3. 状态机：任意动作序列

    suite.forAll("状态机：任意动作序列的层/下标不变式", count: 400, seed: 0x5EED_0001,
                 gen: { rng in
                     var windowCounts: [Int] = []
                     for _ in 0...4 { windowCounts.append(rng.int(0...4)) }
                     var actions: [Int] = []
                     for _ in 0...8 { actions.append(rng.int(0...4)) }
                     return (apps: rng.int(1...4),
                             windows: windowCounts,
                             focused: rng.bool() ? rng.int(0...3) : nil,
                             actions: actions)
                 },
                 describe: {
                     "apps=\($0.apps) windows=\($0.windows) "
                         + "focused=\(String(describing: $0.focused)) actions=\($0.actions)"
                 },
                 property: { scenario in
                     let apps: [AppRef] = (0..<scenario.apps).map {
                         AppRef(path: "/tmp/app\($0).app", displayName: "app\($0)")
                     }
                     let switcher = GroupSwitcher { app in
                         let digits = app.path.dropFirst("/tmp/app".count).dropLast(".app".count)
                         let index = Int(digits) ?? 0
                         let count = scenario.windows[index]
                         return (0..<count).map { slot in
                             WindowInfo(title: "w\(slot)", element: sharedElement,
                                        isMinimized: false,
                                        isFocused: scenario.focused == slot,
                                        frame: NSRect(x: CGFloat(slot) * 120, y: 0, width: 100, height: 80),
                                        screenIndex: 0, isOnOtherSpace: false,
                                        desktopIndex: 1, hidden: nil)
                         }
                     }
                     _ = switcher.enter(group: GroupConfig(keyCode: UInt16(kVK_ANSI_4),
                                                           modifiers: [.command], apps: apps))
                     for action in scenario.actions {
                         switch action {
                         case 0: switcher.advance()
                         case 1: switcher.drillDown()
                         case 2: switcher.drillUp()
                         case 3: switcher.commit()
                         default: switcher.cancel()
                         }
                         guard let state = switcher.state else { continue }
                         guard state.apps.indices.contains(state.appIndex) else { return false }
                         if state.layer == .apps {
                             guard state.windows.isEmpty, state.windowIndex == 0 else { return false }
                         } else {
                             guard state.windows.count > 1,
                                   state.windows.indices.contains(state.windowIndex) else { return false }
                         }
                     }
                     return true
                 })

    do {
        let windowCounts: [String: Int] = ["Alpha": 3, "Beta": 1, "Gamma": 0]
        let switcher = GroupSwitcher { app in
            let count = windowCounts[app.displayName] ?? 0
            return (0..<count).map { slot in
                WindowInfo(title: "w\(slot)", element: sharedElement, isMinimized: false,
                           isFocused: slot == 0,
                           frame: NSRect(x: 0, y: CGFloat(slot) * 120, width: 100, height: 80),
                           screenIndex: 0, isOnOtherSpace: false, desktopIndex: 1, hidden: nil)
            }
        }
        _ = switcher.enter(group: GroupConfig(keyCode: UInt16(kVK_ANSI_4),
                                              modifiers: [.command], apps: [appPool[0], appPool[1], appPool[2]]))
        switcher.advance()
        let first = switcher.state?.appIndex
        switcher.advance()
        let second = switcher.state?.appIndex
        switcher.advance()
        let wrapped = switcher.state?.appIndex          // 回卷到 Alpha
        switcher.drillDown()
        let layer = switcher.state?.layer
        let drillStart = switcher.state?.windowIndex    // 焦点是第 0 个 → 落在第 1 个
        switcher.commit()
        suite.check("状态机：前进回卷 / 下钻起点 / 提交清空",
                    first == 1 && second == 2 && wrapped == 0
                        && layer == .windows && drillStart == 1 && switcher.state == nil)
    }

    do {
        let switcher = GroupSwitcher { _ in [] }
        _ = switcher.enter(group: GroupConfig(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command],
                                              apps: [appPool[0], appPool[1]]))
        let result = switcher.enter(group: GroupConfig(keyCode: UInt16(kVK_ANSI_5), modifiers: [.command],
                                                       apps: []))
        suite.check("状态机：进入空组返回 nil 且不留旧环", result == nil && switcher.state == nil)
    }

    do {
        func switcherWithWindows(_ count: Int) -> GroupSwitcher {
            GroupSwitcher { _ in
                (0..<count).map { slot in
                    WindowInfo(title: "w\(slot)", element: sharedElement, isMinimized: false,
                               isFocused: false,
                               frame: NSRect(x: 0, y: CGFloat(slot) * 120, width: 100, height: 80),
                               screenIndex: 0, isOnOtherSpace: false, desktopIndex: 1, hidden: nil)
                }
            }
        }
        let multi = switcherWithWindows(3)
        _ = multi.enter(group: GroupConfig(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command],
                                           apps: [appPool[0]]))
        let single = switcherWithWindows(1)
        _ = single.enter(group: GroupConfig(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command],
                                            apps: [appPool[0]]))
        suite.check("状态机：单 app 组按窗口数决定是否直入窗口层",
                    multi.state?.layer == .windows && single.state?.layer == .apps)
    }

    // MARK: 4. 窗口排序与缓存合并

    suite.forAll("窗口排序：是输入的置换", count: 300, seed: 0x1D50_0001,
                 gen: { rng in
                     var windows: [WindowInfo] = []
                     let count = rng.int(0...12)
                     for index in 0..<count {
                         windows.append(makeWindow("w\(index)",
                                                   x: CGFloat(rng.int(0...3) * 400),
                                                   y: CGFloat(rng.int(0...3) * 400),
                                                   screen: rng.bool() ? rng.int(0...2) : nil,
                                                   desktop: rng.bool() ? rng.int(1...3) : nil))
                     }
                     return windows
                 },
                 describe: { "\($0.count) 个窗口" },
                 property: { windows in
                     let sorted = WindowEnumerator.sorted(windows)
                     return sorted.count == windows.count
                         && Set(sorted.map(\.title)) == Set(windows.map(\.title))
                 })

    suite.forAll("窗口排序：键互异时与输入顺序无关", count: 200, seed: 0x1D50_0002,
                 gen: { rng in
                     var windows: [WindowInfo] = []
                     let count = rng.int(1...6)
                     for index in 0..<count {
                         windows.append(makeWindow("w\(index)",
                                                   x: CGFloat(index * 300),
                                                   y: CGFloat(index * 300)))
                     }
                     return windows
                 },
                 describe: { "\($0.count) 个窗口" },
                 property: { windows in
                     let reference = WindowEnumerator.sorted(windows).map(\.title)
                     var rng = PropertyRNG(seed: 0x1D50_0002)
                     for _ in 0..<8 {
                         let shuffled = rng.shuffled(windows)
                         if WindowEnumerator.sorted(shuffled).map(\.title) != reference { return false }
                     }
                     return true
                 })

    do {
        let placed = makeWindow("placed", x: 0, y: 0)
        let unplaced = makeWindow("unplaced", x: 999, y: 999, screen: nil, desktop: nil)
        suite.check("窗口排序：读不到屏幕的排在最后",
                    WindowEnumerator.sorted([unplaced, placed]).map(\.title) == ["placed", "unplaced"])
    }

    // 缓存合并：保序、只留活着的、与 fresh 重复的旧副本退休。
    suite.forAll("窗口缓存合并：shown == fresh + 存活且不在 fresh 的缓存项",
                 count: 300, seed: 0xCAFE_0001,
                 gen: { rng in
                     var fresh: [Int] = []
                     for _ in 0...4 { fresh.append(rng.int(0...20)) }
                     var cached: [Int] = []
                     for _ in 0...4 { cached.append(rng.int(0...20)) }
                     var alive: Set<Int> = []
                     for value in cached where rng.bool() { alive.insert(value) }
                     return (fresh: fresh, cached: cached, alive: alive)
                 },
                 describe: { "fresh=\($0.fresh) cached=\($0.cached) alive=\($0.alive.sorted())" },
                 property: { input in
                     let merged = WindowEnumerator.mergeCache(fresh: input.fresh,
                                                              cached: input.cached,
                                                              same: { $0 == $1 },
                                                              alive: { input.alive.contains($0) })
                     let expected = input.fresh
                         + input.cached.filter { input.alive.contains($0) && !input.fresh.contains($0) }
                     return merged.shown == expected && merged.cache == expected
                 })

    // MARK: 5. 提交路径与启动来源（判定已抽成纯函数）

    do {
        var violations: [String] = []
        var reopenedWithUnknownCount = 0
        for isRunning in [false, true] {
            for hasWindow in [false, true] {
                for placeholder in [false, true] {
                    for count in [nil, 0, 1, 3] as [Int?] {
                        let decision = WindowEnumerator.activationDecision(
                            isRunning: isRunning, hasTargetWindow: hasWindow,
                            targetIsPlaceholder: placeholder, windowCount: count)
                        let expected: WindowEnumerator.ActivationDecision =
                            !isRunning ? .launched
                                : hasWindow ? (placeholder ? .switchedSpace : .raised)
                                : (count == 0 ? .reopened : .activated)
                        if decision != expected {
                            violations.append("running=\(isRunning) window=\(hasWindow) "
                                + "placeholder=\(placeholder) count=\(String(describing: count)) → \(decision)")
                        }
                        if decision == .reopened && count == nil { reopenedWithUnknownCount += 1 }
                    }
                }
            }
        }
        suite.check("提交路径：24 种输入组合的判定", violations.isEmpty,
                    violations.prefix(3).joined(separator: "；"))
        suite.check("提交路径：读不到窗口数（nil）永不补 reopen", reopenedWithUnknownCount == 0)
    }

    do {
        let events: [LaunchContext.Origin?] = [nil, .loginItem, .manual]
        let timings: [TimeInterval?] = [nil, -5, 0, 30, 90, 90.5, 600]
        let forces: [LaunchContext.Origin?] = [nil, .loginItem, .manual]
        var wrongForce = 0
        var wrongLogin = 0
        var falseLogin = 0
        var unknownMismatch = 0
        var wrongManual = 0
        for force in forces {
            for event in events {
                for timing in timings {
                    let origin = LaunchContext.resolve(forced: force, appleEvent: event,
                                                       secondsSinceBoot: timing)
                    if let force, origin != force { wrongForce += 1 }
                    guard force == nil else { continue }
                    let shouldBeLogin = event == .loginItem || (timing.map { $0 <= 90 } ?? false)
                    if shouldBeLogin && origin != .loginItem { wrongLogin += 1 }
                    if !shouldBeLogin && origin == .loginItem { falseLogin += 1 }
                    if timing == nil && event == nil && origin != .unknown { unknownMismatch += 1 }
                    if let timing, timing > 90, event == .manual, origin != .manual { wrongManual += 1 }
                }
            }
        }
        suite.check("启动来源：强制覆盖优先", wrongForce == 0)
        suite.check("启动来源：有登录信号（事件或开机 90 秒内）必判登录", wrongLogin == 0)
        suite.check("启动来源：没有登录信号时绝不误判登录（误判 = 每次开机被弹窗）", falseLogin == 0)
        suite.check("启动来源：两信号都缺 → unknown；慢启动 + 事件说手动 → 手动",
                    unknownMismatch == 0 && wrongManual == 0)
    }

    // MARK: 6. 几何：坐标翻转、屏幕归属、分行

    suite.forAll("Quartz→AppKit 翻转：对合 + 尺寸不变", count: 300, seed: 0xF11D_0001,
                 gen: { rng in
                     (rect: NSRect(x: CGFloat(rng.int(-2000...2000)),
                                   y: CGFloat(rng.int(-2000...2000)),
                                   width: CGFloat(rng.int(1...800)),
                                   height: CGFloat(rng.int(1...800))),
                      height: CGFloat(rng.int(600...1600)))
                 },
                 describe: { "\($0.rect) 主屏高 \($0.height)" },
                 property: { input in
                     let flipped = WindowEnumerator.appKitRect(fromQuartz: input.rect,
                                                               primaryHeight: input.height)
                     let back = WindowEnumerator.appKitRect(fromQuartz: flipped,
                                                            primaryHeight: input.height)
                     return flipped.width == input.rect.width
                         && flipped.height == input.rect.height
                         && back == input.rect
                 })

    do {
        let screens = [NSRect(x: 0, y: 0, width: 1000, height: 800),
                       NSRect(x: 1000, y: 0, width: 1200, height: 900),
                       NSRect(x: 2200, y: 0, width: 800, height: 600)]
        var insideWrong = 0
        for (index, screen) in screens.enumerated() {
            for dx in [0.0, 100, 500, screen.width - 10] {
                for dy in [0.0, 100, 400] {
                    let rect = NSRect(x: screen.minX + dx, y: screen.minY + dy, width: 5, height: 5)
                    if WindowEnumerator.screenIndex(for: rect, among: screens) != index { insideWrong += 1 }
                }
            }
        }
        let outside = NSRect(x: 5000, y: -500, width: 10, height: 10)
        let tieScreens = [NSRect(x: 0, y: 0, width: 100, height: 100),
                          NSRect(x: 0, y: 0, width: 100, height: 100)]
        let tie = WindowEnumerator.screenIndex(for: NSRect(x: 10, y: 10, width: 10, height: 10),
                                               among: tieScreens)
        suite.check("屏幕归属：完全落在某块屏内就归它", insideWrong == 0, "\(insideWrong) 例错")
        suite.check("屏幕归属：不在任何屏内 → nil；面积并列取序号小的",
                    WindowEnumerator.screenIndex(for: outside, among: screens) == nil && tie == 0)
    }

    // 分行：两类真实布局各自的方向（这两条正是历史 bug 的现场）。
    suite.forAll("分行：同一行内按 x 从左到右（横屏左右并排）", count: 200, seed: 0xA11F_0001,
                 gen: { rng in
                     var windows: [WindowInfo] = []
                     let count = rng.int(1...6)
                     for index in 0..<count {
                         windows.append(makeWindow("w\(index)", x: CGFloat(index * 200), y: 0))
                     }
                     return rng.shuffled(windows)
                 },
                 describe: { "\($0.count) 个窗口" },
                 property: { windows in
                     let arranged = WindowEnumerator.arrangeInRows(windows)
                     guard arranged.count == windows.count else { return false }
                     guard Set(arranged.map(\.title)) == Set(windows.map(\.title)) else { return false }
                     return zip(arranged, arranged.dropFirst()).allSatisfy {
                         $0.frame.minX < $1.frame.minX
                     }
                 })

    suite.forAll("分行：纵向堆叠时上面的在前（竖屏上下堆叠）", count: 200, seed: 0xA11F_0002,
                 gen: { rng in
                     var windows: [WindowInfo] = []
                     let count = rng.int(1...6)
                     for index in 0..<count {
                         windows.append(makeWindow("w\(index)", x: 0, y: CGFloat(index * 200)))
                     }
                     return rng.shuffled(windows)
                 },
                 describe: { "\($0.count) 个窗口" },
                 property: { windows in
                     let arranged = WindowEnumerator.arrangeInRows(windows)
                     guard Set(arranged.map(\.title)) == Set(windows.map(\.title)) else { return false }
                     return zip(arranged, arranged.dropFirst()).allSatisfy { $0.frame.maxY > $1.frame.maxY }
                 })

    // 占位行要**参与排序**，不是拍在末尾——以前就是排完再 append，桌面序全乱。
    do {
        let desktop1 = makeWindow("d1", x: 0, y: 0, screen: 0, desktop: 1)
        let desktop3 = makeWindow("d3", x: 0, y: 0, screen: 0, desktop: 3)
        let group = SpaceBridge.HiddenGroup(displayIdentifier: "D", spaceID: 2, spaceIndex: 2,
                                            windowCount: 4, screenIndex: 0)
        let placeholder = WindowEnumerator.placeholder(for: group)
        let sorted = WindowEnumerator.sorted([desktop3, placeholder, desktop1])
        suite.check("占位行按桌面序参与排序（不是追加到末尾）",
                    sorted.map(\.title) == ["d1", placeholder.title, "d3"],
                    "实际 \(sorted.map(\.title))")
    }

    // MARK: 汇总

    let elapsed = String(format: "%.2f", Date().timeIntervalSince(started))
    print(String(repeating: "─", count: 56))
    if suite.failed > 0 {
        print("❌ 通过 \(suite.passed) 项，失败 \(suite.failed) 项（\(elapsed) 秒）")
        exit(1)
    }
    print("全部通过：\(suite.passed) 项（\(elapsed) 秒）")
    exit(0)
}

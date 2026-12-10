// 弹窗自动点击 PopupClicker for macOS
// 菜单栏小工具：记住你每次都要点的弹窗按钮，之后它一弹出来就自动帮你点。
// 纯本机运行，不联网，不用 AI。需要「辅助功能」权限。
// MIT License - Copyright (c) 2026 四海 / SIHAI FILM

import Cocoa
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement

let appName = "弹窗自动点击"
let appVersion = "1.0.0"
let hotkeyText = "⌃⌥P"   // Control + Option + P
let repoURL = "https://github.com/Sihai-film/popup-autoclicker"

// MARK: - 规则

struct Rule: Codable {
    var id: String = UUID().uuidString
    var name: String = ""
    var enabled: Bool = true
    var app: String = ""      // 所属程序（App 名或 Bundle ID，多个用 | 隔开；留空 = 任何程序）
    var window: String = ""   // 窗口标题包含（多个用 | 隔开；留空 = 任何窗口）
    var text: String = ""     // 弹窗内容包含（可选）
    var button: String = ""   // 要点的按钮（多个写法用 | 隔开）
    var count: Int = 0

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        app = (try? c.decode(String.self, forKey: .app)) ?? ""
        window = (try? c.decode(String.self, forKey: .window)) ?? ""
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
        button = (try? c.decode(String.self, forKey: .button)) ?? ""
        count = (try? c.decode(Int.self, forKey: .count)) ?? 0
    }
}

struct RuleFile: Codable { var rules: [Rule] }

let dataDir: URL = {
    if let p = ProcessInfo.processInfo.environment["POPUPCLICKER_DIR"], !p.isEmpty {
        return URL(fileURLWithPath: p, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/PopupClicker", isDirectory: true)
}()
let rulesURL = dataDir.appendingPathComponent("rules.json")
let logURL = dataDir.appendingPathComponent("clicks.log")

func exampleRules() -> [Rule] {
    var r = Rule()
    r.name = "示例：Claude for Chrome - Allow this action"
    r.enabled = false
    r.app = "Google Chrome"
    r.window = ""
    r.button = "Allow this action"
    return [r]
}

// MARK: - 文本匹配

func splitWords(_ s: String) -> [String] {
    s.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}
func normalizeName(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
}
func containsAny(_ hay: String, _ needles: String) -> Bool {
    let w = splitWords(needles)
    if w.isEmpty { return true }
    return w.contains { hay.range(of: $0, options: .caseInsensitive) != nil }
}
func nameIs(_ name: String, _ wanted: String) -> Bool {
    let n = normalizeName(name)
    if n.isEmpty { return false }
    return splitWords(wanted).contains { n.compare($0, options: .caseInsensitive) == .orderedSame }
}
func appMatches(_ app: NSRunningApplication, _ wanted: String) -> Bool {
    let w = splitWords(wanted)
    if w.isEmpty { return true }
    let names = [app.localizedName, app.bundleIdentifier, app.executableURL?.lastPathComponent].compactMap { $0 }
    return w.contains { want in names.contains { $0.compare(want, options: .caseInsensitive) == .orderedSame } }
}

// MARK: - 辅助功能（Accessibility）工具

func axAttr(_ el: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, a as CFString, &v) == .success else { return nil }
    return v
}
func axString(_ el: AXUIElement, _ a: String) -> String { (axAttr(el, a) as? String) ?? "" }
func axElem(_ el: AXUIElement, _ a: String) -> AXUIElement? {
    guard let v = axAttr(el, a), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}
func axChildren(_ el: AXUIElement) -> [AXUIElement] { (axAttr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func axRole(_ el: AXUIElement) -> String { axString(el, kAXRoleAttribute) }
func axLabel(_ el: AXUIElement) -> String {
    for a in [kAXTitleAttribute, kAXDescriptionAttribute] {
        let s = axString(el, a).trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty { return s }
    }
    if axRole(el) == kAXStaticTextRole {
        return axString(el, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return ""
}
func axPressable(_ el: AXUIElement) -> Bool {
    var names: CFArray?
    guard AXUIElementCopyActionNames(el, &names) == .success, let arr = names as? [String] else { return false }
    return arr.contains(kAXPressAction)
}
func axFrame(_ el: AXUIElement) -> CGRect? {
    guard let pv = axAttr(el, kAXPositionAttribute), let sv = axAttr(el, kAXSizeAttribute),
          CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    AXValueGetValue(pv as! AXValue, .cgPoint, &p)
    AXValueGetValue(sv as! AXValue, .cgSize, &s)
    return CGRect(origin: p, size: s)
}

struct Node { let el: AXUIElement; let label: String; let role: String }

/// 广度优先把窗口里带名字的元素收集出来（有上限，防止网页太大卡住）
func collectNodes(_ win: AXUIElement, limit: Int = 6000) -> [Node] {
    var out: [Node] = []
    var queue: [AXUIElement] = [win]
    var i = 0, visited = 0
    while i < queue.count && visited < limit {
        let el = queue[i]; i += 1; visited += 1
        let label = axLabel(el)
        if !label.isEmpty { out.append(Node(el: el, label: label, role: axRole(el))) }
        queue.append(contentsOf: axChildren(el))
    }
    return out
}

/// 点一下：优先用辅助功能「按下」；不行就真的移动鼠标去点，点完把鼠标放回原处
func pressElement(_ el: AXUIElement) -> String? {
    var cur: AXUIElement? = el
    for _ in 0..<4 {
        guard let c = cur else { break }
        if axPressable(c), AXUIElementPerformAction(c, kAXPressAction as CFString) == .success { return "直接触发" }
        cur = axElem(c, kAXParentAttribute)
    }
    guard let f = axFrame(el), f.width > 0, f.height > 0 else { return nil }
    let center = CGPoint(x: f.midX, y: f.midY)
    let old = CGEvent(source: nil)?.location ?? center
    let src = CGEventSource(stateID: .hidSystemState)
    CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(30_000)
    CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: center, mouseButton: .left)?.post(tap: .cghidEventTap)
    CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: center, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(40_000)
    CGWarpMouseCursorPosition(old)
    return "模拟鼠标"
}

struct CaptureInfo { var button: String; var window: String; var app: String }

/// 读鼠标正下方的按钮：按钮名 / 窗口标题 / 所属 App
func captureUnderMouse() -> CaptureInfo? {
    guard let loc = CGEvent(source: nil)?.location else { return nil }
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(loc.x), Float(loc.y), &hit) == .success,
          let el = hit else { return nil }
    var pid: pid_t = 0
    AXUIElementGetPid(el, &pid)
    if pid == getpid() { return nil }

    // 指到按钮里的文字时，往上找真正的按钮
    var btn = el
    var cur: AXUIElement? = el
    for _ in 0..<4 {
        guard let c = cur else { break }
        if (axRole(c) == kAXButtonRole || axPressable(c)) && !axLabel(c).isEmpty { btn = c; break }
        cur = axElem(c, kAXParentAttribute)
    }
    var label = axLabel(btn)
    if label.isEmpty { label = axLabel(el) }

    var win = axElem(el, kAXWindowAttribute)
    if win == nil {
        cur = el
        while let c = cur {
            if axRole(c) == kAXWindowRole { win = c; break }
            cur = axElem(c, kAXParentAttribute)
        }
    }
    let title = win.map { axString($0, kAXTitleAttribute) } ?? ""
    let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? ""
    return CaptureInfo(button: normalizeName(label), window: title, app: appName)
}

// MARK: - 自动点击引擎（在后台线程跑，不卡界面）

struct ClickResult { let ruleId: String; let ruleName: String; let button: String; let window: String; let app: String; let how: String }

final class Watcher {
    private let queue = DispatchQueue(label: "popupclicker.watch")
    private var busy = false
    private var clicked = Set<String>()     // 已点过的「规则|窗口」，窗口关掉后会被忘掉
    private var webEnabled = Set<pid_t>()

    func tick(rules: [Rule], onClick: @escaping (ClickResult) -> Void) {
        if busy { return }
        busy = true
        queue.async {
            defer { self.busy = false }
            self.scan(rules: rules, onClick: onClick)
        }
    }

    private func scan(rules: [Rule], onClick: @escaping (ClickResult) -> Void) {
        let active = rules.filter { $0.enabled && !$0.button.isEmpty && (!$0.app.isEmpty || !$0.window.isEmpty) }
        if active.isEmpty { clicked.removeAll(); return }
        var present = Set<String>()
        let me = getpid()
        for app in NSWorkspace.shared.runningApplications where app.processIdentifier != me {
            let forApp = active.filter { r in
                r.app.isEmpty ? app.activationPolicy != .prohibited : appMatches(app, r.app)
            }
            if forApp.isEmpty { continue }
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.5)
            if !webEnabled.contains(pid) {
                // 让 Chrome / Electron 类程序把网页里的按钮也报出来
                AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                webEnabled.insert(pid)
            }
            let wins = (axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement]) ?? []
            for w in wins {
                let wkey = "\(pid)-\(CFHash(w))"
                present.insert(wkey)
                let title = axString(w, kAXTitleAttribute)
                var nodes: [Node]? = nil
                for r in forApp where containsAny(title, r.window) {
                    let ckey = r.id + "|" + wkey
                    if clicked.contains(ckey) { continue }   // 同一个窗口只点一次
                    if nodes == nil { nodes = collectNodes(w) }
                    let ns = nodes!
                    if !r.text.isEmpty && !containsAny(ns.map { $0.label }.joined(separator: " "), r.text) { continue }
                    let hits = ns.filter { nameIs($0.label, r.button) }
                    guard let target = hits.first(where: { $0.role == kAXButtonRole }) ?? hits.first else { continue }
                    let bname = normalizeName(target.label)
                    if let how = pressElement(target.el) {
                        clicked.insert(ckey)
                        onClick(ClickResult(ruleId: r.id, ruleName: r.name, button: bname, window: title,
                                            app: app.localizedName ?? "", how: how))
                        break
                    }
                }
            }
        }
        clicked = clicked.filter { k in
            guard let bar = k.firstIndex(of: "|") else { return false }
            return present.contains(String(k[k.index(after: bar)...]))
        }
    }
}

// MARK: - 全局快捷键（只在「添加规则」时临时注册）

final class HotKeys {
    static var handler: ((UInt32) -> Void)?
    private var refs: [EventHotKeyRef] = []
    private var installed = false

    func register(_ list: [(id: UInt32, key: Int, mods: Int)]) {
        if !installed {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                let id = hk.id
                DispatchQueue.main.async { HotKeys.handler?(id) }
                return noErr
            }, 1, &spec, nil, nil)
            installed = true
        }
        unregisterAll()
        for h in list {
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(UInt32(h.key), UInt32(h.mods), EventHotKeyID(signature: OSType(0x50434C4B), id: h.id),
                                         GetApplicationEventTarget(), 0, &ref)
            if st == noErr, let r = ref { refs.append(r) }
        }
    }
    func unregisterAll() {
        for r in refs { UnregisterEventHotKey(r) }
        refs.removeAll()
    }
}

// MARK: - 「添加规则」时屏幕顶上的提示条

final class CaptureHUD {
    let panel: NSPanel
    let main = NSTextField(labelWithString: "")
    let now = NSTextField(labelWithString: "")

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 92),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let bg = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.16, blue: 0.23, alpha: 0.96).cgColor
        bg.layer?.cornerRadius = 12
        main.stringValue = "把鼠标移到弹窗里【要自动点的按钮】上，然后按 \(hotkeyText)（Control+Option+P）"
        main.font = .boldSystemFont(ofSize: 15); main.textColor = .white
        main.frame = NSRect(x: 18, y: 52, width: 610, height: 24)
        let sub = NSTextField(labelWithString: "按 Esc 取消")
        sub.font = .systemFont(ofSize: 12); sub.textColor = NSColor(calibratedWhite: 0.7, alpha: 1)
        sub.frame = NSRect(x: 18, y: 32, width: 610, height: 18)
        now.font = .systemFont(ofSize: 12); now.textColor = NSColor(calibratedRed: 0.98, green: 0.8, blue: 0.08, alpha: 1)
        now.frame = NSRect(x: 18, y: 10, width: 610, height: 18)
        now.lineBreakMode = .byTruncatingTail
        bg.addSubview(main); bg.addSubview(sub); bg.addSubview(now)
        panel.contentView = bg
    }
    func show() {
        if let s = NSScreen.main {
            let f = s.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.maxY - panel.frame.height - 12))
        }
        now.stringValue = "当前指向："
        panel.orderFrontRegardless()
    }
    func hide() { panel.orderOut(nil) }
}

// MARK: - 主程序

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    var rules: [Rule] = []
    var running = true
    var capturing = false
    let watcher = Watcher()
    let hotkeys = HotKeys()
    let hud = CaptureHUD()
    var watchTimer: Timer?
    var hudTimer: Timer?
    var permissionTimer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        // 只允许运行一份
        if let bid = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bid).count > 1 {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "\(appName) 已经在运行了"
            a.informativeText = "看看屏幕右上角菜单栏里的小鼠标图标，点它就能打开菜单。"
            a.runModal()
            NSApp.terminate(nil)
            return
        }
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        loadRules()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        HotKeys.handler = { [weak self] id in self?.onHotKey(id) }
        log("程序已启动，共 \(rules.count) 条规则")

        watchTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in self?.watchTick() }

        if !AXIsProcessTrusted() {
            askPermission()
        }
        if CommandLine.arguments.contains("--capture") { startCapture() }
    }

    // ---------- 规则读写
    func loadRules() {
        if let d = try? Data(contentsOf: rulesURL) {
            if let f = try? JSONDecoder().decode(RuleFile.self, from: d) { rules = f.rules }
            else { log("规则文件读取失败（格式不对），请检查 \(rulesURL.path)") }
        } else {
            rules = exampleRules()
            saveRules()
        }
    }
    func saveRules() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? enc.encode(RuleFile(rules: rules)) { try? d.write(to: rulesURL, options: .atomic) }
    }
    func log(_ msg: String) {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"
        let line = "\(f.string(from: Date()))  \(msg)\n"
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.data(using: .utf8)!.write(to: logURL)
        }
    }

    // ---------- 自动点击
    func watchTick() {
        guard running, !capturing, AXIsProcessTrusted() else { return }
        watcher.tick(rules: rules) { res in
            DispatchQueue.main.async { self.onClicked(res) }
        }
    }
    func onClicked(_ r: ClickResult) {
        if let i = rules.firstIndex(where: { $0.id == r.ruleId }) { rules[i].count += 1 }
        saveRules()
        log("已自动点击【\(r.button)】  程序 \(r.app)  窗口「\(r.window)」  规则：\(r.ruleName)  方式：\(r.how)")
        updateIcon()
    }

    // ---------- 菜单栏图标和菜单
    func updateIcon() {
        guard let b = statusItem.button else { return }
        let sym = !AXIsProcessTrusted() ? "exclamationmark.triangle" : (running ? "cursorarrow.click.2" : "pause.circle")
        let img = NSImage(systemSymbolName: sym, accessibilityDescription: appName)
        img?.isTemplate = true
        b.image = img
        b.toolTip = running ? "\(appName)（运行中）" : "\(appName)（已暂停）"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let trusted = AXIsProcessTrusted()
        if !trusted {
            menu.addItem(item("⚠️ 还没有「辅助功能」权限，点这里去授权", #selector(openAXSettings)))
            menu.addItem(.separator())
        }
        let total = rules.reduce(0) { $0 + $1.count }
        let state = NSMenuItem(title: running ? "● 正在运行 · 已自动点击 \(total) 次" : "● 已暂停：现在不会自动点任何东西",
                               action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)
        menu.addItem(item(running ? "暂停自动点击" : "开始自动点击", #selector(toggleRunning)))
        menu.addItem(.separator())
        menu.addItem(item("＋ 添加规则（指着按钮按 \(hotkeyText)）", #selector(startCapture)))
        menu.addItem(item("手动添加规则…", #selector(addManual)))

        let header = NSMenuItem(title: rules.isEmpty ? "还没有规则" : "规则（勾 = 启用）", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for (i, r) in rules.enumerated() {
            let it = NSMenuItem(title: "\(r.name)  —  已点 \(r.count) 次", action: nil, keyEquivalent: "")
            it.state = r.enabled ? .on : .off
            let sub = NSMenu()
            let t = item(r.enabled ? "停用这条规则" : "启用这条规则", #selector(toggleRule(_:))); t.tag = i; sub.addItem(t)
            let e = item("修改…", #selector(editRule(_:))); e.tag = i; sub.addItem(e)
            let d = item("删除…", #selector(deleteRule(_:))); d.tag = i; sub.addItem(d)
            sub.addItem(.separator())
            let info = NSMenuItem(title: "程序：\(r.app.isEmpty ? "（不限）" : r.app)   窗口：\(r.window.isEmpty ? "（不限）" : r.window)   按钮：\(r.button)",
                                  action: nil, keyEquivalent: "")
            info.isEnabled = false
            sub.addItem(info)
            it.submenu = sub
            menu.addItem(it)
        }
        menu.addItem(.separator())
        menu.addItem(item("打开点击记录", #selector(openLog)))
        menu.addItem(item("打开规则文件夹", #selector(openDataDir)))
        let login = item("开机自动运行", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        if trusted { menu.addItem(item("辅助功能权限设置…", #selector(openAXSettings))) }
        menu.addItem(item("项目主页 / 使用说明", #selector(openHome)))
        menu.addItem(.separator())
        menu.addItem(item("退出（彻底关闭）", #selector(quit)))
    }

    func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        it.target = self
        return it
    }

    @objc func toggleRunning() {
        running.toggle()
        log(running ? "已开始自动点击" : "已暂停")
        updateIcon()
    }
    @objc func toggleRule(_ s: NSMenuItem) {
        guard rules.indices.contains(s.tag) else { return }
        rules[s.tag].enabled.toggle(); saveRules()
        log("\(rules[s.tag].enabled ? "启用" : "停用")了规则：\(rules[s.tag].name)")
    }
    @objc func editRule(_ s: NSMenuItem) {
        guard rules.indices.contains(s.tag) else { return }
        if let r = ruleDialog(rules[s.tag], title: "修改规则") {
            rules[s.tag] = r; saveRules(); log("修改了规则：\(r.name)")
        }
    }
    @objc func deleteRule(_ s: NSMenuItem) {
        guard rules.indices.contains(s.tag) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "确定删除规则「\(rules[s.tag].name)」吗？"
        a.addButton(withTitle: "删除"); a.addButton(withTitle: "取消")
        if a.runModal() == .alertFirstButtonReturn {
            let name = rules[s.tag].name
            rules.remove(at: s.tag); saveRules(); log("删除了规则：\(name)")
        }
    }
    @objc func addManual() {
        if let r = ruleDialog(Rule(), title: "手动添加规则") {
            rules.append(r); saveRules(); log("添加了规则：\(r.name)")
        }
    }
    @objc func openLog() {
        if !FileManager.default.fileExists(atPath: logURL.path) { log("（还没有记录）") }
        NSWorkspace.shared.open(logURL)
    }
    @objc func openDataDir() { NSWorkspace.shared.open(dataDir) }
    @objc func openHome() { if let u = URL(string: repoURL) { NSWorkspace.shared.open(u) } }
    @objc func openAXSettings() {
        askPermission()
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(u)
        }
    }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister(); log("已取消开机自动运行")
            } else {
                try SMAppService.mainApp.register(); log("已设置开机自动运行")
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "设置开机自动运行失败"
            a.informativeText = "请先把「\(appName)」拖进「应用程序」文件夹再试。\n也可以手动加：系统设置 → 通用 → 登录项 → 点 + 选它。\n\n(\(error.localizedDescription))"
            a.runModal()
        }
    }
    @objc func quit() { log("程序已退出"); NSApp.terminate(nil) }

    func askPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        updateIcon()
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            if AXIsProcessTrusted() { t.invalidate(); self?.updateIcon(); self?.log("已获得辅助功能权限") }
        }
    }

    // ---------- 添加规则：指着按钮按快捷键
    @objc func startCapture() {
        guard AXIsProcessTrusted() else { openAXSettings(); return }
        capturing = true
        hud.show()
        hotkeys.register([(1, kVK_ANSI_P, controlKey | optionKey), (2, kVK_Escape, 0)])
        hudTimer?.invalidate()
        hudTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if let i = captureUnderMouse() {
                self.hud.now.stringValue = "当前指向：按钮【\(i.button)】  窗口「\(i.window)」  程序 \(i.app)"
            }
        }
    }
    func stopCapture() {
        hudTimer?.invalidate(); hudTimer = nil
        hotkeys.unregisterAll()
        hud.hide()
        capturing = false
    }
    func onHotKey(_ id: UInt32) {
        guard capturing else { return }
        if id == 2 { stopCapture(); return }
        guard let info = captureUnderMouse(), !info.button.isEmpty else {
            hud.now.stringValue = "这个位置没认出按钮上的字，换个位置再按 \(hotkeyText) 试试"
            return
        }
        stopCapture()
        var proto = Rule()
        proto.name = info.app.isEmpty ? info.button : "\(info.app) - \(info.button)"
        proto.app = info.app
        proto.window = info.window
        proto.button = info.button
        if let r = ruleDialog(proto, title: "确认新规则（一般直接点「保存」就行）") {
            rules.append(r); saveRules(); log("添加了规则：\(r.name)")
        }
    }

    // ---------- 规则编辑框
    func ruleDialog(_ r: Rule, title: String) -> Rule? {
        NSApp.activate(ignoringOtherApps: true)
        let fields: [(String, String, String)] = [
            ("规则名称", r.name, "随便起个名字，方便你自己认"),
            ("所属程序", r.app, "比如 Google Chrome、微信。留空 = 任何程序的这种弹窗都点"),
            ("窗口标题包含", r.window, "窗口标题里的字，多个写法用 | 隔开。标题老变或是空的，就留空"),
            ("弹窗内容包含", r.text, "（可选）弹窗里有这些字才点，用来区分同名按钮"),
            ("要点的按钮", r.button, "按钮上的字，比如 好、允许。多个写法用 | 隔开，如 允许|Allow"),
        ]
        let w: CGFloat = 470, rowH: CGFloat = 58
        let view = NSView(frame: NSRect(x: 0, y: 0, width: w, height: rowH * CGFloat(fields.count) + 30))
        var boxes: [NSTextField] = []
        for (i, f) in fields.enumerated() {
            let y = view.frame.height - rowH * CGFloat(i + 1)
            let lb = NSTextField(labelWithString: f.0)
            lb.font = .boldSystemFont(ofSize: 12)
            lb.frame = NSRect(x: 0, y: y + 30, width: 110, height: 18)
            let tb = NSTextField(string: f.1)
            tb.frame = NSRect(x: 112, y: y + 28, width: w - 112, height: 22)
            let hint = NSTextField(labelWithString: f.2)
            hint.font = .systemFont(ofSize: 11); hint.textColor = .secondaryLabelColor
            hint.frame = NSRect(x: 112, y: y + 10, width: w - 112, height: 16)
            view.addSubview(lb); view.addSubview(tb); view.addSubview(hint)
            boxes.append(tb)
        }
        let chk = NSButton(checkboxWithTitle: "启用这条规则", target: nil, action: nil)
        chk.state = r.enabled ? .on : .off
        chk.frame = NSRect(x: 112, y: 2, width: 200, height: 20)
        view.addSubview(chk)

        while true {
            let a = NSAlert()
            a.messageText = title
            a.informativeText = "只给你信任的弹窗设自动点击。付款、删除、系统安全提示这类，别设。"
            a.accessoryView = view
            a.addButton(withTitle: "保存"); a.addButton(withTitle: "取消")
            a.window.initialFirstResponder = boxes[0]
            guard a.runModal() == .alertFirstButtonReturn else { return nil }
            let v = boxes.map { $0.stringValue.trimmingCharacters(in: .whitespaces) }
            if v[4].isEmpty { warn("「要点的按钮」不能空着。"); continue }
            if v[1].isEmpty && v[2].isEmpty { warn("「所属程序」和「窗口标题包含」至少要填一个，不然会到处乱点。"); continue }
            var out = r
            out.name = v[0].isEmpty ? v[4] : v[0]
            out.app = v[1]; out.window = v[2]; out.text = v[3]; out.button = v[4]
            out.enabled = chk.state == .on
            return out
        }
    }
    func warn(_ s: String) {
        let a = NSAlert(); a.messageText = s; a.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

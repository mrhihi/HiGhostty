// ui <pid> wins | dump | front | press <角色> <文字> | key <按鍵或 keycode> [c s t a]
// 按鈕走 Accessibility，按鍵用 postToPid，都只會送到指定的行程。
import Cocoa

let args = CommandLine.arguments
guard args.count > 2, let pid = pid_t(args[1]) else { print("用法：ui <pid> <指令>"); exit(2) }
let app = AXUIElementCreateApplication(pid)

func attribute(_ e: AXUIElement, _ key: String) -> AnyObject? {
    var value: AnyObject?
    AXUIElementCopyAttributeValue(e, key as CFString, &value)
    return value
}
func text(_ e: AXUIElement, _ key: String) -> String { attribute(e, key) as? String ?? "" }
func label(_ e: AXUIElement) -> String {
    ["AXTitle", "AXDescription", "AXValue"].map { text(e, $0) }.filter { !$0.isEmpty }.joined(separator: "|")
}
/// 走訪到 visit 回傳 true 為止。
@discardableResult
func walk(_ e: AXUIElement, _ depth: Int = 0, _ visit: (AXUIElement, Int) -> Bool) -> Bool {
    if visit(e, depth) { return true }
    guard depth < 40 else { return false }
    return (attribute(e, "AXChildren") as? [AXUIElement] ?? []).contains { walk($0, depth + 1, visit) }
}

let keys: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "c": 8, "v": 9, "b": 11, "w": 13, "o": 31, "p": 35, "l": 37, "t": 17,
    "1": 18, "2": 19, "3": 20, "4": 21, "enter": 36, "tab": 48, "space": 49, "esc": 53,
    "left": 123, "right": 124, "down": 125, "up": 126,
]

switch args[2] {
case "wins": // 編號 圖層 是否顯示 寬x高 標題；確認對話框在圖層 8
    for w in CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? [] where w["kCGWindowOwnerPID"] as? Int32 == pid {
        let b = w["kCGWindowBounds"] as? [String: Double] ?? [:]
        print(w["kCGWindowNumber"] ?? 0, w["kCGWindowLayer"] ?? 0, w["kCGWindowIsOnscreen"] ?? 0,
              "\(Int(b["Width"] ?? 0))x\(Int(b["Height"] ?? 0))", w["kCGWindowName"] ?? "")
    }
case "dump":
    walk(app) { e, depth in
        let role = text(e, "AXRole"), l = label(e)
        if !role.hasPrefix("AXMenu"), !l.isEmpty { print(String(repeating: " ", count: depth) + role, l.prefix(120)) }
        return false
    }
case "press" where args.count > 4:
    var status = AXError.failure
    let found = walk(app) { e, _ in
        guard text(e, "AXRole") == args[3], label(e).contains(args[4]) else { return false }
        status = AXUIElementPerformAction(e, "AXPress" as CFString)
        return true
    }
    print(found ? "press \(args[4]): \(status == .success ? "ok" : "error \(status.rawValue)")" : "找不到 \(args[3]) \(args[4])")
    exit(found && status == .success ? 0 : 1)
case "key" where args.count > 3:
    guard let code = keys[args[3]] ?? CGKeyCode(args[3]) else { print("不認得的按鍵 \(args[3])"); exit(2) }
    var flags: CGEventFlags = []
    for c in args.count > 4 ? args[4] : "" {
        switch c {
        case "c": flags.insert(.maskCommand)
        case "s": flags.insert(.maskShift)
        case "t": flags.insert(.maskControl)
        case "a": flags.insert(.maskAlternate)
        default: print("修飾鍵只有 c（⌘）s（⇧）t（⌃）a（⌥）"); exit(2)
        }
    }
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { exit(1) }
        event.flags = flags
        event.postToPid(pid)
        usleep(30_000)
    }
case "front":
    NSRunningApplication(processIdentifier: pid)?.activate(options: [])
    usleep(400_000)
    exit(NSWorkspace.shared.frontmostApplication?.processIdentifier == pid ? 0 : 1)
default:
    print("wins | dump | front | press <角色> <文字> | key <按鍵> [c s t a]"); exit(2)
}

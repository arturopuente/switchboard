// switchboard-menubar: Switchboard's sessions in the macOS menu bar.
//
// Emacs builds this with swiftc and runs it as a subprocess. It reads one
// JSON snapshot per line on stdin, and writes what you click on stdout.
// For the README's screenshots it also reads "menu", which opens the menu
// as a click would, and "frame", which writes on stderr where the icon is
// on screen, as X Y WIDTH HEIGHT from the top left. On stdout:
//   open ID    show session ID
//   list       show the session list
//   next       go to the next session that needs you
//   clear      clear Switchboard's notifications
//   off        turn the menu bar icon off
// When Emacs goes away stdin closes, and this exits with it.

import AppKit

struct Counts: Decodable {
    let waiting: Int
    let error: Int
    let working: Int
    let unread: Int
    let todo: Int?        // work gone wrong: failed checks, changes asked, conflicts
}

struct Session: Decodable {
    let id: String
    let title: String
    let project: String
    let group: String?    // the list's group it's in, as the list is grouped
    let key: String       // the color: working, waiting, error, ready, unread, ...
    let label: String     // the status as the list shows it
    let detail: String
    let since: Double
    let depth: Int
}

struct Snapshot: Decodable {
    let counts: Counts
    let sessions: [Session]
}

// The list's colors (switchboard.el's faces), for a light and a dark
// background. In the menu they follow its appearance as it's drawn.
func statusColor(_ key: String) -> NSColor {
    NSColor(name: nil) { appearance in
        statusColor(key, dark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }
}

func statusColor(_ key: String, dark isDark: Bool) -> NSColor {
    let pairs: [String: (UInt32, UInt32)] = [
        "working": (0x0031a9, 0x2fafff), "agents": (0x0031a9, 0x2fafff),
        "waiting": (0x721045, 0xfeacd0), "error": (0xa60000, 0xff5f59),
        "stopped": (0x6f5500, 0xd0bc00), "ready": (0x006800, 0x44bc44),
        "unread": (0x006800, 0x44bc44), "merged": (0x7340c4, 0xb69cf7),
        "failing": (0xa60000, 0xff5f59), "conflicts": (0xa60000, 0xff5f59),
        "changes": (0x721045, 0xfeacd0), "approved": (0x006800, 0x44bc44),
        "review": (0xa14800, 0xf0a35e), "committed": (0xa14800, 0xf0a35e),
        "pending": (0x42617f, 0x9fbbd6), "open": (0x42617f, 0x9fbbd6),
    ]
    guard let (light, dark) = pairs[key] else {
        return isDark ? NSColor(white: 1, alpha: 0.5) : NSColor(white: 0, alpha: 0.4)
    }
    func rgb(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
    return rgb(isDark ? dark : light)
}

// A filled circle.
func dot(_ color: NSColor, size: CGFloat = 8) -> NSImage {
    NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
        color.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
        return true
    }
}

func attachment(_ image: NSImage, font: NSFont) -> NSAttributedString {
    let a = NSTextAttachment()
    a.image = image
    // Center it on the text's x-height.
    a.bounds = NSRect(x: 0, y: (font.capHeight - image.size.height) / 2,
                      width: image.size.width, height: image.size.height)
    return NSAttributedString(attachment: a)
}

func duration(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    return "\(s / 3600)h"
}

// The penguin, drawn in an 18-point box with y going down: a filled
// silhouette with its belly, eyes and beak cut out, and the belly lit in
// BELLY if given.
func penguin(_ color: NSColor, belly: NSColor?) -> NSImage {
    NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
        guard let ctx = NSGraphicsContext.current else { return false }
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 5, y: 1.4, width: 8, height: 8)).fill()       // head
        NSBezierPath(ovalIn: NSRect(x: 3.8, y: 5, width: 10.4, height: 12)).fill()   // body
        for (x0, s) in [(13.6, 1.0), (4.4, -1.0)] {                                 // flippers
            let f = NSBezierPath()
            f.move(to: NSPoint(x: x0, y: 8.8))
            f.curve(to: NSPoint(x: x0 + 1.4 * s, y: 14.2),
                    controlPoint1: NSPoint(x: x0 + 1.4 * s, y: 10.2),
                    controlPoint2: NSPoint(x: x0 + 1.8 * s, y: 12.6))
            f.curve(to: NSPoint(x: x0 - 0.8 * s, y: 10.2),
                    controlPoint1: NSPoint(x: x0 + 0.4 * s, y: 13.5),
                    controlPoint2: NSPoint(x: x0 - 0.5 * s, y: 11.8))
            f.close()
            f.fill()
        }
        NSBezierPath(ovalIn: NSRect(x: 5.4, y: 16.2, width: 3.2, height: 1.6)).fill()  // feet
        NSBezierPath(ovalIn: NSRect(x: 9.4, y: 16.2, width: 3.2, height: 1.6)).fill()
        ctx.compositingOperation = .destinationOut
        NSBezierPath(ovalIn: NSRect(x: 5.6, y: 7.3, width: 6.8, height: 8.6)).fill()   // belly
        NSBezierPath(ovalIn: NSRect(x: 6.75, y: 4.05, width: 1.7, height: 1.7)).fill() // eyes
        NSBezierPath(ovalIn: NSRect(x: 9.55, y: 4.05, width: 1.7, height: 1.7)).fill()
        let beak = NSBezierPath()
        beak.move(to: NSPoint(x: 7.9, y: 6.1))
        beak.line(to: NSPoint(x: 10.1, y: 6.1))
        beak.line(to: NSPoint(x: 9, y: 7.6))
        beak.close()
        beak.fill()
        ctx.compositingOperation = .sourceOver
        if let belly {
            belly.setFill()
            NSBezierPath(ovalIn: NSRect(x: 6.4, y: 8.1, width: 5.2, height: 7)).fill()
        }
        return true
    }
}

// ICON, then TEXT if any, on a rounded BACKGROUND if any.
func badge(_ icon: NSImage, text: String?, textColor: NSColor, background: NSColor?) -> NSImage {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
        .foregroundColor: textColor,
    ]
    let label = text.map { NSAttributedString(string: $0, attributes: attrs) }
    let textSize = label?.size() ?? .zero
    let pad: CGFloat = background == nil ? 0 : 4
    let width = pad + 18 + (label == nil ? 0 : 2 + ceil(textSize.width) + pad / 2) + pad
    let height: CGFloat = 20
    return NSImage(size: NSSize(width: width, height: height), flipped: true) { rect in
        if let background {
            background.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
        }
        icon.draw(in: NSRect(x: pad, y: 1, width: 18, height: 18), from: .zero,
                  operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        label?.draw(at: NSPoint(x: pad + 20, y: (height - textSize.height) / 2))
        return true
    }
}

func send(_ line: String) {
    FileHandle.standardOutput.write((line + "\n").data(using: .utf8)!)
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var snapshot: Snapshot?
    var pending = Data()
    var appearanceWatch: NSKeyValueObservation?
    var drawn: String?   // what the button shows now, to skip redrawing the same

    func applicationDidFinishLaunching(_ note: Notification) {
        menu.delegate = self
        item.menu = menu
        // The menu bar is dark or light by the wallpaper behind it, not by
        // the system setting: redraw when it changes.
        appearanceWatch = item.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.drawButton() }
        }
        drawButton()
        readStdin()
    }

    func readStdin() {
        FileHandle.standardInput.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async {
                guard let self else { return }
                if data.isEmpty { exit(0) }   // Emacs is gone
                self.pending.append(data)
                while let nl = self.pending.firstIndex(of: 0x0a) {
                    let line = self.pending[self.pending.startIndex..<nl]
                    self.pending = self.pending[(nl + 1)...]
                    if let s = try? JSONDecoder().decode(Snapshot.self, from: line) {
                        self.update(s)
                    } else {
                        self.command(String(decoding: line, as: UTF8.self))
                    }
                }
            }
        }
    }

    func command(_ line: String) {
        switch line {
        case "menu":
            // After this read: the menu blocks until it closes.
            DispatchQueue.main.async { self.item.button?.performClick(nil) }
        case "frame":
            // The icon as drawn, centered in its slot, and a little around it.
            guard let f = item.button?.window?.frame, let image = item.button?.image,
                  let screen = NSScreen.screens.first?.frame else { return }
            let w = image.size.width + 8
            let x = f.minX + (f.width - w) / 2
            let line = "\(Int(x)) \(Int(max(0, screen.maxY - f.maxY))) \(Int(w)) \(Int(min(f.height, 30)))\n"
            FileHandle.standardError.write(line.data(using: .utf8)!)
        default:
            break
        }
    }

    func update(_ s: Snapshot) {
        snapshot = s
        drawButton()
    }

    // The penguin, with its belly lit in the worst status color. When a
    // session needs you, the whole item turns red. Idle, it's a template
    // image that macOS tints like the other icons. Colors are picked for
    // the menu bar's appearance here: the app's own can differ from it.
    func drawButton() {
        guard let button = item.button else { return }
        let c = snapshot?.counts ?? Counts(waiting: 0, error: 0, working: 0, unread: 0, todo: 0)
        let todo = c.todo ?? 0
        let isDark = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let fg = isDark ? NSColor.white : NSColor.black
        let need = c.waiting + c.error
        // Setting the image lays the item out again, and that fires the
        // appearance observer even when nothing changed: redrawing every
        // time would loop forever.
        let state = "\(c.waiting) \(c.error) \(todo) \(c.working) \(c.unread) \(isDark)"
        if state == drawn { return }
        drawn = state
        var said = [(c.waiting, "need you"), (c.error, "errored"), (todo, "to fix"),
                    (c.working, "working"), (c.unread, "finished")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        if said.isEmpty { said = ["nothing going on"] }
        button.toolTip = "Switchboard: " + said.joined(separator: ", ")
        button.setAccessibilityLabel(button.toolTip)
        button.attributedTitle = NSAttributedString()
        button.imagePosition = .imageOnly

        if c.waiting > 0 {
            button.image = badge(penguin(.white, belly: nil), text: "\(need)", textColor: .white,
                                 background: .systemRed)
            return
        }
        let worst = c.error > 0 ? "error" : todo > 0 ? "failing"
            : c.working > 0 ? "working" : c.unread > 0 ? "unread" : nil
        guard let worst else {
            let idle = penguin(.black, belly: nil)
            idle.isTemplate = true
            button.image = idle
            return
        }
        let color = statusColor(worst, dark: isDark)
        button.image = badge(penguin(fg, belly: color), text: need > 0 ? "\(need)" : nil,
                             textColor: color, background: nil)
    }

    // The menu is rebuilt each time it opens, so the ages are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let now = Date().timeIntervalSince1970
        let font = NSFont.menuFont(ofSize: 0)
        let small = NSFont.systemFont(ofSize: font.pointSize - 2, weight: .semibold)
        let para = NSMutableParagraphStyle()
        para.tabStops = [NSTextTab(textAlignment: .right, location: 460)]
        para.lineBreakMode = .byTruncatingMiddle

        var group: String?
        for s in snapshot?.sessions ?? [] {
            let title = s.group ?? s.project
            if s.depth == 0 && title != group {
                if group != nil { menu.addItem(.separator()) }
                group = title
                menu.addItem(header(title))
            }
            let line = NSMutableAttributedString()
            line.append(attachment(dot(statusColor(s.key)), font: font))
            let faded = ["exited", "paused"].contains(s.key)
            line.append(NSAttributedString(string: "  " + s.title, attributes: [
                .font: font, .foregroundColor: faded ? NSColor.secondaryLabelColor : NSColor.labelColor,
            ]))
            if !s.detail.isEmpty {
                let detail = s.detail.count > 40 ? String(s.detail.prefix(39)) + "…" : s.detail
                line.append(NSAttributedString(string: "  " + detail, attributes: [
                    .font: font, .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            }
            let status = faded ? s.label : "\(s.label)  \(duration(now - s.since))"
            line.append(NSAttributedString(string: "\t" + status, attributes: [
                .font: small, .foregroundColor: statusColor(s.key),
            ]))
            line.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: line.length))
            let mi = NSMenuItem(title: s.title, action: #selector(openSession(_:)), keyEquivalent: "")
            mi.attributedTitle = line
            mi.representedObject = s.id
            mi.indentationLevel = s.depth
            mi.target = self
            menu.addItem(mi)
        }
        if snapshot?.sessions.isEmpty ?? true {
            let mi = NSMenuItem(title: "No sessions", action: nil, keyEquivalent: "")
            mi.isEnabled = false
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        menu.addItem(action("Open Switchboard", "list", key: "o"))
        menu.addItem(action("Next Session That Needs You", "next", key: "n"))
        menu.addItem(action("Clear Notifications", "clear", key: ""))
        menu.addItem(.separator())
        menu.addItem(action("Turn Off Menu Bar Icon", "off", key: ""))
    }

    func header(_ title: String) -> NSMenuItem {
        if #available(macOS 14, *) { return NSMenuItem.sectionHeader(title: title) }
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        mi.isEnabled = false
        return mi
    }

    func action(_ title: String, _ command: String, key: String) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: #selector(runCommand(_:)), keyEquivalent: key)
        mi.representedObject = command
        mi.target = self
        return mi
    }

    // Bring Emacs, our parent, to the front for anything that shows a session.
    func activateEmacs() {
        NSRunningApplication(processIdentifier: getppid())?.activate(options: [.activateAllWindows])
    }

    @objc func openSession(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        activateEmacs()
        send("open \(id)")
    }

    @objc func runCommand(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? String else { return }
        if command == "list" || command == "next" { activateEmacs() }
        if command == "off" && !confirmTurnOff() { return }
        send(command)
    }

    func confirmTurnOff() -> Bool {
        // A background app's alert would open behind other windows.
        if #available(macOS 14, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        let alert = NSAlert()
        alert.messageText = "Turn off Switchboard's menu bar icon?"
        alert.informativeText = "M-x switchboard-menubar-mode turns it back on."
        alert.addButton(withTitle: "Turn Off").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()

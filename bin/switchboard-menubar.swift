// switchboard-menubar: Switchboard's sessions in the macOS menu bar.
//
// Emacs builds this with swiftc and runs it as a subprocess. It reads one
// JSON snapshot per line on stdin and writes what you click on stdout:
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
}

struct Session: Decodable {
    let id: String
    let title: String
    let project: String
    let key: String       // the color: working, waiting, error, ready, unread, ...
    let label: String     // the status as the list shows it
    let detail: String
    let since: Double
    let depth: Int
}

struct Snapshot: Decodable {
    let counts: Counts
    let pulse: Bool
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

func send(_ line: String) {
    FileHandle.standardOutput.write((line + "\n").data(using: .utf8)!)
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var snapshot: Snapshot?
    var pulseTimer: Timer?
    var dim = false
    var pending = Data()
    var appearanceWatch: NSKeyValueObservation?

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
                    }
                }
            }
        }
    }

    func update(_ s: Snapshot) {
        snapshot = s
        if s.pulse && pulseTimer == nil {
            pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.dim.toggle()
                self.drawButton()
            }
        } else if !s.pulse {
            pulseTimer?.invalidate()
            pulseTimer = nil
            dim = false
        }
        drawButton()
    }

    // A dot and a count for each status that has any, in the order that
    // matters; a single dot when nothing does. Colors are picked for the
    // menu bar's appearance here: the app's own can differ from it.
    func drawButton() {
        guard let button = item.button else { return }
        let font = NSFont.menuBarFont(ofSize: 0)
        var parts: [(String, Int)] = []
        if let c = snapshot?.counts {
            parts = [("waiting", c.waiting), ("error", c.error), ("working", c.working),
                     ("unread", c.unread)].filter { $0.1 > 0 }
        }
        button.toolTip = parts.isEmpty ? "Switchboard: nothing going on" : "Switchboard"
        if parts.isEmpty {
            // A template image: macOS tints it to suit the menu bar.
            let idle = dot(.black)
            idle.isTemplate = true
            button.attributedTitle = NSAttributedString()
            button.image = idle
            button.imagePosition = .imageOnly
            return
        }
        button.image = nil
        let isDark = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let title = NSMutableAttributedString()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .medium),
            .foregroundColor: isDark ? NSColor(white: 1, alpha: 0.9) : NSColor(white: 0, alpha: 0.85),
        ]
        for (i, (key, n)) in parts.enumerated() {
            if i > 0 { title.append(NSAttributedString(string: "  ", attributes: attrs)) }
            var color = statusColor(key, dark: isDark)
            if key == "waiting" && dim { color = color.withAlphaComponent(0.3) }
            title.append(attachment(dot(color), font: font))
            title.append(NSAttributedString(string: " \(n)", attributes: attrs))
        }
        button.attributedTitle = title
    }

    // The menu is rebuilt each time it opens, so the ages are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let now = Date().timeIntervalSince1970
        let font = NSFont.menuFont(ofSize: 0)
        let small = NSFont.systemFont(ofSize: font.pointSize - 2, weight: .semibold)
        let para = NSMutableParagraphStyle()
        para.tabStops = [NSTextTab(textAlignment: .right, location: 380)]
        para.lineBreakMode = .byTruncatingMiddle

        var project: String?
        for s in snapshot?.sessions ?? [] {
            if s.depth == 0 && s.project != project {
                if project != nil { menu.addItem(.separator()) }
                project = s.project
                menu.addItem(header(s.project))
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
        send(command)
    }
}

signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()

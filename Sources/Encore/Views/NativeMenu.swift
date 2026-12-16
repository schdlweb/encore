import AppKit
import SwiftUI

/// A real AppKit menu, built at the moment it's clicked and shown at the pointer.
///
/// The player's menus used SwiftUI's Menu, which SwiftUI may rebuild while it's open
/// whenever the player redraws (it does several times a second). How well that's
/// contained differs between macOS versions, so on some Macs the menus flickered, lost
/// their highlight or closed submenus. An NSMenu built on click is never touched again
/// until it closes, on every macOS version.
enum MenuEntry {
    /// `warning`: shown with a red warning icon (a source that didn't work).
    case item(String, checked: Bool = false, enabled: Bool = true, warning: Bool = false, action: () -> Void)
    case submenu(String, [MenuEntry])
    case header(String)
    case separator
}

@MainActor
enum NativeMenu {
    private final class Action: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func runAction() { run() }
    }

    /// `window`: show it at that window's middle instead of at the pointer (test runs).
    static func show(_ entries: [MenuEntry], in window: NSWindow? = nil) {
        var actions: [Action] = []
        let menu = build(entries, actions: &actions)
        // AppKit lays a submenu out the first time the pointer reaches it, which made moving
        // between Speed and Source lag at first. Lay them all out now, before showing.
        func prepare(_ m: NSMenu) {
            m.update()
            _ = m.size
            for item in m.items { if let sub = item.submenu { prepare(sub) } }
        }
        prepare(menu)
        // popUp blocks until the menu closes, so `actions` (the item targets) stay alive.
        if let view = window?.contentView {
            menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.midX, y: view.bounds.midY + 200), in: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
        _ = actions
    }

    /// The menu as text, for checking its contents in tests.
    static func describe(_ entries: [MenuEntry]) -> String {
        var actions: [Action] = []
        func walk(_ m: NSMenu, _ depth: Int) -> [String] {
            m.items.flatMap { i -> [String] in
                let line = String(repeating: "  ", count: depth) + (i.isSeparatorItem ? "—" : (i.state == .on ? "✓ " : "") + (i.image != nil ? "⚠ " : "") + i.title)
                return [line] + (i.submenu.map { walk($0, depth + 1) } ?? [])
            }
        }
        return walk(build(entries, actions: &actions), 0).joined(separator: "\n")
    }

    /// A red warning triangle drawn into a plain (not template) image: a menu draws a
    /// template symbol in its text color, which would lose the red.
    static let warningIcon: NSImage? = {
        guard let symbol = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Didn't work")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold)) else { return nil }
        let image = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            NSColor.systemRed.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Didn't work"
        return image
    }()

    private static func build(_ entries: [MenuEntry], actions: inout [Action]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            switch entry {
            case .item(let title, let checked, let enabled, let warning, let run):
                let action = Action(run)
                actions.append(action)
                let item = NSMenuItem(title: title, action: #selector(Action.runAction), keyEquivalent: "")
                item.target = action
                item.state = checked ? NSControl.StateValue.on : NSControl.StateValue.off
                item.isEnabled = enabled
                if warning {
                    item.image = warningIcon
                    // Red as well, so it shows even where a menu leaves images out.
                    item.attributedTitle = NSAttributedString(string: title, attributes: [
                        .foregroundColor: NSColor.systemRed, .font: NSFont.menuFont(ofSize: 0)])
                }
                menu.addItem(item)
            case .submenu(let title, let children):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.submenu = build(children, actions: &actions)
                menu.addItem(item)
            case .header(let title):
                menu.addItem(NSMenuItem.sectionHeader(title: title))
            case .separator:
                menu.addItem(.separator())
            }
        }
        return menu
    }
}

/// The player's icon buttons that open a native menu.
struct NativeMenuButton: View {
    let icon: String
    let help: String
    let entries: () -> [MenuEntry]

    var body: some View {
        Button { NativeMenu.show(entries()) } label: {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .frame(minWidth: 22, minHeight: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

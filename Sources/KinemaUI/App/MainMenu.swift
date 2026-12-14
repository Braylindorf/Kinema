// OWNER: App workstream (W7). The menu bar. Every item has no target, so it travels the responder chain:
// a focused text field takes Cut, Copy, Paste, Select All and Undo; the timeline panel (W8) takes the
// `TimelineCommands` it implements; everything else reaches `WorkspaceActions` at the end of the window's
// chain, which validates it and says why when it can't run.
//
// Shortcuts follow Premiere Pro's Mac defaults where they don't fight macOS. A shifted letter is written
// as the capital letter with no shift in the mask: AppKit matches "D" against ⇧D.
import AppKit
import KinemaCore

@MainActor
public enum MainMenu {
    public static func build() -> NSMenu {
        let main = NSMenu()
        main.addItem(submenu(appMenu()))
        main.addItem(submenu(fileMenu()))
        main.addItem(submenu(editMenu()))
        main.addItem(submenu(clipMenu()))
        main.addItem(submenu(sequenceMenu()))
        main.addItem(submenu(markersMenu()))
        main.addItem(submenu(graphicsMenu()))
        main.addItem(submenu(viewMenu()))
        // ⌘M is Export Media here (Premiere's shortcut), so the menu isn't registered as `NSApp.windowsMenu`
        // and Minimize uses its own action: AppKit gives `performMiniaturize:` items ⌘M by itself.
        main.addItem(submenu(windowMenu()))
        let help = helpMenu()
        main.addItem(submenu(help))
        NSApp?.helpMenu = help
        return main
    }

    static func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// A responder-chain item. `key` "" = no shortcut; `mods` defaults to ⌘ when there's a key.
    static func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags? = nil,
                     tag: Int = 0, represented: Any? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : (mods ?? [.command])
        item.tag = tag
        item.representedObject = represented
        return item
    }

    /// A single-key shortcut (no modifiers), as Premiere uses for I, O, M, J, K, L and the tools.
    static func plain(_ title: String, _ action: Selector, _ key: String, tag: Int = 0, represented: Any? = nil) -> NSMenuItem {
        item(title, action, key, [], tag: tag, represented: represented)
    }

    static func key(_ scalar: Int) -> String { String(Character(UnicodeScalar(UInt32(scalar))!)) }
    static let left = key(NSLeftArrowFunctionKey)
    static let right = key(NSRightArrowFunctionKey)
    static let up = key(NSUpArrowFunctionKey)
    static let down = key(NSDownArrowFunctionKey)
    static let home = key(NSHomeFunctionKey)
    static let end = key(NSEndFunctionKey)
    static let backspace = key(8)
    static let forwardDelete = key(NSDeleteFunctionKey)

    typealias A = WorkspaceActions

    // MARK: Menus

    static func appMenu() -> NSMenu {
        let menu = NSMenu(title: "Kinema")
        menu.addItem(item("About Kinema", #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(A.showSettings(_:)), ","))
        menu.addItem(item("Keyboard Shortcuts…", #selector(A.showShortcuts(_:)), "k", [.command, .option]))
        menu.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp?.servicesMenu = servicesMenu
        menu.addItem(services)
        menu.addItem(.separator())
        menu.addItem(item("Hide Kinema", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Quit Kinema", #selector(NSApplication.terminate(_:)), "q"))
        return menu
    }

    static func fileMenu() -> NSMenu {
        let menu = NSMenu(title: "File")
        let new = NSMenu(title: "New")
        new.addItem(item("Project…", #selector(A.newProject(_:)), "n", [.command, .option]))
        new.addItem(item("Sequence…", #selector(A.newSequence(_:)), "n"))
        new.addItem(item("Sequence From Clip", #selector(A.newSequenceFromClip(_:))))
        new.addItem(item("Bin", #selector(A.newBin(_:)), "/"))
        new.addItem(.separator())
        new.addItem(item("Text", #selector(A.newText(_:))))
        new.addItem(item("Color Matte…", #selector(A.newColorMatte(_:))))
        new.addItem(item("Adjustment Layer", #selector(A.newAdjustmentLayer(_:))))
        new.addItem(item("Bars", #selector(A.newBars(_:))))
        menu.addItem(submenu(new))
        menu.addItem(item("Open Project…", #selector(A.openProject(_:)), "o"))
        let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu(title: "Open Recent")
        // NSDocumentController fills this from `noteNewRecentDocumentURL` and handles "Clear Menu".
        recentMenu.addItem(item("Clear Menu", #selector(NSDocumentController.clearRecentDocuments(_:))))
        recent.submenu = recentMenu
        menu.addItem(recent)
        menu.addItem(.separator())
        menu.addItem(item("Close", #selector(NSWindow.performClose(_:)), "w"))
        menu.addItem(item("Save", #selector(A.saveProject(_:)), "s"))
        menu.addItem(item("Save As…", #selector(A.saveProjectAs(_:)), "S"))
        menu.addItem(item("Revert", #selector(A.revertProject(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Import…", #selector(A.importMedia(_:)), "i"))
        menu.addItem(item("Import Image Sequence…", #selector(A.importImageSequence(_:))))
        menu.addItem(item("Import Sequence…", #selector(A.importInterchange(_:))))
        menu.addItem(item("Reveal in Finder", #selector(A.revealInFinder(_:)), "r", [.command, .shift, .option]))
        menu.addItem(item("Relink Media…", #selector(A.relinkMedia(_:))))
        menu.addItem(.separator())
        let export = NSMenu(title: "Export")
        export.addItem(item("Media…", #selector(A.exportMedia(_:)), "m"))
        export.addItem(item("Frame…", #selector(A.exportFrame(_:)), "E", []))
        export.addItem(.separator())
        export.addItem(item("Final Cut Pro XML…", #selector(A.exportInterchange(_:)), tag: InterchangeFormat.fcpXML.rawValue))
        export.addItem(item("EDL…", #selector(A.exportInterchange(_:)), tag: InterchangeFormat.edl.rawValue))
        menu.addItem(submenu(export))
        menu.addItem(.separator())
        menu.addItem(item("Project Settings…", #selector(A.sequenceSettings(_:))))
        return menu
    }

    static func editMenu() -> NSMenu {
        let menu = NSMenu(title: "Edit")
        menu.addItem(item("Undo", #selector(A.undoEdit(_:)), "z"))
        menu.addItem(item("Redo", #selector(A.redoEdit(_:)), "Z"))
        menu.addItem(.separator())
        menu.addItem(item("Cut", #selector(A.cut(_:)), "x"))
        menu.addItem(item("Copy", #selector(A.copy(_:)), "c"))
        menu.addItem(item("Paste", #selector(A.paste(_:)), "v"))
        menu.addItem(item("Paste Insert", #selector(A.pasteInsert(_:)), "V"))
        menu.addItem(item("Paste Attributes…", #selector(A.pasteAttributes(_:)), "v", [.command, .option]))
        menu.addItem(.separator())
        menu.addItem(item("Clear", #selector(A.delete(_:)), backspace, []))
        menu.addItem(item("Ripple Delete", #selector(A.rippleDelete(_:)), backspace, [.option]))
        menu.addItem(item("Duplicate", #selector(A.duplicate(_:)), "?"))
        menu.addItem(.separator())
        menu.addItem(item("Select All", #selector(A.selectAll(_:)), "a"))
        menu.addItem(item("Deselect All", #selector(A.deselectAll(_:)), "A"))
        menu.addItem(.separator())
        menu.addItem(item("Find…", #selector(A.findInProject(_:)), "f"))
        return menu
    }

    static func clipMenu() -> NSMenu {
        let menu = NSMenu(title: "Clip")
        menu.addItem(item("Rename…", #selector(A.renameClip(_:))))
        menu.addItem(item("Enable", #selector(A.toggleClipEnabled(_:)), "E"))
        menu.addItem(item("Link", #selector(A.linkUnlink(_:)), "l"))
        menu.addItem(item("Group", #selector(A.groupClips(_:)), "g"))
        menu.addItem(item("Ungroup", #selector(A.ungroupClips(_:)), "G"))
        menu.addItem(.separator())
        menu.addItem(item("Speed/Duration…", #selector(A.speedDuration(_:)), "r"))
        menu.addItem(item("Audio Gain…", #selector(A.audioGain(_:)), "g", []))
        menu.addItem(item("Nest…", #selector(A.nestClips(_:))))
        menu.addItem(item("Replace With Source Clip", #selector(A.replaceWithSourceClip(_:))))
        menu.addItem(item("Match Frame", #selector(A.matchFrame(_:)), "f", []))
        menu.addItem(.separator())
        menu.addItem(item("Set to Frame Size", #selector(A.setToFrameSize(_:))))
        menu.addItem(item("Fill Frame", #selector(A.fillFrame(_:))))
        menu.addItem(.separator())
        menu.addItem(submenu(labelMenu()))
        return menu
    }

    static func labelMenu() -> NSMenu {
        let menu = NSMenu(title: "Label")
        menu.addItem(item("None", #selector(A.setLabel(_:))))
        menu.addItem(.separator())
        for label in LabelColor.allCases {
            let entry = item(label.rawValue.capitalized, #selector(A.setLabel(_:)), represented: label.rawValue)
            entry.image = swatch(Theme.NS.label(label))
            menu.addItem(entry)
        }
        return menu
    }

    static func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3).fill()
            return true
        }
    }

    static func sequenceMenu() -> NSMenu {
        let menu = NSMenu(title: "Sequence")
        menu.addItem(item("Sequence Settings…", #selector(A.sequenceSettings(_:))))
        menu.addItem(.separator())
        menu.addItem(plain("Insert from Source", #selector(A.insertFromSource(_:)), ","))
        menu.addItem(plain("Overwrite from Source", #selector(A.overwriteFromSource(_:)), "."))
        menu.addItem(item("Add Edit", #selector(A.addEdit(_:)), "k"))
        menu.addItem(item("Add Edit to All Tracks", #selector(A.addEditToAllTracks(_:)), "K"))
        menu.addItem(plain("Ripple Trim Previous Edit to Playhead", #selector(A.rippleTrimPreviousEditToPlayhead(_:)), "q"))
        menu.addItem(plain("Ripple Trim Next Edit to Playhead", #selector(A.rippleTrimNextEditToPlayhead(_:)), "w"))
        menu.addItem(.separator())
        menu.addItem(item("Apply Video Transition", #selector(A.applyVideoTransition(_:)), "d"))
        menu.addItem(item("Apply Audio Transition", #selector(A.applyAudioTransition(_:)), "D"))
        menu.addItem(plain("Apply Default Transitions to Selection", #selector(A.applyDefaultTransitionsToSelection(_:)), "D"))
        menu.addItem(.separator())
        menu.addItem(plain("Lift", #selector(A.lift(_:)), ";"))
        menu.addItem(plain("Extract", #selector(A.extract(_:)), "'"))
        menu.addItem(.separator())
        menu.addItem(plain("Zoom In", #selector(A.zoomIn(_:)), "="))
        menu.addItem(plain("Zoom Out", #selector(A.zoomOut(_:)), "-"))
        menu.addItem(plain("Zoom to Sequence", #selector(A.zoomToSequence(_:)), "\\"))
        menu.addItem(.separator())
        menu.addItem(plain("Go to Previous Edit", #selector(A.goToPreviousEdit(_:)), up))
        menu.addItem(plain("Go to Next Edit", #selector(A.goToNextEdit(_:)), down))
        menu.addItem(plain("Select Clip at Playhead", #selector(A.selectClipAtPlayhead(_:)), "d"))
        menu.addItem(item("Nudge Left", #selector(A.nudgeLeft(_:)), left, [.option]))
        menu.addItem(item("Nudge Right", #selector(A.nudgeRight(_:)), right, [.option]))
        menu.addItem(item("Nudge Left 5 Frames", #selector(A.nudgeLeftFive(_:)), left, [.option, .shift]))
        menu.addItem(item("Nudge Right 5 Frames", #selector(A.nudgeRightFive(_:)), right, [.option, .shift]))
        menu.addItem(item("Move to Track Above", #selector(A.moveSelectionUp(_:)), up, [.option]))
        menu.addItem(item("Move to Track Below", #selector(A.moveSelectionDown(_:)), down, [.option]))
        menu.addItem(.separator())
        menu.addItem(plain("Snap in Timeline", #selector(A.toggleSnapping(_:)), "s"))
        menu.addItem(item("Linked Selection", #selector(A.toggleLinkedSelection(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Add Video Track", #selector(A.addVideoTrack(_:))))
        menu.addItem(item("Add Audio Track", #selector(A.addAudioTrack(_:))))
        menu.addItem(item("Delete Targeted Tracks", #selector(A.deleteTargetedTracks(_:))))
        menu.addItem(.separator())
        menu.addItem(submenu(toolsMenu()))
        return menu
    }

    /// The timeline tools and their Premiere keys.
    public static let toolKeys: [(EditTool, String, String)] = [
        (.selection, "Selection", "v"), (.trackSelectForward, "Track Select Forward", "a"), (.rippleEdit, "Ripple Edit", "b"),
        (.rollingEdit, "Rolling Edit", "n"), (.rateStretch, "Rate Stretch", "r"), (.razor, "Razor", "c"), (.slip, "Slip", "y"),
        (.slide, "Slide", "u"), (.pen, "Pen", "p"), (.hand, "Hand", "h"), (.zoom, "Zoom", "z"), (.text, "Type", "t"),
    ]

    static func toolsMenu() -> NSMenu {
        let menu = NSMenu(title: "Tools")
        for (tool, title, key) in toolKeys {
            menu.addItem(plain(title, #selector(A.selectTool(_:)), key, represented: tool.rawValue))
        }
        return menu
    }

    static func markersMenu() -> NSMenu {
        let menu = NSMenu(title: "Markers")
        menu.addItem(plain("Mark In", #selector(A.markIn(_:)), "i"))
        menu.addItem(plain("Mark Out", #selector(A.markOut(_:)), "o"))
        menu.addItem(plain("Mark Clip", #selector(A.markClip(_:)), "x"))
        menu.addItem(plain("Mark Selection", #selector(A.markSelection(_:)), "/"))
        menu.addItem(.separator())
        menu.addItem(plain("Go to In", #selector(A.goToIn(_:)), "I"))
        menu.addItem(plain("Go to Out", #selector(A.goToOut(_:)), "O"))
        menu.addItem(.separator())
        menu.addItem(item("Clear In", #selector(A.clearIn(_:)), "i", [.option]))
        menu.addItem(item("Clear Out", #selector(A.clearOut(_:)), "o", [.option]))
        menu.addItem(item("Clear In and Out", #selector(A.clearInAndOut(_:)), "x", [.option]))
        menu.addItem(.separator())
        menu.addItem(plain("Add Marker", #selector(A.addMarker(_:)), "m"))
        menu.addItem(plain("Go to Next Marker", #selector(A.goToNextMarker(_:)), "M"))
        menu.addItem(item("Go to Previous Marker", #selector(A.goToPreviousMarker(_:)), "M"))
        menu.addItem(item("Clear Current Marker", #selector(A.clearCurrentMarker(_:)), "m", [.option]))
        menu.addItem(item("Clear All Markers", #selector(A.clearAllMarkers(_:)), "m", [.option, .command]))
        return menu
    }

    static func graphicsMenu() -> NSMenu {
        let menu = NSMenu(title: "Graphics")
        menu.addItem(item("New Text Layer", #selector(A.newText(_:)), "t"))
        menu.addItem(item("New Rectangle", #selector(A.newRectangle(_:)), "r", [.command, .option]))
        menu.addItem(item("New Ellipse", #selector(A.newEllipse(_:)), "e", [.command, .option]))
        menu.addItem(.separator())
        menu.addItem(item("New Color Matte…", #selector(A.newColorMatte(_:))))
        menu.addItem(item("New Adjustment Layer", #selector(A.newAdjustmentLayer(_:))))
        menu.addItem(item("New Bars", #selector(A.newBars(_:))))
        return menu
    }

    static func viewMenu() -> NSMenu {
        let menu = NSMenu(title: "View")
        let playback = NSMenu(title: "Playback")
        playback.addItem(plain("Play/Pause", #selector(A.playPause(_:)), " "))
        playback.addItem(item("Play In to Out", #selector(A.playInToOut(_:)), " ", [.shift]))
        playback.addItem(item("Loop Playback", #selector(A.toggleLoop(_:))))
        playback.addItem(.separator())
        playback.addItem(plain("Shuttle Left", #selector(A.shuttleReverse(_:)), "j"))
        playback.addItem(plain("Shuttle Stop", #selector(A.shuttleStop(_:)), "k"))
        playback.addItem(plain("Shuttle Right", #selector(A.shuttleForward(_:)), "l"))
        playback.addItem(.separator())
        playback.addItem(plain("Step Back", #selector(A.stepBack(_:)), left))
        playback.addItem(plain("Step Forward", #selector(A.stepForward(_:)), right))
        playback.addItem(item("Step Back 5 Frames", #selector(A.stepBackFive(_:)), left, [.shift]))
        playback.addItem(item("Step Forward 5 Frames", #selector(A.stepForwardFive(_:)), right, [.shift]))
        playback.addItem(plain("Go to Start", #selector(A.goToStart(_:)), home))
        playback.addItem(plain("Go to End", #selector(A.goToEnd(_:)), end))
        menu.addItem(submenu(playback))
        let resolution = NSMenu(title: "Playback Resolution")
        for (index, title) in ["Full", "1/2", "1/4"].enumerated() {
            resolution.addItem(item(title, #selector(A.setPlaybackResolution(_:)), tag: index))
        }
        menu.addItem(submenu(resolution))
        menu.addItem(item("Use Proxies", #selector(A.toggleProxies(_:))))
        let zoom = NSMenu(title: "Program Zoom")
        for (index, level) in MonitorZoom.allCases.enumerated() {
            zoom.addItem(item(level.title, #selector(A.setMonitorZoom(_:)), tag: index))
        }
        menu.addItem(submenu(zoom))
        menu.addItem(item("Safe Margins", #selector(A.toggleSafeMargins(_:))))
        menu.addItem(item("Playback Performance", #selector(A.togglePlaybackStatistics(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Tools Palette", #selector(A.toggleToolsPalette(_:))))
        menu.addItem(item("Audio Meters", #selector(A.toggleAudioMeters(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]))
        return menu
    }

    static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        let workspaces = NSMenu(title: "Workspaces")
        for (index, preset) in WorkspacePreset.allCases.enumerated() {
            workspaces.addItem(item(preset.title, #selector(A.setWorkspace(_:)), String(index + 1), [.option, .shift], tag: index))
        }
        workspaces.addItem(.separator())
        workspaces.addItem(item("Reset to Saved Layout", #selector(A.resetWorkspace(_:))))
        menu.addItem(submenu(workspaces))
        menu.addItem(.separator())
        let panels: [(WorkspacePanel, String)] = [(.project, "1"), (.source, "2"), (.timeline, "3"), (.program, "4"), (.inspector, "5"),
                                                 (.mixer, "6"), (.effects, "7"), (.scopes, "8")]
        for (panel, key) in panels {
            menu.addItem(item(panel.title, #selector(A.showPanel(_:)), key, [.shift], represented: panel.rawValue))
        }
        menu.addItem(item("Export Queue", #selector(A.showExportQueue(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Minimize", #selector(A.minimizeWindow(_:))))
        menu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }

    static func helpMenu() -> NSMenu {
        let menu = NSMenu(title: "Help")
        menu.addItem(item("Keyboard Shortcuts", #selector(A.showShortcuts(_:))))
        return menu
    }

    // MARK: Listing (the shortcuts window)

    /// Every item with a shortcut, as (menu path, title, shortcut text), in menu order.
    public static func shortcuts(in menu: NSMenu, path: [String] = []) -> [(String, String, String)] {
        var result: [(String, String, String)] = []
        for item in menu.items {
            if let sub = item.submenu {
                result += shortcuts(in: sub, path: path + [sub.title])
            } else if !item.keyEquivalent.isEmpty {
                result.append((path.joined(separator: " ▸ "), item.title, shortcutText(item)))
            }
        }
        return result
    }

    /// "⌥⇧1", "⌘K", "Space".
    public static func shortcutText(_ item: NSMenuItem) -> String {
        var text = ""
        let mods = item.keyEquivalentModifierMask
        var key = item.keyEquivalent
        // A shifted character stands for its key with ⇧: "D" is ⇧D, "?" is ⇧/.
        let isCapital = key.count == 1 && key.uppercased() == key && key.lowercased() != key || key == "?"
        if key == "?" { key = "/" }
        if mods.contains(.control) { text += "⌃" }
        if mods.contains(.option) { text += "⌥" }
        if mods.contains(.shift) || isCapital { text += "⇧" }
        if mods.contains(.command) { text += "⌘" }
        switch key {
        case " ": key = "Space"
        case left: key = "←"
        case right: key = "→"
        case up: key = "↑"
        case down: key = "↓"
        case home: key = "Home"
        case end: key = "End"
        case backspace: key = "⌫"
        case forwardDelete: key = "⌦"
        default: key = key.uppercased()
        }
        return text + key
    }
}

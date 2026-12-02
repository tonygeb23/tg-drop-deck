// Keys that fire a pad while another program has focus.
//
// The Windows copy uses RegisterHotKey on a dedicated listener thread with its
// own message loop, which is where its worst bug lived: a wx.CallAfter with no
// wx.App killed that thread before it reached the loop, leaving every
// combination registered with Windows, firing nothing, and unavailable to every
// other program until the process died.
//
// macOS has RegisterEventHotKey, which needs no thread of its own because
// NSApplication already pumps the Carbon event loop, and needs no permission at
// all: not Accessibility, not Input Monitoring. It is old and it is not
// deprecated. Unregistering still happens on the way out, because registration
// is exclusive and a combination left registered is taken from everybody.
//
// One rule carried over unchanged: A GLOBAL HOTKEY ALWAYS NEEDS A MODIFIER.
// Registering a bare key takes it away from every other program on the machine,
// including whatever the user is typing into.

import AppKit
import Carbon.HIToolbox

struct HotkeyCombination: Equatable {
    var keyCode: UInt32
    /// Carbon modifier mask: cmdKey, shiftKey, optionKey, controlKey.
    var modifiers: UInt32

    var isBare: Bool { modifiers == 0 }

    /// What it is called, in the app's own words, and what parse reads back.
    var label: String {
        var parts: [String] = []
        if modifiers & UInt32(controlKey) != 0 { parts.append("Ctrl") }
        if modifiers & UInt32(optionKey) != 0 { parts.append("Opt") }
        if modifiers & UInt32(cmdKey) != 0 { parts.append("Cmd") }
        if modifiers & UInt32(shiftKey) != 0 { parts.append("Shift") }
        parts.append(HotkeyCombination.name(for: keyCode))
        return parts.joined(separator: "+")
    }

    var spoken: String {
        label.replacingOccurrences(of: "Ctrl", with: "Control")
             .replacingOccurrences(of: "Opt", with: "Option")
             .replacingOccurrences(of: "Cmd", with: "Command")
             .replacingOccurrences(of: "+", with: " ")
    }

    static let namedKeys: [(String, UInt32)] = [
        ("Space", UInt32(kVK_Space)), ("Return", UInt32(kVK_Return)),
        ("Tab", UInt32(kVK_Tab)), ("Delete", UInt32(kVK_Delete)),
        ("ForwardDelete", UInt32(kVK_ForwardDelete)),
        ("Home", UInt32(kVK_Home)), ("End", UInt32(kVK_End)),
        ("PageUp", UInt32(kVK_PageUp)), ("PageDown", UInt32(kVK_PageDown)),
        ("Left", UInt32(kVK_LeftArrow)), ("Right", UInt32(kVK_RightArrow)),
        ("Up", UInt32(kVK_UpArrow)), ("Down", UInt32(kVK_DownArrow)),
        ("Escape", UInt32(kVK_Escape)),
        ("F1", UInt32(kVK_F1)), ("F2", UInt32(kVK_F2)), ("F3", UInt32(kVK_F3)),
        ("F4", UInt32(kVK_F4)), ("F5", UInt32(kVK_F5)), ("F6", UInt32(kVK_F6)),
        ("F7", UInt32(kVK_F7)), ("F8", UInt32(kVK_F8)), ("F9", UInt32(kVK_F9)),
        ("F10", UInt32(kVK_F10)), ("F11", UInt32(kVK_F11)), ("F12", UInt32(kVK_F12)),
        ("F13", UInt32(kVK_F13)), ("F14", UInt32(kVK_F14)), ("F15", UInt32(kVK_F15)),
        ("1", UInt32(kVK_ANSI_1)), ("2", UInt32(kVK_ANSI_2)), ("3", UInt32(kVK_ANSI_3)),
        ("4", UInt32(kVK_ANSI_4)), ("5", UInt32(kVK_ANSI_5)), ("6", UInt32(kVK_ANSI_6)),
        ("7", UInt32(kVK_ANSI_7)), ("8", UInt32(kVK_ANSI_8)), ("9", UInt32(kVK_ANSI_9)),
        ("0", UInt32(kVK_ANSI_0)),
        ("A", UInt32(kVK_ANSI_A)), ("B", UInt32(kVK_ANSI_B)), ("C", UInt32(kVK_ANSI_C)),
        ("D", UInt32(kVK_ANSI_D)), ("E", UInt32(kVK_ANSI_E)), ("F", UInt32(kVK_ANSI_F)),
        ("G", UInt32(kVK_ANSI_G)), ("H", UInt32(kVK_ANSI_H)), ("I", UInt32(kVK_ANSI_I)),
        ("J", UInt32(kVK_ANSI_J)), ("K", UInt32(kVK_ANSI_K)), ("L", UInt32(kVK_ANSI_L)),
        ("M", UInt32(kVK_ANSI_M)), ("N", UInt32(kVK_ANSI_N)), ("O", UInt32(kVK_ANSI_O)),
        ("P", UInt32(kVK_ANSI_P)), ("Q", UInt32(kVK_ANSI_Q)), ("R", UInt32(kVK_ANSI_R)),
        ("S", UInt32(kVK_ANSI_S)), ("T", UInt32(kVK_ANSI_T)), ("U", UInt32(kVK_ANSI_U)),
        ("V", UInt32(kVK_ANSI_V)), ("W", UInt32(kVK_ANSI_W)), ("X", UInt32(kVK_ANSI_X)),
        ("Y", UInt32(kVK_ANSI_Y)), ("Z", UInt32(kVK_ANSI_Z)),
    ]

    static func name(for code: UInt32) -> String {
        namedKeys.first { $0.1 == code }?.0 ?? "key \(code)"
    }

    /// Read a saved label back. Returns nil for anything that is not a hotkey
    /// this can register, INCLUDING a bare key.
    static func parse(_ text: String) -> HotkeyCombination? {
        let parts = text.split(separator: "+").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard !parts.isEmpty else { return nil }
        var modifiers: UInt32 = 0
        var keyName: String?
        for part in parts {
            switch part.lowercased() {
            case "ctrl", "control": modifiers |= UInt32(controlKey)
            case "opt", "option", "alt": modifiers |= UInt32(optionKey)
            case "cmd", "command", "win", "windows": modifiers |= UInt32(cmdKey)
            case "shift": modifiers |= UInt32(shiftKey)
            default: keyName = part
            }
        }
        guard let keyName,
              let code = namedKeys.first(where: {
                  $0.0.lowercased() == keyName.lowercased()
              })?.1 else { return nil }
        // A bare key would be taken from every other program on the machine.
        guard modifiers != 0 else { return nil }
        return HotkeyCombination(keyCode: code, modifiers: modifiers)
    }

    /// Build one from a key event, for the capture dialog.
    static func from(event: NSEvent) -> HotkeyCombination? {
        var modifiers: UInt32 = 0
        let flags = event.modifierFlags
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        let code = UInt32(event.keyCode)
        guard namedKeys.contains(where: { $0.1 == code }) else { return nil }
        return HotkeyCombination(keyCode: code, modifiers: modifiers)
    }
}

final class GlobalHotkeys {

    /// Fired on the main thread with the slot index.
    var onFire: ((Int) -> Void)?
    private(set) var enabled = false
    /// Combinations another program already owns, so the user can be told
    /// which ones rather than that "some" failed.
    private(set) var refused: [String] = []
    /// One combination on two pads of this board: the first keeps it and the
    /// other is not offered to macOS at all, which would refuse it and have
    /// the app blame another program for the board's own doing (Windows
    /// 4.0.0). Slot indices, first holder then the one left out.
    private(set) var shared: [(label: String, first: Int, other: Int)] = []

    private var registered: [EventHotKeyRef] = []
    private var slotsByID: [UInt32: Int] = [:]
    private var handler: EventHandlerRef?
    private var nextID: UInt32 = 1

    private static let signature: OSType = 0x54474444   // "TGDD"

    init() { installHandler() }
    deinit { unregisterAll(); removeHandler() }

    private func installHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return noErr }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr else { return noErr }
            let keys = Unmanaged<GlobalHotkeys>.fromOpaque(context).takeUnretainedValue()
            keys.fired(id.id)
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    private func removeHandler() {
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    private func fired(_ id: UInt32) {
        guard let slot = slotsByID[id] else { return }
        // Already on the main thread: NSApplication pumps the Carbon loop.
        onFire?(slot)
    }

    /// Register every slot that has a global hotkey. Returns the labels that
    /// could not be taken.
    @discardableResult
    func register(_ board: Board) -> [String] {
        unregisterAll()
        refused = []
        shared = []
        var holders: [String: Int] = [:]
        for slot in board.slots {
            guard let text = slot.globalHotkey, !text.isEmpty,
                  let combination = HotkeyCombination.parse(text) else { continue }
            // One that would take a key every program needs stays on its
            // pad, in the file, and is never offered to macOS. The window
            // says which (`unsafeHotkeyNotes`).
            guard GlobalRefusal.whyNot(combination).isEmpty else { continue }
            let held = "\(combination.keyCode)|\(combination.modifiers)"
            if let first = holders[held] {
                shared.append((combination.label, first, slot.index))
                continue
            }
            holders[held] = slot.index
            let id = EventHotKeyID(signature: GlobalHotkeys.signature, id: nextID)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(combination.keyCode, combination.modifiers,
                                             id, GetEventDispatcherTarget(), 0, &ref)
            if status == noErr, let ref {
                registered.append(ref)
                slotsByID[nextID] = slot.index
                nextID += 1
            } else {
                // eventHotKeyExistsErr, almost always: another program has it.
                refused.append(combination.label)
            }
        }
        enabled = true
        return refused
    }

    func unregisterAll() {
        for ref in registered { UnregisterEventHotKey(ref) }
        registered = []
        slotsByID = [:]
        enabled = false
    }

    /// How many are live right now.
    var count: Int { registered.count }
}

/// A pad's global hotkey on one of the app's own keys (W383-02).
///
/// While global hotkeys are on, macOS hands that combination to the pad from
/// everywhere, this window included, so the key's usual job here never
/// happens: a global hotkey on Command M plays a sound and the microphone key
/// does nothing. The hotkey window warns at the time; this says it again at
/// every start, because by then nobody remembers.
enum HotkeyClash {

    /// The characters and modifiers a combination is in `KeyMap`'s terms, or
    /// nil for a key the map could never bind.
    static func mapKey(_ combination: HotkeyCombination) -> (String, NSEvent.ModifierFlags)? {
        let name = HotkeyCombination.name(for: combination.keyCode)
        var key: String?
        if name.count == 1 {
            key = name.lowercased()
        } else if name.hasPrefix("F"), let n = Int(name.dropFirst()), n >= 1, n <= 20 {
            key = String(UnicodeScalar(NSF1FunctionKey + n - 1)!)
        } else {
            let named: [String: String] = [
                "Space": " ", "Return": "\r", "Tab": "\t", "Delete": "\u{8}",
                "Escape": "\u{1B}",
                "ForwardDelete": String(UnicodeScalar(NSDeleteFunctionKey)!),
                "Home": String(UnicodeScalar(NSHomeFunctionKey)!),
                "End": String(UnicodeScalar(NSEndFunctionKey)!),
                "Up": String(UnicodeScalar(NSUpArrowFunctionKey)!),
                "Down": String(UnicodeScalar(NSDownArrowFunctionKey)!),
                "Left": String(UnicodeScalar(NSLeftArrowFunctionKey)!),
                "Right": String(UnicodeScalar(NSRightArrowFunctionKey)!),
            ]
            key = named[name]
        }
        guard let key else { return nil }
        var mods: NSEvent.ModifierFlags = []
        if combination.modifiers & UInt32(controlKey) != 0 { mods.insert(.control) }
        if combination.modifiers & UInt32(optionKey) != 0 { mods.insert(.option) }
        if combination.modifiers & UInt32(cmdKey) != 0 { mods.insert(.command) }
        if combination.modifiers & UInt32(shiftKey) != 0 { mods.insert(.shift) }
        return (key, mods)
    }

    /// One sentence per clash, in Windows' words with the Mac's keys.
    /// `hotkeys` are the ones REALLY registered: one macOS refused belongs to
    /// somebody else, and calling it ours would say a false sentence.
    static func lines(hotkeys: [(HotkeyCombination, String)],
                      appKeys: [String: String] = KeyMap.modifiedKeys()) -> [String] {
        var out: [String] = []
        var said = Set<String>()
        for (combination, name) in hotkeys {
            guard let (key, mods) = mapKey(combination) else { continue }
            let id = KeyMap.identity(key: key, mods: mods)
            guard let label = appKeys[id], !said.contains(id) else { continue }
            said.insert(id)
            out.append("\(label) is also the global hotkey for \(name), so while global "
                + "hotkeys are on it plays that sound instead. Command G turns global "
                + "hotkeys off")
        }
        return out
    }
}

/// Global hotkeys that would take a key every program needs (Windows 4.0.1,
/// `globalhotkeys.why_not`).
///
/// A global hotkey is taken from EVERY program while global hotkeys are on,
/// so one on Command C stops copy working anywhere on the machine. These are
/// never registered: refused when assigned, and said at startup, on the
/// Loaded line and by Command G. The list is the Mac's own, and each entry is
/// a key macOS or nearly every Mac program really uses, the way Windows lists
/// its own. Control and a digit is NOT here: Mission Control's Switch to
/// Desktop is only there for desktops that exist, and the digit map already
/// accepts it as the Windows alias.
enum GlobalRefusal {

    /// Command plus each of these does this in nearly every Mac program.
    static let commandKeysEverybodyNeeds: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "select all", UInt32(kVK_ANSI_C): "copy",
        UInt32(kVK_ANSI_V): "paste", UInt32(kVK_ANSI_X): "cut",
        UInt32(kVK_ANSI_Z): "undo", UInt32(kVK_ANSI_S): "save",
        UInt32(kVK_ANSI_F): "find", UInt32(kVK_ANSI_N): "new",
        UInt32(kVK_ANSI_O): "open", UInt32(kVK_ANSI_P): "print",
        UInt32(kVK_ANSI_W): "close", UInt32(kVK_ANSI_Q): "quit",
        UInt32(kVK_ANSI_H): "hide", UInt32(kVK_ANSI_M): "minimise",
        UInt32(kVK_ANSI_T): "new tab",
    ]

    /// Keys that move, select and edit in every program. With any ONE
    /// modifier they are Shift Tab, Option Left, Command Up and the rest.
    static let editingKeys: [UInt32: String] = [
        UInt32(kVK_Tab): "moves between controls in every program",
        UInt32(kVK_Delete): "edits text in nearly every program",
        UInt32(kVK_ForwardDelete): "edits text in nearly every program",
        UInt32(kVK_LeftArrow): "moves or selects in nearly every program",
        UInt32(kVK_RightArrow): "moves or selects in nearly every program",
        UInt32(kVK_UpArrow): "moves or selects in nearly every program",
        UInt32(kVK_DownArrow): "moves or selects in nearly every program",
        UInt32(kVK_Home): "moves or selects in nearly every program",
        UInt32(kVK_End): "moves or selects in nearly every program",
        UInt32(kVK_PageUp): "moves or selects in nearly every program",
        UInt32(kVK_PageDown): "moves or selects in nearly every program",
    ]

    /// macOS's own, whatever program is in front: each a default system
    /// shortcut on a Mac as it comes.
    static let systemKeys: [(UInt32, UInt32, String)] = {
        let cmd = UInt32(cmdKey), shift = UInt32(shiftKey)
        let option = UInt32(optionKey), control = UInt32(controlKey)
        return [
            (cmd, UInt32(kVK_Tab), "switches between programs"),
            (cmd, UInt32(kVK_Space), "opens Spotlight"),
            (control, UInt32(kVK_Space), "switches the input source"),
            (option | cmd, UInt32(kVK_Space), "opens a Finder search window"),
            (cmd | shift, UInt32(kVK_ANSI_3), "takes a screenshot"),
            (cmd | shift, UInt32(kVK_ANSI_4), "takes a screenshot"),
            (cmd | shift, UInt32(kVK_ANSI_5), "takes a screenshot"),
            (cmd, UInt32(kVK_F5), "turns VoiceOver on and off"),
            (control | cmd, UInt32(kVK_ANSI_Q), "locks the screen"),
            (option | cmd, UInt32(kVK_Escape), "opens Force Quit"),
            (option | cmd, UInt32(kVK_ANSI_D), "shows or hides the Dock"),
            (control, UInt32(kVK_UpArrow), "opens Mission Control"),
            (control, UInt32(kVK_DownArrow), "shows the program's windows"),
            (control, UInt32(kVK_LeftArrow), "moves between desktops"),
            (control, UInt32(kVK_RightArrow), "moves between desktops"),
            (cmd | shift, UInt32(kVK_ANSI_Z), "is redo in nearly every program"),
        ]
    }()

    /// What Shift plus a character says.
    static let types = "types a character in every program"
    /// What Option, or Option and Shift, plus a character says. The Mac's
    /// version of the Windows AltGr rule: Option is how å, © and the euro
    /// sign are typed.
    static let optionTypes = "types a character such as å or © in every program"
    /// Control and Option together.
    static let voiceOver = "is VoiceOver's own key, so VoiceOver takes it first"

    /// A letter, a digit or Space: something that types.
    private static func typesCharacter(_ code: UInt32) -> Bool {
        if code == UInt32(kVK_Space) { return true }
        return HotkeyCombination.name(for: code).count == 1
    }

    /// Why this may not be a GLOBAL hotkey, as a clause after "it", or "".
    static func whyNot(_ c: HotkeyCombination) -> String {
        let mods = c.modifiers
        guard mods != 0 else { return "" }
        let cmd = UInt32(cmdKey), shift = UInt32(shiftKey)
        let option = UInt32(optionKey), control = UInt32(controlKey)
        if let hit = systemKeys.first(where: { $0.0 == mods && $0.1 == c.keyCode }) {
            return hit.2
        }
        if mods & control != 0 && mods & option != 0 { return voiceOver }
        let single = mods.nonzeroBitCount == 1
        if single, let words = editingKeys[c.keyCode] { return words }
        if mods == cmd, let what = commandKeysEverybodyNeeds[c.keyCode] {
            return "is \(what) in nearly every program"
        }
        if mods == shift && typesCharacter(c.keyCode) { return types }
        if (mods == option || mods == option | shift) && typesCharacter(c.keyCode) { return optionTypes }
        return ""
    }

    /// The whole sentence the hotkey window says, or nil when it may be one.
    static func refusal(_ c: HotkeyCombination) -> String? {
        let why = whyNot(c)
        guard !why.isEmpty else { return nil }
        return "\(c.spoken) cannot be a global hotkey, because it \(why). "
             + "A function key with Command and Shift is the safest choice."
    }

    /// One sentence per reason, the keys and pads run together (Windows'
    /// `_unsafe_hotkey_notes`). `hotkeys` is each pad's combination with its
    /// pad, in board order.
    static func notes(_ hotkeys: [(HotkeyCombination, Slot)]) -> [String] {
        var order: [String] = []
        var byReason: [String: [(HotkeyCombination, Slot)]] = [:]
        for (combination, slot) in hotkeys {
            let why = whyNot(combination)
            guard !why.isEmpty else { continue }
            if byReason[why] == nil { order.append(why) }
            byReason[why, default: []].append((combination, slot))
        }
        return order.map { why in
            let list = byReason[why] ?? []
            let keys = keysWords(list.map { $0.0.spoken })
            let pads = padsWords(list.map { ($0.1.bankShort, $0.1.number) })
            if list.count > 1 {
                return "\(keys), on \(pads), are not used: each \(why). "
                     + "Sounds, Assign a global hotkey changes it"
            }
            return "\(keys) on \(pads) is not used: it \(why). "
                 + "Sounds, Assign a global hotkey changes it"
        }
    }

    /// "1", "1 and 2", "1, 2 and 3".
    static func andList(_ words: [String]) -> String {
        if words.count < 3 { return words.joined(separator: " and ") }
        return words.dropLast().joined(separator: ", ") + " and " + words.last!
    }

    /// "Control Option 1, 2 and 3": the modifiers said once when every key
    /// shares them, otherwise each key whole.
    static func keysWords(_ keys: [String]) -> String {
        func head(_ k: String) -> String? {
            guard let space = k.lastIndex(of: " ") else { return nil }
            return k[..<space].lowercased()
        }
        let heads = Set(keys.map { head($0) ?? "\u{0}" })
        if keys.count > 1, heads.count == 1, let first = keys.first, head(first) != nil {
            let tails = keys.dropFirst().map { String($0[$0.index(after: $0.lastIndex(of: " ")!)...]) }
            return andList([first] + tails)
        }
        return andList(keys)
    }

    /// "SFX 1 to 3", "SFX 1 and 5, and Misc 2": pads by bank, in order, a
    /// run of three or more said from one to the other.
    static func padsWords(_ pads: [(String, Int)]) -> String {
        var banks: [(String, [Int])] = []
        for (bank, number) in pads {
            if let last = banks.last, last.0 == bank {
                banks[banks.count - 1].1.append(number)
            } else {
                banks.append((bank, [number]))
            }
        }
        var parts: [String] = []
        for (name, numbers) in banks {
            var runs: [(Int, Int)] = []
            for n in numbers {
                if let last = runs.last, n == last.1 + 1 { runs[runs.count - 1].1 = n }
                else { runs.append((n, n)) }
            }
            var said: [String] = []
            for (first, last) in runs {
                if last - first >= 2 { said.append("\(first) to \(last)") }
                else { said += (first...last).map(String.init) }
            }
            parts.append("\(name) \(andList(said))")
        }
        if parts.count > 1 && parts.contains(where: { $0.contains(" and ") }) {
            return parts.dropLast().joined(separator: ", ") + ", and " + parts.last!
        }
        return andList(parts)
    }
}

// Where a stream key is kept, which is not the board file.
//
// Mirrors dropdeck/secrets.py. The reasoning is the same on both platforms and
// only the store differs: Windows uses Credential Manager, a Mac uses the
// keychain.
//
// `stream_password` has always been a station field, so it went into
// `board.json` along with the eighty pads. That was already the wrong place
// for an Icecast source password. **It is a much worse place for a YouTube or
// Facebook stream key**, for a reason that is easy to miss: anybody holding
// that key can broadcast to the channel it belongs to. A board file is plain
// JSON, a user can write one anywhere, and boards get sent to people. There is
// nothing about a file full of sound names that suggests a broadcast
// credential is in it.
//
// So keys live in the **login keychain**, under one account per station, and
// the board file keeps only the station's name. It is the same store every
// other Mac program uses, so a user can open Keychain Access and see and
// remove what this app has kept without taking its word for it.
//
// **Nothing here is allowed to throw.** A machine with a locked keychain must
// fall back rather than stop a show. `store` returns whether it worked and the
// caller decides what to do about it, which for the moment means keeping the
// key in the board file the way it always was and saying so.
//
// ## Why nothing prompts, and what would change that
//
// The app is Developer ID signed and is NOT sandboxed, and an item this app
// created and owns is readable by this app without a dialog: the keychain
// grants access to the application that made the item. Two things would break
// that and both are worth knowing before somebody changes them. Re-signing
// with a different identity makes the app a different program as far as the
// keychain is concerned, so the first read after that WILL prompt. And an item
// written by a build signed with one identity and read by a build signed with
// another is the same situation. That is a reason to keep the signing identity
// stable, not a reason to keep keys somewhere worse.

import Foundation
import Security

enum Secrets {

    /// One account per station, so removing a station removes its key and a
    /// user reading Keychain Access can tell what each entry is for.
    static let targetPrefix = "TG Drop Deck stream key: "

    /// The other kind of secret this app keeps. A vision key is not a stream
    /// key and must not be filed as one: the whole point of using the system
    /// store is that somebody can open Keychain Access and see what is there
    /// without taking this app's word for it, and a label that lies defeats
    /// that. It is also billable, which a stream key is not.
    static let visionPrefix = "TG Drop Deck vision key: "

    /// Set only by `--check-accessibility`, which builds Preferences and the
    /// go live window for real and must not read, move or prompt for a key in
    /// the owner's keychain while it does. Every call answers as though the
    /// keychain were empty and nothing is written.
    static var offline = false

    /// What one station's entry is called. The same string Windows uses for
    /// its target name, so a person who runs both copies sees the same label
    /// in two different credential stores.
    static func target(for station: String, prefix: String = targetPrefix) -> String {
        prefix + (station.isEmpty ? "the current station" : station)
    }

    /// Whether keys can be kept out of the board file on this machine.
    ///
    /// True on any Mac: the keychain is not optional the way a locked down
    /// Windows credential store can be. It is still asked, because the callers
    /// are shared with the Windows shape and a machine that has somehow lost
    /// its keychain should degrade rather than crash.
    static func available() -> Bool {
        if offline { return false }
        // A round trip on a name nothing else uses. Cheap, and it proves the
        // daemon answers rather than assuming it.
        let probe = "TG Drop Deck keychain check"
        var query = base(account: probe)
        query[kSecValueData as String] = Data("ok".utf8)
        SecItemDelete(base(account: probe) as CFDictionary)
        let wrote = SecItemAdd(query as CFDictionary, nil)
        if wrote == errSecSuccess {
            SecItemDelete(base(account: probe) as CFDictionary)
            return true
        }
        return wrote == errSecDuplicateItem
    }

    /// Keep a key. True when it really went into the keychain.
    ///
    /// `host` is the server the key is for, and it is written beside the key
    /// (Windows 4.0.0, `secrets.store`). A board file is plain JSON that
    /// people send each other, and a key is found by its platform, so a board
    /// naming YouTube and somebody's own server could otherwise send the
    /// user's YouTube key wherever the board pointed. `keyFor` hands a key
    /// only to the server it was kept for. `confirmed` false writes the tie as
    /// waiting for a person to confirm it (`unconfirmed`).
    ///
    /// The tie goes in `kSecAttrGeneric`, which is where Windows' credential
    /// user name has its counterpart, and the server is also in the comment,
    /// because Keychain Access shows the comment and never the generic
    /// attribute, and seeing where a key goes without taking this app's word
    /// for it is the whole reason the keychain is used.
    @discardableResult
    static func store(station: String, key: String,
                      prefix: String = targetPrefix,
                      host: String = "", confirmed: Bool = true) -> Bool {
        if offline { return false }
        if key.isEmpty { return forget(station: station, prefix: prefix) }
        let account = target(for: station, prefix: prefix)
        let data = Data(key.utf8)
        let tie = Secrets.tie(host: host, confirmed: confirmed)
        let comment = Secrets.comment(prefix: prefix, host: host, confirmed: confirmed)
        // Update first, because adding over an existing item fails rather than
        // replacing it, and a user changing a key is the commonest case. The
        // tie is rewritten with the key, or a key typed again for a new server
        // would still be held for the old one.
        let updated = SecItemUpdate(
            base(account: account) as CFDictionary,
            [kSecValueData as String: data,
             kSecAttrGeneric as String: Data(tie.utf8),
             kSecAttrComment as String: comment] as CFDictionary)
        if updated == errSecSuccess { return true }
        var item = base(account: account)
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = account
        item[kSecAttrComment as String] = comment
        item[kSecAttrGeneric as String] = Data(tie.utf8)
        // Kept for this user on this machine, and NOT synchronised to their
        // other devices or to iCloud. A broadcast key following somebody onto
        // a shared machine is not a kindness, which is the same reason the
        // Windows copy asks for local persistence rather than roaming.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    // ------------------------------------------------------- the server tie ---

    /// The tie written for a key with no server: every key kept before keys
    /// were tied carries no generic attribute at all, which reads the same.
    static let untiedMark = "stream"
    /// In front of the server a key belongs to: "for rtmps://a.rtmps...".
    static let tiedMark = "for "
    /// In front of the server for a key tied by the first start of this
    /// version from a board that may not be the user's own. Used only once a
    /// person has pressed Go live on a summary naming that server, which
    /// writes it again as `tiedMark`.
    static let pendingMark = "confirm for "

    /// Why `keyFor` held a key back. Windows' `FOR_ANOTHER_HOST` and
    /// `NOT_TIED`, with the same strings.
    enum KeyHeld: String {
        case forAnotherHost = "another host"
        case notTied = "not tied"
    }

    /// What goes in the tie for this host.
    static func tie(host: String, confirmed: Bool) -> String {
        let key = hostKey(host)
        if key.isEmpty { return untiedMark }
        return (confirmed ? tiedMark : pendingMark) + key
    }

    /// What Keychain Access shows beside the item, so nobody has to guess
    /// what it is or where it goes.
    static func comment(prefix: String, host: String, confirmed: Bool) -> String {
        if prefix == visionPrefix {
            return "A shot check key for an AI service. Safe to delete."
        }
        let key = hostKey(host)
        if key.isEmpty { return "A live stream key. Safe to delete." }
        return confirmed ? "A live stream key for \(key). Safe to delete."
                         : "A live stream key, waiting to be confirmed for \(key). "
                           + "Safe to delete."
    }

    /// An address in one spelling, for comparing two of them.
    ///
    /// Windows' `host_key`, rule for rule, with Python's `urlsplit` deciding
    /// what the scheme and the host are: case is dropped from the scheme and
    /// the host name only, the fragment goes, and a trailing slash goes,
    /// because those are the differences somebody retyping an address makes
    /// without meaning a different server.
    static func hostKey(_ address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        let scheme = urlScheme(text)
        guard !scheme.isEmpty else { return text.lowercased() }
        var rest = Substring(text).dropFirst(scheme.count + 1)
        guard rest.hasPrefix("//") else { return text.lowercased() }
        rest = rest.dropFirst(2)
        let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
        let netloc = rest[rest.startIndex..<end]
        guard !netloc.isEmpty else { return text.lowercased() }
        var tail = rest[end...]
        if let hash = tail.firstIndex(of: "#") { tail = tail[tail.startIndex..<hash] }
        var path = tail
        var query = Substring("")
        if let mark = tail.firstIndex(of: "?") {
            path = tail[tail.startIndex..<mark]
            query = tail[tail.index(after: mark)...]
        }
        var out = scheme + "://" + netloc.lowercased() + path
        if !query.isEmpty { out += "?" + query }
        return out
    }

    /// The scheme Python's `urlsplit` would find, lower case, or "". The same
    /// rule as `Board.pythonScheme`, kept here so this file stands alone for
    /// `mac/tools/cross_check.py`.
    static func urlScheme(_ text: String) -> String {
        guard let colon = text.firstIndex(of: ":"), colon != text.startIndex else { return "" }
        let head = text[text.startIndex..<colon]
        guard let first = head.first, first.isASCII, first.isLetter else { return "" }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+-.")
        guard head.allSatisfy({ allowed.contains($0) }) else { return "" }
        return head.lowercased()
    }

    /// Do two addresses name the same server. Two empty ones do not.
    static func sameHost(_ one: String, _ other: String) -> Bool {
        let key = hostKey(one)
        return !key.isEmpty && key == hostKey(other)
    }

    /// The tie as the keychain holds it, or nil when there is no such item.
    private static func readTie(station: String, prefix: String) -> String? {
        if offline { return nil }
        var query = base(account: target(for: station, prefix: prefix))
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let found = result as? [String: Any] else { return nil }
        guard let data = found[kSecAttrGeneric as String] as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The server a kept key belongs to, or "" when nobody wrote one down.
    static func tiedTo(station: String, prefix: String = targetPrefix) -> String {
        let tie = readTie(station: station, prefix: prefix) ?? ""
        for mark in [tiedMark, pendingMark] where tie.hasPrefix(mark) {
            return String(tie.dropFirst(mark.count))
        }
        return ""
    }

    /// Is the kept key's server waiting for a person to confirm it.
    static func unconfirmed(station: String, prefix: String = targetPrefix) -> Bool {
        (readTie(station: station, prefix: prefix) ?? "").hasPrefix(pendingMark)
    }

    /// The kept key for a station, if it may go to `host`.
    ///
    /// The key to use, or "" when there is none or it was held back; why it
    /// was held back, or nil; and the server it is tied to, "" when it is not.
    ///
    /// **A key goes only to the server it was kept for.** One kept before keys
    /// were tied goes only to an address in `trusted`, which is the platforms'
    /// own secure ingests, and the caller ties it there the first time it is
    /// used. Anywhere else it is held back until the user types it again for
    /// that server, because the board file asking is not the user asking.
    static func keyFor(station: String, host: String, prefix: String = targetPrefix,
                       trusted: [String] = []) -> (key: String, held: KeyHeld?, tied: String) {
        let key = fetch(station: station, prefix: prefix)
        if key.isEmpty { return ("", nil, "") }
        let tied = tiedTo(station: station, prefix: prefix)
        if !tied.isEmpty {
            return sameHost(tied, host) ? (key, nil, tied) : ("", .forAnotherHost, tied)
        }
        if trusted.contains(where: { sameHost(host, $0) }) { return (key, nil, "") }
        return ("", .notTied, "")
    }

    /// Where a VIDEO stream key is filed.
    ///
    /// By the platform, **not by the station name**. It used to be the station
    /// name, and that is the radio station's name: it can be changed, and it
    /// can be cleared by loading a saved setup. When it changed, the key was
    /// still in the keychain but nothing could find it any more, so it looked
    /// as though the app had forgotten it and the only way on air was to go
    /// and fetch a fresh one from the platform. Every single time.
    ///
    /// One entry per platform is also simply more useful: somebody who moves
    /// between YouTube and Facebook keeps both keys rather than overwriting
    /// one with the other.
    static func videoStation(server: String, host: String) -> String {
        server.isEmpty ? host : server
    }

    /// Every station a stream key is filed under, whatever it is called.
    static func stations(prefix: String = targetPrefix) -> [String] {
        if offline { return [] }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: C.appName,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        query[kSecReturnData as String] = false
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String,
                  account.hasPrefix(prefix) else { return nil }
            return String(account.dropFirst(prefix.count))
        }
    }

    /// The video stream key, carrying it over from wherever an older build
    /// left it. The carry happens once: the key is re-filed under the platform
    /// and the old entry removed, so nothing is left lying about under a name
    /// that no longer means anything.
    static func fetchVideoKey(server: String, host: String, stationName: String) -> String {
        if offline { return "" }
        let station = videoStation(server: server, host: host)
        let here = fetch(station: station)
        if !here.isEmpty { return here }

        // Only where the board still names the station it was filed under.
        // NOT by picking up whatever else is in the keychain: somebody with a
        // YouTube key who switches to Facebook would have the YouTube key
        // adopted as their Facebook one, and a guess that moves a key is a
        // guess that can lose it.
        guard !stationName.isEmpty, stationName != station else { return "" }
        let carried = fetch(station: stationName)
        guard !carried.isEmpty else { return "" }
        // Still tied to the server it was kept for, which moving it under a
        // new name does not change (Windows' `_carry_stream_key`), and still
        // waiting for a person when it was: a move is nobody saying yes.
        if store(station: station, key: carried, host: tiedTo(station: stationName),
                 confirmed: !unconfirmed(station: stationName)) {
            forget(station: stationName)
        }
        return carried
    }

    /// The key for one station, or an empty string. Never throws.
    static func fetch(station: String, prefix: String = targetPrefix) -> String {
        if offline { return "" }
        var query = base(account: target(for: station, prefix: prefix))
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Remove a station's key. True when there is no longer one there.
    @discardableResult
    static func forget(station: String, prefix: String = targetPrefix) -> Bool {
        if offline { return true }
        SecItemDelete(base(account: target(for: station, prefix: prefix)) as CFDictionary)
        // Deleting something that was never there is a success, not a failure:
        // what was asked for was that no key is kept, and none is.
        return fetch(station: station, prefix: prefix).isEmpty
    }

    /// A key as it may be shown or logged: enough to recognise, not to use.
    ///
    /// Never put a whole key on screen, in a status bar or in a spoken line. A
    /// presenter checking they pasted the right one needs the last few
    /// characters and nothing else.
    static func redact(_ key: String) -> String {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { return "not set" }
        if key.count <= 4 { return "set" }
        return "set, ending \(key.suffix(4))"
    }

    // ------------------------------------------------------------ the item ---

    /// A generic password under this app's own service name. One service, one
    /// account per secret, which is the shape Keychain Access displays most
    /// clearly.
    private static func base(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: C.appName,
            kSecAttrAccount as String: account,
        ]
    }
}

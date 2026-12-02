// Where a board may make this computer record.
//
// Windows 4.0.0 (`board.local_folder`, `network_folder`,
// `usable_record_folder`). A board is plain JSON that people send each other,
// and a recording folder naming somebody's server writes the show,
// microphone and all, to it. So a board's `record_folder` is used here only
// when it is a folder on THIS computer, or a network folder the user picked
// in Preferences here. Anything else is not used, the usual folder is, and the
// board's own field is never changed: a board shared through Dropbox is used
// on another computer as well, where the NAS is the user's own.
//
// **The Mac's version of a UNC path**, which is what Windows refuses:
//
//   * anything under `/net/` or `/Network/`, where autofs mounts an arbitrary
//     host's NFS export the moment the path is touched;
//   * a folder on a mounted volume that is not local (a NAS, a WebDAV disk);
//   * a `/Volumes/<name>` that is not mounted at all, because the share it
//     was on another computer is not something to create a folder in here;
//   * a URL (`smb://`, `afp://`), a path starting `//`, or a relative one,
//     none of which is a folder anybody records into.
//
// **All of it is decided from the string and the mounted volume list.** The
// board's own path is never looked at: asking a network folder whether it is
// there is the very thing that reaches the author's server.

import Foundation

enum RecordFolders {

    /// One mounted volume: where it is mounted, and whether it is on this
    /// computer. Injected by the checks, so they never depend on real mounts.
    struct Volume {
        let path: String
        let isLocal: Bool
    }

    /// The volumes mounted right now. Not the hidden ones.
    static func mountedVolumes() -> [Volume] {
        let keys: [URLResourceKey] = [.volumeIsLocalKey]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.map { url in
            let local = (try? url.resourceValues(forKeys: Set(keys)))?.volumeIsLocal ?? true
            return Volume(path: url.path, isLocal: local)
        }
    }

    /// A path in one spelling, from the string alone: the tilde expanded,
    /// empty and "." components dropped, ".." applied, no trailing slash.
    /// Never `standardizingPath`, which asks the file system.
    static func normal(_ value: String) -> String {
        let text = (value.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
            .expandingTildeInPath
        guard text.hasPrefix("/") else { return text }
        var parts: [String] = []
        for part in text.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(String(part))
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Whether `path` is `folder` or inside it, component by component.
    static func within(_ path: String, _ folder: String) -> Bool {
        if folder == "/" { return path.hasPrefix("/") }
        return path == folder || path.hasPrefix(folder + "/")
    }

    /// A scheme in front, `smb://` and the like.
    private static func isURL(_ text: String) -> Bool {
        guard let range = text.range(of: "://") else { return false }
        return !text[text.startIndex..<range.lowerBound].contains("/")
    }

    /// The folder if it is on this computer, normalised, or "".
    static func local(_ value: String?, volumes: [Volume]? = nil) -> String {
        let raw = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty || isURL(raw) || raw.hasPrefix("//") { return "" }
        let path = normal(raw)
        guard path.hasPrefix("/") else { return "" }
        for share in ["/net", "/Network"] where within(path, share) { return "" }
        let mounted = volumes ?? mountedVolumes()
        let holder = mounted
            .map { Volume(path: normal($0.path), isLocal: $0.isLocal) }
            .filter { within(path, $0.path) }
            .max { $0.path.count < $1.path.count }
        let parts = path.split(separator: "/")
        if parts.count >= 2, parts[0] == "Volumes" {
            // A volume that is not mounted, unless it is one of the links
            // macOS keeps there to the start up disk.
            let top = "/Volumes/\(parts[1])"
            if holder == nil || !within(holder!.path, top) {
                if !(holder?.path == "/" && startupLink(top)) { return "" }
            }
        }
        if let holder, !holder.isLocal { return "" }
        return path
    }

    /// `/Volumes/Macintosh HD` is a link to `/`, and is a folder on this
    /// computer. Reads the link in /Volumes only, which is a local folder,
    /// and never the board's path beyond it.
    static var startupLink: (String) -> Bool = { top in
        (try? FileManager.default.destinationOfSymbolicLink(atPath: top)) == "/"
    }

    /// A folder refused by `local` that names a network place this Mac can
    /// record into once the user has picked it: a network volume, a volume
    /// that is not mounted right now, or an autofs path. "" otherwise.
    static func network(_ value: String?, volumes: [Volume]? = nil) -> String {
        let raw = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty || isURL(raw) || raw.hasPrefix("//") { return "" }
        let path = normal(raw)
        // A whole path that `local` refused: under /Volumes, /net or
        // /Network, or on a volume that is not on this computer.
        guard path.hasPrefix("/"), local(raw, volumes: volumes).isEmpty else { return "" }
        return path
    }

    /// A network folder chosen in Preferences on this computer, or "".
    static func picked(_ value: String?, state: MachineState? = nil,
                       volumes: [Volume]? = nil) -> String {
        let share = network(value, volumes: volumes)
        if share.isEmpty { return "" }
        let chosen = (state ?? MachineState.load()).recordFolders
        return chosen.contains { normal($0) == share } ? share : ""
    }

    /// The board's recording folder if THIS computer may record there, or
    /// nil for the usual folder. Windows' `usable_record_folder`.
    static func usable(_ value: String?, state: MachineState? = nil,
                       volumes: [Volume]? = nil) -> String? {
        let here = local(value, volumes: volumes)
        if !here.isEmpty { return here }
        let share = picked(value, state: state, volumes: volumes)
        return share.isEmpty ? nil : share
    }

    /// Note a network folder chosen in Preferences, so boards may use it.
    @discardableResult
    static func remember(_ value: String?, volumes: [Volume]? = nil,
                         configDir: String = Board.configDir()) -> Bool {
        let share = network(value, volumes: volumes)
        if share.isEmpty { return false }
        var state = MachineState.load(configDir: configDir)
        var chosen = state.recordFolders
        if chosen.contains(where: { normal($0) == share }) { return true }
        chosen.append(share)
        state.recordFolders = chosen
        return state.save(configDir: configDir)
    }

    /// Has this computer already said it will not record to that folder.
    static func said(_ value: String, state: MachineState? = nil) -> Bool {
        let key = normal(value)
        return (state ?? MachineState.load()).recordFoldersSaid.contains { normal($0) == key }
    }

    /// Write down that it was said, so it is said once per folder.
    @discardableResult
    static func noteSaid(_ value: String, configDir: String = Board.configDir()) -> Bool {
        var state = MachineState.load(configDir: configDir)
        var list = state.recordFoldersSaid
        if list.contains(where: { normal($0) == normal(value) }) { return true }
        list.append(value)
        state.recordFoldersSaid = list
        return state.save(configDir: configDir)
    }

    /// Windows' sentence, word for word. Never the path itself: it is the
    /// board author's text, and read aloud it is a run of slashes.
    static let notUsedSentence = "This board records to a folder this computer does not "
        + "use, so your recordings go to your usual folder. The board keeps its own "
        + "folder for the computer it came from"

    /// Preferences, when the folder typed is neither on this computer nor a
    /// network folder. Windows' sentence with the Mac's label and button.
    static let notAFolderSentence = "Where recordings go has to be a whole folder path, "
        + "such as one picked with Browse, so it was not changed"
}

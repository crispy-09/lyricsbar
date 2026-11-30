// What LyricsBar keeps on disk so it doesn't have to ask the server again (all under ~/.touchbar-lyrics):
//   covers/    album covers
//   library/   the server's last answer for playlists, albums, artists and Liked Songs (shown when it can't be reached)
//   songs/     downloaded songs (playlists, albums, Liked Songs) and the songs fetched ahead of playback
// Nothing here contains the login: files are named by a hash of the item's id, and URLs are never stored.
import AppKit
import SwiftUI
import CryptoKit

func md5Name(_ s: String) -> String { Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

func folderSize(_ dir: String) -> Int {
    let fm = FileManager.default
    return (try? fm.contentsOfDirectory(atPath: dir))?.reduce(0) {
        $0 + (((try? fm.attributesOfItem(atPath: dir + "/" + $1))?[.size] as? NSNumber)?.intValue ?? 0)
    } ?? 0
}
func byteText(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

// MARK: - Covers

enum CoverDisk {
    static let dir = home + "/covers"
    static let limit = 400 << 20

    /// (cover id, size) of a Subsonic cover URL; nil for anything else.
    static func parts(_ url: URL) -> (id: String, size: Int)? {
        guard url.path.hasSuffix("/rest/getCoverArt"),
              let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = q.first(where: { $0.name == "id" })?.value, !id.isEmpty else { return nil }
        return (id, Int(q.first(where: { $0.name == "size" })?.value ?? "") ?? 0)
    }
    static func file(_ id: String, _ size: Int) -> String { dir + "/" + md5Name(id) + "_\(size)" }

    /// The picture behind `url`: from disk if it was fetched before, otherwise from the server (and then kept).
    static func data(_ url: URL, plain: Bool = false) async -> Data? {
        let path = plain ? nil : parts(url).map { file($0.id, $0.size) }
        if let path, let d = FileManager.default.contents(atPath: path), !d.isEmpty { return d }
        var req = URLRequest(url: url, timeoutInterval: 20)
        if !plain { req.setValue(Subsonic.userAgent, forHTTPHeaderField: "User-Agent") }
        guard let (d, r) = try? await URLSession.shared.data(for: req), !d.isEmpty else { return nil }
        if let h = r as? HTTPURLResponse, h.statusCode != 200 { return nil }
        // a cover the server doesn't have comes back as an error document, not a picture
        if let m = r.mimeType, !m.hasPrefix("image/") { return nil }
        if let path {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        return d
    }

    /// Oldest files go once the folder is over its limit (run at launch, off the main thread).
    static func prune() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
        var all: [(path: String, size: Int, date: Date)] = names.compactMap {
            let p = dir + "/" + $0
            guard let a = try? fm.attributesOfItem(atPath: p) else { return nil }
            return (p, (a[.size] as? NSNumber)?.intValue ?? 0, a[.modificationDate] as? Date ?? .distantPast)
        }
        var total = all.reduce(0) { $0 + $1.size }
        guard total > limit else { return }
        all.sort { $0.date < $1.date }
        for f in all where total > limit * 3 / 4 { try? fm.removeItem(atPath: f.path); total -= f.size }
    }
    static func clear() { try? FileManager.default.removeItem(atPath: dir) }
}

// MARK: - Library answers

enum LibraryDisk {
    static let dir = home + "/library"
    /// Read-only lists worth having without the server.
    static let endpoints: Set<String> = ["getPlaylists", "getPlaylist", "getAlbumList2", "getAlbum", "getArtists",
                                         "getArtist", "getStarred2"]
    static func file(_ endpoint: String, _ params: [(String, String)]) -> String? {
        guard endpoints.contains(endpoint), !params.contains(where: { $0.1 == "random" }) else { return nil }
        return dir + "/" + md5Name(endpoint + "?" + params.map { $0.0 + "=" + $0.1 }.joined(separator: "&")) + ".json"
    }
    static func write(_ d: Data, _ path: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
    /// When the server last failed to answer: the next lists don't wait the full timeout for it again.
    static var lastFailure = Date.distantPast
    static func clear() { try? FileManager.default.removeItem(atPath: dir) }
}

// MARK: - Playback log

/// Stalls and failed streams, to tell a slow connection from a bug: ~/.touchbar-lyrics/playback.log
/// (song names only, last 300 lines).
enum PlayLog {
    static let path = home + "/playback.log"
    private static let q = DispatchQueue(label: "playlog")
    static func note(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = f.string(from: Date()) + "  " + s
        q.async {
            var lines = (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            lines.append(line)
            try? (lines.suffix(300).joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

/// Notices when the main thread stops answering (the bar and the windows look frozen). Each time, playback.log gets
/// how long it lasted and what the app last started, and `hang.txt` gets where the main thread was waiting.
enum Watchdog {
    /// What the main thread last started (main thread only).
    static var crumb = "" { didSet { lock.lock(); shown = crumb; lock.unlock() } }
    private static let lock = NSLock()
    private static var shown = "", beat = Date()
    static func start() {
        let t = Timer(timeInterval: 0.25, repeats: true) { _ in lock.lock(); beat = Date(); lock.unlock() }
        RunLoop.main.add(t, forMode: .common)
        let th = Thread {
            var last = Date(), stuck: Date?, sampled = Date.distantPast
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                let now = Date()
                lock.lock(); let b = beat, c = shown; lock.unlock()
                // the Mac slept (this thread stopped too): not a hang
                if now.timeIntervalSince(last) > 2 { last = now; stuck = nil; lock.lock(); beat = now; lock.unlock(); continue }
                last = now
                let quiet = now.timeIntervalSince(b)
                if stuck == nil, quiet > 1.5 {
                    stuck = b
                    if now.timeIntervalSince(sampled) > 300 {
                        sampled = now
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                        p.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "2", "-file", home + "/hang.txt"]
                        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                        try? p.run()
                    }
                } else if let s = stuck, quiet < 1 {
                    stuck = nil
                    PlayLog.note(String(format: "the bar didn't respond for %.1f s (after: %@)", b.timeIntervalSince(s), c.isEmpty ? "-" : c))
                }
            }
        }
        th.name = "watchdog"; th.qualityOfService = .utility; th.start()
    }
}

// MARK: - Songs

/// Songs on disk. A song that belongs to a downloaded playlist, album or Liked Songs stays until that download is
/// removed. Any other song here was fetched ahead of playback (the next songs of the queue) and is dropped, least
/// recently played first, once those take more than `songCacheMB`.
/// Used from the main thread only.
final class Offline: ObservableObject {
    static let shared = Offline()
    static let dir = home + "/songs"
    static let indexPath = dir + "/index.json"

    struct Entry: Codable { var file: String; var bytes: Int; var used: Double }
    struct Group: Codable, Identifiable {
        var kind: String           // "playlist", "album" or "liked"
        var key: String            // its id on the server ("liked" for Liked Songs)
        var name: String
        var songs: [String]
        var id: String { kind + "|" + key }
    }
    private struct Saved: Codable { var files: [String: Entry]; var groups: [Group] }
    enum Status: Equatable { case none, loading(Int, Int), done }

    private(set) var files: [String: Entry] = [:]
    private(set) var groups: [Group] = []
    private var pinned = Set<String>()
    private var queue: [String] = []                              // song ids waiting; the first one is next
    private var running: [String: URLSessionDownloadTask] = [:]
    private var failed: [String: Date] = [:]
    private var wanted: [String: Date] = [:]                      // asked for by the player (the next songs), and when
    private var held = Set<String>()                              // stopped to leave the connection to the player
    private var resume: [String: Data] = [:]                      // where a stopped download carries on from
    private var timer: Timer?
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 4
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 1800
        return URLSession(configuration: c)
    }()

    init() {
        if let d = FileManager.default.contents(atPath: Self.indexPath), let s = try? JSONDecoder().decode(Saved.self, from: d) {
            files = s.files.filter { FileManager.default.fileExists(atPath: Self.dir + "/" + $0.value.file) }
            groups = s.groups
        }
        pinned = Set(groups.flatMap(\.songs))
        // files the index doesn't know (a download cut off by a quit)
        let known = Set(files.values.map(\.file) + ["index.json"])
        DispatchQueue.global(qos: .utility).async {
            for n in (try? FileManager.default.contentsOfDirectory(atPath: Self.dir)) ?? [] where !known.contains(n) {
                try? FileManager.default.removeItem(atPath: Self.dir + "/" + n)
            }
            CoverDisk.prune()
        }
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.retry() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.sync() }
        DispatchQueue.main.async { [weak self] in self?.retry() }
    }

    // MARK: reading

    func has(_ id: String) -> Bool { files[id] != nil }
    /// Debug (`offline stream`): play everything from the server until the app restarts, as if no file were here.
    var debugStream = false
    func localURL(_ id: String) -> URL? { debugStream ? nil : files[id].map { URL(fileURLWithPath: Self.dir + "/" + $0.file) } }
    /// The file is being played: it counts as recently used.
    func touch(_ id: String) {
        guard files[id] != nil else { return }
        files[id]?.used = Date().timeIntervalSince1970
        saveSoon()
    }
    func status(_ kind: String, _ key: String) -> Status {
        guard let g = groups.first(where: { $0.kind == kind && $0.key == key }) else { return .none }
        let have = g.songs.reduce(0) { $0 + (files[$1] != nil ? 1 : 0) }
        return have >= g.songs.count ? .done : .loading(have, g.songs.count)
    }
    var downloadedBytes: Int { files.reduce(0) { $0 + (pinned.contains($1.key) ? $1.value.bytes : 0) } }
    var cachedBytes: Int { files.reduce(0) { $0 + (pinned.contains($1.key) ? 0 : $1.value.bytes) } }
    func bytes(of g: Group) -> Int { Set(g.songs).reduce(0) { $0 + (files[$1]?.bytes ?? 0) } }
    var waiting: Int { queue.count + running.count }

    // MARK: downloads

    func download(kind: String, key: String, name: String, songs: [String]) {
        guard !songs.isEmpty else { return }
        objectWillChange.send()
        groups.removeAll { $0.kind == kind && $0.key == key }
        groups.append(Group(kind: kind, key: key, name: name, songs: songs))
        regroup()
    }
    /// The list of a downloaded playlist/album changed on the server (no-op for anything not downloaded).
    func update(kind: String, key: String, songs: [String]) {
        guard let i = groups.firstIndex(where: { $0.kind == kind && $0.key == key }), groups[i].songs != songs, !songs.isEmpty else { return }
        objectWillChange.send()
        groups[i].songs = songs
        regroup()
    }
    func remove(kind: String, key: String) {
        objectWillChange.send()
        groups.removeAll { $0.kind == kind && $0.key == key }
        regroup()
    }
    private func regroup() {
        pinned = Set(groups.flatMap(\.songs))
        var seen = Set(queue)
        for g in groups { for s in g.songs where files[s] == nil && running[s] == nil && seen.insert(s).inserted { queue.append(s) } }
        // no longer wanted by any download: stop waiting for it (a song fetched ahead for playback is at the front)
        let ahead = Set(queue.prefix(3))
        queue.removeAll { !pinned.contains($0) && !ahead.contains($0) }
        save(); prune(); pump()
    }

    /// Fetch this song ahead of playback. True while it's on its way (false: it's here, switched off, or it failed).
    @discardableResult
    func want(_ id: String) -> Bool {
        guard files[id] == nil, cfg.songCacheMB > 0 || pinned.contains(id) else { return false }
        if let f = failed[id], Date().timeIntervalSince(f) < 120 { return false }
        wanted[id] = Date()
        if running[id] == nil { pump() }
        return true
    }

    /// A file that wouldn't play.
    func discard(_ id: String) {
        guard let e = files[id] else { return }
        objectWillChange.send()
        try? FileManager.default.removeItem(atPath: Self.dir + "/" + e.file)
        files[id] = nil
        failed[id] = Date()
        save()
    }

    func clearCache() {
        objectWillChange.send()
        for (id, e) in files where !pinned.contains(id) {
            try? FileManager.default.removeItem(atPath: Self.dir + "/" + e.file)
            files[id] = nil
        }
        save()
    }
    func removeAllDownloads() {
        objectWillChange.send()
        groups = []
        regroup()
    }

    /// The player comes first: a song that is streaming while two downloads run gets too little of a slow
    /// connection, the music cuts out, and the bar freezes with it (AVFoundation waits for the song's data on the
    /// main thread). `level` is `StreamPlayer.networkUse`: 0 = downloads may run, 1 = only the songs the player
    /// asked for, 2 = nothing. A download that has to stop carries on later from where it was.
    private var level = 0
    /// Debug (`offline hold` / `offline go`): stop all downloads as if the player needed the whole connection.
    var debugHold = false
    func yield(_ l: Int) {
        let l = debugHold ? 2 : l
        guard l != level else { return }
        level = l
        for id in Array(running.keys) where !allowed(id) { hold(id) }
        pump()
    }
    private func isWanted(_ id: String) -> Bool { wanted[id].map { Date().timeIntervalSince($0) < 30 } ?? false }
    private func allowed(_ id: String) -> Bool { level == 0 || (level == 1 && isWanted(id)) }
    private func hold(_ id: String) {
        guard let t = running[id], held.insert(id).inserted else { return }
        t.cancel { [weak self] d in
            DispatchQueue.main.async {
                guard let self, let d else { return }
                if self.resume.count > 6 { self.resume.removeAll() }
                self.resume[id] = d
            }
        }
    }
    /// Debug (`offline test` / `offline untest`): a download named Test of the given songs, and its removal.
    func debugTest(_ ids: [String]?) {
        if let ids { download(kind: "album", key: "debug-test", name: "Test", songs: ids) } else { remove(kind: "album", key: "debug-test") }
    }
    var debugState: String {
        "files=\(files.count) downloaded=\(byteText(downloadedBytes)) ahead=\(byteText(cachedBytes)) queue=\(queue.count) running=\(running.count) level=\(level) held=\(held.count) failed=\(failed.count)\n"
            + groups.map { "\($0.kind) \($0.name): \(status($0.kind, $0.key))" }.joined(separator: "\n")
    }

    private func pump() {
        wanted = wanted.filter { Date().timeIntervalSince($0.value) < 30 }
        guard level < 2 else { return }
        // what the player is waiting for doesn't queue behind the downloads
        for id in wanted.keys where files[id] == nil && running[id] == nil && !held.contains(id) { start(id) }
        guard level == 0 else { return }
        while running.count < 2, !queue.isEmpty {
            let id = queue.removeFirst()
            if files[id] != nil || running[id] != nil { continue }
            start(id)
        }
    }

    private func start(_ id: String) {
        guard let u = Subsonic.streamURL(id) else { return }
        var req = URLRequest(url: u)
        req.setValue(Subsonic.userAgent, forHTTPHeaderField: "User-Agent")
        let part = Self.dir + "/" + md5Name(id) + ".part"
        let done: @Sendable (URL?, URLResponse?, Error?) -> Void = { [weak self] tmp, resp, err in
            // the temporary file is gone when this returns: move it now
            var ok = false
            if let tmp {
                try? FileManager.default.createDirectory(atPath: Self.dir, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(atPath: part)
                ok = (try? FileManager.default.moveItem(at: tmp, to: URL(fileURLWithPath: part))) != nil
            }
            let code = (err as NSError?)?.code
            DispatchQueue.main.async { self?.finished(id, part: ok ? part : nil, resp, code) }
        }
        let task = resume.removeValue(forKey: id).map { session.downloadTask(withResumeData: $0, completionHandler: done) }
            ?? session.downloadTask(with: req, completionHandler: done)
        running[id] = task
        began[id] = Date()
        task.resume()
        objectWillChange.send()
    }

    private static let extensions = ["mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "aiff", "aif", "mp4", "caf", "wv", "ape"]
    private static let mimes = ["audio/mpeg": "mp3", "audio/mp3": "mp3", "audio/flac": "flac", "audio/x-flac": "flac",
                                "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/aac": "aac", "audio/ogg": "ogg",
                                "audio/opus": "opus", "audio/wav": "wav", "audio/x-wav": "wav", "audio/aiff": "aiff",
                                "audio/x-aiff": "aiff"]

    private var began: [String: Date] = [:]
    private func finished(_ id: String, part: String?, _ resp: URLResponse?, _ errorCode: Int?) {
        running[id] = nil
        let took = began.removeValue(forKey: id).map { Date().timeIntervalSince($0) } ?? 0
        objectWillChange.send()
        let fm = FileManager.default
        if held.remove(id) != nil {
            // stopped for the player, not a failure: back to the front of the line
            if let part { try? fm.removeItem(atPath: part) }
            if pinned.contains(id), !queue.contains(id) { queue.insert(id, at: 0) }
            pump()
            return
        }
        defer { pump() }
        let size = part.flatMap { ((try? fm.attributesOfItem(atPath: $0))?[.size] as? NSNumber)?.intValue } ?? 0
        let mime = (resp?.mimeType ?? "").lowercased()
        // the server reports problems (no such song, login refused) as a small document with HTTP 200
        let good = part != nil && [200, 206].contains((resp as? HTTPURLResponse)?.statusCode ?? 0) && size > 2000
            && !mime.contains("json") && !mime.contains("xml") && !mime.contains("html")
        guard good, let part else {
            if let part { try? fm.removeItem(atPath: part) }
            failed[id] = Date()
            if errorCode != NSURLErrorCancelled {
                PlayLog.note("couldn't fetch a song: " + (errorCode.map { "network error \($0)" }
                    ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0), \(mime.isEmpty ? "no type" : mime), \(byteText(size))") + String(format: " after %.0f s", took))
            }
            return
        }
        var ext = ((resp?.suggestedFilename ?? "") as NSString).pathExtension.lowercased()
        if !Self.extensions.contains(ext) { ext = Self.mimes[mime] ?? "mp3" }
        let name = md5Name(id) + "." + ext
        try? fm.removeItem(atPath: Self.dir + "/" + name)
        guard (try? fm.moveItem(atPath: part, toPath: Self.dir + "/" + name)) != nil else { failed[id] = Date(); return }
        files[id] = Entry(file: name, bytes: size, used: Date().timeIntervalSince1970)
        // how fast the server delivers, next to the stalls in the same log
        if took > 0.2 { PlayLog.note(String(format: "fetched a song: %@ in %.0f s (%@/s)", byteText(size), took, byteText(Int(Double(size) / took)))) }
        failed[id] = nil
        save()
        if !pinned.contains(id) { prune() }
    }

    /// Songs fetched ahead that no download holds: the least recently played go once they're over the limit.
    private func prune() {
        let limit = max(0, cfg.songCacheMB) << 20
        let now = Date().timeIntervalSince1970
        var loose = files.filter { !pinned.contains($0.key) }.sorted { $0.value.used < $1.value.used }
        var total = loose.reduce(0) { $0 + $1.value.bytes }
        guard total > limit else { return }
        objectWillChange.send()
        while total > limit, let f = loose.first {
            loose.removeFirst()
            if now - f.value.used < 600 { continue }        // may be the song playing or about to
            try? FileManager.default.removeItem(atPath: Self.dir + "/" + f.value.file)
            files[f.key] = nil
            total -= f.value.bytes
        }
        save()
    }

    /// Downloads that failed (the server was away) are tried again.
    private func retry() {
        let now = Date()
        var seen = Set(queue)
        for id in pinned where files[id] == nil && running[id] == nil && !seen.contains(id) {
            if let f = failed[id], now.timeIntervalSince(f) < 300 { continue }
            seen.insert(id); queue.append(id)
        }
        pump()
        if now.timeIntervalSince(lastSync) > 6 * 3600 { sync() }
    }

    /// Follow what changed on the server: songs added to a downloaded playlist (or liked) are downloaded too,
    /// removed ones are let go.
    private var lastSync = Date()
    func sync() {
        lastSync = Date()
        for g in groups {
            Task {
                let songs: [SSong]?
                switch g.kind {
                case "playlist": songs = try? await Subsonic.playlist(g.key).1
                case "album": songs = try? await Subsonic.albumDetail(g.key).1
                default: songs = try? await Subsonic.starred()
                }
                guard let ids = songs?.map(\.id) else { return }
                await MainActor.run { self.update(kind: g.kind, key: g.key, songs: ids) }
            }
        }
    }

    private var savePending = false
    private func saveSoon() {
        guard !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.savePending = false; self?.save() }
    }
    private func save() {
        guard let d = try? JSONEncoder().encode(Saved(files: files, groups: groups)) else { return }
        try? FileManager.default.createDirectory(atPath: Self.dir, withIntermediateDirectories: true)
        try? d.write(to: URL(fileURLWithPath: Self.indexPath), options: .atomic)
    }
}

// MARK: - Library button

/// Download / downloading 12 of 80 / downloaded (click to remove), for a playlist, an album or Liked Songs.
struct DownloadButton: View {
    let kind: String, key: String, name: String
    let songs: [SSong]
    @ObservedObject var off = Offline.shared
    var body: some View {
        let st = off.status(kind, key)
        Group {
            switch st {
            case .none:
                Button { off.download(kind: kind, key: key, name: name, songs: songs.map(\.id)) } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
                .disabled(songs.isEmpty)
                .help("Keep these songs on this Mac: they play without the server")
            case .loading(let have, let all):
                Menu {
                    Button("Cancel and Remove Download", role: .destructive) { off.remove(kind: kind, key: key) }
                } label: {
                    Label("\(have) of \(all)", systemImage: "arrow.down.circle.dotted")
                }
                .fixedSize()
            case .done:
                Menu {
                    Button("Remove Download", role: .destructive) { off.remove(kind: kind, key: key) }
                } label: {
                    Label("Downloaded", systemImage: "checkmark.circle.fill")
                }
                .fixedSize()
            }
        }
        // the list as the server has it now: new songs of a downloaded playlist are fetched too
        .onChange(of: songs.map(\.id)) { _, ids in off.update(kind: kind, key: key, songs: ids) }
    }
}

/// Settings → General → Storage.
struct StorageSection: View {
    @ObservedObject var store = ConfigStore.shared
    @ObservedObject var off = Offline.shared
    @State private var covers = 0
    @State private var library = 0
    var body: some View {
        Section("Storage") {
            Picker("Fetch the next songs ahead", selection: $store.c.songCacheMB) {
                Text("Off").tag(0)
                Text("Keep up to 500 MB").tag(500)
                Text("Keep up to 1 GB").tag(1000)
                Text("Keep up to 2 GB").tag(2000)
                Text("Keep up to 5 GB").tag(5000)
                Text("Keep up to 10 GB").tag(10000)
            }
            Text("While a song plays, the next ones in the queue are saved to this Mac, so a slow or dropped connection doesn\u{2019}t interrupt them. Songs you played longest ago are removed first.")
                .font(.caption).foregroundStyle(.secondary)
            row("Songs fetched ahead", off.cachedBytes) { off.clearCache() }
            row("Album covers and lists", covers + library) {
                CoverDisk.clear(); LibraryDisk.clear(); measure()
            }
            if off.groups.isEmpty {
                LabeledContent("Downloads") { Text("None. Use Download on a playlist, an album or Liked Songs.").foregroundStyle(.secondary) }
            } else {
                LabeledContent("Downloads") {
                    HStack {
                        Text(byteText(off.downloadedBytes) + (off.waiting > 0 ? " · \(off.waiting) songs to go" : "")).foregroundStyle(.secondary)
                        Button("Remove All") { off.removeAllDownloads() }
                    }
                }
                ForEach(off.groups) { g in
                    HStack {
                        Image(systemName: g.kind == "album" ? "square.stack" : g.kind == "liked" ? "heart" : "music.note.list")
                            .foregroundStyle(.secondary).frame(width: 22)
                        Text(g.name)
                        Spacer()
                        Text(status(g)).foregroundStyle(.secondary)
                        Button("Remove") { off.remove(kind: g.kind, key: g.key) }
                    }
                }
            }
        }
        .onAppear { measure() }
    }
    func status(_ g: Offline.Group) -> String {
        switch off.status(g.kind, g.key) {
        case .loading(let have, let all): return "\(have) of \(all) songs · " + byteText(off.bytes(of: g))
        default: return "\(g.songs.count) songs · " + byteText(off.bytes(of: g))
        }
    }
    func row(_ title: String, _ bytes: Int, clear: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            HStack {
                Text(byteText(bytes)).foregroundStyle(.secondary)
                Button("Clear", action: clear).disabled(bytes == 0)
            }
        }
    }
    func measure() {
        DispatchQueue.global(qos: .utility).async {
            let c = folderSize(CoverDisk.dir), l = folderSize(LibraryDisk.dir)
            DispatchQueue.main.async { covers = c; library = l }
        }
    }
}

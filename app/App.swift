// Mantra Proxy: folders in, HD proxies out (FFmpeg), attached in DaVinci Resolve. Nothing starts until Play is pressed.
import AppKit
import SwiftUI

let VERSION = 6
let APP_NAME = "Mantra Proxy"

struct Clip: Identifiable {
    var id: String { path }
    let path: String
    var state = "waiting"          // waiting copying queued checking making ready failed stopped
    var dur = 0.0, percent = 0.0, left = 0.0, fps = 0.0
    var why = "", batch = false, proxy = ""
    var name: String { (path as NSString).lastPathComponent }
    var busy: Bool { state == "making" || state == "checking" }
}

struct Folder: Identifiable {
    var id: String { path }
    let path: String
    var only: [String]?            // single videos chosen from this folder; nil = the whole folder
    var exists = true, scanned = false
    var clips: [Clip] = []
    var name: String { (path as NSString).lastPathComponent }
    var volume: String {
        let c = path.split(separator: "/")
        return c.count > 1 && c[0] == "Volumes" ? String(c[1]) : "Mac"
    }
}

final class Model: ObservableObject {
    static let shared = Model()
    static let formats = [("h264half", "H.264 8 bit 4:2:0 Half Res 1080p"), ("h264", "H.264 8 bit 4:2:0 1080p"),
                          ("h265", "H.265 10 bit 4:2:0 1080p"), ("prores", "ProRes 422 10 bit 4:2:2 1080p")]
    static let about = ["h264half": "Smallest files, a quarter of the HD picture, for a slow disk", "h264": "HD, small files, plays easily, the usual choice",
                        "h265": "HD in 10 bit, small files, better for colours", "prores": "HD in 10 bit, very large files, the best picture"]
    @Published var folders: [Folder]
    @Published var selected = Set<String>()
    @Published var closed = Set<String>()
    @Published var format: String { didSet { UserDefaults.standard.set(format, forKey: "format") } }
    @Published var target: String { didSet { UserDefaults.standard.set(target, forKey: "target") } }   // "" = ProxyMedia on the proxy drive
    @Published var drive = ""          // the folder in use, empty when it is not there
    @Published var free = 0.0
    @Published var live: [String: Clip] = [:]          // what this window knows better than the last scan
    @Published var queue: [String] = []
    @Published var note = ""
    var rates: [String: Double] = [:]
    var running: [String: Process] = [:]
    var armed = Set<String>()
    var tcs: [String: String] = [:]                    // start timecodes given by the Resolve script
    var scanning = false, again = false
    var awake: NSObjectProtocol?

    init() {
        let d = UserDefaults.standard
        format = d.string(forKey: "format") ?? "h264"
        target = d.string(forKey: "target") ?? ""
        let only = d.dictionary(forKey: "only") as? [String: [String]] ?? [:]
        folders = (d.stringArray(forKey: "folders") ?? []).map { Folder(path: $0, only: only[$0]) }
    }

    // MARK: engine
    func engine(_ args: [String]) -> Process {
        let p = Process()
        let py = ["/opt/homebrew/bin/python3", "/usr/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/python3"
        p.executableURL = URL(fileURLWithPath: py)
        p.arguments = [Bundle.main.path(forResource: "mantra_proxy", ofType: "py") ?? ""] + args
        var e = ProcessInfo.processInfo.environment
        let h = NSHomeDirectory()
        e["PATH"] = "\(h)/bin:\(h)/.local/bin:/opt/homebrew/bin:/usr/local/bin:\(h)/.pyenv/shims:/usr/bin:/bin:/usr/sbin:/sbin"
        e["PYTHONUNBUFFERED"] = "1"
        if !target.isEmpty { e["MANTRA_PROXY_TARGET"] = target }
        p.environment = e
        return p
    }

    /// runs the engine in the background; every line and then the end arrive on the main thread
    @discardableResult
    func run(_ args: [String], line: @escaping (String) -> Void, end: @escaping (Int32) -> Void) -> Process? {
        let p = engine(args), out = Pipe()
        p.standardOutput = out; p.standardError = out
        do { try p.run() } catch { note = "The engine did not start: \(error.localizedDescription)"; return nil }
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = Data()
            while true {
                let d = out.fileHandleForReading.availableData
                if d.isEmpty { break }
                buf.append(d)
                while let i = buf.firstIndex(of: 10) {
                    let s = String(decoding: buf[buf.startIndex..<i], as: UTF8.self)
                    buf = Data(buf[buf.index(after: i)...])
                    DispatchQueue.main.async { line(s) }
                }
            }
            p.waitUntilExit()
            let rest = String(decoding: buf, as: UTF8.self), code = p.terminationStatus
            DispatchQueue.main.async { if !rest.isEmpty { line(rest) }; end(code) }
        }
        return p
    }

    static func json(_ s: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
    }
    static func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }

    // MARK: scan
    func scan() {
        if scanning { again = true; return }
        scanning = true
        var got: [String: Any]?
        let p = run(["--scan"] + folders.flatMap { $0.only ?? [$0.path] }, line: { got = Model.json($0) ?? got }, end: { [self] _ in
            scanning = false
            if let g = got { take(g) }
            if again { again = false; scan() }
        })
        if p == nil { scanning = false }
    }

    func take(_ g: [String: Any]) {
        drive = g["drive"] as? String ?? ""
        free = Model.num(g["free"])
        rates = (g["rates"] as? [String: Any] ?? [:]).mapValues { Model.num($0) }
        var got: [String: [String: Any]] = [:]
        for f in g["folders"] as? [[String: Any]] ?? [] { if let p = f["folder"] as? String { got[p] = f } }
        for i in folders.indices {
            let parts = (folders[i].only ?? [folders[i].path]).compactMap { got[$0] }
            if parts.isEmpty { continue }                       // added after this scan began
            folders[i].exists = parts.contains { $0["exists"] as? Bool ?? true }
            folders[i].scanned = true
            folders[i].clips = parts.flatMap { $0["clips"] as? [[String: Any]] ?? [] }.map { c in
                Clip(path: c["path"] as? String ?? "", state: c["state"] as? String ?? "waiting", dur: Model.num(c["dur"]),
                     percent: Model.num(c["percent"]), left: Model.num(c["left_s"]), batch: c["batch"] as? Bool ?? false, proxy: c["proxy"] as? String ?? "")
            }
        }
        for f in folders where armed.contains(f.path) {     // a watch folder: new files join by themselves
            for c in f.clips where c.state == "waiting" && !c.batch && live[c.path] == nil { enqueue(c.path) }
        }
        pump()
    }

    // MARK: state shown
    func shown(_ c: Clip) -> Clip {
        if var l = live[c.path] { l.dur = c.dur; return l }
        if queue.contains(c.path) { var q = c; q.state = "queued"; return q }
        return c
    }
    func clips(_ f: Folder) -> [Clip] { f.clips.map(shown) }
    func active(_ f: Folder) -> Bool { armedBusy(f) || clips(f).contains { $0.busy || $0.state == "queued" } }
    private func armedBusy(_ f: Folder) -> Bool { armed.contains(f.path) && clips(f).contains { $0.state != "ready" && $0.state != "failed" && $0.state != "stopped" } }
    var all: [Clip] { var s = Set<String>(); return folders.flatMap(clips).filter { s.insert($0.path).inserted } }
    var batchRuns: Bool { folders.contains { $0.clips.contains { $0.batch } } }
    var anyActive: Bool { folders.contains(where: active) }

    func status(_ f: Folder) -> String {
        if !f.exists { return "Not connected" }
        if !f.scanned { return "Reading" }
        let c = clips(f), done = c.filter { $0.state == "ready" }.count
        if c.isEmpty { return "No video" }
        if done == c.count { return c.count == 1 ? "Completed" : "Completed (\(done))" }
        if c.contains(where: \.busy) { return "Processing (\(min(done + 1, c.count))/\(c.count))" }
        if c.contains(where: { $0.state == "failed" }) { return "Failed" }
        if c.contains(where: { $0.state == "queued" || $0.batch }) { return "Next in line" }
        if c.contains(where: { $0.state == "stopped" }) { return "Stopped (\(done)/\(c.count))" }
        return "Waiting"
    }
    func status(_ c: Clip) -> String {
        switch c.state {
        case "making": return "\(Int(c.percent))%  \(clock(c.left))"
        case "checking": return "Checking"
        case "queued": return "Next in line"
        case "ready": return "Completed"
        case "failed": return "Failed"
        case "stopped": return "Stopped"
        case "copying": return "Still copying"
        default: return c.batch ? "Next in line" : "Waiting"
        }
    }
    func clock(_ s: Double) -> String {
        let n = max(0, Int(s))
        return n >= 3600 ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) : String(format: "%d:%02d", n / 60, n % 60)
    }
    var required: Double { all.filter { $0.state != "ready" }.reduce(0) { $0 + $1.dur } * (rates[format] ?? 0) / 8e9 }

    /// (title, fraction, fps, seconds left) of everything that was asked for
    var overall: (String, Double, Double, Double) {
        var seen = Set<String>()
        let set = folders.flatMap { f in clips(f).filter { armed.contains(f.path) || $0.busy || $0.state == "queued" || f.clips.contains { $0.batch } } }
            .filter { seen.insert($0.path).inserted }
        let now = set.filter(\.busy)
        guard !now.isEmpty else {
            if !queue.isEmpty { return ("Waiting", 0, 0, 0) }
            let c = all, done = c.filter { $0.state == "ready" }.count
            if !c.isEmpty && done == c.count { return ("All \(done) proxies are completed", 1, 0, 0) }
            return (c.isEmpty ? "Idle" : "Idle, \(done) of \(c.count) proxies are completed", 0, 0, 0)
        }
        let total = max(set.reduce(0) { $0 + $1.dur }, 0.001)
        let done = set.reduce(0) { $0 + ($1.state == "ready" ? $1.dur : $1.dur * $1.percent / 100) }
        let speed = now.reduce(0.0) { $0 + ($1.left > 0 ? $1.dur * (100 - $1.percent) / 100 / $1.left : 0) }
        let ready = set.filter { $0.state == "ready" }.count
        return ("Processing \(ready + 1) of \(set.count):  " + now.map(\.name).joined(separator: ", "),
                done / total, now.reduce(0) { $0 + $1.fps }, speed > 0 ? (total - done) / speed : 0)
    }

    // MARK: play and stop
    func enqueue(_ path: String) {
        if running[path] == nil && !queue.contains(path) { live[path] = nil; queue.append(path) }
    }
    func play(_ f: Folder) {
        note = ""
        armed.insert(f.path)
        let c = clips(f), todo = c.filter { $0.state != "ready" }
        // everything is made already: check again and attach in Resolve
        for x in (todo.isEmpty ? c : todo) where !x.batch && x.state != "copying" { enqueue(x.path) }
        pump()
    }
    func play(_ c: Clip) { note = ""; enqueue(c.path); pump() }
    /// folders of the list whole, single videos alone
    func play(paths: [String]) {
        note = ""
        for p in paths {
            if let f = folders.first(where: { $0.path == p && $0.only == nil }) { play(f) } else { enqueue(p) }
        }
        pump()
    }
    func play(path: String) -> Bool {
        if let f = folders.first(where: { $0.path == path }) { play(f); return true }
        guard let c = all.first(where: { $0.path == path }), !c.batch, c.state != "copying" else { return false }
        play(c); return true
    }

    func stop(_ c: Clip) {
        queue.removeAll { $0 == c.path }
        if let p = running[c.path] { mark(c, "stopped"); p.terminate() }
        else if c.batch { if c.busy { run(["--stop", c.path], line: { _ in }, end: { [self] _ in scan() }) } }
        else { mark(c, "stopped") }
    }
    private func mark(_ c: Clip, _ s: String) { var x = c; x.state = s; x.percent = 0; live[c.path] = x }
    func stop(_ f: Folder) {
        armed.remove(f.path)
        for c in clips(f) where c.busy || c.state == "queued" { stop(c) }
    }
    func toggle() {
        if anyActive { folders.forEach { stop($0) } }
        else { folders.forEach { play($0) } }
    }

    func pump() {
        while running.count < 2, !batchRuns, !queue.isEmpty { start(queue.removeFirst()) }
        if running.isEmpty, let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
        if !running.isEmpty, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Making proxies")
        }
    }

    func start(_ path: String) {
        live[path] = Clip(path: path, state: "checking")
        let p = run(["--one", path, "--format", format] + (tcs[path].map { ["--tc", $0] } ?? []), line: { [self] s in
            guard live[path]?.state != "stopped" else { return }
            guard let j = Model.json(s) else { if !s.isEmpty { live[path]?.why = s }; return }
            if let v = j["state"] as? String { live[path]?.state = v }
            if j["percent"] != nil { live[path]?.percent = Model.num(j["percent"]) }
            if j["fps"] != nil { live[path]?.fps = Model.num(j["fps"]) }
            if j["left_s"] != nil { live[path]?.left = Model.num(j["left_s"]) }
            if let w = j["why"] as? String { live[path]?.why = w }
            if let w = j["attach"] as? String { note = w }
        }, end: { [self] code in
            running[path] = nil
            if live[path]?.state == "ready" { live[path] = nil; markReady(path) }
            else if live[path]?.state != "stopped" { live[path]?.state = "failed"; note = "\((path as NSString).lastPathComponent): \(live[path]?.why ?? "")" }
            pump(); scan()
        })
        if let p { running[path] = p } else { live[path]?.state = "failed" }
    }
    private func markReady(_ path: String) {
        for i in folders.indices { for k in folders[i].clips.indices where folders[i].clips[k].path == path {
            folders[i].clips[k].state = "ready"; folders[i].clips[k].percent = 100
        } }
    }

    // MARK: folders
    static let video = ["mp4", "mov", "mxf", "m4v", "mts", "avi", "mkv"]
    func save() {
        UserDefaults.standard.set(folders.map(\.path), forKey: "folders")
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: folders.compactMap { f in f.only.map { (f.path, $0) } }), forKey: "only")
    }
    func add(_ urls: [URL]) { add(urls.filter(\.isFileURL).map { $0.standardizedFileURL.path }) }
    /// a folder joins whole; a single video joins under its own folder and brings only itself. Answers what was taken.
    @discardableResult
    func add(_ paths: [String], tcs new: [String: String] = [:]) -> [String] {
        var took: [String] = [], rows = Set<String>()
        for p in paths where !took.contains(p) {
            var isDir: ObjCBool = false
            guard p.hasPrefix("/"), FileManager.default.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let i = folders.firstIndex(where: { $0.path == p }) { folders[i].only = nil } else { folders.append(Folder(path: p)) }
                rows.insert(p)
            } else {
                guard Model.video.contains((p as NSString).pathExtension.lowercased()) else { continue }
                let d = (p as NSString).deletingLastPathComponent
                if let f = folders.first(where: { $0.only == nil && p.hasPrefix($0.path + "/") }) { rows.insert(f.path) }
                else {
                    if let i = folders.firstIndex(where: { $0.path == d }) { if folders[i].only?.contains(p) == false { folders[i].only?.append(p) } }
                    else { folders.append(Folder(path: d, only: [p])) }
                    rows.insert(d)
                }
            }
            took.append(p)
        }
        tcs.merge(new) { $1 }
        if !took.isEmpty { selected = rows; save(); scan() }
        return took
    }
    func addPanel() {
        let o = NSOpenPanel()
        o.canChooseDirectories = true; o.canChooseFiles = true; o.allowsMultipleSelection = true; o.prompt = "Add"
        if o.runModal() == .OK { add(o.urls) }
    }
    func chooseTarget() {
        let o = NSOpenPanel()
        o.canChooseDirectories = true; o.canChooseFiles = false; o.canCreateDirectories = true; o.prompt = "Save Proxies Here"
        let now = drive.isEmpty ? target : drive
        if !now.isEmpty { o.directoryURL = URL(fileURLWithPath: now) }
        guard o.runModal() == .OK, let u = o.url else { return }
        setTarget(u.standardizedFileURL.path)
    }
    func setTarget(_ p: String) {
        target = p
        live = live.filter { running[$0.key] != nil }
        note = ""
        scan()
    }
    var targetShown: String { target.isEmpty ? (drive.isEmpty ? "Not connected" : drive) : target }
    var volume: String {
        let c = drive.split(separator: "/")
        return c.count > 1 && c[0] == "Volumes" ? String(c[1]) : "Mac"
    }
    var picked: [Folder] { folders.filter { selected.contains($0.path) } }
    func remove() { remove(picked) }
    func remove(_ rows: [Folder]) {
        let p = Set(rows.map(\.path))
        for f in rows { stop(f) }
        folders.removeAll { p.contains($0.path) }
        selected.subtract(p); save()
    }
    func show() { NSWorkspace.shared.activateFileViewerSelecting(picked.map { URL(fileURLWithPath: $0.path) }) }

    func deleteProxies() {
        let f = picked, n = f.flatMap(clips).filter { $0.state == "ready" }.count
        guard n > 0 else { note = "No proxies in the selected folders."; return }
        let a = NSAlert()
        a.messageText = "Delete \(n) \(n == 1 ? "proxy" : "proxies")?"
        a.informativeText = f.map(\.name).joined(separator: ", ") + "\n\nOnly the proxies are deleted. The original videos stay."
        a.addButton(withTitle: "Cancel"); a.addButton(withTitle: "Delete Proxies")
        guard a.runModal() == .alertSecondButtonReturn else { return }
        delete(f)
    }
    func delete(_ f: [Folder]) {
        f.forEach { armed.remove($0.path) }
        tell(["--delete"] + f.flatMap { $0.only ?? [$0.path] }, key: "deleted", word: "deleted")
    }
    func extractProxies() {
        let o = NSOpenPanel()
        o.canChooseDirectories = true; o.canChooseFiles = false; o.canCreateDirectories = true; o.prompt = "Copy Here"
        guard o.runModal() == .OK, let u = o.url else { return }
        extract(picked, to: u.path)
    }
    func extract(_ f: [Folder], to dest: String) {
        note = "Copying the proxies"
        tell(["--extract", dest] + f.flatMap { $0.only ?? [$0.path] }, key: "copied", word: "copied")
    }
    private func tell(_ args: [String], key: String, word: String) {
        var last = ""
        run(args, line: { last = $0 }, end: { [self] _ in
            if let j = Model.json(last) { note = "\(Int(Model.num(j[key]))) proxies \(word)" } else { note = last }
            scan()
        })
    }
}

// MARK: the window, laid out like Blackmagic Proxy Generator
let BG = Color(red: 40/255, green: 40/255, blue: 46/255), LINE = Color(red: 13/255, green: 13/255, blue: 15/255)
let HEAD = Color(red: 33/255, green: 33/255, blue: 38/255), TXT = Color(white: 0.62), GREEN = Color(red: 0.2, green: 0.82, blue: 0.48)

/// what the control under the mouse does, shown in the line above the buttons
final class Hint: ObservableObject { static let shared = Hint(); @Published var text = "" }

struct Hinted: ViewModifier {
    let text: String
    @State private var over = false
    private func off() { if over { over = false; if Hint.shared.text == text { Hint.shared.text = "" } } }
    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .onHover { if $0 { over = true; Hint.shared.text = text } else { off() } }
            .onChange(of: text) { _, t in if over { Hint.shared.text = t } }
            .onDisappear { off() }
    }
}
extension View { func hint(_ t: String) -> some View { modifier(Hinted(text: t)) } }

struct Foot: View {
    @ObservedObject var h = Hint.shared
    let note: String, foot: String
    var body: some View {
        HStack {
            if h.text.isEmpty {
                Text(note).lineLimit(1).truncationMode(.middle).foregroundColor(.white).help(note)
                Spacer()
                Text(foot)
            } else {
                Text(h.text).lineLimit(1).truncationMode(.tail).minimumScaleFactor(0.8).foregroundColor(.white)
                Spacer(minLength: 0)
            }
        }.padding(.horizontal, 16).frame(height: 22).background(HEAD)
    }
}

struct Pill: ButtonStyle {
    @Environment(\.isEnabled) var on
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13)).foregroundColor(on ? Color(white: 0.8) : Color(white: 0.4))
            .frame(maxWidth: .infinity).frame(height: 24)
            .background(Capsule().fill(configuration.isPressed ? Color.black.opacity(0.4) : .clear))
            .overlay(Capsule().stroke(Color(white: on ? 0.36 : 0.25), lineWidth: 1)).contentShape(Capsule())
    }
}

struct PlayStop: View {
    let on: Bool, help: String, act: () -> Void
    var body: some View {
        Button(action: act) {
            Image(systemName: on ? "stop.fill" : "play.fill").font(.system(size: 11)).foregroundColor(on ? GREEN : .white)
                .frame(width: 34, height: 22).contentShape(Rectangle())
        }.buttonStyle(.plain).hint(help)
    }
}

struct Box<C: View>: View {
    let title: String
    @ViewBuilder let content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13)).foregroundColor(.white).padding(.leading, 10)
            content.overlay(RoundedRectangle(cornerRadius: 3).stroke(LINE, lineWidth: 1))
        }
    }
}

struct ContentView: View {
    @ObservedObject var m = Model.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Box(title: "Processing") { processing }
            Box(title: "Proxy Format") { formats }
            Box(title: "Watch Folders") { table }
            buttons.padding(.top, -10)
        }
        .padding(18).frame(minWidth: 600, minHeight: 620).background(BG)
        .dropDestination(for: URL.self) { u, _ in m.add(u); return true }
    }

    var processing: some View {
        let o = m.overall
        return HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text(o.0).lineLimit(1).truncationMode(.middle)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(HEAD.opacity(0.9))
                        Rectangle().fill(GREEN).frame(width: g.size.width * min(1, max(0, o.1)))
                    }
                }.frame(height: 5)
                HStack {
                    Text("\(Int(o.1 * 100))%").frame(maxWidth: .infinity, alignment: .leading)
                    Text(o.2 > 0 ? "\(Int(o.2)) fps" : "")
                    Text(m.clock(o.3)).frame(maxWidth: .infinity, alignment: .trailing)
                }.monospacedDigit()
            }
            Button(m.anyActive ? "Stop" : "Start") { m.toggle() }.buttonStyle(Pill()).frame(width: 110)
                .disabled(m.folders.isEmpty)
                .hint(m.anyActive ? "Stops every folder in the list (space bar)" : "Creates the proxies of every folder in the list (space bar)")
        }
        .font(.system(size: 12)).foregroundColor(TXT).padding(16)
    }

    var formats: some View {
        VStack(alignment: .leading, spacing: 12) {
        HStack(alignment: .top, spacing: 9) {
            Text("Create proxies in").frame(width: 180, alignment: .trailing)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Model.formats, id: \.0) { f in
                    Button { m.format = f.0 } label: {
                        HStack(spacing: 10) {
                            ZStack {
                                Circle().fill(HEAD).overlay(Circle().stroke(LINE))
                                if m.format == f.0 { Circle().fill(.white).frame(width: 7, height: 7) }
                            }.frame(width: 14, height: 14)
                            Text(f.1)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).hint(Model.about[f.0] ?? "")
                }
            }
            Spacer()
        }
        HStack(spacing: 9) {
            Text("Save proxies in").frame(width: 180, alignment: .trailing)
            Text(m.targetShown).lineLimit(1).truncationMode(.middle).foregroundColor(.white).help(m.targetShown)
            Spacer()
            Button("Choose") { m.chooseTarget() }.buttonStyle(Pill()).frame(width: 90).hint("Chooses the folder the proxies are saved in")
        }.padding(.trailing, 16)
        }
        .font(.system(size: 12)).foregroundColor(TXT).padding(.vertical, 14)
    }

    var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("Volume").frame(width: 150, alignment: .leading)
                Text("Folder").frame(maxWidth: .infinity, alignment: .leading)
                Text("Status").frame(width: 140)
                Text("").frame(width: 40)
            }.padding(.horizontal, 10).frame(height: 21).background(HEAD)
            Rectangle().fill(LINE).frame(height: 1)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(m.folders) { f in
                        row(f)
                        if !m.closed.contains(f.path) { ForEach(m.clips(f)) { clip($0) } }
                    }
                    if m.folders.isEmpty {
                        Text("Press Add, drop folders here, or right-click a folder and choose Create proxy").padding(.top, 40)
                    }
                }
            }.frame(maxHeight: .infinity)
            Rectangle().fill(LINE).frame(height: 1)
            Foot(note: m.note, foot: foot)
        }.font(.system(size: 12)).foregroundColor(TXT)
    }
    var foot: String {
        if m.rates.isEmpty { return "" }
        if m.drive.isEmpty { return "The target folder is not connected" }
        return String(format: "%.2f GB Required, %.0f GB free on %@", m.required, m.free / 1e9, m.volume)
    }

    func row(_ f: Folder) -> some View {
        let sel = m.selected.contains(f.path), on = m.active(f)
        return HStack(spacing: 0) {
            HStack(spacing: 7) {
                Button { if m.closed.remove(f.path) == nil { m.closed.insert(f.path) } } label: {
                    Image(systemName: m.closed.contains(f.path) ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .bold))
                        .frame(width: 12, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain).hint(m.closed.contains(f.path) ? "Shows the clips of this folder" : "Hides the clips of this folder")
                Image(systemName: "externaldrive.fill").font(.system(size: 11))
                Text(f.volume).lineLimit(1)
            }.frame(width: 150, alignment: .leading)
            Text(f.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).help(f.path)
            Text(m.status(f)).frame(width: 140)
            PlayStop(on: on, help: on ? "Stop this folder" : "Create proxies for this folder") { on ? m.stop(f) : m.play(f) }.frame(width: 40)
        }
        .foregroundColor(sel ? .white : Color(white: 0.8)).padding(.horizontal, 10).frame(height: 26)
        .background(sel ? Color(red: 23/255, green: 24/255, blue: 26/255) : HEAD.opacity(0.6)).contentShape(Rectangle())
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.command) { if m.selected.remove(f.path) == nil { m.selected.insert(f.path) } }
            else { m.selected = [f.path] }
        }
    }

    func clip(_ c: Clip) -> some View {
        let on = c.busy || c.state == "queued"
        return HStack(spacing: 0) {
            Text("").frame(width: 150)
            Text(c.name).lineLimit(1).truncationMode(.middle).padding(.leading, 14).frame(maxWidth: .infinity, alignment: .leading)
            Text(m.status(c)).monospacedDigit().foregroundColor(c.busy ? GREEN : TXT).frame(width: 140).hint(c.why)
            Group {
                if c.state == "ready" { Image(systemName: "checkmark").font(.system(size: 10)).foregroundColor(GREEN) }
                else if c.state == "copying" || (c.batch && !c.busy) { Text("") }
                else { PlayStop(on: on, help: on ? "Stop this clip" : "Create the proxy for this clip") { on ? m.stop(c) : m.play(c) } }
            }.frame(width: 40)
        }.padding(.horizontal, 10).frame(height: 22)
    }

    var buttons: some View {
        HStack(spacing: 10) {
            Button("Add") { m.addPanel() }.frame(width: 90).hint("Adds folders or single videos to the list")
            Button("Remove") { m.remove() }.frame(width: 90).disabled(m.selected.isEmpty).hint("Takes the selected folders off the list, videos and proxies stay on the disk")
            Button("Show") { m.show() }.frame(width: 90).disabled(m.selected.isEmpty).hint("Shows the selected folders with the original videos in Finder")
            Spacer()
            Button("Delete Proxies") { m.deleteProxies() }.frame(width: 112).disabled(m.selected.isEmpty || m.anyActive)
                .hint("Deletes the proxies of the selected folders, the original videos stay")
            Button("Extract Proxies") { m.extractProxies() }.frame(width: 112).disabled(m.selected.isEmpty || m.anyActive)
                .hint("Copies the proxies of the selected folders to a place you choose")
        }.buttonStyle(Pill())
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        menu()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "\(APP_NAME) v\(VERSION)"
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(red: 33/255, green: 33/255, blue: 38/255, alpha: 1)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ContentView())
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("main")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 49, !e.isARepeat, e.window === self?.window, NSApp.modalWindow == nil { Model.shared.toggle(); return nil }
            return e
        }
        Model.shared.scan()
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in Model.shared.scan() }
        Door.shared.start()
        installScript()
        Updater.checkAtStart()
    }
    func front() { window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }

    /// Workspace > Scripts > Mantra Proxy in DaVinci Resolve: this app puts its own script there and keeps it the same as its version
    func installScript() {
        let fm = FileManager.default, dir = NSHomeDirectory() + "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"
        guard fm.fileExists(atPath: dir), let src = Bundle.main.url(forResource: "Mantra Proxy", withExtension: "py"), let d = try? Data(contentsOf: src) else { return }
        let to = URL(fileURLWithPath: dir + "/Mantra Proxy.py")
        if (try? Data(contentsOf: to)) != d { try? d.write(to: to, options: .atomic) }
    }

    /// the right-click "Create proxy" lands here: the folders join the list, nothing starts by itself
    func application(_ app: NSApplication, open urls: [URL]) {
        Model.shared.add(urls)
        front()
    }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { window.makeKeyAndOrderFront(nil); return true }
    func windowShouldClose(_ w: NSWindow) -> Bool { NSApp.terminate(nil); return false }

    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        let m = Model.shared
        if m.running.isEmpty && m.queue.isEmpty { return .terminateNow }
        let a = NSAlert()
        a.messageText = "Proxies are being made"
        a.informativeText = "Quitting stops them. The clip in progress starts again from the beginning next time."
        a.addButton(withTitle: "Keep Working"); a.addButton(withTitle: "Stop and Quit")
        guard a.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        m.queue = []
        let p = Array(m.running.values)
        p.forEach { $0.terminate() }
        DispatchQueue.global().async {
            p.forEach { $0.waitUntilExit() }
            DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    @objc func addFolder() { Model.shared.addPanel() }
    func menu() {
        let bar = NSMenu(), a = NSMenuItem(), f = NSMenuItem()
        bar.addItem(a); bar.addItem(f)
        let am = NSMenu()
        am.addItem(withTitle: "Hide \(APP_NAME)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        am.addItem(withTitle: "Quit \(APP_NAME)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        a.submenu = am
        let fm = NSMenu(title: "File")
        fm.addItem(withTitle: "Add Folder...", action: #selector(addFolder), keyEquivalent: "o").target = self
        fm.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        f.submenu = fm
        NSApp.mainMenu = bar
    }
}

@main
struct Main {
    static let delegate = AppDelegate()
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
}

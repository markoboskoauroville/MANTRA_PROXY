// Door.swift: the API door (MANTRA_MANIFEST modules/remote-door.md). JSON over HTTP on 127.0.0.1 only, port claimed as "mantra-proxy".
//   GET /health, GET /api (every action), GET /api/state, POST /api/<action> with a JSON body
import AppKit
import Network

final class Door {
    static let shared = Door()
    static let id = "mantra-proxy"
    private(set) var port: UInt16 = 8978
    private var listener: NWListener?
    private let q = DispatchQueue(label: "door")

    static let actions: [(String, String, [String: String])] = [
        ("add", "Adds folders or single videos to the list. A single video brings only itself, under the name of its folder.",
         ["paths": "list of full paths", "clips": "or a list of {path, tc}, tc = start timecode of the proxy", "play": "true starts them", "show": "true brings the window forward"]),
        ("play", "Creates the proxies of a folder in the list or of one video; without a path, of everything.", ["path": "full path, optional"]),
        ("stop", "Stops a folder or one video; without a path, everything.", ["path": "full path, optional"]),
        ("remove", "Takes folders off the list. Videos and proxies stay on the disk.", ["paths": "list of folders"]),
        ("format", "Chooses the proxy format.", ["name": Model.formats.map(\.0).joined(separator: ", ")]),
        ("target", "Chooses the folder the proxies are saved in.", ["path": "an existing folder"]),
        ("extract", "Copies the proxies of folders to another place.", ["paths": "list of folders", "dest": "an existing folder"]),
        ("delete", "Deletes the proxies of folders. The original videos stay.", ["paths": "list of folders", "confirm": "must be true"]),
        ("show", "Brings the window forward.", [:]),
    ]

    func start() {
        port = Ports.claim(Door.id, 8978)
        guard listener == nil, let p = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: p)
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] c in guard let self else { return }; c.start(queue: self.q); self.read(c, Data()) }
        l.start(queue: q)
        listener = l
    }

    private func read(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { c.cancel(); return }
            var buf = acc
            if let d = data { buf.append(d) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                let len = Door.header(head, "content-length").flatMap { Int($0) } ?? 0
                if len < 0 || len > 8_000_000 { c.cancel(); return }
                if buf.count - r.upperBound >= len { self.answer(c, head, Data(buf[r.upperBound...])); return }
            }
            if done || err != nil || buf.count > 9_000_000 { c.cancel(); return }
            self.read(c, buf)
        }
    }
    private static func header(_ head: String, _ name: String) -> String? {
        head.components(separatedBy: "\r\n").dropFirst().first { $0.lowercased().hasPrefix(name + ":") }
            .map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) }
    }

    private func answer(_ c: NWConnection, _ head: String, _ body: Data) {
        let first = (head.components(separatedBy: "\r\n").first ?? "").split(separator: " ").map(String.init)
        let method = first.first ?? "", path = URLComponents(string: "http://x" + (first.count > 1 ? first[1] : "/"))?.path ?? "/"
        let web = Door.header(head, "origin") != nil          // a page in a browser may not drive the app
        let args = body.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        DispatchQueue.main.async {
            var code = "200 OK", out: [String: Any]
            if web { code = "403 Forbidden"; out = Door.no("not from a web page") }
            else if let args { (code, out) = self.route(method, path, args) }
            else { code = "400 Bad Request"; out = Door.no("the body is not a JSON object") }
            let json = (try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
            let h = "HTTP/1.1 \(code)\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nConnection: close\r\n\r\n"
            c.send(content: Data(h.utf8) + json, completion: .contentProcessed { _ in c.cancel() })
        }
    }
    static func no(_ why: String) -> [String: Any] { ["ok": false, "error": why] }

    private func route(_ method: String, _ path: String, _ a: [String: Any]) -> (String, [String: Any]) {
        switch (method, path) {
        case ("GET", "/health"): return ("200 OK", ["app": Door.id, "name": APP_NAME, "version": VERSION, "pid": Int(getpid())])
        case ("GET", "/api"):
            return ("200 OK", ["app": Door.id, "version": VERSION, "actions": Door.actions.map { ["name": $0.0, "does": $0.1, "args": $0.2] as [String: Any] }])
        case ("GET", "/api/state"): return ("200 OK", state())
        case ("POST", _) where path.hasPrefix("/api/"):
            let name = String(path.dropFirst(5))
            guard Door.actions.contains(where: { $0.0 == name }) else { return ("404 Not Found", Door.no("no action \(name), see GET /api")) }
            let r = act(name, a)
            return (r["ok"] as? Bool == true ? "200 OK" : "400 Bad Request", r)
        default: return ("404 Not Found", Door.no("see GET /api"))
        }
    }

    private func state() -> [String: Any] {
        let m = Model.shared, o = m.overall
        return ["version": VERSION, "doing": o.0, "percent": Int(o.1 * 100), "fps": Int(o.2), "left_s": Int(o.3), "active": m.anyActive,
                "format": m.format, "target": m.drive, "free_gb": Int(m.free / 1e9), "note": m.note,
                "folders": m.folders.map { f in
                    ["path": f.path, "name": f.name, "status": m.status(f), "whole_folder": f.only == nil,
                     "clips": m.clips(f).map { c in
                        ["path": c.path, "state": c.state, "percent": c.percent, "left_s": Int(c.left), "proxy": c.proxy, "why": c.why] as [String: Any] }] as [String: Any] }]
    }

    private func act(_ name: String, _ a: [String: Any]) -> [String: Any] {
        let m = Model.shared
        func yes(_ r: Any = true) -> [String: Any] { ["ok": true, "result": r] }
        func dir(_ p: String) -> Bool { var d: ObjCBool = false; return p.hasPrefix("/") && FileManager.default.fileExists(atPath: p, isDirectory: &d) && d.boolValue }
        let clean = { (p: String) in URL(fileURLWithPath: p).standardizedFileURL.path }
        let path = (a["path"] as? String).map(clean), paths = (a["paths"] as? [String] ?? []).map(clean)
        let rows = m.folders.filter { paths.contains($0.path) }
        switch name {
        case "add":
            var tcs: [String: String] = [:], want = paths
            for c in a["clips"] as? [[String: Any]] ?? [] {
                guard let p = c["path"] as? String else { continue }
                want.append(clean(p))
                if let t = c["tc"] as? String, !t.isEmpty { tcs[clean(p)] = t }
            }
            let r = m.add(want, tcs: tcs)
            if a["show"] as? Bool == true { Main.delegate.front() }
            guard !r.isEmpty else { return Door.no("no folder or video there that Mantra Proxy can read") }
            if a["play"] as? Bool == true { m.play(paths: r) }
            return yes(["added": r, "skipped": want.filter { !r.contains($0) }])
        case "play":
            guard let path else { m.folders.forEach { m.play($0) }; return yes(["started": true]) }
            guard m.play(path: path) else { return Door.no("not in the list, use add") }
            return yes(["started": true])
        case "stop":
            guard let path else { m.folders.forEach { m.stop($0) }; return yes() }
            if let f = m.folders.first(where: { $0.path == path }) { m.stop(f); return yes() }
            guard let c = m.all.first(where: { $0.path == path }) else { return Door.no("not in the list") }
            if c.busy || c.state == "queued" { m.stop(c) }
            return yes()
        case "remove":
            guard !rows.isEmpty else { return Door.no("not in the list") }
            m.remove(rows); return yes(rows.map(\.path))
        case "format":
            guard let n = a["name"] as? String, Model.formats.contains(where: { $0.0 == n }) else { return Door.no("name: " + Model.formats.map(\.0).joined(separator: ", ")) }
            m.format = n; return yes(n)
        case "target":
            guard let path, dir(path) else { return Door.no("path: an existing folder") }
            m.setTarget(path); return yes(path)
        case "extract":
            guard !rows.isEmpty else { return Door.no("not in the list") }
            guard let d = a["dest"] as? String, dir(d) else { return Door.no("dest: an existing folder") }
            guard !m.anyActive else { return Door.no("proxies are being made, stop first") }
            m.extract(rows, to: d); return yes(["started": true])
        case "delete":
            guard !rows.isEmpty else { return Door.no("not in the list") }
            guard a["confirm"] as? Bool == true else { return Door.no("confirm must be true: the proxies of these folders are deleted") }
            guard !m.anyActive else { return Door.no("proxies are being made, stop first") }
            m.delete(rows); return yes(["started": true])
        default: Main.delegate.front(); return yes()
        }
    }
}

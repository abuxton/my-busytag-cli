import Foundation
import Network
import TagCore

/// A tiny HTTP API on 127.0.0.1 so scripts, Shortcuts, hooks and the `tag` command can drive
/// the tag. Loopback only; requests that come from a web page (they carry Origin) are refused.
final class LocalServer: @unchecked Sendable {
    static let port: UInt16 = 8737

    struct Request {
        let method: String
        let path: String
        let params: [String: String]
    }

    typealias Handler = @Sendable (Request) async -> (Int, Any)

    private var listener: NWListener?
    private let q = DispatchQueue(label: "tagbar.server")

    func start(handler: @escaping Handler) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.port)!)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] c in self?.serve(c, handler) }
        l.start(queue: q)
        listener = l
    }

    private func serve(_ c: NWConnection, _ handler: @escaping Handler) {
        c.start(queue: q)
        receive(c, Data(), handler)
    }

    private func receive(_ c: NWConnection, _ acc: Data, _ handler: @escaping Handler) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = acc
            if let data { buf.append(data) }
            if let req = Self.parse(buf) {
                switch req {
                case .forbidden: self.reply(c, 403, ["error": "requests from web pages are not allowed"])
                case .ok(let r): Task { let (s, body) = await handler(r); self.reply(c, s, body) }
                }
            } else if done || err != nil || buf.count > 1_000_000 {
                c.cancel()
            } else {
                self.receive(c, buf, handler)
            }
        }
    }

    enum Parsed { case ok(Request), forbidden }

    /// nil while the request is still incomplete.
    static func parse(_ buf: Data) -> Parsed? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = head.first?.split(separator: " ") ?? []
        guard first.count >= 2 else { return .ok(Request(method: "GET", path: "/", params: [:])) }
        var headers: [String: String] = [:]
        for h in head.dropFirst() {
            if let c = h.firstIndex(of: ":") {
                headers[h[..<c].lowercased()] = h[h.index(after: c)...].trimmingCharacters(in: .whitespaces)
            }
        }
        if headers["origin"] != nil { return .forbidden }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buf[end.upperBound...]
        if body.count < length { return nil }

        // Form encoding writes spaces as "+"; URLComponents leaves them alone.
        let comps = URLComponents(string: String(first[1]).replacingOccurrences(of: "+", with: "%20"))
        var params: [String: String] = [:]
        for item in comps?.queryItems ?? [] { params[item.name] = item.value ?? "" }
        let bodyData = Data(body.prefix(length))
        if !bodyData.isEmpty {
            let type = headers["content-type"] ?? ""
            if let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                for (k, v) in obj { params[k] = "\(v)" }
            } else if type.contains("x-www-form-urlencoded"),
                      let items = URLComponents(string: "?" + String(decoding: bodyData, as: UTF8.self)
                          .replacingOccurrences(of: "+", with: "%20"))?.queryItems {
                for item in items { params[item.name] = item.value ?? "" }
            } else if params["text"] == nil {
                params["text"] = String(decoding: bodyData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return .ok(Request(method: String(first[0]), path: comps?.path ?? "/", params: params))
    }

    private func reply(_ c: NWConnection, _ status: Int, _ body: Any) {
        let json = (try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 503: "Unavailable"][status] ?? "OK"
        var out = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(json.count + 1)\r\nConnection: close\r\n\r\n".utf8)
        out.append(json)
        out.append(0x0A)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }
}

extension Controller {
    func handle(_ r: LocalServer.Request) async -> (Int, Any) {
        let p = r.params
        switch r.path {
        case "/", "/state":
            return (200, state())
        case "/status":
            if let id = p["preset"] ?? p["text"].flatMap({ t in Preset.all.first { $0.id == t.lowercased() }?.id }),
               let preset = Preset.all.first(where: { $0.id == id.lowercased() }) {
                choose(preset)
            } else if let t = p["text"], !t.isEmpty {
                say(t, color: p["color"], symbol: p["emoji"], subtitle: p["sub"])
            } else {
                return (400, ["error": "give preset=\(Preset.all.map(\.id).joined(separator: "|")) or text=…"])
            }
            return (200, state())
        case "/notify":
            guard let t = p["text"], !t.isEmpty else { return (400, ["error": "text is required"]) }
            notify(t, subtitle: p["sub"], color: p["color"] ?? "FACC15", symbol: p["emoji"] ?? "🔔",
                   seconds: Double(p["seconds"] ?? "") ?? 12)
            return (200, state())
        case "/color":
            guard let h = p["hex"] ?? p["color"] ?? p["text"], Hex.normalize(h) != nil else { return (400, ["error": "hex=RRGGBB"]) }
            setColor(h)
            return (200, state())
        case "/brightness":
            guard let v = Double(p["level"] ?? p["text"] ?? "") else { return (400, ["error": "level=1…100"]) }
            brightness = max(1, min(100, v))
            return (200, state())
        case "/image":
            if let path = p["path"] {
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                guard FileManager.default.isReadableFile(atPath: url.path) else { return (404, ["error": "can't read \(path)"]) }
                let r: Result<String, Error> = await withCheckedContinuation { cont in
                    showImage(url, name: p["name"]) { cont.resume(returning: $0) }
                }
                switch r {
                case .success(let n): var s = state(); s["file"] = n; return (200, s)
                case .failure(let e): return (503, ["error": "\(e)"])
                }
            } else if let f = p["file"] {
                showFile(f)
            } else {
                return (400, ["error": "path=/some/picture.png or file=name-on-tag.png"])
            }
            return (200, state())
        case "/rename":
            guard let from = p["from"], let to = p["to"] else { return (400, ["error": "from=old-name.png to=new name"]) }
            let r: Result<String, Error> = await withCheckedContinuation { cont in
                renameFile(from, to: to) { cont.resume(returning: $0) }
            }
            switch r {
            case .success(let n): return (200, ["file": n])
            case .failure(let e): return (503, ["error": "\(e)"])
            }
        case "/delete":
            guard let f = p["file"] else { return (400, ["error": "file=name-on-tag.png"]) }
            let r: Result<Void, Error> = await withCheckedContinuation { cont in device.delete(f) { cont.resume(returning: $0) } }
            filesVersion += 1
            if case .failure(let e) = r { return (503, ["error": "\(e)"]) }
            return (200, ["deleted": f])
        case "/timer":
            if p["stop"] != nil { stopTimer() } else { startTimer(minutes: Int(p["minutes"] ?? p["text"] ?? "") ?? 25) }
            return (200, state())
        case "/clear":
            clearAlert()
            resumeAuto()
            return (200, state())
        case "/files":
            return await withCheckedContinuation { cont in
                device.run({ try $0.files() }) { res in
                    switch res {
                    case .success(let f): cont.resume(returning: (200, f.map { ["name": $0.name, "size": $0.size] }))
                    case .failure(let e): cont.resume(returning: (503, ["error": "\(e)"]))
                    }
                }
            }
        default:
            return (404, ["error": "unknown path", "paths": ["/state", "/status", "/notify", "/color", "/brightness", "/image", "/rename", "/delete", "/timer", "/clear", "/files"]])
        }
    }

    func state() -> [String: Any] {
        var s: [String: Any] = ["connected": info != nil, "problem": problem ?? "", "showing": nowShowing, "leds": layers.resolved.leds]
        if let i = info { s["device"] = ["name": i.name, "firmware": i.firmware, "port": i.port] }
        if let t = timer { s["timer"] = ["phase": t.phase.rawValue, "ends": ISO8601DateFormatter().string(from: t.end)] }
        return s
    }
}

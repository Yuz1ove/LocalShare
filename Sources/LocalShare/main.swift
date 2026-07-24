import AppKit
import Darwin
import Foundation
import Network

private let appVersion = "1.3.0"
private let appBuild = "5"
private let publicURLPattern = #"https://[a-z0-9-]+\.trycloudflare\.com"#
private let publicVerificationAttemptLimit = 12
private let healthCheckInterval: TimeInterval = 20
private let streamedFileChunkSize = 256 * 1024
private let maximumLogLength = 120_000
private let maximumChildOutputLineLength = 64 * 1024
private let maximumCloudflaredLogSize: UInt64 = 1 * 1024 * 1024

private let probeSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 8
    configuration.timeoutIntervalForResource = 10
    configuration.httpMaximumConnectionsPerHost = 2
    configuration.waitsForConnectivity = false
    return URLSession(configuration: configuration)
}()

final class SourceInputField: NSTextField {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL, .string])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL, .string])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.availableType(from: [.fileURL, .string]) == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
           let url = urls.first {
            stringValue = url.path
            return true
        }
        if let value = pasteboard.string(forType: .string), !value.isEmpty {
            stringValue = value
            return true
        }
        return false
    }
}

final class CardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.82).cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

enum LocalShareError: LocalizedError {
    case invalidSource(String)
    case missingCloudflared
    case server(String)
    case tunnel(String)

    var errorDescription: String? {
        switch self {
        case .invalidSource(let message), .server(let message), .tunnel(let message):
            return message
        case .missingCloudflared:
            return "找不到 cloudflared。請重新安裝 LocalShare，或使用包含完整資源的 App。"
        }
    }
}

private func jsonString(_ object: Any) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let value = String(data: data, encoding: .utf8) else {
        return #"{"ok":false,"error":{"code":"json_encoding_failed","message":"無法產生 JSON"}}"#
    }
    return value
}

private func htmlEscape(_ value: String) -> String {
    value
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
}

private func percentEncodePathComponent(_ value: String) -> String {
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "/?#")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
}

private func mimeType(for fileURL: URL) -> String {
    switch fileURL.pathExtension.lowercased() {
    case "html", "htm": return "text/html; charset=utf-8"
    case "css": return "text/css; charset=utf-8"
    case "js", "mjs": return "text/javascript; charset=utf-8"
    case "json", "map": return "application/json; charset=utf-8"
    case "xml": return "application/xml; charset=utf-8"
    case "txt", "md", "log": return "text/plain; charset=utf-8"
    case "svg": return "image/svg+xml"
    case "png": return "image/png"
    case "jpg", "jpeg": return "image/jpeg"
    case "gif": return "image/gif"
    case "webp": return "image/webp"
    case "ico": return "image/x-icon"
    case "pdf": return "application/pdf"
    case "zip": return "application/zip"
    case "wasm": return "application/wasm"
    case "mp3": return "audio/mpeg"
    case "wav": return "audio/wav"
    case "mp4", "m4v": return "video/mp4"
    case "mov": return "video/quicktime"
    case "webm": return "video/webm"
    case "woff": return "font/woff"
    case "woff2": return "font/woff2"
    case "ttf": return "font/ttf"
    default: return "application/octet-stream"
    }
}

private struct HTTPProbeResult {
    let statusCode: Int
    var isPubliclyHealthy: Bool { (100..<500).contains(statusCode) }
}

@discardableResult
private func probeHTTP(
    _ url: URL,
    timeout: TimeInterval = 6,
    completion: @escaping (Result<HTTPProbeResult, Error>) -> Void
) -> URLSessionDataTask {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
    request.httpMethod = "HEAD"
    request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
    request.setValue("LocalShare/\(appVersion)", forHTTPHeaderField: "User-Agent")
    let task = probeSession.dataTask(with: request) { _, response, error in
        if let error {
            completion(.failure(error))
            return
        }
        guard let response = response as? HTTPURLResponse else {
            completion(.failure(LocalShareError.server("來源沒有回傳有效的 HTTP 回應。")))
            return
        }
        completion(.success(HTTPProbeResult(statusCode: response.statusCode)))
    }
    task.resume()
    return task
}

final class KeepAwakeController {
    private var process: Process?

    func start() {
        guard process == nil else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        process.arguments = ["-i"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            self.process = process
        } catch {
            self.process = nil
        }
    }

    func stop() {
        guard let process else { return }
        self.process = nil
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }
}

final class StaticFileServer {
    private let rootURL: URL
    private let rootPath: String
    private let queue = DispatchQueue(label: "localshare.static-server", qos: .userInitiated)
    private var listener: NWListener?
    private(set) var port: UInt16?

    init(rootURL: URL) throws {
        let resolved = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LocalShareError.invalidSource("資料夾不存在或無法讀取：\(rootURL.path)")
        }
        self.rootURL = resolved
        self.rootPath = resolved.path.hasSuffix("/") ? resolved.path : resolved.path + "/"
    }

    func start(completion: @escaping (Result<UInt16, Error>) -> Void) {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard let rawPort = listener.port?.rawValue else {
                        completion(.failure(LocalShareError.server("本機伺服器無法取得連接埠。")))
                        return
                    }
                    self?.port = rawPort
                    completion(.success(rawPort))
                case .failed(let error):
                    completion(.failure(LocalShareError.server("本機伺服器啟動失敗：\(error.localizedDescription)")))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        } catch {
            completion(.failure(LocalShareError.server("本機伺服器啟動失敗：\(error.localizedDescription)")))
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = nil
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, accumulated: Data())
    }

    private func receiveRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var request = accumulated
            if let data { request.append(data) }

            if request.count > 64 * 1024 {
                self.sendStatus(431, reason: "Request Header Fields Too Large", on: connection)
                return
            }
            if request.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.respond(to: request, on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receiveRequest(on: connection, accumulated: request)
            }
        }
    }

    private func respond(to requestData: Data, on connection: NWConnection) {
        guard let requestText = String(data: requestData, encoding: .utf8),
              let firstLine = requestText.components(separatedBy: "\r\n").first else {
            sendStatus(400, reason: "Bad Request", on: connection)
            return
        }
        let parts = firstLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3 else {
            sendStatus(400, reason: "Bad Request", on: connection)
            return
        }
        let method = parts[0].uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendStatus(405, reason: "Method Not Allowed", extraHeaders: ["Allow": "GET, HEAD"], on: connection)
            return
        }

        let rawTarget = parts[1]
        guard let components = URLComponents(string: "http://localhost\(rawTarget)"),
              let decodedPath = components.percentEncodedPath.removingPercentEncoding else {
            sendStatus(400, reason: "Bad Request", on: connection)
            return
        }

        let relativePath = decodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let pathComponents = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        guard !pathComponents.contains(where: { $0.hasPrefix(".") }) else {
            sendStatus(404, reason: "Not Found", on: connection)
            return
        }

        let unresolvedCandidate = rootURL.appendingPathComponent(relativePath)
        guard let candidate = resolvedResourceInsideRoot(unresolvedCandidate) else {
            sendStatus(403, reason: "Forbidden", on: connection)
            return
        }
        let candidatePath = candidate.path

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidatePath, isDirectory: &isDirectory) else {
            sendStatus(404, reason: "Not Found", on: connection)
            return
        }

        if isDirectory.boolValue {
            let unresolvedIndexURL = candidate.appendingPathComponent("index.html")
            if FileManager.default.fileExists(atPath: unresolvedIndexURL.path) {
                guard let indexURL = resolvedResourceInsideRoot(unresolvedIndexURL) else {
                    sendStatus(403, reason: "Forbidden", on: connection)
                    return
                }
                sendFile(indexURL, headOnly: method == "HEAD", on: connection)
            } else {
                sendDirectory(candidate, requestPath: decodedPath, headOnly: method == "HEAD", on: connection)
            }
        } else {
            sendFile(candidate, headOnly: method == "HEAD", on: connection)
        }
    }

    private func sendDirectory(_ directoryURL: URL, requestPath: String, headOnly: Bool, on connection: NWConnection) {
        do {
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .nameKey]
            let entries = try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            ).sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

            var basePath = requestPath
            if !basePath.hasSuffix("/") { basePath += "/" }
            var rows = ""
            if directoryURL.path != rootURL.path {
                rows += #"<li><a href="../">↩︎ 上一層</a></li>"#
            }
            for entry in entries {
                let values = try? entry.resourceValues(forKeys: Set(keys))
                let isDirectory = values?.isDirectory == true
                let name = entry.lastPathComponent + (isDirectory ? "/" : "")
                let href = basePath + percentEncodePathComponent(entry.lastPathComponent) + (isDirectory ? "/" : "")
                let sizeText = isDirectory ? "" : ByteCountFormatter.string(fromByteCount: Int64(values?.fileSize ?? 0), countStyle: .file)
                rows += "<li><a href=\"\(htmlEscape(href))\">\(htmlEscape(name))</a><span>\(htmlEscape(sizeText))</span></li>"
            }

            let title = requestPath == "/" ? rootURL.lastPathComponent : directoryURL.lastPathComponent
            let html = """
            <!doctype html>
            <html lang="zh-Hant"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>\(htmlEscape(title)) · LocalShare</title>
            <style>body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;max-width:860px;margin:48px auto;padding:0 24px;color:#172033;background:#f7f9fc}h1{font-size:26px}p{color:#637083}ul{list-style:none;padding:0;border-radius:14px;overflow:hidden;background:#fff;box-shadow:0 8px 32px #17203312}li{display:flex;justify-content:space-between;gap:20px;padding:13px 18px;border-bottom:1px solid #e9edf4}li:last-child{border-bottom:0}a{color:#1769e0;text-decoration:none;overflow-wrap:anywhere}span{color:#8a94a5;white-space:nowrap}.brand{font-size:13px;margin-top:24px}</style>
            </head><body><h1>\(htmlEscape(title))</h1><p>這個資料夾由 LocalShare 暫時分享。</p><ul>\(rows)</ul><p class="brand">LocalShare</p></body></html>
            """
            sendResponse(status: 200, reason: "OK", contentType: "text/html; charset=utf-8", body: Data(html.utf8), headOnly: headOnly, on: connection)
        } catch {
            sendStatus(500, reason: "Internal Server Error", on: connection)
        }
    }

    private func sendFile(_ fileURL: URL, headOnly: Bool, on connection: NWConnection) {
        do {
            guard let resolvedFileURL = resolvedResourceInsideRoot(fileURL) else {
                sendStatus(403, reason: "Forbidden", on: connection)
                return
            }
            let values = try resolvedFileURL.resourceValues(forKeys: [.fileSizeKey])
            let fileSize = values.fileSize ?? 0
            let header = responseHeader(
                status: 200,
                reason: "OK",
                contentType: mimeType(for: resolvedFileURL),
                contentLength: fileSize
            )

            if headOnly {
                connection.send(content: header, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            let fileHandle = try FileHandle(forReadingFrom: resolvedFileURL)
            connection.send(content: header, completion: .contentProcessed { [weak self] error in
                guard error == nil, let self else {
                    try? fileHandle.close()
                    connection.cancel()
                    return
                }
                self.queue.async {
                    self.sendNextFileChunk(
                        fileHandle,
                        remaining: fileSize,
                        on: connection
                    )
                }
            })
        } catch {
            sendStatus(403, reason: "Forbidden", on: connection)
        }
    }

    private func resolvedResourceInsideRoot(_ url: URL) -> URL? {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let path = resolved.path
        guard path == rootURL.path || path.hasPrefix(rootPath) else { return nil }
        return resolved
    }

    private func sendNextFileChunk(_ fileHandle: FileHandle, remaining: Int, on connection: NWConnection) {
        guard remaining > 0 else {
            try? fileHandle.close()
            connection.cancel()
            return
        }

        do {
            let requestedSize = min(streamedFileChunkSize, remaining)
            guard let chunk = try fileHandle.read(upToCount: requestedSize), !chunk.isEmpty else {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard error == nil, let self else {
                    try? fileHandle.close()
                    connection.cancel()
                    return
                }
                self.queue.async {
                    self.sendNextFileChunk(
                        fileHandle,
                        remaining: remaining - chunk.count,
                        on: connection
                    )
                }
            })
        } catch {
            try? fileHandle.close()
            connection.cancel()
        }
    }

    private func sendStatus(_ status: Int, reason: String, extraHeaders: [String: String] = [:], on connection: NWConnection) {
        let html = "<!doctype html><meta charset=\"utf-8\"><title>\(status)</title><h1>\(status) \(htmlEscape(reason))</h1>"
        sendResponse(status: status, reason: reason, contentType: "text/html; charset=utf-8", body: Data(html.utf8), extraHeaders: extraHeaders, headOnly: false, on: connection)
    }

    private func sendResponse(
        status: Int,
        reason: String,
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:],
        headOnly: Bool,
        on connection: NWConnection
    ) {
        var payload = responseHeader(
            status: status,
            reason: reason,
            contentType: contentType,
            contentLength: body.count,
            extraHeaders: extraHeaders
        )
        if !headOnly { payload.append(body) }
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func responseHeader(
        status: Int,
        reason: String,
        contentType: String,
        contentLength: Int,
        extraHeaders: [String: String] = [:]
    ) -> Data {
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-cache\r\n"
        header += "X-Content-Type-Options: nosniff\r\n"
        for (key, value) in extraHeaders { header += "\(key): \(value)\r\n" }
        header += "\r\n"
        return Data(header.utf8)
    }
}

private func bundledCloudflaredURL() -> URL? {
    if let bundled = Bundle.main.url(forResource: "cloudflared", withExtension: nil),
       FileManager.default.isExecutableFile(atPath: bundled.path) {
        return bundled
    }
    return nil
}

private final class OutputLineBuffer {
    private var buffered = ""

    func append(_ data: Data) -> [String] {
        buffered += String(decoding: data, as: UTF8.self)
        let parts = buffered.components(separatedBy: .newlines)
        buffered = parts.last ?? ""
        var lines = parts.dropLast().map(Self.bounded)
        if buffered.utf8.count > maximumChildOutputLineLength {
            lines.append(Self.bounded(buffered))
            buffered = ""
        }
        return lines
    }

    func flush() -> String? {
        defer { buffered = "" }
        return buffered.isEmpty ? nil : Self.bounded(buffered)
    }

    private static func bounded(_ value: String) -> String {
        guard value.utf8.count > maximumChildOutputLineLength else { return value }
        let prefix = Data(value.utf8.prefix(maximumChildOutputLineLength))
        return String(decoding: prefix, as: UTF8.self) + " … [已截斷]"
    }
}

final class TunnelRunner {
    private var process: Process?
    private let buffer = OutputLineBuffer()
    private(set) var publicURL: URL?
    var onLog: ((String) -> Void)?
    var onURL: ((URL) -> Void)?
    var onExit: ((Int32) -> Void)?

    func start(origin: URL) throws {
        guard process == nil else { throw LocalShareError.tunnel("分享已在執行中。") }
        guard let executable = bundledCloudflaredURL() else { throw LocalShareError.missingCloudflared }

        let process = Process()
        let pipe = Pipe()
        let logDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LocalShare", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        let logURL = logDirectory.appendingPathComponent("cloudflared.log")
        rotateLogIfNeeded(at: logURL)
        process.executableURL = executable
        process.arguments = [
            "tunnel",
            "--no-autoupdate",
            "--grace-period", "1s",
            "--metrics", "127.0.0.1:0",
            "--loglevel", "info",
            "--logfile", logURL.path,
            "--url", origin.absoluteString
        ]
        process.standardOutput = pipe
        process.standardError = pipe

        var environment = ProcessInfo.processInfo.environment
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("LocalShare/cloudflared-home", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        environment["HOME"] = support.path
        environment["NO_AUTOUPDATE"] = "true"
        process.environment = environment

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.consume(data)
        }
        process.terminationHandler = { [weak self] process in
            pipe.fileHandleForReading.readabilityHandler = nil
            if let remaining = self?.buffer.flush() { self?.consumeLine(remaining) }
            self?.process = nil
            self?.onExit?(process.terminationStatus)
        }

        do {
            try process.run()
            self.process = process
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            throw LocalShareError.tunnel("無法啟動公開連線：\(error.localizedDescription)")
        }
    }

    func stop() {
        guard let process else { return }
        self.process = nil
        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { Darwin.kill(pid, SIGKILL) }
            }
        }
    }

    private func consume(_ data: Data) {
        for line in buffer.append(data) { consumeLine(line) }
    }

    private func rotateLogIfNeeded(at logURL: URL) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: logURL.path)
        guard let size = (attributes?[.size] as? NSNumber)?.uint64Value,
              size >= maximumCloudflaredLogSize else { return }

        let previousLogURL = logURL.deletingLastPathComponent()
            .appendingPathComponent("cloudflared.previous.log")
        try? FileManager.default.removeItem(at: previousLogURL)
        try? FileManager.default.moveItem(at: logURL, to: previousLogURL)
    }

    private func consumeLine(_ line: String) {
        onLog?(line)
        guard publicURL == nil,
              let regex = try? NSRegularExpression(pattern: publicURLPattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range, in: line),
              let url = URL(string: String(line[range])) else { return }
        publicURL = url
        onURL?(url)
    }
}

enum SourceKind {
    case directory(URL)
    case origin(URL)
}

private func isLoopbackHost(_ host: String) -> Bool {
    let normalized = host
        .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        .lowercased()
    if normalized == "localhost" || normalized.hasSuffix(".localhost") || normalized == "::1" {
        return true
    }

    let octets = normalized.split(separator: ".", omittingEmptySubsequences: false)
    guard octets.count == 4,
          octets.first == "127",
          octets.allSatisfy({ UInt8($0) != nil }) else { return false }
    return true
}

private func resolveSource(_ rawValue: String) throws -> SourceKind {
    let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { throw LocalShareError.invalidSource("請選擇資料夾，或輸入本機網址。") }

    if value.lowercased().hasPrefix("http://") || value.lowercased().hasPrefix("https://") {
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = url.host else {
            throw LocalShareError.invalidSource("網址格式不正確。")
        }
        guard url.user == nil, url.password == nil else {
            throw LocalShareError.invalidSource("本機網址不可包含帳號或密碼。")
        }
        guard isLoopbackHost(host) else {
            throw LocalShareError.invalidSource("只接受 localhost、127.0.0.1 或 ::1 的本機網址。")
        }
        return .origin(url)
    }

    let fileURL: URL
    if value.lowercased().hasPrefix("file://"), let url = URL(string: value) {
        fileURL = url
    } else {
        fileURL = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw LocalShareError.invalidSource("找不到資料夾：\(fileURL.path)")
    }
    return .directory(fileURL)
}

final class ShareSession {
    private(set) var server: StaticFileServer?
    private(set) var tunnel: TunnelRunner?
    private var probeTask: URLSessionDataTask?
    private var active = false

    func start(
        source: SourceKind,
        onOrigin: @escaping (URL) -> Void,
        onLog: @escaping (String) -> Void,
        onURL: @escaping (URL) -> Void,
        onExit: @escaping (Int32) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        active = true
        switch source {
        case .origin(let url):
            onLog("正在確認本機網址：\(url.absoluteString)")
            probeTask = probeHTTP(url) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.active else { return }
                    self.probeTask = nil
                    switch result {
                    case .success(let response):
                        onLog("本機網址可連線（HTTP \(response.statusCode)）")
                        self.startTunnel(origin: url, onOrigin: onOrigin, onLog: onLog, onURL: onURL, onExit: onExit, onError: onError)
                    case .failure(let error):
                        onError(LocalShareError.server(
                            "本機網址無法連線。請先啟動網站，再重新分享。\n\(error.localizedDescription)"
                        ))
                    }
                }
            }
        case .directory(let url):
            do {
                let server = try StaticFileServer(rootURL: url)
                self.server = server
                server.start { [weak self] result in
                    DispatchQueue.main.async {
                        guard let self, self.active else { return }
                        switch result {
                        case .success(let port):
                            guard let origin = URL(string: "http://127.0.0.1:\(port)") else { return }
                            self.startTunnel(origin: origin, onOrigin: onOrigin, onLog: onLog, onURL: onURL, onExit: onExit, onError: onError)
                        case .failure(let error):
                            onError(error)
                        }
                    }
                }
            } catch {
                onError(error)
            }
        }
    }

    func stop() {
        active = false
        probeTask?.cancel()
        probeTask = nil
        tunnel?.stop()
        tunnel = nil
        server?.stop()
        server = nil
    }

    private func startTunnel(
        origin: URL,
        onOrigin: @escaping (URL) -> Void,
        onLog: @escaping (String) -> Void,
        onURL: @escaping (URL) -> Void,
        onExit: @escaping (Int32) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        guard active else { return }
        onOrigin(origin)
        let tunnel = TunnelRunner()
        self.tunnel = tunnel
        tunnel.onLog = onLog
        tunnel.onURL = onURL
        tunnel.onExit = onExit
        do {
            try tunnel.start(origin: origin)
        } catch {
            onError(error)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private let inputField = SourceInputField()
    private let statusIcon = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "尚未開始分享")
    private let publicURLField = NSTextField()
    private let startButton = NSButton(title: "開始分享", target: nil, action: nil)
    private let stopButton = NSButton(title: "停止分享", target: nil, action: nil)
    private let browseButton = NSButton(title: "選擇資料夾", target: nil, action: nil)
    private let copyButton = NSButton(title: "複製", target: nil, action: nil)
    private let openButton = NSButton(title: "開啟", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let logView = NSTextView()
    private let logScrollView = NSScrollView()
    private var session: ShareSession?
    private var tunnelReady = false
    private var currentOriginURL: URL?
    private var currentPublicURL: URL?
    private var healthTimer: Timer?
    private var healthTask: URLSessionDataTask?
    private var healthFailures = 0
    private var publicURLVerified = false
    private let keepAwake = KeepAwakeController()
    private let lastSourceDefaultsKey = "LocalShare.lastSource"
    private let logDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_Hant_TW")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        buildWindow()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard session != nil else { return .terminateNow }
        guard confirmStopSharing(title: "結束 LocalShare？") else { return .terminateCancel }
        stopCurrentSession(updateStatus: false)
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        session?.stop()
        keepAwake.stop()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard session != nil else { return true }
        guard confirmStopSharing(title: "關閉 LocalShare？") else { return false }
        stopCurrentSession(updateStatus: false)
        return true
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        let aboutItem = NSMenuItem(title: "關於 LocalShare", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())
        let servicesItem = NSMenuItem(title: "服務", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu()
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "隱藏 LocalShare", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let hideOthers = NSMenuItem(title: "隱藏其他項目", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(NSMenuItem(title: "全部顯示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "結束 LocalShare", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "編輯")
        editMenuItem.submenu = editMenu
        editMenu.addItem(NSMenuItem(title: "復原", action: Selector(("undo:")), keyEquivalent: "z"))
        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "剪下", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "複製", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "貼上", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "全選", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "視窗")
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(NSMenuItem(title: "縮到最小", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(NSMenuItem(title: "縮放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        windowMenu.addItem(.separator())
        windowMenu.addItem(NSMenuItem(title: "全部移到最前面", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""))
        NSApp.windowsMenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: "輔助說明")
        helpMenuItem.submenu = helpMenu
        let helpItem = NSMenuItem(title: "LocalShare 使用說明", action: #selector(showHelp), keyEquivalent: "?")
        helpItem.target = self
        helpMenu.addItem(helpItem)
        NSApp.helpMenu = helpMenu
        mainMenu.addItem(helpMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func showAbout() {
        let credits = NSAttributedString(
            string: "將本機網站安全地轉成臨時公開網址。\n內含 Cloudflare cloudflared。",
            attributes: [.foregroundColor: NSColor.secondaryLabelColor]
        )
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "LocalShare",
            .applicationVersion: "版本 \(appVersion)",
            .version: "Build \(appBuild)",
            .credits: credits
        ])
    }

    @objc private func showHelp() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "如何使用 LocalShare"
        alert.informativeText = """
        1. 拖入網站資料夾，或貼上正在執行的 localhost 網址。
        2. 按「開始分享」，等待狀態轉為綠色。
        3. 複製網址給其他人；分享期間請保持 App 開啟。
        4. 完成後按「停止分享」，舊網址會立即失效。
        """
        alert.addButton(withTitle: "了解")
        alert.runModal()
    }

    private func buildWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "LocalShare"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 680, height: 520)
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("LocalShare.mainWindow")

        let background = NSVisualEffectView()
        background.material = .underWindowBackground
        background.blendingMode = .behindWindow
        background.state = .active
        window.contentView = background

        let appIcon = NSImageView()
        appIcon.image = NSApp.applicationIconImage
        appIcon.imageScaling = .scaleProportionallyUpOrDown
        appIcon.widthAnchor.constraint(equalToConstant: 52).isActive = true
        appIcon.heightAnchor.constraint(equalToConstant: 52).isActive = true

        let productName = NSTextField(labelWithString: "LocalShare")
        productName.font = .systemFont(ofSize: 22, weight: .bold)
        let productDescription = NSTextField(labelWithString: "安全地預覽與分享本機網站")
        productDescription.font = .systemFont(ofSize: 13, weight: .regular)
        productDescription.textColor = .secondaryLabelColor
        let productText = NSStackView(views: [productName, productDescription])
        productText.orientation = .vertical
        productText.alignment = .leading
        productText.spacing = 2

        let versionLabel = NSTextField(labelWithString: "v\(appVersion)")
        versionLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        versionLabel.textColor = .tertiaryLabelColor
        let headerSpacer = NSView()
        let header = NSStackView(views: [appIcon, productText, headerSpacer, versionLabel])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 12

        let sourceTitle = NSTextField(labelWithString: "分享來源")
        sourceTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        let sourceDescription = NSTextField(wrappingLabelWithString: "拖入網站資料夾，或貼上已啟動的 localhost 網址。")
        sourceDescription.font = .systemFont(ofSize: 12)
        sourceDescription.textColor = .secondaryLabelColor

        inputField.placeholderString = "/Users/me/Sites/demo  或  http://localhost:3000"
        inputField.font = .systemFont(ofSize: 14)
        inputField.bezelStyle = .roundedBezel
        inputField.focusRingType = .default
        inputField.toolTip = "可拖入資料夾，或貼上 http://localhost 開頭的網址"
        inputField.setAccessibilityLabel("資料夾或本機網址")
        inputField.stringValue = UserDefaults.standard.string(forKey: lastSourceDefaultsKey) ?? ""
        inputField.heightAnchor.constraint(equalToConstant: 34).isActive = true

        browseButton.target = self
        browseButton.action = #selector(chooseFolder)
        browseButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        browseButton.imagePosition = .imageLeading
        browseButton.bezelStyle = .rounded
        browseButton.controlSize = .large
        browseButton.toolTip = "從 Finder 選擇要分享的網站資料夾"

        let sourceRow = NSStackView(views: [inputField, browseButton])
        sourceRow.orientation = .horizontal
        sourceRow.alignment = .centerY
        sourceRow.spacing = 10
        inputField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        startButton.target = self
        startButton.action = #selector(startSharing)
        startButton.bezelStyle = .rounded
        startButton.bezelColor = .controlAccentColor
        startButton.contentTintColor = .white
        startButton.controlSize = .large
        startButton.image = NSImage(systemSymbolName: "arrow.up.forward.app.fill", accessibilityDescription: nil)
        startButton.imagePosition = .imageLeading
        startButton.keyEquivalent = "\r"
        startButton.toolTip = "建立新的臨時公開網址"
        startButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 128).isActive = true

        stopButton.target = self
        stopButton.action = #selector(stopSharing)
        stopButton.bezelStyle = .rounded
        stopButton.controlSize = .large
        stopButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)
        stopButton.imagePosition = .imageLeading
        stopButton.isEnabled = false
        stopButton.toolTip = "停止後目前網址會立即失效"

        let actionSpacer = NSView()
        let actionRow = NSStackView(views: [actionSpacer, stopButton, startButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 8

        let sourceContent = NSStackView(views: [sourceTitle, sourceDescription, sourceRow, actionRow])
        sourceContent.orientation = .vertical
        sourceContent.alignment = .leading
        sourceContent.spacing = 10
        sourceRow.widthAnchor.constraint(equalTo: sourceContent.widthAnchor).isActive = true
        actionRow.widthAnchor.constraint(equalTo: sourceContent.widthAnchor).isActive = true
        let sourceCard = makeCard(containing: sourceContent)

        let shareTitle = NSTextField(labelWithString: "公開連線")
        shareTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        statusIcon.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "連線狀態")
        statusIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
        statusIcon.contentTintColor = .tertiaryLabelColor
        statusIcon.widthAnchor.constraint(equalToConstant: 12).isActive = true
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        statusLabel.lineBreakMode = .byTruncatingTail
        let statusSpacer = NSView()
        let statusRow = NSStackView(views: [statusIcon, progress, statusLabel, statusSpacer])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 7

        publicURLField.placeholderString = "開始分享後會顯示 https://…trycloudflare.com"
        publicURLField.isEditable = false
        publicURLField.isSelectable = true
        publicURLField.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        publicURLField.bezelStyle = .roundedBezel
        publicURLField.focusRingType = .none
        publicURLField.heightAnchor.constraint(equalToConstant: 34).isActive = true
        publicURLField.setAccessibilityLabel("公開網址")

        copyButton.target = self
        copyButton.action = #selector(copyURL)
        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copyButton.imagePosition = .imageLeading
        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .large
        copyButton.isEnabled = false
        copyButton.toolTip = "複製公開網址"

        openButton.target = self
        openButton.action = #selector(openURL)
        openButton.image = NSImage(systemSymbolName: "safari", accessibilityDescription: nil)
        openButton.imagePosition = .imageLeading
        openButton.bezelStyle = .rounded
        openButton.controlSize = .large
        openButton.isEnabled = false
        openButton.toolTip = "在預設瀏覽器測試公開網址"

        let urlRow = NSStackView(views: [publicURLField, copyButton, openButton])
        urlRow.orientation = .horizontal
        urlRow.alignment = .centerY
        urlRow.spacing = 8
        publicURLField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let shareContent = NSStackView(views: [shareTitle, statusRow, urlRow])
        shareContent.orientation = .vertical
        shareContent.alignment = .leading
        shareContent.spacing = 11
        statusRow.widthAnchor.constraint(equalTo: shareContent.widthAnchor).isActive = true
        urlRow.widthAnchor.constraint(equalTo: shareContent.widthAnchor).isActive = true
        let shareCard = makeCard(containing: shareContent)

        let disclosure = NSButton(
            checkboxWithTitle: "顯示診斷記錄",
            target: self,
            action: #selector(toggleLogs(_:))
        )
        disclosure.state = .off
        disclosure.font = .systemFont(ofSize: 12)
        disclosure.toolTip = "發生問題時可展開查看 cloudflared 輸出"

        logView.isEditable = false
        logView.isSelectable = true
        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.textColor = .secondaryLabelColor
        logView.backgroundColor = .clear
        logView.textContainerInset = NSSize(width: 10, height: 8)
        logScrollView.documentView = logView
        logScrollView.hasVerticalScroller = true
        logScrollView.drawsBackground = true
        logScrollView.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.55)
        logScrollView.borderType = .noBorder
        logScrollView.wantsLayer = true
        logScrollView.layer?.cornerRadius = 10
        logScrollView.isHidden = true
        logScrollView.heightAnchor.constraint(equalToConstant: 136).isActive = true

        let warningIcon = NSImageView()
        warningIcon.image = NSImage(systemSymbolName: "lock.shield.fill", accessibilityDescription: nil)
        warningIcon.contentTintColor = .systemOrange
        warningIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        warningIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let warning = NSTextField(
            wrappingLabelWithString: "拿到網址的人都能查看內容。請勿分享密碼、私密檔案、資料庫或管理後台；停止分享後網址會立即失效。"
        )
        warning.textColor = .secondaryLabelColor
        warning.font = .systemFont(ofSize: 11.5)
        let warningRow = NSStackView(views: [warningIcon, warning])
        warningRow.orientation = .horizontal
        warningRow.alignment = .top
        warningRow.spacing = 8
        warning.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [header, sourceCard, shareCard, disclosure, logScrollView, warningRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        sourceCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        shareCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        logScrollView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        warningRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 30),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -30),
            stack.topAnchor.constraint(equalTo: background.topAnchor, constant: 54),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: background.bottomAnchor, constant: -24)
        ])
    }

    private func makeCard(containing content: NSView) -> CardView {
        let card = CardView()
        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)
        ])
        return card
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "選擇"
        if panel.runModal() == .OK, let url = panel.url {
            inputField.stringValue = url.path
            UserDefaults.standard.set(url.path, forKey: lastSourceDefaultsKey)
        }
    }

    @objc private func startSharing() {
        do {
            let source = try resolveSource(inputField.stringValue)
            UserDefaults.standard.set(
                inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                forKey: lastSourceDefaultsKey
            )
            stopCurrentSession(updateStatus: false)
            setRunningState(starting: true)
            updateStatus("正在建立安全連線…", color: .controlAccentColor, spinning: true)
            appendLog("開始準備分享")

            let session = ShareSession()
            self.session = session
            session.start(
                source: source,
                onOrigin: { [weak self] origin in
                    self?.onMain {
                        self?.currentOriginURL = origin
                        self?.appendLog("本機來源：\(origin.absoluteString)")
                    }
                },
                onLog: { [weak self] line in self?.onMain { self?.appendLog(line) } },
                onURL: { [weak self] url in self?.onMain { self?.didReceivePublicURL(url) } },
                onExit: { [weak self] status in self?.onMain { self?.didExit(status: status) } },
                onError: { [weak self] error in self?.onMain { self?.showError(error) } }
            )
        } catch {
            showError(error)
        }
    }

    @objc private func stopSharing() {
        guard session != nil else { return }
        guard confirmStopSharing(title: "停止分享？") else { return }
        stopCurrentSession(updateStatus: true)
    }

    private func stopCurrentSession(updateStatus: Bool) {
        let staleURL = currentPublicURL?.absoluteString
        healthTimer?.invalidate()
        healthTimer = nil
        healthTask?.cancel()
        healthTask = nil
        keepAwake.stop()
        session?.stop()
        session = nil
        tunnelReady = false
        currentOriginURL = nil
        currentPublicURL = nil
        healthFailures = 0
        publicURLVerified = false
        progress.stopAnimation(nil)
        startButton.isEnabled = true
        stopButton.isEnabled = false
        inputField.isEnabled = true
        browseButton.isEnabled = true
        startButton.title = "開始分享"
        startButton.image = NSImage(systemSymbolName: "arrow.up.forward.app.fill", accessibilityDescription: nil)
        copyButton.isEnabled = false
        openButton.isEnabled = false
        publicURLField.stringValue = ""
        if let staleURL, NSPasteboard.general.string(forType: .string) == staleURL {
            NSPasteboard.general.clearContents()
        }
        if updateStatus {
            self.updateStatus("分享已停止；舊網址已失效", color: .secondaryLabelColor, spinning: false)
            appendLog("分享已停止")
        }
    }

    private func setRunningState(starting: Bool) {
        startButton.isEnabled = !starting
        stopButton.isEnabled = starting
        inputField.isEnabled = !starting
        browseButton.isEnabled = !starting
        startButton.title = starting ? "正在連線" : "開始分享"
        copyButton.isEnabled = false
        openButton.isEnabled = false
        publicURLField.stringValue = ""
        progress.startAnimation(nil)
        if starting { keepAwake.start() }
    }

    private func didReceivePublicURL(_ url: URL) {
        currentPublicURL = url
        tunnelReady = true
        publicURLVerified = false
        healthFailures = 0
        publicURLField.stringValue = url.absoluteString
        copyButton.isEnabled = true
        openButton.isEnabled = true
        startButton.title = "分享中"
        startButton.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        updateStatus("網址已建立並複製，正在等待 DNS 生效…", color: .systemOrange, spinning: true)
        appendLog("已取得並複製公開網址；穿隧保持執行，正在等待 DNS：\(url.absoluteString)")
        verifyPublicURL(url, attempt: 1)
    }

    private func verifyPublicURL(_ url: URL, attempt: Int) {
        guard currentPublicURL == url, session != nil else { return }
        healthTask?.cancel()
        healthTask = probeHTTP(url, timeout: 8) { [weak self] result in
            self?.onMain {
                guard let self, self.currentPublicURL == url, self.session != nil else { return }
                self.healthTask = nil
                switch result {
                case .success(let response) where response.isPubliclyHealthy:
                    self.markPublicURLReady(url, statusCode: response.statusCode)
                case .success(let response):
                    self.retryPublicVerification(
                        url,
                        attempt: attempt,
                        detail: "HTTP \(response.statusCode)"
                    )
                case .failure(let error):
                    self.retryPublicVerification(
                        url,
                        attempt: attempt,
                        detail: error.localizedDescription
                    )
                }
            }
        }
    }

    private func retryPublicVerification(_ url: URL, attempt: Int, detail: String) {
        appendLog("公開網址驗證第 \(attempt) 次未通過：\(detail)")
        guard attempt < publicVerificationAttemptLimit else {
            updateStatus(
                "穿隧仍在分享；此 Mac 尚未解析新網址，可稍候或先用手機測試",
                color: .systemOrange,
                spinning: false
            )
            appendLog("本機公開網址驗證尚未成功，但穿隧不會停止；已改由背景健康檢查繼續確認")
            startHealthMonitoring()
            return
        }
        updateStatus(
            "網址已建立，等待 DNS 生效（\(attempt)/\(publicVerificationAttemptLimit)）…",
            color: .systemOrange,
            spinning: true
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.verifyPublicURL(url, attempt: attempt + 1)
        }
    }

    private func markPublicURLReady(_ url: URL, statusCode: Int) {
        tunnelReady = true
        publicURLVerified = true
        healthFailures = 0
        updateStatus(
            "分享中（HTTP \(statusCode)）— 請保持 App 開啟",
            color: .systemGreen,
            spinning: false
        )
        copyButton.isEnabled = true
        openButton.isEnabled = true
        appendLog("公開網址驗證成功：\(url.absoluteString)（HTTP \(statusCode)）")
        startHealthMonitoring()
    }

    private func startHealthMonitoring() {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: healthCheckInterval, repeats: true) { [weak self] _ in
            self?.checkPublicHealth()
        }
        healthTimer?.tolerance = 3
    }

    private func checkPublicHealth() {
        guard healthTask == nil, let url = currentPublicURL, tunnelReady else { return }
        healthTask = probeHTTP(url, timeout: 7) { [weak self] result in
            self?.onMain {
                guard let self, self.currentPublicURL == url, self.tunnelReady else { return }
                self.healthTask = nil
                switch result {
                case .success(let response) where response.isPubliclyHealthy:
                    self.publicURLVerified = true
                    self.healthFailures = 0
                    self.updateStatus(
                        "分享中（HTTP \(response.statusCode)）— 請保持 App 開啟",
                        color: .systemGreen,
                        spinning: false
                    )
                    self.copyButton.isEnabled = true
                    self.openButton.isEnabled = true
                case .success(let response):
                    self.recordHealthFailure("HTTP \(response.statusCode)")
                case .failure(let error):
                    self.recordHealthFailure(error.localizedDescription)
                }
            }
        }
    }

    private func recordHealthFailure(_ detail: String) {
        publicURLVerified = false
        healthFailures += 1
        appendLog("公開網址健康檢查失敗：\(detail)")
        guard healthFailures >= 2 else {
            updateStatus("公開網址連線不穩，正在再次確認…", color: .systemOrange, spinning: false)
            return
        }
        updateStatus(
            "穿隧仍在執行，但公開網址暫時無法確認：\(detail)",
            color: .systemOrange,
            spinning: false
        )
        copyButton.isEnabled = true
        openButton.isEnabled = true
    }

    private func confirmStopSharing(title: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = "停止或關閉後，目前的公開網址會立即失效，其他人將看到 502 或無法連線。"
        alert.addButton(withTitle: "繼續分享")
        alert.addButton(withTitle: "停止並讓網址失效")
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func didExit(status: Int32) {
        guard session != nil else { return }
        if tunnelReady {
            stopCurrentSession(updateStatus: false)
            updateStatus("公開連線已中斷（代碼 \(status)）", color: .systemRed, spinning: false)
        } else {
            showError(LocalShareError.tunnel("無法建立公開網址（cloudflared 結束代碼 \(status)）。請展開連線記錄查看原因。"))
        }
    }

    private func showError(_ error: Error) {
        stopCurrentSession(updateStatus: false)
        updateStatus(error.localizedDescription, color: .systemRed, spinning: false)
        appendLog("錯誤：\(error.localizedDescription)")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "LocalShare 無法開始分享"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    @objc private func copyURL() {
        guard !publicURLField.stringValue.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(publicURLField.stringValue, forType: .string)
        if publicURLVerified {
            updateStatus("網址已複製；目前仍在分享中", color: .systemGreen, spinning: false)
        } else {
            updateStatus("網址已複製；若剛建立，請稍候 DNS 生效後再分享", color: .systemOrange, spinning: false)
        }
    }

    @objc private func openURL() {
        guard let url = URL(string: publicURLField.stringValue) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func toggleLogs(_ sender: NSButton) {
        let showing = sender.state == .on
        guard logScrollView.isHidden == showing else { return }
        logScrollView.isHidden = !showing
        var frame = window.frame
        let delta: CGFloat = showing ? 150 : -150
        frame.origin.y -= delta
        frame.size.height += delta
        window.setFrame(frame, display: true, animate: true)
    }

    private func appendLog(_ line: String) {
        let timestamp = logDateFormatter.string(from: Date())
        let clean = line.replacingOccurrences(of: "\u{001B}", with: "")
        guard let storage = logView.textStorage else { return }
        storage.append(NSAttributedString(
            string: "[\(timestamp)] \(clean)\n",
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        ))
        if storage.length > maximumLogLength {
            let overflow = storage.length - maximumLogLength
            let text = storage.string as NSString
            let newline = text.range(
                of: "\n",
                options: [],
                range: NSRange(location: overflow, length: storage.length - overflow)
            )
            let removalLength = newline.location == NSNotFound ? overflow : newline.location + newline.length
            storage.deleteCharacters(in: NSRange(location: 0, length: removalLength))
        }
        logView.scrollToEndOfDocument(nil)
    }

    private func updateStatus(_ message: String, color: NSColor, spinning: Bool) {
        statusLabel.stringValue = message
        statusLabel.textColor = color
        statusIcon.contentTintColor = color
        statusIcon.isHidden = spinning
        if spinning {
            progress.startAnimation(nil)
        } else {
            progress.stopAnimation(nil)
        }
    }

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }
}

private func printHelp() {
    print("""
    LocalShare \(appVersion) — 將本機資料夾或網站暫時公開

    用法：
      LocalShare                       開啟圖形介面
      LocalShare doctor [--json]       檢查執行環境
      LocalShare serve <資料夾> [--json]
                                       只啟動本機靜態網站
      LocalShare share <路徑或網址> [--json]
                                       建立 trycloudflare.com 公開網址
      LocalShare --help                顯示本說明

    範例：
      LocalShare share ./public
      LocalShare share http://localhost:3000
      LocalShare --json doctor

    share 與 serve 會持續執行，按 Control-C 停止。
    Quick Tunnel 適合臨時預覽，不提供固定網址或上線服務保證。
    """)
}

private func cloudflaredVersion(at url: URL) -> String? {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = url
    process.arguments = ["--version"]
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
        return nil
    }
}

private func runDoctor(json: Bool) -> Never {
    let executable = bundledCloudflaredURL()
    let version = executable.flatMap(cloudflaredVersion)
    let ok = executable != nil && version != nil
    if json {
        let data: [String: Any] = [
            "localshare_version": appVersion,
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "architecture": ProcessInfo.processInfo.machineArchitecture,
            "cloudflared_found": executable != nil,
            "cloudflared_path": executable?.path ?? NSNull(),
            "cloudflared_version": version ?? NSNull(),
            "auth_required": false,
            "quick_tunnel": true,
            "static_folder_server": true
        ]
        print(jsonString([
            "ok": ok,
            "data": data
        ]))
    } else {
        print("LocalShare \(appVersion)")
        print("cloudflared：\(version ?? "找不到")")
        print("資料夾伺服器：可用")
        print("Quick Tunnel 帳號：不需要")
        print(ok ? "狀態：可以使用" : "狀態：缺少 cloudflared")
    }
    exit(ok ? 0 : 1)
}

private extension ProcessInfo {
    var machineArchitecture: String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }
}

private var cliSession: ShareSession?
private var cliServer: StaticFileServer?
private var cliSignalSources: [DispatchSourceSignal] = []

private func installSignalHandlers(cleanup: @escaping () -> Void) {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    intSource.setEventHandler { cleanup(); exit(0) }
    termSource.setEventHandler { cleanup(); exit(0) }
    intSource.resume()
    termSource.resume()
    cliSignalSources = [intSource, termSource]
}

private func runServe(source: String, json: Bool) -> Never {
    do {
        guard case .directory(let url) = try resolveSource(source) else {
            throw LocalShareError.invalidSource("serve 只接受資料夾路徑。")
        }
        let server = try StaticFileServer(rootURL: url)
        cliServer = server
        server.start { result in
            switch result {
            case .success(let port):
                let origin = "http://127.0.0.1:\(port)"
                if json { print(jsonString(["ok": true, "data": ["origin_url": origin, "root": url.path]])) }
                else { print("本機網址：\(origin)\n按 Control-C 停止。") }
                fflush(stdout)
            case .failure(let error):
                if json { print(jsonString(["ok": false, "error": ["code": "server_failed", "message": error.localizedDescription]])) }
                else { fputs("錯誤：\(error.localizedDescription)\n", stderr) }
                exit(1)
            }
        }
        installSignalHandlers { cliServer?.stop() }
        dispatchMain()
    } catch {
        if json { print(jsonString(["ok": false, "error": ["code": "invalid_source", "message": error.localizedDescription]])) }
        else { fputs("錯誤：\(error.localizedDescription)\n", stderr) }
        exit(2)
    }
}

private func runShare(source: String, json: Bool) -> Never {
    do {
        let resolved = try resolveSource(source)
        let session = ShareSession()
        cliSession = session
        session.start(
            source: resolved,
            onOrigin: { origin in
                if !json { fputs("本機來源：\(origin.absoluteString)\n", stderr) }
            },
            onLog: { line in
                if !json { fputs("\(line)\n", stderr) }
            },
            onURL: { url in
                if json { print(jsonString(["ok": true, "data": ["public_url": url.absoluteString]])) }
                else { print("\n公開網址：\(url.absoluteString)\n按 Control-C 停止分享。") }
                fflush(stdout)
            },
            onExit: { status in
                if json { print(jsonString(["ok": false, "error": ["code": "tunnel_exited", "message": "cloudflared 已結束", "status": status]])) }
                else { fputs("公開連線已結束（代碼 \(status)）。\n", stderr) }
                exit(status == 0 ? 0 : 1)
            },
            onError: { error in
                if json { print(jsonString(["ok": false, "error": ["code": "start_failed", "message": error.localizedDescription]])) }
                else { fputs("錯誤：\(error.localizedDescription)\n", stderr) }
                exit(1)
            }
        )
        installSignalHandlers { cliSession?.stop() }
        dispatchMain()
    } catch {
        if json { print(jsonString(["ok": false, "error": ["code": "invalid_source", "message": error.localizedDescription]])) }
        else { fputs("錯誤：\(error.localizedDescription)\n", stderr) }
        exit(2)
    }
}

private func runCLIIfNeeded() -> Bool {
    var arguments = Array(CommandLine.arguments.dropFirst())
    guard !arguments.isEmpty else { return false }
    let json = arguments.contains("--json")
    arguments.removeAll { $0 == "--json" }
    guard let command = arguments.first else {
        printHelp()
        return true
    }
    switch command {
    case "--help", "-h", "help":
        printHelp()
        return true
    case "--version", "version":
        print(appVersion)
        return true
    case "doctor":
        runDoctor(json: json)
    case "serve":
        guard arguments.count == 2 else {
            if json { print(jsonString(["ok": false, "error": ["code": "usage", "message": "用法：LocalShare serve <資料夾> [--json]"]])) }
            else { fputs("用法：LocalShare serve <資料夾> [--json]\n", stderr) }
            exit(2)
        }
        runServe(source: arguments[1], json: json)
    case "share":
        guard arguments.count == 2 else {
            if json { print(jsonString(["ok": false, "error": ["code": "usage", "message": "用法：LocalShare share <路徑或網址> [--json]"]])) }
            else { fputs("用法：LocalShare share <路徑或網址> [--json]\n", stderr) }
            exit(2)
        }
        runShare(source: arguments[1], json: json)
    default:
        if json { print(jsonString(["ok": false, "error": ["code": "unknown_command", "message": "未知命令：\(command)"]])) }
        else { fputs("未知命令：\(command)\n\n", stderr); printHelp() }
        exit(2)
    }
}

if !runCLIIfNeeded() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}

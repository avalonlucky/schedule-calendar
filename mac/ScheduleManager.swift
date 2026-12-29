import AppKit
import CryptoKit
import Darwin
import Foundation

let APP_ID = "project-calendar-local"
let DATA_FILENAME = "日程数据.json"
let BASE_PORT: UInt16 = 17823
let UPDATE_SOURCES = [
    "https://raw.githubusercontent.com/avalonlucky/schedule-calendar/main",
    "https://cdn.jsdelivr.net/gh/avalonlucky/schedule-calendar@main"
]

// MARK: - Config & File Storage

struct StorageConfig: Codable {
    var storageDir: String?
    var bookmarkBase64: String?
}

final class StorageManager {
    private let lock = NSLock()
    let configPath: String
    let bundleHtmlPath: String
    let externalHtmlPath: String
    let cachedHtmlPath: String
    var onStorageChanged: ((String?) -> Void)?

    init(configPath: String, bundleHtmlPath: String, externalHtmlPath: String) {
        self.configPath = configPath
        self.bundleHtmlPath = bundleHtmlPath
        self.externalHtmlPath = externalHtmlPath
        let cfgDir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        self.cachedHtmlPath = cfgDir.appendingPathComponent("web/项目日历.html").path
    }

    func loadConfig() -> StorageConfig {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
              let cfg = try? JSONDecoder().decode(StorageConfig.self, from: data) else {
            return StorageConfig(storageDir: nil, bookmarkBase64: nil)
        }
        return cfg
    }

    func saveConfig(_ cfg: StorageConfig) throws {
        let url = URL(fileURLWithPath: configPath)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(cfg)
        try atomicWrite(data: data, to: url)
    }

    func resolveStorageURL() -> (url: URL?, rawPath: String?) {
        let cfg = loadConfig()
        if let b64 = cfg.bookmarkBase64, let bmData = Data(base64Encoded: b64) {
            var stale = false
            if let resolved = try? URL(resolvingBookmarkData: bmData, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                if stale, let refreshed = try? resolved.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                    var updated = cfg
                    updated.storageDir = resolved.path
                    updated.bookmarkBase64 = refreshed.base64EncodedString()
                    try? saveConfig(updated)
                }
                return (resolved, resolved.path)
            }
        }
        if let path = cfg.storageDir, !path.isEmpty {
            return (URL(fileURLWithPath: path), path)
        }
        return (nil, nil)
    }

    func extractVersion(from data: Data) -> String {
        guard let prefix = String(data: data.prefix(2048), encoding: .utf8),
              let range = prefix.range(of: #"name="app-version"\s+content="([^"]+)""#, options: .regularExpression) else {
            return "0.0.0"
        }
        let match = String(prefix[range])
        if let cRange = match.range(of: #"content="([^"]+)""#, options: .regularExpression) {
            return String(match[cRange]).replacingOccurrences(of: "content=\"", with: "").replacingOccurrences(of: "\"", with: "")
        }
        return "0.0.0"
    }

    func compareVersions(_ a: String, _ b: String) -> Int {
        let pa = a.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "v", with: "", options: [.anchored, .caseInsensitive]).split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "v", with: "", options: [.anchored, .caseInsensitive]).split(separator: ".").map { Int($0) ?? 0 }
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va > vb { return 1 }
            if va < vb { return -1 }
        }
        return 0
    }

    func readHtmlData() throws -> (Data, String) {
        // 优先尝试同目录的 项目日历.html（若存在且可读）
        let extURL = URL(fileURLWithPath: externalHtmlPath)
        if let data = try? Data(contentsOf: extURL), !data.isEmpty {
            return (data, externalHtmlPath)
        }
        let bundleURL = URL(fileURLWithPath: bundleHtmlPath)
        let bundleData = try Data(contentsOf: bundleURL)
        let bundleVer = extractVersion(from: bundleData)

        let cacheURL = URL(fileURLWithPath: cachedHtmlPath)
        if let cacheData = try? Data(contentsOf: cacheURL), !cacheData.isEmpty {
            let cacheVer = extractVersion(from: cacheData)
            if compareVersions(cacheVer, bundleVer) >= 0 {
                return (cacheData, cachedHtmlPath)
            }
        }
        return (bundleData, bundleHtmlPath)
    }

    func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func fetchFromSources(relativePath: String, timeout: TimeInterval = 6.0) throws -> Data {
        let encoded = relativePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relativePath
        var lastError: Error = NSError(domain: "Update", code: -1, userInfo: [NSLocalizedDescriptionKey: "网络请求失败"])
        for base in UPDATE_SOURCES {
            let urlStr = "\(base)/\(encoded)?t=\(Int(Date().timeIntervalSince1970))"
            guard let url = URL(string: urlStr) else { continue }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            req.setValue("ScheduleManager/2.1", forHTTPHeaderField: "User-Agent")
            let sem = DispatchSemaphore(value: 0)
            var gotData: Data? = nil
            var gotStatus = 0
            var gotErr: Error? = nil
            URLSession.shared.dataTask(with: req) { data, resp, err in
                defer { sem.signal() }
                gotErr = err
                if let http = resp as? HTTPURLResponse { gotStatus = http.statusCode }
                gotData = data
            }.resume()
            if sem.wait(timeout: .now() + timeout + 0.5) == .timedOut {
                lastError = NSError(domain: "Update", code: -1001, userInfo: [NSLocalizedDescriptionKey: "连接更新服务器超时"])
                continue
            }
            if let err = gotErr {
                lastError = err
                continue
            }
            if gotStatus == 200, let d = gotData, !d.isEmpty {
                return d
            }
            lastError = NSError(domain: "Update", code: gotStatus, userInfo: [NSLocalizedDescriptionKey: "更新源返回状态 \(gotStatus)"])
        }
        throw lastError
    }

    func checkUpdate() -> (status: Int, payload: [String: Any]) {
        do {
            let (curData, _) = try readHtmlData()
            let curVer = extractVersion(from: curData)
            let raw = try fetchFromSources(relativePath: "version.json", timeout: 5.0)
            guard let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
                  let remoteVer = obj["version"] as? String else {
                return (502, ["error": "远端版本信息格式无效"])
            }
            let notes = (obj["notes"] as? String) ?? ""
            let updatedAt = (obj["updatedAt"] as? String) ?? ""
            let hasUpdate = compareVersions(remoteVer, curVer) > 0
            return (200, [
                "ok": true,
                "currentVersion": curVer,
                "version": remoteVer,
                "notes": notes,
                "updatedAt": updatedAt,
                "hasUpdate": hasUpdate
            ])
        } catch {
            return (502, ["error": error.localizedDescription])
        }
    }

    func applyUpdate() -> (status: Int, payload: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        do {
            let metaRaw = try fetchFromSources(relativePath: "version.json", timeout: 6.0)
            guard let obj = (try? JSONSerialization.jsonObject(with: metaRaw)) as? [String: Any],
                  let remoteVer = obj["version"] as? String else {
                return (502, ["error": "无法解析远端版本清单"])
            }
            let htmlFile = (obj["htmlFile"] as? String) ?? "项目日历.html"
            let expectedSha = ((obj["sha256"] as? String) ?? "").lowercased()
            let htmlData = try fetchFromSources(relativePath: htmlFile, timeout: 15.0)
            guard let text = String(data: htmlData, encoding: .utf8),
                  text.contains("<!doctype html>") && text.contains("日程管理") else {
                return (502, ["error": "下载的更新文件不完整"])
            }
            if !expectedSha.isEmpty {
                let actualSha = sha256Hex(htmlData)
                if actualSha != expectedSha {
                    return (502, ["error": "更新文件校验失败（SHA-256 不匹配），已取消更新"])
                }
            }
            let cacheURL = URL(fileURLWithPath: cachedHtmlPath)
            try atomicWrite(data: htmlData, to: cacheURL)
            return (200, [
                "ok": true,
                "version": remoteVer
            ])
        } catch {
            return (502, ["error": error.localizedDescription])
        }
    }

    func atomicWrite(data: Data, to fileURL: URL) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmpURL, options: [])
            if let fh = try? FileHandle(forWritingTo: tmpURL) {
                try? fh.synchronize()
                try? fh.close()
            }
            if rename(tmpURL.path, fileURL.path) != 0 {
                let err = String(cString: strerror(errno))
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "写入替换失败：\(err)"])
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            throw error
        }
    }

    func readDataFile(in dirURL: URL) throws -> (exists: Bool, content: String?) {
        let fileURL = dirURL.appendingPathComponent(DATA_FILENAME)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            return (false, nil)
        }
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        return (true, text)
    }

    func getStorageState() -> (status: Int, payload: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }

        let (resolvedURL, rawPath) = resolveStorageURL()
        guard let dirURL = resolvedURL, let dirPath = rawPath else {
            return (200, [
                "configured": false,
                "missingDir": false,
                "dir": NSNull(),
                "dirName": NSNull(),
                "exists": false,
                "data": NSNull()
            ])
        }

        var isDir: ObjCBool = false
        let existsDir = FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir) && isDir.boolValue
        let dirName = dirURL.lastPathComponent.isEmpty ? dirPath : dirURL.lastPathComponent
        if !existsDir {
            return (200, [
                "configured": true,
                "missingDir": true,
                "dir": dirPath,
                "dirName": dirName,
                "exists": false,
                "data": NSNull()
            ])
        }

        do {
            let (exists, content) = try readDataFile(in: dirURL)
            return (200, [
                "configured": true,
                "missingDir": false,
                "dir": dirURL.path,
                "dirName": dirName,
                "exists": exists,
                "data": content ?? NSNull()
            ])
        } catch {
            return (500, ["error": "读取数据失败：\(error.localizedDescription)"])
        }
    }

    func previewDirectory(_ dirURL: URL) -> (status: Int, payload: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        do {
            let (exists, content) = try readDataFile(in: dirURL)
            return (200, [
                "cancelled": false,
                "dir": dirURL.path,
                "dirName": dirURL.lastPathComponent.isEmpty ? dirURL.path : dirURL.lastPathComponent,
                "exists": exists,
                "data": content ?? NSNull()
            ])
        } catch {
            return (500, ["error": "无法读取所选文件夹：\(error.localizedDescription)"])
        }
    }

    func setFolder(dirPath: String, writeData: String?) -> (status: Int, payload: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }

        let dirURL = URL(fileURLWithPath: (dirPath as NSString).standardizingPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            return (400, ["error": "所选文件夹不存在或无权访问"])
        }

        do {
            let fileURL = dirURL.appendingPathComponent(DATA_FILENAME)
            var exists = false
            var verify: String? = nil

            if let text = writeData {
                guard let raw = text.data(using: .utf8) else {
                    return (400, ["error": "数据编码异常"])
                }
                try atomicWrite(data: raw, to: fileURL)
                let check = try readDataFile(in: dirURL)
                guard check.exists, check.content == text else {
                    return (500, ["error": "写入后核对失败"])
                }
                exists = true
                verify = text
            } else {
                let check = try readDataFile(in: dirURL)
                exists = check.exists
                verify = check.content
            }

            let bm = try? dirURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            let cfg = StorageConfig(storageDir: dirURL.path, bookmarkBase64: bm?.base64EncodedString())
            try saveConfig(cfg)

            DispatchQueue.main.async { [weak self] in
                self?.onStorageChanged?(dirURL.path)
            }

            return (200, [
                "ok": true,
                "dir": dirURL.path,
                "dirName": dirURL.lastPathComponent.isEmpty ? dirURL.path : dirURL.lastPathComponent,
                "exists": exists,
                "data": verify ?? NSNull()
            ])
        } catch {
            return (500, ["error": "保存存储位置失败：\(error.localizedDescription)"])
        }
    }

    func saveData(text: String, expectedPrevious: String?, force: Bool) -> (status: Int, payload: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }

        let (resolvedURL, _) = resolveStorageURL()
        guard let dirURL = resolvedURL else {
            return (428, ["error": "尚未设置或无法访问存储位置"])
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            return (428, ["error": "存储文件夹不存在或暂时无法访问"])
        }

        do {
            let (exists, current) = try readDataFile(in: dirURL)
            if !force, exists, let exp = expectedPrevious, current != exp {
                return (409, [
                    "error": "文件夹数据已变化，请刷新页面或重新核对版本",
                    "current": current ?? NSNull()
                ])
            }
            if !exists || current != text {
                guard let raw = text.data(using: .utf8) else {
                    return (400, ["error": "数据编码异常"])
                }
                let fileURL = dirURL.appendingPathComponent(DATA_FILENAME)
                try atomicWrite(data: raw, to: fileURL)
                let check = try readDataFile(in: dirURL)
                guard check.exists, check.content == text else {
                    return (500, ["error": "写入后核对失败"])
                }
            }
            return (200, [
                "ok": true,
                "dir": dirURL.path,
                "dirName": dirURL.lastPathComponent.isEmpty ? dirURL.path : dirURL.lastPathComponent
            ])
        } catch {
            return (500, ["error": error.localizedDescription])
        }
    }
}

// MARK: - Lightweight Local HTTP/1.1 Server (127.0.0.1 only)

final class LocalHTTPServer {
    private var listenFD: Int32 = -1
    private var running = false
    private let storage: StorageManager
    private let defaultBrowseDir: String
    private let onRequestShutdown: () -> Void
    private(set) var port: UInt16 = 0

    init(storage: StorageManager, defaultBrowseDir: String, onRequestShutdown: @escaping () -> Void) {
        self.storage = storage
        self.defaultBrowseDir = defaultBrowseDir
        self.onRequestShutdown = onRequestShutdown
    }

    func start(preferredPort: UInt16, maxAttempts: UInt16 = 11) -> UInt16? {
        for offset in 0..<maxAttempts {
            let candidate = preferredPort &+ offset
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { continue }

            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = candidate.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindRes == 0 && listen(fd, 64) == 0 {
                self.listenFD = fd
                self.port = candidate
                self.running = true
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.acceptLoop()
                }
                return candidate
            }
            close(fd)
        }
        return nil
    }

    func stop() {
        running = false
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
    }

    private func acceptLoop() {
        while running {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if !running { break }
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func readRequest(fd: Int32) -> (method: String, path: String, headers: [String: String], body: Data)? {
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        var chunk = [UInt8](repeating: 0, count: 8192)
        var headerEndRange: Range<Data.Index>? = nil

        while headerEndRange == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
            headerEndRange = buffer.range(of: delimiter)
            if buffer.count > 1_048_576 { return nil }
        }

        guard let range = headerEndRange else { return nil }
        let headerData = buffer.subdata(in: 0..<range.lowerBound)
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        var body = buffer.subdata(in: range.upperBound..<buffer.count)
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        if contentLength > 50_000_000 { return nil }
        while body.count < contentLength {
            let remaining = contentLength - body.count
            let n = recv(fd, &chunk, min(chunk.count, remaining), 0)
            if n <= 0 { break }
            body.append(chunk, count: n)
        }
        return (method, path, headers, body)
    }

    private func isLocalRequest(headers: [String: String]) -> Bool {
        let hostRaw = (headers["host"] ?? "").lowercased()
        let host = hostRaw.split(separator: ":").first.map(String.init) ?? ""
        guard host == "127.0.0.1" || host == "localhost" else { return false }
        if let origin = headers["origin"], !origin.isEmpty {
            guard let url = URL(string: origin),
                  let oh = url.host?.lowercased(),
                  oh == "127.0.0.1" || oh == "localhost" else {
                return false
            }
        }
        return true
    }

    private func sendResponse(fd: Int32, status: Int, contentType: String, body: Data) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 204: reason = "No Content"
        case 400: reason = "Bad Request"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 409: reason = "Conflict"
        case 428: reason = "Precondition Required"
        default: reason = "Internal Server Error"
        }

        let header =
            "HTTP/1.1 \(status) \(reason)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Connection: close\r\n\r\n"

        var out = Data(header.utf8)
        out.append(body)
        out.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < out.count {
                let n = send(fd, base.advanced(by: sent), out.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func sendJSON(fd: Int32, status: Int, payload: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{}".utf8)
        sendResponse(fd: fd, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        guard let req = readRequest(fd: fd) else { return }
        if !isLocalRequest(headers: req.headers) {
            sendJSON(fd: fd, status: 403, payload: ["error": "Forbidden host or origin"])
            return
        }

        if req.method == "GET" {
            switch req.path {
            case "/", "/index.html":
                do {
                    let (data, _) = try storage.readHtmlData()
                    sendResponse(fd: fd, status: 200, contentType: "text/html; charset=utf-8", body: data)
                } catch {
                    sendJSON(fd: fd, status: 500, payload: ["error": error.localizedDescription])
                }
                return

            case "/favicon.ico":
                sendResponse(fd: fd, status: 204, contentType: "image/x-icon", body: Data())
                return

            case "/api/health":
                sendJSON(fd: fd, status: 200, payload: [
                    "ok": true,
                    "app": APP_ID,
                    "native": true,
                    "platform": "darwin",
                    "configPath": storage.configPath
                ])
                return

            case "/api/storage":
                let res = storage.getStorageState()
                sendJSON(fd: fd, status: res.status, payload: res.payload)
                return

            case "/api/check-update":
                let res = storage.checkUpdate()
                sendJSON(fd: fd, status: res.status, payload: res.payload)
                return

            default:
                sendJSON(fd: fd, status: 404, payload: ["error": "Not found"])
                return
            }
        }

        if req.method == "POST" {
            switch req.path {
            case "/api/choose-folder":
                let currentDir = storage.resolveStorageURL().rawPath ?? defaultBrowseDir
                var selectedURL: URL? = nil
                DispatchQueue.main.sync {
                    NSApp.activate(ignoringOtherApps: true)
                    let panel = NSOpenPanel()
                    panel.title = "选择日程数据存储位置"
                    panel.message = "请选择一个文件夹用于保存「\(DATA_FILENAME)」，设置后刷新和关机重启都会默认使用此位置。"
                    panel.prompt = "选择此文件夹"
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.allowsMultipleSelection = false
                    if !currentDir.isEmpty && FileManager.default.fileExists(atPath: currentDir) {
                        panel.directoryURL = URL(fileURLWithPath: currentDir)
                    } else {
                        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
                    }
                    if panel.runModal() == .OK {
                        selectedURL = panel.url
                    }
                }
                guard let url = selectedURL else {
                    sendJSON(fd: fd, status: 200, payload: ["cancelled": true])
                    return
                }
                let res = storage.previewDirectory(url)
                sendJSON(fd: fd, status: res.status, payload: res.payload)
                return

            case "/api/set-folder":
                guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
                      let dir = obj["dir"] as? String, !dir.isEmpty else {
                    sendJSON(fd: fd, status: 400, payload: ["error": "缺少有效的目录路径"])
                    return
                }
                let writeData = obj["writeData"] as? String
                let res = storage.setFolder(dirPath: dir, writeData: writeData)
                sendJSON(fd: fd, status: res.status, payload: res.payload)
                return

            case "/api/data":
                guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
                      let text = obj["data"] as? String else {
                    sendJSON(fd: fd, status: 400, payload: ["error": "数据内容无效"])
                    return
                }
                let expectedPrevious = obj["expectedPrevious"] as? String
                let force = (obj["force"] as? Bool) ?? false
                let res = storage.saveData(text: text, expectedPrevious: expectedPrevious, force: force)
                sendJSON(fd: fd, status: res.status, payload: res.payload)
                return

            case "/api/reveal-folder":
                guard let dir = storage.resolveStorageURL().rawPath else {
                    sendJSON(fd: fd, status: 400, payload: ["error": "尚未设置存储位置"])
                    return
                }
                DispatchQueue.main.async {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir)
                }
                sendJSON(fd: fd, status: 200, payload: ["ok": true])
                return

            case "/api/apply-update":
                let res = storage.applyUpdate()
                sendJSON(fd: fd, status: res.status, payload: res.payload)
                return

            case "/api/shutdown":
                sendJSON(fd: fd, status: 200, payload: ["ok": true])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.onRequestShutdown()
                }
                return

            default:
                sendJSON(fd: fd, status: 404, payload: ["error": "Not found"])
                return
            }
        }

        sendJSON(fd: fd, status: 404, payload: ["error": "Method not allowed"])
    }
}

// MARK: - Helper to check existing running instance

func findRunningServicePort(basePort: UInt16, maxAttempts: UInt16 = 11) -> UInt16? {
    for offset in 0..<maxAttempts {
        let port = basePort &+ offset
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/health") else { continue }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.3)
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        var matched = false
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let data = data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (obj["app"] as? String) == APP_ID,
                  (obj["native"] as? Bool) == true else { return }
            matched = true
        }.resume()
        _ = sem.wait(timeout: .now() + 0.4)
        if matched { return port }
    }
    return nil
}

// MARK: - App Delegate (Menu Bar + Auto Open Browser)

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var pathMenuItem: NSMenuItem?
    private var server: LocalHTTPServer?
    private var storage: StorageManager?
    private var currentPort: UInt16 = BASE_PORT
    private let headlessMode: Bool
    private let customConfigPath: String?
    private let customPort: UInt16?

    init(headlessMode: Bool, customConfigPath: String?, customPort: UInt16?) {
        self.headlessMode = headlessMode
        self.customConfigPath = customConfigPath
        self.customPort = customPort
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let preferredPort = customPort ?? BASE_PORT

        let appBundleURL = Bundle.main.bundleURL
        let appParentURL = appBundleURL.deletingLastPathComponent()
        let externalHtml = appParentURL.appendingPathComponent("项目日历.html").path
        let bundleHtml = Bundle.main.path(forResource: "项目日历", ofType: "html") ?? externalHtml

        let configPath: String
        if let custom = customConfigPath, !custom.isEmpty {
            configPath = custom
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            configPath = appSupport.appendingPathComponent("日程管理/config.json").path
        }

        let sm = StorageManager(configPath: configPath, bundleHtmlPath: bundleHtml, externalHtmlPath: externalHtml)
        self.storage = sm

        let srv = LocalHTTPServer(storage: sm, defaultBrowseDir: appParentURL.path) {
            NSApp.terminate(nil)
        }

        // 先尝试直接绑定首选端口（空闲时 0ms 秒开）；仅当首选端口已被占用时再检查是否已有本应用实例
        var boundPort: UInt16? = srv.start(preferredPort: preferredPort, maxAttempts: 1)
        if boundPort == nil {
            if !headlessMode, let existingPort = findRunningServicePort(basePort: preferredPort) {
                if let url = URL(string: "http://127.0.0.1:\(existingPort)/") {
                    NSWorkspace.shared.open(url)
                }
                NSApp.terminate(nil)
                return
            }
            boundPort = srv.start(preferredPort: preferredPort &+ 1, maxAttempts: 10)
        }

        guard let finalPort = boundPort else {
            if !headlessMode {
                let alert = NSAlert()
                alert.messageText = "无法启动日程管理服务"
                alert.informativeText = "本地端口 17823~17833 均被占用，请关闭冲突程序后重试。"
                alert.alertStyle = .critical
                alert.runModal()
            }
            NSApp.terminate(nil)
            return
        }
        self.server = srv
        self.currentPort = finalPort

        if !headlessMode {
            setupStatusBar(storage: sm)
            sm.onStorageChanged = { [weak self] dir in
                self?.updatePathMenu(dir: dir)
            }
            if let url = URL(string: "http://127.0.0.1:\(finalPort)/") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openInBrowser()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
    }

    private func setupStatusBar(storage: StorageManager) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            if let img = NSImage(systemSymbolName: "calendar", accessibilityDescription: "日程管理") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "📅"
            }
            btn.toolTip = "日程管理本地服务运行中"
        }

        let menu = NSMenu()
        let openItem = NSMenuItem(title: "打开日程管理", action: #selector(openInBrowser), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let pathItem = NSMenuItem(title: "尚未选择存储位置", action: #selector(revealStorageFolder), keyEquivalent: "")
        pathItem.target = self
        menu.addItem(pathItem)
        self.pathMenuItem = pathItem
        updatePathMenu(dir: storage.resolveStorageURL().rawPath)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出日程管理服务", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    private func updatePathMenu(dir: String?) {
        guard let item = pathMenuItem else { return }
        if let d = dir, !d.isEmpty {
            let name = URL(fileURLWithPath: d).lastPathComponent
            item.title = "在访达中打开：\(name)"
            item.isEnabled = true
        } else {
            item.title = "尚未选择存储位置"
            item.isEnabled = false
        }
    }

    @objc private func openInBrowser() {
        if let url = URL(string: "http://127.0.0.1:\(currentPort)/") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func revealStorageFolder() {
        if let dir = storage?.resolveStorageURL().rawPath {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry Point

var headless = false
var customConfig: String? = nil
var customPort: UInt16? = nil

let args = CommandLine.arguments
var i = 1
while i < args.count {
    switch args[i] {
    case "--headless":
        headless = true
    case "--config":
        if i + 1 < args.count { customConfig = args[i + 1]; i += 1 }
    case "--port":
        if i + 1 < args.count, let p = UInt16(args[i + 1]) { customPort = p; i += 1 }
    default:
        break
    }
    i += 1
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate(headlessMode: headless, customConfigPath: customConfig, customPort: customPort)
app.delegate = delegate
app.run()

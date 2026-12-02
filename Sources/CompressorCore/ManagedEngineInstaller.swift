import Foundation
import CryptoKit
import Synchronization

/// Explicitly requested, app-local installation for Apple Silicon.
/// Never replaces a system or Homebrew FFmpeg installation.
public enum ManagedEngineInstaller {
    public static let version = "9.0.2"
    public static let providerURL = URL(string: "https://ffmpeg.martin-riedl.de/")!
    public static let ffmpegLegalURL = URL(string: "https://ffmpeg.org/legal.html")!
    public static let homebrewInstallCommand = "brew install ffmpeg"
    public static let maximumArchiveBytes: Int64 = 300 * 1024 * 1024
    public static let maxDownloadAttempts = 3
    public static var isSupportedArchitecture: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }
    public static var architecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "unsupported"
        #endif
    }
    // Immutable Apple Silicon release directory, not an independently changing "latest" link.
    static var releaseURL: URL {
        providerURL.appendingPathComponent("download/macos/arm64/1789931890_9.0.2")
    }
    public static var defaultEnginesRoot: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Compressor/Engines", isDirectory: true)
    }

    public static func latestInstalledDirectory(in root: URL = defaultEnginesRoot) -> URL? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let candidates = entries.filter { url in
            url.lastPathComponent.hasPrefix("ffmpeg-")
                && fm.isExecutableFile(atPath: url.appendingPathComponent("ffmpeg").path)
                && fm.isExecutableFile(atPath: url.appendingPathComponent("ffprobe").path)
        }
        return candidates.max { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }
    }

    public static func install(in root: URL = defaultEnginesRoot, control: EncodingControl,
                               progress: @escaping @Sendable (PreparationProgress) -> Void) async throws -> URL {
        guard isSupportedArchitecture else {
            throw CompressorError.engine("当前版本仅支持 Apple Silicon（arm64）原生运行，请勿通过 Rosetta 启动或请改用本机 FFmpeg。")
        }
        return try await BackgroundWork.run {
            try await withTaskCancellationHandler {
                try await performInstall(in: root, control: control, progress: progress)
            } onCancel: { control.cancel() }
        }
    }

    private static func performInstall(in root: URL, control: EncodingControl,
                                       progress: @escaping @Sendable (PreparationProgress) -> Void) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let identifier = UUID().uuidString
        let staging = root.appendingPathComponent(".download-\(identifier)", isDirectory: true)
        let payload = staging.appendingPathComponent("Engine", isDirectory: true)
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 900
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        for (index, name) in ["ffmpeg", "ffprobe"].enumerated() {
            try await control.waitUntilResumed()
            let base = Double(index) * 0.45
            let checksum = try await fetchChecksumWithRetry(session: session, name: name, base: base, control: control, progress: progress)
            let archive = staging.appendingPathComponent("\(name).zip")
            try await downloadArchiveWithRetry(session: session, name: name, to: archive, base: base, control: control, progress: progress)
            progress(.init(fraction: base + 0.39, message: "校验 \(name)"))
            try verifyArchive(archive, expected: checksum)
            let listing = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/unzip"), ["-Z", "-1", archive.path], control: control)
            let entries = String(decoding: listing.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
            // Extract only the expected root entry into a fixed destination. No archive
            // paths, symlinks, permission bits or bundled scripts are installed.
            guard entries.filter({ $0 == name }).count == 1 else {
                throw CompressorError.engine("\(name) 下载包结构已变化，请改用 Homebrew（\(homebrewInstallCommand)）或手动安装。")
            }
            let executable = payload.appendingPathComponent(name)
            try await extract(archive: archive, name: name, to: executable, control: control)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            _ = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/codesign"),
                ["--verify", "--strict", executable.path], control: control)
        }
        try await control.waitUntilResumed()
        progress(.init(fraction: 0.92, message: "检查引擎兼容性"))
        for name in ["ffmpeg", "ffprobe"] {
            let output = try await ProcessRunner.run(payload.appendingPathComponent(name), ["-version"], control: control)
            let firstLine = String(decoding: output.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).first ?? ""
            guard firstLine.hasPrefix("\(name) version \(version)") else {
                throw CompressorError.engine("下载的引擎版本不匹配，请重新下载或改用本机 FFmpeg。")
            }
        }
        try await control.waitUntilResumed()
        let destination = root.appendingPathComponent("ffmpeg-\(version)-\(architecture)-\(identifier)", isDirectory: true)
        try fm.moveItem(at: payload, to: destination)
        progress(.init(fraction: 0.96, message: "准备启用引擎"))
        return destination
    }

    private static func fetchChecksumWithRetry(session: URLSession, name: String, base: Double,
                                               control: EncodingControl,
                                               progress: @escaping @Sendable (PreparationProgress) -> Void) async throws -> String {
        let checksumURL = releaseURL.appendingPathComponent("\(name).zip.sha256")
        var lastError: Error?
        for attempt in 1...maxDownloadAttempts {
            try Task.checkCancellation()
            try await control.waitUntilResumed()
            let suffix = attempt > 1 ? "（第 \(attempt)/\(maxDownloadAttempts) 次重试）" : ""
            progress(.init(fraction: base, message: "获取 \(name) 校验信息\(suffix)"))
            do {
                let (bytes, response) = try await session.bytes(from: checksumURL, delegate: EngineDownloadObserver { _, _ in })
                try validateResponse(response)
                var checksumData = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard checksumData.count < 4096 else { throw CompressorError.engine("下载校验信息无效，请稍后重试。") }
                    checksumData.append(byte)
                }
                return try parseChecksum(checksumData)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                guard attempt < maxDownloadAttempts, isRetriable(error) else { throw error }
                try await Task.sleep(for: .seconds(attempt))
            }
        }
        throw lastError ?? CompressorError.engine("无法获取 \(name) 校验信息，请重试或改用 Homebrew 安装。")
    }

    private static func downloadArchiveWithRetry(session: URLSession, name: String, to archive: URL, base: Double,
                                                 control: EncodingControl,
                                                 progress: @escaping @Sendable (PreparationProgress) -> Void) async throws {
        let archiveURL = releaseURL.appendingPathComponent("\(name).zip")
        let fm = FileManager.default
        var lastError: Error?
        for attempt in 1...maxDownloadAttempts {
            try Task.checkCancellation()
            try await control.waitUntilResumed()
            try? fm.removeItem(at: archive)
            let retryPrefix = attempt > 1 ? "重试 \(attempt)/\(maxDownloadAttempts) · " : ""
            do {
                let observer = EngineDownloadObserver { received, expected in
                    let fraction = expected > 0 ? min(1, Double(received) / Double(expected)) : 0
                    let size = expected > 0 ? "\(Display.bytes(received)) / \(Display.bytes(expected))" : Display.bytes(received)
                    progress(.init(fraction: base + fraction * 0.38, message: "\(retryPrefix)下载 \(name) · \(size)"))
                }
                let (temporary, downloadResponse) = try await session.download(from: archiveURL, delegate: observer)
                defer { try? fm.removeItem(at: temporary) }
                try validateResponse(downloadResponse)
                try fm.moveItem(at: temporary, to: archive)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                guard attempt < maxDownloadAttempts, isRetriable(error) else { throw error }
                progress(.init(fraction: base, message: "\(name) 下载中断，\(attempt) 秒后自动重试…"))
                try await Task.sleep(for: .seconds(attempt))
            }
        }
        throw lastError ?? CompressorError.engine("无法下载 \(name)，请检查网络或改用 Homebrew（\(homebrewInstallCommand)）安装。")
    }

    static func isRetriableStatusCode(_ statusCode: Int) -> Bool {
        statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode)
    }

    static func isRetriable(_ error: Error) -> Bool {
        if let transient = error as? RetriableDownloadError {
            return isRetriableStatusCode(transient.statusCode)
        }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        let retriableCodes: Set<Int> = [
            NSURLErrorTimedOut,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorNotConnectedToInternet,
            NSURLErrorResourceUnavailable,
            NSURLErrorInternationalRoamingOff,
            NSURLErrorDataNotAllowed
        ]
        return retriableCodes.contains(nsError.code)
    }

    static func parseChecksum(_ data: Data) throws -> String {
        let token = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard token.count == 64, token.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw CompressorError.engine("下载源未提供有效的 SHA-256 校验信息。")
        }
        return token.lowercased()
    }
    static func validateResponse(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse,
              response.url?.scheme == "https", response.url?.host == providerURL.host else {
            throw CompressorError.engine("下载源暂不可用，请重试或改用 Homebrew（\(homebrewInstallCommand)）安装。")
        }
        if isRetriableStatusCode(response.statusCode) {
            throw RetriableDownloadError(statusCode: response.statusCode)
        }
        guard response.statusCode == 200 else {
            throw CompressorError.engine("下载源返回状态码 \(response.statusCode)，请稍后重试或改用 Homebrew（\(homebrewInstallCommand)）安装。")
        }
    }
    static func verifyArchive(_ url: URL, expected: String) throws {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256(), count: Int64 = 0
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            count += Int64(bytes.count)
            guard count <= maximumArchiveBytes else { throw CompressorError.engine("下载包超过大小限制，请改为手动安装。") }
            hash.update(data: bytes)
        }
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard count > 0, actual == expected else { throw CompressorError.engine("下载校验失败，文件可能不完整，请重试。") }
    }
    private static func extract(archive: URL, name: String, to output: URL, control: EncodingControl) async throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CompressorError.engine("无法创建引擎文件，请检查可用空间。")
        }
        let writer = try FileHandle(forWritingTo: output); defer { try? writer.close() }
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", archive.path, name]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = writer; process.standardError = FileHandle.nullDevice
        try control.launch(process)
        defer { control.detach(terminating: process.isRunning) }
        while process.isRunning {
            try Task.checkCancellation()
            if control.isCancelled { throw CancellationError() }
            let size = (try fm.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size <= 512 * 1024 * 1024 else { throw CompressorError.engine("解压后的引擎超过大小限制。") }
            try await Task.sleep(for: .milliseconds(80))
        }
        guard process.terminationStatus == 0 else { throw CompressorError.engine("无法解压 \(name)，请重新下载。") }
        let finalSize = (try fm.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard finalSize > 0, finalSize <= 512 * 1024 * 1024 else { throw CompressorError.engine("解压后的引擎大小无效。") }
    }
}

private struct RetriableDownloadError: LocalizedError {
    let statusCode: Int
    var errorDescription: String? {
        "下载源暂时繁忙（HTTP \(statusCode)），请稍后重试或改用 Homebrew（\(ManagedEngineInstaller.homebrewInstallCommand)）安装。"
    }
}

/// Mutable throttling state is protected by the mutex; callbacks contain immutable values.
private final class EngineDownloadObserver: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let progress: @Sendable (Int64, Int64) -> Void
    private let lastReport = Mutex<TimeInterval>(0)
    init(progress: @escaping @Sendable (Int64, Int64) -> Void) { self.progress = progress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if max(totalBytesWritten, totalBytesExpectedToWrite) > ManagedEngineInstaller.maximumArchiveBytes { downloadTask.cancel(); return }
        let report = lastReport.withLock { last -> Bool in
            let now = ProcessInfo.processInfo.systemUptime
            guard now - last >= 0.15 || totalBytesWritten == totalBytesExpectedToWrite else { return false }
            last = now; return true
        }
        guard report else { return }
        progress(totalBytesWritten, totalBytesExpectedToWrite)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" && request.url?.host == ManagedEngineInstaller.providerURL.host ? request : nil)
    }
}

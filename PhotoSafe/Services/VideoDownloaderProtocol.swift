//
//  VideoDownloaderProtocol.swift
//  PhotoSafe
//
//  Created by Abraham Mitchell on 6/18/26.
//

import SwiftUI
import AVKit
import ffmpegkit
import OSLog

protocol VideoDownloaderProtocol {
    func download(from url: URL, referrer: String?, cookies: [HTTPCookie]?, onProgress: ((Double) -> Void)?) async throws -> URL?
}

enum VideoDownloadError: LocalizedError {
    case invalidResponse
    case httpStatus(Int)
    case emptyResponse
    case unexpectedContentType(String)
    case unexpectedPayload
    case hlsFailed(returnCode: Int?)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "The video server returned an invalid response."
        case .httpStatus(let statusCode):
            return "The video server returned HTTP \(statusCode)."
        case .emptyResponse:
            return "The video server returned an empty file."
        case .unexpectedContentType(let contentType):
            return "The server returned \(contentType) instead of a video. The link may have expired or require authentication."
        case .unexpectedPayload:
            return "The server returned a web page instead of a video. The link may have expired or require authentication."
        case .hlsFailed(let returnCode):
            let code = returnCode.map(String.init) ?? "unknown"
            return "The HLS download failed (FFmpeg code \(code)). See the Xcode console for details."
        }
    }
}

class MP4Downloader: NSObject, VideoDownloaderProtocol, URLSessionDownloadDelegate {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PhotoSafe", category: "MP4Downloader")
    private var continuation: CheckedContinuation<URL?, Error>?
    private var onProgress: ((Double) -> Void)?
    private var session: URLSession?
    
    func download(from url: URL, referrer: String?, cookies: [HTTPCookie]?, onProgress: ((Double) -> Void)?) async throws -> URL? {
        self.onProgress = onProgress
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let config = URLSessionConfiguration.default
                self.session = URLSession(configuration: config, delegate: self, delegateQueue: .main)

                var request = URLRequest(url: url)
                if let referrer { request.setValue(referrer, forHTTPHeaderField: "Referer") }
                if let cookies, !cookies.isEmpty {
                    let cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                    request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
                }
                session?.downloadTask(with: request).resume()
            }
    }
    
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }
    
    // Move file and resume continuation
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response as? HTTPURLResponse else {
                throw VideoDownloadError.invalidResponse
            }
            guard (200...299).contains(response.statusCode) else {
                throw VideoDownloadError.httpStatus(response.statusCode)
            }

            let contentType = response.mimeType?.lowercased()
            if let contentType,
               contentType.hasPrefix("text/") ||
               contentType.contains("html") ||
               contentType.contains("json") ||
               contentType.contains("xml") {
                throw VideoDownloadError.unexpectedContentType(contentType)
            }

            let fileSize = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard fileSize > 0 else {
                throw VideoDownloadError.emptyResponse
            }
            guard !Self.looksLikeWebResponse(at: location) else {
                throw VideoDownloadError.unexpectedPayload
            }

            let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let videosDir = appSupportURL.appendingPathComponent("Videos")
            try? FileManager.default.createDirectory(at: videosDir, withIntermediateDirectories: true)

            var permanentURL = videosDir.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
            try FileManager.default.moveItem(at: location, to: permanentURL)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: permanentURL.path)

            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try permanentURL.setResourceValues(resourceValues)

            logger.info("Downloaded MP4: HTTP \(response.statusCode), type \(contentType ?? "unknown", privacy: .public), \(fileSize) bytes")
            continuation?.resume(returning: permanentURL)
        } catch {
            logger.error("MP4 download failed: \(error.localizedDescription, privacy: .public)")
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }
    
    // Error delegate 
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            logger.error("MP4 request failed: \(error.localizedDescription, privacy: .public)")
            continuation?.resume(throwing: error)
            continuation = nil
        }
        session.finishTasksAndInvalidate()
        self.session = nil
        onProgress = nil
    }

    private static func looksLikeWebResponse(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 512), !data.isEmpty else { return false }

        let prefix = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return prefix.hasPrefix("<!doctype html") ||
            prefix.hasPrefix("<html") ||
            prefix.hasPrefix("<?xml") ||
            prefix.hasPrefix("{")
    }
}

class HLSDownloader: VideoDownloaderProtocol {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PhotoSafe", category: "HLSDownloader")

    func download(from url: URL, referrer: String?, cookies: [HTTPCookie]?, onProgress: ((Double) -> Void)?) async throws -> URL? {
        let fm = FileManager.default
        let appSupportURL = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let videosDir = appSupportURL.appendingPathComponent("Videos")
        try? fm.createDirectory(at: videosDir, withIntermediateDirectories: true)
        let outputURL = videosDir.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")

        let headersArg = buildHeadersArg(referrer: referrer, cookies: cookies)
        let totalMs = await probeDurationMs(urlString: url.absoluteString, headersArg: headersArg)

        let cmd = "\(headersArg)-i \"\(url.absoluteString)\" -map 0:v? -map 0:a? -c copy -movflags faststart \"\(outputURL.path)\""

        return try await withCheckedThrowingContinuation { continuation in
            FFmpegKit.executeAsync(cmd, withCompleteCallback: { session in
                guard let session else {
                    continuation.resume(throwing: VideoDownloadError.hlsFailed(returnCode: nil))
                    return
                }
                if ReturnCode.isSuccess(session.getReturnCode()) {
                    try? fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: outputURL.path)
                    var rv = URLResourceValues()
                    rv.isExcludedFromBackup = true
                    var out = outputURL
                    try? out.setResourceValues(rv)
                    onProgress?(1.0)
                    continuation.resume(returning: outputURL)
                } else {
                    let returnCode = session.getReturnCode().map { Int($0.getValue()) }
                    let output = session.getOutput() ?? session.getFailStackTrace() ?? "No FFmpeg diagnostic was returned."
                    self.logger.error("HLS download failed with FFmpeg code \(returnCode.map(String.init) ?? "unknown", privacy: .public):\n\(output, privacy: .public)")
                    try? fm.removeItem(at: outputURL)
                    continuation.resume(throwing: VideoDownloadError.hlsFailed(returnCode: returnCode))
                }
            }, withLogCallback: nil, withStatisticsCallback: { stats in
                guard let stats, let onProgress, let total = totalMs, total > 0 else { return }
                onProgress(min(Double(stats.getTime()) / Double(total), 0.99))
            })
        }
    }

    // Mirrors the WebView request headers so CDNs serve the same media resource.
    private func buildHeadersArg(referrer: String?, cookies: [HTTPCookie]?) -> String {
        var lines = "User-Agent: Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Version/17.5 Mobile/15E148 Safari/604.1\r\n"
        if let referrer { lines += "Referer: \(referrer)\r\n" }
        if let cookies, !cookies.isEmpty {
            lines += "Cookie: \(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))\r\n"
        }
        return "-headers \"\(lines)\" "
    }

    private func probeDurationMs(urlString: String, headersArg: String) async -> Int64? {
        return await withCheckedContinuation { continuation in
            FFprobeKit.getMediaInformationAsync(urlString) { session in
                guard let info = session?.getMediaInformation(),
                      let durationStr = info.getDuration(),
                      let durationSec = Double(durationStr) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: Int64(durationSec * 1000))
            }
        }
    }
}

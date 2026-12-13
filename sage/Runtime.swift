//
//  Runtime.swift
//  sage
//
//  Low-level HTTP, JSON decoding, private file I/O, and subprocess helpers.
//

import Foundation
import Darwin

nonisolated func httpData(
    _ url: URL,
    headers: [String: String],
    method: String = "GET",
    body: Data? = nil,
    contentType: String = "application/json"
) async throws -> Data {
    var request = URLRequest(url: url, timeoutInterval: 10)
    request.httpMethod = method
    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
    if let body {
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
        let json = try? JSONSerialization.jsonObject(with: data)
        let dict = json as? [String: Any]
        let message = (dict?["error_description"] as? String)
            ?? ((dict?["error"] as? [String: Any])?["message"] as? String)
            ?? (dict?["error"] as? String)
            ?? (dict?["message"] as? String)
            ?? HTTPURLResponse.localizedString(forStatusCode: status)
        throw ProviderError.http(status, message)
    }
    return data
}

nonisolated func decodeHTTPJSON(_ data: Data) throws -> Any {
    let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return [:] }
    do {
        return try JSONSerialization.jsonObject(with: data)
    } catch {
        throw ProviderError.message("invalid JSON response: \(error.localizedDescription)")
    }
}

nonisolated func decodeHTTPJSONObject(_ data: Data) throws -> [String: Any] {
    let parsed = try decodeHTTPJSON(data)
    guard let dict = parsed as? [String: Any] else {
        throw ProviderError.message("expected JSON object response")
    }
    return dict
}

nonisolated func httpJSON(
    _ url: URL,
    headers: [String: String],
    method: String = "GET",
    body: Data? = nil,
    contentType: String = "application/json"
) async throws -> Any {
    let data = try await httpData(url, headers: headers, method: method, body: body, contentType: contentType)
    return try decodeHTTPJSON(data)
}

nonisolated func httpJSONObject(
    _ url: URL,
    headers: [String: String],
    method: String = "GET",
    body: Data? = nil,
    contentType: String = "application/json"
) async throws -> [String: Any] {
    let data = try await httpData(url, headers: headers, method: method, body: body, contentType: contentType)
    return try decodeHTTPJSONObject(data)
}

nonisolated func httpDecodable<T: Decodable>(
    _ type: T.Type,
    url: URL,
    headers: [String: String],
    method: String = "GET",
    body: Data? = nil,
    contentType: String = "application/json"
) async throws -> T {
    let data = try await httpData(url, headers: headers, method: method, body: body, contentType: contentType)
    return try JSONDecoder().decode(T.self, from: data)
}

nonisolated func formEncoded(_ pairs: [(String, String)]) -> Data {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    let body = pairs.map { key, value in
        let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
        let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        return "\(k)=\(v)"
    }.joined(separator: "&")
    return Data(body.utf8)
}

/// Writes sensitive JSON files atomically with `0600` file permissions from
/// creation time. Only enforces `0700` on newly created parent directories or
/// `.sage` directories (never mutating shared dirs like `/tmp` or `$HOME`).
nonisolated func writePrivateFile(_ data: Data, to url: URL) throws {
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    let existed = fm.fileExists(atPath: dir.path)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    if !existed || dir.lastPathComponent == ".sage" {
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }
    let tempURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)")
    guard fm.createFile(atPath: tempURL.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
        throw ProviderError.message("failed to write \(url.lastPathComponent)")
    }
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
    if Darwin.rename(tempURL.path, url.path) != 0 {
        try? fm.removeItem(at: tempURL)
        throw ProviderError.message("failed to atomically replace \(url.lastPathComponent)")
    }
}

nonisolated func readJSONFile(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return json
}

nonisolated func homeDir(_ components: String...) -> URL {
    components.reduce(FileManager.default.homeDirectoryForCurrentUser) { $0.appendingPathComponent($1) }
}

nonisolated func number(_ value: Any?) -> Double? {
    guard let value, !(value is NSNull) else { return nil }
    if let num = value as? NSNumber {
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }
    if let d = value as? Double { return d.isFinite ? d : nil }
    if let i = value as? Int { return Double(i) }
    if let s = value as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)), d.isFinite {
        return d
    }
    return nil
}

/// Converts a JSON scalar (String or numeric NSNumber) to String, safely
/// rejecting JSON `null` (`NSNull`) and booleans so `"<null>"` never leaks.
nonisolated func jsonString(_ value: Any?) -> String? {
    guard let value, !(value is NSNull) else { return nil }
    if let s = value as? String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    if let num = value as? NSNumber {
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        return num.stringValue
    }
    return nil
}

nonisolated func commandOutput(_ executable: String, arguments: [String], timeout: TimeInterval = 5) -> Data? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: executable)
    task.arguments = arguments
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return nil }
    let deadline = Date().addingTimeInterval(timeout)
    while task.isRunning && Date() < deadline { usleep(50_000) }
    if task.isRunning {
        task.terminate()
        return nil
    }
    guard task.terminationStatus == 0 else { return nil }
    return pipe.fileHandleForReading.readDataToEndOfFile()
}

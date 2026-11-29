//
//  GoogleAuth.swift
//  sage
//
//  Zero-dependency Google Cloud authentication (service-account RS256 JWT,
//  gcloud authorized_user ADC, and active gcloud CLI session fallback).
//

import Foundation
import Security

struct GoogleAccessToken {
    let accessToken: String
    let quotaProjectId: String?
    let projectId: String?
}

nonisolated private func base64url(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

nonisolated private func expandPath(_ path: String, home: URL) -> String {
    if path == "~" { return home.path }
    if path.hasPrefix("~/") {
        return home.appendingPathComponent(String(path.dropFirst(2))).path
    }
    return path
}

nonisolated private func importPEMPrivateKey(_ pem: String) throws -> SecKey {
    var format = SecExternalFormat.formatPEMSequence
    var itemType = SecExternalItemType.itemTypePrivateKey
    var items: CFArray?
    let status = SecItemImport(Data(pem.utf8) as CFData, nil, &format, &itemType, [], nil, nil, &items)
    guard status == errSecSuccess, let list = items as? [Any], let first = list.first,
          CFGetTypeID(first as CFTypeRef) == SecKeyGetTypeID() else {
        throw ProviderError.message("could not parse Google service account private key")
    }
    return unsafeBitCast(first as CFTypeRef, to: SecKey.self)
}

nonisolated private func createServiceAccountJWT(_ creds: [String: Any]) throws -> String {
    guard let email = creds["client_email"] as? String,
          let pem = creds["private_key"] as? String else {
        throw ProviderError.message("service account JSON is missing client_email or private_key")
    }
    let now = Int(Date().timeIntervalSince1970)
    var header: [String: Any] = ["alg": "RS256", "typ": "JWT"]
    if let kid = creds["private_key_id"] as? String, !kid.isEmpty { header["kid"] = kid }
    let claims: [String: Any] = [
        "iss": email,
        "scope": "https://www.googleapis.com/auth/bigquery.readonly https://www.googleapis.com/auth/monitoring.read",
        "aud": "https://oauth2.googleapis.com/token",
        "iat": now,
        "exp": now + 3600,
    ]
    let headerData = try JSONSerialization.data(withJSONObject: header)
    let claimsData = try JSONSerialization.data(withJSONObject: claims)
    let unsigned = "\(base64url(headerData)).\(base64url(claimsData))"
    let key = try importPEMPrivateKey(pem)
    var signError: Unmanaged<CFError>?
    guard let sig = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(unsigned.utf8) as CFData, &signError) as Data? else {
        let msg = signError?.takeRetainedValue().localizedDescription ?? "RSA signing failed"
        throw ProviderError.message(msg)
    }
    return "\(unsigned).\(base64url(sig))"
}

nonisolated func gcloudConfigDir(
    env: [String: String] = ProcessInfo.processInfo.environment,
    home: URL = FileManager.default.homeDirectoryForCurrentUser
) -> URL {
    if let custom = env["CLOUDSDK_CONFIG"], !custom.isEmpty {
        return URL(fileURLWithPath: expandPath(custom, home: home))
    }
    return home.appendingPathComponent(".config").appendingPathComponent("gcloud")
}

nonisolated func readEnvGcpProject(env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    for key in ["GOOGLE_CLOUD_PROJECT", "GCLOUD_PROJECT", "CLOUDSDK_CORE_PROJECT"] {
        if let value = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
    }
    return nil
}

nonisolated func readCredentialProject(at path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
    let url = URL(fileURLWithPath: expandPath(path, home: home))
    guard let creds = readJSONFile(url) else { return nil }
    let project = (creds["project_id"] as? String) ?? (creds["quota_project_id"] as? String)
    let trimmed = project?.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed?.isEmpty == false ? trimmed : nil
}

nonisolated func gcloudDefaultProject(
    env: [String: String] = ProcessInfo.processInfo.environment,
    home: URL = FileManager.default.homeDirectoryForCurrentUser
) -> String? {
    if let envProject = readEnvGcpProject(env: env) { return envProject }
    let dir = gcloudConfigDir(env: env, home: home)
    let active = (try? String(contentsOf: dir.appendingPathComponent("active_config"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let configName = (active?.isEmpty == false) ? active! : "default"
    guard let raw = try? String(contentsOf: dir.appendingPathComponent("configurations").appendingPathComponent("config_\(configName)"), encoding: .utf8) else {
        return nil
    }
    var inCore = false
    for line in raw.split(separator: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            inCore = trimmed.lowercased() == "[core]"
            continue
        }
        guard inCore, trimmed.hasPrefix("project") else { continue }
        let parts = trimmed.split(separator: "=", maxSplits: 1)
        if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "project" {
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
    }
    return nil
}

nonisolated func envServiceAccountPath(
    env: [String: String] = ProcessInfo.processInfo.environment,
    home: URL = FileManager.default.homeDirectoryForCurrentUser
) -> String? {
    guard let envPath = env["GOOGLE_APPLICATION_CREDENTIALS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          !envPath.isEmpty else { return nil }
    let resolved = expandPath(envPath, home: home)
    return FileManager.default.fileExists(atPath: resolved) ? resolved : nil
}

nonisolated func hasGcloudCliOrAdcCredentials(
    env: [String: String] = ProcessInfo.processInfo.environment,
    home: URL = FileManager.default.homeDirectoryForCurrentUser
) -> Bool {
    let dir = gcloudConfigDir(env: env, home: home)
    return FileManager.default.fileExists(atPath: dir.appendingPathComponent("application_default_credentials.json").path)
        || FileManager.default.fileExists(atPath: dir.appendingPathComponent("credentials.db").path)
}

nonisolated private func gcloudCliAccessToken() -> GoogleAccessToken? {
    let candidates = ["/opt/homebrew/bin/gcloud", "/usr/local/bin/gcloud", "/usr/bin/gcloud"]
    guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
          let data = commandOutput(executable, arguments: ["auth", "print-access-token"]),
          let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !token.isEmpty else { return nil }
    let project = gcloudDefaultProject()
    return GoogleAccessToken(accessToken: token, quotaProjectId: project, projectId: project)
}

nonisolated func googleAccessToken(serviceAccountPath: String?, useAdc: Bool?) async throws -> GoogleAccessToken {
    let env = ProcessInfo.processInfo.environment
    let home = FileManager.default.homeDirectoryForCurrentUser
    let credURL: URL
    if let path = serviceAccountPath, !path.isEmpty {
        credURL = URL(fileURLWithPath: expandPath(path, home: home))
        guard FileManager.default.fileExists(atPath: credURL.path) else {
            throw ProviderError.message("Google credential file not found: \(credURL.path)")
        }
    } else if let envPath = env["GOOGLE_APPLICATION_CREDENTIALS"], !envPath.isEmpty {
        credURL = URL(fileURLWithPath: expandPath(envPath, home: home))
        guard FileManager.default.fileExists(atPath: credURL.path) else {
            throw ProviderError.message("GOOGLE_APPLICATION_CREDENTIALS not found: \(credURL.path)")
        }
    } else {
        credURL = gcloudConfigDir(env: env, home: home).appendingPathComponent("application_default_credentials.json")
        if !FileManager.default.fileExists(atPath: credURL.path) {
            if let cliToken = gcloudCliAccessToken() {
                return cliToken
            }
            let hint = useAdc == true
                ? "Google ADC not found — run: gcloud auth application-default login"
                : "no Google Cloud credentials found — run `gcloud auth application-default login` or set a service account path"
            throw ProviderError.message(hint)
        }
    }

    guard let creds = readJSONFile(credURL) else {
        throw ProviderError.message("invalid Google credential JSON file")
    }
    let type = creds["type"] as? String ?? ""
    let formBody: Data
    if type == "service_account" {
        let jwt = try createServiceAccountJWT(creds)
        formBody = formEncoded([
            ("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"),
            ("assertion", jwt),
        ])
    } else if type == "authorized_user" {
        guard let clientId = creds["client_id"] as? String,
              let clientSecret = creds["client_secret"] as? String,
              let refreshToken = creds["refresh_token"] as? String else {
            throw ProviderError.message("ADC JSON is missing client_id, client_secret, or refresh_token")
        }
        formBody = formEncoded([
            ("grant_type", "refresh_token"),
            ("client_id", clientId),
            ("client_secret", clientSecret),
            ("refresh_token", refreshToken),
        ])
    } else {
        throw ProviderError.message("unsupported Google credential type \"\(type)\"")
    }

    let dict = try await httpJSONObject(
        URL(string: "https://oauth2.googleapis.com/token")!,
        headers: ["Accept": "application/json"],
        method: "POST",
        body: formBody,
        contentType: "application/x-www-form-urlencoded")
    guard let token = dict["access_token"] as? String, !token.isEmpty else {
        throw ProviderError.message("Google OAuth token response did not include access_token")
    }
    let quotaProject = creds["quota_project_id"] as? String
    let project = (creds["project_id"] as? String) ?? quotaProject
    return GoogleAccessToken(accessToken: token, quotaProjectId: quotaProject, projectId: project)
}

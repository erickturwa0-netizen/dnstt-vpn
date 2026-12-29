import Foundation
import SwiftUI

@MainActor
final class ETUZAServerSyncService: ObservableObject {
    @Published private(set) var profiles: [ETUZAServerProfile] = []
    @Published private(set) var isUpdating = false
    @Published var statusMessage = "Server list has not been checked yet."
    @Published private(set) var lastUpdated: Date?

    private let supabaseURL = URL(string: "https://vfdiuratrukfsubwldaq.supabase.co")!
    private let publishableKey = "sb_publishable_t_cOZ0Z0Z9QlIRQF-2YaLA_xJvLHxc8"
    private let profilesURL = URL(string: "https://etuza-tunnel-plus-web.vercel.app/api/server-profiles")!

    init() {
        if let data = ETUZASecureStore.read("profile-ids"),
           let ids = try? JSONDecoder().decode([String].self, from: data) {
            profiles = ids.compactMap { id in
                guard let stored = ETUZASecureStore.read("profile:\(id)") else { return nil }
                return try? JSONDecoder().decode(ETUZAServerProfile.self, from: stored)
            }
        }
    }

    private struct AuthSession: Decodable {
        let accessToken: String
        let refreshToken: String

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
        }
    }

    private struct ProfilesEnvelope: Decodable {
        let profiles: [ETUZAServerProfile]
    }

    private struct APIError: Decodable {
        let error: String?
        let message: String?
        let msg: String?
        var detail: String? { error ?? message ?? msg }
    }

    func updateServers() async {
        guard !isUpdating else { return }
        isUpdating = true
        statusMessage = "Connecting securely to ETUZA website..."
        defer { isUpdating = false }

        do {
            var session = try await restoreOrCreateSession()
            var response = try await fetchProfiles(accessToken: session.accessToken)
            if response.statusCode == 401 {
                session = try await createAnonymousSession()
                response = try await fetchProfiles(accessToken: session.accessToken)
            }

            guard (200..<300).contains(response.statusCode) else {
                throw makeAPIError(data: response.data, status: response.statusCode)
            }

            let envelope = try JSONDecoder().decode(ProfilesEnvelope.self, from: response.data)
            let supported = envelope.profiles.filter {
                $0.enabled &&
                ($0.tunnelType == "dnstt_ssh" || $0.tunnelType == "slipstream_ssh") &&
                $0.dnsTransport.lowercased() == "udp" &&
                !$0.id.isEmpty &&
                !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !$0.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }

            try persistProfiles(supported, refreshToken: session.refreshToken)
            profiles = supported
            lastUpdated = Date()
            statusMessage = supported.isEmpty
                ? "Website responded, but no enabled DNSTT + SSH or Slipstream + SSH profiles were found."
                : "\(supported.count) enabled server profile(s) received from ETUZA website."
        } catch {
            statusMessage = "Server update failed: \(error.localizedDescription)"
        }
    }

    private func restoreOrCreateSession() async throws -> AuthSession {
        if let token = ETUZASecureStore.readString("refresh-token"), !token.isEmpty {
            do {
                return try await refreshSession(token)
            } catch {
                // An expired or revoked anonymous session is replaced below.
            }
        }
        return try await createAnonymousSession()
    }

    private func createAnonymousSession() async throws -> AuthSession {
        let url = supabaseURL.appendingPathComponent("auth/v1/signup")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(publishableKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["data": [:]])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "ETUZA", code: 1, userInfo: [NSLocalizedDescriptionKey: "Supabase returned an invalid response."])
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeAPIError(data: data, status: http.statusCode)
        }
        return try JSONDecoder().decode(AuthSession.self, from: data)
    }

    private func refreshSession(_ refreshToken: String) async throws -> AuthSession {
        var components = URLComponents(url: supabaseURL.appendingPathComponent("auth/v1/token"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "grant_type", value: "refresh_token")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue(publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(publishableKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["refresh_token": refreshToken])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "ETUZA", code: 2, userInfo: [NSLocalizedDescriptionKey: "Supabase returned an invalid refresh response."])
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeAPIError(data: data, status: http.statusCode)
        }
        return try JSONDecoder().decode(AuthSession.self, from: data)
    }

    private func fetchProfiles(accessToken: String) async throws -> (data: Data, statusCode: Int) {
        var request = URLRequest(url: profilesURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "ETUZA", code: 3, userInfo: [NSLocalizedDescriptionKey: "ETUZA website returned an invalid response."])
        }
        return (data, http.statusCode)
    }

    private func makeAPIError(data: Data, status: Int) -> Error {
        let api = try? JSONDecoder().decode(APIError.self, from: data)
        let detail = api?.detail ?? String(data: data, encoding: .utf8) ?? "Unknown server error"
        if detail.lowercased().contains("anonymous") {
            return NSError(domain: "ETUZA", code: status, userInfo: [
                NSLocalizedDescriptionKey: "Enable Anonymous Sign-ins in Supabase Authentication. \(detail)"
            ])
        }
        return NSError(domain: "ETUZA", code: status, userInfo: [
            NSLocalizedDescriptionKey: "ETUZA server sync failed (HTTP \(status)): \(detail)"
        ])
    }

    private func persistProfiles(_ profiles: [ETUZAServerProfile], refreshToken: String) throws {
        let encoder = JSONEncoder()
        let currentIDs = profiles.map(\.id)
        let oldIDs = (try? JSONDecoder().decode([String].self, from: ETUZASecureStore.read("profile-ids") ?? Data())) ?? []

        // Profile objects contain credentials, but those values are stored only
        // in Keychain and are never displayed in the server list.
        for profile in profiles {
            let data = try encoder.encode(profile)
            try ETUZASecureStore.write(data, account: "profile:\(profile.id)")
        }
        for oldID in oldIDs where !currentIDs.contains(oldID) {
            try ETUZASecureStore.delete("profile:\(oldID)")
        }

        let idData = try encoder.encode(currentIDs)
        try ETUZASecureStore.write(idData, account: "profile-ids")
        try ETUZASecureStore.writeString(refreshToken, account: "refresh-token")
    }
}

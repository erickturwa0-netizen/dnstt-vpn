import SwiftUI

struct ServerProfilesView: View {
    @StateObject private var sync = ETUZAServerSyncService()

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                VStack(spacing: 8) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .font(.system(size: 38, weight: .semibold))
                        .foregroundStyle(.green)
                    Text("ETUZA TUNNEL PLUS")
                        .font(.title2.bold())
                    Text("Website-managed server profiles")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)

                Button {
                    Task { await sync.updateServers() }
                } label: {
                    HStack(spacing: 10) {
                        if sync.isUpdating {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(sync.isUpdating ? "UPDATING SERVERS..." : "UPDATE SERVERS")
                            .fontWeight(.bold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(sync.isUpdating)

                Text(sync.statusMessage)
                    .font(.footnote)
                    .foregroundStyle(sync.statusMessage.hasPrefix("Server update failed") ? .red : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                List {
                    Section("AVAILABLE SERVERS · \(sync.profiles.count)") {
                        if sync.profiles.isEmpty {
                            Text("No server profiles loaded.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(sync.profiles) { profile in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(profile.name).font(.headline)
                                        Spacer()
                                        if profile.accessCodeRequired {
                                            Label("PAID", systemImage: "lock.fill")
                                                .font(.caption2.bold())
                                                .foregroundStyle(.orange)
                                        } else {
                                            Label("FREE", systemImage: "lock.open")
                                                .font(.caption2.bold())
                                                .foregroundStyle(.green)
                                        }
                                    }
                                    Text(profile.tunnelLabel)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    Text(profile.sshEndpoint)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    if let domain = profile.domain, !domain.isEmpty {
                                        Text(domain)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 5)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)

                VStack(spacing: 4) {
                    Text("Server list is synchronized from the ETUZA admin website.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("VPN connection will be enabled after the iOS tunnel transport is integrated and tested.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal)
            .navigationBarTitleDisplayMode(.inline)
            .task {
                if sync.lastUpdated == nil {
                    await sync.updateServers()
                }
            }
        }
    }
}

#Preview {
    ServerProfilesView()
}

import SwiftUI

struct ServerProfilesView: View {
    @StateObject private var sync = ETUZAServerSyncService()
    @StateObject private var vpnManager = ETUZAVPNManager()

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

                Text(vpnManager.statusMessage)
                    .font(.footnote)
                    .foregroundStyle(vpnManager.statusMessage.localizedCaseInsensitiveContains("could not") ? .red : .secondary)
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
                                    Button {
                                        Task { await vpnManager.installConfiguration(for: profile) }
                                    } label: {
                                        Label(
                                            vpnManager.isConfiguring ? "SAVING VPN PROFILE..." :
                                                (vpnManager.installedProfileID == profile.id ? "UPDATE VPN PROFILE" : "ADD VPN PROFILE"),
                                            systemImage: "shield.lefthalf.filled"
                                        )
                                        .font(.caption.bold())
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(vpnManager.isConfiguring)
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
                    Text("Adding a VPN profile saves it to iOS Settings. Connect remains disabled until the DNSTT/SSH or Slipstream/SSH transport is running inside the Packet Tunnel extension and has passed packet tests.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if vpnManager.installedProfileID != nil {
                        Button("REMOVE ETUZA VPN PROFILE", role: .destructive) {
                            Task { await vpnManager.removeConfiguration() }
                        }
                        .font(.caption.bold())
                    }
                }
            }
            .padding(.horizontal)
            .navigationBarTitleDisplayMode(.inline)
            .task {
                await vpnManager.refreshStatus()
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

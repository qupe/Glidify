//
//  ConnectionSection.swift
//  Glidify
//
//  Playing On's connection card matching Glidify's Liquid Glass `SettingsCard` design code.
//

import SwiftUI

struct ConnectionSection: View {
    @Environment(PlayerModel.self) private var player
    @Environment(\.colorScheme) private var colorScheme
    var onReconnect: (@Sendable () async -> Void)?
    @State private var isReconnecting = false

    var body: some View {
        let accent = AccentColorState.shared.option.resolvedColor(for: colorScheme)
        SettingsCard(
            title: "speakers.spotify_connection",
            systemImage: "dot.radiowaves.left.and.right",
        ) {
            if let connection = player.connection {
                SettingsRow(title: "connection.status") {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(connection.isConnected ? accent : Color.orange)
                            .frame(width: 7, height: 7)
                        Group {
                            if connection.isConnected, let connectedSince = connection.connectedSince {
                                Text("connection.connected_for \(Text(connectedSince, style: .relative))")
                            } else {
                                Text(connection.isConnected ? "connection.connected" : "connection.disconnected")
                            }
                        }
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(.opacity)
                    }
                }

                if let deviceId = connection.deviceId {
                    SettingsRowDivider()
                    SettingsRow(title: "connection.device_id") {
                        Text(verbatim: deviceId)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                if let lastError = connection.lastError {
                    SettingsRowDivider()
                    SettingsRow(title: "connection.last_error") {
                        Text(verbatim: lastError)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }

                if let onReconnect {
                    SettingsRowDivider()
                    SettingsRow(title: "connection.reconnect", subtitle: "connection.reconnect_hint") {
                        HStack(spacing: 8) {
                            if isReconnecting {
                                ProgressView()
                                    .controlSize(.small)
                                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                            }
                            SettingsCapsuleButton("connection.reconnect", systemImage: "arrow.clockwise", role: .secondary, size: .regular) {
                                guard !isReconnecting else { return }
                                withAnimation(MotionTokens.fadeFast) { isReconnecting = true }
                                Task {
                                    await onReconnect()
                                    withAnimation(MotionTokens.fadeFast) { isReconnecting = false }
                                }
                            }
                            .disabled(isReconnecting)
                        }
                    }
                }
            } else {
                Text("connection.no_data")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .animation(MotionTokens.panel, value: player.connection?.isConnected)
        .animation(MotionTokens.panel, value: player.connection?.lastError)
    }
}

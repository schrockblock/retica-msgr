//
//  ConnectionBannerView.swift
//  ReTiCAMsgr
//
//  The connection status banner (spec 2026-12-16-connection-banner-design.md).
//

import SwiftUI
import ReTiCAMsgrCore

/// One banner: a tinted strip with a spinner or icon, a title and sometimes a second line.
/// The tint is the system colour at low opacity over the screen background, with primary text,
/// so it reads in light and dark mode; the icon and spinner carry the full colour.
struct ConnectionBannerView: View {
    let banner: ConnectionBanner

    private var tint: Color {
        switch banner {
        case .connecting: .orange
        case .switchingToCellular: .blue
        case .connectedOverCellular: .green
        case .cantReachHub: .red
        case .noNetwork: .gray
        case .findingRoute, .stillLooking: .purple
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            leading
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(banner.title)
                    .font(.subheadline.weight(.semibold))
                if let detail = banner.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                Rectangle().fill(.background)
                Rectangle().fill(tint.opacity(0.18))
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(tint.opacity(0.35)).frame(height: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([banner.title, banner.detail].compactMap { $0 }.joined(separator: ". "))
    }

    @ViewBuilder private var leading: some View {
        if banner.isInProgress {
            ProgressView()
                .controlSize(.small)
                .tint(tint)
        } else {
            Image(systemName: banner == .noNetwork ? "wifi.slash" : "checkmark.circle.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
        }
    }
}

/// Re-evaluates the banner once a second (the banner is a pure function of state and the time)
/// and slides it in and out. `banner` gets the current time.
struct ConnectionBannerHost: View {
    let banner: (Date) -> ConnectionBanner?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let current = banner(context.date)
            VStack(spacing: 0) {
                if let current {
                    ConnectionBannerView(banner: current)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: current)
        }
    }
}

#Preview("Connecting") { ConnectionBannerView(banner: .connecting) }
#Preview("Switching to cellular") { ConnectionBannerView(banner: .switchingToCellular) }
#Preview("Connected over cellular") { ConnectionBannerView(banner: .connectedOverCellular) }
#Preview("Can't reach hub") { ConnectionBannerView(banner: .cantReachHub) }
#Preview("No network") { ConnectionBannerView(banner: .noNetwork) }
#Preview("Finding route") { ConnectionBannerView(banner: .findingRoute("Alice")) }
#Preview("Still looking") { ConnectionBannerView(banner: .stillLooking("Alice")) }
#Preview("All, dark") {
    VStack(spacing: 0) {
        ConnectionBannerView(banner: .connecting)
        ConnectionBannerView(banner: .switchingToCellular)
        ConnectionBannerView(banner: .connectedOverCellular)
        ConnectionBannerView(banner: .cantReachHub)
        ConnectionBannerView(banner: .noNetwork)
        ConnectionBannerView(banner: .findingRoute("Alice"))
        ConnectionBannerView(banner: .stillLooking("Alice"))
    }
    .preferredColorScheme(.dark)
}

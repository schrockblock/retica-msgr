//
//  AnnounceListView.swift
//  ReTiCAMsgr
//
//  Created by Elliot Schrock on 8/19/26.
//

import SwiftUI
import ComposableArchitecture
import ReTiCAMsgrCore

/// The last row when the limit cut a page of announces: how many people are not shown, and how to
/// reach them. Shared by the Announces sheet and the group member picker.
func announceMoreText(_ list: AnnounceList) -> String {
    let more = list.more.formatted()
    return list.matching == list.known
        ? "\(more) more not shown. Search by name or address to find someone."
        : "\(more) more match. Keep typing to narrow the search."
}

/// The search field bound to the announce page's search text: each change asks for a page at once.
func announceSearchBinding(_ store: StoreOf<AppFeature>) -> Binding<String> {
    Binding(get: { store.announceSearch }, set: { store.send(.announceSearchChanged($0)) })
}

/// Presented as a sheet from the Chats nav bar. Tapping a row hands its address to `onPick`; the
/// presenter dismisses the sheet and opens the chat once the sheet is gone.
///
/// The rows are `store.announcePage`, read from the database by `AnnounceListClient` when the
/// sheet appears and every 2 s while it is open. The client keeps the row order frozen when the
/// sheet opened (announces re-arrive every few seconds, and sorting purely by recency moved rows
/// under the user's finger, so a tap opened the wrong chat): peers already listed keep their
/// place, and newcomers go at the bottom.
struct AnnounceListView: View {
    let store: StoreOf<AppFeature>
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    /// What the list is, above its rows. The Mac is not a phone, and its rows are clicked.
    private static var headerText: String {
        #if os(macOS)
        "Messaging apps on the network periodically announce themselves so others "
            + "can find them. Everyone this Mac has heard from recently is listed "
            + "here. Click someone to start a chat."
        #else
        "Messaging apps on the network periodically announce themselves so others "
            + "can find them. Everyone this phone has heard from recently is listed "
            + "here. Tap someone to start a chat."
        #endif
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let list = store.announcePage {
                        if list.known == 0 {
                            ContentUnavailableView(
                                "No One Yet",
                                systemImage: "antenna.radiowaves.left.and.right.slash",
                                description: Text("People will show up here as their apps announce "
                                                  + "themselves. Make sure you're connected in Settings.")
                            )
                        } else if list.rows.isEmpty {
                            ContentUnavailableView.search(text: store.announceSearch)
                        } else {
                            ForEach(list.rows) { announce in
                                row(announce)
                            }
                            if list.more > 0 {
                                Text(announceMoreText(list))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        // The first read is not in yet: not "No One Yet", which would be untrue.
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                } header: {
                    Text(Self.headerText)
                        .textCase(nil)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 8)
                }
            }
            .insetGroupedListStyle()
            .searchable(text: announceSearchBinding(store), prompt: "Name or address")
            .autocorrectionDisabled()
            .task { store.send(.announcesOpened) }
            .onDisappear { store.send(.announcesClosed) }
            .navigationTitle("Announces")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { store.send(.announceTapped) } label: {
                        Label("Announce Me", systemImage: "megaphone")
                    }
                    .accessibilityHint("Lets others on the network find you now")
                }
            }
        }
    }

    private func row(_ announce: AnnounceList.Row) -> some View {
        Button {
            onPick(announce.hex)
        } label: {
            HStack(spacing: 12) {
                AvatarView(store: store, peerHex: announce.hex, size: 40,
                           name: announce.contactName ?? announce.announcedName ?? "")
                VStack(alignment: .leading, spacing: 2) {
                    Text(announce.contactName ?? announce.announcedName ?? "Unnamed")
                        .font(.headline)
                    if announce.contactName != nil, let name = announce.announcedName {
                        Text("announces as \(name)").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        Text(shortHex(announce.hex))
                            .font(.system(.caption, design: .monospaced))
                        Text(announce.learnedAt, style: .relative)
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "bubble.left")
                    .foregroundStyle(Color.accentColor)
            }
            // Make the whole row tappable, not just the text glyphs (same pattern
            // as ConversationListView).
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

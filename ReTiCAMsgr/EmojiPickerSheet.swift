import SwiftUI
import ReTiCAMsgrCore

/// Full emoji picker for reactions: grouped grid, searchable by name, with the user's recently used
/// reactions (other than the always-shown quick ones) in a section at the top.
struct EmojiPickerSheet: View {
    var recent: [String] = []
    let onPick: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    private let catalog = EmojiCatalog.shared
    private let columns = [GridItem(.adaptive(minimum: 44), spacing: 4)]

    var body: some View {
        let searchResults: [EmojiCatalog.Entry] = query.isEmpty ? [] : catalog.search(query)
        NavigationStack {
            Group {
                if !query.isEmpty && searchResults.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 4) {
                            if query.isEmpty {
                                if !recent.isEmpty {
                                    Section {
                                        cells(catalog.entries(for: recent))
                                    } header: {
                                        sectionHeader("Recently Used")
                                    }
                                }
                                ForEach(catalog.groups) { group in
                                    Section {
                                        cells(group.emojis)
                                    } header: {
                                        sectionHeader(group.name)
                                    }
                                }
                            } else {
                                cells(searchResults)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
            #if os(iOS)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search emoji")
            #else
            .searchable(text: $query, prompt: "Search emoji")
            #endif
            .navigationTitle("React")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
    }

    private func cells(_ entries: [EmojiCatalog.Entry]) -> some View {
        ForEach(entries) { entry in
            Button {
                onPick(entry.emoji)
                dismiss()
            } label: {
                Text(entry.emoji)
                    .font(.system(size: 32))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.name)
        }
    }
}

#Preview {
    EmojiPickerSheet(recent: ["🔥", "🙏", "🎉"]) { print("picked", $0) }
}

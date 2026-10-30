import RecapCore
import SwiftUI

/// Searchable, multi-select channel list with a reorderable Pinned section.
/// Used by the share sheet and (pins only) Settings.
struct ChannelPicker: View {
    @Environment(AppModel.self) private var model
    let destination: DestinationKind
    let channels: [ChatChannel]
    @Binding var selection: Set<String>
    var disabled = false

    @State private var search = ""
    @State private var showDirectMessages = false

    private var pins: [PinnedChannel] { model.settings.pins(for: destination) }

    /// Pinned rows use live channel data when loaded, else the saved name.
    private var pinnedRows: [ChatChannel] {
        let byID = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return pins.map { byID[$0.id] ?? ChatChannel(id: $0.id, name: $0.name) }
    }

    private func matches(_ c: ChatChannel) -> Bool {
        search.isEmpty || c.name.localizedCaseInsensitiveContains(search)
    }

    private var otherRows: [ChatChannel] {
        channels.filter { c in
            !model.settings.isPinned(destination, c.id)
                && (showDirectMessages || c.kind != "Direct message" || selection.contains(c.id))
                && matches(c)
        }
    }

    private var noun: String {
        switch destination {
        case .slack: "channels"
        case .googleChat: "spaces"
        case .discord: "webhooks"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search \(channels.count) \(noun)", text: $search).textFieldStyle(.plain)
                if destination == .googleChat {
                    Toggle("Show DMs", isOn: $showDirectMessages).toggleStyle(.checkbox).font(.caption)
                }
            }
            .padding(6)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))

            List {
                let pinned = pinnedRows.filter(matches)
                if !pinned.isEmpty {
                    Section {
                        ForEach(pinned) { row($0, pinned: true) }
                            .onMove(perform: search.isEmpty ? { (offsets: IndexSet, index: Int) in movePins(from: offsets, to: index) } : nil)
                    } header: {
                        Label(search.isEmpty ? "Pinned — drag to reorder" : "Pinned", systemImage: "pin.fill")
                    }
                }
                Section {
                    ForEach(otherRows) { row($0, pinned: false) }
                } header: {
                    Text(search.isEmpty ? "All \(noun)" : "Matching \(noun)")
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .frame(minHeight: 220, idealHeight: 260)
            .disabled(disabled)
            .opacity(disabled ? 0.5 : 1)
        }
    }

    private func row(_ c: ChatChannel, pinned: Bool) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { selection.contains(c.id) },
                set: { on in if on { selection.insert(c.id) } else { selection.remove(c.id) } }
            )) {
                HStack(spacing: 6) {
                    Text(c.isPrivate && destination == .slack ? "🔒 \(c.name)" : c.name).lineLimit(1)
                    if let kind = c.kind, kind != "Space" {
                        Text(kind).font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 4).background(.quaternary, in: Capsule())
                    }
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            Button {
                model.settings.setPinned(!pinned, destination: destination, channel: c)
            } label: {
                Image(systemName: pinned ? "pin.slash" : "pin")
            }
            .buttonStyle(.borderless)
            .help(pinned ? "Unpin" : "Pin to top")
        }
        .contentShape(Rectangle())
    }

    private func movePins(from offsets: IndexSet, to index: Int) {
        model.settings.movePins(for: destination, fromOffsets: offsets, toOffset: index)
    }
}

/// Settings list for reordering and removing pins without opening a share.
struct PinnedChannelsEditor: View {
    @Environment(AppModel.self) private var model
    let destination: DestinationKind

    var body: some View {
        let pins = model.settings.pins(for: destination)
        if pins.isEmpty {
            Text("Nothing pinned yet. Use the pin button next to a channel when sharing.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            List {
                ForEach(pins) { pin in
                    HStack {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                        Text(pin.name)
                        Spacer()
                        Button {
                            model.settings.setPinned(false, destination: destination, channel: ChatChannel(id: pin.id, name: pin.name))
                        } label: {
                            Image(systemName: "pin.slash")
                        }
                        .buttonStyle(.borderless)
                        .help("Unpin")
                    }
                }
                .onMove { model.settings.movePins(for: destination, fromOffsets: $0, toOffset: $1) }
            }
            .frame(height: min(220, CGFloat(pins.count) * 28 + 12))
        }
    }
}

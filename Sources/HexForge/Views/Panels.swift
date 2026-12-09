import SwiftUI
import AppKit

// MARK: - Find / Replace

struct FindView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L.t("Find & Replace")).font(.headline)

            Picker(L.t("Mode"), selection: $state.findMode) {
                ForEach(FindMode.allCases) { mode in
                    Text(L.t(mode.rawValue)).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                Text(L.t("Find"))
                    .frame(width: 70, alignment: .leading)
                TextField(state.findMode == .hex ? L.t("e.g. 4D 5A ?? 00") : L.t("text to search"),
                          text: state.findMode == .hex ? $state.findHex : $state.findText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            }

            if state.findMode == .text {
                Toggle(L.t("Case sensitive"), isOn: $state.caseSensitive)
            }

            HStack {
                Text(L.t("Replace"))
                    .frame(width: 70, alignment: .leading)
                TextField(state.findMode == .hex ? L.t("hex bytes, same length") : L.t("replacement text, same length"),
                          text: $state.replaceWith)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            }

            Text(L.t("Note: replacement is fixed-length (overwrite). Use Edit ▸ Insert Bytes… or Delete Selection to change the file length."))
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(spacing: 10) {
                Button(L.t("Count All Matches")) { state.countFindMatches() }
                    .disabled(state.isCountingFindMatches || state.size == 0)
                if state.isCountingFindMatches {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                if state.findMatchCount > 0 || !state.findMatchOffsets.isEmpty {
                    Text(state.findMatchCountText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button(L.t("Clear Highlights")) { state.clearFindMatches() }
                        .buttonStyle(.link)
                }
            }

            HStack {
                Button(L.t("Find Previous")) { state.findPrevious() }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Button(L.t("Find Next")) { state.findNext() }
                    .keyboardShortcut("g", modifiers: [.command])
                Spacer()
                Button(L.t("Replace All")) { state.replaceAll() }
                    .disabled(state.isReadOnly)
                Button(L.t("Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

// MARK: - Goto sector (⌃G)

/// WinHex-style “Goto Sector” box: a decimal sector number. Logical sectors
/// count from the volume's DBR (sector 0) once a file system is parsed;
/// physical sectors count from the start of the disk/file.
struct GotoSectorView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var physical = false
    @State private var text = "0"
    @State private var error: String?

    private var sectorSize: Int {
        state.fsSectorSize > 0 ? state.fsSectorSize : max(1, state.sectorSize)
    }
    private var volumeBase: Int { state.displayBase }
    private var sector: Int? {
        Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    /// Volume cluster the logical sector falls into (needs a parsed file system).
    private var clusterText: String {
        guard !physical, let sector, sector >= 0,
              state.showFileSystem,
              let volume = state.fsBrowser.volume else { return "—" }
        let info = volume.info
        guard sector >= info.heapStartSector else { return "—" }
        let cluster = 2 + (sector - info.heapStartSector) / max(1, info.sectorsPerCluster)
        return cluster <= Int(info.totalClusters) + 1 ? "\(cluster)" : "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L.t("Goto Sector")).font(.headline)

            Picker("", selection: $physical) {
                Text(L.t("Logical (L)")).tag(false)
                Text(L.t("Physical (P)")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack {
                Text(L.t("Sector:"))
                    .frame(width: 90, alignment: .leading)
                TextField("0", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit(go)
            }

            HStack {
                Text(L.t("= Cluster:"))
                    .frame(width: 90, alignment: .leading)
                Text(clusterText)
                    .font(.system(.body, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            if let error {
                Text(error).font(.caption).foregroundColor(.red)
            }

            HStack {
                Spacer()
                Button(L.t("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L.t("Go"), action: go).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func go() {
        guard let sector, sector >= 0 else {
            error = L.t("Invalid number.")
            return
        }
        let offset = (physical ? 0 : volumeBase) + sector * sectorSize
        guard offset >= 0, offset < max(1, state.size) else {
            error = L.f("Offset beyond end of data (%d bytes).", state.size)
            return
        }
        state.goto(offset: offset)
        dismiss()
    }
}

// MARK: - Goto offset (⌥G)

/// WinHex-style “Goto Offset” box: a decimal value in bytes or sectors, taken
/// relative to the beginning (the volume DBR once a file system is parsed), the
/// current position (forwards/backwards) or the end of the volume (backwards).
struct GotoOffsetView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    enum RelativeMode: Int, CaseIterable, Identifiable {
        case beginning, current, currentBackward, endBackward
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .beginning:       return L.t("Beginning")
            case .current:         return L.t("Current position")
            case .currentBackward: return L.t("Current position (backward)")
            case .endBackward:     return L.t("End (backward)")
            }
        }
    }

    @State private var text = "0"
    @State private var useSectors = false
    @State private var relative: RelativeMode = .beginning
    @State private var error: String?

    private var unitFactor: Int {
        useSectors ? (state.fsSectorSize > 0 ? state.fsSectorSize : max(1, state.sectorSize)) : 1
    }
    /// Addressing origin: the DBR once a file system is parsed, else byte 0.
    private var startBase: Int { state.displayBase }
    /// End reference: the volume's last sector when parsed, else the data end.
    private var endBase: Int {
        (state.showFileSystem ? state.fsBrowser.volume?.endOffset : nil) ?? state.size
    }
    private var value: Int? {
        Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private var result: Int {
        let amount = (value ?? 0) * unitFactor
        switch relative {
        case .beginning:       return startBase + amount
        case .current:         return state.cursor + amount
        case .currentBackward: return state.cursor - amount
        case .endBackward:     return max(startBase, endBase - amount)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L.t("Goto Offset")).font(.headline)

            HStack {
                Text(L.t("Offset:"))
                    .frame(width: 90, alignment: .leading)
                TextField("0", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit(go)
            }

            HStack {
                Text(L.t("Unit"))
                    .frame(width: 90, alignment: .leading)
                Picker("", selection: $useSectors) {
                    Text(L.t("Bytes")).tag(false)
                    Text(L.t("Sectors")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L.t("Relative to"))
                    .foregroundColor(.secondary)
                Picker("", selection: $relative) {
                    ForEach(RelativeMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }

            Text(L.f("Result: %d", result - startBase))
                .font(.caption)
                .foregroundColor(.secondary)

            if let error {
                Text(error).font(.caption).foregroundColor(.red)
            }

            HStack {
                Spacer()
                Button(L.t("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L.t("Go"), action: go).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func go() {
        guard let value, value >= 0 else {
            error = L.t("Invalid number.")
            return
        }
        let offset = result
        guard offset >= 0, offset < max(1, state.size) else {
            error = L.f("Offset beyond end of data (%d bytes).", state.size)
            return
        }
        state.goto(offset: offset)
        dismiss()
    }
}

// MARK: - Fill selection

struct FillView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var text = "00"
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L.t("Fill Selection")).font(.headline)

            Text(L.f("Target: %@", state.hasSelection ? L.f("%d selected byte(s)", state.selectionLength) : L.t("current byte only")))
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Text(L.t("Value"))
                    .frame(width: 70, alignment: .leading)
                TextField(L.t("hex byte (e.g. 00, FF) or single char"), text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            }

            if let error {
                Text(error).font(.caption).foregroundColor(.red)
            }

            HStack {
                Spacer()
                Button(L.t("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L.t("Fill"), action: fill).keyboardShortcut(.defaultAction)
                    .disabled(state.isReadOnly || !state.hasContent)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func fill() {
        guard let byte = parseByte(text) else {
            error = L.t("Enter a hex byte like 00/FF, or a single character.")
            return
        }
        state.fillSelection(with: byte)
        dismiss()
    }

    private func parseByte(_ raw: String) -> UInt8? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count == 2, let v = UInt8(s, radix: 16) { return v }
        if s.count == 1, let scalar = s.unicodeScalars.first, scalar.value < 256 {
            return UInt8(scalar.value)
        }
        // allow "0x41"
        if s.lowercased().hasPrefix("0x"), let v = UInt8(String(s.dropFirst(2)), radix: 16) { return v }
        return nil
    }
}

// MARK: - Insert bytes

struct InsertView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L.t("Insert Bytes")).font(.headline)

            Text(L.f("Inserted at offset %d (0x%@), growing the file.", state.cursor, String(state.cursor, radix: 16).uppercased()))
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Text(L.t("Hex"))
                    .frame(width: 70, alignment: .leading)
                TextField(L.t("e.g. DE AD BE EF"), text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit(insert)
            }

            if let error {
                Text(error).font(.caption).foregroundColor(.red)
            }

            HStack {
                Button(L.t("From Clipboard")) {
                    if let s = NSPasteboard.general.string(forType: .string) {
                        text = s
                        error = nil
                    } else {
                        error = L.t("Clipboard does not contain text.")
                    }
                }
                Spacer()
                Button(L.t("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L.t("Insert"), action: insert).keyboardShortcut(.defaultAction)
                    .disabled(state.isReadOnly)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func insert() {
        guard let pattern = BytePattern.parseHex(text), !pattern.bytes.isEmpty else {
            error = L.t("Enter hex bytes, e.g. DE AD BE EF.")
            return
        }
        state.insertHex(text)
        dismiss()
    }
}

// MARK: - Hash / checksum

struct HashView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var scopeSelection = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L.t("Hash / Checksum")).font(.headline)

            Picker(L.t("Scope"), selection: $scopeSelection) {
                Text(L.t("Whole file")).tag(false)
                Text(L.t("Selection")).tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(!state.hasSelection)

            HStack {
                Button {
                    state.computeHashes(overSelection: scopeSelection)
                } label: {
                    Label(L.t("Compute"), systemImage: "play.fill")
                }
                .disabled(!state.hasContent || state.isHashing)

                if state.isHashing {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(L.t("Copy All")) { copyAll() }
                    .disabled(state.hashResults.isEmpty)
                Button(L.t("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }

            if state.hashResults.isEmpty {
                Text(state.hasContent ? L.t("Run Compute to calculate checksums.") : L.t("Open a file first."))
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(state.hashResults) { item in
                        HStack(alignment: .top) {
                            Text(item.algorithm)
                                .frame(width: 80, alignment: .leading)
                                .foregroundColor(.secondary)
                            Text(item.value)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer()
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func copyAll() {
        let text = state.hashResults.map { "\($0.algorithm): \($0.value)" }.joined(separator: "\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        state.statusMessage = L.t("Checksums copied")
    }
}
import SwiftUI

/// Sector-level clone panel modelled on the classic WinHex dialog: source and
/// destination on the left, copy range on the right, bad-sector options below.
struct CloneView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L.t("Disk Clone (Sector Copy)")).font(.headline)

            HStack(alignment: .top, spacing: 12) {
                GroupBox(label: Text(L.t("Source — Storage Medium")).font(.caption)) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Text(L.t("Source"))
                                .frame(width: 64, alignment: .leading)
                            TextField(L.t("path, or /dev/rdisk2"), text: $state.cloneSource)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .disabled(state.isCloning)
                        }
                        HStack(spacing: 6) {
                            Spacer().frame(width: 64)
                            Button(L.t("Device…")) { state.chooseCloneDevice() }
                                .disabled(state.isCloning)
                            Button(L.t("File…")) { state.chooseCloneSource() }
                                .disabled(state.isCloning)
                            Spacer()
                        }

                        Divider()

                        HStack(spacing: 6) {
                            Text(L.t("Destination"))
                                .frame(width: 64, alignment: .leading)
                            TextField(L.t("output image path"), text: $state.cloneDestination)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .disabled(state.isCloning)
                        }
                        HStack(spacing: 6) {
                            Spacer().frame(width: 64)
                            Button(L.t("File…")) { state.chooseCloneDestination() }
                                .disabled(state.isCloning)
                            Spacer()
                        }
                    }
                    .padding(6)
                }
                .frame(maxWidth: .infinity)

                GroupBox(label: Text(L.t("Copy Range")).font(.caption)) {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(L.t("Copy entire storage medium"), isOn: $state.cloneWholeMedia)
                            .disabled(state.isCloning)
                        sectorField(L.t("Start sector (source)"), $state.cloneStartSector)
                        sectorField(L.t("Start sector (target)"), $state.cloneTargetSector)
                        sectorField(L.t("Sector count"), $state.cloneSectorCount)
                    }
                    .padding(6)
                }
                .frame(width: 300)
            }

            VStack(alignment: .leading, spacing: 6) {
                Toggle(L.t("Log in background (no error prompts)"), isOn: $state.cloneQuiet)

                HStack(spacing: 6) {
                    Toggle(L.t("Bad source sector fill pattern"), isOn: $state.cloneBadFillEnabled)
                    TextField("UNREADABLESECTOR", text: $state.cloneBadFill)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 260)
                        .disabled(!state.cloneBadFillEnabled || state.isCloning)
                }

                HStack(spacing: 24) {
                    Toggle(L.t("Simultaneous I/O"), isOn: $state.cloneSimultaneousIO)
                        .disabled(state.isCloning)
                    Toggle(L.t("Reverse copy (back to front)"), isOn: $state.cloneReverse)
                        .disabled(state.isCloning)
                }

                HStack(spacing: 6) {
                    Toggle(L.t("Skip sectors on a bad sector"), isOn: $state.cloneSkipBadEnabled)
                    TextField("", value: $state.cloneSkipBadSectors, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 64)
                        .disabled(!state.cloneSkipBadEnabled || state.isCloning)
                }
            }
            .toggleStyle(.checkbox)
            .font(.system(size: 11))

            HStack(spacing: 14) {
                Picker(L.t("Sector size"), selection: $state.cloneSectorSize) {
                    Text("512 B").tag(512)
                    Text("4096 B").tag(4096)
                }
                .frame(width: 150)
                .disabled(state.isCloning)

                Picker(L.t("Block size"), selection: $state.cloneBlockSize) {
                    Text(L.t("512 B")).tag(512)
                    Text(L.t("4 KiB")).tag(4096)
                    Text(L.t("64 KiB")).tag(65536)
                    Text(L.t("1 MiB")).tag(1 << 20)
                    Text(L.t("4 MiB")).tag(4 << 20)
                }
                .frame(width: 160)
                .disabled(state.isCloning)

                Toggle(L.t("Verify after write"), isOn: $state.cloneVerify)
                    .disabled(state.isCloning)
                Spacer()
            }

            if state.isCloning || !state.cloneStatus.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if state.cloneTotalBytes > 0 {
                        ProgressView(value: state.cloneProgress)
                    } else {
                        ProgressView()
                    }
                    Text(state.cloneStatus)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                    if !state.cloneLog.isEmpty {
                        ScrollView {
                            Text(state.cloneLog)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(height: 52)
                    }
                }
            }

            Spacer(minLength: 0)

            HStack {
                if state.isCloning {
                    Button(L.t("Cancel Clone")) { state.cancelClone() }
                }
                Spacer()
                Button(L.t("Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(state.isCloning)
                Button(L.t("Start Clone")) { state.startClone() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.isCloning)
            }
        }
        .padding(20)
        .frame(width: 780, height: 600)
        .sheet(isPresented: $state.showDiskList) { DiskListView() }
        .onAppear {
            if state.cloneSource.isEmpty, let url = state.document.url {
                state.cloneSource = url.path
            }
        }
    }

    private func sectorField(_ title: String, _ value: Binding<Int64>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
            TextField("", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 96)
                .disabled(state.cloneWholeMedia || state.isCloning)
        }
    }
}

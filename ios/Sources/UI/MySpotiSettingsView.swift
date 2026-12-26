import SwiftUI

struct MySpotiSettingsView: View {
    @State private var snapshot = MySpoti.Snapshot()
    @State private var repoURL = ""
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var pendingInstall: MySpoti.Entry?
    @State private var challenge: MySpoti.Challenge?
    @State private var completedChallenge: (MySpoti.Challenge, URL?)?
    @State private var authAction: AuthAction?

    private struct AuthAction {
        let id = UUID()
        let extensionId: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                if let nct = snapshot.entries.first(where: { $0.id == AudioSourceId.NCT.rawValue }),
                   !snapshot.installed.contains(where: { $0.id == nct.id }) {
                    Button("Cài NCT Flow · Lossless") { pendingInstall = nct }
                        .buttonStyle(.borderedProminent)
                    Text("Sau khi cài, mở NCT Flow trong Đã cài đặt để đăng nhập NhacCuaTui.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Kho extension").font(.headline)
                TextField("URL repo hoặc catalog", text: $repoURL)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addRepo)
                HStack {
                    Button("Thêm kho", action: addRepo)
                        .disabled(repoURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Làm mới") { run("refresh") }
                    if busy { ProgressView() }
                }
                .buttonStyle(.bordered)
                ForEach(snapshot.repos) { repo in
                    HStack {
                        Text(repo.label).lineLimit(1)
                        Spacer()
                        Button(role: .destructive) {
                            run("remove_repo", ["url": .text(repo.url)])
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("Xóa kho \(repo.label)")
                    }
                }
            }
            .padding(14)
            .playerGlass(cornerRadius: 16)

            if !snapshot.installed.isEmpty {
                Text("Đã cài đặt").font(.headline)
                ForEach(snapshot.installed) { entry in
                    DisclosureGroup {
                        installedDetails(entry)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.name).font(.headline)
                            Text(entry.enabled ? "Đang bật" : "Đã tắt")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                    .playerGlass(cornerRadius: 16)
                }
            }

            if !snapshot.entries.isEmpty {
                Text("Có trong kho").font(.headline)
                ForEach(snapshot.repos) { repo in
                    ForEach(snapshot.entries.filter { $0.repoUrl == repo.url }, id: \.id) { entry in
                        let installed = snapshot.installed.first { $0.id == entry.id }
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.name).font(.headline)
                                if !entry.version.isEmpty {
                                    Text(entry.version).font(.caption).foregroundStyle(.secondary)
                                }
                                if !entry.description.isEmpty {
                                    Text(entry.description).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            Button(installed == nil ? "Cài đặt" : "Cập nhật") { pendingInstall = entry }
                                .buttonStyle(.bordered)
                                .disabled(installed?.version == entry.version)
                        }
                        .padding(14)
                        .playerGlass(cornerRadius: 16)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(busy)
        .task { await update("snapshot") }
        .task(id: authAction?.id) {
            guard let authAction else { return }
            for _ in 0..<48 {
                do {
                    if let pending = try await MySpoti.pendingAuth(), pending.extensionId == authAction.extensionId {
                        challenge = pending
                        return
                    }
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return
                }
            }
            if !Task.isCancelled { self.authAction = nil }
        }
        .sheet(item: $challenge, onDismiss: finishAuth) { pending in
            MySpotiAuthView(challenge: pending) { url in
                completedChallenge = (pending, url)
                challenge = nil
            }
            .interactiveDismissDisabled()
            .appSheetBackground()
        }
        .appDialog("MySpoti", message: errorMessage, isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        ))
        .appDialog("Cài extension từ kho này?",
                   message: pendingInstall.map {
                       "Extension sẽ nhận thông tin bài hát khi tìm nguồn phát. Chỉ cài từ kho bạn tin tưởng.\n\($0.repoUrl)"
                   },
                   isPresented: Binding(get: { pendingInstall != nil },
                                        set: { if !$0 { pendingInstall = nil } }),
                   confirmTitle: pendingInstall.map { "Cài \($0.name)" } ?? "Cài extension", cancelTitle: "Hủy") {
            guard let pendingInstall else { return }
            run("install", ["id": .text(pendingInstall.id), "repo": .text(pendingInstall.repoUrl)])
        }
    }

    private func installedDetails(_ entry: MySpoti.Installed) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !entry.description.isEmpty {
                Text(entry.description).font(.caption).foregroundStyle(.secondary)
            }
            if !entry.status.isEmpty {
                Text(entry.status).font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Dùng khi tìm nguồn phát", isOn: Binding(
                get: { entry.enabled },
                set: { run("enable", ["id": .text(entry.id), "enabled": .bool($0)]) }
            ))
            HStack {
                Button {
                    run("move", ["id": .text(entry.id), "delta": .number(-1)])
                } label: {
                    Label("Tăng ưu tiên", systemImage: "arrow.up")
                }
                .disabled(snapshot.installed.first?.id == entry.id)
                Button {
                    run("move", ["id": .text(entry.id), "delta": .number(1)])
                } label: {
                    Label("Giảm ưu tiên", systemImage: "arrow.down")
                }
                .disabled(snapshot.installed.last?.id == entry.id)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            ForEach(entry.settings) { setting in
                let value = entry.values[setting.key] ?? setting.default ?? .null
                MySpotiSettingRow(setting: setting, value: value) { newValue in
                    var fields: MySpoti.Fields = ["id": .text(entry.id), "key": .text(setting.key)]
                    fields["value"] = newValue
                    run(setting.type == "button" ? "button" : "setting", fields)
                }
            }
            Button("Gỡ extension", role: .destructive) { run("remove", ["id": .text(entry.id)]) }
                .buttonStyle(.bordered)
        }
        .padding(.top, 8)
    }

    private func addRepo() {
        let url = repoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        Task {
            if await update("add_repo", ["url": .text(url)]) && repoURL.trimmingCharacters(in: .whitespacesAndNewlines) == url {
                repoURL = ""
            }
        }
    }

    private func run(_ action: String, _ fields: MySpoti.Fields = [:]) {
        Task {
            guard await update(action, fields), action == "button", let id = fields["id"]?.string else { return }
            authAction = AuthAction(extensionId: id)
        }
    }

    private func finishAuth() {
        guard let (pending, url) = completedChallenge else { return }
        completedChallenge = nil
        authAction = nil
        Task {
            do {
                try await MySpoti.finishAuth(pending, url: url)
                _ = await update("snapshot")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    @discardableResult
    @MainActor
    private func update(_ action: String, _ fields: MySpoti.Fields = [:]) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            snapshot = try await MySpoti.manage(action, fields)
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

private struct MySpotiSettingRow: View {
    let setting: MySpoti.Setting
    let value: MySpoti.Value
    let save: (MySpoti.Value?) -> Void
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch setting.type {
            case "toggle", "bool", "boolean":
                Toggle(setting.label, isOn: Binding(get: { value.isOn }, set: { save(.bool($0)) }))
            case "select", "dropdown":
                Picker(setting.label, selection: Binding(get: { value.string }, set: { save(.text($0)) })) {
                    if !setting.options.contains(value.string) {
                        Text(value.string.isEmpty ? "Chọn" : value.string).tag(value.string)
                    }
                    ForEach(setting.options, id: \.self) { Text($0).tag($0) }
                }
            case "button":
                Button(setting.label) { save(nil) }.buttonStyle(.bordered)
            default:
                Text(setting.label).font(.subheadline)
                HStack {
                    if setting.type == "secret" || setting.type == "password" {
                        SecureField(setting.label, text: $draft)
                            .textContentType(.password)
                    } else {
                        TextField(setting.label, text: $draft)
                    }
                    Button("Lưu") { save(.text(draft)) }
                        .disabled(draft == value.string)
                }
                .textFieldStyle(.roundedBorder)
                .onAppear { draft = value.string }
                .onChange(of: value.string) { draft = $0 }
            }
            if let description = setting.description, !description.isEmpty {
                Text(description).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

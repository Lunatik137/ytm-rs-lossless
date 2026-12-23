#if DEBUG
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PodcastAuditViewModel: ObservableObject {
    @Published private(set) var run: PodcastAuditRun?
    @Published private(set) var running = false
    @Published private(set) var stopping = false
    private var task: Task<Void, Never>?

    func start(store: PlayerStore) {
        guard task == nil else { return }
        let inventory = PodcastAuditInventory(store: store)
        let audit = PodcastAuditRun()
        run = audit
        running = true
        task = Task { [weak self] in
            await audit.run(
                roots: inventory.roots(),
                page: { list, cursor in try await inventory.page(list, cursor: cursor) },
                inspect: { episode, preview in
                    guard inventory.isCurrentSession else { return .unavailable("Đã đổi phiên") }
                    guard let native = inventory.episodes[episode.id] else {
                        return .unavailable("Không tìm thấy dữ liệu tập trong phiên")
                    }
                    let result = await store.spotifyPodcasts.auditTranscript(native, preview: preview)
                    return inventory.isCurrentSession ? result : .unavailable("Đã đổi phiên")
                },
                valid: { inventory.isCurrentSession },
                changed: { self?.objectWillChange.send() }
            )
            self?.task = nil
            self?.stopping = false
            self?.running = false
        }
    }

    func stop() {
        guard let task, !stopping else { return }
        stopping = true
        task.cancel()
    }
}

@MainActor
struct PodcastAuditView: View {
    @ObservedObject var store: PlayerStore
    @ObservedObject var model: PodcastAuditViewModel
    @State private var showExporter = false
    @State private var exportDocument: PodcastAuditCSVDocument?
    @State private var exportNotice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button { store.settingsSection = nil } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .semibold))
                        .padding(8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Quay lại Cài đặt")
                Text("Kiểm tra lời podcast")
                    .font(.headline)
                Spacer()
            }
            controls
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    Text("Rà soát tập đầy đủ và đoạn nghe thử trong phiên Spotube hiện tại. Khoảng trống giữa các mốc lời chưa được đối chiếu audio, không khẳng định là thiếu lời.")
                        .font(.footnote)
                        .foregroundColor(AppColors.textSecondary)

                    if let run = model.run {
                        if !run.lists.isEmpty {
                            sectionTitle("Danh sách")
                            ForEach(run.lists, id: \.list.id) { state in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(state.list.title).font(.subheadline.weight(.semibold))
                                    if let problem = state.problem {
                                        Text("\(state.pages) trang • Chưa tải hết: \(problem)")
                                            .foregroundStyle(.orange)
                                    } else if state.exhausted {
                                        Text("\(state.pages) trang • Đã tải hết")
                                            .foregroundColor(AppColors.textSecondary)
                                    } else {
                                        Text("\(state.pages) trang • Chưa tải hết")
                                            .foregroundColor(AppColors.textSecondary)
                                    }
                                }
                                .font(.footnote)
                            }
                        }
                        if !run.rows.isEmpty {
                            sectionTitle("Kết quả từng tập")
                            ForEach(run.rows, id: \.episode.id) { row in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(row.episode.title).font(.subheadline.weight(.semibold))
                                    Text(row.status)
                                        .font(.footnote.weight(.semibold))
                                    Text("Đầy đủ: \(row.full.label)")
                                    Text("Nghe thử: \(row.preview.label)")
                                }
                                .font(.caption)
                                .foregroundColor(AppColors.textSecondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 12)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .foregroundColor(.white)
        .tint(store.accentColor)
        .onDisappear { model.stop() }
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: .commaSeparatedText,
            defaultFilename: "spotube-kiem-tra-loi-podcast.csv"
        ) { result in
            switch result {
            case .success: exportNotice = "Đã xuất CSV."
            case .failure(let error):
                let failure = error as NSError
                if failure.domain != NSCocoaErrorDomain || failure.code != NSUserCancelledError {
                    exportNotice = "Không lưu được CSV. Bạn có thể thử lại."
                }
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let run = model.run {
                Text(model.stopping ? "Đang dừng…" : run.phase)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("podcast-audit-status")
                Text("\(run.pageCount) trang đã đọc • \(run.checkedCount)/\(run.discoveredCount) tập đã rà soát")
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(AppColors.textSecondary)
                if model.running {
                    if run.discoveredCount > 0 && run.lists.allSatisfy(\.exhausted) {
                        ProgressView(value: Double(run.checkedCount), total: Double(run.discoveredCount))
                    } else {
                        ProgressView()
                    }
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { scanActions }
                VStack(alignment: .leading, spacing: 8) { scanActions }
            }
            if !model.running && model.run != nil {
                Text("Quét lại sẽ bắt đầu từ trang đầu của phiên hiện tại và thay kết quả cũ.")
                    .font(.caption)
                    .foregroundColor(AppColors.textSecondary)
            }
            if let exportNotice {
                Text(exportNotice).font(.footnote)
            }
        }
    }

    @ViewBuilder
    private var scanActions: some View {
        if model.running {
            Button("Dừng") { model.stop() }
                .buttonStyle(.bordered)
                .disabled(model.stopping)
                .accessibilityIdentifier("podcast-audit-stop")
        } else {
            Button(model.run == nil ? "Bắt đầu quét" : "Thử lại từ đầu") {
                exportNotice = nil
                model.start(store: store)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("podcast-audit-start")
            if let run = model.run {
                Button(run.isComplete ? "Xuất CSV" : "Xuất CSV chưa hoàn tất") {
                    exportNotice = nil
                    exportDocument = PodcastAuditCSVDocument(contents: run.csv())
                    showExporter = true
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("podcast-audit-export")
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .foregroundColor(store.accentColor)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct PodcastAuditCSVDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]
    let contents: Data

    init(contents: String) {
        self.contents = Data(contents.utf8)
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.contents = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: contents)
    }
}
#endif

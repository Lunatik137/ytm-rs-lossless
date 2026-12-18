import SwiftUI

struct SpotifyPodcastPicker: View {
    private struct Search: Equatable {
        let term: String
        let retry: Int
    }

    @ObservedObject var podcasts: SpotifyPodcastStore
    let onOpen: (SpotifyPodcastShow) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""
    @State private var selected: [SpotifyPodcastShow] = []
    @State private var results: [SpotifyPodcastShow] = []
    @State private var completion: Search?
    @State private var nextOffset: Int?
    @State private var retry = 0
    @State private var pageDownloading = false
    @State private var searchFailed = false
    @State private var error: String?

    private var request: Search { Search(term: query.trimmingCharacters(in: .whitespacesAndNewlines), retry: retry) }

    var body: some View {
        let search = request
        return NavigationStack {
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    TextField("Tên podcast hoặc nhà phát hành", text: $query)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                }
                .padding(.horizontal, 13)
                .frame(minHeight: 44)
                .playerGlass(cornerRadius: 15)
                .padding(.horizontal, 16)

                ScrollView {
                    pickerContent(search)
                        .padding(16)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .padding(.top, 7)
            .background(Color(hex: 0x131820).ignoresSafeArea())
            .navigationTitle("Chọn podcast")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }.disabled(podcasts.saving)
                }
                if podcasts.signedIn {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(selected.isEmpty ? "Theo dõi" : "Theo dõi (\(selected.count))") {
                            Task { await followSelection() }
                        }
                        .disabled(selected.isEmpty || podcasts.saving)
                    }
                }
            }
        }
        .interactiveDismissDisabled(podcasts.saving)
        .tint(AppColors.spotifyGreen)
        .libraryError($error)
        .task(id: search) { await performSearch(search) }
        .task {
            if podcasts.followed == nil { await podcasts.refreshFollowing() }
            if podcasts.feed == nil { await podcasts.refreshFeed() }
        }
    }

    @ViewBuilder
    private func pickerContent(_ search: Search) -> some View {
        let suggestions = podcasts.feed?.shows ?? []
        let shows = search.term.isEmpty ? suggestions : results
        if !search.term.isEmpty && completion != search {
            ProgressView("Đang tìm podcast…").frame(maxWidth: .infinity)
        } else if !search.term.isEmpty && searchFailed {
            ErrorBannerView(message: "Không tìm được podcast từ Spotify.") { retry += 1 }
        } else if shows.isEmpty {
            if search.term.isEmpty && podcasts.loadingFeed {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                Text(search.term.isEmpty ? "Nhập tên để tìm chương trình." : "Không tìm thấy chương trình.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        } else {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 15, alignment: .topLeading),
                                count: dynamicTypeSize.isAccessibilitySize ? 2 : 3)
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(shows) { show in
                    VStack(alignment: .leading, spacing: 4) {
                        Button { choose(show) } label: {
                            SpotifyPodcastShowTile(show: show, checked: podcasts.isFollowing(show) || selected.contains { $0.id == show.id })
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected.contains { $0.id == show.id } ? .isSelected : [])
                        Button("Xem chương trình") { open(show) }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppColors.spotifyGreen)
                            .frame(minHeight: 44)
                            .buttonStyle(.plain)
                    }
                }
            }
            if !search.term.isEmpty, let nextOffset {
                Button {
                    Task { await loadNext(search, offset: nextOffset) }
                } label: {
                    if pageDownloading { ProgressView() } else { Text("Xem thêm podcast") }
                }
                .buttonStyle(.bordered)
                .disabled(pageDownloading)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func choose(_ show: SpotifyPodcastShow) {
        if !podcasts.signedIn || podcasts.isFollowing(show) {
            open(show)
        } else if let index = selected.firstIndex(where: { $0.id == show.id }) {
            selected.remove(at: index)
        } else {
            selected.append(show)
        }
    }

    private func open(_ show: SpotifyPodcastShow) {
        onOpen(show)
        dismiss()
    }

    private func performSearch(_ search: Search) async {
        nextOffset = nil
        pageDownloading = false
        searchFailed = false
        results = []
        guard !search.term.isEmpty else { return }
        do {
            try await Task.sleep(nanoseconds: 280_000_000)
            let page = try await podcasts.search(search.term, offset: 0)
            guard !Task.isCancelled, search == request else { return }
            var ids = Set<String>()
            results = page.items.filter { ids.insert($0.id).inserted }
            nextOffset = page.nextOffset
            completion = search
        } catch {
            guard !Task.isCancelled, search == request else { return }
            searchFailed = true
            completion = search
        }
    }

    private func loadNext(_ search: Search, offset: Int) async {
        guard !pageDownloading else { return }
        pageDownloading = true
        defer { if search == request { pageDownloading = false } }
        do {
            let page = try await podcasts.search(search.term, offset: offset)
            guard search == request else { return }
            var ids = Set(results.map(\.id))
            results.append(contentsOf: page.items.filter { ids.insert($0.id).inserted })
            nextOffset = page.nextOffset
        } catch {
            if search == request { self.error = "Không thể tải thêm podcast." }
        }
    }

    private func followSelection() async {
        do {
            try await podcasts.setFollowing(selected, following: true)
            dismiss()
        } catch {
            selected.removeAll { podcasts.isFollowing($0) }
            self.error = "Không thể theo dõi tất cả chương trình đã chọn. Hãy thử lại."
        }
    }
}

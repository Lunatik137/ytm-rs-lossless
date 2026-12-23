import SwiftUI

struct SpotifyPodcastPicker: View {
    private struct Search: Equatable {
        let term: String
        let retry: Int

        var canSearch: Bool { term.count >= 2 }
    }

    @ObservedObject var podcasts: SpotifyPodcastStore
    var onFollowed: () -> Void = {}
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
        return VStack(alignment: .leading, spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 48, height: 44)
                    .playerGlass(cornerRadius: 14, interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Đóng")
            .disabled(podcasts.saving)
            .padding(.horizontal, 18)

            Text("Chọn podcast")
                .font(.system(.largeTitle, design: .rounded, weight: .heavy))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 18)

            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField("Tên, nhà phát hành hoặc link Spotify", text: $query)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { retry += 1 }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 40, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Xóa tìm kiếm")
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .playerGlass(cornerRadius: 16)
            .padding(.horizontal, 18)

            ScrollView {
                pickerContent(search)
                    .padding(18)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .disabled(podcasts.saving)
        }
        .padding(.top, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0x131820).ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !selected.isEmpty {
                Button {
                    Task { await followSelection() }
                } label: {
                    Text(podcasts.saving ? "Đang theo dõi…" : "Theo dõi (\(selected.count))")
                        .fontWeight(.bold)
                        .padding(.horizontal, 24)
                        .frame(minHeight: 46)
                        .foregroundStyle(.black)
                        .background(AppColors.spotifyGreen, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(podcasts.saving)
                .opacity(podcasts.saving ? 0.65 : 1)
                .frame(maxWidth: .infinity)
                .padding(10)
            }
        }
        .interactiveDismissDisabled(podcasts.saving)
        .tint(AppColors.spotifyGreen)
        .libraryError($error)
        .task(id: search) { await performSearch(search) }
        .task {
            async let discovery: Void = podcasts.refreshFeed(force: false)
            async let following: Void = podcasts.refreshFollowing(force: false)
            _ = await (discovery, following)
        }
    }

    @ViewBuilder
    private func pickerContent(_ search: Search) -> some View {
        let suggestions = podcasts.feed?.shows ?? []
        let shows = search.canSearch ? results : suggestions
        if search.canSearch && completion != search {
            ProgressView("Đang tìm podcast…").frame(maxWidth: .infinity)
        } else if search.canSearch && searchFailed {
            ErrorBannerView(message: "Không thể tải kết quả tìm kiếm. Bạn có thể dán liên kết chương trình Spotify.") { retry += 1 }
        } else if !search.term.isEmpty && !search.canSearch {
            Text("Nhập ít nhất 2 ký tự để tìm podcast.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        } else if shows.isEmpty {
            if search.term.isEmpty && podcasts.loadingFeed {
                ProgressView().frame(maxWidth: .infinity)
            } else if search.term.isEmpty && podcasts.feedFailed {
                ErrorBannerView(message: "Không thể tải chương trình từ Spotify.") {
                    Task { await podcasts.refreshFeed() }
                }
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
            if search.canSearch, let nextOffset {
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
        guard !Task.isCancelled, search == request else { return }
        completion = nil
        nextOffset = nil
        pageDownloading = false
        searchFailed = false
        results = []
        guard search.canSearch else { return }
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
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
        guard search == request, completion == search, nextOffset == offset, !pageDownloading else { return }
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
        guard !podcasts.saving else { return }
        do {
            try await podcasts.setFollowing(selected, following: true)
            onFollowed()
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            selected.removeAll { podcasts.isFollowing($0) }
            self.error = SpotifyPodcastFollowRequest.errorMessage(for: error)
        }
    }
}

import SwiftUI
import SwiftData
import UIKit

private enum PhotoScreenMode: Equatable {
    case overview
    case group(String)
}

struct ReviewOverviewGroup: Identifiable, Codable, Sendable {
    var id: String { previewID }
    let title: String
    var photoIDs: [String]
    let previewID: String
    var completed: Bool = false

    init(title: String, photoIDs: [String], previewID: String, completed: Bool = false) {
        self.title = title
        self.photoIDs = photoIDs
        self.previewID = previewID
        self.completed = completed
    }
}

private enum OverviewMotion {
    static let cardSize = CGSize(width: 224, height: 310)
    static let sideOffset: CGFloat = 92
    static let sideScale: CGFloat = 0.91
    static let rotation = 7.0
    static let radius: CGFloat = 20
}

struct ReviewTabView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("theme") private var themeRaw = AppTheme.crimson.rawValue
    @AppStorage("reviewGroupSize") private var reviewGroupSize = 20
    @AppStorage("reviewRecentDedupEnabled") private var reviewRecentDedupEnabled = true
    @Binding var session: ExploreSession?
    @Binding var groups: [ReviewOverviewGroup]
    let isActive: Bool
    let onShowLocation: (PhotoRecord, ExploreSession) -> Void
    let onReturnToMap: () -> Void
    let onImmersiveChanged: (Bool) -> Void

    @State private var mode: PhotoScreenMode = .overview
    @State private var openedGroupID: String?
    @State private var mediaFilter: ReviewMediaFilter = .all
    @State private var menuPresented = false
    @State private var previewImages: [String: UIImage] = [:]
    @State private var overviewLoadGeneration = 0
    @State private var candidateCount: Int?
    @State private var sessionLoadGeneration = 0
    @State private var sessionLoading = false
    @State private var sessionLoader = LatestTaskRunner<ReviewSessionLoader.Result?>()
    @State private var currentGroupIndex: Int? = nil
    @State private var moreLoader = LatestTaskRunner<ReviewSessionLoader.Result?>()
    @State private var moreGeneration = 0
    @State private var loadingMore = false
    @State private var openNextWhenLoaded = false
    @State private var spares: [ReviewOverviewGroup] = []
    @State private var seenIDs: Set<String> = []
    @State private var visitCompleted = false
    @State private var sideRefreshPending: Bool?
    @State private var sideRefreshTask: Task<Void, Never>?

    private static let spareTarget = 3

    private var pendingGroups: [ReviewOverviewGroup] { groups.filter { !$0.completed } }

    private static let sessionKey = ReviewSessionPersistence.groupsKey
    private static let sessionIndexKey = ReviewSessionPersistence.currentIndexKey

    private var theme: AppTheme { AppTheme(rawValue: themeRaw) ?? .crimson }

    var body: some View {
        #if DEBUG
        let _ = PerformanceDiagnostics.event("ReviewTabView.body")
        #endif
        ZStack(alignment: .topLeading) {
            switch mode {
            case .overview:
                overview
            case .group:
                if let session {
                    PhotoExploreView(
                        session: session,
                        theme: theme,
                        isActive: isActive,
                        showsDismissButton: true,
                        onShowLocation: { onShowLocation($0, session) },
                        onExitReview: returnToOverview,
                        onDismissRequested: returnToOverview,
                        onNextGroup: advanceToNextGroup,
                        onConfirmedDeletion: advanceToNextGroup
                    )
                    .id(session.id)
                    .transition(.opacity)
                } else {
                    overview
                }
            }
        }
        .task {
            await refreshOverviewWhenDataIsReady()
            #if DEBUG
            if TestHooks.autoReviewGroup {
                try? await Task.sleep(for: .seconds(1))
                for _ in 0..<24 {
                    if let first = groups.first {
                        if TestHooks.autoOrientationSwipe,
                           let pair = orientationPairForTesting() {
                            openGroup(pair)
                        } else {
                            openGroup(first)
                        }
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                    prepareSessionIfNeeded()
                }
            }
            #endif
        }
        .onAppear {
            #if DEBUG
            PerformanceDiagnostics.event("ReviewTabView.onAppear")
            MapDebugLog.log("ReviewTabView onAppear（挂载）")
            #endif
            mode = .overview
            openedGroupID = nil
            session = nil
            onImmersiveChanged(false)
            prepareSessionIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .dataRevisionChanged)) { notification in
            guard let change = notification.object as? DataRevisionChange,
                  change.domains.contains(.photo) else { return }
            #if DEBUG
            PerformanceDiagnostics.event("dataRevision.receive.ReviewTabView")
            #endif
            guard case .overview = mode else { return }
            PhotoStore.refreshIndexInBackground(in: context)
            buildNewSession(preservingExisting: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .localDataReset)) { _ in
            overviewLoadGeneration += 1
            sessionLoadGeneration += 1
            sessionLoader.cancel()
            sessionLoading = false
            cancelLoadingMore()
            mode = .overview
            openedGroupID = nil
            currentGroupIndex = nil
            session = nil
            groups.removeAll(keepingCapacity: false)
            previewImages.removeAll(keepingCapacity: false)
            onImmersiveChanged(false)
        }
        .onDisappear {
            sessionLoadGeneration += 1
            overviewLoadGeneration += 1
            sessionLoader.cancel()
            sessionLoading = false
            cancelLoadingMore()
            previewImages.removeAll()
        }
        .onChange(of: isActive) { _, active in
            guard active else { return }
            if case .group = mode, session == nil {
                returnToOverview()
            }
            loadPreviewImages()
        }
    }

    private var overview: some View {
        GeometryReader { safe in
            let topInset = max(safe.safeAreaInsets.top, 20)
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    overviewBackground
                    Color.black.opacity(0.20).ignoresSafeArea()

                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if menuPresented { withAnimation(.easeOut(duration: 0.16)) { menuPresented = false } }
                        }

                    ReviewGroupStack(groups: pendingGroups, images: previewImages,
                                     reduceMotion: reduceMotion,
                                     onTap: openGroup)
                        .frame(width: geo.size.width,
                               height: max(0, geo.size.height - 54),
                               alignment: .center)
                        .position(x: geo.size.width / 2,
                                  y: (geo.size.height - 54) / 2)

                    filterControl
                        .padding(.leading, 16)
                        .padding(.top, topInset + 16)
                }
            }
            .ignoresSafeArea()
        }
        .onAppear { onImmersiveChanged(false) }
    }

    @ViewBuilder private var overviewBackground: some View {
        let centerID = pendingGroups.first?.photoIDs.first
        if let centerID, let image = previewImages[centerID] {
            Image(uiImage: image).resizable().scaledToFill().scaleEffect(1.18)
                .blur(radius: 44, opaque: true).overlay(Color.black.opacity(0.58)).ignoresSafeArea()
        } else {
            Color(red: 0.06, green: 0.07, blue: 0.09).ignoresSafeArea()
        }
    }

    private var filterControl: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { menuPresented.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: menuPresented ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                    Text(mediaFilter.title).font(.system(size: 14, weight: .semibold))
                    Text(candidateCount.map { String($0) } ?? "—")
                        .font(.system(size: 12, weight: .bold, design: .rounded)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 13).frame(height: 40)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.13)))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("review-media-filter")
            .accessibilityValue(candidateCount.map { String($0) } ?? "loading")

            if menuPresented {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(ReviewMediaFilter.allCases, id: \.self) { filter in
                        Button { selectFilter(filter) } label: {
                            HStack {
                                Image(systemName: mediaFilter == filter ? "checkmark" : "").frame(width: 18)
                                Text(filter.title)
                                Spacer(minLength: 22)
                            }
                            .font(.system(size: 14, weight: .medium))
                            .padding(.horizontal, 12).frame(height: 39)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("review-filter-\(filter.rawValue)")
                    }
                }
                .padding(6).frame(width: 176)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.12)))
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
            }
        }
        .onTapGesture { }
    }

    private var needsNewSession: Bool {
        groups.isEmpty || groups.allSatisfy { $0.completed }
    }

    private func prepareSessionIfNeeded() {
        guard scenePhase != .background else { return }
        guard !sessionLoading, !loadingMore else { return }
        if groups.isEmpty { restoreSessionIfNeeded() }
        guard needsNewSession else { return }
        buildNewSession()
    }

    private func buildNewSession(preservingExisting: Bool = false, onReady: (() -> Void)? = nil) {
        guard let token = LocalImportCoordinator.shared.capture() else { return }
        sessionLoadGeneration += 1
        let generation = sessionLoadGeneration
        sessionLoading = true
        let container = context.container
        let filter = mediaFilter
        let revision = DataRevisionStore.snapshot().photo
        let preserving = preservingExisting && !groups.isEmpty
        let exclude = Set(groups.flatMap(\.photoIDs))
        let history = ReviewHistoryStore.history()
        let recentInterval = reviewRecentDedupEnabled ? ReviewHistoryStore.recentDedupInterval : nil
        let size = reviewGroupSize
        let now = Date().timeIntervalSince1970
        let requestedMode = mode
        let requestedGroupID = openedGroupID
        sessionLoader.submit(operation: {
            try? ReviewSessionLoader.load(container: container, filter: filter,
                history: history, excludeIDs: exclude, recentInterval: recentInterval,
                groupSize: size, now: now, planningGroups: !preserving)
        }, publish: { loaded in
            guard generation == sessionLoadGeneration else { return }
            sessionLoading = false
            guard LocalImportCoordinator.shared.isCurrent(token) else { return }
            guard revision == DataRevisionStore.snapshot().photo else {
                buildNewSession(preservingExisting: preservingExisting, onReady: onReady)
                return
            }
            guard let loaded else { return }
            candidateCount = loaded.candidateIDs.count
            if preserving {
                let allowed = Set(loaded.candidateIDs)
                let kept = groups.compactMap { group -> ReviewOverviewGroup? in
                    let visible = group.photoIDs.filter { allowed.contains($0) }
                    guard !visible.isEmpty else { return nil }
                    return ReviewOverviewGroup(title: group.title, photoIDs: visible,
                        previewID: group.previewID, completed: group.completed)
                }
                if !kept.isEmpty {
                    groups = kept
                    saveSession()
                    loadPreviewImages()
                    return
                }
                groups = []
                buildNewSession(onReady: onReady)
                return
            }
            if requestedMode == .overview, mode != requestedMode { return }
            withAnimation(.easeInOut(duration: 0.35)) { groups = loaded.groups }
            currentGroupIndex = nil
            saveSession()
            loadPreviewImages()
            fillSparesIfNeeded()
            if mode == requestedMode, openedGroupID == requestedGroupID { onReady?() }
        })
    }

    private func restoreSessionIfNeeded() {
        guard LocalImportCoordinator.shared.capture() != nil else { return }
        guard groups.isEmpty else { return }
        guard let data = UserDefaults.standard.data(forKey: Self.sessionKey),
              let saved = try? JSONDecoder().decode([ReviewOverviewGroup].self, from: data),
              !saved.isEmpty else { return }
        let existingIDs = Set(PhotoStore.records(ids: saved.flatMap(\.photoIDs), in: context)
            .map(\.localIdentifier))
        let validGroups: [ReviewOverviewGroup] = saved.compactMap { savedGroup in
            let existing = savedGroup.photoIDs.filter { existingIDs.contains($0) }
            guard !existing.isEmpty else { return nil }
            return ReviewOverviewGroup(title: savedGroup.title,
                                       photoIDs: existing,
                                       previewID: existing.first ?? "",
                                       completed: savedGroup.completed)
        }
        if !validGroups.isEmpty {
            sessionLoadGeneration += 1
            sessionLoader.cancel()
            sessionLoading = false
            groups = validGroups
            currentGroupIndex = UserDefaults.standard.object(forKey: Self.sessionIndexKey) as? Int
            loadPreviewImages()
            buildNewSession(preservingExisting: true)
        }
    }

    private func saveSession() {
        ReviewSessionPersistence.save(groups, currentIndex: currentGroupIndex)
    }

    private func openGroup(_ group: ReviewOverviewGroup) {
        guard case .overview = mode,
              openedGroupID == nil,
              !group.photoIDs.isEmpty else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        present(group)
    }

    private func present(_ group: ReviewOverviewGroup) {
        currentGroupIndex = groups.firstIndex(where: { $0.id == group.id })
        saveSession()
        let next = ExploreSession(level: RegionLevel.country, regionName: group.title,
                                  context: context, source: .globalReview)
        next.loadPhotos(ids: group.photoIDs, preservingOrder: true)
        session = next
        openedGroupID = group.id
        onImmersiveChanged(true)
        withAnimation(.easeOut(duration: reduceMotion ? 0.14 : 0.20)) { mode = .group(group.id) }
        fillSparesIfNeeded()
        preloadFirstSpare()
    }

    #if DEBUG
    private func orientationPairForTesting() -> ReviewOverviewGroup? {
        let records = PhotoStore.all(in: context)
        let portrait = records.first { record in
            guard let path = record.thumbnailPath,
                  let size = UIImage(contentsOfFile: path)?.size else { return false }
            return size.height > size.width
        }
        let landscape = records.first { record in
            guard let path = record.thumbnailPath,
                  let size = UIImage(contentsOfFile: path)?.size else { return false }
            return size.width > size.height
        }
        guard let portrait, let landscape else { return nil }
        return ReviewOverviewGroup(title: "Orientation Regression",
                                   photoIDs: [portrait.localIdentifier, landscape.localIdentifier],
                                   previewID: portrait.localIdentifier)
    }
    #endif

    private func advanceToNextGroup() {
        if let opened = openedGroupID, let idx = groups.firstIndex(where: { $0.id == opened }) {
            seenIDs.formUnion(groups[idx].photoIDs)
            groups.remove(at: idx)
        }
        visitCompleted = true
        saveSession()
        guard !openRandomSpare() else { return }
        openNextWhenLoaded = true
        fillSparesIfNeeded()
    }

    @discardableResult
    private func openRandomSpare() -> Bool {
        guard case .group = mode, !spares.isEmpty else { return false }
        let next = spares.removeFirst()
        groups.insert(next, at: 0)
        present(next)
        return true
    }

    private func fillSparesIfNeeded() {
        guard spares.count < Self.spareTarget, !loadingMore else { return }
        loadSpares()
    }

    private func loadSpares() {
        guard let token = LocalImportCoordinator.shared.capture() else { return }
        moreGeneration += 1
        let generation = moreGeneration
        loadingMore = true
        let container = context.container
        let filter = mediaFilter
        let exclude = Set(groups.flatMap(\.photoIDs)).union(spares.flatMap(\.photoIDs)).union(seenIDs)
        let history = ReviewHistoryStore.history()
        let recentInterval = reviewRecentDedupEnabled ? ReviewHistoryStore.recentDedupInterval : nil
        let size = reviewGroupSize
        let now = Date().timeIntervalSince1970
        moreLoader.submit(operation: {
            try? ReviewSessionLoader.load(container: container, filter: filter,
                history: history, excludeIDs: exclude, recentInterval: recentInterval,
                groupSize: size, now: now)
        }, publish: { loaded in
            guard generation == moreGeneration else { return }
            loadingMore = false
            guard LocalImportCoordinator.shared.isCurrent(token), let loaded else {
                finishWaitingForSpares()
                return
            }
            candidateCount = loaded.candidateIDs.count
            let known = Set(groups.map(\.id)).union(spares.map(\.id))
            let fresh = loaded.groups.filter { !known.contains($0.id) }
            spares.append(contentsOf: fresh.prefix(max(0, Self.spareTarget - spares.count)))
            loadPreviewImages()
            preloadFirstSpare()
            finishWaitingForSpares()
        })
    }

    private func finishWaitingForSpares() {
        if openNextWhenLoaded {
            openNextWhenLoaded = false
            if !openRandomSpare() { returnToOverview() }
            return
        }
        if let keepCenter = sideRefreshPending {
            sideRefreshPending = nil
            applySideRefresh(keepCenter: keepCenter)
        }
    }

    private func cancelLoadingMore() {
        moreGeneration += 1
        moreLoader.cancel()
        loadingMore = false
        openNextWhenLoaded = false
        sideRefreshPending = nil
        sideRefreshTask?.cancel()
        sideRefreshTask = nil
        spares.removeAll()
    }

    private func preloadFirstSpare() {
        guard let next = spares.first else { return }
        let nextIDs = Array(next.photoIDs.prefix(3))
        guard !nextIDs.isEmpty else { return }
        Task.detached(priority: .utility) {
            _ = PhotoThumbnailGenerator.metadata(localIDs: nextIDs)
            for photoID in nextIDs {
                _ = await PhotoThumbnailGenerator.image(localID: photoID)
            }
        }
    }

    private func returnToOverview() {
        openNextWhenLoaded = false
        let openedID = openedGroupID
        let refreshSides = visitCompleted
        visitCompleted = false
        var pending = groups.filter { !$0.completed }
        if let openedID, let index = pending.firstIndex(where: { $0.id == openedID }) {
            pending.insert(pending.remove(at: index), at: 0)
        }
        let keepCenter = openedID != nil && pending.first?.id == openedID
        groups = pending
        currentGroupIndex = nil
        saveSession()
        withAnimation(.easeOut(duration: reduceMotion ? 0.14 : 0.20)) { mode = .overview }
        openedGroupID = nil
        session = nil
        onImmersiveChanged(false)
        guard refreshSides else {
            prepareSessionIfNeeded()
            return
        }
        if groups.isEmpty, !spares.isEmpty {
            applySideRefresh(keepCenter: false)
            return
        }
        sideRefreshTask?.cancel()
        sideRefreshTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 120 : 340))
            guard !Task.isCancelled, case .overview = mode else { return }
            applySideRefresh(keepCenter: keepCenter)
        }
    }

    private func applySideRefresh(keepCenter: Bool) {
        guard case .overview = mode else { return }
        let keep = keepCenter ? Array(groups.prefix(1)) : []
        let needed = 3 - keep.count
        guard spares.count >= needed || !loadingMore else {
            sideRefreshPending = keepCenter
            return
        }
        guard !spares.isEmpty else {
            if groups.isEmpty { prepareSessionIfNeeded() } else { sideRefreshPending = keepCenter; fillSparesIfNeeded() }
            return
        }
        let fresh = Array(spares.prefix(needed))
        spares.removeFirst(fresh.count)
        let replaced = groups.dropFirst(keep.count)
        let filler = Array(replaced.prefix(max(0, needed - fresh.count)))
        let animation: Animation = reduceMotion
            ? .easeOut(duration: 0.18)
            : .spring(response: 0.5, dampingFraction: 0.86)
        withAnimation(animation) { groups = keep + fresh + filler }
        saveSession()
        loadPreviewImages()
        fillSparesIfNeeded()
    }

    private func selectFilter(_ filter: ReviewMediaFilter) {
        UISelectionFeedbackGenerator().selectionChanged()
        mediaFilter = filter
        menuPresented = false
        cancelLoadingMore()
        withAnimation(.easeOut(duration: reduceMotion ? 0.14 : 0.20)) { mode = .overview }
        openedGroupID = nil
        session = nil
        onImmersiveChanged(false)
        buildNewSession()
    }

    private func loadPreviewImages() {
        guard scenePhase == .active, isActive else { return }
        let shown = Array(pendingGroups.prefix(3)) + spares
        let records = PhotoStore.records(ids: shown.compactMap { $0.photoIDs.first }, in: context)
        overviewLoadGeneration += 1
        let generation = overviewLoadGeneration
        let recordsByID = Dictionary(records.map { ($0.localIdentifier, $0.thumbnailPath) },
                                     uniquingKeysWith: { first, _ in first })
        let missing: [(id: String, path: String?)] = shown.compactMap { group in
            guard let id = group.photoIDs.first, let path = recordsByID[id] else { return nil }
            return (id, path)
        }.filter { previewImages[$0.id] == nil }
        Task {
            await withTaskGroup(of: (String, UIImage?).self) { group in
                for item in missing {
                    group.addTask {
                        (item.id, await PhotoThumbnailGenerator.thumbnailImage(localID: item.id, path: item.path))
                    }
                }
                for await (id, image) in group {
                    guard generation == overviewLoadGeneration else { return }
                    previewImages[id] = image ?? Self.neutralPreviewImage()
                }
            }
        }
    }

    private static func neutralPreviewImage() -> UIImage {
        let size = OverviewMotion.cardSize
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            UIColor(white: 0.16, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    private func refreshOverviewWhenDataIsReady() async {
        await PhotoStore.prepareIndex(in: context)
        restoreSessionIfNeeded()
        prepareSessionIfNeeded()
        guard groups.isEmpty else { return }
        for _ in 0..<4 {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            restoreSessionIfNeeded()
            prepareSessionIfNeeded()
            if !groups.isEmpty { return }
        }
    }
}

private struct ReviewGroupStack: View {
    let groups: [ReviewOverviewGroup]
    let images: [String: UIImage]
    let reduceMotion: Bool
    let onTap: (ReviewOverviewGroup) -> Void

    var body: some View {
        ZStack {
            if groups.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled").font(.system(size: 34, weight: .light))
                    Text("没有符合条件的照片").font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(.secondary)
                .transition(.opacity)
            }
            ForEach(Array(groups.prefix(3).enumerated()), id: \.element.id) { index, group in
                let visualPosition: CGFloat = [0, 1, -1][index]
                let isFront = index == 0
                Button { onTap(group) } label: { card(group) }
                    .buttonStyle(OverviewCardPressStyle())
                    .frame(width: OverviewMotion.cardSize.width, height: OverviewMotion.cardSize.height)
                    .contentShape(RoundedRectangle(cornerRadius: OverviewMotion.radius, style: .continuous))
                    .transition(reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .offset(x: 28).combined(with: .opacity).combined(with: .scale(scale: 0.96)),
                                    removal: .offset(x: -28).combined(with: .opacity).combined(with: .scale(scale: 0.96))))
                    .scaleEffect(isFront ? 1 : OverviewMotion.sideScale)
                    .rotationEffect(.degrees(reduceMotion ? 0 : Double(visualPosition) * OverviewMotion.rotation))
                    .offset(x: visualPosition * OverviewMotion.sideOffset,
                            y: isFront ? -4 : 14)
                    .zIndex(isFront ? 3 : (visualPosition < 0 ? 1 : 2))
                    .accessibilityLabel("\(group.title)，\(group.photoIDs.count) 张照片\(group.completed ? "，已回顾" : "")")
            }
        }
    }

    private func card(_ group: ReviewOverviewGroup) -> some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let image = group.photoIDs.first.flatMap({ images[$0] }) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.08).overlay(ProgressView().tint(.white.opacity(0.7)))
                }
            }
            .frame(width: OverviewMotion.cardSize.width, height: OverviewMotion.cardSize.height)
            .clipped()
            if group.completed {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.green)
                    .padding(14)
            }
        }
        .background(Color(white: 0.94))
        .clipShape(RoundedRectangle(cornerRadius: OverviewMotion.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: OverviewMotion.radius).stroke(.white.opacity(0.72), lineWidth: 2))
        .shadow(color: .black.opacity(0.24), radius: 12, y: 7)
    }
}

private struct OverviewCardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

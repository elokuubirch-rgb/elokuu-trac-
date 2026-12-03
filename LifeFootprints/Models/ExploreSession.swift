import Foundation
import SwiftData

enum ReviewSource: Equatable {
    case globalReview
    case mapCluster(clusterID: String)
}

@MainActor
@Observable
final class ReviewLivePlaybackPreferences {
    static let shared = ReviewLivePlaybackPreferences()

    private enum Key {
        static let autoPlay = "reviewLiveAutoPlayEnabled"
        static let muted = "reviewLiveMuted"
    }

    @ObservationIgnored private let defaults: UserDefaults
    var autoPlayEnabled: Bool {
        didSet { defaults.set(autoPlayEnabled, forKey: Key.autoPlay) }
    }
    var muted: Bool {
        didSet { defaults.set(muted, forKey: Key.muted) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        autoPlayEnabled = defaults.bool(forKey: Key.autoPlay)
        muted = defaults.object(forKey: Key.muted) as? Bool ?? true
    }
}

@MainActor
@Observable
final class ExploreSession: Identifiable {
    let id = UUID()
    let source: ReviewSource

    let level: String
    private(set) var regionName: String
    private(set) var photos: [PhotoRecord] = []
    private(set) var index = 0
    private(set) var batchID = UUID()
    private(set) var pendingRemovalIDs: Set<String> = []
    let livePreferences: ReviewLivePlaybackPreferences
    var liveAutoPlayEnabled: Bool {
        get { livePreferences.autoPlayEnabled }
        set { livePreferences.autoPlayEnabled = newValue }
    }
    var liveMuted: Bool {
        get { livePreferences.muted }
        set { livePreferences.muted = newValue }
    }
    private(set) var sourcePhotoCount = 0
    private(set) var displayedPhotoIDs: Set<String> = []
    private(set) var allCandidatePhotoIDs: [String] = []
    private(set) var recent: [String] = []
    private(set) var isPlaceCollection = false
    private var preparedNextPhotos: [PhotoRecord]?
    private struct PlaceHistoryEntry {
        let name: String
        let photoIDs: [String]?
    }
    private var placeHistory: [PlaceHistoryEntry] = []
    private var placeHistoryIndex = -1
    private var pendingHistoryIndex: Int?

    enum NavigationDirection: Equatable {
        case next
        case previous
    }
    private(set) var navigationDirection: NavigationDirection = .next

    enum Phase: Equatable {
        case browsing
        case transitioning(String)
        case transitioningToNextBatch
        case review
        case done
    }
    private(set) var phase: Phase = .browsing

    private let context: ModelContext

    init(level: String, regionName: String, context: ModelContext,
         source: ReviewSource = .globalReview,
         livePreferences: ReviewLivePlaybackPreferences? = nil) {
        self.level = level
        self.regionName = regionName
        self.context = context
        self.source = source
        self.livePreferences = livePreferences ?? .shared
    }

    var currentPhoto: PhotoRecord? {
        guard !isTransitioningToNextBatch else { return nil }
        return photos.indices.contains(index) ? photos[index] : nil
    }

    var progressText: String {
        "\(progressIndex) / \(progressCount)"
    }

    var progressIndex: Int { isTransitioningToNextBatch || photos.isEmpty ? 0 : index + 1 }
    var progressCount: Int { isTransitioningToNextBatch ? 0 : photos.count }
    var isTransitioningToNextBatch: Bool {
        if case .transitioningToNextBatch = phase { return true }
        return false
    }

    var canGoToPreviousPlace: Bool { placeHistoryIndex > 0 }
    var canGoToPreviousPhoto: Bool { index > 0 || (isPlaceCollection && photos.count > 1) }
    var pendingRemovalCount: Int { pendingRemovalIDs.count }
    var pendingRemovalPhotos: [PhotoRecord] {
        photos.filter { pendingRemovalIDs.contains($0.localIdentifier) }
    }

    var completionPreviewPhotos: [PhotoRecord] {
        guard photos.count > 3 else { return photos }
        return [photos[0], photos[photos.count / 2], photos[photos.count - 1]]
    }

    var isLocationReview: Bool {
        if case .mapCluster = source { return true }
        return false
    }

    var hasUnseenPhotos: Bool { sourcePhotoCount > displayedPhotoIDs.count }

    var completionKind: ReviewCompletionKind {
        isLocationReview ? .location(hasUnseenPhotos: hasUnseenPhotos) : .global
    }

    private func clampedStart(_ startAt: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(startAt, 0), max(0, count - 4))
    }

    func loadPhotos(for name: String, startAt: Int = 0) {
        let sourcePhotos = PhotoStore.photos(level: level, regionName: name, in: context)
        photos = timeStratifiedSample(sourcePhotos)
        batchID = UUID()
        sourcePhotoCount = sourcePhotos.count
        allCandidatePhotoIDs = sourcePhotos.map(\.localIdentifier)
        displayedPhotoIDs.formUnion(photos.map(\.localIdentifier))
        regionName = name
        isPlaceCollection = false
        index = 0
        pendingRemovalIDs.removeAll()
        phase = .browsing
        recordHistory(PlaceHistoryEntry(name: name, photoIDs: nil))
        noteCurrentPhotoPresented()
        scheduleNextRoundPreparation()
        let count = photos.count
        let currentLevel = level
        let startIndex = index
        appLog.info("[Explore] 开始浏览「\(name)」\(count) 张照片（\(currentLevel)级，从第\(startIndex + 1)张）")
    }

    func loadPhotos(ids: [String], startAt: Int = 0, preservingOrder: Bool = false) {
        let sourcePhotos = PhotoStore.records(ids: ids, in: context)
        if preservingOrder {
            let byID = Dictionary(uniqueKeysWithValues: sourcePhotos.map { ($0.localIdentifier, $0) })
            photos = ids.compactMap { byID[$0] }
        } else {
            photos = timeStratifiedSample(sourcePhotos)
        }
        batchID = UUID()
        sourcePhotoCount = sourcePhotos.count
        allCandidatePhotoIDs = ids
        displayedPhotoIDs.formUnion(photos.map(\.localIdentifier))
        regionName = "此地"
        isPlaceCollection = true
        index = 0
        pendingRemovalIDs.removeAll()
        phase = .browsing
        recordHistory(PlaceHistoryEntry(name: regionName, photoIDs: ids))
        noteCurrentPhotoPresented()
        scheduleNextRoundPreparation()
        let count = photos.count
        let startIndex = index
        appLog.info("[Explore] 开始浏览地点聚合 \(count) 张照片（随机顺序，从第\(startIndex + 1)张）")
    }

    func reconcileAvailablePhotos() {
        let oldPhotos = photos
        guard !oldPhotos.isEmpty else { return }
        let available = Set(PhotoStore.records(ids: oldPhotos.map(\.localIdentifier), in: context)
            .map(\.localIdentifier))
        guard available.count != oldPhotos.count else { return }
        let oldIndex = min(index, oldPhotos.count - 1)
        let oldID = oldPhotos[oldIndex].localIdentifier
        let removedBefore = oldPhotos.prefix(oldIndex).filter { !available.contains($0.localIdentifier) }.count
        photos = oldPhotos.filter { available.contains($0.localIdentifier) }
        index = photos.isEmpty ? 0 : min(oldIndex - removedBefore, photos.count - 1)
        allCandidatePhotoIDs.removeAll { !available.contains($0) }
        displayedPhotoIDs.formIntersection(available)
        pendingRemovalIDs.formIntersection(available)
        sourcePhotoCount = allCandidatePhotoIDs.count
        batchID = UUID()
        if photos.isEmpty {
            phase = .done
        } else if photos[index].localIdentifier != oldID {
            noteCurrentPhotoPresented()
        }
    }

    func availablePhotoIDs(from ids: [String]) -> [String] {
        let available = Set(PhotoStore.records(ids: ids, in: context).map(\.localIdentifier))
        return ids.filter { available.contains($0) }
    }

    func reshuffle() {
        guard photos.count > 1 else { return }
        photos.shuffle()
        batchID = UUID()
        index = 0
        phase = .browsing
        noteCurrentPhotoPresented()
        let count = photos.count
        appLog.info("[Explore] 重新洗牌：\(count) 张照片")
    }

    func advance() {
        guard !photos.isEmpty else { return }
        if index + 1 < photos.count {
            index += 1
            noteCurrentPhotoPresented()
        } else {
            phase = .review
        }
    }

    func retreat() {
        guard !photos.isEmpty else { return }
        if index > 0 {
            index -= 1
            noteCurrentPhotoPresented()
        }
    }

    func togglePendingRemovalForCurrentPhoto() {
        guard let photo = currentPhoto else { return }
        togglePendingRemoval(id: photo.localIdentifier)
    }

    func togglePendingRemoval(id: String) {
        if pendingRemovalIDs.contains(id) { pendingRemovalIDs.remove(id) }
        else { pendingRemovalIDs.insert(id) }
    }

    func noteCurrentPhotoPresented() {
        guard let photo = currentPhoto else { return }
        ReviewHistoryStore.recordReviewed(photoIDs: [photo.localIdentifier], at: Date())
    }

    func cancelPendingRemovals() {
        pendingRemovalIDs.removeAll()
        phase = .browsing
    }

    func reviewAgain() {
        index = 0
        phase = .browsing
        noteCurrentPhotoPresented()
    }

    func startNextRound() {
        guard phase == .review else { return }
        pendingRemovalIDs.removeAll()
        replaceWithNextRound()
    }

    func abandonDeletionAndStartNextRound() {
        guard phase == .review else { return }
        pendingRemovalIDs.removeAll()
        replaceWithNextRound()
    }

    @discardableResult
    func beginConfirmedDeletionTransition() -> Set<String> {
        guard phase == .review, !pendingRemovalIDs.isEmpty else { return [] }
        phase = .transitioningToNextBatch
        return pendingRemovalIDs
    }

    func restoreDeletionReviewAfterFailure() {
        guard isTransitioningToNextBatch else { return }
        phase = .review
    }

    enum ConfirmedDeletionAdvance: Equatable {
        case mapBatchReady
        case mapClusterExhausted
        case globalReviewNeedsNextGroup
    }

    @discardableResult
    func completeConfirmedDeletionTransition() -> ConfirmedDeletionAdvance {
        guard isTransitioningToNextBatch else {
            return isLocationReview ? .mapClusterExhausted : .globalReviewNeedsNextGroup
        }
        pendingRemovalIDs.removeAll()
        preparedNextPhotos = nil

        guard isLocationReview else {
            photos = []
            batchID = UUID()
            index = 0
            return .globalReviewNeedsNextGroup
        }

        let completeSource = completeSourcePhotos()
        sourcePhotoCount = completeSource.count
        let unseen = completeSource.filter { !displayedPhotoIDs.contains($0.localIdentifier) }
        let next = timeStratifiedSample(unseen)
        photos = next
        batchID = UUID()
        index = 0
        guard !next.isEmpty else {
            return .mapClusterExhausted
        }
        displayedPhotoIDs.formUnion(next.map(\.localIdentifier))
        phase = .browsing
        noteCurrentPhotoPresented()
        scheduleNextRoundPreparation()
        return .mapBatchReady
    }

    private func replaceWithNextRound() {
        if let prepared = preparedNextPhotos, !prepared.isEmpty {
            preparedNextPhotos = nil
            photos = prepared
            batchID = UUID()
            displayedPhotoIDs.formUnion(prepared.map(\.localIdentifier))
            index = 0
            phase = .browsing
            noteCurrentPhotoPresented()
            scheduleNextRoundPreparation()
            return
        }

        let completeSource = completeSourcePhotos()
        guard !completeSource.isEmpty else { return }
        var candidates = completeSource.filter {
            !displayedPhotoIDs.contains($0.localIdentifier)
        }
        if candidates.isEmpty {
            displayedPhotoIDs.removeAll()
            candidates = completeSource
        }
        photos = timeStratifiedSample(candidates)
        batchID = UUID()
        displayedPhotoIDs.formUnion(photos.map(\.localIdentifier))
        index = 0
        phase = .browsing
        noteCurrentPhotoPresented()
        scheduleNextRoundPreparation()
        appLog.info("[Explore] 再来一组：留在「\(self.regionName)」重新抽取 \(self.photos.count) 张")
    }

    private func scheduleNextRoundPreparation() {
        preparedNextPhotos = nil
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.phase == .browsing else { return }
            let completeSource = self.completeSourcePhotos()
            let unseen = completeSource.filter { !self.displayedPhotoIDs.contains($0.localIdentifier) }
            guard !unseen.isEmpty else { return }
            let next = self.timeStratifiedSample(unseen)
            self.preparedNextPhotos = next
            let warmIDs = Array(next.prefix(3).map(\.localIdentifier))
            Task.detached(priority: .utility) {
                for id in warmIDs { _ = await PhotoThumbnailGenerator.image(localID: id) }
            }
        }
    }

#if DEBUG
    func showReviewForTesting() {
        pendingRemovalIDs.removeAll()
        phase = .review
    }

    func showDeletionReviewForTesting(count: Int) {
        pendingRemovalIDs = Set(photos.prefix(max(1, count)).map(\.localIdentifier))
        index = max(0, photos.count - 1)
        phase = .review
    }
#endif

    func photosOnCurrentLocalDay() -> [PhotoRecord] {
        guard let currentPhoto else { return [] }
        let calendar = Calendar.autoupdatingCurrent
        return PhotoStore.all(in: context)
            .filter { calendar.isDate($0.timestamp, inSameDayAs: currentPhoto.timestamp) }
            .sorted { $0.timestamp < $1.timestamp }
    }

    func photosAroundCurrentDay(dayRadius: Int) -> [PhotoRecord] {
        guard let currentPhoto else { return [] }
        let calendar = Calendar.autoupdatingCurrent
        let day = calendar.startOfDay(for: currentPhoto.timestamp)
        guard let lower = calendar.date(byAdding: .day, value: -dayRadius, to: day),
              let upperStart = calendar.date(byAdding: .day, value: dayRadius + 1, to: day) else { return [] }
        let descriptor = FetchDescriptor<PhotoRecord>(
            predicate: #Predicate { $0.timestamp >= lower && $0.timestamp < upperStart },
            sortBy: [SortDescriptor(\.timestamp)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    func requestNextPlace() {
        guard phase == .browsing else { return }
        if placeHistory.indices.contains(placeHistoryIndex + 1) {
            pendingHistoryIndex = placeHistoryIndex + 1
            navigationDirection = .next
            phase = .transitioning(placeHistory[placeHistoryIndex + 1].name)
            return
        }
        let current = regionName
        let exclusions = recent + Array(placeHistory.map(\.name).suffix(4))
        guard let next = PhotoStore.randomRegion(level: level, excluding: current,
                                                   recent: Array(exclusions), in: context) else {
            phase = .review
            return
        }
        pendingHistoryIndex = nil
        navigationDirection = .next
        phase = .transitioning(next)
    }

    func requestPreviousPlace() {
        guard phase == .browsing, placeHistory.indices.contains(placeHistoryIndex - 1) else { return }
        pendingHistoryIndex = placeHistoryIndex - 1
        navigationDirection = .previous
        phase = .transitioning(placeHistory[placeHistoryIndex - 1].name)
    }

    func completePlaceTransition(to name: String) {
        if let target = pendingHistoryIndex, placeHistory.indices.contains(target) {
            placeHistoryIndex = target
            loadHistoryEntry(placeHistory[target])
        } else {
            let entry = PlaceHistoryEntry(name: name, photoIDs: nil)
            if placeHistoryIndex + 1 < placeHistory.count {
                placeHistory.removeSubrange((placeHistoryIndex + 1)..<placeHistory.count)
            }
            placeHistory.append(entry)
            placeHistoryIndex = placeHistory.count - 1
            loadHistoryEntry(entry)
        }
        pendingHistoryIndex = nil
    }

    private func recordHistory(_ entry: PlaceHistoryEntry) {
        if placeHistory.indices.contains(placeHistoryIndex),
           placeHistory[placeHistoryIndex].name == entry.name { return }
        if placeHistoryIndex + 1 < placeHistory.count {
            placeHistory.removeSubrange((placeHistoryIndex + 1)..<placeHistory.count)
        }
        placeHistory.append(entry)
        placeHistoryIndex = placeHistory.count - 1
    }

    private func loadHistoryEntry(_ entry: PlaceHistoryEntry) {
        if let ids = entry.photoIDs {
            photos = timeStratifiedSample(PhotoStore.records(ids: ids, in: context))
            allCandidatePhotoIDs = ids
            isPlaceCollection = true
        } else {
            let sourcePhotos = PhotoStore.photos(level: level, regionName: entry.name, in: context)
            photos = timeStratifiedSample(sourcePhotos)
            allCandidatePhotoIDs = sourcePhotos.map(\.localIdentifier)
            isPlaceCollection = false
        }
        batchID = UUID()
        regionName = entry.name
        index = 0
        pendingRemovalIDs.removeAll()
        phase = .browsing
        noteCurrentPhotoPresented()
    }

    private func timeStratifiedSample(_ source: [PhotoRecord], limit: Int = 20) -> [PhotoRecord] {
        #if DEBUG
        if let mode = TestHooks.photoLayoutMode {
            let wantedRemainder = mode == "portrait" ? 1 : 0
            return Array(source.sorted { lhs, rhs in
                func rank(_ photo: PhotoRecord) -> Int {
                    let number = Int(photo.localIdentifier.split(separator: "-").last ?? "-1") ?? -1
                    return number >= 0 && number % 3 == wantedRemainder ? 0 : 1
                }
                return rank(lhs) < rank(rhs)
            }.prefix(limit))
        }
        #endif
        guard source.count > limit else { return spreadAdjacentDays(source.shuffled()) }
        let calendar = Calendar.autoupdatingCurrent
        var buckets = Dictionary(grouping: source) { photo in
            let c = calendar.dateComponents([.year, .month], from: photo.timestamp)
            return (c.year ?? 0) * 100 + (c.month ?? 0)
        }.mapValues { $0.shuffled() }
        var keys = Array(buckets.keys).shuffled()
        var result: [PhotoRecord] = []
        while result.count < limit, !keys.isEmpty {
            keys.shuffle()
            for key in keys where result.count < limit {
                if let photo = buckets[key]?.popLast() { result.append(photo) }
            }
            keys.removeAll { buckets[$0]?.isEmpty != false }
        }
        return spreadAdjacentDays(result.shuffled())
    }

    private func spreadAdjacentDays(_ source: [PhotoRecord]) -> [PhotoRecord] {
        var remaining = source
        var result: [PhotoRecord] = []
        let calendar = Calendar.autoupdatingCurrent
        while !remaining.isEmpty {
            let candidate = remaining.firstIndex { photo in
                guard let last = result.last else { return true }
                return !calendar.isDate(photo.timestamp, inSameDayAs: last.timestamp)
            } ?? 0
            result.append(remaining.remove(at: candidate))
        }
        return result
    }

    private func completeSourcePhotos() -> [PhotoRecord] {
        PhotoStore.records(ids: allCandidatePhotoIDs, in: context)
    }

    private func finishCurrentRegion() {
        recent.append(regionName)
        if recent.count > 4 {
            recent.removeFirst()
        }
        let currentLevel = level
        let currentRegion = regionName
        requestNextPlace()
        if case .transitioning(let next) = phase {
            appLog.info("[Explore] 「\(currentRegion)」浏览完成 → 前往「\(next)」")
        } else {
            appLog.info("[Explore] 当前级别（\(currentLevel)）暂无更多照片 → 退出探索")
        }
    }
}

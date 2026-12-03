import SwiftUI
import UIKit
import Photos
import PhotosUI
import CoreLocation
import SwiftData

enum PhotoDisplayMode {
    case fit
    case fill
}

private struct PhotoReviewLayoutMetrics {
    let screenSize: CGSize
    let safeTop: CGFloat
    let safeBottom: CGFloat
    let safeLeading: CGFloat
    let safeTrailing: CGFloat

    private let horizontalInset: CGFloat = 16
    private let controlSize: CGFloat = 44
    private let liveBadgeHeight: CGFloat = 34
    private let locationHeight: CGFloat = 54

    var topControlY: CGFloat { safeTop + (isLandscape ? 4 : 8) }
    var liveBadgeY: CGFloat { topControlY + controlSize + 12 }
    var locationBottomY: CGFloat { screenSize.height - safeBottom - (isLandscape ? 8 : 12) }
    var locationTopY: CGFloat { locationBottomY - locationHeight }
    var chromeWidth: CGFloat {
        max(0, screenSize.width - safeLeading - safeTrailing - horizontalInset * 2)
    }
    var mediaRect: CGRect {
        let top = liveBadgeY + liveBadgeHeight + (isLandscape ? 10 : 16)
        let bottom = locationTopY - (isLandscape ? 14 : 24)
        return CGRect(
            x: safeLeading + horizontalInset,
            y: top,
            width: chromeWidth,
            height: max(1, bottom - top)
        )
    }

    private var isLandscape: Bool { screenSize.width > screenSize.height }
}

struct PhotoExploreView: View {
    private static var activeKeyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
    }

    @Bindable var session: ExploreSession
    let theme: AppTheme
    var isActive = true
    var showsDismissButton = true
    var displayMode: PhotoDisplayMode = .fit
    var onShowLocation: ((PhotoRecord) -> Void)?
    var onFinishLocationReview: (() -> Void)?
    var onExitReview: (() -> Void)?
    var onDismissRequested: (() -> Void)?
    var onNextGroup: (() -> Void)?
    var onConfirmedDeletion: (() -> Void)?

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var asyncImages: [String: UIImage] = [:]
    @State private var backgroundImages: [String: UIImage] = [:]
    @State private var lastAmbientImage: UIImage?
    #if DEBUG
    private static var lastPhotoFrameLog = ""
    #endif
    @State private var highResolutionIDs: Set<String> = []
    @State private var assetMetadata: [String: PhotoAssetMetadata] = [:]
    @State private var zoomScale: CGFloat = 1
    @State private var dailyPhotos: [PhotoRecord] = []
    @State private var showDailyPhotos = false
    @State private var aroundDayTransitionProgress: CGFloat = 0
    @State private var precisePlaces: [String: String] = [:]
    @State private var preparedLivePhotos: [String: PHLivePhoto] = [:]
    @State private var deletionInProgress = false
    @State private var deletionErrorMessage: String?
    @Namespace private var aroundDayNamespace

    private let screenBG = Color(red: 0x10 / 255, green: 0x11 / 255, blue: 0x14 / 255)
    private let cardBG = Color(red: 0x1C / 255, green: 0x1D / 255, blue: 0x20 / 255)
    private let textSecondary = Color(red: 0x9C / 255, green: 0xA3 / 255, blue: 0xAF / 255)
    private let accent = Color(red: 0xFF / 255, green: 0x7A / 255, blue: 0x45 / 255)

    var body: some View {
        GeometryReader { geo in
            ZStack {
            ambientPhotoBackground()
                .id(session.batchID)
                .frame(width: geo.size.width, height: geo.size.height)
                .ignoresSafeArea()
                .reviewFrameProbe("BACKGROUND")
                .scaleEffect(isCompletion ? 1.04 : 1)
                .animation(.spring(response: 0.5, dampingFraction: 0.92), value: isCompletion)

            if isCompletion {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(1)
            }

            Group {
                let physicalBounds = UIScreen.main.bounds.size
                let screenSize = CGSize(
                    width: geo.size.width,
                    height: min(geo.size.height, physicalBounds.height)
                )
                let isLandscape = screenSize.width > screenSize.height

                let resolvedSafeTop: CGFloat = {
                    if geo.safeAreaInsets.top > 0 { return geo.safeAreaInsets.top }
                    let top = Self.activeKeyWindow?.safeAreaInsets.top ?? 0
                    return top > 0 ? top : (isLandscape ? 0 : 54)
                }()

                let resolvedSafeBottom: CGFloat = {
                    if geo.safeAreaInsets.bottom > 0 { return geo.safeAreaInsets.bottom }
                    let bot = Self.activeKeyWindow?.safeAreaInsets.bottom ?? 0
                    return bot > 0 ? bot : (isLandscape ? 21 : 34)
                }()

                let resolvedSafeLeading: CGFloat = {
                    if geo.safeAreaInsets.leading > 0 { return geo.safeAreaInsets.leading }
                    return Self.activeKeyWindow?.safeAreaInsets.left ?? 0
                }()

                let resolvedSafeTrailing: CGFloat = {
                    if geo.safeAreaInsets.trailing > 0 { return geo.safeAreaInsets.trailing }
                    return Self.activeKeyWindow?.safeAreaInsets.right ?? 0
                }()

                let metrics = PhotoReviewLayoutMetrics(
                    screenSize: screenSize,
                    safeTop: resolvedSafeTop,
                    safeBottom: resolvedSafeBottom,
                    safeLeading: resolvedSafeLeading,
                    safeTrailing: resolvedSafeTrailing
                )
                let viewportSize = metrics.mediaRect.size

                ZStack {
                    if !session.isTransitioningToNextBatch {
                        PhotoSwipeCardStack(
                            session: session,
                            isActive: isActive,
                            stage: viewportSize,
                            displayMode: displayMode,
                            asyncImages: asyncImages,
                            assetMetadata: assetMetadata,
                            highResolutionIDs: highResolutionIDs,
                            preparedLivePhotos: preparedLivePhotos,
                            aroundDayNamespace: aroundDayNamespace,
                            showDailyPhotos: showDailyPhotos,
                            aroundDayTransitionProgress: aroundDayTransitionProgress,
                            zoomScale: $zoomScale,
                            dailyPhotos: $dailyPhotos,
                            onTapCard: { },
                            onUserInteractionBegan: { },
                            onRequestThumbnail: { photo in
                                requestPhotoThumbnail(for: photo)
                            },
                            onPrepareLivePhoto: { photo, size in
                                Task {
                                    await prepareAdjacentLivePhotos(
                                        around: session.index, targetSize: size)
                                }
                            }
                        )
                        .id(session.batchID)
                        .frame(width: viewportSize.width, height: viewportSize.height)
                        .reviewFrameProbe("MEDIA")
                        .offset(y: metrics.mediaRect.midY - screenSize.height / 2)
                        .zIndex(0)
                    }
                }
                .frame(width: screenSize.width, height: screenSize.height)
                .reviewFrameProbe("FOREGROUND")
                .overlay(alignment: .top) {
                    if !session.isTransitioningToNextBatch {
                        header(in: metrics.chromeWidth, screenWidth: screenSize.width)
                            .frame(width: metrics.chromeWidth, height: 44)
                            .reviewFrameProbe("HEADER")
                            .padding(.top, metrics.topControlY)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if !session.isTransitioningToNextBatch, currentPhotoIsLive {
                        liveBadge
                            .padding(.leading, resolvedSafeLeading + 16)
                            .padding(.top, metrics.liveBadgeY)
                            .transition(.opacity)
                    }
                }
                .overlay(alignment: .bottom) {
                    if !session.isTransitioningToNextBatch {
                        infoBlock
                            .reviewFrameProbe("LOCATION")
                            .padding(.bottom, max(0, screenSize.height - metrics.locationBottomY))
                    }
                }
                .clipped()
#if DEBUG
                .task(id: frameDiagnosticID(viewportSize: viewportSize,
                                            safeTop: resolvedSafeTop,
                                            safeBottom: resolvedSafeBottom,
                                            safeLeading: resolvedSafeLeading,
                                            safeTrailing: resolvedSafeTrailing,
                                            mediaRect: metrics.mediaRect)) {
                    logReviewFrames(viewportSize: viewportSize,
                                    mediaRect: metrics.mediaRect,
                                    safeTop: resolvedSafeTop,
                                    safeBottom: resolvedSafeBottom,
                                    safeLeading: resolvedSafeLeading,
                                    safeTrailing: resolvedSafeTrailing,
                                    headerWidth: metrics.chromeWidth,
                                    headerOffset: metrics.topControlY,
                                    locationBottomY: metrics.locationBottomY)
                }
#endif
            }

            if aroundDayTransitionProgress > 0.01 || showDailyPhotos {
                DailyPhotoView(
                    photos: dailyPhotos,
                    theme: theme,
                    pendingIDs: session.pendingRemovalIDs,
                    transitionProgress: showDailyPhotos ? 1 : aroundDayTransitionProgress,
                    currentPhotoID: session.currentPhoto?.localIdentifier,
                    transitionNamespace: aroundDayNamespace,
                    onTogglePending: { session.togglePendingRemoval(id: $0) },
                    onDismiss: closeAroundDay
                )
                .opacity(showDailyPhotos ? 1 : aroundDayTransitionProgress)
                .scaleEffect(0.96 + (showDailyPhotos ? 1 : aroundDayTransitionProgress) * 0.04)
                .zIndex(20)
                .allowsHitTesting(showDailyPhotos)
            }

            if case .done = session.phase {
                doneOverlay
                    .zIndex(10)
            }
            if session.phase == .review || session.isTransitioningToNextBatch {
                reviewOverlay
                    .zIndex(10)
                    .allowsHitTesting(!session.isTransitioningToNextBatch)
            }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .reviewFrameProbe("ROOT")
        }
        .coordinateSpace(name: "reviewRoot")
        .frame(height: UIScreen.main.bounds.height)
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onChange(of: session.index) { oldIndex, newIndex in
            prefetch(from: newIndex)
            trimImageCaches(around: newIndex)
            loadPrecisePlaceForCurrentPhoto()
            ProgressTraceLogger.log(
                event: "currentIndexChanged(\(oldIndex)→\(newIndex))",
                index: newIndex,
                totalCount: session.photos.count,
                photo: session.currentPhoto,
                meta: session.currentPhoto.flatMap { assetMetadata[$0.localIdentifier] }
            )
        }
        .onChange(of: session.photos.count) { oldCount, newCount in
            ProgressTraceLogger.log(
                event: "photosCountChanged(\(oldCount)→\(newCount))",
                index: session.index,
                totalCount: newCount,
                photo: session.currentPhoto,
                meta: session.currentPhoto.flatMap { assetMetadata[$0.localIdentifier] }
            )
        }
        .onChange(of: session.currentPhoto?.localIdentifier) { oldID, newID in
            ProgressTraceLogger.log(
                event: "currentPhotoChanged(\(oldID ?? "nil")→\(newID ?? "nil"))",
                index: session.index,
                totalCount: session.photos.count,
                photo: session.currentPhoto,
                meta: session.currentPhoto.flatMap { assetMetadata[$0.localIdentifier] }
            )
        }
        .onChange(of: session.regionName) { _, _ in
            prefetch(from: session.index)
            trimImageCaches(around: session.index)
            loadPrecisePlaceForCurrentPhoto()
        }
        .onChange(of: session.id) { _, _ in
            resetTransientStateForBatchTransition()
            prefetch(from: session.index)
            trimImageCaches(around: session.index)
            loadPrecisePlaceForCurrentPhoto()
        }
        .onChange(of: session.phase) { _, phase in
            if case .transitioningToNextBatch = phase {
                resetTransientStateForBatchTransition()
            } else if case .browsing = phase {
                prefetch(from: session.index)
                trimImageCaches(around: session.index)
                loadPrecisePlaceForCurrentPhoto()
            }
        }
        .onAppear {
            prefetch(from: session.index)
            loadPrecisePlaceForCurrentPhoto()
#if DEBUG
            if let count = TestHooks.consumeReviewDeletionCount() {
                session.showDeletionReviewForTesting(count: count)
            } else if TestHooks.reviewTest {
                session.showReviewForTesting()
            }
#endif
        }
        .alert("无法删除照片", isPresented: Binding(
            get: { deletionErrorMessage != nil },
            set: { if !$0 { deletionErrorMessage = nil } }
        )) {
            Button("好", role: .cancel) { deletionErrorMessage = nil }
        } message: {
            Text(deletionErrorMessage ?? "请稍后重试。")
        }
    }

    private var isCompletion: Bool {
        if case .review = session.phase { return true }
        return false
    }

#if DEBUG
    private func frameDiagnosticID(viewportSize: CGSize,
                                   safeTop: CGFloat,
                                   safeBottom: CGFloat,
                                   safeLeading: CGFloat,
                                   safeTrailing: CGFloat,
                                   mediaRect: CGRect) -> String {
        let id = session.currentPhoto?.localIdentifier ?? "none"
        let aspect = currentPhotoAspect
        return "\(viewportSize.width)x\(viewportSize.height)|\(safeTop),\(safeBottom),\(safeLeading),\(safeTrailing)|\(mediaRect)|\(id)|\(aspect)|\(displayMode)"
    }

    private var currentPhotoAspect: CGFloat {
        guard let photo = session.currentPhoto else { return 0.75 }
        if let image = asyncImages[photo.localIdentifier], image.size.height > 0 {
            return image.size.width / image.size.height
        }
        if let meta = assetMetadata[photo.localIdentifier], meta.aspectRatio > 0 {
            return meta.aspectRatio
        }
        return 0.75
    }

    private func logReviewFrames(viewportSize: CGSize,
                                 mediaRect: CGRect,
                                 safeTop: CGFloat,
                                 safeBottom: CGFloat,
                                 safeLeading: CGFloat,
                                 safeTrailing: CGFloat,
                                 headerWidth: CGFloat,
                                 headerOffset: CGFloat,
                                 locationBottomY: CGFloat) {
        let screenFrame = CGRect(origin: .zero, size: UIScreen.main.bounds.size)
        let imageSize = displayMode == .fill
            ? viewportSize
            : Self.fittedImageSize(aspect: currentPhotoAspect, within: viewportSize)
        let imageFrame = CGRect(
            x: mediaRect.minX + (viewportSize.width - imageSize.width) / 2,
            y: mediaRect.minY + (viewportSize.height - imageSize.height) / 2,
            width: imageSize.width,
            height: imageSize.height
        )
        let headerFrame = CGRect(
            x: (viewportSize.width - headerWidth) / 2,
            y: headerOffset,
            width: headerWidth,
            height: 44
        )
        let metadataGuideY = locationBottomY
        let photoID = session.currentPhoto?.localIdentifier ?? "none"
        let mediaType = session.currentPhoto.flatMap { assetMetadata[$0.localIdentifier] }?.isLivePhoto == true
            ? "LivePhoto" : "Photo"
        let message = "[REVIEW FRAME] photo=\(photoID) mediaType=\(mediaType) "
            + "screenBounds=\(screenFrame) safeAreaInsets=(top:\(safeTop),left:\(safeLeading),bottom:\(safeBottom),right:\(safeTrailing)) "
            + "mediaViewport.frame=\(mediaRect) currentCard.frame=\(mediaRect) image.frame=\(imageFrame) "
            + "fixedChrome.frame=\(screenFrame) header.frame=\(headerFrame) bottomMetadata.bottomGuideY=\(metadataGuideY)"
        guard Self.lastPhotoFrameLog != message else { return }
        Self.lastPhotoFrameLog = message
        MapDebugLog.log(message)
        print(message)
    }

    private static func fittedImageSize(aspect: CGFloat, within box: CGSize) -> CGSize {
        guard aspect > 0, box.width > 0, box.height > 0 else { return box }
        let boxAspect = box.width / box.height
        if aspect > boxAspect {
            return CGSize(width: box.width, height: box.width / aspect)
        }
        return CGSize(width: box.height * aspect, height: box.height)
    }
#endif

    @ViewBuilder
    private func ambientPhotoBackground() -> some View {
        ZStack {
            screenBG.ignoresSafeArea()
            if let image = currentAmbientImage {
                ambientLayer(image)
                    .id(session.currentPhoto?.localIdentifier ?? "ambient-fallback")
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.20), value: session.currentPhoto?.localIdentifier)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var currentAmbientImage: UIImage? {
        guard !session.isTransitioningToNextBatch else { return nil }
        let image = session.currentPhoto.flatMap { backgroundImage(for: $0) }
        return image ?? lastAmbientImage
    }

    private func ambientLayer(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .scaleEffect(1.14)
            .blur(radius: 38, opaque: true)
            .saturation(0.82)
            .contrast(0.92)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay(Color.white.opacity(0.14))
            .overlay(Color.black.opacity(0.08))
            .ignoresSafeArea()
    }

    private func backgroundImage(for photo: PhotoRecord) -> UIImage? {
        backgroundImages[photo.localIdentifier]
            ?? asyncImages[photo.localIdentifier]
            ?? photo.thumbnailPath.flatMap(UIImage.init(contentsOfFile:))
    }

    private func prefetch(from index: Int) {
        guard !session.photos.isEmpty else { return }
        let lower = max(0, index - 1)
        let upper = min(session.photos.count, index + 2)
        let neighbors = session.photos[lower..<upper].map {
            (id: $0.localIdentifier, path: $0.thumbnailPath)
        }
        let missingImages = neighbors.filter { asyncImages[$0.id] == nil }
        Task.detached(priority: .userInitiated) {
            let metadata = PhotoThumbnailGenerator.metadata(localIDs: neighbors.map(\.id))
            await MainActor.run { assetMetadata.merge(metadata) { _, new in new } }
            for item in missingImages {
                if let path = item.path, let image = UIImage(contentsOfFile: path) {
                    let ambient = image.preparingThumbnail(
                        of: CGSize(width: 96, height: 96)
                    ) ?? image
                    await MainActor.run {
                        asyncImages[item.id] = image
                        backgroundImages[item.id] = ambient
                        if item.id == session.currentPhoto?.localIdentifier {
                            lastAmbientImage = ambient
                        }
                    }
                }
            }
            await withTaskGroup(of: (String, UIImage?).self) { group in
                for item in missingImages {
                    group.addTask {
                        (item.id, await PhotoThumbnailGenerator.previewImage(localID: item.id))
                    }
                }
                for await (id, image) in group {
                    if let image {
                        let ambient = image.preparingThumbnail(
                            of: CGSize(width: 96, height: 96)
                        ) ?? image
                        await MainActor.run {
                            asyncImages[id] = image
                            highResolutionIDs.insert(id)
                            backgroundImages[id] = ambient
                            if id == session.currentPhoto?.localIdentifier,
                               let bg = backgroundImages[id] {
                                lastAmbientImage = bg
                            }
                            ProgressTraceLogger.log(
                                event: "imageLoaded",
                                index: session.index,
                                totalCount: session.photos.count,
                                photo: session.photos.first(where: { $0.localIdentifier == id }),
                                meta: assetMetadata[id]
                            )
                        }
                    }
                }
            }
        }
    }

    private func requestPhotoThumbnail(for photo: PhotoRecord) {
        if assetMetadata[photo.localIdentifier] == nil {
            assetMetadata.merge(PhotoThumbnailGenerator.metadata(localIDs: [photo.localIdentifier])) { _, new in new }
        }
        guard asyncImages[photo.localIdentifier] == nil else { return }
        let localID = photo.localIdentifier
        if let path = photo.thumbnailPath,
           FileManager.default.fileExists(atPath: path) { return }
        Task {
            if let image = await PhotoThumbnailGenerator.previewImage(localID: localID) {
                await MainActor.run {
                    asyncImages[localID] = image
                    highResolutionIDs.insert(localID)
                    if localID == session.currentPhoto?.localIdentifier {
                        lastAmbientImage = image
                    }
                    ProgressTraceLogger.log(
                        event: "imageLoaded",
                        index: session.index,
                        totalCount: session.photos.count,
                        photo: photo,
                        meta: assetMetadata[localID]
                    )
                }
                return
            }
            let candidates = session.photos.map(\.localIdentifier)
                .filter { $0 != localID }.shuffled().prefix(3)
            for id in candidates {
                if let image = await PhotoThumbnailGenerator.image(localID: id) {
                    asyncImages[localID] = image
                    break
                }
            }
        }
    }

    private func trimImageCaches(around index: Int) {
        guard !session.photos.isEmpty else { return }
        let clamped = min(max(index, 0), session.photos.count - 1)
        let keepRange = max(0, clamped - 2)...min(session.photos.count - 1, clamped + 2)
        let keep = Set(session.photos[keepRange].map(\.localIdentifier))
        let threshold = 8
        if asyncImages.count > threshold {
            asyncImages = asyncImages.filter { keep.contains($0.key) }
        }
        if backgroundImages.count > threshold {
            backgroundImages = backgroundImages.filter { keep.contains($0.key) }
        }
        if highResolutionIDs.count > threshold {
            highResolutionIDs = highResolutionIDs.filter { keep.contains($0) }
        }
    }

    private func prepareLivePhoto(for photo: PhotoRecord, targetSize: CGSize) async {
        let id = photo.localIdentifier
        guard preparedLivePhotos[id] == nil else { return }
        let target = CGSize(width: max(targetSize.width * 1.5, 900),
                            height: max(targetSize.height * 1.5, 900))
        guard let result = await PhotoThumbnailGenerator.livePhoto(localID: id,
                                                                    targetSize: target),
              !Task.isCancelled,
              session.photos.contains(where: { $0.localIdentifier == id }) else { return }
        preparedLivePhotos[id] = result
        let keepRange = max(0, session.index - 1)...min(session.photos.count - 1, session.index + 1)
        let keep = Set(session.photos[keepRange].map(\.localIdentifier))
        preparedLivePhotos = preparedLivePhotos.filter { keep.contains($0.key) }
    }

    private func prepareAdjacentLivePhotos(around index: Int, targetSize: CGSize) async {
        guard session.photos.indices.contains(index) else { return }
        let priority = [index, index + 1, index - 1]
        for candidate in priority where session.photos.indices.contains(candidate) {
            guard !Task.isCancelled else { return }
            let photo = session.photos[candidate]
            guard assetMetadata[photo.localIdentifier]?.isLivePhoto == true else { continue }
            await prepareLivePhoto(for: photo, targetSize: targetSize)
        }
    }

    private func header(in width: CGFloat, screenWidth: CGFloat) -> some View {
        let progressWidth = min(max(screenWidth * 0.40, 96), max(width - 120, 20))
        return ZStack {
            PhotoProgressBar(index: max(0, session.progressIndex - 1), totalCount: session.progressCount)
                .frame(width: progressWidth)
                .reviewFrameProbe("PROGRESS")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("回顾进度")
                .accessibilityValue(session.progressText)
                .accessibilityIdentifier("review-progress")

            HStack {
                if showsDismissButton {
                    Button {
                        if let onDismissRequested { onDismissRequested() }
                        else { dismiss() }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }

                Spacer()

                Button {
                    shareCurrentPhoto()
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: width, height: 44)
    }

    private var currentPhotoIsLive: Bool {
        guard let id = session.currentPhoto?.localIdentifier else { return false }
        return assetMetadata[id]?.isLivePhoto == true
    }

    private var liveBadge: some View {
        Menu {
            Toggle("自动播放", isOn: Binding(
                get: { session.livePreferences.autoPlayEnabled },
                set: { session.livePreferences.autoPlayEnabled = $0 }
            ))
            Toggle("静音播放", isOn: Binding(
                get: { session.livePreferences.muted },
                set: { session.livePreferences.muted = $0 }
            ))
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "livephoto")
                Text("实况")
                if session.livePreferences.autoPlayEnabled {
                    Circle().fill(.white.opacity(0.82)).frame(width: 4, height: 4)
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(.thinMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
    }

    private var infoBlock: some View {
        Button {
            guard let photo = session.currentPhoto else { return }
            if let onShowLocation { onShowLocation(photo) }
            else {
                NotificationCenter.default.post(name: .reviewPhotoLocationRequested, object: nil,
                                                  userInfo: ["latitude": photo.latitude,
                                                             "longitude": photo.longitude,
                                                             "photoID": photo.localIdentifier])
            }
        } label: {
            HStack(alignment: .center, spacing: 9) {
                if let photo = session.currentPhoto,
                   locationTitle(photo) != nil {
                    Image(systemName: "location.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                }
                VStack(spacing: 3) {
                    if let photo = session.currentPhoto {
                    Text(photoDateString(photo))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .frame(minHeight: 14)
                        Text(GeoMath.isValid(latitude: photo.latitude, longitude: photo.longitude) ?
                             LocalizedStringKey("照片原始位置") : LocalizedStringKey("暂无照片定位"))
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.62))
                            .accessibilityIdentifier("review-location-origin")
                        if let title = locationTitle(photo) {
                            Text(title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.95))
                                .lineLimit(1)
                                .frame(minHeight: 18)
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .frame(minHeight: 46)
            .background(.ultraThinMaterial.opacity(0.72), in: Capsule())
        }
        .buttonStyle(.plain)
        #if DEBUG
        .accessibilityIdentifier("review-current-photo")
        .accessibilityValue(session.currentPhoto?.localIdentifier ?? "none")
        #endif
    }

    private func photoDateString(_ photo: PhotoRecord) -> String {
        photo.timestamp.formatted(.relative(presentation: .named))
    }

    private func locationTitle(_ photo: PhotoRecord) -> String? {
        if let precise = precisePlaces[photo.localIdentifier], !precise.isEmpty { return precise }
        return photo.districtName ?? photo.cityName ?? photo.provinceName ?? photo.countryName
    }

    private func loadPrecisePlaceForCurrentPhoto() {
        guard let photo = session.currentPhoto, precisePlaces[photo.localIdentifier] == nil else { return }
        let id = photo.localIdentifier
        let latitude = photo.latitude
        let longitude = photo.longitude
        Task(priority: .utility) {
            let geocoder = CLGeocoder()
            let location = CLLocation(latitude: latitude, longitude: longitude)
            guard let mark = try? await geocoder.reverseGeocodeLocation(location).first else { return }
            let road = [mark.thoroughfare, mark.subThoroughfare]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            let precise = mark.areasOfInterest?.first
                ?? (road.isEmpty ? nil : road)
                ?? mark.name
                ?? mark.subLocality
                ?? mark.locality
            if let precise, !precise.isEmpty {
                await MainActor.run { precisePlaces[id] = precise }
            }
        }
    }

    private func shareCurrentPhoto() {
        guard let photo = session.currentPhoto,
              let image = asyncImages[photo.localIdentifier]
                ?? photo.thumbnailPath.flatMap(UIImage.init(contentsOfFile:)) else { return }
        let controller = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.keyWindow?.rootViewController else { return }
        var presenter = root
        while let shown = presenter.presentedViewController { presenter = shown }
        presenter.present(controller, animated: true)
    }

    private func closeAroundDay() {
        withAnimation(.easeOut(duration: 0.22)) {
            showDailyPhotos = false
            aroundDayTransitionProgress = 0
            zoomScale = 1
        }
        dailyPhotos.removeAll(keepingCapacity: true)
    }

    private func deletePendingPhotos() {
        guard !deletionInProgress else { return }
        let ids = session.beginConfirmedDeletionTransition()
        guard !ids.isEmpty else { return }
        deletionInProgress = true
        #if DEBUG
        if TestHooks.simulateReviewDeletionSuccess {
            finishSuccessfulDeletion(ids: ids)
            return
        }
        #endif
        Task {
            do {
                try await PhotoStore.deleteFromSystemLibrary(ids: ids)
                finishSuccessfulDeletion(ids: ids)
            } catch {
                session.restoreDeletionReviewAfterFailure()
                deletionInProgress = false
                deletionErrorMessage = error.localizedDescription
            }
        }
    }

    private func finishSuccessfulDeletion(ids: Set<String>) {
        PhotoStore.hide(ids: ids, in: context)
        let advance = session.completeConfirmedDeletionTransition()
        deletionInProgress = false
        switch advance {
        case .mapBatchReady:
            break
        case .mapClusterExhausted:
            onFinishLocationReview?()
            if onFinishLocationReview == nil { dismiss() }
        case .globalReviewNeedsNextGroup:
            if let onConfirmedDeletion { onConfirmedDeletion() }
            else if let onExitReview { onExitReview() }
            else { dismiss() }
        }
    }

    private func resetTransientStateForBatchTransition() {
        zoomScale = 1
        showDailyPhotos = false
        aroundDayTransitionProgress = 0
        dailyPhotos.removeAll(keepingCapacity: false)
        asyncImages.removeAll(keepingCapacity: false)
        backgroundImages.removeAll(keepingCapacity: false)
        highResolutionIDs.removeAll(keepingCapacity: false)
        lastAmbientImage = nil
        preparedLivePhotos.removeAll(keepingCapacity: false)
        precisePlaces.removeAll(keepingCapacity: false)
        assetMetadata.removeAll(keepingCapacity: false)
        deletionErrorMessage = nil
    }

    private var reviewOverlay: some View {
        VStack(spacing: 0) {
            VStack(spacing: 2) {
                Text(session.isLocationReview ? "这个地点看完了" : "回顾完毕")
                    .font(.system(size: 27, weight: .heavy))
                Text(session.pendingRemovalCount == 0
                     ? (session.isLocationReview ? "要继续看看吗？" : "要再来一组吗？")
                     : "请确认需要删除的照片")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 32)

            Spacer(minLength: 26)

            if session.pendingRemovalPhotos.isEmpty {
                completionPhotoStack
            } else {
                deletionPreviewGrid
            }

            Spacer(minLength: 26)

            VStack(spacing: 12) {
                if session.pendingRemovalCount > 0 {
                    HStack(spacing: 10) {
                        Button("放弃，再来一组") {
                            if let onNextGroup { onNextGroup() }
                            else { session.abandonDeletionAndStartNextRound() }
                        }
                        .disabled(deletionInProgress)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.78))
                        .frame(maxWidth: .infinity).padding(.vertical, 15)
                        .background(.white.opacity(0.07), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.12)))

                        Button(role: .destructive) {
                            deletePendingPhotos()
                        } label: {
                            HStack(spacing: 7) {
                                if deletionInProgress { ProgressView().tint(.white) }
                                Text("确认删除")
                            }
                            .font(.system(size: 17, weight: .bold))
                            .frame(maxWidth: .infinity).padding(.vertical, 15)
                        }
                        .disabled(deletionInProgress)
                        .buttonStyle(.plain)
                        .background(Color.red.opacity(0.78), in: Capsule())
                    }
                } else if session.isLocationReview {
                    HStack(spacing: 10) {
                        completionButton("继续看看") { session.startNextRound() }
                        completionButton("返回地图") {
                            onFinishLocationReview?()
                            if onFinishLocationReview == nil { dismiss() }
                        }
                    }
                } else {
                    completionButton("再来一组") {
                        if let onNextGroup { onNextGroup() } else { session.startNextRound() }
                    }
                    .frame(maxWidth: 280)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 20)
        }
        .frame(maxWidth: 400)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 34, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 34, style: .continuous)
            .strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.32), radius: 26, y: 12)
        .padding(.horizontal, 26)
        .padding(.vertical, 70)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    private var completionPhotoStack: some View {
        ZStack {
            ForEach(Array(session.completionPreviewPhotos.enumerated()), id: \.element.localIdentifier) { index, photo in
                completionPreviewCard(photo)
                    .rotationEffect(.degrees([-6.0, 5.0, 0.0][min(index, 2)]))
                    .offset(x: [-44.0, 44.0, 0.0][min(index, 2)],
                            y: [10.0, 12.0, -6.0][min(index, 2)])
                    .zIndex(index == session.completionPreviewPhotos.count - 1 ? 3 : Double(index))
            }
        }
        .frame(height: 250)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("本轮回顾照片预览")
    }

    private func completionPreviewCard(_ photo: PhotoRecord) -> some View {
        Group {
            if let image = asyncImages[photo.localIdentifier] {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let path = photo.thumbnailPath, let image = UIImage(contentsOfFile: path) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.white.opacity(0.08).overlay(ProgressView().tint(.white.opacity(0.7)))
            }
        }
        .frame(width: 164, height: 210)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.22)))
        .shadow(color: .black.opacity(0.24), radius: 12, y: 7)
        .task(id: photo.localIdentifier) {
            guard asyncImages[photo.localIdentifier] == nil,
                  let image = await PhotoThumbnailGenerator.previewImage(localID: photo.localIdentifier) else { return }
            asyncImages[photo.localIdentifier] = image
        }
    }

    private func completionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(title)
                .font(.system(size: 17, weight: .bold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
        }
        .buttonStyle(.plain)
        .background(.white.opacity(0.08), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.13)))
    }

    private var doneOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("当前级别暂无更多照片")
                .font(.system(size: 16, weight: .semibold))
            Text("所有同级区域都探索完毕")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Button {
                dismiss()
            } label: {
                Text("结束探索")
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .foregroundStyle(accent)
                    .background(.white.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: .all)
    }

    private var deletionPreviewGrid: some View {
        GeometryReader { geo in
            let photos = session.pendingRemovalPhotos
            let count = max(photos.count, 1)
            let columns = count == 1 ? 1 : count <= 4 ? 2 : count <= 9 ? 3 : 4
            let rows = Int(ceil(Double(count) / Double(columns)))
            let spacing: CGFloat = 7
            let cellWidth = (geo.size.width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
            let cellHeight = (geo.size.height - CGFloat(rows - 1) * spacing) / CGFloat(rows)
            let side = max(36, min(cellWidth, cellHeight))

            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(side), spacing: spacing), count: columns),
                spacing: spacing
            ) {
                ForEach(photos, id: \.persistentModelID) { photo in
                    Group {
                        if let image = asyncImages[photo.localIdentifier] {
                            Image(uiImage: image).resizable().scaledToFill()
                        } else if let path = photo.thumbnailPath,
                                  let image = UIImage(contentsOfFile: path) {
                            Image(uiImage: image).resizable().scaledToFill()
                        } else {
                            Color.white.opacity(0.08)
                                .overlay(ProgressView().tint(.white.opacity(0.5)))
                        }
                    }
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: max(7, side * 0.12), style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: max(7, side * 0.12), style: .continuous)
                            .stroke(.white.opacity(0.16), lineWidth: 1)
                    )
                    .task(id: photo.localIdentifier) {
                        guard asyncImages[photo.localIdentifier] == nil,
                              photo.thumbnailPath == nil else { return }
                        guard let image = await PhotoThumbnailGenerator.previewImage(localID: photo.localIdentifier) else { return }
                        asyncImages[photo.localIdentifier] = image
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 300)
        .padding(.horizontal, 18)
    }
}

#if DEBUG
private struct ReviewFrameProbe: ViewModifier {
    let name: String

    func body(content: Content) -> some View {
        content.overlay {
            TimelineView(.animation) { _ in
                GeometryReader { proxy in
                    let local = proxy.frame(in: .local)
                    let named = proxy.frame(in: .named("reviewRoot"))
                    let global = proxy.frame(in: .global)
                    let signature = "\(name)|\(local)|\(named)|\(global)"

                    Color.clear
                        .allowsHitTesting(false)
                        .task(id: signature) {
                            MapDebugLog.log(
                                "[REVIEW COORD] \(name) "
                                + "local=\(local) named=\(named) global=\(global) "
                                + "minX(local/named/global)=\(local.minX)/\(named.minX)/\(global.minX)"
                            )
                        }
                }
            }
        }
    }
}

private extension View {
    func reviewFrameProbe(_ name: String) -> some View {
        modifier(ReviewFrameProbe(name: name))
    }
}
#else
private extension View {
    func reviewFrameProbe(_ name: String) -> some View { self }
}
#endif

private struct PhotoSwipeCardStack: View {
    @Bindable var session: ExploreSession
    let isActive: Bool
    let stage: CGSize
    let displayMode: PhotoDisplayMode
    let asyncImages: [String: UIImage]
    let assetMetadata: [String: PhotoAssetMetadata]
    let highResolutionIDs: Set<String>
    let preparedLivePhotos: [String: PHLivePhoto]
    let aroundDayNamespace: Namespace.ID
    let showDailyPhotos: Bool
    let aroundDayTransitionProgress: CGFloat
    @Binding var zoomScale: CGFloat
    @Binding var dailyPhotos: [PhotoRecord]
    let onTapCard: () -> Void
    let onUserInteractionBegan: () -> Void
    let onRequestThumbnail: (PhotoRecord) -> Void
    let onPrepareLivePhoto: (PhotoRecord, CGSize) -> Void

    @State private var dragX: CGFloat = 0
    @State private var dragY: CGFloat = 0
    @State private var isTransitioning = false
    @State private var verticalFlyOut: CGFloat = 0
    @State private var horizontalDrag: Bool? = nil
    @State private var deletionThresholdReached = false
    @State private var gestureCancelledByResize = false
    @State private var livePhotoMounted = false
    @State private var livePhotoPlaying = false
    @State private var livePressHeld = false
    @State private var livePlaybackTask: Task<Void, Never>?
    @State private var activeLiveMuted = true
    #if DEBUG
    @State private var orientationRegressionStarted = false
    #endif
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    var body: some View {
        ZStack {
            if session.photos.indices.contains(session.index - 1) {
                neighborCard(session.photos[session.index - 1], direction: -1)
            }
            if session.photos.indices.contains(session.index + 1) {
                neighborCard(session.photos[session.index + 1], direction: 1)
            }
            if let photo = session.currentPhoto {
                frontCard(photo)
                    .frame(width: stage.width, height: stage.height)
                    .zIndex(3)
            }
        }
        .frame(width: stage.width, height: stage.height)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture { onTapCard() }
        .onChange(of: stage) { _, _ in
            guard !isTransitioning else { return }
            if horizontalDrag != nil {
                gestureCancelledByResize = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1200))
                    gestureCancelledByResize = false
                }
            }
            horizontalDrag = nil
            dragX = 0
            dragY = 0
            verticalFlyOut = 0
            deletionThresholdReached = false
        }
        .onChange(of: isActive) { _, active in
            if !active { stopLivePhoto() }
        }
        .onChange(of: session.livePreferences.autoPlayEnabled) { _, enabled in
            if !enabled { stopLivePhoto() }
        }
        .onDisappear { stopLivePhoto() }
        #if DEBUG
        .task {
            guard TestHooks.autoOrientationSwipe, !orientationRegressionStarted,
                  session.photos.count >= 2 else { return }
            orientationRegressionStarted = true
            try? await Task.sleep(for: .seconds(1))
            isTransitioning = true
            withAnimation(.interactiveSpring(response: 0.22, dampingFraction: 0.90, blendDuration: 0)) {
                dragX = -stage.width
            } completion: {
                session.advance()
                dragX = 0
                isTransitioning = false
            }
        }
        #endif
    }

    private func neighborCard(_ photo: PhotoRecord, direction: CGFloat) -> some View {
        let x = direction * stage.width + dragX
        return photoCard(photo, front: false)
            .frame(width: stage.width, height: stage.height)
            .offset(x: x)
            .zIndex(2)
    }

    private func frontCard(_ photo: PhotoRecord) -> some View {
        let livePlaybackRequest = ReviewLivePlaybackRequest(
            assetID: photo.localIdentifier,
            autoPlayEnabled: session.livePreferences.autoPlayEnabled,
            isLivePhoto: assetMetadata[photo.localIdentifier]?.isLivePhoto == true,
            resourceReady: preparedLivePhotos[photo.localIdentifier] != nil,
            isActive: isActive)
        let currentY: CGFloat = verticalFlyOut != 0
            ? verticalFlyOut * stage.height * 1.35
            : (horizontalDrag == false ? dragY * 0.62 : 0)
        let upwardProgress = min(max(-dragY / max(stage.height * 0.18, 1), 0), 1)
        let cardScale = (1 - upwardProgress * 0.025) * zoomScale

        let cardContent = photoCard(photo, front: true)
            .scaleEffect(cardScale)
            .offset(x: dragX, y: currentY)
            .gesture(dragGesture)
            .simultaneousGesture(zoomGesture)
            .onLongPressGesture(minimumDuration: 0.28, maximumDistance: 24) {
                beginLivePhoto(for: photo, requiresHold: true, muted: false)
            } onPressingChanged: { pressing in
                livePressHeld = pressing
                if !pressing, !session.livePreferences.autoPlayEnabled { pauseLivePhoto() }
            }

        return Group {
            if showDailyPhotos || aroundDayTransitionProgress > 0.01 {
                cardContent.matchedGeometryEffect(id: "around-day-\(photo.localIdentifier)",
                                                   in: aroundDayNamespace, isSource: true)
            } else {
                cardContent
            }
        }
        .task(id: livePlaybackRequest) {
            guard livePlaybackRequest.isLivePhoto else { return }
            onPrepareLivePhoto(photo, stage)
            scheduleAutoPlay(for: photo)
        }
        .onChange(of: session.livePreferences.muted) { _, muted in
            if livePhotoMounted { activeLiveMuted = muted }
        }
        .overlay {
            let marked = session.pendingRemovalIDs.contains(photo.localIdentifier)
            if upwardProgress > 0.30 || marked {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.red.opacity(marked ? 0.18 : max(0, upwardProgress - 0.3) * 0.28))
                    VStack(spacing: 7) {
                        Image(systemName: marked ? "trash.slash.fill" : "trash.fill")
                            .font(.system(size: 25, weight: .bold))
                        Text(marked ? "待移除" : "上滑加入待移除")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .opacity(marked ? 0.9 : max(0, (upwardProgress - 0.3) / 0.7))
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func photoCard(_ photo: PhotoRecord, front: Bool) -> some View {
        let photoAspect: CGFloat = {
            if let image = asyncImages[photo.localIdentifier], image.size.height > 0 {
                return image.size.width / image.size.height
            } else if let meta = assetMetadata[photo.localIdentifier], meta.aspectRatio > 0 {
                return meta.aspectRatio
            } else { return 0.75 }
        }()
        let fitted = displayMode == .fill ? stage : Self.fittedSize(aspect: photoAspect, within: stage)

        return ZStack {
            ZStack {
                if let image = asyncImages[photo.localIdentifier] {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: displayMode == .fill ? .fill : .fit)
                        .frame(width: fitted.width, height: fitted.height)
                        .blur(radius: highResolutionIDs.contains(photo.localIdentifier) ? 0 : 1.6)
                        .animation(.easeOut(duration: 0.14),
                                   value: highResolutionIDs.contains(photo.localIdentifier))
                        .clipped()
                } else if let path = photo.thumbnailPath, let image = UIImage(contentsOfFile: path) {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: displayMode == .fill ? .fill : .fit)
                        .frame(width: fitted.width, height: fitted.height)
                        .blur(radius: 1.2)
                        .clipped()
                } else {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.04))
                        .frame(width: fitted.width, height: fitted.height)
                        .overlay {
                            DelayedPhotoLoadingIndicator()
                        }
                }
            }
            .frame(width: fitted.width, height: fitted.height)
            .overlay {
                if front, livePhotoMounted, let livePhoto = preparedLivePhotos[photo.localIdentifier] {
                    LivePhotoPlaybackView(livePhoto: livePhoto, playing: livePhotoPlaying,
                                          muted: activeLiveMuted, onFinished: { livePhotoPlaying = false })
                        .frame(width: fitted.width, height: fitted.height)
                        .clipped()
                        .allowsHitTesting(false)
                        .opacity(livePhotoPlaying ? 1 : 0)
                }
            }
        }
        .frame(width: stage.width, height: stage.height)
        .background(Color.clear)
        .task(id: photo.localIdentifier) {
            onRequestThumbnail(photo)
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                guard !gestureCancelledByResize else { return }
                if horizontalDrag == nil, zoomScale > 1.02 {
                    zoomScale = 1
                }
                guard !isTransitioning, zoomScale <= 1.02 else { return }
                if livePhotoPlaying { pauseLivePhoto() }
                if horizontalDrag == nil {
                    let t = value.translation
                    guard abs(t.width) > 8 || abs(t.height) > 8 else { return }
                    horizontalDrag = abs(t.width) >= abs(t.height) * 0.8
                    onUserInteractionBegan()
                }

                if horizontalDrag == true {
                    dragX = value.translation.width
                    dragY = 0
                    ProgressTraceLogger.log(
                        event: "dragChanged",
                        index: session.index,
                        totalCount: session.photos.count,
                        photo: session.currentPhoto,
                        meta: session.currentPhoto.flatMap { assetMetadata[$0.localIdentifier] },
                        dragOffset: dragX,
                        throttleDrag: true
                    )
                } else if horizontalDrag == false {
                    dragX = 0
                    dragY = value.translation.height
                    let p = min(max(-value.translation.height / max(stage.height * 0.18, 1), 0), 1)
                    if p >= 0.72, !deletionThresholdReached {
                        deletionThresholdReached = true
                        haptic.impactOccurred()
                    } else if p < 0.68 {
                        deletionThresholdReached = false
                    }
                }
            }
            .onEnded { value in
                defer { horizontalDrag = nil }
                if gestureCancelledByResize {
                    gestureCancelledByResize = false
                    dragX = 0
                    dragY = 0
                    return
                }
                guard !isTransitioning, zoomScale <= 1.02 else { return }
                if horizontalDrag == true {
                    finishHorizontalDrag(value)
                } else if horizontalDrag == false {
                    finishVerticalDrag(value)
                }
            }
    }

    private func finishHorizontalDrag(_ value: DragGesture.Value) {
        guard !isTransitioning else { return }
        let threshold = stage.width * 0.16
        let translation = value.translation.width
        let absTranslation = abs(translation)

        guard absTranslation > 4 else {
            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86, blendDuration: 0)) { dragX = 0 }
            return
        }

        let direction: CGFloat = translation >= 0 ? 1 : -1
        let sameDirectionVelocity = value.velocity.width * direction > 0 ? abs(value.velocity.width) : 0
        let effectiveDistance = abs(translation) + sameDirectionVelocity * 0.18

        guard effectiveDistance >= threshold else {
            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86, blendDuration: 0)) { dragX = 0 }
            return
        }

        haptic.impactOccurred()
        let goingForward = direction < 0
        if !goingForward, !session.canGoToPreviousPhoto {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86, blendDuration: 0)) { dragX = 0 }
            return
        }

        isTransitioning = true
        ProgressTraceLogger.log(
            event: "swipeCommit(\(goingForward ? "forward" : "backward"))",
            index: session.index,
            totalCount: session.photos.count,
            photo: session.currentPhoto,
            meta: session.currentPhoto.flatMap { assetMetadata[$0.localIdentifier] },
            dragOffset: translation
        )
        withAnimation(.interactiveSpring(response: 0.22, dampingFraction: 0.90, blendDuration: 0)) {
            dragX = direction * stage.width
        } completion: {
            stopLivePhoto()
            if goingForward { session.advance() }
            else { session.retreat() }
            dragX = 0
            isTransitioning = false
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            guard isTransitioning else { return }
            isTransitioning = false
            dragX = 0
        }
    }

    private func finishVerticalDrag(_ value: DragGesture.Value) {
        guard !isTransitioning else { return }
        let threshold = stage.height * 0.105
        let translation = value.translation.height
        let velocityBoost = max(-value.velocity.height * 0.16, 0)
        let magnitude = -translation + velocityBoost
        guard translation < 0,
              (-translation > threshold || magnitude > threshold * 1.1) else {
            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.86, blendDuration: 0)) { dragY = 0 }
            return
        }
        if !deletionThresholdReached { haptic.impactOccurred() }
        isTransitioning = true
        withAnimation(.interactiveSpring(response: 0.22, dampingFraction: 0.90, blendDuration: 0)) {
            verticalFlyOut = -1
        } completion: {
            stopLivePhoto()
            session.togglePendingRemovalForCurrentPhoto()
            session.advance()
            dragY = 0
            verticalFlyOut = 0
            deletionThresholdReached = false
            isTransitioning = false
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            guard isTransitioning else { return }
            isTransitioning = false
            dragY = 0
            verticalFlyOut = 0
        }
    }

    private var zoomGesture: some Gesture {
        MagnificationGesture(minimumScaleDelta: 0.06)
            .onChanged { value in
                pauseLivePhoto()
                zoomScale = min(max(value, 0.72), 1.04)
                if value < 0.96 {
                    if dailyPhotos.isEmpty {
                        dailyPhotos = session.photosAroundCurrentDay(dayRadius: 5)
                    }
                }
            }
            .onEnded { value in
                if value <= 0.82 {
                    guard !dailyPhotos.isEmpty else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        zoomScale = 0.72
                    }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } else {
                    withAnimation(.easeOut(duration: 0.20)) {
                        zoomScale = 1
                    }
                }
            }
    }

    private func pauseLivePhoto() {
        livePhotoPlaying = false
    }

    private func beginLivePhoto(for photo: PhotoRecord, requiresHold: Bool, muted: Bool) {
        let id = photo.localIdentifier
        guard isActive else { return }
        guard preparedLivePhotos[id] != nil else { return }
        guard !requiresHold || livePressHeld else { return }
        guard session.currentPhoto?.localIdentifier == id else { return }
        activeLiveMuted = muted
        livePhotoMounted = true
        livePhotoPlaying = true
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }

    private func scheduleAutoPlay(for photo: PhotoRecord) {
        livePlaybackTask?.cancel()
        guard isActive, session.livePreferences.autoPlayEnabled else { return }
        let assetID = photo.localIdentifier
        livePlaybackTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let canStart = ReviewLivePlaybackLogic.shouldStart(
                requestedAssetID: assetID,
                currentAssetID: session.currentPhoto?.localIdentifier,
                autoPlayEnabled: session.livePreferences.autoPlayEnabled,
                resourceReady: preparedLivePhotos[assetID] != nil,
                isInteracting: dragX != 0,
                isActive: isActive
            )
            guard canStart else { return }
            beginLivePhoto(for: photo, requiresHold: false,
                           muted: session.livePreferences.muted)
        }
    }

    private func stopLivePhoto() {
        livePlaybackTask?.cancel()
        livePlaybackTask = nil
        livePhotoPlaying = false
        livePhotoMounted = false
    }

    private static func fittedSize(aspect: CGFloat, within box: CGSize) -> CGSize {
        guard aspect > 0, box.width > 0, box.height > 0 else { return box }
        let boxAspect = box.width / box.height
        if aspect > boxAspect {
            return CGSize(width: box.width, height: box.width / aspect)
        } else {
            return CGSize(width: box.height * aspect, height: box.height)
        }
    }
}

private struct LivePhotoPlaybackView: UIViewRepresentable {
    let livePhoto: PHLivePhoto
    let playing: Bool
    let muted: Bool
    let onFinished: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinished: onFinished) }

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        context.coordinator.onFinished = onFinished
        view.isMuted = muted
        if view.livePhoto !== livePhoto {
            view.livePhoto = livePhoto
            context.coordinator.isPlaying = false
        }
        if playing, !context.coordinator.isPlaying {
            context.coordinator.isPlaying = true
            view.startPlayback(with: .full)
        } else if !playing, context.coordinator.isPlaying {
            context.coordinator.isPlaying = false
            view.stopPlayback()
        }
    }

    static func dismantleUIView(_ view: PHLivePhotoView, coordinator: Coordinator) {
        view.stopPlayback()
    }

    final class Coordinator: NSObject, PHLivePhotoViewDelegate {
        var isPlaying = false
        var onFinished: () -> Void

        init(onFinished: @escaping () -> Void) { self.onFinished = onFinished }

        func livePhotoView(_ livePhotoView: PHLivePhotoView,
                           didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            isPlaying = false
            onFinished()
        }
    }
}

private struct DailyPhotoView: View {
    let photos: [PhotoRecord]
    let theme: AppTheme
    let pendingIDs: Set<String>
    let transitionProgress: CGFloat
    let currentPhotoID: String?
    let transitionNamespace: Namespace.ID
    let onTogglePending: (String) -> Void
    let onDismiss: () -> Void
    private let columns = [GridItem(.adaptive(minimum: 104, maximum: 180), spacing: 3)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 3) {
                    ForEach(photos, id: \.persistentModelID) { photo in
                        DailyPhotoCell(photo: photo,
                                       pending: pendingIDs.contains(photo.localIdentifier),
                                       isTransitionTarget: photo.localIdentifier == currentPhotoID,
                                       transitionNamespace: transitionNamespace,
                                       onTogglePending: { onTogglePending(photo.localIdentifier) })
                    }
                }
                .padding(.horizontal, 3)
                .padding(.bottom, 24)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("前后 5 天")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onDismiss) {
                        Image(systemName: "chevron.left")
                    }
                    .tint(theme.color)
                }
            }
        }
        .preferredColorScheme(.dark)
        .background(Color.black.opacity(0.88 * transitionProgress).ignoresSafeArea())
    }
}

private struct DailyPhotoCell: View {
    let photo: PhotoRecord
    let pending: Bool
    let isTransitionTarget: Bool
    let transitionNamespace: Namespace.ID
    let onTogglePending: () -> Void
    @State private var image: UIImage?
    @State private var verticalOffset: CGFloat = 0

    var body: some View {
        ZStack {
            Color.white.opacity(0.06)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ProgressView().controlSize(.small).tint(.white.opacity(0.45))
            }
        }
        .frame(minHeight: 118)
        .aspectRatio(0.86, contentMode: .fit)
        .clipped()
        .matchedGeometryEffect(id: "around-day-\(photo.localIdentifier)",
                               in: transitionNamespace, isSource: false)
        .overlay {
            if pending {
                Color.red.opacity(0.28)
                Image(systemName: "trash.fill").foregroundStyle(.white)
            }
        }
        .offset(y: verticalOffset)
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    guard value.translation.height < 0,
                          abs(value.translation.height) > abs(value.translation.width) else { return }
                    verticalOffset = max(value.translation.height, -70)
                }
                .onEnded { value in
                    if value.translation.height < -44 {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onTogglePending()
                    }
                    withAnimation(.easeOut(duration: 0.18)) { verticalOffset = 0 }
                }
        )
        .task(id: photo.localIdentifier) {
            if let path = photo.thumbnailPath, let cached = UIImage(contentsOfFile: path) {
                image = cached
            } else {
                image = await PhotoThumbnailGenerator.previewImage(localID: photo.localIdentifier)
            }
        }
    }
}

private struct DelayedPhotoLoadingIndicator: View {
    @State private var visible = false

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .tint(.white.opacity(0.48))
            .opacity(visible ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.15)) { visible = true }
            }
    }
}

struct HStackLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}

#if DEBUG
extension View {
    func debugLayer(_ label: String, logFrame: Bool = true) -> some View {
        self
            .background {
                if logFrame {
                    GeometryReader { proxy in
                        Color.clear
                            .onChange(of: proxy.frame(in: .global)) { _, frame in
                                DebugFrameTracker.log(label, frame)
                            }
                    }
                }
            }
    }
}

enum DebugFrameTracker {
    private static var lastFrame: [String: CGRect] = [:]
    private static var lastLoggedAt: [String: TimeInterval] = [:]

    static func log(_ label: String, _ frame: CGRect) {
        guard lastFrame[label] != frame else { return }
        lastFrame[label] = frame
        let now = Date().timeIntervalSince1970
        if let last = lastLoggedAt[label], now - last < 0.25 { return }
        lastLoggedAt[label] = now
        MapDebugLog.log("[FRAME] \(label): x=\(Int(frame.minX)) y=\(Int(frame.minY)) w=\(Int(frame.width)) h=\(Int(frame.height))")
    }
}
#endif

private struct PhotoProgressBar: View {
    let index: Int
    let totalCount: Int

    private var progress: Double {
        guard totalCount > 0 else { return 0 }
        return min(max(Double(index + 1) / Double(totalCount), 0), 1)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.white.opacity(0.13))
            Capsule()
                .fill(Color.white.opacity(0.72))
                .scaleEffect(x: max(0.001, progress), anchor: .leading)
                .animation(.easeOut(duration: 0.20), value: progress)
        }
        .frame(height: 3)
        .transaction { transaction in
            if transaction.animation != nil {
                transaction.animation = .easeOut(duration: 0.20)
            }
        }
    }
}

enum ProgressTraceLogger {
    private static var lastLoggedDragOffset: CGFloat = -9999
    private static var lastLoggedTime: TimeInterval = 0

    static func log(
        event: String,
        index: Int,
        totalCount: Int,
        photo: PhotoRecord?,
        meta: PhotoAssetMetadata?,
        dragOffset: CGFloat = 0,
        throttleDrag: Bool = false
    ) {
        #if DEBUG
        let now = Date().timeIntervalSince1970
        if throttleDrag {
            if abs(dragOffset - lastLoggedDragOffset) < 20 && (now - lastLoggedTime) < 0.25 {
                return
            }
            lastLoggedDragOffset = dragOffset
            lastLoggedTime = now
        }
        let progress = totalCount > 0 ? Double(index + 1) / Double(totalCount) : 0
        let photoID = photo?.localIdentifier ?? "none"
        let mediaType = meta?.isLivePhoto == true ? "LivePhoto" : "Photo"
        let w = meta?.width ?? 0
        let h = meta?.height ?? 0
        let orientation = w > h ? "Landscape" : (w < h ? "Portrait" : (w > 0 ? "Square" : "Unknown"))
        let size = "\(w)x\(h)"
        let ts = String(format: "%.3f", now)
        let progressStr = String(format: "%.4f", progress)
        let offsetStr = String(format: "%.1f", dragOffset)
        let logMsg = "[PROGRESS TRACE] event=\(event) index=\(index) count=\(totalCount) progress=\(progressStr) photo=\(photoID) mediaType=\(mediaType) size=\(size) orientation=\(orientation) dragOffset=\(offsetStr) ts=\(ts)"
        MapDebugLog.log(logMsg)
        print(logMsg)
        #endif
    }
}

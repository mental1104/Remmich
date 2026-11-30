import Nuke
import NukeUI
import SwiftUI
import UIKit

struct ImmichThumbnail: View {
    nonisolated enum LoadingPresentation: Equatable, Sendable { case placeholder, clear }

    let descriptor: MediaRequestDescriptor
    let media: MediaLibraryController
    var contentMode: ContentMode = .fill
    var showsBackground = true
    var backgroundOpacity = 1.0
    var imageCornerRadius: CGFloat = 0
    var imageScale: CGFloat = 1
    var priority: ImageRequest.Priority = .normal
    var placeholderImage: UIImage?
    var logoPlaceholderCaption: RemmichCoverPlaceholder.Caption?
    var animatesImageLoading = true
    var loadingPresentation: LoadingPresentation = .placeholder
    var didLoad: (ImageResponse) -> Void = { _ in }
    var didFail: () -> Void = {}

    @State private var retryID = 0
    @State private var pendingSourceRetries = 0

    var body: some View {
        if loadingPresentation == .clear {
            NativeGridThumbnail(request: media.imageRequest(for: descriptor, priority: priority),
                                pipeline: media.pipeline ?? .shared, contentMode: contentMode,
                                cornerRadius: imageCornerRadius, imageScale: imageScale,
                                placeholder: placeholderImage,
                                didLoad: { response, scrolling in
                                    media.recordThumbnailUICompletion(.success(response), descriptor: descriptor, deliveredDuringScroll: scrolling)
                                    didLoad(response)
                                }, didFail: { error in
                                    media.recordThumbnailUICompletion(.failure(error), descriptor: descriptor)
                                    didFail()
                                })
        } else {
            lazyBody
        }
    }

    @ViewBuilder private var lazyBody: some View {
        let request = media.imageRequest(for: descriptor, priority: priority)
        let isCacheOnly = request?.options.contains(.returnCacheDataDontLoad) == true
        LazyImage(
            request: request,
            transaction: .init(animation: animatesPresentation ? .easeOut(duration: 0.18) : nil)
        ) { state in
            let pendingSource = Self.isPendingSource(state.error)
            let showsError = state.error != nil && (loadingPresentation == .placeholder || !pendingSource || pendingSourceRetries >= 3)
            let finalImage: Image? = {
                guard case let .success(response) = state.result, !response.container.isPreview else { return nil }
                return Image(uiImage: response.image)
            }()
            let image = loadingPresentation == .clear ? finalImage : state.image
            ZStack {
                Color.clear
                if showsBackground, loadingPresentation == .placeholder || finalImage != nil || showsError {
                    Rectangle()
                        .fill(.quaternary)
                        .opacity(backgroundOpacity)
                }
                if let image {
                    rendered(image)
                } else if loadingPresentation == .placeholder, let placeholderImage {
                    rendered(Image(uiImage: placeholderImage))
                } else if showsError, !isCacheOnly {
                    Button {
                        pendingSourceRetries = 0
                        retryID += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.title3.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Retry image")
                } else if showsError, isCacheOnly {
                    Image(systemName: "icloud.slash")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Thumbnail unavailable offline")
                } else if loadingPresentation == .placeholder, let logoPlaceholderCaption {
                    RemmichCoverLoadingView(caption: logoPlaceholderCaption)
                        .transition(.opacity)
                } else if loadingPresentation == .placeholder, isCacheOnly {
                    Image(systemName: "icloud.slash")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Thumbnail unavailable offline")
                } else if loadingPresentation == .placeholder, state.isLoading {
                    ProgressView(value: Double(state.progress.fraction))
                        .progressViewStyle(.circular)
                }
            }
            .clipped()
            .task(id: "\(retryID)|\(pendingSource)") {
                guard pendingSource, pendingSourceRetries < 3 else { return }
                do {
                    try await Task.sleep(for: .milliseconds(250 * (1 << pendingSourceRetries)))
                    try Task.checkCancellation()
                    pendingSourceRetries += 1
                    retryID += 1
                } catch { /* A disappearing cell must not schedule another image request. */ }
            }
        }
        .pipeline(media.pipeline ?? .shared)
        .priority(priority)
        .onCompletion { result in
            media.recordThumbnailUICompletion(result, descriptor: descriptor)
            switch result {
            case let .success(response): pendingSourceRetries = 0; didLoad(response)
            case let .failure(error):
                if let pipelineError = error as? ImagePipeline.Error, case .cancelled = pipelineError {
                    return
                }
                if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    return
                }
                didFail()
            }
        }
        .onDisappear(.cancel)
        .id("\(descriptor.assetID)-\(descriptor.updatedAt.timeIntervalSinceReferenceDate)-\(retryID)")
    }

    /// Only transient identity restoration may retry here. HTTP, Photos resource errors and
    /// cancellation retain their existing behavior, so scrolling cannot create a network retry loop.
    private static func isPendingSource(_ error: (any Error)?) -> Bool {
        guard let error else { return false }
        if error is LocalPhotoDisplayEvidencePending {
            return true
        }
        return (error as? ImagePipeline.Error)?.dataLoadingError is LocalPhotoDisplayEvidencePending
    }

    private var animatesPresentation: Bool {
        animatesImageLoading && loadingPresentation == .placeholder
    }

    private func rendered(_ image: Image) -> some View {
        GeometryReader { geometry in
            image
                .resizable()
                .aspectRatio(contentMode: contentMode)
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: imageCornerRadius,
                        style: .continuous
                    )
                )
                .scaleEffect(imageScale)
                .frame(
                    width: geometry.size.width,
                    height: geometry.size.height,
                    alignment: .center
                )
                .clipped()
        }
        .transition(animatesPresentation ? .opacity : .identity)
    }
}

/// Grid pixels are delivered directly to UIKit. A hosted SwiftUI image's published state
/// may wait for the tracking run loop to settle, leaving decoded cells blank during a drag.
/// This view keeps the same authenticated, source-validated Nuke request and cancellation.
private struct NativeGridThumbnail: UIViewRepresentable {
    let request: ImageRequest?
    let pipeline: ImagePipeline
    let contentMode: ContentMode
    let cornerRadius: CGFloat
    let imageScale: CGFloat
    let placeholder: UIImage?
    let didLoad: (ImageResponse, Bool) -> Void
    let didFail: (any Error) -> Void

    func makeUIView(context _: Context) -> NativeGridThumbnailView {
        NativeGridThumbnailView()
    }

    func updateUIView(_ view: NativeGridThumbnailView, context _: Context) {
        view.configure(self)
    }

    static func dismantleUIView(_ view: NativeGridThumbnailView, coordinator _: ()) {
        view.cancel()
    }
}

@MainActor private final class NativeGridThumbnailView: UIView {
    private let imageView = UIImageView()
    private let retryButton = UIButton(type: .system)
    private var configuration: NativeGridThumbnail?
    private var identity: String?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var retries = 0
    private var finished = false

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        isAccessibilityElement = false
        imageView.clipsToBounds = true
        addSubview(imageView)
        retryButton.tintColor = .secondaryLabel
        retryButton.accessibilityLabel = L10n.text("Retry image")
        retryButton.isHidden = true
        retryButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            retries = 0; finished = false; start()
        }, for: .touchUpInside)
        addSubview(retryButton)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.transform = .identity
        imageView.frame = bounds
        let scale = configuration?.imageScale ?? 1
        imageView.transform = CGAffineTransform(scaleX: scale, y: scale)
        retryButton.frame = CGRect(x: bounds.midX - 22, y: bounds.midY - 22, width: 44, height: 44)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            cancel()
        } else {
            start()
        }
    }

    func configure(_ value: NativeGridThumbnail) {
        let request = value.request
        let next = "\(request?.imageID ?? "missing")|\(request?.options.rawValue ?? 0)|\(String(describing: request?.thumbnail))|\(ObjectIdentifier(value.pipeline))"
        configuration = value
        imageView.contentMode = value.contentMode == .fill ? .scaleAspectFill : .scaleAspectFit
        layer.cornerRadius = value.cornerRadius
        if identity != next {
            cancel(); identity = next; finished = false; retries = 0
            imageView.image = value.placeholder
            retryButton.isHidden = true
        }
        setNeedsLayout()
        start()
    }

    func cancel() {
        generation = UUID()
        task?.cancel(); task = nil
    }

    private var isScrolling: Bool {
        var parent = superview
        while let current = parent {
            if let scroll = current as? UIScrollView {
                return scroll.isTracking || scroll.isDragging || scroll.isDecelerating
            }
            parent = current.superview
        }
        return false
    }

    private func start() {
        guard window != nil, task == nil, !finished, let value = configuration, let request = value.request else { return }
        let owner = UUID(); generation = owner
        retryButton.isHidden = true
        // A prepared memory hit needs no asynchronous image task or placeholder frame.
        // Defer only the bookkeeping callback to avoid publishing during SwiftUI updates.
        if !request.options.contains(.disableMemoryCacheReads),
           let image = value.pipeline.cache.cachedImage(for: request, caches: [.memory]), !image.isPreview
        {
            finished = true
            imageView.image = image.image
            let response = ImageResponse(container: image, request: request, cacheType: .memory)
            task = Task { [weak self] in
                guard !Task.isCancelled, let self, generation == owner else { return }
                task = nil
                value.didLoad(response, isScrolling)
            }
            return
        }
        task = Task { [weak self] in
            do {
                let response = try await value.pipeline.imageTask(with: request).response
                try Task.checkCancellation()
                guard let self, generation == owner else { return }
                task = nil; finished = true
                imageView.image = response.image
                value.didLoad(response, isScrolling)
            } catch {
                guard !Task.isCancelled, let self, generation == owner else { return }
                task = nil
                if error is CancellationError {
                    return
                }
                if let error = error as? ImagePipeline.Error, case .cancelled = error {
                    return
                }
                let pending = error is LocalPhotoDisplayEvidencePending
                    || (error as? ImagePipeline.Error)?.dataLoadingError is LocalPhotoDisplayEvidencePending
                if pending, retries < 3 {
                    retries += 1
                    task = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(250 * (1 << (self?.retries ?? 0))))
                        guard !Task.isCancelled, let self, generation == owner else { return }
                        task = nil; start()
                    }
                } else {
                    finished = true
                    let offline = request.options.contains(.returnCacheDataDontLoad)
                    retryButton.setImage(UIImage(systemName: offline ? "icloud.slash" : "arrow.clockwise"), for: .normal)
                    retryButton.isHidden = false
                    value.didFail(error)
                }
            }
        }
    }
}

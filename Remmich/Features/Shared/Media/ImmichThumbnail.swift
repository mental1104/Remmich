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

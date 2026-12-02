import Nuke
import SwiftUI
import WebKit

/// Only the selected viewer reads original SVG bytes. The image document has no script or remote-resource access.
struct AnimatedSVGAssetView: View {
    let asset: TimelineAssetSummary
    let media: MediaLibraryController
    @Environment(\.scenePhase) private var scenePhase
    @State private var data: Data?
    @State private var failed = false
    @State private var retry = 0

    private struct ReadKey: Hashable {
        let assetID: String
        let revision: Date
        let owner: UUID
        let active: Bool
        let retry: Int
    }

    var body: some View {
        Group {
            if let data, scenePhase == .active {
                SVGAnimationSurface(data: data)
                    .background(.background)
                    .accessibilityLabel("Animated SVG")
            } else if failed {
                VStack {
                    Text("Animation could not be loaded.")
                    Button("Retry") { retry += 1 }
                }
            } else {
                ProgressView("Loading animation")
            }
        }
        .task(id: ReadKey(assetID: asset.id, revision: asset.thumbnailRevision, owner: media.management.generation,
                          active: scenePhase == .active, retry: retry))
        {
            data = nil
            failed = false
            guard scenePhase == .active else { return }
            let owner = media.management.generation
            do {
                let bytes = try await media.viewerSVGData(for: asset)
                try Task.checkCancellation()
                guard owner == media.management.generation else { return }
                guard bytes.count <= 8 * 1024 * 1024,
                      let prefix = String(data: bytes, encoding: .utf8),
                      prefix.range(of: "<svg", options: .caseInsensitive) != nil
                else {
                    record("invalidSVG", bytes: bytes.count)
                    failed = true
                    return
                }
                record("loaded", bytes: bytes.count)
                data = bytes
            } catch {
                if !Task.isCancelled, owner == media.management.generation {
                    record("readFailed", error: error)
                    failed = true
                }
            }
        }
        .accessibilityIdentifier("asset-viewer-svg-animation")
    }

    private func record(_ state: String, bytes: Int = 0, error: Error? = nil) {
        #if DEBUG
            let problem = error as NSError?
            let underlying = problem?.userInfo[NSUnderlyingErrorKey] as? NSError
            let report: [String: Any] = ["state": state, "bytes": bytes,
                                         "errorDomain": problem?.domain ?? "", "errorCode": problem?.code ?? 0,
                                         "underlyingDomain": underlying?.domain ?? "", "underlyingCode": underlying?.code ?? 0]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
                try? data.write(to: URL.documentsDirectory.appending(path: "remmich-svg-animation.json"), options: .atomic)
            }
        #endif
    }
}

/// SVG is an image subresource, never an executable HTML document. CSP also denies every external URL.
private struct SVGAnimationSurface: UIViewRepresentable {
    let data: Data

    func makeUIView(context _: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.data != data else { return }
        context.coordinator.data = data
        let html = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'">
        <style>html,body{margin:0;width:100%;height:100%;overflow:hidden;background:transparent}img{width:100%;height:100%;object-fit:contain}</style>
        </head><body><img alt="Animated SVG" src="data:image/svg+xml;base64,\(data.base64EncodedString())"></body></html>
        """
        view.loadHTMLString(html, baseURL: nil)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var data: Data?
    }

    static func dismantleUIView(_ view: WKWebView, coordinator _: Coordinator) {
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }
}

import SwiftUI
import WebKit

// Plays a day's Bible Recap video inside the app (YouTube's embedded player), instead
// of sending the member out to YouTube.
struct RecapVideoView: View {
    let day: BiblePlanDay
    let videoId: String

    // No buttons: swipe the sheet down, or tap the grab handle, to close.
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetGrabber().frame(maxWidth: .infinity).padding(.bottom, -6)
            // Centered under the handle, the same as the top of the plan reader.
            HStack(spacing: 8) {
                Text("Day \(day.day)").font(Theme.label(16, weight: .bold)).foregroundStyle(Theme.ink)
                Text(day.shortDate).font(Theme.label(16, weight: .regular)).foregroundStyle(Theme.textDim)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, -10)
            YouTubeEmbed(videoId: videoId)
                .aspectRatio(16 / 9, contentMode: .fit)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 4) {
                Text("THE BIBLE RECAP")
                    .font(Theme.label(12, weight: .bold)).tracking(1.5)
                    .foregroundStyle(.black)
                Text(day.passages)
                    .font(Theme.label(17, weight: .bold)).foregroundStyle(Theme.accent)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .background(Theme.background.ignoresSafeArea())
        // One thing at a time: starting the video pauses the podcast.
        .onAppear { RecapAudioPlayer.shared.pause() }
    }
}

// Shown only if a day somehow has no stored video: offer YouTube instead of a blank sheet.
struct RecapVideoUnavailable: View {
    let day: BiblePlanDay
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 16) {
            Text("Day \(day.day) Video").font(Theme.stencil(26)).foregroundStyle(Theme.ink)
            Text("This video isn't available in the app right now.")
                .font(Theme.label(15, weight: .regular)).foregroundStyle(Theme.textDim)
                .multilineTextAlignment(.center)
            if let url = day.youTubeURL {
                Button("OPEN IN YOUTUBE") { openURL(url); dismiss() }
                    .buttonStyle(ActionButtonStyle())
            }
            Button("Close") { dismiss() }
                .font(Theme.label(15, weight: .bold)).foregroundStyle(Theme.accent)
        }
        .padding(24)
        .presentationDetents([.medium])
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
    }
}

// YouTube's iframe player in a web view, in privacy-enhanced mode (youtube-nocookie.com:
// no YouTube cookies unless the member plays the video). Loaded with an https base URL
// so YouTube receives a referrer (its embedded player refuses to play without one).
private struct YouTubeEmbed: UIViewRepresentable {
    let videoId: String

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        context.coordinator.web = web
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.isScrollEnabled = false
        load(web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.loadHTMLString("", baseURL: nil)   // stop audio when the sheet closes
    }

    // Leaving the app (a text comes in, switching apps, locking the phone) pauses the
    // video so it's right where they left off when they come back. Without this, the
    // app's background audio (needed for the podcast) could keep the video talking.
    @MainActor final class Coordinator: NSObject {
        weak var web: WKWebView?

        override init() {
            super.init()
            // Selector-based, so iOS drops the observer automatically with the coordinator.
            NotificationCenter.default.addObserver(
                self, selector: #selector(appDidEnterBackground),
                name: UIApplication.didEnterBackgroundNotification, object: nil)
        }

        @objc private func appDidEnterBackground() {
            web?.pauseAllMediaPlayback()
        }
    }

    private func load(_ web: WKWebView) {
        let safeId = videoId.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let html = """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
        <style>html,body{margin:0;height:100%;background:#000}
        iframe{position:absolute;inset:0;width:100%;height:100%;border:0}</style>
        </head><body>
        <iframe src="https://www.youtube-nocookie.com/embed/\(safeId)?playsinline=1&rel=0"
          allow="autoplay; encrypted-media; picture-in-picture; fullscreen" allowfullscreen></iframe>
        </body></html>
        """
        web.loadHTMLString(html, baseURL: URL(string: "https://justiceleagueok.com"))
    }
}

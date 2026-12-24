import SwiftUI

// Full player for The Bible Recap podcast (presented as a sheet from any tab).
struct RecapPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    private let player = RecapAudioPlayer.shared
    @State private var scrubbing: Double?

    var body: some View {
        VStack(spacing: 18) {
            SheetGrabber()

            if let item = player.item {
                // Centered under the handle, the same as the top of the plan reader.
                HStack(spacing: 8) {
                    Text("Day \(item.day)").font(Theme.label(16, weight: .bold)).foregroundStyle(Theme.ink)
                    Text(item.date).font(Theme.label(16, weight: .regular)).foregroundStyle(Theme.textDim)
                }
                .padding(.top, -12)

                VStack(spacing: 10) {
                    Image(systemName: "headphones")
                        .font(.system(size: 48, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 112, height: 112)
                        .background(RoundedRectangle(cornerRadius: 24).fill(Theme.ink))
                    Text("THE BIBLE RECAP")
                        .font(Theme.label(12, weight: .bold)).tracking(1.5)
                        .foregroundStyle(.black)
                        .padding(.top, 6)
                    Text(item.passages)
                        .font(Theme.label(17, weight: .bold)).foregroundStyle(Theme.accent)
                        .multilineTextAlignment(.center)
                }

                // Scrubber
                VStack(spacing: 6) {
                    Slider(value: Binding(
                        get: { scrubbing ?? player.current },
                        set: { scrubbing = $0 }),
                           in: 0...max(player.duration, 1),
                           onEditingChanged: { editing in
                               if !editing, let s = scrubbing { player.seek(to: s); scrubbing = nil }
                           })
                    .tint(Theme.accent)
                    .disabled(player.duration == 0)
                    HStack {
                        Text(Self.clock(scrubbing ?? player.current))
                        Spacer()
                        Text("-" + Self.clock(max(0, player.duration - (scrubbing ?? player.current))))
                    }
                    .font(Theme.label(12, weight: .bold).monospacedDigit())
                    .foregroundStyle(Theme.textDim)
                }
                .padding(.horizontal, 6)

                // Transport
                HStack(spacing: 44) {
                    Button { player.skip(-15) } label: {
                        Image(systemName: "gobackward.15").font(.system(size: 30, weight: .semibold))
                    }
                    .accessibilityLabel("Back 15 seconds")
                    Button { player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 72))
                    }
                    .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                    Button { player.skip(15) } label: {
                        Image(systemName: "goforward.15").font(.system(size: 30, weight: .semibold))
                    }
                    .accessibilityLabel("Forward 15 seconds")
                }
                .foregroundStyle(Theme.ink)
                .buttonStyle(.plain)

                Button { player.cycleRate() } label: {
                    Text(Self.rateLabel(player.rate))
                        .font(Theme.label(15, weight: .bold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Theme.accent.opacity(0.1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Playback speed \(Self.rateLabel(player.rate))")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .background(Theme.background.ignoresSafeArea())
        .onChange(of: player.item) { _, item in if item == nil { dismiss() } }
    }

    static func clock(_ s: Double) -> String {
        let t = Int(s.rounded(.down))
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    static func rateLabel(_ r: Float) -> String {
        r == r.rounded() ? "\(Int(r))x" : String(format: "%gx", r)
    }
}

// Compact bar above the tab bar while an episode is loaded: tap to open the player.
struct NowPlayingBar: View {
    private let player = RecapAudioPlayer.shared

    var body: some View {
        if let item = player.item {
            HStack(spacing: 12) {
                Image(systemName: "headphones")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.ink))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Day \(item.day) Recap")
                        .font(Theme.label(14, weight: .bold)).foregroundStyle(.black)
                    Text(item.passages)
                        .font(Theme.label(12, weight: .regular)).foregroundStyle(Theme.textDim)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Button { player.close() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Theme.textDim)
                        .frame(width: 32, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop and close player")
            }
            .padding(.leading, 8).padding(.trailing, 6).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 16).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line, lineWidth: 1))
            .shadow(color: Theme.ink.opacity(0.12), radius: 10, x: 0, y: 4)
            .contentShape(Rectangle())
            .onTapGesture { player.showPlayer = true }
            .padding(.horizontal, 14)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens the player")
        }
    }
}

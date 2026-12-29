import SwiftUI
import UIKit
import MermaidRender

struct FullScreenCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.12), Color.white.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "xmark")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 78, height: 78)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: Circle())
            .overlay(
                Circle()
                    .stroke(Color.white.opacity(0.16), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭")
    }
}

struct MermaidSegmentView: View {
    let source: String
    @State private var showFullScreen = false

    var body: some View {
        MermaidView(source, spacing: .compact)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                showFullScreen = true
            }
            .fullScreenCover(isPresented: $showFullScreen) {
                MermaidFullScreenView(source: source)
                    .presentationBackground(.clear)
            }
    }
}

struct MermaidFullScreenView: View {
    let source: String
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                ZoomableImageViewer(image: image) {
                    dismiss()
                }
                .ignoresSafeArea()
            } else {
                ScrollView {
                    Text(source)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                }
                .padding(.bottom, 100)
                .contentShape(Rectangle())
                .onTapGesture {
                    dismiss()
                }
            }
            VStack {
                Spacer()
                FullScreenCloseButton {
                    dismiss()
                }
                .padding(.bottom, 12)
            }
        }
        .preferredColorScheme(.dark)
        .task(id: source) {
            image = MermaidRenderer.image(
                source: source,
                theme: DiagramTheme(prefersDark: true),
                spacing: .regular
            )
        }
    }
}

struct ZoomableImageViewer: View {
    let image: UIImage
    let onTapOutside: () -> Void

    @State private var scale: CGFloat = 1
    @GestureState private var pinchScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var dragTranslation: CGSize = .zero

    private let maxScale: CGFloat = 4
    private let topInset: CGFloat = 24
    private let bottomInset: CGFloat = 112
    private let horizontalInset: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let base = baseRect(in: geo.size)
            let liveScale = clampedScale(scale * pinchScale)
            let liveOffset = CGSize(
                width: offset.width + dragTranslation.width,
                height: offset.height + dragTranslation.height
            )
            let displayed = displayedRect(base: base, scale: liveScale, offset: liveOffset)

            ZStack {
                Color.clear
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: base.width, height: base.height)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(red: 0.055, green: 0.075, blue: 0.11))
                            .shadow(color: Color.black.opacity(0.35), radius: 18, x: 0, y: 8)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .scaleEffect(liveScale)
                    .offset(liveOffset)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                SimultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .updating($dragTranslation) { value, state, _ in
                            state = value.translation
                        }
                        .onEnded { value in
                            offset = CGSize(
                                width: offset.width + value.translation.width,
                                height: offset.height + value.translation.height
                            )
                            if scale <= 1 {
                                offset = .zero
                            }
                        },
                    MagnifyGesture()
                        .updating($pinchScale) { value, state, _ in
                            state = value.magnification
                        }
                        .onEnded { value in
                            scale = clampedScale(scale * value.magnification)
                            if scale <= 1 {
                                offset = .zero
                            }
                        }
                )
            )
            .simultaneousGesture(
                SpatialTapGesture()
                    .onEnded { value in
                        if !displayed.contains(value.location) {
                            onTapOutside()
                        }
                    }
            )
        }
    }

    private func baseRect(in container: CGSize) -> CGRect {
        let availableW = max(container.width - horizontalInset * 2, 1)
        let availableH = max(container.height - topInset - bottomInset, 1)
        let imageW = max(image.size.width, 1)
        let imageH = max(image.size.height, 1)
        let ratio = min(availableW / imageW, availableH / imageH)
        let width = imageW * ratio
        let height = imageH * ratio
        return CGRect(
            x: (container.width - width) / 2,
            y: topInset + (availableH - height) / 2,
            width: width,
            height: height
        )
    }

    private func displayedRect(base: CGRect, scale: CGFloat, offset: CGSize) -> CGRect {
        let width = base.width * scale
        let height = base.height * scale
        let centerX = base.midX + offset.width
        let centerY = base.midY + offset.height
        return CGRect(x: centerX - width / 2, y: centerY - height / 2, width: width, height: height)
    }

    private func clampedScale(_ value: CGFloat) -> CGFloat {
        min(max(value, 1), maxScale)
    }
}

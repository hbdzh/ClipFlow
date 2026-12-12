import AppKit
import SwiftUI

/// Direct range handles complement the accessible numeric fields and sliders.
struct TimelineRangeControl: View {
    let duration: Int64
    @Binding var start: Int64
    @Binding var end: Int64
    let position: Int64
    let enabled: Bool
    let thumbnails: [CGImage]
    let seek: (Int64) -> Void
    @GestureState private var dragOrigin: Int64?
    private let inset: CGFloat = 13

    private func fraction(_ value: Int64) -> CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(min(max(Double(value) / Double(duration), 0), 1))
    }
    var body: some View {
        VStack(spacing: 3) {
            StudioTimeRuler(duration: duration, inset: inset)
            GeometryReader { geometry in
                let width = max(geometry.size.width - 2 * inset, 1)
                let left = fraction(start) * width + inset
                let right = fraction(end) * width + inset
                let playhead = fraction(position) * width + inset
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(0.08))
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                            guard enabled else { return }
                            let fraction = min(max((value.location.x - inset) / width, 0), 1)
                            if let us = Int64(exactly: (Double(duration) * fraction).rounded()) { seek(us) }
                        })
                        .help("点按缩略图定位，拖动两端调整区间")
                    HStack(spacing: 0) {
                        ForEach(Array(thumbnails.enumerated()), id: \.offset) { _, image in
                            Image(decorative: image, scale: 1).resizable().scaledToFill()
                                .frame(width: max(0, width / CGFloat(max(thumbnails.count, 1))), height: 58).clipped()
                        }
                    }
                    .frame(width: width, height: 58)
                    .clipped()
                    .padding(.horizontal, inset)
                    .overlay {
                        HStack(spacing: 0) {
                            Color.black.opacity(0.56).frame(width: left)
                            Spacer(minLength: 0)
                            Color.black.opacity(0.56).frame(width: max(0, geometry.size.width - right))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6)).allowsHitTesting(false)
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2)
                        .frame(width: max(0, right - left), height: 58).offset(x: left)
                        .allowsHitTesting(false)
                    handle(x: left, width: width, isStart: true)
                    handle(x: right, width: width, isStart: false)
                    Rectangle().fill(.white).frame(width: 2, height: 66)
                        .overlay(alignment: .top) { RoundedRectangle(cornerRadius: 2).fill(.white).frame(width: 9, height: 6) }
                        .shadow(color: .black.opacity(0.65), radius: 1).offset(x: playhead - 1)
                        .allowsHitTesting(false)
                }.frame(maxHeight: .infinity)
            }.frame(height: 66).coordinateSpace(name: "timelineRange")
        }.accessibilityElement(children: .contain)
    }
    private func handle(x: CGFloat, width: CGFloat, isStart: Bool) -> some View {
        RoundedRectangle(cornerRadius: 3).fill(Color.accentColor)
            .frame(width: 12, height: 58).overlay { Capsule().fill(.white).frame(width: 3, height: 20) }.contentShape(Rectangle())
            // Put both grips outside the selection, even for one-frame clips.
            .offset(x: isStart ? x - 12 : x)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("timelineRange"))
                .updating($dragOrigin) { _, origin, _ in
                    if origin == nil { origin = isStart ? start : end }
                }
                .onChanged { value in
                    guard enabled, duration > 0 else { return }
                    let initial = dragOrigin ?? (isStart ? start : end)
                    let proportion = min(max(fraction(initial) + value.translation.width / width, 0), 1)
                    guard let time = Int64(exactly: (Double(duration) * Double(proportion)).rounded()) else { return }
                    if isStart {
                        let next = min(time, max(0, end - 1))
                        if next != start { start = next }
                    } else {
                        let next = max(time, min(duration - 1, start) + 1)
                        if next != end { end = next }
                    }
                })
            .accessibilityLabel(isStart ? "拖动设置入点" : "拖动设置出点")
    }
}

struct StudioTimeRuler: View {
    let duration: Int64
    var inset: CGFloat = 0

    private func tickLabel(_ index: Int) -> String {
        // Divide before multiplying so even a maximum-length timestamp is safe.
        let value = duration / 4 * Int64(index) + duration % 4 * Int64(index) / 4
        return studioTime(value, precise: duration % 4_000_000 != 0)
    }
    var body: some View {
        GeometryReader { bounds in
            let divisions = bounds.size.width < 380 || duration >= 3_600_000_000 ? 2 : 4
            ForEach(0...divisions, id: \.self) { index in
                let x = inset + (bounds.size.width - 2 * inset) * CGFloat(index) / CGFloat(divisions)
                Text(tickLabel(index * 4 / divisions))
                    .font(.caption.monospacedDigit()).foregroundStyle(.primary.opacity(0.7))
                    .frame(width: 88, alignment: index == 0 ? .leading : index == divisions ? .trailing : .center)
                    .position(x: index == 0 ? 44 : index == divisions ? bounds.size.width - 44 : x, y: 7)
            }
            ForEach(0...16, id: \.self) { index in
                let major = index % (16 / divisions) == 0
                Rectangle().fill(.primary.opacity(major ? 0.65 : 0.3))
                    .frame(width: 1, height: major ? 5 : 3)
                    .position(x: inset + (bounds.size.width - 2 * inset) * CGFloat(index) / 16, y: major ? 20 : 21)
            }
        }.frame(height: 22)
    }
}

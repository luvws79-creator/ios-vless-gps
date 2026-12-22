import SwiftUI

/// Smooth 360-degree virtual joystick pad for nudging simulated GPS coordinates.
/// Emits normalized `(dx, dy)` vectors in `[-1, 1]` where `+y` means North (latitude+).
struct JoystickPad: View {
    let onVectorChanged: (Double, Double) -> Void

    @State private var knobOffset: CGSize = .zero
    private let outerRadius: CGFloat = 56
    private let knobRadius: CGFloat = 22

    var body: some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
                .frame(width: outerRadius * 2, height: outerRadius * 2)
                .overlay(
                    Circle()
                        .strokeBorder(.primary.opacity(0.18), lineWidth: 1.5)
                )

            // Cardinal direction guides
            VStack {
                Text("N").font(.caption2.bold()).foregroundStyle(.secondary)
                Spacer()
                Text("S").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .frame(height: outerRadius * 2 - 14)

            HStack {
                Text("W").font(.caption2.bold()).foregroundStyle(.secondary)
                Spacer()
                Text("E").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .frame(width: outerRadius * 2 - 14)

            Circle()
                .fill(Color.accentColor.gradient)
                .frame(width: knobRadius * 2, height: knobRadius * 2)
                .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
                .offset(knobOffset)
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let rawX = value.translation.width
                    let rawY = value.translation.height
                    let distance = hypot(rawX, rawY)
                    let maxTravel = outerRadius - knobRadius / 2

                    let clampedDistance = min(distance, maxTravel)
                    let angle = atan2(rawY, rawX)
                    let offsetX = cos(angle) * clampedDistance
                    let offsetY = sin(angle) * clampedDistance

                    knobOffset = CGSize(width: offsetX, height: offsetY)

                    let normX = Double(offsetX / maxTravel)
                    // Flip Y so dragging upward moves North (+latitude)
                    let normY = Double(-offsetY / maxTravel)
                    onVectorChanged(normX, normY)
                }
                .onEnded { _ in
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.72)) {
                        knobOffset = .zero
                    }
                    onVectorChanged(0, 0)
                }
        )
        .accessibilityLabel("虚拟摇杆")
        .accessibilityHint("拖动以调整模拟定位方向")
    }
}

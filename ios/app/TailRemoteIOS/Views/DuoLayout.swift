import CoreGraphics
import SwiftUI
import UIKit

/// Normalized posture computed from iOS 27.1+ ReservedRegions (`.division` / `.occlusion`)
/// and optional manual Laptop Mode override.
enum DuoPosture: Equatable {
    /// Normal flat screen (folded cover display, unfolded flat inner display, or standard iPhone/iPad).
    case flat
    /// Horizontal fold dividing the display into top (above hinge) and bottom (below hinge) panes.
    /// Ideal for setting iPhone Duo on a desk like a mini MacBook (Tabletop / Laptop mode).
    case tabletop(topHeight: CGFloat, hingeHeight: CGFloat, bottomHeight: CGFloat)
    /// Vertical fold dividing the display into left and right halves (Book posture).
    case book(leftWidth: CGFloat, hingeWidth: CGFloat, rightWidth: CGFloat)

    var isTabletop: Bool {
        if case .tabletop = self { return true }
        return false
    }
}

struct DuoLayoutMetrics: Equatable {
    let posture: DuoPosture
    let isUnfoldedWide: Bool
    let occlusionRects: [CGRect]

    /// Pure geometry resolver so iPhone Duo tabletop/book/flat calculations are 100% unit-testable.
    static func resolve(
        containerSize: CGSize,
        divisionRects: [CGRect],
        occlusionRects: [CGRect],
        autoTabletopEnabled: Bool,
        manualLaptopMode: Bool
    ) -> DuoLayoutMetrics {
        let isWide = containerSize.width >= 600

        if autoTabletopEnabled, let div = divisionRects.first(where: { $0.width > 0 || $0.height > 0 }) {
            // Horizontal crease (hinge runs left-to-right across the display)
            let isHorizontal = div.width >= div.height
            if isHorizontal {
                let topH = max(0, div.minY)
                let hingeH = max(0, div.height)
                let bottomH = max(0, containerSize.height - div.maxY)
                if topH >= 140 && bottomH >= 140 {
                    return DuoLayoutMetrics(
                        posture: .tabletop(topHeight: topH, hingeHeight: hingeH, bottomHeight: bottomH),
                        isUnfoldedWide: isWide,
                        occlusionRects: occlusionRects
                    )
                }
            } else {
                let leftW = max(0, div.minX)
                let hingeW = max(0, div.width)
                let rightW = max(0, containerSize.width - div.maxX)
                if leftW >= 180 && rightW >= 180 {
                    return DuoLayoutMetrics(
                        posture: .book(leftWidth: leftW, hingeWidth: hingeW, rightWidth: rightW),
                        isUnfoldedWide: isWide,
                        occlusionRects: occlusionRects
                    )
                }
            }
        }

        // Manual Laptop Mode (works on unfolded Duo / iPad / portrait screens even when flat)
        if manualLaptopMode && containerSize.height >= 420 {
            let topH = floor(containerSize.height * 0.54)
            let hingeH: CGFloat = 1
            let bottomH = max(0, containerSize.height - topH - hingeH)
            return DuoLayoutMetrics(
                posture: .tabletop(topHeight: topH, hingeHeight: hingeH, bottomHeight: bottomH),
                isUnfoldedWide: isWide,
                occlusionRects: occlusionRects
            )
        }

        return DuoLayoutMetrics(
            posture: .flat,
            isUnfoldedWide: isWide,
            occlusionRects: occlusionRects
        )
    }

    /// Reads iOS 27.1+ reserved regions directly from a SwiftUI GeometryProxy, gracefully falling back on older OSes.
    static func from(
        geometry: GeometryProxy,
        autoTabletopEnabled: Bool,
        manualLaptopMode: Bool
    ) -> DuoLayoutMetrics {
        var divisionRects: [CGRect] = []
        var occlusionRects: [CGRect] = []

        if #available(iOS 27.1, *) {
            divisionRects = geometry
                .reservedRegions(kind: .division)
                .filter(\.isActive)
                .map(\.frame)
            occlusionRects = geometry
                .reservedRegions(kind: .occlusion)
                .filter(\.isActive)
                .map(\.frame)
        }

        return resolve(
            containerSize: geometry.size,
            divisionRects: divisionRects,
            occlusionRects: occlusionRects,
            autoTabletopEnabled: autoTabletopEnabled,
            manualLaptopMode: manualLaptopMode
        )
    }

    /// Computes extra top inset if an active `.occlusion` region (e.g. inner under-display camera / pill)
    /// sits near the top edge, avoiding hardcoded symmetric assumptions.
    func topOcclusionClearance(baseSafeTop: CGFloat) -> CGFloat {
        var topNeeded = baseSafeTop
        for r in occlusionRects where r.minY < 80 {
            topNeeded = max(topNeeded, r.maxY + 6)
        }
        return topNeeded
    }
}

/// Live hinge telemetry snapshot backed by UIKit's `UIHingeInteraction` (iOS 27.1+).
struct DuoHingeState: Equatable {
    var available: Bool = false
    var statusLabel: String = ""
    var isPartiallyOpen: Bool = false
    var angleDegrees: Int? = nil
}

/// Zero-visual UIViewRepresentable that attaches `UIHingeInteraction` (iOS 27.1+) to observe
/// physical hinge posture changes on iPhone Duo without interfering with layout or touch events.
struct DuoHingeObserverView: UIViewRepresentable {
    @Binding var hingeState: DuoHingeState

    func makeUIView(context: Context) -> HingeObserverUIView {
        let view = HingeObserverUIView()
        view.onUpdate = { next in
            if hingeState != next {
                DispatchQueue.main.async {
                    hingeState = next
                }
            }
        }
        return view
    }

    func updateUIView(_ uiView: HingeObserverUIView, context: Context) {}
}

final class HingeObserverUIView: UIView {
    var onUpdate: ((DuoHingeState) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        installHingeInteractionIfAvailable()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func installHingeInteractionIfAvailable() {
        guard #available(iOS 27.1, *) else { return }
        let interaction = UIHingeInteraction { [weak self] _, update in
            guard let self else { return }
            guard let hinge = update.hinge else {
                self.onUpdate?(DuoHingeState())
                return
            }
            let degrees = Int((hinge.angle * 180.0 / .pi).rounded())
            let label: String
            switch hinge.status {
            case .closed: label = "已折叠"
            case .partiallyOpen: label = "半折叠 \(degrees)°"
            case .fullyOpen: label = "已展开"
            default: label = ""
            }
            self.onUpdate?(DuoHingeState(
                available: true,
                statusLabel: label,
                isPartiallyOpen: hinge.status == .partiallyOpen,
                angleDegrees: degrees
            ))
        }
        addInteraction(interaction)
    }
}

import SwiftUI

struct CalculatorView: View {
    @EnvironmentObject private var appModel: AppModel
    @StateObject private var engine = CalculatorEngine()

    private let buttonSpacing: CGFloat = 12
    private let horizontalPadding: CGFloat = 20

    var body: some View {
        GeometryReader { geometry in
            let availableWidth = geometry.size.width - horizontalPadding * 2
            let rawSize = (availableWidth - buttonSpacing * 3) / 4
            let buttonSize = max(48, min(rawSize, 88))

            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    Spacer(minLength: 12)

                    displayView
                        .padding(.horizontal, horizontalPadding)
                        .padding(.bottom, 14)

                    buttonGrid(size: buttonSize)
                        .padding(.horizontal, horizontalPadding)
                        .padding(.bottom, 10)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .background(
            CalculatorEdgeSwipeView(
                isEnabled: edgeSwipeEnabled,
                onSwipeFromLeftEdge: { appModel.enterCamera() }
            )
            .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
        .onChange(of: engine.displayText) { _, newValue in
            appModel.setCalculatorActiveInput(newValue != "0" || engine.pendingOperation != nil)
        }
        .onChange(of: engine.pendingOperation) { _, newValue in
            appModel.setCalculatorActiveInput(engine.displayText != "0" || newValue != nil)
        }
    }

    /// The left-edge swipe opens the discreet camera only from a clean, idle calculator.
    private var edgeSwipeEnabled: Bool {
        appModel.screen == .calculator
            && !appModel.isStoppingCamera
            && appModel.alert == nil
            && appModel.shareRequest == nil
            && appModel.exportProgress == nil
            && appModel.importProgress == nil
            && !appModel.isCovered
    }

    private var displayView: some View {
        Text(engine.displayText)
            .font(.system(size: 82, weight: .light))
            .monospacedDigit()
            .foregroundColor(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.26)
            .multilineTextAlignment(.trailing)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 6)
            .accessibilityLabel("显示结果 \(engine.displayText)")
            .accessibilityIdentifier("calculator.display")
    }

    // MARK: - Keypad

    private func buttonGrid(size: CGFloat) -> some View {
        VStack(spacing: buttonSpacing) {
            HStack(spacing: buttonSpacing) {
                calcButton(engine.clearButtonTitle, kind: .function, size: size) {
                    engine.clear()
                }
                calcButton("±", kind: .function, size: size) {
                    engine.toggleSign()
                }
                calcButton("%", kind: .function, size: size) {
                    engine.percent()
                }
                calcButton(
                    "÷",
                    kind: .operation,
                    size: size,
                    isActive: engine.pendingOperation == .divide
                ) {
                    engine.setOperation(.divide)
                }
            }

            HStack(spacing: buttonSpacing) {
                calcButton("7", kind: .digit, size: size) { engine.inputDigit(7) }
                calcButton("8", kind: .digit, size: size) { engine.inputDigit(8) }
                calcButton("9", kind: .digit, size: size) { engine.inputDigit(9) }
                calcButton(
                    "×",
                    kind: .operation,
                    size: size,
                    isActive: engine.pendingOperation == .multiply
                ) {
                    engine.setOperation(.multiply)
                }
            }

            HStack(spacing: buttonSpacing) {
                calcButton("4", kind: .digit, size: size) { engine.inputDigit(4) }
                calcButton("5", kind: .digit, size: size) { engine.inputDigit(5) }
                calcButton("6", kind: .digit, size: size) { engine.inputDigit(6) }
                calcButton(
                    "−",
                    kind: .operation,
                    size: size,
                    isActive: engine.pendingOperation == .subtract
                ) {
                    engine.setOperation(.subtract)
                }
            }

            HStack(spacing: buttonSpacing) {
                calcButton("1", kind: .digit, size: size) { engine.inputDigit(1) }
                calcButton("2", kind: .digit, size: size) { engine.inputDigit(2) }
                calcButton("3", kind: .digit, size: size) { engine.inputDigit(3) }
                calcButton(
                    "+",
                    kind: .operation,
                    size: size,
                    isActive: engine.pendingOperation == .add
                ) {
                    engine.setOperation(.add)
                }
            }

            HStack(spacing: buttonSpacing) {
                calcButton(
                    "0",
                    kind: .digit,
                    size: size,
                    widthMultiplier: 2
                ) {
                    engine.inputDigit(0)
                }
                calcButton(".", kind: .digit, size: size) {
                    engine.inputDecimal()
                }
                equalsButton(size: size)
            }
        }
    }

    /// Single tap calculates normally and never runs password derivation or failure
    /// backoff. A 0.35 s long press additionally offers the typed sequence to the unlock
    /// handler; wrong candidates still calculate normally, so nothing looks different.
    private func equalsButton(size: CGFloat) -> some View {
        Text("=")
            .font(.system(size: size * 0.46, weight: .regular))
            .foregroundColor(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: size, height: size)
            .background(Color(red: 1.0, green: 0.58, blue: 0.0))
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(
                ExclusiveGesture(
                    LongPressGesture(minimumDuration: 0.35, maximumDistance: 24),
                    TapGesture()
                )
                .onEnded { value in
                    switch value {
                    case .first(true):
                        engine.pressEquals { candidate in
                            appModel.attemptUnlock(with: candidate)
                        }
                    case .second(_):
                        engine.pressEquals { _ in }
                    default:
                        break
                    }
                }
            )
            .accessibilityLabel("等于")
    }

    private func calcButton(
        _ title: String,
        kind: CalculatorButtonKind,
        size: CGFloat,
        isActive: Bool = false,
        widthMultiplier: CGFloat = 1,
        action: @escaping () -> Void
    ) -> some View {
        let isWide = widthMultiplier > 1
        let width = size * widthMultiplier + (isWide ? buttonSpacing * (widthMultiplier - 1) : 0)
        let fontSize: CGFloat
        switch kind {
        case .digit:
            fontSize = size * 0.44
        case .operation:
            fontSize = size * 0.46
        case .function:
            fontSize = (title == "±" || title == "%") ? size * 0.42 : size * 0.36
        }

        return Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: kind == .function ? .medium : .regular))
                .foregroundColor(foregroundColor(for: kind, isActive: isActive))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: width, height: size)
                .background(backgroundColor(for: kind, isActive: isActive))
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(CalculatorPressStyle())
        .accessibilityLabel(accessibilityLabel(for: title))
    }

    private func backgroundColor(for kind: CalculatorButtonKind, isActive: Bool) -> Color {
        switch kind {
        case .digit:
            return Color(red: 0.20, green: 0.20, blue: 0.22)
        case .function:
            return Color(red: 0.64, green: 0.64, blue: 0.66)
        case .operation:
            return isActive ? Color.white : Color(red: 1.0, green: 0.58, blue: 0.0)
        }
    }

    private func foregroundColor(for kind: CalculatorButtonKind, isActive: Bool) -> Color {
        switch kind {
        case .digit:
            return .white
        case .function:
            return .black
        case .operation:
            return isActive ? Color(red: 1.0, green: 0.58, blue: 0.0) : .white
        }
    }

    private func accessibilityLabel(for title: String) -> String {
        switch title {
        case "÷": return "除"
        case "×": return "乘"
        case "−": return "减"
        case "+": return "加"
        case "=": return "等于"
        case "±": return "正负号"
        case "%": return "百分比"
        case ".": return "小数点"
        case "AC": return "清除"
        default: return title
        }
    }
}

private enum CalculatorButtonKind {
    case digit
    case function
    case operation
}

private struct CalculatorPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.62 : 1.0)
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Detects a swipe that starts at the screen's left edge and moves right while the
/// calculator is visible. The camera entry gesture lives here (not in the gallery):
/// a window-level `UIScreenEdgePanGestureRecognizer` keeps working alongside the
/// calculator buttons because it never cancels touches and only accepts edge starts.
private struct CalculatorEdgeSwipeView: UIViewRepresentable {
    let isEnabled: Bool
    let onSwipeFromLeftEdge: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        view.onWindowChanged = { [weak view] in
            coordinator.attach(to: view?.window)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attach(to: uiView.window)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: UIView {
        var onWindowChanged: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChanged?()
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: CalculatorEdgeSwipeView
        private weak var window: UIWindow?
        private var edgeRecognizer: UIScreenEdgePanGestureRecognizer?

        init(_ parent: CalculatorEdgeSwipeView) {
            self.parent = parent
        }

        func attach(to window: UIWindow?) {
            guard let window = window else {
                detach()
                return
            }
            if self.window === window, edgeRecognizer != nil { return }
            detach()
            let recognizer = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
            recognizer.edges = .left
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            window.addGestureRecognizer(recognizer)
            self.window = window
            edgeRecognizer = recognizer
        }

        func detach() {
            if let recognizer = edgeRecognizer {
                recognizer.delegate = nil
                recognizer.view?.removeGestureRecognizer(recognizer)
            }
            edgeRecognizer = nil
            window = nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc private func handleEdgePan(_ recognizer: UIScreenEdgePanGestureRecognizer) {
            guard recognizer.state == .ended, parent.isEnabled, let window = window else { return }
            let translation = recognizer.translation(in: window)
            let dx = translation.x
            let dy = translation.y
            guard dx >= 60, dx > abs(dy) * 1.2 else { return }
            parent.onSwipeFromLeftEdge()
        }
    }
}

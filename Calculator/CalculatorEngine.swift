import Foundation
import Combine

enum CalculatorOperation: Equatable {
    case add
    case subtract
    case multiply
    case divide
}

/// Real iOS-style calculator engine.
///
/// All arithmetic is evaluated with `Decimal`. Independently, the engine records the raw
/// key sequence of digits and operators (+ − × ÷) typed since the last boundary (`=`, C/AC,
/// or a non-password key such as `.` or %). When `=` is pressed and that sequence has a
/// candidate length (4–12 keys), it is offered to the unlock handler before the normal
/// calculation runs. This lets a six-character password mix digits and operators, for
/// example `12+34` or `1+2×3+`. Wrong candidates just produce the calculator result, with no
/// error or hint, so a bystander cannot tell the difference.
final class CalculatorEngine: ObservableObject {
    @Published private(set) var displayText: String = "0"
    @Published private(set) var isError: Bool = false
    @Published private(set) var pendingOperation: CalculatorOperation?
    @Published private(set) var isEnteringNumber: Bool = false

    private var accumulator: Decimal?
    private var lastOperation: CalculatorOperation?
    private var lastOperand: Decimal?
    private var currentValueText: String = "0"
    /// Digits typed since the current entry began, only while the entry is pure digits.
    private var pureDigits: String?
    /// Raw digit/operator key sequence since the last boundary. `""` means no keys yet;
    /// `nil` means a non-password key (decimal point, ±, %) was pressed.
    private var passwordCandidate: String? = ""
    private var hasPendingOperand = false

    private let maximumDigits = 16
    private let posixLocale = Locale(identifier: "en_US_POSIX")
    /// Non-raising decimal behavior: `NSDecimalNumber`'s default behavior raises an
    /// Objective-C exception (which Swift cannot catch) on overflow or underflow.
    private static let decimalHandler = NSDecimalNumberHandler(
        roundingMode: .plain,
        scale: 28,
        raiseOnExactness: false,
        raiseOnOverflow: false,
        raiseOnUnderflow: false,
        raiseOnDivideByZero: false
    )

    // MARK: - Button labels

    /// Shows "AC" when there is nothing to clear, otherwise "C" like the system calculator.
    var clearButtonTitle: String {
        if isError { return "AC" }
        if !isEnteringNumber, pendingOperation == nil, currentValueText == "0" {
            return "AC"
        }
        return "C"
    }

    // MARK: - Input

    func inputDigit(_ digit: Int) {
        guard (0...9).contains(digit) else { return }
        if isError { clearAll() }
        let text = String(digit)

        if !isEnteringNumber {
            if pendingOperation == nil {
                accumulator = nil
                lastOperation = nil
                lastOperand = nil
            }
            currentValueText = text
            pureDigits = text
            isEnteringNumber = true
            hasPendingOperand = true
        } else {
            let digitCount = (pureDigits ?? currentValueText).filter { $0.isNumber }.count
            guard digitCount < maximumDigits else { return }
            if currentValueText == "0" {
                currentValueText = text
            } else if currentValueText == "-0" {
                currentValueText = "-" + text
            } else {
                currentValueText += text
            }
            if let existing = pureDigits {
                pureDigits = existing + text
            } else {
                pureDigits = nil
            }
        }
        appendPasswordCharacter(text)
        updateDisplay()
    }

    func inputDecimal() {
        if isError { clearAll() }
        passwordCandidate = nil
        if !isEnteringNumber {
            if pendingOperation == nil {
                accumulator = nil
                lastOperation = nil
                lastOperand = nil
            }
            currentValueText = "0."
            pureDigits = nil
            isEnteringNumber = true
            hasPendingOperand = true
        } else if !currentValueText.contains(".") {
            currentValueText += "."
            pureDigits = nil
        }
        updateDisplay()
    }

    func toggleSign() {
        guard !isError else { return }
        passwordCandidate = nil
        if currentValueText.hasPrefix("-") {
            currentValueText.removeFirst()
        } else {
            currentValueText = "-" + currentValueText
        }
        pureDigits = nil
        hasPendingOperand = true
        updateDisplay()
    }

    func percent() {
        guard !isError else { return }
        passwordCandidate = nil
        guard let value = decimalValue(from: currentValueText) else { return }

        if pendingOperation != nil, let base = accumulator, hasPendingOperand {
            guard let product = evaluate(base, value, .multiply),
                  let result = evaluate(product, Decimal(100), .divide) else {
                setError()
                return
            }
            currentValueText = format(result)
        } else {
            guard let result = evaluate(value, Decimal(100), .divide) else {
                setError()
                return
            }
            currentValueText = format(result)
        }
        pureDigits = nil
        isEnteringNumber = false
        hasPendingOperand = true
        lastOperation = nil
        lastOperand = nil
        updateDisplay()
    }

    func setOperation(_ operation: CalculatorOperation) {
        guard !isError else { return }
        guard let value = decimalValue(from: currentValueText) else { return }

        if let pending = pendingOperation, let base = accumulator, hasPendingOperand {
            guard let result = evaluate(base, value, pending) else {
                setError()
                return
            }
            accumulator = result
            currentValueText = format(result)
        } else if pendingOperation == nil {
            accumulator = value
        }

        pendingOperation = operation
        isEnteringNumber = false
        hasPendingOperand = false
        pureDigits = nil
        lastOperation = nil
        lastOperand = nil
        appendPasswordCharacter(operationSymbol(for: operation))
        updateDisplay()
    }

    func clear() {
        if isError || clearButtonTitle == "AC" {
            clearAll()
        } else {
            currentValueText = "0"
            pureDigits = nil
            passwordCandidate = ""
            isEnteringNumber = false
            hasPendingOperand = false
            updateDisplay()
        }
    }

    func clearAll() {
        accumulator = nil
        lastOperation = nil
        lastOperand = nil
        pendingOperation = nil
        currentValueText = "0"
        pureDigits = nil
        passwordCandidate = ""
        isEnteringNumber = false
        hasPendingOperand = false
        isError = false
        updateDisplay()
    }

    // MARK: - Equals / unlock

    /// Handles `=`. A digit/operator key sequence of candidate length is offered to the
    /// unlock handler first; the normal calculation always runs so a wrong password is
    /// indistinguishable from ordinary calculator use.
    func pressEquals(unlockHandler: (String) -> Void) {
        guard !isError else {
            passwordCandidate = ""
            return
        }

        if let candidate = candidateForUnlock() {
            unlockHandler(candidate)
        }
        passwordCandidate = ""

        guard let value = decimalValue(from: currentValueText) else {
            setError()
            return
        }

        if let pending = pendingOperation, let base = accumulator {
            guard let result = evaluate(base, value, pending) else {
                setError()
                return
            }
            currentValueText = format(result)
            accumulator = nil
            pendingOperation = nil
            lastOperation = pending
            lastOperand = value
            isEnteringNumber = false
            hasPendingOperand = false
            pureDigits = nil
            updateDisplay()
            return
        }

        if pendingOperation == nil, let lastOp = lastOperation, let operand = lastOperand {
            guard let result = evaluate(value, operand, lastOp) else {
                setError()
                return
            }
            currentValueText = format(result)
            isEnteringNumber = false
            hasPendingOperand = false
            pureDigits = nil
            updateDisplay()
            return
        }

        // Plain "=" on an entry (for example a wrong password like 12+34): normalize it.
        currentValueText = format(value)
        isEnteringNumber = false
        hasPendingOperand = false
        pureDigits = nil
        lastOperation = nil
        lastOperand = nil
        accumulator = nil
        pendingOperation = nil
        updateDisplay()
    }

    // MARK: - Unlock candidate

    private func appendPasswordCharacter(_ character: String) {
        guard let existing = passwordCandidate else { return }
        let updated = existing + character
        passwordCandidate = updated.count <= PasswordPolicy.candidateMaxLength ? updated : nil
    }

    private func candidateForUnlock() -> String? {
        guard let sequence = passwordCandidate else { return nil }
        guard sequence.count >= PasswordPolicy.candidateMinLength,
              sequence.count <= PasswordPolicy.candidateMaxLength else { return nil }
        return sequence
    }

    private func operationSymbol(for operation: CalculatorOperation) -> String {
        switch operation {
        case .add: return "+"
        case .subtract: return "−"
        case .multiply: return "×"
        case .divide: return "÷"
        }
    }

    // MARK: - Math

    private func setError() {
        accumulator = nil
        lastOperation = nil
        lastOperand = nil
        pendingOperation = nil
        currentValueText = "0"
        pureDigits = nil
        passwordCandidate = ""
        isEnteringNumber = false
        hasPendingOperand = false
        isError = true
        updateDisplay()
    }

    private func evaluate(_ lhs: Decimal, _ rhs: Decimal, _ operation: CalculatorOperation) -> Decimal? {
        if operation == .divide, rhs == 0 { return nil }
        let left = NSDecimalNumber(decimal: lhs)
        let right = NSDecimalNumber(decimal: rhs)
        let raw: NSDecimalNumber
        switch operation {
        case .add:
            raw = left.adding(right, withBehavior: Self.decimalHandler)
        case .subtract:
            raw = left.subtracting(right, withBehavior: Self.decimalHandler)
        case .multiply:
            raw = left.multiplying(by: right, withBehavior: Self.decimalHandler)
        case .divide:
            raw = left.dividing(by: right, withBehavior: Self.decimalHandler)
        }
        if raw == NSDecimalNumber.notANumber { return nil }
        let value = raw.decimalValue
        if value.isNaN { return nil }
        // Keep high internal precision so chained operations such as 1 ÷ 3 × 3 stay
        // accurate; `format` rounds only the displayed value to 10 fraction digits.
        return value
    }

    private func decimalValue(from text: String) -> Decimal? {
        var cleaned = text
        while cleaned.hasSuffix(".") { cleaned.removeLast() }
        if cleaned.isEmpty || cleaned == "-" || cleaned == "-0" || cleaned == "0" {
            return Decimal(0)
        }
        return Decimal(string: cleaned, locale: posixLocale)
    }

    private func format(_ value: Decimal) -> String {
        if value == 0 { return "0" }
        let formatter = NumberFormatter()
        formatter.locale = posixLocale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.usesSignificantDigits = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 10
        let number = NSDecimalNumber(decimal: value)
        if let text = formatter.string(from: number), !text.isEmpty, text != "NaN" {
            return text
        }
        return number.stringValue
    }

    private func updateDisplay() {
        if isError {
            displayText = "Error"
        } else {
            displayText = Self.grouped(currentValueText)
        }
    }

    /// Adds thousands separators to the integer part while keeping typed decimals (and a
    /// trailing decimal point) exactly as entered.
    private static func grouped(_ text: String) -> String {
        var sign = ""
        var body = text
        if body.hasPrefix("-") {
            sign = "-"
            body.removeFirst()
        }
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let integerPart = parts.first.map(String.init) ?? ""
        let fractionPart: String? = parts.count > 1 ? String(parts[1]) : nil
        guard !integerPart.isEmpty, integerPart.allSatisfy({ $0.isNumber }) else {
            return text
        }
        let digits = Array(integerPart)
        var groupedInteger = ""
        for (index, character) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 {
                groupedInteger.append(",")
            }
            groupedInteger.append(character)
        }
        var result = sign + groupedInteger
        if let fractionPart = fractionPart {
            result += "." + fractionPart
        }
        return result
    }
}

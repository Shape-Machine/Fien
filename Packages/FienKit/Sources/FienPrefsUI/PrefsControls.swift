import SwiftUI
import FienSettings

extension SettingsStore {
    /// A binding that reads the current value and writes through `update(_:_:)` immediately.
    @MainActor
    func binding<V>(_ keyPath: WritableKeyPath<FienSettings.Settings, V>) -> Binding<V> {
        nonisolated(unsafe) let kp = keyPath
        return Binding(
            get: { self.settings[keyPath: kp] },
            set: { self.update(kp, $0) }
        )
    }
}

/// A text field that edits a local copy and commits on Return or when focus leaves, so values that
/// need parsing (lists, paths) are not rewritten mid-typing. External changes are picked up while
/// the field is not being edited.
struct CommitTextField: View {
    let title: String
    let value: String
    var prompt: String? = nil
    let commit: (String) -> Void

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, text: $text, prompt: prompt.map { Text($0) })
            .focused($focused)
            .onSubmit { commitIfChanged() }
            .onAppear { text = value }
            .onChange(of: value) { _, new in if !focused { text = new } }
            .onChange(of: focused) { _, isFocused in if !isFocused { commitIfChanged() } }
    }

    private func commitIfChanged() {
        if text != value { commit(text) }
    }
}

enum ListText {
    static func join(_ items: [String]) -> String { items.joined(separator: ", ") }

    static func split(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func ints(_ text: String) -> [Int] {
        split(text).compactMap { Int($0) }.filter { $0 > 0 }
    }
}

/// A numeric row: label, a text field and a stepper.
struct NumberRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var fractionDigits: Int = 0

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, value: clamped, format: .number.precision(.fractionLength(0...fractionDigits)))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)
                Stepper(title, value: clamped, in: range, step: step)
                    .labelsHidden()
            }
        }
    }

    private var clamped: Binding<Double> {
        Binding(
            get: { value },
            set: { value = min(max($0, range.lowerBound), range.upperBound) }
        )
    }
}

struct IntRow: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>

    var body: some View {
        NumberRow(
            title: title,
            value: Binding(get: { Double(value) }, set: { value = Int($0.rounded()) }),
            range: Double(range.lowerBound)...Double(range.upperBound)
        )
    }
}

extension PaneHeader where Trailing == EmptyView {
    init(title: String, subtitle: String?) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

/// Header shown at the top of a pane, with optional trailing buttons.
struct PaneHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.ui(.title3, weight: .semibold))
                if let subtitle {
                    Text(subtitle).font(.ui(.callout)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) { trailing() }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }
}

struct ErrorText: View {
    let message: String
    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.ui(.callout))
            .foregroundStyle(.red)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}


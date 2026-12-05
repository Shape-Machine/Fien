import AppKit
import SwiftUI

/// A small icon-style toggle used for regex / case / whole-word / in-selection options.
struct OptionToggle: View {
    enum Label {
        case text(String)
        case symbol(String)
    }

    let label: Label
    let help: String
    @Binding var isOn: Bool

    init(_ text: String, help: String, isOn: Binding<Bool>) {
        self.label = .text(text)
        self.help = help
        self._isOn = isOn
    }

    init(symbol: String, help: String, isOn: Binding<Bool>) {
        self.label = .symbol(symbol)
        self.help = help
        self._isOn = isOn
    }

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Group {
                switch label {
                case .text(let s):
                    Text(s).font(.system(size: 11, weight: .semibold, design: .monospaced))
                case .symbol(let name):
                    Image(systemName: name).font(.system(size: 11, weight: .medium))
                }
            }
            .frame(width: 22, height: 18)
            .foregroundStyle(isOn ? Color.white : Color.secondary)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(isOn ? Color.accentColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A borderless icon button.
struct IconButton: View {
    let symbol: String
    let help: String
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A compact rounded text field container.
struct FieldBox<Content: View>: View {
    var isError: Bool = false
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 4) { content }
            .padding(.leading, 6)
            .padding(.trailing, 3)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.7))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isError ? Color.red.opacity(0.8) : Color(nsColor: .separatorColor), lineWidth: 1)
            )
    }
}

@MainActor
enum FieldEditorSelection {
    /// Selects all text in the focused field editor (after SwiftUI focuses the field).
    static func selectAllSoon() {
        DispatchQueue.main.async {
            NSApp.keyWindow?.firstResponder.flatMap { $0 as? NSTextView }?.selectAll(nil)
        }
    }
}

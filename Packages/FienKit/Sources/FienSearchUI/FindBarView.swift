import SwiftUI

/// The inline find / replace bar shown at the top of the editor area.
public struct FindBarView: View {
    @Bindable var model: FindBarModel
    @FocusState private var focus: Field?

    private enum Field: Hashable { case query, replacement }

    public init(model: FindBarModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 4) {
            findRow
            if model.showReplace { replaceRow }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Floats over the editor instead of pushing text down.
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .onAppear { focusQuery() }
        .onChange(of: model.focusRequest) { focusQuery() }
        .onKeyPress(.escape) {
            model.hide()
            return .handled
        }
    }

    // MARK: Rows

    private var findRow: some View {
        HStack(spacing: 6) {
            Button {
                model.showReplace.toggle()
            } label: {
                Image(systemName: model.showReplace ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 14, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(model.showReplace ? "Hide Replace" : "Show Replace")

            FieldBox(isError: model.errorText != nil) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                TextField("Find", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .focused($focus, equals: .query)
                    .onKeyPress(.return, phases: .down) { press in handleReturn(press.modifiers, inReplace: false) }
                    .onKeyPress(.escape) { model.hide(); return .handled }
                OptionToggle(".*", help: "Regular Expression", isOn: $model.isRegex)
                OptionToggle("Aa", help: "Match Case", isOn: $model.caseSensitive)
                OptionToggle("\\b", help: "Whole Word", isOn: $model.wholeWord)
                OptionToggle(symbol: "selection.pin.in.out", help: "Find in Selection", isOn: $model.inSelection)
            }
            .frame(minWidth: 180, maxWidth: 420)

            Text(model.statusText)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(model.errorText != nil || (model.matches.isEmpty && !model.query.isEmpty && !model.isSearching) ? Color.red : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 70, alignment: .leading)
                .help(model.errorText ?? "")

            HStack(spacing: 0) {
                IconButton(symbol: "chevron.up", help: "Previous Match (⇧↩)", disabled: model.matches.isEmpty) { model.findPrevious() }
                IconButton(symbol: "chevron.down", help: "Next Match (↩)", disabled: model.matches.isEmpty) { model.findNext() }
                IconButton(symbol: "text.cursor", help: "Select All Matches (⌥↩)", disabled: model.matches.isEmpty) { model.selectAllMatches() }
            }

            Spacer(minLength: 0)

            IconButton(symbol: "xmark", help: "Close (Esc)") { model.hide() }
        }
        .frame(height: 24)
    }

    private var replaceRow: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: 14, height: 1)
            FieldBox {
                Image(systemName: "arrow.2.squarepath")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                TextField(model.isRegex ? "Replace ($1, \\n)" : "Replace", text: $model.replacement)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .focused($focus, equals: .replacement)
                    .onKeyPress(.return, phases: .down) { press in handleReturn(press.modifiers, inReplace: true) }
                    .onKeyPress(.escape) { model.hide(); return .handled }
            }
            .frame(minWidth: 180, maxWidth: 420)

            Button("Replace") { model.replaceCurrent() }
                .controlSize(.small)
                .disabled(model.matches.isEmpty)
                .help("Replace (↩ in the replace field)")
            Button("All") { model.replaceAll() }
                .controlSize(.small)
                .disabled(model.matches.isEmpty)
                .help("Replace All (⌘⌥↩)")
            Spacer(minLength: 0)
        }
        .frame(height: 24)
    }

    // MARK: Keys

    private func handleReturn(_ modifiers: EventModifiers, inReplace: Bool) -> KeyPress.Result {
        if modifiers.contains(.command) && modifiers.contains(.option) {
            model.replaceAll()
        } else if modifiers.contains(.option) {
            model.selectAllMatches()
        } else if modifiers.contains(.shift) {
            model.findPrevious()
        } else if inReplace {
            model.replaceCurrent()
        } else {
            model.findNext()
        }
        return .handled
    }

    private func focusQuery() {
        guard model.isVisible else { return }
        focus = .query
        FieldEditorSelection.selectAllSoon()
    }
}

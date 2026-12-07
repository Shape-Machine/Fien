import SwiftUI
import FienTheme
import FienSearch

/// Project-wide find / replace panel, for a bottom panel or a sidebar.
public struct ProjectSearchView: View {
    @Bindable var model: ProjectSearchModel
    @FocusState private var focus: Field?
    @State private var showReplace = false
    @State private var showFilters = false
    @State private var collapsed: Set<String> = []
    @State private var confirmReplace = false
    @State private var replaceError: String?
    @State private var replacing = false
    @State private var showReplaceFailures = false

    private enum Field: Hashable { case query, replacement, include, exclude }

    public init(model: ProjectSearchModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            controls
                .padding(8)
            Divider()
            resultsList
        }
        .onAppear { focusQuery() }
        .onChange(of: model.focusRequest) { focusQuery() }
        .onChange(of: model.isRegex) { rerunIfNeeded() }
        .onChange(of: model.caseSensitive) { rerunIfNeeded() }
        .onChange(of: model.wholeWord) { rerunIfNeeded() }
        .alert(model.replaceConfirmationTitle, isPresented: $confirmReplace) {
            Button("Replace all", role: .destructive) { performReplace() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.replaceConfirmationMessage)
        }
        .alert("Can’t replace", isPresented: Binding(get: { replaceError != nil }, set: { if !$0 { replaceError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(replaceError ?? "")
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Button {
                    showReplace.toggle()
                } label: {
                    Image(systemName: showReplace ? "chevron.down" : "chevron.right")
                        .font(.ui(10, weight: .semibold))
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(showReplace ? "Hide replace" : "Show replace")

                FieldBox(isError: model.errorText != nil) {
                    TextField("Search", text: $model.query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .focused($focus, equals: .query)
                        .onSubmit { model.run() }
                        .onKeyPress(.escape) {
                            if model.isSearching { model.cancel(); return .handled }
                            return .ignored
                        }
                    OptionToggle(".*", help: "Regular expression", isOn: $model.isRegex)
                    OptionToggle("Aa", help: "Match case", isOn: $model.caseSensitive)
                    OptionToggle("\\b", help: "Whole word", isOn: $model.wholeWord)
                }
                Button {
                    showFilters.toggle()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.ui(11, weight: .semibold))
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(showFilters || hasFilters ? Color.accentColor : Color.secondary)
                .help("Files to include or exclude")
            }

            if showReplace {
                HStack(spacing: 4) {
                    Color.clear.frame(width: 14, height: 1)
                    FieldBox {
                        TextField(model.isRegex ? "Replace ($1, $2…)" : "Replace", text: $model.replacement)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .focused($focus, equals: .replacement)
                    }
                    Button {
                        confirmReplace = true
                    } label: {
                        Image(systemName: "arrow.2.squarepath")
                            .font(.ui(11, weight: .medium))
                            .frame(width: 20, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!model.canReplaceAll || replacing)
                    .help("Replace all")
                }
            }

            if showFilters {
                VStack(alignment: .leading, spacing: 4) {
                    filterField("Files to include (e.g. *.swift, src/**)", text: $model.includeGlobs, field: .include)
                    filterField("Files to exclude", text: $model.excludeGlobs, field: .exclude)
                }
                .padding(.leading, 18)
            }

            HStack(spacing: 6) {
                if model.isSearching {
                    ProgressView().controlSize(.mini)
                }
                Text(model.summary)
                    .font(.ui(11).monospacedDigit())
                    .foregroundStyle(model.errorText != nil ? Color.red : Color.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if !model.results.isEmpty {
                    Button(allCollapsed ? "Expand all" : "Collapse all") {
                        if allCollapsed { collapsed.removeAll() } else { collapsed = Set(model.results.map(\.relativePath)) }
                    }
                    .buttonStyle(.link)
                    .font(.ui(11))
                }
            }
            .padding(.leading, 18)

            if let status = model.lastReplaceStatus {
                let failed = !model.lastReplaceFailures.isEmpty
                Button {
                    if failed { showReplaceFailures = true }
                } label: {
                    Label(status, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.ui(11).monospacedDigit())
                        .foregroundStyle(failed ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(.plain)
                .help(failed ? model.lastReplaceFailureDetails : status)
                .padding(.leading, 18)
                .alert("Can’t change some files", isPresented: $showReplaceFailures) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(model.lastReplaceFailureDetails)
                }
            }
        }
    }

    private func filterField(_ prompt: String, text: Binding<String>, field: Field) -> some View {
        FieldBox {
            TextField(prompt, text: text)
                .textFieldStyle(.plain)
                .font(.ui(12))
                .focused($focus, equals: field)
                .onSubmit { model.run() }
        }
    }

    private var hasFilters: Bool {
        !model.includeGlobs.trimmingCharacters(in: .whitespaces).isEmpty || !model.excludeGlobs.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var allCollapsed: Bool {
        !model.results.isEmpty && collapsed.count >= model.results.count
            && model.results.allSatisfy { collapsed.contains($0.relativePath) }
    }

    // MARK: Results

    private enum Row: Identifiable {
        case file(index: Int)
        case line(file: Int, match: Int)

        var id: String {
            switch self {
            case .file(let i): return "f\(i)"
            case .line(let f, let m): return "l\(f):\(m)"
            }
        }
    }

    private var rows: [Row] {
        var out: [Row] = []
        out.reserveCapacity(model.results.count + model.matchCount)
        for (fi, r) in model.results.enumerated() {
            out.append(.file(index: fi))
            if !collapsed.contains(r.relativePath) {
                for mi in r.matches.indices { out.append(.line(file: fi, match: mi)) }
            }
        }
        return out
    }

    @ViewBuilder
    private var resultsList: some View {
        if model.results.isEmpty {
            VStack {
                Spacer()
                if model.isCapped || model.isSearching || model.query.isEmpty {
                    EmptyView()
                } else if !model.summary.isEmpty && model.errorText == nil {
                    Text("No results").foregroundStyle(.secondary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            let results = model.results
            List {
                if model.isCapped {
                    Label("Showing the first \(ProjectSearchModel.displayMatchLimit.formatted()) results. Refine the search to see more.",
                          systemImage: "exclamationmark.triangle")
                        .font(.ui(11))
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    switch row {
                    case .file(let fi):
                        FileRow(result: results[fi], isCollapsed: collapsed.contains(results[fi].relativePath)) {
                            let key = results[fi].relativePath
                            if collapsed.contains(key) { collapsed.remove(key) } else { collapsed.insert(key) }
                        }
                    case .line(let fi, let mi):
                        let r = results[fi]
                        LineRow(match: r.matches[mi])
                            .contentShape(Rectangle())
                            .onTapGesture { model.open(r, match: r.matches[mi]) }
                    }
                }
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 18)
        }
    }

    // MARK: Actions

    private func rerunIfNeeded() {
        if !model.query.isEmpty && (model.lastOptions != nil || model.isSearching) { model.run() }
    }

    private func performReplace() {
        replacing = true
        Task {
            defer { replacing = false }
            do {
                _ = try await model.replaceAll()
                var message = model.lastReplaceStatus ?? ""
                let skipped = model.lastReplaceSkippedFiles
                if skipped > 0 {
                    message += " — skipped \(skipped.formatted()) UTF-16 \(skipped == 1 ? "file" : "files") (open \(skipped == 1 ? "it" : "them") to replace in the editor)"
                }
                model.workspace.statusMessage = message
            } catch {
                replaceError = ProjectSearchModel.message(for: error)
            }
        }
    }

    private func focusQuery() {
        focus = .query
        FieldEditorSelection.selectAllSoon()
    }
}

// MARK: - Rows

private struct FileRow: View {
    let result: FileSearchResult
    let isCollapsed: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                .font(.ui(9, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 12)
            Image(systemName: "doc.text")
                .font(.ui(11))
                .foregroundStyle(.secondary)
            Text(fileName)
                .font(.ui(12, weight: .semibold))
                .lineLimit(1)
            Text(directory)
                .font(.ui(11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 4)
            Text(result.matches.count.formatted())
                .font(.ui(10, weight: .medium).monospacedDigit())
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.secondary.opacity(0.18)))
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .help(result.relativePath)
    }

    private var fileName: String {
        result.relativePath.split(separator: "/").last.map(String.init) ?? result.relativePath
    }

    private var directory: String {
        guard let slash = result.relativePath.lastIndex(of: "/") else { return "" }
        return String(result.relativePath[..<slash])
    }
}

private struct LineRow: View {
    let match: LineMatch

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(match.lineNumber + 1)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(minWidth: 36, alignment: .trailing)
            Text(Self.highlighted(match))
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.leading, 12)
    }

    /// The line text (leading whitespace trimmed) with matches highlighted.
    static func highlighted(_ match: LineMatch) -> AttributedString {
        let text = match.lineText
        let utf16 = Array(text.utf16)
        var lead = 0
        while lead < utf16.count, utf16[lead] == 0x20 || utf16[lead] == 0x09 { lead += 1 }
        // Keep a little context before the first match if trimming would hide it.
        if let first = match.utf16Ranges.first, first.lowerBound < lead { lead = first.lowerBound }
        let startIndex = String.Index(utf16Offset: lead, in: text)
        let display = String(text[startIndex...])
        var attr = AttributedString(display)
        let displayCount = display.utf16.count
        for r in match.utf16Ranges {
            let lo = r.lowerBound - lead, hi = r.upperBound - lead
            guard lo >= 0, hi <= displayCount, lo < hi else { continue }
            let sLo = String.Index(utf16Offset: lo, in: display)
            let sHi = String.Index(utf16Offset: hi, in: display)
            guard let aLo = AttributedString.Index(sLo, within: attr),
                  let aHi = AttributedString.Index(sHi, within: attr) else { continue }
            attr[aLo..<aHi].backgroundColor = Color.yellow.opacity(0.45)
            attr[aLo..<aHi].font = .system(size: 12, weight: .bold, design: .monospaced)
        }
        return attr
    }
}

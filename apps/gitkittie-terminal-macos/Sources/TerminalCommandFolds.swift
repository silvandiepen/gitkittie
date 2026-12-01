import SwiftTerm
import SwiftUI

@MainActor
@Observable final class TerminalCommandFolds {
    static let preferenceKey = "terminal.collapseCommandOutput"

    struct Block: Hashable {
        let line: ObjectIdentifier
        let title: String
    }

    enum Row: Identifiable, Equatable {
        enum ID: Hashable {
            case text(Int)
            case block(Block)
        }

        case text(Int, String)
        case block(Block, expanded: Bool)

        var id: ID {
            switch self {
            case .text(let index, _): .text(index)
            case .block(let block, _): .block(block)
            }
        }
    }

    struct Layout: Equatable {
        let rows: [Row]
        let rowHeight: CGFloat
        let bottom: CGFloat
    }

    private(set) var layout: Layout?
    private var expanded: Set<Block> = []
    @ObservationIgnored private weak var view: RemoteTerminalView?

    func update(from view: RemoteTerminalView, enabled: Bool) {
        self.view = enabled ? view : nil
        guard enabled, view.bounds.width > 0 else {
            if layout != nil { layout = nil }
            if !expanded.isEmpty { expanded = [] }
            return
        }

        let terminal = view.getTerminal()
        guard terminal.rows > 0 else { return }
        let height = view.getOptimalFrameSize().height / CGFloat(terminal.rows)
        guard height > 0 else { return }
        let top = terminal.getTopVisibleRow()
        #if os(macOS)
        let origin: CGFloat = 0
        #else
        let origin = CGFloat(top) * height - view.contentOffset.y
        #endif
        let showsCursor = !view.canScroll || view.scrollPosition >= 1
        let protectedLine = showsCursor ? min(terminal.rows, terminal.getCursorLocation().y) : terminal.rows
        let start = max(0, top - terminal.rows * 2)
        let source = (start..<(top + terminal.rows)).map { terminal.bufferLine(atRow: $0) }
        let lines = source.map {
            TerminalCommandOutput.Line(text: $0?.translateToString(trimRight: true) ?? "", wrapped: $0?.isWrapped == true)
        }
        let blocks = TerminalCommandOutput.blocks(in: lines).compactMap { output -> (Range<Int>, Block)? in
            guard let line = source[output.rows.lowerBound], output.rows.upperBound + start <= top + protectedLine else {
                return nil
            }
            return (output.rows, Block(line: ObjectIdentifier(line), title: output.title))
        }
        expanded.formIntersection(blocks.map { $0.1 })
        guard let last = blocks.last(where: { $0.0.upperBound + start > top }) else {
            if layout != nil { layout = nil }
            return
        }

        let blocksAtRow = Dictionary(uniqueKeysWithValues: blocks.map { ($0.0.lowerBound, ($0.0, $0.1)) })
        let end = last.0.upperBound
        var rows: [Row] = []
        var index = 0
        while index < end {
            if let (range, block) = blocksAtRow[index] {
                let open = expanded.contains(block)
                rows.append(.block(block, expanded: open))
                if open {
                    rows += range.dropFirst().map { .text(start + $0, lines[$0].text) }
                }
                index = range.upperBound
            } else {
                rows.append(.text(start + index, lines[index].text))
                index += 1
            }
        }
        // Anchor the compact output immediately above the native terminal rows below it.
        // Fill space gained by folding with older rows from the same live buffer.
        let visibleCount = end + start - top
        let current = Layout(rows: Array(rows.suffix(visibleCount)), rowHeight: height,
                             bottom: origin + CGFloat(visibleCount) * height)
        if current != layout { layout = current }
    }

    func toggle(_ block: Block) {
        if expanded.contains(block) { expanded.remove(block) }
        else { expanded.insert(block) }
        if let view { update(from: view, enabled: true) }
    }
}

struct TerminalCommandFoldOverlay: View {
    let folds: TerminalCommandFolds
    let fontSize: Int

    var body: some View {
        GeometryReader { proxy in
            if let layout = folds.layout, layout.bottom > 0 {
                background
                    .frame(width: proxy.size.width, height: layout.bottom)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(layout.rows) { row in
                        switch row {
                        case .text(_, let text):
                            Text(verbatim: text.isEmpty ? " " : text)
                                .lineLimit(1)
                                .frame(width: proxy.size.width, height: layout.rowHeight, alignment: .leading)
                                .allowsHitTesting(false)
                        case .block(let block, let expanded):
                            Button { folds.toggle(block) } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 8, weight: .semibold))
                                        .accessibilityHidden(true)
                                    Text(verbatim: block.title).lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .frame(width: proxy.size.width, height: layout.rowHeight, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(block.title)
                            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                            .accessibilityHint(expanded ? "Collapse command details" : "Expand command details")
                        }
                    }
                }
                .font(.system(size: CGFloat(fontSize), design: .monospaced))
                .offset(y: layout.bottom - CGFloat(layout.rows.count) * layout.rowHeight)
            }
        }
        .clipped()
    }

    private var background: SwiftUI.Color {
        #if os(macOS)
        TerminalChrome.background
        #else
        MobileTerminalTheme.background
        #endif
    }
}

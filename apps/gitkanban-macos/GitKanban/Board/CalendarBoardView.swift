import GitKanbanKit
import GitKittieKit
import SwiftUI

/// The board as a calendar: each task on the day it is due, in one column of weeks that
/// scrolls on through the months (GITKITTIE-113). The title names the month on screen; the
/// arrows and Today jump by month. Tasks without a due date are counted, not shown.
///
/// It used to be one month sized to fill the window, so a scroll had nothing to move and the
/// only way on was the arrows.
struct CalendarBoardView: View {
    @Environment(AppModel.self) private var model
    let columns: [Column]
    /// The week at the top of the screen.
    @State private var topWeek: Date?
    @State private var selectedDay = Calendar.current.startOfDay(for: Date())
    @State private var weekOnly = false
    @State private var hidesDone = false
    @State private var createForDay: Date?

    private var calendar: Calendar { Calendar.current }

    /// The weeks shown, rows at a fixed height so the lazy column can place them without
    /// drawing them first.
    private static let spacing: CGFloat = 6
    private static let weeksOnScreen: CGFloat = 5
    private static let minimumRowHeight: CGFloat = 104

    var body: some View {
        // `topWeek` is only handed on here, never read: the week at the top changes all the
        // time while scrolling, and reading it would rebuild every week on screen each time.
        let content = CalendarContent(columns: columns, config: model.board?.config ?? EffectiveConfig(), hidesDone: hidesDone)
        let span = BoardCalendar(dueDays: content.byDay.keys)
        VStack(spacing: 10) {
            CalendarHeader(span: span, topWeek: $topWeek, without: content.withoutDue,
                           weekOnly: $weekOnly, hidesDone: $hidesDone, selectedDay: $selectedDay)
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: Self.spacing) {
                    HStack(spacing: Self.spacing) {
                        ForEach(weekdayNames, id: \.self) { name in
                            Text(name).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 6)
                        }
                    }
                    GeometryReader { geo in
                        let visibleRowCount = weekOnly ? CGFloat(1) : Self.weeksOnScreen
                        let rowHeight = max((geo.size.height - (visibleRowCount - 1) * Self.spacing) / visibleRowCount, Self.minimumRowHeight)
                        ScrollView {
                            LazyVStack(spacing: Self.spacing) {
                                ForEach(weekOnly ? [span.week(of: selectedDay)].compactMap { $0 } : span.weeks, id: \.self) { week in
                                    CalendarWeekRow(days: span.days(of: week), content: content, height: rowHeight,
                                        showsDetails: weekOnly,
                                        selectedDay: $selectedDay, createForDay: { createForDay = $0 },
                                        moveCard: { id, day in
                                            if let card = columns.flatMap(\.cards).first(where: { $0.fields.id == id }) {
                                                Task { await model.setDueDate(CardDates.day(day), for: card) }
                                            }
                                        })
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .scrollPosition(id: $topWeek, anchor: .top)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Unscheduled").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(content.undated) { item in CalendarTaskChip(item: item).draggable(item.card.fields.id) }
                        }
                    }
                }
                .frame(width: 190)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 12)
        // Opens on this month.
        .onAppear { if topWeek == nil { topWeek = span.topWeek(forMonthOf: Date()) } }
        .onChange(of: selectedDay) { _, day in if let week = span.week(of: day) { topWeek = week } }
        .sheet(isPresented: Binding(get: { createForDay != nil }, set: { if !$0 { createForDay = nil } })) {
            if let day = createForDay {
                let lanes = model.board?.config.lanes.filter { !$0.folder.isEmpty } ?? []
                if let lane = lanes.first(where: { !$0.isBacklog && $0.terminal != true }) ?? lanes.first {
                    NewTaskSheet(lane: lane, initialDueDate: day).environment(model)
                }
            }
        }
    }

    private var weekdayNames: [String] {
        let names = calendar.shortStandaloneWeekdaySymbols
        let start = calendar.firstWeekday - 1
        return Array(names[start...] + names[..<start])
    }
}

/// The month on screen, how many tasks have no day, and the month and Today buttons.
private struct CalendarHeader: View {
    let span: BoardCalendar
    @Binding var topWeek: Date?
    let without: Int
    @Binding var weekOnly: Bool
    @Binding var hidesDone: Bool
    @Binding var selectedDay: Date

    private var top: Date { topWeek ?? span.topWeek(forMonthOf: Date()) ?? Date() }

    var body: some View {
        let month = span.month(atTop: top)
        HStack(spacing: 10) {
            Text(month.formatted(.dateTime.month(.wide).year())).font(.title3.weight(.semibold))
            Spacer()
            if without > 0 {
                Text("\(without) task\(without == 1 ? "" : "s") without a due date")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Week", isOn: $weekOnly).labelsHidden().help("Show one week")
            Toggle("Hide done", isOn: $hidesDone).labelsHidden().help("Hide completed tasks")
            Button { go(-1) } label: { Image(systemName: "chevron.left") }
                .help(weekOnly ? "Previous week" : "Previous month")
                .accessibilityLabel(weekOnly ? "Previous week" : "Previous month")
            Button("Today") {
                withAnimation(.snappy) {
                    selectedDay = Calendar.current.startOfDay(for: Date())
                    topWeek = span.topWeek(forMonthOf: Date())
                }
            }
                .help("Go to today")
            Button { go(1) } label: { Image(systemName: "chevron.right") }
                .help(weekOnly ? "Next week" : "Next month")
                .accessibilityLabel(weekOnly ? "Next week" : "Next month")
        }
    }

    private func go(_ months: Int) {
        if weekOnly {
            guard let selected = Calendar.current.date(byAdding: .weekOfYear, value: months, to: selectedDay) else { return }
            withAnimation(.snappy) { selectedDay = selected; topWeek = span.week(of: selected) }
            return
        }
        guard let next = span.topWeek(stepping: months, from: top), span.weeks.contains(next) else { return }
        withAnimation(.snappy) { topWeek = next }
    }
}

/// The board's tasks by the day they are due, worked out once per drawing of the calendar
/// rather than once per day cell.
private struct CalendarContent {
    struct Item: Identifiable {
        let card: Card
        let laneName: String
        let color: Color
        let priority: String
        let assignee: String
        let isDone: Bool
        let isOverdue: Bool
        var id: String { card.id }
    }

    /// Tasks by the day they are due (`yyyy-MM-dd`).
    let byDay: [String: [Item]]
    let withoutDue: Int
    let undated: [Item]

    init(columns: [Column], config: EffectiveConfig, hidesDone: Bool = false) {
        var byDay: [String: [Item]] = [:]
        var undated: [Item] = []
        var without = 0
        for column in columns {
            let color = laneColor(column.lane, config)
            for card in column.cards {
                if hidesDone && column.lane.terminal == true { continue }
                let dueDay = card.fields.due.flatMap(CardDates.date).map(CardDates.day) ?? "9999"
                let priority = config.priorities.first(where: { $0.id == card.fields.priority })?.name ?? card.fields.priority ?? "No priority"
                let assignee = config.users.first(where: { $0.id == card.fields.assignee })?.name ?? card.fields.assignee ?? "Unassigned"
                let item = Item(card: card, laneName: column.lane.name, color: color,
                                priority: priority, assignee: assignee,
                                isDone: column.lane.terminal == true,
                                isOverdue: column.lane.terminal != true && dueDay < CardDates.day(Date()))
                // A due date written with a time still lands on its day.
                guard let due = card.fields.due.flatMap(CardDates.date).map(CardDates.day) else { without += 1; undated.append(item); continue }
                byDay[due, default: []].append(item)
            }
        }
        self.byDay = byDay
        self.withoutDue = without
        self.undated = undated
    }
}

/// One week: seven days side by side.
private struct CalendarWeekRow: View {
    let days: [Date]
    let content: CalendarContent
    let height: CGFloat
    let showsDetails: Bool
    @Binding var selectedDay: Date
    let createForDay: (Date) -> Void
    let moveCard: (String, Date) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(days, id: \.self) { day in
                CalendarDayCell(day: day, tasks: content.byDay[CardDates.day(day)] ?? [], height: height,
                                selectedDay: $selectedDay, createForDay: createForDay, moveCard: moveCard,
                                showsDetails: showsDetails)
            }
        }
        .frame(height: height)
    }
}

/// One day: its number (and the month's name on the 1st), and the tasks due that day, as
/// many as fit; the rest behind "N more".
private struct CalendarDayCell: View {
    let day: Date
    let tasks: [CalendarContent.Item]
    let height: CGFloat
    @State private var showsAll = false
    @Binding var selectedDay: Date
    let createForDay: (Date) -> Void
    let moveCard: (String, Date) -> Void
    let showsDetails: Bool

    private var calendar: Calendar { Calendar.current }
    /// Rows that fit under the day's number, one kept for "N more" when they do not all fit.
    private var fitting: Int {
        let rows = max(Int((height - 34) / 22), 1)
        return tasks.count > rows ? rows - 1 : rows
    }

    var body: some View {
        let dayNumber = calendar.component(.day, from: day)
        let isToday = calendar.isDateInToday(day)
        // Months alternate in shade, so where one ends is plain while scrolling.
        let isEvenMonth = calendar.component(.month, from: day) % 2 == 0
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("\(dayNumber)")
                    .font(.caption.weight(isToday || dayNumber == 1 ? .bold : .regular))
                    .foregroundStyle(isToday ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .frame(minWidth: 20, minHeight: 20)
                    .background(isToday ? Color.accentColor : .clear, in: Circle())
                if dayNumber == 1 {
                    Text(day.formatted(.dateTime.month(.abbreviated)))
                        .font(.caption.weight(.bold))
                }
            }
            ForEach(tasks.prefix(fitting)) { item in CalendarTaskChip(item: item, showsDetails: showsDetails) }
            if tasks.count > fitting {
                Button("\(tasks.count - fitting) more") { showsAll = true }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.leading, 6)
                    .popover(isPresented: $showsAll, arrowEdge: .trailing) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(day.formatted(.dateTime.weekday(.wide).month().day())).font(.headline).padding(.bottom, 4)
                            ForEach(tasks) { item in CalendarTaskChip(item: item, showsDetails: showsDetails) }
                        }
                        .padding(12)
                        .frame(width: 280)
                    }
            }
            Spacer(minLength: 0)
        }
        .padding(6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(selectedDay == calendar.startOfDay(for: day)
                    ? Color.accentColor.opacity(0.08)
                    : Theme.panel.opacity(isEvenMonth ? 1 : 0.6), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.stroke))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(day.formatted(.dateTime.weekday(.wide).month().day()))
        .onTapGesture(count: 2) { selectedDay = calendar.startOfDay(for: day); createForDay(day) }
        .onTapGesture { selectedDay = calendar.startOfDay(for: day) }
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first else { return false }
            moveCard(id, day); return true
        }
        .focusable()
        .onMoveCommand { direction in
            let delta: Int
            switch direction { case .left: delta = -1; case .right: delta = 1; case .up: delta = -7; case .down: delta = 7; @unknown default: return }
            selectedDay = calendar.date(byAdding: .day, value: delta, to: selectedDay) ?? selectedDay
        }
        .onKeyPress(.return) { createForDay(selectedDay); return .handled }
        .onKeyPress("t") { selectedDay = calendar.startOfDay(for: Date()); return .handled }
    }
}

/// A task in a day: its lane's colour and its title. Its own view, so choosing a task redraws
/// the chips and not every day around them.
private struct CalendarTaskChip: View {
    @Environment(AppModel.self) private var model
    let item: CalendarContent.Item
    var showsDetails = false

    var body: some View {
        let isSelected = model.selectedCard?.id == item.card.id
        Button { model.selectedCard = item.card } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle().fill(item.isOverdue ? Color.red : item.color).frame(width: 6, height: 6)
                    Text(item.card.fields.title.isEmpty ? item.card.fields.id : item.card.fields.title)
                        .font(.caption).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                if showsDetails {
                    Text("\(item.laneName) · \(item.priority) · \(item.assignee)")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(isSelected ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .draggable(item.card.fields.id)
        .opacity(item.isDone ? 0.48 : 1)
        .contextMenu { cardMenu(item.card, model: model) }
        .help("\(item.card.fields.title) · \(item.laneName)")
    }
}

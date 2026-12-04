import SwiftUI
import SwiftData
import MarkdownEngine
import AppKit

/// 创建 / 编辑任务的统一编辑器:单个 markdown 文本域,第一行为标题,其余为备注。
/// 第一行可用自然语言 token(如「明天 !高 #工作」)设置截止/优先级/标签/重复;
/// 编辑态缺省即保留(不通过删 token 清除)。⌘↩ 保存 / esc 取消。
struct TaskEditorView: View {
    enum Mode {
        case create(columnID: UUID?)
        case edit(TodoTask)
    }

    let mode: Mode
    let onClose: () -> Void

    @Environment(\.modelContext) private var context
    private var todoStore: TodoStore { TodoStore(context: context) }
    private var boardStore: BoardStore { BoardStore(context: context) }
    private var tagStore: TagStore { TagStore(context: context) }
    private let scheduler = ReminderScheduler()

    @State private var text: String
    @State private var priority: Priority
    @State private var selectedTags: [String]
    @State private var columnID: UUID?
    @State private var showingStatusPicker = false
    @State private var showingTimePicker = false
    @State private var showingExpandMenu = false
    @State private var deadline: Date?
    @State private var startDate: Date?
    @State private var expandPrompt: AIPrompt?
    private let base: ParsedInput

    @Query(sort: \BoardColumn.order) private var columns: [BoardColumn]
    @Query private var allTasks: [TodoTask]
    @Query(sort: \Tag.order) private var tagEntities: [Tag]

    init(mode: Mode, onClose: @escaping () -> Void) {
        self.mode = mode
        self.onClose = onClose
        switch mode {
        case .create(let columnID):
            _text = State(initialValue: "")
            var b = ParsedInput()
            b.priority = AppSettings.defaultPriority
            base = b
            _priority = State(initialValue: AppSettings.defaultPriority)
            _selectedTags = State(initialValue: [])
            _columnID = State(initialValue: columnID)
            _deadline = State(initialValue: nil)
            _startDate = State(initialValue: nil)
        case .edit(let task):
            _text = State(initialValue: task.notes.isEmpty ? task.title : task.title + "\n" + task.notes)
            var b = ParsedInput()
            b.deadline = task.deadline
            b.priority = task.priority
            b.tags = task.tags
            b.recurrence = task.recurrence
            b.urgencyOverride = task.urgencyOverride
            base = b
            _priority = State(initialValue: task.priority)
            _selectedTags = State(initialValue: task.tags)
            _columnID = State(initialValue: task.columnID)
            _deadline = State(initialValue: task.deadline)
            _startDate = State(initialValue: task.startDate)
        }
    }

    private var allTags: [String] {
        tagEntities.map(\.name)
    }

    private var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }

    /// 编辑态下被编辑的任务;新建为 nil。
    private var editingTask: TodoTask? {
        if case .edit(let task) = mode { return task }
        return nil
    }

    private var resolved: (fields: ParsedInput, notes: String) {
        CaptureDraft.resolve(text: text, base: base, now: .now)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                let headerTitle = resolved.fields.title.trimmingCharacters(in: .whitespaces)
                Text(headerTitle.isEmpty ? (isEditing ? "编辑任务" : "新建任务") : headerTitle)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if AppSettings.aiConfigured {
                    let singleTaskPrompts = AIPromptStore.load().filter { $0.shape == .singleTask }
                    let titleEmpty = resolved.fields.title.trimmingCharacters(in: .whitespaces).isEmpty
                    if singleTaskPrompts.count == 1, let only = singleTaskPrompts.first {
                        // 单个提示词:直接按钮,点击即触发,不再套一层 Menu。
                        Button { expandPrompt = only } label: { sparklesIcon }
                            .buttonStyle(.plain)
                            .disabled(titleEmpty)
                    } else if !singleTaskPrompts.isEmpty {
                        // 多个提示词:noir 风格 popover(与状态/标签选择一致),不用原生 Menu。
                        Button { showingExpandMenu = true } label: { sparklesIcon }
                            .buttonStyle(.plain)
                            .disabled(titleEmpty)
                            .popover(isPresented: $showingExpandMenu, arrowEdge: .bottom) {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(singleTaskPrompts) { p in
                                        expandPromptRow(p.name) { expandPrompt = p }
                                    }
                                }
                                .padding(8)
                                .frame(width: 180)
                                .background(Theme.panelBottom)
                                .preferredColorScheme(.dark)
                            }
                    }
                }
            }

            TokenStrip(fields: resolved.fields)

            // 编辑即样式:所见即所得,无编辑/预览切换。
            NativeTextViewWrapper(text: $text, configuration: SharedMarkdown.editorConfig, fontSize: 13)
            .frame(minHeight: 160, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                    .fill(Theme.surfaceSubtle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                    .stroke(Theme.strokeStrong, lineWidth: 0.7)
            )

            controls

            HStack {
                if isEditing {
                    Button { deleteTask() } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.priority(.high))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Text("第一行为标题 · ⌘↩ 保存 · esc 取消")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.86)
                Spacer()
                Button("取消") { onClose() }
                    .buttonStyle(NoirPillButtonStyle())
                    .keyboardShortcut(.cancelAction)   // esc(原由编辑器内部处理,现移到按钮)
                Button("保存") { save() }
                    .buttonStyle(NoirPillButtonStyle(prominent: true))
                    .keyboardShortcut(.return, modifiers: .command)   // ⌘↩
                    .disabled(resolved.fields.title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(18)
        .frame(minWidth: 460, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
        .background(
            LinearGradient(colors: [Theme.panelTop, Theme.panelBottom],
                           startPoint: .top, endPoint: .bottom)
        )
        .clipShape(RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
        .preferredColorScheme(.dark)
        .onChange(of: text) { _, newText in
            let firstLine = newText.split(separator: "\n", maxSplits: 1,
                                          omittingEmptySubsequences: false)
                                   .first.map(String.init) ?? ""
            if let parsed = InputParser().parse(firstLine, now: .now,
                                                defaultPriority: priority).deadline {
                deadline = parsed
            }
        }
        .sheet(item: $expandPrompt) { p in
            AITaskExpandSheet(
                prompt: p,
                taskContext: AIContext.renderTask(previewTask()),
                onApply: { appendToNotes($0) },
                onClose: { expandPrompt = nil }
            )
        }
    }

    private var sparklesIcon: some View {
        Image(systemName: "sparkles")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.accentText)
    }

    private func expandPromptRow(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            showingExpandMenu = false
        } label: {
            Text(title)
                .lineLimit(1)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            controlRow("重要程度") {
                NoirSegmented(
                    segments: Priority.allCases.reversed().map {
                        .init(value: $0, label: Theme.priorityLabel($0))
                    },
                    selection: $priority
                )
            }
            controlRow("时间") { timeRangeControl }
            controlRow("状态") { statusMenu }
            controlRow("标签") {
                TagPickerField(
                    selected: $selectedTags,
                    existing: allTags,
                    onDelete: { tag in
                        tagStore.delete(tag)
                        selectedTags.removeAll { $0 == tag }
                    },
                    onCreate: { tag in
                        tagStore.register(tag)
                        try? context.saveTracking()
                    }
                )
            }
            if let task = editingTask, let key = task.jiraKey {
                // 只读:人名以 Jira 为准,本地不可编辑
                let url = AppSettings.jiraBrowseURL(forKey: key)
                controlRow("Jira") {
                    if let line = task.jiraPeopleLine {
                        Text(line)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Button {
                        if let url { NSWorkspace.shared.open(url) }
                    } label: {
                        Label("在 Jira 中打开", systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(NoirPillButtonStyle())
                    .help(url?.absoluteString ?? "在浏览器中打开")
                }
            }
        }
    }

    /// 单按钮时间范围:按钮显示「开始 → 结束」摘要,点开弹层用 [开始|结束] 分段切换编辑哪一端。
    @ViewBuilder
    private var timeRangeControl: some View {
        Button { showingTimePicker = true } label: {
            HStack(spacing: 5) {
                Image(systemName: rangeIsEmpty ? "calendar.badge.plus" : "calendar")
                    .font(.system(size: 10))
                Text(rangeSummary)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .noirPickerPill()
        }
        .buttonStyle(.plain)
        // 弹层在按钮上方展开(行下方空间不足,系统本就翻到上方),故锚到按钮顶边的起始处:
        // 箭头固定在按钮左上角,摘要变长时按钮只向右生长、锚点不动,popover 不再晃动,也不遮挡已选时间。
        .popover(isPresented: $showingTimePicker,
                 attachmentAnchor: .rect(.rect(CGRect(x: 14, y: 0, width: 1, height: 1))),
                 arrowEdge: .top) {
            timeRangePopover
        }
    }

    private var rangeIsEmpty: Bool { startDate == nil && deadline == nil }

    private var rangeSummary: String {
        if rangeIsEmpty { return "添加时间" }
        let fmt: (Date) -> String = { $0.formatted(date: .abbreviated, time: .shortened) }
        let s = startDate.map(fmt) ?? ""
        let e = deadline.map(fmt) ?? ""
        switch (startDate, deadline) {
        case (.some, .some): return "\(s) → \(e)"
        case (.some, .none): return "\(s) →"
        case (.none, .some): return "→ \(e)"
        case (.none, .none): return "添加时间"
        }
    }

    private var timeRangePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            NoirRangeCalendar(start: $startDate, end: $deadline)
            if !rangeIsEmpty {
                HStack {
                    Spacer()
                    Button { startDate = nil; deadline = nil } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "xmark.circle.fill")
                            Text("清除")
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(width: 452)
        .background(Theme.panelBottom)
        .preferredColorScheme(.dark)
    }

    private func controlRow<C: View>(_ label: String,
                                     @ViewBuilder content: () -> C) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.caption).foregroundStyle(Theme.textTertiary)
                .frame(width: 56, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }

    private var currentColumnName: String {
        guard let id = columnID else { return "无" }
        return columns.first { $0.id == id }?.name ?? "无"
    }

    private var statusMenu: some View {
        Button { showingStatusPicker = true } label: {
            HStack(spacing: 4) {
                Text(currentColumnName)
                    .lineLimit(1)
                    .foregroundStyle(columnID == nil ? Theme.textTertiary : Theme.textPrimary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
            .noirPickerPill()
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingStatusPicker, arrowEdge: .bottom) {
            statusPickerPopover
        }
    }

    private var statusPickerPopover: some View {
        VStack(alignment: .leading, spacing: 2) {
            statusPickerRow(title: "无", selected: columnID == nil) {
                columnID = nil
            }
            if !columns.isEmpty {
                Rectangle().fill(Theme.stroke).frame(height: 1)
                    .padding(.vertical, 4)
            }
            ForEach(columns) { col in
                statusPickerRow(title: col.name, selected: columnID == col.id) {
                    columnID = col.id
                }
            }
        }
        .padding(8)
        .frame(width: 180)
        .background(Theme.panelBottom)
        .preferredColorScheme(.dark)
    }

    private func statusPickerRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            showingStatusPicker = false
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .lineLimit(1)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.accentText)
                }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func deleteTask() {
        guard case .edit(let task) = mode else { return }
        scheduler.cancel(for: task)
        todoStore.delete(task)
        try? context.saveTracking()
        onClose()
    }

    /// 用编辑器当前内容构造一个临时任务,喂给 AI(包含尚未保存的改动)。
    private func previewTask() -> TodoTask {
        let r = resolved
        let fields = CaptureDraft.applyControls(to: r.fields,
                                                priority: priority,
                                                tags: selectedTags,
                                                deadline: deadline)
        return TodoTask(title: r.fields.title.trimmingCharacters(in: .whitespaces),
                        notes: r.notes,
                        deadline: fields.deadline,
                        priority: fields.priority,
                        tags: fields.tags)
    }

    /// 把 AI 结果作为新的一段备注追加到编辑器文本末尾。
    private func appendToNotes(_ addition: String) {
        let trimmed = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if text.hasSuffix("\n") {
            text += "\n\(trimmed)\n"
        } else {
            text += "\n\n\(trimmed)\n"
        }
    }

    private func save() {
        let r = resolved
        let title = r.fields.title.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        var fields = CaptureDraft.applyControls(to: r.fields,
                                                priority: priority,
                                                tags: selectedTags,
                                                deadline: deadline)
        fields.title = title

        let task: TodoTask
        switch mode {
        case .create:
            task = todoStore.add(fields, notes: r.notes)
        case .edit(let existing):
            existing.title = title
            existing.notes = r.notes
            existing.deadline = fields.deadline
            existing.priority = fields.priority
            existing.tags = fields.tags
            existing.recurrence = fields.recurrence
            existing.urgencyOverride = fields.urgencyOverride
            task = existing
        }
        task.startDate = startDate
        boardStore.setColumn(task, to: columnID)
        tagStore.register(names: fields.tags)
        try? context.saveTracking()
        Task { await scheduler.schedule(for: task) }
        onClose()
    }
}

/// 编辑器上方的解析预览条:实时显示从第一行解析出的优先级/截止/标签/重复。
private struct TokenStrip: View {
    let fields: ParsedInput

    var body: some View {
        let chips = chipTexts
        HStack(spacing: 6) {
            ForEach(chips, id: \.self) { c in
                Text(c)
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.surface, in: Capsule())
                    .lineLimit(1)
            }
            if chips.isEmpty {
                Text("可在第一行用如「明天 18:00 每周一」补充")
                    .font(.caption2).foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
        }
    }

    private var chipTexts: [String] {
        var out: [String] = []
        if let u = fields.urgencyOverride {
            out.append(u ? "紧急" : "不紧急")
        }
        if let d = fields.deadline {
            out.append(d.formatted(date: .abbreviated, time: .shortened))
        }
        if let r = fields.recurrence {
            out.append(Theme.recurrenceLabel(r))
        }
        return out
    }
}

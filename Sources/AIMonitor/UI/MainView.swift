import SwiftUI
import AppKit

/// 主界面：完整任务列表（原浮窗内容迁到这里）
struct MainView: View {
    @ObservedObject var store: TaskStore
    @ObservedObject private var ledger = TokenLedger.shared
    /// nil = 全部任务；传入 AI 名称 = 只显示该 AI 的任务
    let provider: String?
    let onRefresh: () -> Void
    let onSettings: () -> Void

    private var scopedTasks: [AITask] {
        guard let provider else { return store.tasks }
        return store.tasks.filter { $0.provider == provider }
    }

    private var scopedCounts: TaskCounts {
        TaskCounts(tasks: scopedTasks)
    }

    private var scopedGroups: [TaskGroup] {
        guard let provider else { return store.groups }
        let tasks = scopedTasks
        guard !tasks.isEmpty else { return [] }
        return [TaskGroup(provider: provider, tasks: tasks)]
    }

    private var pageTitle: String {
        provider ?? "全部任务"
    }

    private var subtitle: String {
        let active = scopedCounts.running + scopedCounts.waiting
        let time = DateFormatter.localizedString(from: store.lastUpdated, dateStyle: .none, timeStyle: .short)
        return "\(active) 个进行中 · \(scopedCounts.total) 个任务 · \(time) 更新"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle()
                .fill(Theme.accent.opacity(0.10))
                .frame(height: 1)

            if let banner = store.banner,
               provider == nil || banner.provider == provider {
                CompletionBanner(task: banner, onClose: { store.dismissBanner() })
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            SummaryBar(counts: scopedCounts, historyTokens: ledger.historyTokens)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white)
                        .shadow(color: Color.black.opacity(0.04), radius: 3, y: 1)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Theme.accent.opacity(0.10), lineWidth: 0.8)
                )
                .padding(.horizontal, 20)
                .padding(.vertical, 10)

            content
            footer
        }
        .frame(minWidth: 560, minHeight: 440)
        .background(Theme.canvas)
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Theme.accent, Color(red: 0.62, green: 0.42, blue: 0.98)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 34, height: 34)
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(pageTitle)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.inkSecondary)
            }

            Spacer()

            Button(action: onRefresh) {
                Label("刷新", systemImage: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Theme.accent))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: .command)

            Button(action: onSettings) {
                Label("设置", systemImage: "gearshape")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white))
                    .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.18), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(",", modifiers: .command)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color.white)
    }

    private var content: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 6) {
                if scopedTasks.isEmpty {
                    EmptyStateView(onOpenSettings: onSettings, provider: provider)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 50)
                } else {
                    ForEach(scopedGroups) { group in
                        GroupHeader(provider: group.provider, count: group.tasks.count)
                        ForEach(group.tasks) { task in
                            TaskRow(task: task, now: store.lastUpdated)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.shield")
                .font(.system(size: 9))
            Text("只读取本机会话记录，不会上传任何内容")
                .font(.system(size: 10))
            Spacer()
            Text("关闭窗口后菜单栏继续运行")
                .font(.system(size: 10))
            if store.unreadCompletions > 0 {
                Text("· \(store.unreadCompletions) 个新完成")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.completed)
            }
        }
        .foregroundStyle(Theme.inkTertiary)
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.62))
    }
}

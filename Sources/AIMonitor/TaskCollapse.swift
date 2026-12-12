import Foundation

/// 同一 AI 下，同一个项目默认只保留最新的一次对话。
/// 但如果同一项目里有多个**正在执行**的工作，则全部保留，避免并行任务被吞掉。
/// 旧会话没有被删除，只是不再出现在主界面 / 浮窗 / 悬停气泡里。
enum TaskCollapse {

    static func latestPerProject(_ tasks: [AITask]) -> [AITask] {
        var buckets: [String: [AITask]] = [:]
        var order: [String] = []

        for task in tasks {
            let key = groupKey(for: task)
            if buckets[key] == nil {
                order.append(key)
            }
            buckets[key, default: []].append(task)
        }

        var collapsed: [AITask] = []
        for key in order {
            guard let group = buckets[key] else { continue }
            let active = group.filter { $0.status.isActive }

            if active.count > 1 {
                // 并行执行的多个任务都保留
                collapsed.append(contentsOf: active)
            } else if let running = active.first {
                // 有一个在跑时，隐藏同项目的旧完成会话
                collapsed.append(running)
            } else if let latest = group.max(by: { isNewer($1, than: $0) }) {
                collapsed.append(latest)
            }
        }

        return collapsed.sorted { lhs, rhs in
            if lhs.status.priority != rhs.status.priority {
                return lhs.status.priority < rhs.status.priority
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id < rhs.id
        }
    }

    /// 没有项目路径的任务不参与项目合并，避免把不相关的命令行任务吞掉
    private static func groupKey(for task: AITask) -> String {
        var project = task.project.trimmingCharacters(in: .whitespacesAndNewlines)
        while project.hasSuffix("/"), project.count > 1 {
            project.removeLast()
        }

        if !project.isEmpty, project != "—" {
            return "project\u{1F}\(task.provider)\u{1F}\(project)"
        }
        return "task\u{1F}\(task.id)"
    }

    private static func isNewer(_ lhs: AITask, than rhs: AITask) -> Bool {
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt > rhs.updatedAt
        }
        if lhs.status.isActive != rhs.status.isActive {
            return lhs.status.isActive
        }
        return lhs.id < rhs.id
    }
}

// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

// A task list stored in SQLite using native SwiftData-compatible APIs.
// Run it with `swift run AtomicDataExample`.
import Foundation
import AtomicData
import AtomicUI

@Model
final class TaskItem {
    var title: String
    var isDone: Bool = false
    var createdAt: Date = Date()

    init(_ title: String) {
        self.title = title
    }
}

@main
struct DataExampleApp: App {
    var body: some Scene {
        WindowGroup("AtomicData") { TaskList() }
            .defaultSize(width: 560, height: 520)
            .defaultPosition(.center)
            .modelContainer(for: TaskItem.self, inMemory: true)
    }
}

struct TaskList: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \TaskItem.createdAt) private var tasks: [TaskItem]
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tasks").font(.title)
            HStack {
                TextField("New task", text: $draft)
                Button("Add") {
                    let title = draft.trimmingCharacters(in: .whitespaces)
                    guard !title.isEmpty else { return }
                    context.insert(TaskItem(title))
                    try? context.save()
                    draft = ""
                }
            }
            List {
                ForEach(tasks) { task in
                    HStack {
                        Toggle(task.title, isOn: Binding(
                            get: { task.isDone },
                            set: { task.isDone = $0; try? context.save() }
                        ))
                        Spacer()
                        Button("Delete") {
                            context.delete(task)
                            try? context.save()
                        }
                    }
                }
            }
            Text("\(tasks.count) tasks, \(tasks.filter(\.isDone).count) done").foregroundStyle(.secondary)
            Spacer()
        }
        .padding(20)
    }
}

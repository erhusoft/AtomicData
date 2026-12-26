// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

// A small notes app showing persistence, a to-many relationship, and in-memory search.
import Foundation
import AtomicData
import AtomicUI

@Model
final class NoteCategory {
    @Attribute(.unique) var name: String
    @Relationship(deleteRule: .nullify, inverse: \Note.category) var notes: [Note] = []

    init(_ name: String) {
        self.name = name
    }
}

@Model
final class Note {
    @Attribute(.unique) var uid: String = UUID().uuidString
    var title: String
    var body: String = ""
    var updatedAt: Date = Date()
    var category: NoteCategory?

    init(title: String, body: String = "") {
        self.title = title
        self.body = body
    }
}

@main
struct NotesExampleApp: App {
    var body: some Scene {
        WindowGroup("AtomicData Notes") { NotesView() }
            .defaultSize(width: 720, height: 620)
            .defaultPosition(.center)
            .modelContainer(for: [Note.self, NoteCategory.self])
    }
}

struct NotesView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Note.updatedAt, order: .reverse, animation: .easeInOut) private var notes: [Note]
    @State private var search = ""
    @State private var title = ""
    @State private var bodyText = ""
    @State private var categoryName = "General"

    private var visibleNotes: [Note] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return notes }
        return notes.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.body.localizedCaseInsensitiveContains(query)
                || ($0.category?.name.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Notes").font(.title)
            TextField("Search title, text, or category", text: $search)
            HStack {
                TextField("Note title", text: $title)
                TextField("Category", text: $categoryName)
                Button("Add note", action: addNote)
            }
            TextField("Note text", text: $bodyText)
            List {
                ForEach(visibleNotes) { note in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(note.title).font(.headline)
                            Spacer()
                            Text(note.category?.name ?? "Uncategorized").foregroundStyle(.secondary)
                            Button("Delete") {
                                context.delete(note)
                                try? context.save()
                            }
                        }
                        Text(note.body)
                    }
                }
            }
            Text("\(visibleNotes.count) of \(notes.count) notes")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(20)
    }

    private func addNote() {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanCategory = categoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = cleanCategory.isEmpty ? "General" : cleanCategory
        let category: NoteCategory
        if let existing = (try? context.fetch(FetchDescriptor<NoteCategory>(predicate: #Predicate { $0.name == resolvedName })))?.first {
            category = existing
        } else {
            category = NoteCategory(resolvedName)
            context.insert(category)
        }
        let note = Note(title: cleanTitle, body: bodyText)
        note.category = category
        category.notes.append(note)
        context.insert(note)
        try? context.save()
        title = ""
        bodyText = ""
    }
}

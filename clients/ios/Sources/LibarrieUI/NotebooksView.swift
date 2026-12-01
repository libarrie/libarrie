import LibarrieKit
import Observation
import SwiftUI

/// Create or edit a notebook's name, description, color and privacy.
@MainActor @Observable final class NotebookEditor: Identifiable {
    let id = UUID()
    let editing: Notebook?
    var name: String
    var description: String
    var color: String
    /// Starts from the saved flag, so a save that only renames keeps it. A
    /// new notebook starts from the account's default (ADR 0019).
    var isPrivate: Bool
    var error: String?
    /// Set by a save that succeeded but didn't make the notebook private.
    var notice: String?
    var saving = false

    private init(_ editing: Notebook?, isPrivate: Bool) {
        self.editing = editing
        name = editing?.name ?? ""
        description = editing?.description ?? ""
        color = editing?.color?.lowercased() ?? ""
        self.isPrivate = isPrivate
    }

    /// Edits a notebook: every field, privacy included, starts from it.
    convenience init(editing: Notebook) { self.init(editing, isPrivate: editing.isPrivate) }

    /// Creates a notebook whose toggle starts from the account's default for
    /// new notebooks, so no caller can open one without stating it.
    convenience init(newNotebooksPrivate: Bool) { self.init(nil, isPrivate: newNotebooksPrivate) }

    var canSave: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty && name.count <= 200 && !saving }

    /// The request this editor saves.
    var input: APIClient.NotebookInput {
        APIClient.NotebookInput(
            name: name.trimmingCharacters(in: .whitespaces), description: description, color: color, private: isPrivate)
    }

    /// A server older than private notebooks ignores the flag but saves the
    /// rest, so a save that asked for private and got back a notebook that
    /// isn't says so.
    static func privacyNotice(sent: APIClient.NotebookInput, saved: Notebook) -> String? {
        guard sent.private == true, saved.private != true else { return nil }
        return "Saved, but this server doesn't support private notebooks yet, so \"\(saved.name)\" isn't private."
    }
}

@MainActor @Observable final class NotebooksModel {
    let app: AppModel
    var notebooks: [Notebook] = []
    var loading = false
    var error: String?
    /// A warning from the last save, shown until the next successful load.
    var notice: String?
    var editor: NotebookEditor?
    /// True while "New notebook" reads the account's default.
    var openingEditor = false

    init(app: AppModel) { self.app = app }

    func load() async {
        guard let api = app.services?.api else { return }
        loading = true
        defer { loading = false }
        do {
            var all: [Notebook] = []
            var cursor: String?
            repeat {
                let page = try await api.notebooks(cursor: cursor)
                all += page.notebooks
                cursor = page.nextCursor
            } while cursor != nil
            notebooks = all
            error = nil
            notice = nil
        } catch {
            self.error = describe(error)
        }
    }

    /// Opens a new-notebook editor whose toggle starts from the account's
    /// default, read on each tap, so a change made in Settings or on another
    /// device applies. When the read fails, no editor opens and the error
    /// shows at the top of the list: an editor that dropped the default
    /// could make public a notebook the owner meant to be private. A tap
    /// while an editor is open or opening does nothing, so it can't replace
    /// one the owner is typing in.
    func newNotebook() async {
        guard editor == nil, !openingEditor, let api = app.services?.api else { return }
        openingEditor = true
        defer { openingEditor = false }
        do {
            editor = NotebookEditor(newNotebooksPrivate: try await api.settings().newNotebooksStartPrivate)
        } catch {
            self.error = describe(error)
        }
    }

    func save(_ editor: NotebookEditor) async -> Bool {
        guard let api = app.services?.api else { return false }
        editor.saving = true
        defer { editor.saving = false }
        let input = editor.input
        do {
            let saved: Notebook
            if let existing = editor.editing {
                saved = try await api.updateNotebook(existing.id, version: existing.version, input)
            } else {
                saved = try await api.createNotebook(input)
            }
            // The save went through, so the editor closes either way.
            editor.notice = NotebookEditor.privacyNotice(sent: input, saved: saved)
            await load()
            return true
        } catch let error as APIError where error.code == "version_conflict" {
            editor.error = "This notebook changed on another device. Close and try again."
        } catch let error as APIError where error.code == "notebook_limit_reached" {
            editor.error = "You have reached your notebook limit."
        } catch {
            editor.error = describe(error)
        }
        return false
    }
}

struct NotebooksView: View {
    let model: NotebooksModel
    let navigator: Navigator

    var body: some View {
        List {
            if let error = model.error { Banner(kind: .danger, text: error).listRowSeparator(.hidden) }
            if let notice = model.notice { Banner(kind: .warning, text: notice).listRowSeparator(.hidden) }
            if model.notebooks.isEmpty && !model.loading {
                ContentUnavailableView("No notebooks yet", systemImage: "book.closed",
                                       description: Text("Create a notebook, then photograph its pages."))
            }
            ForEach(model.notebooks) { notebook in
                NavigationLink(value: Route.notebook(notebook.id)) {
                    HStack(spacing: 12) {
                        NotebookDot(hex: notebook.color)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(notebook.name).font(.headline)
                                if notebook.isPrivate { StatusBadge.privateNotebook }
                            }
                            if !notebook.description.isEmpty {
                                Text(notebook.description).font(.subheadline).foregroundStyle(Brand.textMuted).lineLimit(2)
                            }
                            Text("^[\(notebook.pageCount) page](inflect: true)").font(.caption).foregroundStyle(Brand.textMuted)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .navigationTitle("Notebooks")
        .refreshable { await model.load() }
        .task { if model.notebooks.isEmpty { await model.load() } }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await model.newNotebook() } } label: { Label("New notebook", systemImage: "plus") }
                    .disabled(model.openingEditor)
            }
            ToolbarItem {
                Button { navigator.startCapture(notebook: nil) } label: { Label("Add pages", systemImage: "camera") }
            }
        }
        .sheet(item: Binding(get: { model.editor }, set: { model.editor = $0 })) { editor in
            NotebookEditorView(editor: editor) {
                let saved = await model.save(editor)
                // After save's own reload, so that reload can't clear it.
                if saved { model.notice = editor.notice }
                return saved
            }
        }
    }
}

struct NotebookEditorView: View {
    @Bindable var editor: NotebookEditor
    let save: () async -> Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let error = editor.error { Banner(kind: .danger, text: error) }
                Section("Name") {
                    TextField("For example, Blue work notebook", text: $editor.name)
                }
                Section("Description (optional)") {
                    TextField("Something that helps you recognize it", text: $editor.description, axis: .vertical)
                        .lineLimit(2...4)
                }
                Section("Color (optional)") {
                    Picker("Color", selection: $editor.color) {
                        Text("None").tag("")
                        ForEach(Brand.notebookColors, id: \.hex) { entry in
                            Label { Text(entry.name) } icon: { NotebookDot(hex: entry.hex) }.tag(entry.hex)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section {
                    Toggle("Private notebook", isOn: $editor.isPrivate)
                } header: {
                    Text("Privacy")
                } footer: {
                    Text("Searches, including an AI agent's, show which of its pages match, but not the matching text. AI agents connected to Libarrie can't open its pages. Anything that uses your own sign-in, such as an assistant in your browser, still can. Libarrie still sends its pages to the AI services that transcribe them and make them searchable.")
                }
            }
            .navigationTitle(editor.editing == nil ? "New notebook" : "Edit notebook")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editor.editing == nil ? "Create" : "Save") {
                        Task { if await save() { dismiss() } }
                    }
                    .disabled(!editor.canSave)
                }
            }
        }
    }
}

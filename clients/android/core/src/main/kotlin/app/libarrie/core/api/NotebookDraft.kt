package app.libarrie.core.api

/**
 * A notebook editor's fields. They start from the notebook being edited,
 * privacy included, so a save that only renames a private notebook keeps it
 * private. A new notebook's privacy starts from the account's default (ADR
 * 0019).
 */
data class NotebookDraft(val name: String, val description: String, val color: String, val isPrivate: Boolean) {
    /** The request a save sends. */
    fun input() = ApiClient.NotebookInput(name.trim(), description, color, isPrivate)

    companion object {
        /** Every field, privacy included, starts from [notebook]. */
        fun of(notebook: Notebook) = NotebookDraft(
            name = notebook.name,
            description = notebook.description,
            color = notebook.color?.lowercase() ?: "",
            isPrivate = notebook.private,
        )

        /** A blank notebook whose privacy is the account's default for new notebooks. */
        fun new(private: Boolean) = NotebookDraft(name = "", description = "", color = "", isPrivate = private)
    }
}

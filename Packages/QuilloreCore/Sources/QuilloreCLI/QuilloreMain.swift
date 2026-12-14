import ArgumentParser
import QuilloreCore

@main
struct QuilloreCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quillore",
        abstract: "Local-first academic library.",
        version: QuilloreVersion.current,
        subcommands: [
            VersionCommand.self,
            InitCommand.self,
            MigrateZoteroCommand.self,
            ListCommand.self,
            ShowCommand.self,
            CollectionCommand.self,
            ItemCommand.self,
            AttachCommand.self,
            OrganizeCommand.self,
            NoteCommand.self,
            BibCommand.self,
            SearchCommand.self,
            ServeCommand.self,
            IndexCommand.self,
            ModelCommand.self,
            ReadCommand.self,
            RenderCommand.self,
            AnnotateCommand.self,
            SyncCommand.self,
            AuthCommand.self,
            IngestCommand.self,
            DoctorCommand.self,
            EvalCommand.self,
        ]
    )
}

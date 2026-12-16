import Foundation
import Testing
@testable import QuilloreCore

@Suite("M1 library")
struct LibraryM1Tests {
    @Test func citeKeyPrefersExplicitKeyThenGeneratesAndSuffixesInKeyOrder() {
        #expect(CiteKey.explicitCitationKey(extra: "Citation Key: Wang2021Tent\nmore") == "Wang2021Tent")
        #expect(CiteKey.generated(authorLastName: "Wáng", year: 2021, title: "The Tent: A Study") == "Wang2021Tent")
        #expect(CiteKey.generated(authorLastName: nil, year: nil, title: "On Adaptation") == "UnknownAdaptation")
        let assigned = CiteKey.assign([
            (zoteroKey: "BBBBBBBB", preferred: "Wang2021Tent"),
            (zoteroKey: "AAAAAAAA", preferred: "Wang2021Tent"),
        ])
        #expect(assigned["AAAAAAAA"] == "Wang2021Tent")
        #expect(assigned["BBBBBBBB"] == "Wang2021Tenta")
    }

    @Test func arxivParserStripsVersionAndPrefix() {
        #expect(ArxivIdentifier.parse(url: "https://arxiv.org/abs/2010.12345v2", doi: nil, extra: nil, archiveID: nil) == "2010.12345")
        #expect(ArxivIdentifier.parse(url: nil, doi: "10.48550/arXiv.2609.11393v3", extra: nil, archiveID: nil) == "2609.11393")
        #expect(ArxivIdentifier.parse(url: nil, doi: nil, extra: "arXiv: 2501.02497", archiveID: nil) == "2501.02497")
        #expect(ArxivIdentifier.parse(url: nil, doi: nil, extra: nil, archiveID: "2602.15927v1") == "2602.15927")
        #expect(ArxivIdentifier.normalize("arXiv:2010.12345v2") == "2010.12345")
        #expect(ArxivIdentifier.primaryClass(extra: "primaryClass: cs.LG", archiveLocation: nil) == "cs.LG")
        #expect(PublicationYear.parse("March 2021") == 2021)
    }

    @Test func bibTeXMapsTypesEscapesTextAndLeavesURLAlone() {
        let creators = [LibraryCreator(firstName: "Dequan", lastName: "Wang", name: "", creatorType: "author")]
        let article = BibTeX.entry(
            citeKey: "Wang2021Tent",
            itemType: "journalArticle",
            title: "A & B_Cost",
            creators: creators,
            year: 2021,
            venue: "Nature",
            doi: "10.1000/a_b",
            url: "https://example.com/a_b",
            arxivID: nil,
            primaryClass: nil,
            fields: ["volume": "12", "issue": "3", "pages": "1-4"]
        )
        #expect(article.hasPrefix("@article{Wang2021Tent,"))
        #expect(article.contains("author = {Wang, Dequan},"))
        #expect(article.contains("title = {{A \\& B\\_Cost}},"))
        #expect(article.contains("journal = {Nature},"))
        #expect(article.contains("url = {https://example.com/a_b}"))
        #expect(article.contains("doi = {10.1000/a_b}"))
        #expect(!article.contains("\\_b}"))

        let talk = BibTeX.entry(
            citeKey: "Wang2021Talk",
            itemType: "conferencePaper",
            title: "Tent",
            creators: creators,
            year: 2021,
            venue: "CVPR",
            doi: nil,
            url: nil,
            arxivID: nil,
            primaryClass: nil,
            fields: [:]
        )
        #expect(talk.hasPrefix("@inproceedings{"))
        #expect(talk.contains("booktitle = {CVPR}"))

        let preprint = BibTeX.entry(
            citeKey: "Smith2020Adaptation",
            itemType: "preprint",
            title: "Adaptation",
            creators: [LibraryCreator(firstName: "", lastName: "", name: "World Health Organization", creatorType: "author")],
            year: 2020,
            venue: nil,
            doi: nil,
            url: nil,
            arxivID: "2010.12345",
            primaryClass: "cs.LG",
            fields: [:]
        )
        #expect(preprint.hasPrefix("@misc{"))
        #expect(preprint.contains("author = {{World Health Organization}}"))
        #expect(preprint.contains("eprint = {2010.12345}"))
        #expect(preprint.contains("archivePrefix = {arXiv}"))
        #expect(preprint.contains("primaryClass = {cs.LG}"))

        let entries = ["b", "a"].map { key in
            BibliographyEntry(itemKey: key, citeKey: key, bibtex: "@misc{\(key),\n}\n")
        }.sorted { $0.citeKey < $1.citeKey }
        #expect(entries.map(\.citeKey) == ["a", "b"])
    }

    @Test func noteMarkupKeepsEmphasisLinksAndHeadings() {
        let markdown = NoteText.markdown(from: "<h4>Title</h4><p>Hello <strong>world</strong> <a href=\"https://ex.ample/a\">link</a> &#38; more</p>")
        #expect(markdown.contains("#### Title"))
        #expect(markdown.contains("**world**"))
        #expect(markdown.contains("[link](https://ex.ample/a)"))
        #expect(markdown.contains("& more"))
        let html = NoteText.html(from: markdown)
        #expect(html.contains("<h4>") || html.contains("<p>"))
        let file = NoteText.notesFile(notes: [("NOTEAAAA", "one"), ("NOTEBBBB", "two")])
        #expect(file == "<!-- quillore-note: NOTEAAAA -->\none\n\n<!-- quillore-note: NOTEBBBB -->\ntwo\n")
    }
}

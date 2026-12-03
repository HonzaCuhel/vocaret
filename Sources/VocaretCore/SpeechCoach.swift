import Foundation
import NaturalLanguage

/// A speaking coach that reads your own dictations. Two layers:
/// 1. deterministic measurements (SpeechAnalysis) and a curated reading list
///    matched to what those measurements show — always available;
/// 2. a short personalised note written by the local LLM, when it is running.
public struct CoachReport: Codable, Equatable, Sendable {
    public var generatedAt: Date
    public var sampleSize: Int
    public var periodDays: Int
    public var wordsAnalyzed: Int
    public var fillerRate: Double
    public var topFillers: [String]
    public var averageSentenceLength: Double
    public var vocabularyRichness: Double
    public var averageWPM: Double
    /// App interface language used for the report. Older reports omit it.
    public var languageCode: String?
    /// An actionable tip computed from the measurements, available without an LLM.
    public var fallbackTip: String?
    /// Short, concrete observations, in the app interface language.
    public var observations: [String]
    /// LLM-written paragraph(s); nil when llama-server was unavailable.
    public var advice: String?
    public var books: [Book]

    public struct Book: Codable, Equatable, Sendable, Identifiable {
        public var id: String { title }
        public var title: String
        public var author: String
        /// What the book is good for, in general.
        public var why: String
        /// Why it was picked for THIS user, from the measurements — or the
        /// LLM's one-liner. Nil = general recommendation.
        public var pickedBecause: String?
        public var url: String
        public var czechEdition: String?
        public var czechURL: String?
    }
}

public enum SpeechCoach {
    /// What a book helps with, so we can match books to measured weaknesses.
    enum Focus { case fillers, structure, clarity, delivery, storytelling, concision }

    struct CuratedBook {
        let title: String
        let author: String
        let url: String
        let czech: String?
        let czechURL: String?
        let focus: [Focus]
        let why: String
        let whyCzech: String
    }

    /// Real, in-print books. Czech editions listed where they exist.
    static let library: [CuratedBook] = [
        .init(title: "How to Speak (MIT lecture)", author: "Patrick Winston",
              url: "https://ocw.mit.edu/courses/res-tll-005-how-to-speak-january-iap-2018/",
              czech: nil, czechURL: nil, focus: [.structure, .delivery],
              why: "One free hour that fixes how you open, structure and close a talk. Watch it before reading anything.",
              whyCzech: "Hodinová přednáška zdarma o tom, jak mluvit před lidmi a jak projev začít, uspořádat a uzavřít."),
        .init(title: "The Pyramid Principle", author: "Barbara Minto",
              url: "https://www.barbaraminto.com/",
              czech: nil, czechURL: nil, focus: [.structure, .concision],
              why: "Say the conclusion first, then support it. The single best cure for rambling.",
              whyCzech: "Začni závěrem a potom ho podlož důvody. Pomáhá držet se hlavní myšlenky."),
        .init(title: "On Writing Well", author: "William Zinsser",
              url: "https://openlibrary.org/works/OL2718017W",
              czech: nil, czechURL: nil, focus: [.clarity, .concision],
              why: "About writing, but every chapter is about cutting clutter — which is exactly what filler words are.",
              whyCzech: "Kniha o psaní ukazuje, jak škrtat nadbytečná slova. Stejný návyk pomáhá i v řeči."),
        .init(title: "The Sense of Style", author: "Steven Pinker",
              url: "https://stevenpinker.com/publications/sense-style-thinking-persons-guide-writing-21st-century",
              czech: nil, czechURL: nil, focus: [.clarity],
              why: "Why smart people are unclear (the curse of knowledge) and how to explain things the listener can follow.",
              whyCzech: "Proč je těžké srozumitelně vysvětlit něco, co dobře znáš, a jak posluchači pomoct držet krok."),
        .init(title: "TED Talks: The Official TED Guide to Public Speaking", author: "Chris Anderson",
              url: "https://www.ted.com/read/ted-talks-the-official-ted-guide-to-public-speaking",
              czech: "TED Talks: Průvodce veřejným vystupováním (Jan Melvil)",
              czechURL: "https://www.databazeknih.cz/search?q=TED+Talks+Anderson",
              focus: [.delivery, .storytelling],
              why: "How to build one idea worth sharing and deliver it without notes.",
              whyCzech: "Jak postavit projev na jedné myšlence a přednést ji zpaměti."),
        .init(title: "Talk Like TED", author: "Carmine Gallo",
              url: "https://www.goodreads.com/search?q=talk+like+ted+carmine+gallo",
              czech: "Mluvte jako na TEDu (Grada)",
              czechURL: "https://www.grada.cz/vyhledavani/?q=Mluvte+jako+na+TEDu",
              focus: [.storytelling, .delivery],
              why: "Nine habits of the most-watched talks, with drills you can do in a week.",
              whyCzech: "Devět návyků z oblíbených přednášek a cvičení na jeden týden."),
        .init(title: "Moderní rétorika", author: "Alena Špačková",
              url: "https://www.grada.cz/moderni-retorika-11453/",
              czech: "Moderní rétorika (Grada)", czechURL: "https://www.grada.cz/moderni-retorika-11453/",
              focus: [.delivery, .fillers],
              why: "Czech-language rhetoric handbook: breath, tempo, pauses instead of \"ehm\", and Czech-specific pitfalls.",
              whyCzech: "Česká příručka rétoriky o práci s dechem a tempem, pauzách místo výplňových slov a častých chybách."),
        .init(title: "Rétorika a řečová kultura", author: "Jiří Kraus",
              url: "https://karolinum.cz/knihy/kraus-retorika-a-recova-kultura-14953",
              czech: "Rétorika a řečová kultura (Karolinum)", czechURL: "https://karolinum.cz/knihy/kraus-retorika-a-recova-kultura-14953",
              focus: [.clarity, .structure],
              why: "The academic Czech text on speaking well — dense, but the chapters on argument structure repay the effort.",
              whyCzech: "Český odborný text o mluveném projevu s kapitolami o tom, jak vystavět argument."),
        .init(title: "How to Be Heard", author: "Julian Treasure",
              url: "https://www.goodreads.com/search?q=how+to+be+heard+julian+treasure",
              czech: nil, czechURL: nil, focus: [.delivery, .fillers],
              why: "Voice, pace, pauses and the habits that make people stop listening. Practical exercises.",
              whyCzech: "Praktická cvičení pro hlas, tempo a pauzy. Ukazuje i návyky, které posluchače ruší."),
        .init(title: "Nonviolent Communication", author: "Marshall Rosenberg",
              url: "https://www.goodreads.com/search?q=nonviolent+communication",
              czech: "Nenásilná komunikace (Portál)", czechURL: "https://www.databazeknih.cz/search?q=Nen%C3%A1siln%C3%A1+komunikace",
              focus: [.clarity],
              why: "Saying exactly what you observe, feel and need — a template for unambiguous sentences.",
              whyCzech: "Vzor pro jednoznačné věty. Naučí tě pojmenovat, co pozoruješ, cítíš a potřebuješ."),
        .init(title: "Made to Stick", author: "Chip & Dan Heath",
              url: "https://heathbrothers.com/books/made-to-stick/",
              czech: "Nápad za milion (Jan Melvil)", czechURL: "https://www.databazeknih.cz/search?q=N%C3%A1pad+za+milion",
              focus: [.storytelling, .concision],
              why: "Why some explanations survive and most evaporate; how to make yours concrete and memorable.",
              whyCzech: "Jak vysvětlit myšlenku konkrétně, aby si ji posluchači zapamatovali."),
    ]

    /// Analyze the most recent `days` of dictation and produce a report.
    /// `generate` is the LLM hook (nil-returning when unavailable).
    public static func report(
        records: [DictationRecord],
        days: Int = 14,
        now: Date = Date(),
        languageCode: String = L10n.languageCode,
        generate: ((_ system: String, _ user: String) async -> String?)? = nil
    ) async -> CoachReport {
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let recent = records.filter { $0.date >= cutoff }
        let texts = recent.map(\.text)
        let analysis = SpeechAnalysis.analyze(texts: texts)
        let stats = DashboardStats.compute(records: recent, now: now)

        var focus: [Focus] = []
        /// Human reason per focus, shown as "picked because …" under each book.
        var reasons: [Focus: String] = [:]
        var observations: [String] = []
        var fallbackTip: String?
        let czech = languageCode == "cs"
        let reportLanguage = czech ? "cs" : "en"
        let locale = Locale(identifier: reportLanguage)
        func fmt(_ value: Double) -> String { String(format: "%.1f", locale: locale, value) }
        func note(_ observation: String, exercise: String? = nil) {
            observations.append(observation)
            fallbackTip = fallbackTip ?? exercise
        }
        func want(_ f: Focus, _ reason: String) { if !focus.contains(f) { focus.append(f) }; reasons[f] = reasons[f] ?? reason }

        if analysis.fillerRate >= 2 {
            want(.fillers, czech ? "vata \(fmt(analysis.fillerRate)) % slov" : "\(fmt(analysis.fillerRate))% filler words")
        }
        if analysis.fillerRate >= 4 {
            let list = analysis.topFillers.prefix(3).map { "„\($0.word)“ ×\($0.count)" }.joined(separator: ", ")
            note(czech
                ? "Vata tvoří \(fmt(analysis.fillerRate)) % slov. Nejčastěji se opakuje \(list)."
                : "Fillers make up \(fmt(analysis.fillerRate))% of your words. The most frequent are \(list).",
                exercise: czech
                    ? "Při příštím diktování zkus na vteřinu ztichnout pokaždé, když chceš říct výplňové slovo."
                    : "In your next dictation, pause for a second whenever you are about to use a filler word.")
        } else if analysis.totalWords > 100 {
            note(czech ? "Vata tvoří \(fmt(analysis.fillerRate)) % slov." : "Fillers make up \(fmt(analysis.fillerRate))% of your words.")
        }

        if analysis.averageSentenceLength >= 16 {
            want(.concision, czech ? "věty ∅ \(fmt(analysis.averageSentenceLength)) slov" : "sentences average \(fmt(analysis.averageSentenceLength)) words")
        }
        if analysis.averageSentenceLength >= 22 {
            want(.structure, czech ? "dlouhá souvětí (max \(analysis.longestSentenceWords) slov)" : "long chains (up to \(analysis.longestSentenceWords) words)")
            note(czech
                ? "Průměrná věta má \(fmt(analysis.averageSentenceLength)) slov a nejdelší \(analysis.longestSentenceWords)."
                : "Your average sentence has \(fmt(analysis.averageSentenceLength)) words. The longest has \(analysis.longestSentenceWords).",
                exercise: czech
                    ? "Příště řekni závěr v jedné krátké větě. Po pauze přidej jeden důvod v další větě."
                    : "Next time, give your conclusion in one short sentence. Pause, then give one reason in the next sentence.")
        } else if analysis.averageSentenceLength > 0, analysis.averageSentenceLength < 7 {
            want(.structure, czech ? "velmi krátké věty (∅ \(fmt(analysis.averageSentenceLength)))" : "very short sentences (avg \(fmt(analysis.averageSentenceLength)))")
            note(czech
                ? "Věty jsou velmi krátké. Mají v průměru \(fmt(analysis.averageSentenceLength)) slov."
                : "Sentences are very short. They average \(fmt(analysis.averageSentenceLength)) words.",
                exercise: czech
                    ? "Až nadiktuješ krátké tvrzení, připoj k němu větu začínající slovem „protože“ a vysvětli důvod."
                    : "After dictating a short statement, add a sentence starting with ‘because’ to explain your reason.")
        }

        if analysis.vocabularyRichness > 0, analysis.vocabularyRichness < 0.62, analysis.totalWords > 200 {
            want(.clarity, czech ? "pestrost slovníku \(fmt(analysis.vocabularyRichness * 100)) %" : "vocabulary richness \(fmt(analysis.vocabularyRichness * 100))%")
        }
        if analysis.vocabularyRichness > 0, analysis.vocabularyRichness < 0.55, analysis.totalWords > 200 {
            note(czech
                ? "Pestrost slovníku je \(fmt(analysis.vocabularyRichness * 100)) %. Některá slova se často opakují."
                : "Vocabulary richness is \(fmt(analysis.vocabularyRichness * 100))%. Some words recur often.",
                exercise: czech
                    ? "Po příštím diktování najdi opakující se obecné slovo a jednou ho nahraď přesnějším."
                    : "After your next dictation, find a broad word you repeated and replace one occurrence with a more precise word.")
        }

        if stats.averageWPM > 0 {
            let pace = Int(stats.averageWPM)
            if pace > 175 || pace < 100 {
                want(.delivery, czech ? "tempo \(pace) slov/min" : "\(pace) wpm pace")
            }
            let measurement = czech ? "Průměrné tempo je \(pace) slov za minutu." : "Your average pace is \(pace) words per minute."
            switch pace {
            case 176...:
                note(measurement, exercise: czech
                    ? "Před každou novou myšlenkou udělej krátkou pauzu a začni pomaleji."
                    : "Pause briefly before each new idea and speak the first few words more slowly.")
            case ..<100:
                note(measurement, exercise: czech
                    ? "Zkus si před stisknutím zkratky připravit první větu a říct ji vcelku."
                    : "Prepare your first sentence before pressing the shortcut, then say it in one go.")
            default:
                note(measurement)
            }
        }

        if observations.isEmpty {
            note(czech ? "Zatím je k dispozici málo dat." : "There is little data to analyze yet.")
        }
        if fallbackTip == nil {
            fallbackTip = czech
                ? "Příště začni hlavní myšlenkou a v další větě přidej jeden konkrétní důvod."
                : "In your next dictation, say your main point first and give one concrete reason in the next sentence."
        }
        let generalPicks = focus.isEmpty
        if generalPicks { focus = [.structure, .storytelling, .clarity] }

        // Candidate books: those matching the strongest weaknesses first, in
        // the app language first, then broaden.
        // Round-robin over the focuses so three picks cover three weaknesses
        // instead of the first weakness taking every slot; within a focus the
        // app language comes first.
        var perFocus: [[CuratedBook]] = focus.map { f in
            let matching = library.filter { $0.focus.contains(f) }
            return czech ? matching.sorted { ($0.czech != nil) && ($1.czech == nil) }
                         : matching.sorted { ($0.czech == nil) && ($1.czech != nil) }
        }
        var candidates: [CuratedBook] = []
        var progressed = true
        while progressed {
            progressed = false
            for i in perFocus.indices {
                while let next = perFocus[i].first {
                    perFocus[i].removeFirst()
                    if !candidates.contains(where: { $0.title == next.title }) {
                        candidates.append(next); progressed = true; break
                    }
                }
            }
        }
        for book in library where !candidates.contains(where: { $0.title == book.title }) { candidates.append(book) }

        func reasonFor(_ book: CuratedBook) -> String? {
            guard !generalPicks else { return nil }
            for f in focus where book.focus.contains(f) { if let r = reasons[f] { return r } }
            return nil
        }
        func bookPick(_ book: CuratedBook, reason: String? = nil) -> CoachReport.Book {
            .init(title: book.title, author: book.author, why: czech ? book.whyCzech : book.why,
                  pickedBecause: localizedOutput(reason, languageCode: reportLanguage) ?? reasonFor(book),
                  url: book.url, czechEdition: book.czech, czechURL: book.czechURL)
        }
        var report = CoachReport(
            generatedAt: now, sampleSize: recent.count, periodDays: days, wordsAnalyzed: analysis.totalWords,
            fillerRate: analysis.fillerRate, topFillers: analysis.topFillers.map(\.word),
            averageSentenceLength: analysis.averageSentenceLength, vocabularyRichness: analysis.vocabularyRichness,
            averageWPM: stats.averageWPM, languageCode: reportLanguage, fallbackTip: fallbackTip,
            observations: observations, advice: nil,
            books: candidates.prefix(3).map { bookPick($0) }
        )

        if let generate, analysis.totalWords >= 60 {
            // `records` arrive newest-first; take the newest 12 (in speaking order).
            let samples = recent.prefix(12).reversed().map(\.text).joined(separator: "\n— ")
            let user = """
            Measurements over the last \(days) days (\(recent.count) dictations, \(analysis.totalWords) words):
            - filler words: \(fmt(analysis.fillerRate)) per 100 words (top: \(analysis.topFillers.prefix(4).map(\.word).joined(separator: ", ")))
            - average sentence length: \(fmt(analysis.averageSentenceLength)) words
            - vocabulary richness: \(fmt(analysis.vocabularyRichness * 100)) %
            - speaking pace: \(Int(stats.averageWPM)) words per minute

            Recent dictations, verbatim:
            — \(samples)
            """
            let advice = await generate(LLMPrompts.coachSystem(czech: czech), user)
            report.advice = localizedOutput(advice, languageCode: reportLanguage)

            // Let the model choose 3 of the top 6 candidates based on what the
            // person actually talks about — but only titles from the list.
            let shortlist = Array(candidates.prefix(6))
            let menu = shortlist.map { "- \($0.title) — \($0.author): \($0.why)" }.joined(separator: "\n")
            if let choice = await generate(LLMPrompts.coachBooksSystem(czech: czech),
                                           "\(user)\n\nBOOK LIST:\n\(menu)") {
                let chosen = parseBookChoice(choice, from: shortlist)
                if chosen.count >= 2 {
                    report.books = chosen.map { bookPick($0.book, reason: $0.reason) }
                }
            }
        }
        return report
    }

    /// Parses "Title :: reason" lines; ignores anything not in the shortlist.
    static func parseBookChoice(_ text: String, from shortlist: [CuratedBook]) -> [(book: CuratedBook, reason: String?)] {
        var out: [(CuratedBook, String?)] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: " -•*\t"))
            guard !line.isEmpty else { continue }
            let parts = line.components(separatedBy: "::")
            let titlePart = parts[0].lowercased()
            guard let book = shortlist.first(where: { titlePart.contains($0.title.lowercased().prefix(18)) }),
                  !out.contains(where: { $0.0.title == book.title }) else { continue }
            let reason = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : nil
            out.append((book, reason?.isEmpty == false ? reason : nil))
            if out.count == 3 { break }
        }
        return out
    }

    private static func localizedOutput(_ output: String?, languageCode: String) -> String? {
        guard let text = output?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage?.rawValue == languageCode ? text : nil
    }
}

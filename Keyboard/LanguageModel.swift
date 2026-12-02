import Foundation
import SpindllKit

/// The optional on-device Gemma 3 270M model, downloaded from the app. It runs
/// in spindll (SpindllKit's `Scorer`, llama.cpp inside, CPU only), which keeps
/// the context between calls: each keystroke only pays for the new tokens, and
/// candidate words are scored side by side. This class turns its token-level
/// answers into the word-level ones the decoder asks for.
/// Not thread-safe: use it from one serial queue.
final class LanguageModel: WordScorer {
    private let scorer: Scorer
    private var hasContext = false

    /// Text of each token, with SentencePiece's "▁" already turned into a space.
    private let pieces: [String]
    /// Tokens that can follow a finished word: a new word, punctuation, newline, end.
    private let boundaryTokens: [Int32]
    /// Tokens that start a new word with letters (" the", " é…").
    private let wordStart: [Bool]
    /// Tokens that start with a letter and no space (first word of a text).
    private let letterStart: [Bool]
    /// Tokens that continue the current word ("ing", "'s").
    private let continuation: [Bool]

    init?(path: String, threads: Int32 = 2) {
        var config = Scorer.Config()
        config.threads = threads   // weights are memory-mapped and Metal is not built in
        guard let scorer = try? Scorer(modelPath: path, config: config),
              let pieces = try? scorer.pieces() else { return nil }
        self.scorer = scorer
        self.pieces = pieces

        let nVocab = scorer.vocabularySize
        var boundary: [Int32] = []
        var wordStart = [Bool](repeating: false, count: nVocab)
        var letterStart = [Bool](repeating: false, count: nVocab)
        var continuation = [Bool](repeating: false, count: nVocab)
        for (t, p) in pieces.enumerated() {
            guard let first = p.first else {
                if Int32(t) == scorer.eos { boundary.append(Int32(t)) }
                continue
            }
            let isWordChar: (Character) -> Bool = { $0.isLetter || $0 == "'" || $0 == "’" || $0 == "-" }
            if first == " " || first.isNewline || (first.isPunctuation && first != "'" && first != "’" && first != "-") {
                boundary.append(Int32(t))
            }
            let rest = p.dropFirst()
            if first == " ", let second = rest.first, second.isLetter, rest.allSatisfy(isWordChar) {
                wordStart[t] = true
            }
            if first.isLetter, p.allSatisfy(isWordChar) {
                letterStart[t] = true
                continuation[t] = true
            }
            if first == "'" || first == "’", p.allSatisfy(isWordChar) { continuation[t] = true }
        }
        boundaryTokens = boundary
        self.wordStart = wordStart
        self.letterStart = letterStart
        self.continuation = continuation
    }

    // MARK: Context

    /// Makes `text` the context for the next calls. Only tokens that differ
    /// from the previous context are computed.
    @discardableResult
    func setContext(_ text: String) -> Bool {
        do {
            try scorer.setContext(text)
            hasContext = true
        } catch {
            hasContext = false
        }
        return hasContext
    }

    // MARK: Scoring

    /// Log-probability of each word coming next and then ending (followed by
    /// a space, punctuation or the end), given the current context.
    /// `leadingSpace`: the word follows a space ("I like| cats").
    func score(_ words: [String], leadingSpace: Bool) -> [Float] {
        guard hasContext, !words.isEmpty else { return [Float](repeating: -.infinity, count: words.count) }
        let prefix = leadingSpace ? " " : ""
        let scores = try? scorer.score(words.map { prefix + $0 }, terminators: boundaryTokens)
        return scores ?? [Float](repeating: -.infinity, count: words.count)
    }

    /// A quick, rough version of `score`: just the probability of each
    /// word's first token, which needs no extra model run. Used to pick
    /// which candidates deserve a full score.
    func quickScore(_ words: [String], leadingSpace: Bool) -> [Float] {
        guard hasContext else { return words.map { _ in 0 } }
        let prefix = leadingSpace ? " " : ""
        let firsts = words.map { (try? scorer.tokenize(prefix + $0))?.first }
        let tokens = Array(Set(firsts.compactMap { $0 }))
        guard !tokens.isEmpty, let logprobs = try? scorer.nextLogprobs(tokens) else {
            return words.map { _ in -.infinity }
        }
        let byToken = Dictionary(uniqueKeysWithValues: zip(tokens, logprobs))
        return firsts.map { $0.flatMap { byToken[$0] } ?? -.infinity }
    }

    /// The most likely next words, each extended a few tokens so whole
    /// words come out ("beaut"+"iful").
    func predict(count: Int = 3, leadingSpace: Bool) -> [String] {
        guard hasContext else { return [] }
        let starts = leadingSpace ? wordStart : letterStart
        guard let top = try? scorer.topNext(count * 3, allowed: starts) else { return [] }

        // Fold case-only duplicates (" The" / " the") before extending.
        var chosen: [Int32] = []
        var seen = Set<String>()
        for (token, _) in top where seen.insert(pieces[Int(token)].lowercased()).inserted {
            chosen.append(token)
            if chosen.count == count { break }
        }
        guard !chosen.isEmpty,
              let runs = try? scorer.extendGreedy(chosen, maxSteps: 3, keepGoing: continuation) else { return [] }
        return runs
            .map { $0.map { pieces[Int($0)] }.joined().trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

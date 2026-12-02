import Foundation
import SpindllKit

/// Small candidate ranker that replaces Gemma for
/// correction: a few MB instead of ~100. It scores how well a word fits after
/// the context, on the same scale the decoder adds to the tap fit.
///
/// Words are hashed character n-grams (must match the model file), so
/// there's no vocabulary. Context: a 2-layer transformer over the last 8
/// tokens. Head: one of several small expert MLPs, picked per context by a
/// router (mixture of experts, top-1), or a single dense one.
///
/// The weights and the arithmetic live in spindll (SpindllKit's `Ranker`),
/// which reads the model file memory-mapped: copied into Swift arrays, its
/// ~4.5 MB took 9 MB of the keyboard's memory. This class keeps what touches
/// text: tokens, n-gram hashing and the word list's features.
final class Ranker: WordScorer {
    /// Multiplies every score (tuning knob for the bench).
    var weight: Float = 1
    var languages: [PredictionLanguage] = [.english, .french] {
        didSet { lastContext = nil }
    }
    var lexicon: Lexicon? { didSet { shortlistMask = nil } }

    private let core: SpindllKit.Ranker
    private let buckets, ctxLen, maxNG, nFeat: Int
    /// Languages the model knows (PredictionLanguage order): 4 in TKR3, stored in TKR4.
    private let nLang: Int

    private var lastContext: String?
    private var hasContext = false
    private var typed: (word: String, isWord: Bool)?

    func setTyped(_ word: String, isWord: Bool) { typed = (word, isWord) }
    /// The context vector (for checks against the reference ranker).
    var h: [Float] { (try? core.context().vector) ?? [] }

    init?(url: URL) {
        guard let core = try? SpindllKit.Ranker(path: url.path) else { return nil }
        self.core = core
        let info = core.info
        buckets = info.buckets; ctxLen = info.contextLength; maxNG = info.maxNgrams
        nFeat = info.featureCount; nLang = info.languageCount
        // The features below: one per language, the best, "unknown word".
        guard nFeat >= nLang + 2 else { return nil }
    }

    // MARK: WordScorer

    @discardableResult
    func setContext(_ text: String) -> Bool {
        guard text != lastContext else { return true }
        let toks = (["<s>"] + Self.tokens(text)).suffix(ctxLen)
        let mask = languages.reduce(UInt32(0)) { $0 | UInt32($1.bit) }
        do {
            try core.setContext(toks.map(ngramIDs), languages: mask, heads: ModelStore.rankerHeads)
        } catch {
            lastContext = nil
            return false
        }
        lastContext = text
        hasContext = true
        return true
    }

    func score(_ words: [String], leadingSpace: Bool) -> [Float] {
        let bits = langBits()
        var ids: [[UInt32]] = []
        var feats = [Float](repeating: 0, count: words.count * nFeat)
        for (r, word) in words.enumerated() {
            let w = word.lowercased().replacingOccurrences(of: "’", with: "'")
            ids.append(ngramIDs(w))
            let at = r * nFeat, L = nLang
            frequencyFeatures(w, bits, into: &feats, at: at)
            if nFeat >= L + 4, let t = typed, w == t.word {
                feats[at + L + 2] = 1; feats[at + L + 3] = t.isWord ? 1 : 0
            }
            // nFeat L + 5: the last one is the task flag, 0 here (correcting); predict sets it.
        }
        guard let scores = try? core.score(ids, features: feats) else {
            return [Float](repeating: 0, count: words.count)
        }
        return scores.map { $0 * weight }
    }

    func quickScore(_ words: [String], leadingSpace: Bool) -> [Float] { score(words, leadingSpace: leadingSpace) }

    /// Next-word suggestions: scores the most frequent words of the enabled
    /// languages after the context (models from v6 on; earlier ones give
    /// poor suggestions).
    ///
    /// Same math as `score`, as matrix products over the whole shortlist
    /// (spindll, with Accelerate): ~0.2 ms for 2000 words where scoring them
    /// one by one took 3-10 ms, with the same top 10.
    func predict(count: Int, leadingSpace: Bool) -> [String] {
        let (shortlist, s) = predictionScores()
        // Top `count` in one pass.
        var best: [(score: Float, index: Int)] = []
        for i in s.indices where best.count < count || s[i] > best[best.count - 1].score {
            if best.count == count { best.removeLast() }
            let at = best.firstIndex { $0.score < s[i] } ?? best.count
            best.insert((s[i], i), at: at)
        }
        return best.map { shortlist[$0.index] }
    }

    /// The shortlist and each word's score after the context; `predict`
    /// takes the top of it.
    func predictionScores() -> (words: [String], scores: [Float]) {
        guard let lexicon, hasContext else { return ([], []) }
        // Round 10 on is trained with one or two languages enabled, so the list
        // is simply the most frequent words of whatever is on.
        // The model's own languages, not the word list's: with language
        // detection the list holds four, and words of the other two got wild
        // scores ("menos", "seiner" after "go to the").
        let mask = languages.reduce(UInt8(0)) { $0 | $1.bit }
        if shortlistMask != mask || shortlistLanguages != languages {
            shortlist = lexicon.completions("", limit: Self.shortlistSize, languages: mask).map(\.word)
            guard buildShortlist() else { return ([], []) }
            shortlistMask = mask
            shortlistLanguages = languages
        }
        guard !shortlist.isEmpty, let s = try? core.shortlistScores(), s.count == shortlist.count else {
            return ([], [])
        }
        // `weight` scales the scores as it does in `score`: it only matters
        // to their order when it's zero or negative.
        return (shortlist, weight == 1 ? s : s.map { $0 * weight })
    }

    /// Words considered for suggestions (must match the model).
    static let shortlistSize = 2000
    private var shortlist: [String] = []
    private var shortlistMask: UInt8?
    private var shortlistLanguages: [PredictionLanguage] = []

    /// Hands spindll the per-word part of the head's input, fixed for a
    /// shortlist and language set.
    private func buildShortlist() -> Bool {
        let bits = langBits()
        var ids: [[UInt32]] = []
        var feats = [Float](repeating: 0, count: shortlist.count * nFeat)
        for (r, word) in shortlist.enumerated() {
            ids.append(ngramIDs(word.lowercased().replacingOccurrences(of: "’", with: "'")))
            // The features `score` builds, with nothing typed.
            frequencyFeatures(word.lowercased(), bits, into: &feats, at: r * nFeat)
            if nFeat == nLang + 5 { feats[r * nFeat + nLang + 4] = 1 }  // task flag: suggesting
        }
        return (try? core.buildShortlist(ids, features: feats)) != nil
    }

    // MARK: Pieces

    /// The word's frequency in each enabled language (/8), the highest of
    /// them, and whether it's unknown in all of them.
    private func frequencyFeatures(_ word: String, _ bits: [Float], into feats: inout [Float], at: Int) {
        let z = zipfs(word)
        var zmax: Float = 0
        for l in 0..<nLang { feats[at + l] = z[l] * bits[l] / 8; zmax = max(zmax, z[l] * bits[l]) }
        feats[at + nLang] = zmax / 8
        feats[at + nLang + 1] = zmax == 0 ? 1 : 0
    }

    /// Only the languages the model knows: a 4-language model ignores Italian
    /// and Portuguese.
    private func langBits() -> [Float] {
        PredictionLanguage.allCases.prefix(nLang).map { languages.contains($0) ? 1 : 0 }
    }

    /// The word list's frequencies, one per model language (the list may
    /// hold more or fewer languages than the model).
    private func zipfs(_ word: String) -> [Float] {
        let z = lexicon?.zipfs(of: word) ?? []
        return (0..<nLang).map { $0 < z.count ? z[$0] : 0 }
    }

    /// The word as spindll takes it: its n-gram bucket ids.
    private func ngramIDs(_ word: String) -> [UInt32] {
        Self.ngrams(word, buckets: buckets, max: maxNG).map { UInt32($0) }
    }

    // MARK: Hashing (must match the model file)

    static func fnv1a(_ s: String) -> UInt32 {
        var h: UInt32 = 0x811C9DC5
        for b in s.utf8 { h = (h ^ UInt32(b)) &* 0x01000193 }
        return h
    }

    static func ngrams(_ word: String, buckets: Int, max: Int) -> [Int] {
        let w = Array("<" + word + ">")
        var out = [Int(fnv1a("W" + word) % UInt32(buckets))]
        for n in 2...4 where w.count >= n {
            for i in 0...(w.count - n) { out.append(Int(fnv1a(String(w[i..<i + n])) % UInt32(buckets))) }
        }
        return Array(out.prefix(max))
    }

    /// Lowercased words (letters with inner apostrophes) and . , ! ? ; :
    static func tokens(_ text: String) -> [String] {
        var out: [String] = [], cur = ""
        let chars = Array(text.lowercased().replacingOccurrences(of: "’", with: "'"))
        for (i, c) in chars.enumerated() {
            if c.isLetter {
                cur.append(c)
            } else if c == "'", !cur.isEmpty, i + 1 < chars.count, chars[i + 1].isLetter {
                cur.append(c)
            } else {
                if !cur.isEmpty { out.append(cur); cur = "" }
                if ".,!?;:".contains(c) { out.append(String(c)) }
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}

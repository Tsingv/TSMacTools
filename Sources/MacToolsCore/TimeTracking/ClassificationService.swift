import Foundation
import Observation
import SwiftData

/// Classifies activity contexts: user rules -> built-in rules -> cached AI -> async AI queue -> heuristic guess.
@MainActor
@Observable
public final class ClassificationService {
    public private(set) var categories: [CategoryDefinition] = []
    public private(set) var userRules: [UserRule] = []
    public private(set) var aiAvailability: AIAvailability
    public private(set) var queuedCount = 0
    public private(set) var reviewedKeys: Set<String> = []

    @ObservationIgnored private let modelContext: ModelContext
    @ObservationIgnored private let ai: any AIClassifying
    @ObservationIgnored private let appStoreCategoryProvider: (String) -> String?
    @ObservationIgnored private var engine = RuleEngine(rules: BuiltinRules.all)
    @ObservationIgnored private var cache: [String: AIClassification] = [:]
    @ObservationIgnored private var queue: [(key: String, context: ActivityContext)] = []
    @ObservationIgnored private var failedKeys: Set<String> = []
    @ObservationIgnored private var guesses: [String: String] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var categoryIndex: [String: CategoryDefinition] = [:]

    public init(
        modelContext: ModelContext,
        ai: any AIClassifying = NoOpClassifier(),
        appStoreCategoryProvider: @escaping (String) -> String? = { _ in nil }
    ) {
        self.modelContext = modelContext
        self.ai = ai
        self.appStoreCategoryProvider = appStoreCategoryProvider
        self.aiAvailability = ai.availability()
        seedCategoriesIfNeeded()
        reloadCategories()
        reloadRules()
        loadCache()
    }

    // MARK: Categories

    public func category(_ key: String) -> CategoryDefinition {
        categoryIndex[key] ?? categoryIndex[CategoryDefinition.uncategorizedKey]
            ?? CategoryDefinition.defaults.last!
    }

    public var categoryLookup: [String: CategoryDefinition] { categoryIndex }

    public func reloadCategories() {
        let records = (try? modelContext.fetch(FetchDescriptor<CategoryRecord>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        categories = records.map(\.definition)
        categoryIndex = Dictionary(categories.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }

    public func updateCategory(_ definition: CategoryDefinition) {
        let key = definition.key
        guard let record = try? modelContext.fetch(FetchDescriptor<CategoryRecord>(predicate: #Predicate { $0.key == key })).first else {
            return
        }
        record.name = definition.name
        record.colorHex = definition.colorHex
        record.isFocusTime = definition.isFocusTime
        record.isMeeting = definition.isMeeting
        record.blockInFocus = definition.blockInFocus
        record.isDoNotTrack = definition.isDoNotTrack
        record.hint = definition.hint
        try? modelContext.save()
        reloadCategories()
    }

    private func seedCategoriesIfNeeded() {
        let existing = Set(((try? modelContext.fetch(FetchDescriptor<CategoryRecord>())) ?? []).map(\.key))
        for (index, definition) in CategoryDefinition.defaults.enumerated() where !existing.contains(definition.key) {
            modelContext.insert(CategoryRecord(definition, sortOrder: index))
        }
        try? modelContext.save()
    }

    // MARK: Classification

    public func classify(_ context: ActivityContext) -> (categoryKey: String, source: ClassificationSource) {
        if let rule = engine.match(context) {
            return (rule.categoryKey, rule.source == .user ? .rule : .builtin)
        }
        if let cached = cache[context.classificationKey] {
            return (cached.categoryKey, .ai)
        }
        if enqueue(context) {
            return (CategoryDefinition.uncategorizedKey, .pending)
        }
        return (guess(context), .guess)
    }

    public func confidence(forKey key: String) -> AIConfidence? {
        cache[key]?.confidence
    }

    public func markReviewed(_ keys: some Sequence<String>) {
        let filtered = Array(Set(keys).filter { cache[$0] != nil && !reviewedKeys.contains($0) })
        guard !filtered.isEmpty else { return }
        let records = (try? modelContext.fetch(FetchDescriptor<AIClassificationRecord>(
            predicate: #Predicate { filtered.contains($0.key) }
        ))) ?? []
        for record in records { record.reviewed = true }
        try? modelContext.save()
        reviewedKeys.formUnion(records.map(\.key))
    }

    public func refreshAvailability() {
        let previous = aiAvailability
        aiAvailability = ai.availability()
        if aiAvailability != previous { retryPending() }
    }

    public func retryPending() {
        aiAvailability = ai.availability()
        failedKeys.removeAll()
        let pending = ClassificationSource.pending.rawValue
        let guessRaw = ClassificationSource.guess.rawValue
        let segments = (try? modelContext.fetch(FetchDescriptor<ActivitySegment>(
            predicate: #Predicate { $0.classificationSourceRaw == pending || $0.classificationSourceRaw == guessRaw }
        ))) ?? []
        for segment in segments where !enqueue(segment.context) && segment.classificationSource == .pending {
            segment.categoryKey = self.guess(segment.context)
            segment.classificationSource = .guess
        }
        try? modelContext.save()
    }

    @discardableResult
    private func enqueue(_ context: ActivityContext) -> Bool {
        let key = context.classificationKey
        guard aiAvailability == .available, !failedKeys.contains(key) else { return false }
        guard !queue.contains(where: { $0.key == key }) else { return true }
        queue.append((key, context))
        queuedCount = queue.count
        if worker == nil {
            worker = Task { [weak self] in await self?.drain() }
        }
        return true
    }

    private func drain() async {
        while let next = queue.first {
            do {
                let result = try await ai.classify(
                    next.context,
                    titles: titles(forKey: next.key, context: next.context),
                    categories: categories
                )
                store(result, forKey: next.key)
            } catch {
                failedKeys.insert(next.key)
                fallBackToGuess(next.context)
            }
            if !queue.isEmpty { queue.removeFirst() }
            queuedCount = queue.count
        }
        worker = nil
    }

    private func titles(forKey key: String, context: ActivityContext) -> [String] {
        let segments = (try? modelContext.fetch(FetchDescriptor<ActivitySegment>(
            predicate: #Predicate { $0.classificationKey == key }
        ))) ?? []
        var totals: [String: TimeInterval] = [:]
        for segment in segments {
            if let cleaned = segment.title.flatMap({ ActivityBlock.clean($0, appName: segment.appName) }) {
                totals[cleaned, default: 0] += segment.duration
            }
        }
        if let cleaned = context.title.flatMap({ ActivityBlock.clean($0, appName: context.appName) }) {
            totals[cleaned, default: 0] += 0
        }
        return totals.sorted { $0.value > $1.value }.prefix(5).map(\.key)
    }

    private func guess(_ context: ActivityContext) -> String {
        let key = context.classificationKey
        if let cached = guesses[key] { return cached }
        let appStoreCategory = context.domain == nil ? appStoreCategoryProvider(context.bundleID) : nil
        var category = CategoryGuess.category(for: context, appStoreCategory: appStoreCategory)
        if categoryIndex[category] == nil { category = CategoryDefinition.uncategorizedKey }
        guesses[key] = category
        return category
    }

    private func fallBackToGuess(_ context: ActivityContext) {
        let key = context.classificationKey
        let pending = ClassificationSource.pending.rawValue
        let segments = (try? modelContext.fetch(FetchDescriptor<ActivitySegment>(
            predicate: #Predicate { $0.classificationKey == key && $0.classificationSourceRaw == pending }
        ))) ?? []
        for segment in segments {
            segment.categoryKey = guess(context)
            segment.classificationSource = .guess
        }
        try? modelContext.save()
    }

    private func store(_ result: AIClassification, forKey key: String) {
        cache[key] = result
        if let existing = try? modelContext.fetch(FetchDescriptor<AIClassificationRecord>(predicate: #Predicate { $0.key == key })).first {
            if existing.categoryKey != result.categoryKey {
                existing.reviewed = false
                reviewedKeys.remove(key)
            }
            existing.categoryKey = result.categoryKey
            existing.confidenceRaw = result.confidence.rawValue
        } else {
            modelContext.insert(AIClassificationRecord(key: key, categoryKey: result.categoryKey, confidence: result.confidence))
        }
        let pending = ClassificationSource.pending.rawValue
        let guessRaw = ClassificationSource.guess.rawValue
        let segments = (try? modelContext.fetch(FetchDescriptor<ActivitySegment>(
            predicate: #Predicate {
                $0.classificationKey == key && ($0.classificationSourceRaw == pending || $0.classificationSourceRaw == guessRaw)
            }
        ))) ?? []
        for segment in segments {
            segment.categoryKey = result.categoryKey
            segment.classificationSource = .ai
        }
        try? modelContext.save()
    }

    private func loadCache() {
        let records = (try? modelContext.fetch(FetchDescriptor<AIClassificationRecord>())) ?? []
        cache = Dictionary(
            records.map { ($0.key, AIClassification(categoryKey: $0.categoryKey, confidence: $0.confidence)) },
            uniquingKeysWith: { a, _ in a }
        )
        reviewedKeys = Set(records.filter(\.reviewed).map(\.key))
    }

    // MARK: User Rules

    public func reloadRules() {
        userRules = (try? modelContext.fetch(FetchDescriptor<UserRule>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))) ?? []
        engine = RuleEngine(rules: BuiltinRules.all + userRules.map(\.rule))
    }

    public func addRule(field: RuleField, pattern: String, categoryKey: String) {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        for existing in userRules where existing.field == field && existing.pattern.lowercased() == trimmed.lowercased() {
            modelContext.delete(existing)
        }
        let record = UserRule(field: field, pattern: trimmed, categoryKey: categoryKey)
        modelContext.insert(record)
        try? modelContext.save()
        reloadRules()
        reclassify(affectedBy: record.rule)
    }

    public func deleteRule(_ rule: UserRule) {
        let matcher = rule.rule
        modelContext.delete(rule)
        try? modelContext.save()
        reloadRules()
        reclassify(affectedBy: matcher)
    }

    public func setManualCategory(_ categoryKey: String, for segment: ActivitySegment) {
        segment.categoryKey = categoryKey
        segment.classificationSource = .manual
        try? modelContext.save()
    }

    private func reclassify(affectedBy rule: Rule) {
        let manual = ClassificationSource.manual.rawValue
        let pattern = rule.pattern
        let predicate: Predicate<ActivitySegment>
        switch rule.field {
        case .bundleID:
            predicate = #Predicate { $0.classificationSourceRaw != manual && $0.bundleID.localizedStandardContains(pattern) }
        case .domain:
            predicate = #Predicate { $0.classificationSourceRaw != manual && $0.domain.flatMap { $0.localizedStandardContains(pattern) } == true }
        case .titleContains:
            predicate = #Predicate { $0.classificationSourceRaw != manual && $0.title.flatMap { $0.localizedStandardContains(pattern) } == true }
        case .urlContains:
            predicate = #Predicate { $0.classificationSourceRaw != manual && $0.url.flatMap { $0.localizedStandardContains(pattern) } == true }
        }
        let candidates = (try? modelContext.fetch(FetchDescriptor(predicate: predicate))) ?? []
        for segment in candidates where rule.matches(segment.context) {
            let (key, source) = classify(segment.context)
            segment.categoryKey = key
            segment.classificationSource = source
        }
        try? modelContext.save()
    }
}

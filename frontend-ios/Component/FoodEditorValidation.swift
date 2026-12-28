import Foundation

// Omitted nutrients are unknown; a submitted zero is a known amount.

public enum NutrientEditorValidationError: Error, Equatable, Sendable {
    case missingRequired([String])
    case invalidAmount(code: String)
    case amountTooLarge(code: String)
    case unknownNutrient(code: String)
    case duplicateNutrient(code: String)
}

public struct NutrientEditorRow: Identifiable, Equatable, Sendable {
    public let code: String
    public let name: String
    public let unit: String
    public let isRequired: Bool
    public var amount: String = ""

    public var id: String {
        code
    }
}

public struct NutrientEditorState: Equatable, Sendable {
    public private(set) var rows: [NutrientEditorRow]
    public let definitions: [NutrientDefinition]
    public let requiredCodes: [String]

    private let definitionsByCode: [String: NutrientDefinition]
    private let requiredUnits: [String: String]

    public init(
        definitions: [NutrientDefinition],
        initial: [NutrientAmountValue] = [],
        requiredCodes: [String] = CustomFoodNutrientCodes.required,
    ) {
        self.definitions = definitions
        self.requiredCodes = requiredCodes
        definitionsByCode = Dictionary(
            definitions.map { ($0.code, $0) },
            uniquingKeysWith: { first, _ in first },
        )
        requiredUnits = [
            NutrientCodes.energyKcal: "kcal",
            NutrientCodes.proteinG: "g",
            NutrientCodes.carbsG: "g",
            NutrientCodes.fatG: "g",
            NutrientCodes.fiberG: "g",
        ]

        let initialByCode = Dictionary(
            initial.map { ($0.code, $0) },
            uniquingKeysWith: { first, _ in first },
        )
        var rows: [NutrientEditorRow] = []
        var seen = Set<String>()

        for code in requiredCodes where !seen.contains(code) {
            let definition = definitionsByCode[code]
            // A missing definition must not let a malformed initial unit
            // override the canonical unit for a required nutrient.
            let fallbackUnit = requiredUnits[code]
                ?? initialByCode[code]?.unit
                ?? ""
            rows.append(
                NutrientEditorRow(
                    code: code,
                    name: definition?.name ?? code,
                    unit: definition?.unit ?? fallbackUnit,
                    isRequired: true,
                    amount: initialByCode[code]?.amount ?? "",
                ),
            )
            seen.insert(code)
        }

        for definition in definitions where !seen.contains(definition.code) {
            guard let value = initialByCode[definition.code] else { continue }
            rows.append(
                NutrientEditorRow(
                    code: definition.code,
                    name: definition.name,
                    unit: definition.unit,
                    isRequired: false,
                    amount: value.amount,
                ),
            )
            seen.insert(definition.code)
        }

        // Preserve an unknown initial nutrient visibly instead of silently
        // dropping data. Validation blocks saving until the user removes it.
        for value in initial where !seen.contains(value.code) {
            rows.append(
                NutrientEditorRow(
                    code: value.code,
                    name: value.code,
                    unit: value.unit,
                    isRequired: false,
                    amount: value.amount,
                ),
            )
            seen.insert(value.code)
        }

        self.rows = rows
    }

    public var availableOptionalDefinitions: [NutrientDefinition] {
        let used = Set(rows.map(\.code))
        return definitions
            .filter { !used.contains($0.code) }
            .sorted {
                if $0.category != $1.category {
                    return $0.category < $1.category
                }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
    }

    public mutating func setAmount(_ amount: String, for code: String) {
        guard let index = rows.firstIndex(where: { $0.code == code }) else { return }
        rows[index].amount = amount
    }

    @discardableResult
    public mutating func addOptional(code: String) -> Bool {
        guard let definition = definitionsByCode[code],
              !rows.contains(where: { $0.code == code })
        else { return false }
        rows.append(
            NutrientEditorRow(
                code: definition.code,
                name: definition.name,
                unit: definition.unit,
                isRequired: false,
                amount: "",
            ),
        )
        return true
    }

    public mutating func remove(code: String) {
        guard let row = rows.first(where: { $0.code == code }), !row.isRequired else {
            return
        }
        rows.removeAll { $0.code == code }
    }

    /// `saved` holds the stored rows of an edited food. One saved before the
    /// limits may keep its amounts until they change.
    public func validated(
        saved: NutrientEditorState? = nil,
    ) -> Result<[NutrientAmountValue], NutrientEditorValidationError> {
        var seen = Set<String>()
        var values: [NutrientAmountValue] = []
        var missing: [String] = []

        for row in rows {
            guard seen.insert(row.code).inserted else {
                return .failure(.duplicateNutrient(code: row.code))
            }
            // Required rows are created from the client's canonical required
            // set even when a partial nutrient catalog omits a definition.
            // They still carry the fallback unit and are accepted by the
            // catalog write contract; optional unknown rows stay blocked.
            guard definitionsByCode[row.code] != nil || row.isRequired else {
                return .failure(.unknownNutrient(code: row.code))
            }

            let raw = row.amount.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty {
                if row.isRequired {
                    missing.append(row.code)
                }
                continue
            }
            guard let amount = CatalogDecimal.parseNonNegative(raw),
                  row.unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            else {
                return .failure(.invalidAmount(code: row.code))
            }
            guard amount <= CatalogDecimal.maximumNutrientAmount
                || saved?.rows.contains(where: { $0.code == row.code && $0.amount == row.amount }) == true
            else {
                return .failure(.amountTooLarge(code: row.code))
            }
            values.append(
                NutrientAmountValue(
                    code: row.code,
                    amount: CatalogDecimal.canonical(amount),
                    unit: row.unit,
                ),
            )
        }

        if !missing.isEmpty {
            return .failure(.missingRequired(missing))
        }
        return .success(values)
    }

    public func validatedDecimals(
        saved: NutrientEditorState? = nil,
    ) -> Result<[ValidatedNutrient], NutrientEditorValidationError> {
        switch validated(saved: saved) {
        case let .failure(error):
            return .failure(error)
        case let .success(values):
            let parsed: [ValidatedNutrient] = values.compactMap { value in
                guard let amount = CatalogDecimal.parseNonNegative(value.amount) else {
                    return nil
                }
                return ValidatedNutrient(
                    code: value.code,
                    amount: amount,
                    unit: value.unit,
                )
            }
            guard parsed.count == values.count else {
                return .failure(.invalidAmount(code: values.first?.code ?? ""))
            }
            return .success(parsed)
        }
    }
}

public struct ValidatedNutrient: Equatable, Sendable {
    public let code: String
    public let amount: Decimal
    public let unit: String
}

public struct CustomFoodServingInput: Equatable, Sendable {
    public let unit: String
    public let gramsPerUnit: String

    public init(unit: String, gramsPerUnit: String) {
        self.unit = unit
        self.gramsPerUnit = gramsPerUnit
    }
}

public enum CustomFoodServingValidationError: Error, Equatable, Sendable {
    case unitRequired
    case unitDuplicate(unit: String)
    case gramsInvalid(unit: String)
    case gramsTooLarge(unit: String)
}

public enum CustomFoodServingValidator {
    public static func validate(
        _ servings: [CustomFoodServingInput],
        saved: [CustomFoodServingInput] = [],
    ) -> Result<[CustomFoodServingWrite], CustomFoodServingValidationError> {
        var servingWrites: [CustomFoodServingWrite] = []
        var servingUnits = Set<String>()
        for serving in servings {
            let unit = serving.unit.trimmingCharacters(in: .whitespacesAndNewlines)
            let gramsText = serving.gramsPerUnit.trimmingCharacters(in: .whitespacesAndNewlines)
            if unit.isEmpty, gramsText.isEmpty {
                continue
            }
            guard !unit.isEmpty else { return .failure(.unitRequired) }
            guard servingUnits.insert(unit).inserted else {
                return .failure(.unitDuplicate(unit: unit))
            }
            guard let grams = CatalogDecimal.parseNonNegative(gramsText), grams > 0 else {
                return .failure(.gramsInvalid(unit: unit))
            }
            guard grams <= CatalogDecimal.maximumQuantity || saved.contains(serving) else {
                return .failure(.gramsTooLarge(unit: unit))
            }
            servingWrites.append(
                CustomFoodServingWrite(
                    unit: unit,
                    gramsPerUnit: CatalogDecimal.round(grams),
                ),
            )
        }
        return .success(servingWrites)
    }
}

public enum CustomFoodFormError: Error, Equatable, Sendable {
    case nameRequired
    case nutrients(NutrientEditorValidationError)
    case servingUnitRequired
    case servingGramsInvalid(unit: String)
    case servingGramsTooLarge(unit: String)
    case servingUnitDuplicate(unit: String)
    case defaultPortionIncomplete
    case defaultAmountInvalid
    case defaultAmountTooLarge
    case defaultUnitUnsupported(unit: String)
}

public struct CustomFoodFormValues: Equatable, Sendable {
    public var name: String = ""
    public var brand: String = ""
    public var categoriesText: String = ""
    public var defaultQuantity: String = ""
    public var defaultUnit: String = ""
    public var servings: [CustomFoodServingInput] = []
    public var nutrientEditor: NutrientEditorState
    public var sourceURL: String?
    public var barcode: String?
    public static func parseCategories(_ text: String) -> [String] {
        var seen = Set<String>()
        var values: [String] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let normalized = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            values.append(normalized)
        }
        return values
    }

    public func validate(
        saved: CustomFoodFormValues? = nil,
    ) -> Result<CustomFoodWriteRequest, CustomFoodFormError> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.nameRequired) }

        let validatedNutrients: [ValidatedNutrient]
        switch nutrientEditor.validatedDecimals(saved: saved?.nutrientEditor) {
        case let .failure(error):
            return .failure(.nutrients(error))
        case let .success(values):
            validatedNutrients = values
        }

        let servingWrites: [CustomFoodServingWrite]
        switch CustomFoodServingValidator.validate(servings, saved: saved?.servings ?? []) {
        case let .failure(error):
            switch error {
            case .unitRequired:
                return .failure(.servingUnitRequired)
            case let .unitDuplicate(unit):
                return .failure(.servingUnitDuplicate(unit: unit))
            case let .gramsInvalid(unit):
                return .failure(.servingGramsInvalid(unit: unit))
            case let .gramsTooLarge(unit):
                return .failure(.servingGramsTooLarge(unit: unit))
            }
        case let .success(writes):
            servingWrites = writes
        }

        let defaultQuantityText = defaultQuantity
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultUnitText = defaultUnit
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultQuantityValue: Decimal?
        let defaultUnitValue: String?
        switch (defaultQuantityText.isEmpty, defaultUnitText.isEmpty) {
        case (true, true):
            defaultQuantityValue = nil
            defaultUnitValue = nil
        case (false, false):
            guard let amount = CatalogDecimal.parseNonNegative(defaultQuantityText),
                  amount > 0
            else {
                return .failure(.defaultAmountInvalid)
            }
            guard amount <= CatalogDecimal.maximumQuantity
                || (defaultQuantity == saved?.defaultQuantity && defaultUnit == saved?.defaultUnit)
            else {
                return .failure(.defaultAmountTooLarge)
            }
            if defaultUnitText != "g",
               !servingWrites.contains(where: { $0.unit == defaultUnitText })
            {
                return .failure(.defaultUnitUnsupported(unit: defaultUnitText))
            }
            defaultQuantityValue = CatalogDecimal.round(amount)
            defaultUnitValue = defaultUnitText
        default:
            return .failure(.defaultPortionIncomplete)
        }

        let brandText = brand.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(
            CustomFoodWriteRequest(
                name: trimmedName,
                brand: brandText.isEmpty ? nil : brandText,
                categories: Self.parseCategories(categoriesText),
                defaultQuantity: defaultQuantityValue,
                defaultUnit: defaultUnitValue,
                nutrients: validatedNutrients.map {
                    CustomFoodNutrientWrite(
                        code: $0.code,
                        amountPer100g: CatalogDecimal.round($0.amount),
                    )
                },
                servings: servingWrites,
                sourceURL: sourceURL,
                barcode: barcode,
            ),
        )
    }

    public func errorMessage(
        _ error: CustomFoodFormError,
        definitions: [NutrientDefinition],
    ) -> String {
        let names = Dictionary(
            definitions.map { ($0.code, $0.name) },
            uniquingKeysWith: { first, _ in first },
        )
        switch error {
        case .nameRequired:
            return String(localized: "library.editor.error.name")
        case let .nutrients(nutrientError):
            return nutrientErrorMessage(nutrientError, names: names)
        case .servingUnitRequired:
            return String(localized: "library.editor.error.servingUnit")
        case let .servingGramsInvalid(unit):
            return String(
                format: String(localized: "library.editor.error.servingGrams"),
                unit,
            )
        case let .servingGramsTooLarge(unit):
            return String(
                format: String(localized: "library.editor.error.servingGramsTooLarge"),
                unit,
            )
        case let .servingUnitDuplicate(unit):
            return String(
                format: String(localized: "library.editor.error.servingDuplicate"),
                unit,
            )
        case .defaultPortionIncomplete:
            return String(localized: "library.editor.error.defaultIncomplete")
        case .defaultAmountInvalid:
            return String(localized: "library.editor.error.defaultAmount")
        case .defaultAmountTooLarge:
            return String(localized: "library.editor.error.defaultAmountTooLarge")
        case let .defaultUnitUnsupported(unit):
            return String(
                format: String(localized: "library.editor.error.defaultUnit"),
                unit,
            )
        }
    }

    public func nutrientErrorMessage(
        _ error: NutrientEditorValidationError,
        names: [String: String]? = nil,
    ) -> String {
        let resolved = names ?? Dictionary(
            nutrientEditor.definitions.map { ($0.code, $0.name) },
            uniquingKeysWith: { first, _ in first },
        )
        switch error {
        case let .missingRequired(codes):
            let labels = codes.map { resolved[$0] ?? $0 }.joined(separator: ", ")
            return String(
                format: String(localized: "library.nutrient.missing"),
                labels,
            )
        case let .invalidAmount(code):
            return String(
                format: String(localized: "library.nutrient.invalid"),
                resolved[code] ?? code,
            )
        case let .amountTooLarge(code):
            return String(
                format: String(localized: "library.nutrient.tooLarge"),
                resolved[code] ?? code,
            )
        case let .unknownNutrient(code):
            return String(
                format: String(localized: "library.nutrient.unknown"),
                code,
            )
        case let .duplicateNutrient(code):
            return String(
                format: String(localized: "library.nutrient.duplicate"),
                resolved[code] ?? code,
            )
        }
    }
}

public enum AdHocLogFormError: Error, Equatable, Sendable {
    case nameRequired
    case quantityInvalid
    case quantityTooLarge
    case unitRequired
    case nutrients(NutrientEditorValidationError)
    case portionWeightRequired
    case portionWeightInvalid
    case portionWeightTooLarge
    case servingUnitRequired
    case servingUnitDuplicate(unit: String)
    case servingGramsInvalid(unit: String)
    case servingGramsTooLarge(unit: String)

    public func message(definitions: [NutrientDefinition]) -> String {
        let names = Dictionary(
            definitions.map { ($0.code, $0.name) },
            uniquingKeysWith: { first, _ in first },
        )
        switch self {
        case .nameRequired:
            return String(localized: "library.adHoc.error.name")
        case .quantityInvalid:
            return String(localized: "library.adHoc.error.quantity")
        case .quantityTooLarge:
            return String(localized: "amount.error.tooLarge")
        case .unitRequired:
            return String(localized: "library.adHoc.error.unit")
        case let .nutrients(error):
            switch error {
            case let .missingRequired(codes):
                let labels = codes.map { names[$0] ?? $0 }.joined(separator: ", ")
                return String(
                    format: String(localized: "library.nutrient.missing"),
                    labels,
                )
            case let .invalidAmount(code):
                return String(
                    format: String(localized: "library.nutrient.invalid"),
                    names[code] ?? code,
                )
            case let .amountTooLarge(code):
                return String(
                    format: String(localized: "library.nutrient.tooLarge"),
                    names[code] ?? code,
                )
            case let .unknownNutrient(code):
                return String(
                    format: String(localized: "library.nutrient.unknown"),
                    code,
                )
            case let .duplicateNutrient(code):
                return String(
                    format: String(localized: "library.nutrient.duplicate"),
                    names[code] ?? code,
                )
            }
        case .portionWeightRequired:
            return String(localized: "library.adHoc.error.portionWeightRequired")
        case .portionWeightInvalid:
            return String(localized: "library.adHoc.error.portionWeight")
        case .portionWeightTooLarge:
            return String(localized: "library.adHoc.error.portionWeightTooLarge")
        case .servingUnitRequired:
            return String(localized: "library.editor.error.servingUnit")
        case let .servingUnitDuplicate(unit):
            return String(
                format: String(localized: "library.editor.error.servingDuplicate"),
                unit,
            )
        case let .servingGramsInvalid(unit):
            return String(
                format: String(localized: "library.editor.error.servingGrams"),
                unit,
            )
        case let .servingGramsTooLarge(unit):
            return String(
                format: String(localized: "library.editor.error.servingGramsTooLarge"),
                unit,
            )
        }
    }
}

public struct AdHocLogFormValues: Equatable, Sendable {
    public var name: String = ""
    public var brand: String = ""
    public var date: LocalDiaryDate
    public var mealSlot: MealSlot?
    public var amount: String = "100"
    public var unit: String = "g"
    public var notes: String = ""
    public var nutrientEditor: NutrientEditorState
    public func validate(timeZone: String) -> Result<LogSubmissionDraft, AdHocLogFormError> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.nameRequired) }
        let trimmedUnit = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUnit.isEmpty else { return .failure(.unitRequired) }
        guard let quantity = CatalogDecimal.parseNonNegative(
            amount.trimmingCharacters(in: .whitespacesAndNewlines),
        ), quantity > 0 else {
            return .failure(.quantityInvalid)
        }
        guard quantity <= CatalogDecimal.maximumQuantity else {
            return .failure(.quantityTooLarge)
        }
        let nutrients: [NutrientAmountValue]
        switch nutrientEditor.validated() {
        case let .failure(error):
            return .failure(.nutrients(error))
        case let .success(values):
            nutrients = values.sorted { $0.code < $1.code }
        }
        let brandText = brand.trimmingCharacters(in: .whitespacesAndNewlines)
        let notesText = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(
            LogSubmissionDraft(
                item: .adHoc(
                    name: trimmedName,
                    brand: brandText.isEmpty ? nil : brandText,
                ),
                date: date,
                mealSlot: mealSlot,
                amount: CatalogDecimal.canonical(quantity),
                unit: trimmedUnit,
                notes: notesText.isEmpty ? nil : notesText,
                timeZone: timeZone,
                nutrients: nutrients,
            ),
        )
    }

    /// Builds the custom-food aggregate for "save food and log". The entered
    /// ad-hoc nutrients are totals for the given quantity, so a portion weight
    /// is required to derive per-100 g values.
    public func makeCustomFoodWriteRequest(
        portionWeightText: String,
        categoriesText: String,
        servings: [CustomFoodServingInput],
        barcode: String? = nil,
    ) -> Result<CustomFoodWriteRequest, AdHocLogFormError> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.nameRequired) }
        let trimmedUnit = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUnit.isEmpty else { return .failure(.unitRequired) }
        guard let quantity = CatalogDecimal.parseNonNegative(
            amount.trimmingCharacters(in: .whitespacesAndNewlines),
        ), quantity > 0 else {
            return .failure(.quantityInvalid)
        }
        guard quantity <= CatalogDecimal.maximumQuantity else {
            return .failure(.quantityTooLarge)
        }
        let nutrients: [ValidatedNutrient]
        switch nutrientEditor.validatedDecimals() {
        case let .failure(error):
            return .failure(.nutrients(error))
        case let .success(values):
            nutrients = values
        }

        let portionWeight: Decimal
        if trimmedUnit == "g" {
            portionWeight = quantity
        } else {
            let weightText = portionWeightText
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !weightText.isEmpty else {
                return .failure(.portionWeightRequired)
            }
            guard let parsedWeight = CatalogDecimal.parseNonNegative(weightText),
                  parsedWeight > 0
            else {
                return .failure(.portionWeightInvalid)
            }
            guard parsedWeight <= CatalogDecimal.maximumQuantity else {
                return .failure(.portionWeightTooLarge)
            }
            portionWeight = parsedWeight
        }
        guard portionWeight > 0 else { return .failure(.portionWeightInvalid) }

        let defaultQuantity = CatalogDecimal.round(quantity)
        guard defaultQuantity > 0 else { return .failure(.quantityInvalid) }

        var per100g: [CustomFoodNutrientWrite] = []
        for nutrient in nutrients {
            let amountPer100g = CatalogDecimal.round(nutrient.amount * 100 / portionWeight)
            guard amountPer100g.isFinite, amountPer100g <= CatalogDecimal.maximumNutrientAmount else {
                return .failure(.nutrients(.amountTooLarge(code: nutrient.code)))
            }
            per100g.append(
                CustomFoodNutrientWrite(code: nutrient.code, amountPer100g: amountPer100g),
            )
        }

        let suppliedServings: [CustomFoodServingWrite]
        switch CustomFoodServingValidator.validate(servings) {
        case let .failure(error):
            switch error {
            case .unitRequired:
                return .failure(.servingUnitRequired)
            case let .unitDuplicate(unit):
                return .failure(.servingUnitDuplicate(unit: unit))
            case let .gramsInvalid(unit):
                return .failure(.servingGramsInvalid(unit: unit))
            case let .gramsTooLarge(unit):
                return .failure(.servingGramsTooLarge(unit: unit))
            }
        case let .success(writes):
            suppliedServings = writes
        }

        var resultingServings = suppliedServings
        if trimmedUnit != "g",
           !suppliedServings.contains(where: { $0.unit == trimmedUnit })
        {
            let gramsPerUnit = CatalogDecimal.round(portionWeight / quantity)
            guard gramsPerUnit > 0 else { return .failure(.portionWeightInvalid) }
            guard gramsPerUnit <= CatalogDecimal.maximumQuantity else {
                return .failure(.portionWeightTooLarge)
            }
            resultingServings.append(
                CustomFoodServingWrite(unit: trimmedUnit, gramsPerUnit: gramsPerUnit),
            )
        }

        let brandText = brand.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(
            CustomFoodWriteRequest(
                name: trimmedName,
                brand: brandText.isEmpty ? nil : brandText,
                categories: CustomFoodFormValues.parseCategories(categoriesText),
                defaultQuantity: defaultQuantity,
                defaultUnit: trimmedUnit,
                nutrients: per100g,
                servings: resultingServings,
                barcode: barcode,
            ),
        )
    }

    public func savedFoodLogIntent(
        timeZone: String,
    ) -> Result<SavedFoodLogIntent, AdHocLogFormError> {
        let trimmedUnit = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUnit.isEmpty else { return .failure(.unitRequired) }
        guard let quantity = CatalogDecimal.parseNonNegative(
            amount.trimmingCharacters(in: .whitespacesAndNewlines),
        ), quantity > 0 else {
            return .failure(.quantityInvalid)
        }
        guard quantity <= CatalogDecimal.maximumQuantity else {
            return .failure(.quantityTooLarge)
        }
        let notesText = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(
            SavedFoodLogIntent(
                date: date,
                mealSlot: mealSlot,
                amount: CatalogDecimal.canonical(quantity),
                unit: trimmedUnit,
                notes: notesText.isEmpty ? nil : notesText,
                timeZone: timeZone,
            ),
        )
    }
}

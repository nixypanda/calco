module Data.Nutrition exposing
    ( Macro(..)
    , MacroTotals
    , NutrientAmount
    , NutritionSummary
    , Quantity
    , caloriesFrom
    , decoder
    , defaultCode
    , displayQuantityText
    , dominantMacro
    , emptySummary
    , macroTotals
    , nutrientsForQuantity
    , quantityDecoder
    , quantityEncoder
    , quantityText
    , safeAmount
    , scalePer100g
    , scaledSnapshotForQuantity
    , servingCaloriesText
    , servingGrams
    , sumNutrient
    , summaryDecoder
    , summaryToNutrients
    , summaryValue
    , totalsFromLogs
    )

import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode
import Lib.ListExtra as ListExtra
import Lib.Number as Number


type alias NutrientAmount =
    { code : String, amount : String, unit : String }


type alias NutritionSummary =
    { energyKcal : Maybe String
    , proteinG : Maybe String
    , carbsG : Maybe String
    , fatG : Maybe String
    , fiberG : Maybe String
    }


emptySummary : NutritionSummary
emptySummary =
    { energyKcal = Nothing, proteinG = Nothing, carbsG = Nothing, fatG = Nothing, fiberG = Nothing }


{-| Convert a `NutritionSummary` into a `List NutrientAmount` keyed by the
standard macro codes (`PROTEIN_G`, `CARBS_G`, `FAT_G`) so it can be
passed to `dominantMacro` (or `macroTotals` etc.). Missing or `Nothing`
fields become `"0"`.
-}
summaryToNutrients : NutritionSummary -> List NutrientAmount
summaryToNutrients summary =
    [ { code = "PROTEIN_G", amount = Maybe.withDefault "0" summary.proteinG, unit = "g" }
    , { code = "CARBS_G", amount = Maybe.withDefault "0" summary.carbsG, unit = "g" }
    , { code = "FAT_G", amount = Maybe.withDefault "0" summary.fatG, unit = "g" }
    ]


type alias MacroTotals =
    { protein : Float
    , carbs : Float
    , fat : Float
    , proteinPct : Float
    , carbsPct : Float
    , fatPct : Float
    }


type Macro
    = Protein
    | Carbs
    | Fat


{-| Find the dominant macro (highest calorie share) in a list of nutrients.
Protein and Carbs contribute 4 kcal/g, Fat 9 kcal/g. Tie-break order:
Protein > Carbs > Fat. Returns Nothing when all are zero or absent.
-}
dominantMacro : List NutrientAmount -> Maybe Macro
dominantMacro nutrients =
    let
        proteinG : Float
        proteinG =
            nutrientAmount "PROTEIN_G" nutrients

        carbsG : Float
        carbsG =
            nutrientAmount "CARBS_G" nutrients

        fatG : Float
        fatG =
            nutrientAmount "FAT_G" nutrients

        proteinKcal : Float
        proteinKcal =
            proteinG * 4

        carbsKcal : Float
        carbsKcal =
            carbsG * 4

        fatKcal : Float
        fatKcal =
            fatG * 9
    in
    if proteinKcal + carbsKcal + fatKcal <= 0 then
        Nothing

    else if proteinKcal >= carbsKcal && proteinKcal >= fatKcal then
        Just Protein

    else if carbsKcal >= proteinKcal && carbsKcal >= fatKcal then
        Just Carbs

    else
        Just Fat


decoder : Decoder NutrientAmount
decoder =
    Decode.map3 NutrientAmount
        (Decode.field "code" Decode.string)
        (Decode.field "amount" Decode.string)
        (Decode.field "unit" Decode.string)


summaryDecoder : Decoder NutritionSummary
summaryDecoder =
    Decode.map5 NutritionSummary
        (Decode.field "energy_kcal" (Decode.nullable Decode.string))
        (Decode.field "protein_g" (Decode.nullable Decode.string))
        (Decode.field "carbs_g" (Decode.nullable Decode.string))
        (Decode.field "fat_g" (Decode.nullable Decode.string))
        (Decode.field "fiber_g" (Decode.nullable Decode.string))


safeAmount : String -> Float
safeAmount raw =
    case String.toFloat raw of
        Just amount ->
            if amount < 0 then
                0

            else
                amount

        Nothing ->
            0


summaryValue : String -> List NutrientAmount -> Maybe NutrientAmount
summaryValue code entries =
    List.filter (\entry -> entry.code == code) entries |> List.head


macroTotals : List { item | nutrients : List NutrientAmount } -> MacroTotals
macroTotals logs =
    let
        protein : Float
        protein =
            sumNutrient "PROTEIN_G" logs

        carbs : Float
        carbs =
            sumNutrient "CARBS_G" logs

        fat : Float
        fat =
            sumNutrient "FAT_G" logs

        totalKcal : Float
        totalKcal =
            protein * 4 + carbs * 4 + fat * 9

        percent : Float -> Float
        percent kcal =
            if totalKcal > 0 then
                kcal / totalKcal * 100

            else
                0
    in
    { protein = protein
    , carbs = carbs
    , fat = fat
    , proteinPct = percent (protein * 4)
    , carbsPct = percent (carbs * 4)
    , fatPct = percent (fat * 9)
    }


sumNutrient : String -> List { item | nutrients : List NutrientAmount } -> Float
sumNutrient code logs =
    logs |> List.map (\log -> nutrientAmount code log.nutrients) |> List.sum


nutrientAmount : String -> List NutrientAmount -> Float
nutrientAmount code nutrients =
    summaryValue code nutrients |> Maybe.map (.amount >> safeAmount) |> Maybe.withDefault 0


servingGrams :
    { quantity | amount : String, unit : String }
    -> List { serving | unit : String, gramsPerUnit : String }
    -> Maybe Float
servingGrams quantity servings =
    let
        maybeAmount : Maybe Float
        maybeAmount =
            positiveAmount quantity.amount
    in
    case maybeAmount of
        Just amount ->
            if quantity.unit == "g" then
                Just amount

            else
                servings
                    |> List.filter (\serving -> serving.unit == quantity.unit)
                    |> List.head
                    |> Maybe.andThen (gramsFromServing amount)

        Nothing ->
            Nothing


scalePer100g :
    Float
    -> List { nutrient | code : String, amountPer100g : String, unit : String }
    -> List NutrientAmount
scalePer100g grams nutrients =
    let
        factor : Float
        factor =
            grams / 100
    in
    List.map
        (\nutrient ->
            { code = nutrient.code
            , amount = String.fromFloat (safeAmount nutrient.amountPer100g * factor)
            , unit = nutrient.unit
            }
        )
        nutrients


nutrientsForQuantity :
    { quantity | amount : String, unit : String }
    -> List { serving | unit : String, gramsPerUnit : String }
    -> List { nutrient | code : String, amountPer100g : String, unit : String }
    -> Maybe (List NutrientAmount)
nutrientsForQuantity quantity servings nutrients =
    servingGrams quantity servings |> Maybe.map (\grams -> scalePer100g grams nutrients)


scaledSnapshotForQuantity :
    { savedQuantity | amount : String, unit : String }
    -> { currentQuantity | amount : String, unit : String }
    -> List NutrientAmount
    -> Maybe (List NutrientAmount)
scaledSnapshotForQuantity saved current nutrients =
    Maybe.map3
        (\savedAmount currentAmount unitRatio ->
            scaleNutrients (currentAmount * unitRatio / savedAmount) nutrients
        )
        (positiveAmount saved.amount)
        (positiveAmount current.amount)
        (unitsPerSavedUnit saved.unit current.unit)


{-| How many of the saved unit one current unit is worth. Only mass units are
related by definition; a serving, cup or piece has no size the snapshot records.
-}
unitsPerSavedUnit : String -> String -> Maybe Float
unitsPerSavedUnit savedUnit currentUnit =
    if savedUnit == currentUnit then
        Just 1

    else
        Maybe.map2 (\savedGrams currentGrams -> currentGrams / savedGrams)
            (massUnitGrams savedUnit)
            (massUnitGrams currentUnit)


massUnitGrams : String -> Maybe Float
massUnitGrams unit =
    case unit of
        "g" ->
            Just 1

        "kg" ->
            Just 1000

        "mg" ->
            Just 0.001

        "ug" ->
            Just 0.000001

        _ ->
            Nothing


scaleNutrients : Float -> List NutrientAmount -> List NutrientAmount
scaleNutrients factor nutrients =
    List.map
        (\nutrient ->
            { nutrient | amount = String.fromFloat (safeAmount nutrient.amount * factor) }
        )
        nutrients


defaultCode : String
defaultCode =
    "g"


positiveAmount : String -> Maybe Float
positiveAmount raw =
    case String.toFloat raw of
        Just amount ->
            if amount > 0 then
                Just amount

            else
                Nothing

        Nothing ->
            Nothing


gramsFromServing : Float -> { serving | gramsPerUnit : String } -> Maybe Float
gramsFromServing amount serving =
    case positiveAmount serving.gramsPerUnit of
        Just gramsPerUnit ->
            Just (amount * gramsPerUnit)

        Nothing ->
            Nothing


type alias Quantity =
    { amount : String, unit : String }


quantityDecoder : Decoder Quantity
quantityDecoder =
    Decode.map2 Quantity (Decode.field "amount" Decode.string) (Decode.field "unit" Decode.string)


quantityEncoder : Quantity -> Encode.Value
quantityEncoder quantity =
    Encode.object
        [ ( "amount", Encode.string quantity.amount ), ( "unit", Encode.string quantity.unit ) ]


caloriesFrom : List NutrientAmount -> Float
caloriesFrom nutrients =
    nutrientAmount "ENERGY_KCAL" nutrients


totalsFromLogs : List { log | nutrients : List NutrientAmount } -> List NutrientAmount
totalsFromLogs logs =
    let
        allNutrients : List NutrientAmount
        allNutrients =
            logs |> List.concatMap .nutrients

        codes : List String
        codes =
            allNutrients |> List.map .code |> uniqueCodes

        units : List { code : String, unit : String }
        units =
            allNutrients
                |> List.map (\n -> { code = n.code, unit = n.unit })
                |> ListExtra.uniqueBy .code

        unitForCode : String -> String
        unitForCode code =
            List.filter (.code >> (==) code) units
                |> List.head
                |> Maybe.map .unit
                |> Maybe.withDefault ""
    in
    codes
        |> List.map
            (\code ->
                { code = code
                , amount =
                    allNutrients
                        |> List.filter (.code >> (==) code)
                        |> List.map (.amount >> safeAmount)
                        |> List.sum
                        |> String.fromFloat
                , unit = unitForCode code
                }
            )


uniqueCodes : List String -> List String
uniqueCodes =
    ListExtra.uniqueBy identity


quantityText : Quantity -> String
quantityText quantity =
    quantity.amount ++ " " ++ quantity.unit


displayQuantityText : Quantity -> String
displayQuantityText quantity =
    Number.toFixedTrimmedFromString 2 quantity.amount ++ " " ++ quantity.unit


servingCaloriesText : { item | nutritionSummary : NutritionSummary } -> Maybe String
servingCaloriesText item =
    item.nutritionSummary.energyKcal
        |> Maybe.map
            (\kcal ->
                String.fromInt (round (safeAmount kcal)) ++ " kcal"
            )

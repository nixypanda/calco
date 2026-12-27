module Component.FoodEditorLogTest exposing (tests)

import Component.FoodEditor as Editor
    exposing
        ( FormModel
        , LogPersistence(..)
        , NutrientRow
        )
import Expect
import Fuzz
import I18n
import Lib.Date as LocalDate
import Test exposing (Test, describe, fuzz3, test)
import Translations.Ids exposing (TranslationId(..))
import View.Nutrients as Nutrients


tests : Test
tests =
    describe "Component.FoodEditor food-log mode"
        [ validateLogBranches
        , customFoodFromLogScaling
        ]


validateLogBranches : Test
validateLogBranches =
    test "log validation rejects negative and duplicate nutrients and a zero portion" <|
        \_ ->
            let
                form : FormModel
                form =
                    logForm basePortion LogAdHocOnly coreNutrients

                negative : FormModel
                negative =
                    { form
                        | nutrients =
                            setAmount "PROTEIN_G" "-1" form.nutrients
                    }

                duplicate : FormModel
                duplicate =
                    { form
                        | nutrients =
                            coreNutrients ++ [ { code = "FAT_G", amount = "1", unit = "g" } ]
                    }

                zeroWeight : FormModel
                zeroWeight =
                    logForm basePortion
                        (SaveCustomFoodThenLog { portionWeight = "0" })
                        coreNutrients

                expectedNegative : String
                expectedNegative =
                    I18n.en
                        (TidFoodEditorErrorZeroOrGreater
                            (Nutrients.nutrientLabel I18n.defaultLanguage "PROTEIN_G")
                        )

                expectedWeight : String
                expectedWeight =
                    I18n.en
                        (TidFoodEditorErrorGreaterThanZero
                            (I18n.en TidFoodEditorLabelPortionWeight)
                        )
            in
            Expect.all
                [ \_ ->
                    Editor.validateLog negative |> Expect.equal (Err expectedNegative)
                , \_ ->
                    Editor.validateLog duplicate
                        |> Expect.equal (Err (I18n.en TidFoodEditorErrorDuplicateNutrient))
                , \_ ->
                    Editor.validateLog zeroWeight |> Expect.equal (Err expectedWeight)
                ]
                ()


{-| Property: per-100-g values are the logged totals divided by the portion
weight and multiplied by 100; serving grams are weight divided by quantity.
-}
customFoodFromLogScaling : Test
customFoodFromLogScaling =
    fuzz3 (Fuzz.intRange 10 1000)
        (Fuzz.intRange 0 10000)
        (Fuzz.intRange 1 10)
        "custom food payload converts logged totals to per-100-g values"
    <|
        \weight amount quantity ->
            let
                form : FormModel
                form =
                    logForm
                        { date = "2026-09-14"
                        , quantity = String.fromInt quantity
                        , unit = "piece"
                        }
                        (SaveCustomFoodThenLog { portionWeight = String.fromInt weight })
                        (energyNutrients amount)

                expected :
                    Result
                        String
                        { amountPer100g : Maybe Float
                        , gramsPerUnit : Maybe Float
                        , defaultQuantity : Maybe String
                        , defaultUnit : Maybe String
                        }
                expected =
                    Ok
                        { amountPer100g = Just (toFloat amount * 100 / toFloat weight)
                        , gramsPerUnit = Just (toFloat weight / toFloat quantity)
                        , defaultQuantity = Just (String.fromInt quantity)
                        , defaultUnit = Just "piece"
                        }
            in
            Editor.toCustomFoodFromLogRequest form
                |> Result.map
                    (\request ->
                        { amountPer100g =
                            request.nutrients |> List.head |> Maybe.map .amountPer100g
                        , gramsPerUnit =
                            request.servings |> List.head |> Maybe.map .gramsPerUnit
                        , defaultQuantity = request.defaultQuantity
                        , defaultUnit = request.defaultUnit
                        }
                    )
                |> Expect.equal expected



-- HELPERS


type alias Portion =
    { date : String, quantity : String, unit : String }


setAmount : String -> String -> List NutrientRow -> List NutrientRow
setAmount code value rows =
    List.map
        (\row ->
            if row.code == code then
                { row | amount = value }

            else
                row
        )
        rows


logForm : Portion -> LogPersistence -> List NutrientRow -> FormModel
logForm portion persistence nutrients =
    let
        base : FormModel
        base =
            Editor.emptyLogForm (LocalDate.fromString portion.date) Nothing Nothing
    in
    { base
        | name = "Paneer wrap"
        , nutrients = nutrients
        , ctx =
            Editor.FoodLogCtx
                { date = portion.date
                , mealSlot = Nothing
                , quantity = portion.quantity
                , unit = portion.unit
                , notes = ""
                }
                persistence
    }


basePortion : Portion
basePortion =
    { date = "2026-09-14", quantity = "1", unit = "serving" }


coreNutrients : List NutrientRow
coreNutrients =
    [ { code = "ENERGY_KCAL", amount = "520", unit = "kcal" }
    , { code = "PROTEIN_G", amount = "24", unit = "g" }
    , { code = "CARBS_G", amount = "48", unit = "g" }
    , { code = "FAT_G", amount = "25", unit = "g" }
    ]


energyNutrients : Int -> List NutrientRow
energyNutrients amount =
    [ { code = "ENERGY_KCAL", amount = String.fromInt amount, unit = "kcal" }
    , { code = "PROTEIN_G", amount = "0", unit = "g" }
    , { code = "CARBS_G", amount = "0", unit = "g" }
    , { code = "FAT_G", amount = "0", unit = "g" }
    ]

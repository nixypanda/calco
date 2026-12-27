module Component.FoodLogFormTest exposing (tests)

import Api.Foods exposing (ProductDetail)
import Component.FoodLogForm as FoodLogForm
import Data.FoodLog as FoodLog exposing (FoodLog)
import Data.ItemRef as ItemRef
import Data.MealSlot exposing (MealSlot(..))
import Data.Nutrition as Nutrition exposing (Quantity)
import Expect
import Fuzz
import Support.Fixtures as Fixtures
import Support.Fuzz as SupportFuzz
import Test exposing (Test, describe, fuzz, test)


tests : Test
tests =
    describe "Component.FoodLogForm"
        [ amountRequired, payloadBranches, rawPreservation, quickAmounts ]


quickAmounts : Test
quickAmounts =
    let
        food : ProductDetail
        food =
            { id = "food-1"
            , source = "USER"
            , sourceId = Nothing
            , visibility = "private"
            , barcode = Nothing
            , name = "Yogurt"
            , brand = Nothing
            , categories = []
            , defaultQuantity = Nothing
            , defaultUnit = Nothing
            , nutritionSummary = { per100g = Nutrition.emptySummary }
            , nutrients = []
            , servings = [ { unit = "cup", gramsPerUnit = "245" } ]
            , allowedUnits =
                [ { code = "g", name = "Gram", kind = "mass" }
                , { code = "cup", name = "Cup", kind = "serving" }
                ]
            , sourceUrl = Nothing
            }

        labels : List Quantity -> List String
        labels history =
            FoodLogForm.quickAmounts (Just food) history
                |> List.map Nutrition.displayQuantityText
    in
    describe "quick amounts"
        [ test "the two most used portions in units the food still allows" <|
            \_ ->
                labels
                    [ Quantity "170" "g"
                    , Quantity "170.000000" "g"
                    , Quantity "2" "slice"
                    , Quantity "1" "cup"
                    , Quantity "50" "g"
                    ]
                    |> Expect.equal [ "170 g", "1 cup" ]
        , test "the food's serving before there is any usable history" <|
            \_ ->
                labels [ Quantity "2" "slice" ] |> Expect.equal [ "1 cup" ]
        , test "picking one replaces both amount and unit" <|
            \_ ->
                FoodLogForm.initLogFormFromFood Nothing food
                    |> FoodLogForm.update
                        (FoodLogForm.QuickAmountPicked (Quantity "170" "g"))
                    |> (\form -> ( form.amount, form.unit ))
                    |> Expect.equal ( "170", "g" )
        ]


rawPreservation : Test
rawPreservation =
    test "log quantity keeps full 6dp wire precision through prefill and untouched save" <|
        \_ ->
            let
                log : FoodLog
                log =
                    { id = "log-1"
                    , logDate = Fixtures.today
                    , deviceTimezone = Nothing
                    , mealSlot = Just Lunch
                    , item =
                        FoodLog.ProductLogItem { id = "food-1", name = "Apple", brand = Nothing }
                    , quantity = { amount = "33.333333", unit = "g" }
                    , nutrients = []
                    , notes = Just "Good"
                    }

                form : FoodLogForm.Model
                form =
                    FoodLogForm.initLogFormFromLog log

                edited : FoodLogForm.Model
                edited =
                    FoodLogForm.update (FoodLogForm.NotesChanged "Updated") form

                applied : FoodLogForm.Model
                applied =
                    FoodLogForm.applyQuantityDefault { amount = "28.349523", unit = "oz" } form
            in
            Expect.all
                [ \_ -> form.amount |> Expect.equal "33.333333"
                , \_ ->
                    FoodLogForm.createUpdateLogRequest edited
                        |> Result.map .quantity
                        |> Expect.equal (Ok { amount = "33.333333", unit = "g" })
                , \_ -> applied.amount |> Expect.equal "28.349523"
                , \_ ->
                    FoodLogForm.createUpdateLogRequest applied
                        |> Result.map .quantity
                        |> Expect.equal (Ok { amount = "28.349523", unit = "oz" })
                ]
                ()


amountRequired : Test
amountRequired =
    test "amount is required for create and update payloads" <|
        \_ ->
            Expect.all
                [ \_ ->
                    FoodLogForm.createProductLogRequest Fixtures.today
                        Nothing
                        "food-1"
                        (model " " "g" Nothing "")
                        |> Expect.equal (Err FoodLogForm.AmountRequired)
                , \_ ->
                    FoodLogForm.createUpdateLogRequest (model " " "g" Nothing "")
                        |> Expect.equal (Err FoodLogForm.AmountRequired)
                ]
                ()


{-| Request branch property: the create payload maps the item and typed portion;
the update payload maps the same portion without an item. Both trim notes and
blank notes become Nothing, while the update payload always carries the slot.
-}
payloadBranches : Test
payloadBranches =
    fuzz payloadInput "create and update payloads map the portion, meal slot, and notes" <|
        \input ->
            let
                formModel : FoodLogForm.Model
                formModel =
                    model input.portion input.unit input.mealSlot input.notes

                expectedQuantity : { amount : String, unit : String }
                expectedQuantity =
                    { amount = input.portion, unit = input.unit }
            in
            Expect.all
                [ \_ ->
                    FoodLogForm.createProductLogRequest Fixtures.today Nothing "food-1" formModel
                        |> Result.map
                            (\request ->
                                { item = request.item
                                , quantity = request.quantity
                                , mealSlot = request.mealSlot
                                , notes = request.notes
                                }
                            )
                        |> Expect.equal
                            (Ok
                                { item = { itemType = ItemRef.Product, id = "food-1" }
                                , quantity = expectedQuantity
                                , mealSlot = input.mealSlot
                                , notes = expectedNotes input.notes
                                }
                            )
                , \_ ->
                    FoodLogForm.createUpdateLogRequest formModel
                        |> Result.map
                            (\request ->
                                { mealSlot = request.mealSlot
                                , quantity = request.quantity
                                , notes = request.notes
                                }
                            )
                        |> Expect.equal
                            (Ok
                                { mealSlot = input.mealSlot
                                , quantity = expectedQuantity
                                , notes = expectedNotes input.notes
                                }
                            )
                ]
                ()



-- HELPERS


type alias PayloadInput =
    { mealSlot : Maybe MealSlot
    , portion : String
    , unit : String
    , notes : String
    }


payloadInput : Fuzz.Fuzzer PayloadInput
payloadInput =
    Fuzz.map4 PayloadInput SupportFuzz.maybeMealSlot amount unit Fuzz.string


model : String -> String -> Maybe MealSlot -> String -> FoodLogForm.Model
model amountValue unitValue mealSlot notes =
    { amount = amountValue
    , unit = unitValue
    , mealSlot = mealSlot
    , notes = notes
    , openDropdown = FoodLogForm.NoDropdownOpen
    , submitState = FoodLogForm.SubmitIdle
    }


amount : Fuzz.Fuzzer String
amount =
    Fuzz.oneOfValues [ "1", "2", "0.5", "100" ]


unit : Fuzz.Fuzzer String
unit =
    Fuzz.oneOfValues [ "g", "serving" ]


expectedNotes : String -> Maybe String
expectedNotes raw =
    let
        trimmed : String
        trimmed =
            String.trim raw
    in
    if String.isEmpty trimmed then
        Nothing

    else
        Just trimmed

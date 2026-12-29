module Page.FoodLog.EntryTest exposing (tests)

import Api.Client as Client
import Api.Foods exposing (UnitItem)
import Api.Logs as Logs
import Component.FoodLogForm as FoodLogForm
import Data.Food exposing (ProductDetail)
import Data.FoodLog as FoodLog exposing (FoodLog)
import Data.MealSlot exposing (MealSlot(..))
import Data.Route exposing (Route(..))
import Element
import Expect
import Html.Attributes as Attr
import Lib.Date exposing (LocalDate)
import Page.FoodLog.Entry as FoodLogEntry
import Support.ErrorState as ErrorState
import Support.Fixtures as Fixtures
import Support.Story as Story
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector


tests : Test
tests =
    describe "Page.FoodLog.Entry"
        [ test "a user edits and saves a food log" <|
            \_ ->
                productLoaded
                    |> step (FoodLogEntry.FormMsg (FoodLogForm.AmountChanged "4"))
                    |> step (FoodLogEntry.FormMsg (FoodLogForm.NotesChanged "Updated"))
                    |> step FoodLogEntry.SubmitClicked
                    |> step (FoodLogEntry.UpdateCompleted (Err Client.NetworkError))
                    |> step FoodLogEntry.SubmitClicked
                    |> step (FoodLogEntry.UpdateCompleted (Ok updatedLog))
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal (FoodLogEntry.LogUpdated sampleDate)
                        )
        , test "a log changed elsewhere keeps the draft and offers a reload" <|
            \_ ->
                productLoaded
                    |> step (FoodLogEntry.FormMsg (FoodLogForm.NotesChanged "Mine"))
                    |> step FoodLogEntry.SubmitClicked
                    |> step (FoodLogEntry.UpdateCompleted (Err ErrorState.conflict))
                    |> finish
                        (\( model, _ ) ->
                            Expect.all
                                [ FoodLogEntry.contentView ErrorState.viewEnv
                                    >> ErrorState.expectReloadAfterConflict
                                        { draft = "Mine", reload = FoodLogEntry.ReloadClicked }
                                , FoodLogEntry.update FoodLogEntry.ReloadClicked
                                    >> (\( _, _, outMsg ) -> outMsg)
                                    >> Expect.equal (FoodLogEntry.RequestInitialData "log-1")
                                ]
                                model
                        )
        , test "notes-only edit preserves full 6dp quantity on save" <|
            \_ ->
                preciseProductLoaded
                    |> step (FoodLogEntry.FormMsg (FoodLogForm.NotesChanged "Updated notes"))
                    |> step FoodLogEntry.SubmitClicked
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg
                                |> Expect.equal
                                    (FoodLogEntry.RequestUpdateLog "log-1"
                                        { mealSlot = Just Lunch
                                        , quantity = { amount = "33.333333", unit = "serving" }
                                        , notes = Just "Updated notes"
                                        , expectedUpdatedAt = "2026-08-18T10:00:00.123456Z"
                                        }
                                    )
                        )
        , describe "totals follow the quantity on screen" <|
            [ test "an unchanged quantity shows the saved totals" <|
                \_ ->
                    mealLoaded
                        |> expectCalories (Just "400")
            , test "the saved totals stay until the quantity changes, as on the server" <|
                \_ ->
                    Expect.all
                        [ \_ -> foodLoaded |> expectCalories (Just "120")
                        , \_ ->
                            foodLoaded
                                |> step (FoodLogEntry.FormMsg (FoodLogForm.NotesChanged "Late"))
                                |> expectCalories (Just "120")
                        , \_ ->
                            foodLoaded
                                |> step (FoodLogEntry.FormMsg (FoodLogForm.AmountChanged "4"))
                                |> expectCalories (Just "100")
                        ]
                        ()
            , test "a unit the saved totals cannot be converted to hides them" <|
                \_ ->
                    mealLoaded
                        |> step (FoodLogEntry.FormMsg (FoodLogForm.UnitChanged "g"))
                        |> expectCalories Nothing
            , test "an empty or invalid amount hides the totals" <|
                \_ ->
                    Expect.all
                        (List.map
                            (\amount _ ->
                                mealLoaded
                                    |> step
                                        (FoodLogEntry.FormMsg
                                            (FoodLogForm.AmountChanged amount)
                                        )
                                    |> expectCalories Nothing
                            )
                            [ "", "abc", "0" ]
                        )
                        ()
            , test "another mass unit converts the saved totals" <|
                \_ ->
                    weighedMealLoaded
                        |> step (FoodLogEntry.FormMsg (FoodLogForm.UnitChanged "kg"))
                        |> step (FoodLogEntry.FormMsg (FoodLogForm.AmountChanged "0.1"))
                        |> expectCalories (Just "200")
            ]
        , test "history offers quick amounts without touching the saved portion" <|
            \_ ->
                let
                    history : Journey
                    history =
                        foodLoaded
                            |> step
                                (FoodLogEntry.LastUsedLoaded "log-1"
                                    (Ok { items = [ recentItem ] })
                                )
                in
                Expect.all
                    [ \_ -> history |> expectCalories (Just "120")
                    , \_ ->
                        history
                            |> finish
                                (\( model, _ ) ->
                                    FoodLogEntry.contentView ErrorState.viewEnv model
                                        |> Element.layout []
                                        |> Query.fromHtml
                                        |> Query.has [ Selector.text "3 serving" ]
                                )
                    , \_ ->
                        foodLoaded
                            |> step
                                (FoodLogEntry.LastUsedLoaded "log-1"
                                    (Err Fixtures.unauthorized)
                                )
                            |> finish
                                (\( _, outMsg ) ->
                                    outMsg |> Expect.equal FoodLogEntry.SessionExpired
                                )
                    ]
                    ()
        , test "a user deletes a food log" <|
            \_ ->
                mealLoaded
                    |> step FoodLogEntry.DeleteClicked
                    |> step FoodLogEntry.ConfirmDeleteClicked
                    |> step (FoodLogEntry.DeleteCompleted (Err Client.NetworkError))
                    |> step FoodLogEntry.ConfirmDeleteClicked
                    |> step (FoodLogEntry.DeleteCompleted (Ok ()))
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg
                                |> Expect.equal
                                    (FoodLogEntry.LogDeleted sampleDate
                                        (DiaryDay Nothing Nothing)
                                    )
                        )
        ]



-- STORY PIPELINE


type alias Journey =
    Story.Journey FoodLogEntry.Model FoodLogEntry.OutMsg


step : FoodLogEntry.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd FoodLogEntry.update)


finish :
    (( FoodLogEntry.Model, FoodLogEntry.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


productLoaded : Journey
productLoaded =
    Story.start
        ( FoodLogEntry.init "log-1"
            |> Tuple.first
            |> Story.runSteps stepModel
                [ FoodLogEntry.UnitsLoaded (Ok { items = [ gram ] })
                , FoodLogEntry.LogLoaded "log-1" (Ok productLog)
                , FoodLogEntry.ProductDetailLoaded (Err Client.NetworkError)
                ]
        , FoodLogEntry.NoOp
        )


foodLoaded : Journey
foodLoaded =
    productLoaded |> step (FoodLogEntry.ProductDetailLoaded (Ok editedFood))


{-| Changed since the log was saved: two servings now hold 50 kcal, not 120.
-}
editedFood : ProductDetail
editedFood =
    { id = "food-1"
    , source = "USER"
    , sourceId = Nothing
    , visibility = "PRIVATE"
    , barcode = Nothing
    , name = "Apple"
    , brand = Just "Local"
    , categories = []
    , defaultQuantity = Nothing
    , defaultUnit = Nothing
    , nutritionSummary = { per100g = Fixtures.emptySummary }
    , nutrients =
        [ { code = "ENERGY_KCAL"
          , amountPer100g = "50"
          , unit = "kcal"
          , source = Nothing
          , confidence = Nothing
          }
        ]
    , servings = [ { unit = "serving", gramsPerUnit = "50" } ]
    , allowedUnits = []
    , sourceUrl = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


recentItem : Logs.RecentItem
recentItem =
    { item = FoodLog.ProductLogItem { id = "food-1", name = "Apple", brand = Just "Local" }
    , lastUsedDate = sampleDate
    , mealSlot = Just Lunch
    , quantity = { amount = "3", unit = "serving" }
    , nutritionSummary = Fixtures.emptySummary
    , topQuantities = [ { quantity = { amount = "3", unit = "serving" }, logCount = 2 } ]
    }


preciseProductLoaded : Journey
preciseProductLoaded =
    Story.start
        ( FoodLogEntry.init "log-1"
            |> Tuple.first
            |> Story.runSteps stepModel
                [ FoodLogEntry.UnitsLoaded (Ok { items = [ gram ] })
                , FoodLogEntry.LogLoaded "log-1" (Ok preciseProductLog)
                , FoodLogEntry.ProductDetailLoaded (Err Client.NetworkError)
                ]
        , FoodLogEntry.NoOp
        )


preciseProductLog : FoodLog
preciseProductLog =
    { productLog | quantity = { amount = "33.333333", unit = "serving" } }


mealLoaded : Journey
mealLoaded =
    Story.start
        ( FoodLogEntry.init "log-2"
            |> Tuple.first
            |> Story.runSteps stepModel
                [ FoodLogEntry.UnitsLoaded (Ok { items = [ gram ] })
                , FoodLogEntry.LogLoaded "log-2" (Ok mealLog)
                ]
        , FoodLogEntry.NoOp
        )


weighedMealLoaded : Journey
weighedMealLoaded =
    Story.start
        ( FoodLogEntry.init "log-2"
            |> Tuple.first
            |> Story.runSteps stepModel
                [ FoodLogEntry.UnitsLoaded (Ok { items = [ gram ] })
                , FoodLogEntry.LogLoaded "log-2"
                    (Ok { mealLog | quantity = { amount = "200", unit = "g" } })
                ]
        , FoodLogEntry.NoOp
        )


{-| `Just` is the energy figure on screen; `Nothing` means the page says the
totals are unavailable and shows no table of them.
-}
expectCalories : Maybe String -> Journey -> Expect.Expectation
expectCalories expected =
    finish
        (\( model, _ ) ->
            let
                card : Query.Single FoodLogEntry.Msg
                card =
                    FoodLogEntry.contentView ErrorState.viewEnv model
                        |> Element.layout []
                        |> Query.fromHtml
                        |> Query.find
                            [ Selector.attribute
                                (Attr.attribute "data-testid" "nutrition-card")
                            ]
            in
            case expected of
                Just calories ->
                    card |> Query.has [ Selector.exactText calories ]

                Nothing ->
                    card
                        |> Expect.all
                            [ Query.has [ Selector.exactText "Unavailable" ]
                            , Query.hasNot [ Selector.exactText "400" ]
                            ]
        )


stepModel : FoodLogEntry.Msg -> FoodLogEntry.Model -> FoodLogEntry.Model
stepModel =
    Story.modelFromUpdate FoodLogEntry.update


sampleDate : LocalDate
sampleDate =
    Fixtures.date "2026-06-04"


productLog : FoodLog
productLog =
    { id = "log-1"
    , logDate = sampleDate
    , deviceTimezone = Just "Asia/Kolkata"
    , mealSlot = Just Lunch
    , item =
        FoodLog.ProductLogItem { id = "food-1", name = "Apple", brand = Just "Local" }
    , quantity = { amount = "2", unit = "serving" }
    , nutrients =
        [ { code = "ENERGY_KCAL", amount = "120", unit = "kcal" } ]
    , notes = Just "Good"
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


mealLog : FoodLog
mealLog =
    { productLog
        | id = "log-2"
        , item = FoodLog.MealLogItem { id = "meal-1", name = "Lunch meal" }
        , nutrients =
            [ { code = "ENERGY_KCAL", amount = "400", unit = "kcal" } ]
    }


updatedLog : FoodLog
updatedLog =
    { productLog
        | quantity = { amount = "4", unit = "serving" }
        , notes = Just "Updated"
    }


gram : UnitItem
gram =
    { code = "g", name = "Gram", kind = "mass" }

module Page.Meal.EditTest exposing (tests)

import Api.Client as Client
import Api.Meals exposing (Meal)
import Component.Meal.Form as Common
import Data.ItemRef as ItemRef
import Data.Route exposing (Route(..))
import Expect
import Page.Meal.Edit as MealEdit
import Support.ErrorState as ErrorState
import Support.Story as Story
import Test exposing (Test, describe, test)
import Translations.Util exposing (Language(..))


tests : Test
tests =
    describe "Page.Meal.Edit"
        [ test "a user edits a meal and saves it" <|
            \_ ->
                editedMeal
                    |> step MealEdit.SubmitClicked
                    |> step (MealEdit.SaveCompleted (Ok updatedMeal))
                    |> finish
                        (\( saved, completionOut ) ->
                            { screen = toScreen saved
                            , finalOut = completionOut
                            }
                                |> Expect.equal
                                    { screen =
                                        { name = "Lunch bowl"
                                        , components = [ ( "food-1", "3", "serving" ) ]
                                        , disabled = False
                                        , submitError = Nothing
                                        }
                                    , finalOut = MealEdit.Navigate (MealShow "meal-1")
                                    }
                        )
        , test "a failed save can be retried" <|
            \_ ->
                editedMeal
                    |> step MealEdit.SubmitClicked
                    |> step (MealEdit.SaveCompleted (Err Client.NetworkError))
                    |> step MealEdit.SubmitClicked
                    |> finish
                        (\( model, outMsg ) ->
                            { request = updateRequest outMsg
                            , disabled = (toScreen model).disabled
                            }
                                |> Expect.equal
                                    { request = Just (update lunchBowlRequest)
                                    , disabled = True
                                    }
                        )
        , test "untouched save preserves full 6dp total and component quantities" <|
            \_ ->
                MealEdit.init "meal-1"
                    |> Story.start
                    |> step (MealEdit.MealLoaded "meal-1" (Ok preciseMeal))
                    |> step MealEdit.SubmitClicked
                    |> finish
                        (\( _, outMsg ) ->
                            updateRequest outMsg
                                |> Expect.equal (Just (update preciseMealRequest))
                        )
        , test "a failed load can be retried" <|
            \_ ->
                MealEdit.init "meal-1"
                    |> Story.start
                    |> step (MealEdit.MealLoaded "meal-1" (Err Client.NetworkError))
                    |> step MealEdit.RetryClicked
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal (MealEdit.RequestMeal "meal-1")
                        )
        , test "a failed load shows the unreachable Ringo" <|
            \_ ->
                failedModel Client.NetworkError
                    |> MealEdit.view ErrorState.viewEnv
                    |> ErrorState.expectErrorRing
                        { pose = "unreachable"
                        , title = "Can't reach your server"
                        , retry = MealEdit.RetryClicked
                        }
        , test "a missing meal shows the not-found Ringo" <|
            \_ ->
                failedModel (Client.BadStatus 404 "not_found" "No such meal")
                    |> MealEdit.view ErrorState.viewEnv
                    |> ErrorState.expectErrorRing
                        { pose = "not-found"
                        , title = "Page not found"
                        , retry = MealEdit.RetryClicked
                        }
        , test "a meal with a deleted food is read from the list instead" <|
            \_ ->
                MealEdit.init "meal-1"
                    |> Story.start
                    |> step
                        (MealEdit.MealLoaded "meal-1"
                            (Err (Client.BadStatus 404 "missing_components" "Paneer not found"))
                        )
                    |> finish
                        (\( model, outMsg ) ->
                            Expect.all
                                [ \_ -> MealEdit.isBusy model |> Expect.equal True
                                , \_ ->
                                    outMsg
                                        |> Expect.equal (MealEdit.RequestMealFromList "meal-1")
                                ]
                                ()
                        )
        , test "an item changed elsewhere keeps the draft and offers a reload" <|
            \_ ->
                editedMeal
                    |> step MealEdit.SubmitClicked
                    |> step (MealEdit.SaveCompleted (Err ErrorState.conflict))
                    |> finish
                        (\( model, _ ) ->
                            Expect.all
                                [ MealEdit.view ErrorState.viewEnv
                                    >> ErrorState.expectReloadAfterConflict
                                        { draft = "Lunch bowl", reload = MealEdit.ReloadClicked }
                                , MealEdit.update MealEdit.ReloadClicked
                                    >> (\( _, _, outMsg ) -> outMsg)
                                    >> Expect.equal (MealEdit.RequestMeal "meal-1")
                                ]
                                model
                        )
        ]


type alias Screen =
    { name : String
    , components : List ( String, String, String )
    , disabled : Bool
    , submitError : Maybe String
    }


toScreen : MealEdit.Model -> Screen
toScreen model =
    case model of
        MealEdit.Editing loaded ->
            { name = loaded.fields.name
            , components =
                List.map (\row -> ( row.productId, row.quantity, row.unit ))
                    loaded.fields.components
            , disabled = Common.isSubmitting loaded.fields.submit
            , submitError = submitError loaded.fields.submit
            }

        _ ->
            { name = "", components = [], disabled = False, submitError = Nothing }


submitError : Common.SubmitState -> Maybe String
submitError state =
    case state of
        Common.SubmitFailed message ->
            Just (Client.messageText EN_US message)

        _ ->
            Nothing


updateRequest : MealEdit.OutMsg -> Maybe Api.Meals.UpdateMealRequest
updateRequest outMsg =
    case outMsg of
        MealEdit.RequestUpdateMeal "meal-1" request ->
            Just request

        _ ->
            Nothing



-- STORY PIPELINE


type alias Journey =
    Story.Journey MealEdit.Model MealEdit.OutMsg


step : MealEdit.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd MealEdit.update)


finish :
    (( MealEdit.Model, MealEdit.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


editedMeal : Journey
editedMeal =
    MealEdit.init "meal-1"
        |> Story.start
        |> step (MealEdit.MealLoaded "meal-1" (Ok meal))
        |> step (MealEdit.FormMsg (Common.NameChanged "Lunch bowl"))
        |> step (MealEdit.FormMsg (Common.ComponentQuantityChanged 1 "3"))


failedModel : Client.ApiError -> MealEdit.Model
failedModel error =
    MealEdit.init "meal-1"
        |> Tuple.first
        |> (\model ->
                MealEdit.update (MealEdit.MealLoaded "meal-1" (Err error)) model
                    |> (\( next, _, _ ) -> next)
           )


update : Api.Meals.CreateMealRequest -> Api.Meals.UpdateMealRequest
update request =
    { meal = request, expectedUpdatedAt = meal.updatedAt }


lunchBowlRequest : Api.Meals.CreateMealRequest
lunchBowlRequest =
    { name = "Lunch bowl"
    , notes = Nothing
    , totalQuantity = Nothing
    , components =
        [ { item = { itemType = ItemRef.Product, id = "food-1" }
          , quantity = { amount = "3", unit = "serving" }
          }
        ]
    }


meal : Meal
meal =
    { id = "meal-1"
    , name = "Lunch"
    , notes = Nothing
    , totalQuantity = Nothing
    , nutritionSummary = Nothing
    , components =
        [ { id = "component-1"
          , item = { itemType = ItemRef.Product, id = "food-1" }
          , quantity = { amount = "2", unit = "serving" }
          , nutritionSummary = Nothing
          }
        ]
    , createdAt = "2026-08-18T10:00:00Z"
    , updatedAt = "2026-08-18T10:00:00Z"
    }


updatedMeal : Meal
updatedMeal =
    { meal | name = "Lunch bowl" }


preciseMealRequest : Api.Meals.CreateMealRequest
preciseMealRequest =
    { name = "Lunch"
    , notes = Nothing
    , totalQuantity = Just { amount = "250.123456", unit = "g" }
    , components =
        [ { item = { itemType = ItemRef.Product, id = "food-1" }
          , quantity = { amount = "33.333333", unit = "serving" }
          }
        ]
    }


preciseMeal : Meal
preciseMeal =
    { meal
        | totalQuantity = Just { amount = "250.123456", unit = "g" }
        , components =
            [ { id = "component-1"
              , item = { itemType = ItemRef.Product, id = "food-1" }
              , quantity = { amount = "33.333333", unit = "serving" }
              , nutritionSummary = Nothing
              }
            ]
    }

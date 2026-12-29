module Page.CustomFood.EditTest exposing (tests)

import Api.Client as Client
import Api.Foods exposing (NutrientItem, ProductDetail, UnitItem)
import Component.FoodEditor as Form
import Data.Route exposing (Route(..))
import Expect
import Page.CustomFood.Edit as CustomFoodEdit
import Support.ErrorState as ErrorState
import Support.Fixtures as Fixtures
import Support.Story as Story
import Test exposing (Test, describe, test)
import Translations.Util exposing (Language(..))


tests : Test
tests =
    describe "Page.CustomFood.Edit"
        [ test "a user edits a food and saves it" <|
            \_ ->
                editedFood
                    |> step CustomFoodEdit.SubmitClicked
                    |> step (CustomFoodEdit.SaveCompleted (Ok { id = "food-1" }))
                    |> finish
                        (\( saved, completionOut ) ->
                            { screen = toScreen saved
                            , finalOut = completionOut
                            }
                                |> Expect.equal
                                    { screen =
                                        { name = "Paneer"
                                        , categories = [ "dairy" ]
                                        , nutrients = []
                                        , unitOptions = [ "g" ]
                                        , error = Nothing
                                        }
                                    , finalOut =
                                        CustomFoodEdit.Navigate (CustomFoodShow "food-1")
                                    }
                        )
        , test "a failed save can be retried" <|
            \_ ->
                loadedFood
                    |> step CustomFoodEdit.SubmitClicked
                    |> step
                        (CustomFoodEdit.SaveCompleted (Err Client.NetworkError))
                    |> step CustomFoodEdit.SubmitClicked
                    |> finish
                        (\( model, outMsg ) ->
                            { request = updateRequest outMsg
                            , disabled = isSubmitting model
                            }
                                |> Expect.equal { request = Just curdRequest, disabled = True }
                        )
        , test "untouched save preserves full 6dp wire values" <|
            \_ ->
                loadedPreciseFood
                    |> step CustomFoodEdit.SubmitClicked
                    |> finish
                        (\( _, outMsg ) ->
                            updateRequest outMsg
                                |> Expect.equal (Just preciseRequest)
                        )
        , test "a failed load can be retried" <|
            \_ ->
                CustomFoodEdit.init "food-1"
                    |> Story.start
                    |> step
                        (CustomFoodEdit.FoodLoaded "food-1" (Err Client.NetworkError))
                    |> step CustomFoodEdit.RetryClicked
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal (CustomFoodEdit.RequestInitialData "food-1")
                        )
        , test "a failed load shows the unreachable Ringo" <|
            \_ ->
                failedModel Client.NetworkError
                    |> CustomFoodEdit.view ErrorState.viewEnv
                    |> ErrorState.expectErrorRing
                        { pose = "unreachable"
                        , title = "Can't reach your server"
                        , retry = CustomFoodEdit.RetryClicked
                        }
        , test "a missing food shows the not-found Ringo" <|
            \_ ->
                failedModel (Client.BadStatus 404 "not_found" "No such food")
                    |> CustomFoodEdit.view ErrorState.viewEnv
                    |> ErrorState.expectErrorRing
                        { pose = "not-found"
                        , title = "Page not found"
                        , retry = CustomFoodEdit.RetryClicked
                        }
        , test "an item changed elsewhere keeps the draft and offers a reload" <|
            \_ ->
                editedFood
                    |> step CustomFoodEdit.SubmitClicked
                    |> step (CustomFoodEdit.SaveCompleted (Err ErrorState.conflict))
                    |> finish
                        (\( model, _ ) ->
                            Expect.all
                                [ CustomFoodEdit.view ErrorState.viewEnv
                                    >> ErrorState.expectReloadAfterConflict
                                        { draft = "Paneer", reload = CustomFoodEdit.ReloadClicked }
                                , CustomFoodEdit.update CustomFoodEdit.ReloadClicked
                                    >> (\( _, _, outMsg ) -> outMsg)
                                    >> Expect.equal (CustomFoodEdit.RequestInitialData "food-1")
                                ]
                                model
                        )
        ]


type alias Screen =
    { name : String
    , categories : List String
    , nutrients : List String
    , unitOptions : List String
    , error : Maybe String
    }


toScreen : CustomFoodEdit.Model -> Screen
toScreen model =
    case model of
        CustomFoodEdit.Loaded loaded ->
            { name = loaded.form.name
            , categories = loaded.form.categoryInput.selected
            , nutrients = List.filterMap nutrientRow loaded.form.nutrients
            , unitOptions = List.map .code loaded.units
            , error = submitError loaded.form.submit
            }

        CustomFoodEdit.LoadFailed failed ->
            { name = ""
            , categories = []
            , nutrients = []
            , unitOptions = []
            , error = Just (Client.displayError EN_US failed.error)
            }

        CustomFoodEdit.Loading _ ->
            { name = ""
            , categories = []
            , nutrients = []
            , unitOptions = []
            , error = Nothing
            }


nutrientRow : Form.NutrientRow -> Maybe String
nutrientRow row =
    if String.isEmpty row.code && String.isEmpty row.amount then
        Nothing

    else
        Just (row.code ++ ":" ++ row.amount)


submitError : Form.SubmitState -> Maybe String
submitError state =
    case state of
        Form.SubmitFailed message ->
            Just (Client.messageText EN_US message)

        _ ->
            Nothing


isSubmitting : CustomFoodEdit.Model -> Bool
isSubmitting model =
    case model of
        CustomFoodEdit.Loaded loaded ->
            Form.isSubmitting loaded.form.submit

        _ ->
            False


updateRequest : CustomFoodEdit.OutMsg -> Maybe Api.Foods.CreateFoodRequest
updateRequest outMsg =
    case outMsg of
        CustomFoodEdit.RequestUpdateFood "food-1" request ->
            Just request

        _ ->
            Nothing



-- STORY PIPELINE


type alias Journey =
    Story.Journey CustomFoodEdit.Model CustomFoodEdit.OutMsg


step : CustomFoodEdit.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd CustomFoodEdit.update)


finish :
    (( CustomFoodEdit.Model, CustomFoodEdit.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


loadedFood : Journey
loadedFood =
    CustomFoodEdit.init "food-1"
        |> Story.start
        |> step (CustomFoodEdit.FoodLoaded "food-1" (Ok food))
        |> step (CustomFoodEdit.NutrientsLoaded (Ok { items = nutrientItems }))
        |> step (CustomFoodEdit.UnitsLoaded (Ok { items = [ gram ] }))


failedModel : Client.ApiError -> CustomFoodEdit.Model
failedModel error =
    CustomFoodEdit.init "food-1"
        |> Tuple.first
        |> (\model ->
                CustomFoodEdit.update (CustomFoodEdit.FoodLoaded "food-1" (Err error)) model
                    |> (\( next, _, _ ) -> next)
           )


editedFood : Journey
editedFood =
    loadedFood |> step (CustomFoodEdit.FormMsg (Form.NameChanged "Paneer"))


loadedPreciseFood : Journey
loadedPreciseFood =
    CustomFoodEdit.init "food-1"
        |> Story.start
        |> step (CustomFoodEdit.FoodLoaded "food-1" (Ok preciseFood))
        |> step (CustomFoodEdit.NutrientsLoaded (Ok { items = nutrientItems }))
        |> step (CustomFoodEdit.UnitsLoaded (Ok { items = [ gram ] }))


preciseRequest : Api.Foods.CreateFoodRequest
preciseRequest =
    { name = "Precise"
    , brand = Nothing
    , categories = []
    , defaultQuantity = Just "1.234567"
    , defaultUnit = Just "oz"
    , nutrients = [ { code = "PROTEIN_G", amountPer100g = 12.345678 } ]
    , servings = [ { unit = "oz", gramsPerUnit = 28.349523 } ]
    , sourceUrl = Nothing
    , barcode = Nothing
    , expectedUpdatedAt = Just "2026-08-18T10:00:00.123456Z"
    }


preciseFood : ProductDetail
preciseFood =
    { id = "food-1"
    , source = "USER"
    , sourceId = Nothing
    , visibility = "private"
    , barcode = Nothing
    , name = "Precise"
    , brand = Nothing
    , categories = []
    , defaultQuantity = Just "1.234567"
    , defaultUnit = Just "oz"
    , nutritionSummary = { per100g = Fixtures.emptySummary }
    , nutrients =
        [ { code = "PROTEIN_G"
          , amountPer100g = "12.345678"
          , unit = "g"
          , source = Nothing
          , confidence = Nothing
          }
        ]
    , servings = [ { unit = "oz", gramsPerUnit = "28.349523" } ]
    , allowedUnits = [ gram ]
    , sourceUrl = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


curdRequest : Api.Foods.CreateFoodRequest
curdRequest =
    { name = "Curd"
    , brand = Just "Local"
    , categories = [ "dairy" ]
    , defaultQuantity = Just "1"
    , defaultUnit = Just "cup"
    , nutrients = []
    , servings = [ { unit = "cup", gramsPerUnit = 240 } ]
    , sourceUrl = Just "https://example.com/curd"
    , barcode = Nothing
    , expectedUpdatedAt = Just "2026-08-18T10:00:00.123456Z"
    }


food : ProductDetail
food =
    { id = "food-1"
    , source = "USER"
    , sourceId = Nothing
    , visibility = "private"
    , barcode = Nothing
    , name = "Curd"
    , brand = Just "Local"
    , categories = [ "dairy" ]
    , defaultQuantity = Just "1"
    , defaultUnit = Just "cup"
    , nutritionSummary = { per100g = Fixtures.emptySummary }
    , nutrients = []
    , servings = [ { unit = "cup", gramsPerUnit = "240" } ]
    , allowedUnits = [ gram ]
    , sourceUrl = Just "https://example.com/curd"
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


gram : UnitItem
gram =
    { code = "g", name = "Gram", kind = "mass" }


nutrientItems : List NutrientItem
nutrientItems =
    [ { code = "PROTEIN_G", name = "Protein", unit = "g", category = "macros" }
    , { code = "ENERGY_KCAL", name = "Energy", unit = "kcal", category = "energy" }
    ]

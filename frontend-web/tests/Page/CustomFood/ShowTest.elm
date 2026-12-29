module Page.CustomFood.ShowTest exposing (tests)

import Api.Client as Client
import Api.Foods exposing (ProductDetail, UnitItem)
import Data.Route exposing (Route(..))
import Element
import Expect
import Html.Attributes
import Page.CustomFood.Show as CustomFoodShow
import Support.ErrorState as ErrorState
import Support.Fixtures as Fixtures
import Support.Story as Story
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector


tests : Test
tests =
    describe "Page.CustomFood.Show"
        [ test "a user opens a food and edits it" <|
            \_ ->
                loadedFood
                    |> step CustomFoodShow.EditClicked
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg
                                |> Expect.equal
                                    (CustomFoodShow.Navigate (CustomFoodEdit "food-1"))
                        )
        , test "values copied from a web page link to it, but only over https" <|
            \_ ->
                let
                    shown : String -> Query.Single CustomFoodShow.Msg
                    shown url =
                        loadedModel { food | sourceUrl = Just url }
                            |> CustomFoodShow.view ErrorState.viewEnv
                            |> Element.layout []
                            |> Query.fromHtml
                in
                Expect.all
                    [ \_ ->
                        shown "https://www.example.com/apple"
                            |> Query.has
                                [ Selector.text "Found online · example.com"
                                , Selector.attribute
                                    (Html.Attributes.href "https://www.example.com/apple")
                                ]
                    , \_ ->
                        shown "javascript:alert(1)"
                            |> Query.hasNot
                                [ Selector.attribute (Html.Attributes.href "javascript:alert(1)") ]
                    ]
                    ()
        , test "a user deletes a food" <|
            \_ ->
                loadedFood
                    |> step CustomFoodShow.DeleteClicked
                    |> step CustomFoodShow.ConfirmDeleteClicked
                    |> step (CustomFoodShow.DeleteCompleted (Ok ()))
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal (CustomFoodShow.Navigate CustomFoodList)
                        )
        , test "a failed delete can be retried" <|
            \_ ->
                loadedFood
                    |> step CustomFoodShow.DeleteClicked
                    |> step CustomFoodShow.ConfirmDeleteClicked
                    |> step (CustomFoodShow.DeleteCompleted (Err Client.NetworkError))
                    |> step CustomFoodShow.ConfirmDeleteClicked
                    |> step (CustomFoodShow.DeleteCompleted (Ok ()))
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal (CustomFoodShow.Navigate CustomFoodList)
                        )
        , test "a failed load shows the unreachable Ringo" <|
            \_ ->
                failedModel Client.NetworkError
                    |> CustomFoodShow.view ErrorState.viewEnv
                    |> ErrorState.expectErrorRing
                        { pose = "unreachable"
                        , title = "Can't reach your server"
                        , retry = CustomFoodShow.RetryClicked
                        }
        , test "a missing food shows the not-found Ringo" <|
            \_ ->
                failedModel (Client.BadStatus 404 "not_found" "No such food")
                    |> CustomFoodShow.view ErrorState.viewEnv
                    |> ErrorState.expectErrorRing
                        { pose = "not-found"
                        , title = "Page not found"
                        , retry = CustomFoodShow.RetryClicked
                        }
        , test "Retry after a failed load requests the food again" <|
            \_ ->
                let
                    ( _, _, outMsg ) =
                        CustomFoodShow.update
                            CustomFoodShow.RetryClicked
                            (failedModel Client.NetworkError)
                in
                outMsg
                    |> Expect.equal (CustomFoodShow.RequestInitialData "food-1")
        ]



-- STORY PIPELINE


type alias Journey =
    Story.Journey CustomFoodShow.Model CustomFoodShow.OutMsg


step : CustomFoodShow.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd CustomFoodShow.update)


finish :
    (( CustomFoodShow.Model, CustomFoodShow.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


loadedFood : Journey
loadedFood =
    CustomFoodShow.init "food-1"
        |> Story.start
        |> step (CustomFoodShow.FoodLoaded "food-1" (Ok food))
        |> step (CustomFoodShow.UnitsLoaded (Ok { items = [ gram ] }))


loadedModel : ProductDetail -> CustomFoodShow.Model
loadedModel loaded =
    CustomFoodShow.init "food-1"
        |> Tuple.first
        |> Story.runSteps (Story.modelFromUpdate CustomFoodShow.update)
            [ CustomFoodShow.FoodLoaded "food-1" (Ok loaded)
            , CustomFoodShow.UnitsLoaded (Ok { items = [ gram ] })
            ]


failedModel : Client.ApiError -> CustomFoodShow.Model
failedModel error =
    CustomFoodShow.init "food-1"
        |> Tuple.first
        |> (\model ->
                CustomFoodShow.update (CustomFoodShow.FoodLoaded "food-1" (Err error)) model
                    |> (\( next, _, _ ) -> next)
           )


food : ProductDetail
food =
    { id = "food-1"
    , source = "USER"
    , sourceId = Nothing
    , visibility = "private"
    , barcode = Nothing
    , name = "Apple"
    , brand = Just "Local"
    , categories = [ "fruit" ]
    , defaultQuantity = Nothing
    , defaultUnit = Nothing
    , nutritionSummary = { per100g = Fixtures.emptySummary }
    , nutrients = []
    , servings = []
    , allowedUnits = []
    , sourceUrl = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


gram : UnitItem
gram =
    { code = "g", name = "Gram", kind = "mass" }

module Page.Meal.CreateTest exposing (tests)

import Api.Client as Client
import Api.Foods exposing (SearchResponse, SearchResult, SearchScope)
import Api.Meals exposing (Meal)
import Component.Meal.Form as Common
import Data.ItemRef as ItemRef
import Data.Nutrition as Nutrition
import Data.Route exposing (Route(..))
import Element
import Expect
import Lib.Loadable exposing (Loadable(..))
import Lib.Ticket exposing (Ticket)
import Page.Meal.Create as MealCreate
import Support.ErrorState as ErrorState
import Support.Fixtures as Fixtures
import Support.Story as Story
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Translations.Util exposing (Language(..))


tests : Test
tests =
    describe "Page.Meal.Create"
        [ test "an ingredient search says when it failed and when it found nothing" <|
            \_ ->
                Expect.all
                    [ \_ ->
                        searchedForApple (Err Client.NetworkError)
                            |> Query.has [ Selector.text Fixtures.networkErrorMessage ]
                    , \_ ->
                        searchedForApple (Ok { items = [] })
                            |> Query.has
                                [ Selector.text "No foods found. Try a different search." ]
                    ]
                    ()
        , test "a late failure of a replaced ingredient search is ignored" <|
            \_ ->
                searchedForAppleAfter
                    [ MealCreate.FormMsg (Common.ComponentSearchChanged 1 "apple pie") ]
                    (Err Client.NetworkError)
                    |> Query.hasNot [ Selector.text Fixtures.networkErrorMessage ]
        , test "a user creates a meal from search results" <|
            \_ ->
                MealCreate.init
                    |> Story.start
                    |> step (MealCreate.FormMsg (Common.NameChanged "Lunch"))
                    |> step (MealCreate.FormMsg (Common.ComponentSearchChanged 1 "apple"))
                    |> bind
                        (\out ->
                            productSearch out
                                |> Maybe.map
                                    (\searchRequest ->
                                        MealCreate.FormMsg
                                            (Common.ComponentSearchCompleted 1
                                                searchRequest.token
                                                (Ok { items = [ appleResult ] })
                                            )
                                    )
                                |> Result.fromMaybe "the search produced no product-search request"
                        )
                    |> step (MealCreate.FormMsg (Common.SelectProduct 1 appleResult))
                    |> step MealCreate.SubmitClicked
                    |> step (MealCreate.SaveCompleted (Ok meal))
                    |> finish
                        (\( saved, completionOut ) ->
                            { screen = toScreen saved
                            , finalOut = completionOut
                            }
                                |> Expect.equal
                                    { screen =
                                        { name = "Lunch"
                                        , rows = [ selectedRow "food-1" ]
                                        , results = []
                                        , suggestions = []
                                        , error = Nothing
                                        , disabled = False
                                        }
                                    , finalOut =
                                        MealCreate.Navigate (MealShow "meal-1")
                                    }
                        )
        , test "a failed save can be retried" <|
            \_ ->
                preparedMeal
                    |> step MealCreate.SubmitClicked
                    |> step
                        (MealCreate.SaveCompleted (Err Client.NetworkError))
                    |> step MealCreate.SubmitClicked
                    |> finish
                        (\( model, outMsg ) ->
                            { request = createRequest outMsg
                            , disabled = (toScreen model).disabled
                            }
                                |> Expect.equal { request = Just lunchRequest, disabled = True }
                        )
        , test "a save with an expired session reports session expiry" <|
            \_ ->
                preparedMeal
                    |> step MealCreate.SubmitClicked
                    |> step
                        (MealCreate.SaveCompleted (Err Fixtures.unauthorized))
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal MealCreate.SessionExpired
                        )
        ]


type alias Screen =
    { name : String
    , rows : List Row
    , results : List String
    , suggestions : List String
    , error : Maybe String
    , disabled : Bool
    }


type alias Row =
    { productId : String, quantity : String, unit : String }


toScreen : MealCreate.Model -> Screen
toScreen fields =
    let
        row : Common.ComponentRow
        row =
            List.head fields.components |> Maybe.withDefault (Common.emptyComponentRow 0)
    in
    { name = fields.name
    , rows = List.map rowProjection fields.components
    , results = resultsText row.searchResults
    , suggestions = List.map .value row.search.categorySuggestions
    , error = submitError fields.submit
    , disabled = Common.isSubmitting fields.submit
    }


rowProjection : Common.ComponentRow -> Row
rowProjection row =
    { productId = row.productId, quantity = row.quantity, unit = row.unit }


resultsText : Loadable Client.ApiError (List SearchResult) -> List String
resultsText results =
    case results of
        Success items ->
            List.map .name items

        _ ->
            []


submitError : Common.SubmitState -> Maybe String
submitError state =
    case state of
        Common.SubmitFailed message ->
            Just (Client.messageText EN_US message)

        _ ->
            Nothing


type alias ProductSearch =
    { token : Ticket, query : String, scope : SearchScope }


productSearch : MealCreate.OutMsg -> Maybe ProductSearch
productSearch outMsg =
    case outMsg of
        MealCreate.FormOutMsg (Common.RequestProductSearch _ token request) ->
            Just { token = token, query = request.query, scope = request.scope }

        _ ->
            Nothing


createRequest : MealCreate.OutMsg -> Maybe Api.Meals.CreateMealRequest
createRequest outMsg =
    case outMsg of
        MealCreate.RequestCreateMeal request ->
            Just request

        _ ->
            Nothing



-- STORY PIPELINE


type alias Journey =
    Story.Journey MealCreate.Model MealCreate.OutMsg


step : MealCreate.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd MealCreate.update)


bind :
    (MealCreate.OutMsg -> Result String MealCreate.Msg)
    -> Journey
    -> Journey
bind =
    Story.bind (Story.ignoreCmd MealCreate.update)


finish :
    (( MealCreate.Model, MealCreate.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


preparedMeal : Journey
preparedMeal =
    MealCreate.init
        |> Story.start
        |> step (MealCreate.FormMsg (Common.NameChanged "Lunch"))
        |> step
            (MealCreate.FormMsg (Common.ComponentSearchChanged 1 "apple"))
        |> bind
            (\out ->
                productSearch out
                    |> Maybe.map
                        (\searchRequest ->
                            MealCreate.FormMsg
                                (Common.ComponentSearchCompleted 1
                                    searchRequest.token
                                    (Ok { items = [ appleResult ] })
                                )
                        )
                    |> Result.fromMaybe "the search produced no product-search request"
            )
        |> step (MealCreate.FormMsg (Common.SelectProduct 1 appleResult))


lunchRequest : Api.Meals.CreateMealRequest
lunchRequest =
    { name = "Lunch"
    , notes = Nothing
    , totalQuantity = Nothing
    , components =
        [ { item = { itemType = ItemRef.Product, id = "food-1" }
          , quantity = { amount = "100", unit = "g" }
          }
        ]
    }


selectedRow : String -> Row
selectedRow productId =
    { productId = productId, quantity = "100", unit = "g" }


appleResult : SearchResult
appleResult =
    searchResult "food-1" "Apple"


searchResult : String -> String -> SearchResult
searchResult id name =
    { id = id
    , source = "USER"
    , sourceId = Nothing
    , barcode = Nothing
    , name = name
    , brand = Nothing
    , categories = []
    , nutritionSummary = { per100g = Nutrition.emptySummary }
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
          , quantity = { amount = "100", unit = "g" }
          , nutritionSummary = Nothing
          }
        ]
    , createdAt = "2026-08-18T10:00:00Z"
    , updatedAt = "2026-08-18T10:00:00Z"
    }


searchedForApple :
    Result Client.ApiError SearchResponse
    -> Query.Single MealCreate.Msg
searchedForApple =
    searchedForAppleAfter []


{-| Search for an apple, apply the given messages, then let that search finish.
-}
searchedForAppleAfter :
    List MealCreate.Msg
    -> Result Client.ApiError SearchResponse
    -> Query.Single MealCreate.Msg
searchedForAppleAfter meanwhile result =
    let
        advance : MealCreate.Msg -> MealCreate.Model -> MealCreate.Model
        advance msg model =
            MealCreate.update msg model |> (\( next, _, _ ) -> next)

        ( initial, _ ) =
            MealCreate.init

        ( typed, _, out ) =
            MealCreate.update
                (MealCreate.FormMsg (Common.ComponentSearchChanged 1 "apple"))
                initial

        settled : MealCreate.Model
        settled =
            productSearch out
                |> Maybe.map
                    (\searchRequest ->
                        List.foldl advance typed meanwhile
                            |> advance
                                (MealCreate.FormMsg
                                    (Common.ComponentSearchCompleted 1 searchRequest.token result)
                                )
                    )
                |> Maybe.withDefault typed
    in
    MealCreate.view ErrorState.viewEnv settled
        |> Element.layout []
        |> Query.fromHtml

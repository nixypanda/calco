module Page.BusyTest exposing (tests)

{-| `Page.isBusy` is the page-root marker's source of truth. It must cover the
date gate and page-level initial loads, while excluding settled failures.
-}

import Api.Client as Client
import Data.Food exposing (ProductDetail)
import Data.FoodLog as FoodLog exposing (FoodLog)
import Data.Route exposing (Route(..))
import Expect
import Page
import Page.CustomFood.Edit as CustomFoodEdit
import Page.FoodLog.Entry as FoodLogEntry
import Page.Users.Dashboard as AdminDashboard
import Store exposing (RequestToken)
import Support.Fixtures as Fixtures
import Test exposing (Test, describe, test)


tests : Test
tests =
    describe "Page.isBusy"
        [ test "is busy while waiting for today" <|
            \_ ->
                Page.init
                    { route = DiaryDay Nothing Nothing
                    , today = Nothing
                    , sessionExpired = False
                    }
                    |> Fixtures.tupleFirst
                    |> Page.isBusy
                    |> Expect.equal True
        , test "in-place search recents fetch does not mark the page busy" <|
            \_ ->
                Page.init
                    { route = FoodSearch (Just (Fixtures.date "2026-05-29")) Nothing
                    , today = Nothing
                    , sessionExpired = False
                    }
                    |> Fixtures.tupleFirst
                    |> Page.isBusy
                    |> Expect.equal False
        , test "a P1 page is busy while loading, and settled after loaded or failed" <|
            \_ ->
                let
                    loading : Page.Model
                    loading =
                        pageFor AdminDashboard

                    loaded : Page.Model
                    loaded =
                        apply
                            (Page.GotAdminMsg (AdminDashboard.UsersLoaded (Ok [])))
                            loading

                    failed : Page.Model
                    failed =
                        apply
                            (Page.GotAdminMsg
                                (AdminDashboard.UsersLoaded (Err Client.NetworkError))
                            )
                            loading
                in
                Expect.all
                    [ \_ -> Page.isBusy loading |> Expect.equal True
                    , \_ -> Page.isBusy loaded |> Expect.equal False
                    , \_ -> Page.isBusy failed |> Expect.equal False
                    ]
                    ()
        , test "a log reloaded after a conflict still gets the cached units" <|
            \_ ->
                FoodLogEntry "log-1" Nothing Nothing
                    |> expectReloadToSettle
                        { loaded =
                            Page.GotFoodLogDetailMsg
                                (FoodLogEntry.LogLoaded "log-1" (Ok adHocLog))
                        , reload = Page.GotFoodLogDetailMsg FoodLogEntry.ReloadClicked
                        }
        , test "a food reloaded after a conflict still gets the cached units and nutrients" <|
            \_ ->
                CustomFoodEdit "food-1"
                    |> expectReloadToSettle
                        { loaded =
                            Page.GotCustomFoodEditMsg
                                (CustomFoodEdit.FoodLoaded "food-1" (Ok food))
                        , reload = Page.GotCustomFoodEditMsg CustomFoodEdit.ReloadClicked
                        }
        ]


expectReloadToSettle : { loaded : Page.Msg, reload : Page.Msg } -> Route -> Expect.Expectation
expectReloadToSettle { loaded, reload } route =
    let
        opened : Page.Model
        opened =
            Page.init { route = route, today = Just Fixtures.today, sessionExpired = False }
                |> Fixtures.tupleFirst
                |> deliverSharedData
                |> apply loaded

        reloading : Page.Model
        reloading =
            apply reload opened
    in
    [ opened, reloading, apply loaded reloading ]
        |> List.map Page.isBusy
        |> Expect.equal [ False, True, False ]


{-| Requests the catalog in the order the page layer does, so the tokens match
the ones it is waiting for.
-}
deliverSharedData : Page.Model -> Page.Model
deliverSharedData model =
    case Store.request Store.units Store.empty of
        Just ( store, unitsToken ) ->
            model
                |> apply (Page.SharedUnitsLoaded unitsToken (Ok { items = [] }))
                |> deliverNutrients (Store.request Store.nutrients store)

        Nothing ->
            model


deliverNutrients : Maybe ( store, RequestToken ) -> Page.Model -> Page.Model
deliverNutrients requested model =
    case requested of
        Just ( _, token ) ->
            apply (Page.SharedNutrientsLoaded token (Ok { items = [] })) model

        Nothing ->
            model


adHocLog : FoodLog
adHocLog =
    { id = "log-1"
    , logDate = Fixtures.today
    , deviceTimezone = Nothing
    , mealSlot = Nothing
    , item = FoodLog.AdHocLogItem { name = "Soup", brand = Nothing }
    , quantity = { amount = "1", unit = "serving" }
    , nutrients = []
    , notes = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


food : ProductDetail
food =
    { id = "food-1"
    , source = "custom"
    , sourceId = Nothing
    , visibility = "public"
    , barcode = Nothing
    , name = "Paneer"
    , brand = Nothing
    , categories = []
    , defaultQuantity = Nothing
    , defaultUnit = Nothing
    , nutritionSummary = { per100g = Fixtures.emptySummary }
    , nutrients = []
    , servings = []
    , allowedUnits = []
    , sourceUrl = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


pageFor : Route -> Page.Model
pageFor route =
    Page.init { route = route, today = Nothing, sessionExpired = False }
        |> Fixtures.tupleFirst


apply : Page.Msg -> Page.Model -> Page.Model
apply msg model =
    case
        Page.update
            { route = AdminDashboard, today = Nothing, sessionExpired = False }
            msg
            model
    of
        Just ( next, _, _ ) ->
            next

        Nothing ->
            model

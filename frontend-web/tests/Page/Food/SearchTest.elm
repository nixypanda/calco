module Page.Food.SearchTest exposing (tests)

import Api.Client as Client
import Api.Foods as Foods
import Api.Logs as Logs
import Data.FoodLog as FoodLog exposing (FoodLog)
import Data.LocalCtx exposing (LocalCtx)
import Data.MealSlot exposing (MealSlot(..))
import Data.Route exposing (Route(..))
import Element
import Expect
import Html.Attributes
import Lib.Date exposing (LocalDate)
import Lib.Loadable exposing (Loadable(..))
import Lib.Ticket as Ticket exposing (Ticket)
import Page.Food.Search as FoodSearch
import Support.Color as Color
import Support.ErrorState as ErrorState
import Support.Fixtures as Fixtures
import Support.Story as Story
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Translations.Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme


tests : Test
tests =
    describe "Page.Food.Search"
        [ test "a user searches and opens a food" <|
            \_ ->
                page
                    |> step (FoodSearch.QueryChanged "apple")
                    |> step (FoodSearch.DebounceElapsed (ticket 1) "apple")
                    |> step (FoodSearch.SearchCompleted (ticket 1) (Ok { items = [ apple ] }))
                    |> step (FoodSearch.ResultClicked "food-1")
                    |> finish
                        (\( model, outMsg ) ->
                            { results = values .name model.results
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { results = [ "Apple" ]
                                    , finalOut =
                                        FoodSearch.Navigate
                                            (FoodShow "food-1" (Just day) (Just Lunch) Nothing)
                                    }
                        )
        , test "a user scans an unknown barcode and creates an ad-hoc log" <|
            \_ ->
                page
                    |> step (FoodSearch.ScopeSelected FoodSearch.Barcode)
                    |> step FoodSearch.BarcodeScanClicked
                    |> step (scannerEvent "started" Nothing)
                    |> step (scannerEvent "detected" (Just " 111 "))
                    |> bind
                        (\outMsg ->
                            case outMsg of
                                FoodSearch.RequestBarcodeLookup token _ ->
                                    Ok
                                        (FoodSearch.BarcodeLookupCompleted token
                                            (Err barcodeNotFound)
                                        )

                                _ ->
                                    Err "expected a barcode lookup request"
                        )
                    |> step FoodSearch.CreateAdHocLogClicked
                    |> finish
                        (\( model, outMsg ) ->
                            { barcode = model.barcodeQuery
                            , notFound = barcodeNotFoundShown model.barcodeLookup
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { barcode = "111"
                                    , notFound = True
                                    , finalOut =
                                        FoodSearch.Navigate
                                            (AdHocLogCreate (Just day) (Just Lunch) (Just "111"))
                                    }
                        )
        , test "a failed text search shows only the error, and Retry searches again" <|
            \_ ->
                page
                    |> step (FoodSearch.QueryChanged "apple")
                    |> step (FoodSearch.DebounceElapsed (ticket 1) "apple")
                    |> step
                        (FoodSearch.SearchCompleted (ticket 1) (Err Client.NetworkError))
                    |> finish
                        (\( model, _ ) ->
                            Expect.all
                                [ \_ ->
                                    FoodSearch.contentView env model
                                        |> ErrorState.expectErrorRing
                                            { pose = "unreachable"
                                            , title = "Can't reach your server"
                                            , retry = FoodSearch.RetrySearchClicked
                                            }
                                , \_ ->
                                    FoodSearch.contentView env model
                                        |> Element.layout []
                                        |> Query.fromHtml
                                        |> Query.hasNot [ Selector.text "No foods found" ]
                                , \_ ->
                                    FoodSearch.update FoodSearch.RetrySearchClicked model
                                        |> (\( _, _, outMsg ) -> searchQuery outMsg)
                                        |> Expect.equal (Just "apple")
                                ]
                                ()
                        )
        , test "failed recents show an error with a Retry that asks for them again" <|
            \_ ->
                page
                    |> step
                        (FoodSearch.RecentItemsLoaded (Just day)
                            (Just Lunch)
                            (Err Client.NetworkError)
                        )
                    |> finish
                        (\( model, _ ) ->
                            Expect.all
                                [ \_ ->
                                    FoodSearch.contentView env model
                                        |> ErrorState.expectErrorRing
                                            { pose = "unreachable"
                                            , title = "Can't reach your server"
                                            , retry = FoodSearch.RetryRecentsClicked
                                            }
                                , \_ ->
                                    FoodSearch.update FoodSearch.RetryRecentsClicked model
                                        |> (\( _, _, outMsg ) -> outMsg)
                                        |> Expect.equal
                                            (FoodSearch.RequestRecentItems (Just day) (Just Lunch))
                                ]
                                ()
                        )
        , test "request errors follow the chosen language" <|
            \_ ->
                page
                    |> step
                        (FoodSearch.RecentItemsLoaded (Just day)
                            (Just Lunch)
                            (Err Client.NetworkError)
                        )
                    |> finish
                        (\( model, _ ) ->
                            FoodSearch.contentView { env | language = HI_IN } model
                                |> Element.layout []
                                |> Query.fromHtml
                                |> Query.has [ Selector.text hindiNetworkError ]
                        )
        , test "a user quick-adds a recent food" <|
            \_ ->
                recentsPage
                    |> step (FoodSearch.RecentQuickAddClicked recentProduct recentProduct.quantity)
                    |> step (FoodSearch.LocalCtxReceived context)
                    |> step (FoodSearch.QuickAddCompleted (Ok productLog))
                    |> finish
                        (\( model, outMsg ) ->
                            { recentNames = values (FoodLog.itemName << .item) model.recentItems
                            , added = List.map .key model.addedItems
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { recentNames = [ "Apple", "Lunch meal" ]
                                    , added = [ recentProductKey ]
                                    , finalOut = FoodSearch.LogCreated productLog
                                    }
                        )
        , test "quick-add chips display precise quantities at 2dp" <|
            \_ ->
                recentsPrecisePage
                    |> finish
                        (\( model, _ ) ->
                            let
                                html : Query.Single FoodSearch.Msg
                                html =
                                    FoodSearch.contentView env model
                                        |> Element.layout []
                                        |> Query.fromHtml
                            in
                            Expect.all
                                [ \_ ->
                                    html
                                        |> Query.has
                                            [ Selector.exactText "+ 33.33 serving" ]
                                , \_ ->
                                    html
                                        |> Query.has
                                            [ Selector.exactText "+ 2.57 serving" ]
                                , \_ ->
                                    html
                                        |> Query.hasNot
                                            [ Selector.exactText "+ 33.333333 serving" ]
                                , \_ ->
                                    html
                                        |> Query.hasNot
                                            [ Selector.exactText "+ 2.567 serving" ]
                                ]
                                ()
                        )
        , test "quick-add identity key keeps the raw precise quantity" <|
            \_ ->
                recentsPrecisePage
                    |> step
                        (FoodSearch.RecentQuickAddClicked recentPreciseProduct
                            recentPreciseProduct.quantity
                        )
                    |> step (FoodSearch.LocalCtxReceived context)
                    |> step (FoodSearch.QuickAddCompleted (Ok preciseProductLog))
                    |> finish
                        (\( model, _ ) ->
                            List.map .key model.addedItems
                                |> Expect.equal [ "product:food-1:33.333333 serving" ]
                        )
        , test "an empty result set shows one empty Ringo with the existing copy" <|
            \_ ->
                page
                    |> step (FoodSearch.QueryChanged "zzz")
                    |> step (FoodSearch.DebounceElapsed (ticket 1) "zzz")
                    |> step (FoodSearch.SearchCompleted (ticket 1) (Ok { items = [] }))
                    |> finish
                        (\( model, _ ) ->
                            FoodSearch.contentView env model
                                |> ErrorState.expectEmptyRing
                        )
        , test "a user looks up a barcode locally and opens the matching food" <|
            \_ ->
                page
                    |> step (FoodSearch.ScopeSelected FoodSearch.Barcode)
                    |> step (FoodSearch.BarcodeChanged "12345")
                    |> step FoodSearch.BarcodeSubmitted
                    |> bind
                        (\outMsg ->
                            case outMsg of
                                FoodSearch.RequestBarcodeLookup token _ ->
                                    Ok
                                        (FoodSearch.BarcodeLookupCompleted token
                                            (Ok localBarcodeLookup)
                                        )

                                _ ->
                                    Err "expected a barcode lookup request"
                        )
                    |> finish
                        (\( model, outMsg ) ->
                            { barcode = model.barcodeQuery
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { barcode = "12345"
                                    , finalOut =
                                        FoodSearch.Navigate
                                            (FoodShow "food-barcode"
                                                (Just day)
                                                (Just Lunch)
                                                Nothing
                                            )
                                    }
                        )
        , test "a user fetches a missing barcode from Open Food Facts" <|
            \_ ->
                page
                    |> step (FoodSearch.ScopeSelected FoodSearch.Barcode)
                    |> step (FoodSearch.BarcodeChanged "12345")
                    |> step FoodSearch.BarcodeSubmitted
                    |> bind
                        (\outMsg ->
                            case outMsg of
                                FoodSearch.RequestBarcodeLookup token _ ->
                                    Ok
                                        (FoodSearch.BarcodeLookupCompleted token
                                            (Ok offBarcodeLookup)
                                        )

                                _ ->
                                    Err "expected a barcode lookup request"
                        )
                    |> finish
                        (\( model, outMsg ) ->
                            { barcode = model.barcodeQuery
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { barcode = "12345"
                                    , finalOut =
                                        FoodSearch.Navigate
                                            (FoodShow "food-barcode"
                                                (Just day)
                                                (Just Lunch)
                                                (Just "Imported from Open Food Facts")
                                            )
                                    }
                        )
        , test "a user quick-adds a recent meal" <|
            \_ ->
                recentsPage
                    |> step (FoodSearch.RecentQuickAddClicked recentMeal recentMeal.quantity)
                    |> step (FoodSearch.LocalCtxReceived context)
                    |> step (FoodSearch.QuickAddCompleted (Ok mealLog))
                    |> finish
                        (\( model, outMsg ) ->
                            { recentNames = values (FoodLog.itemName << .item) model.recentItems
                            , added = List.map .key model.addedItems
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { recentNames = [ "Apple", "Lunch meal" ]
                                    , added = [ recentMealKey ]
                                    , finalOut = FoodSearch.LogCreated mealLog
                                    }
                        )
        , test "the page header is the single h1" <|
            \_ ->
                page
                    |> finish
                        (\( model, _ ) ->
                            FoodSearch.contentView env model
                                |> Element.layout []
                                |> Query.fromHtml
                                |> Query.find [ Selector.tag "h1" ]
                                |> Query.has [ Selector.text "Search" ]
                        )
        , test "the selected scope segment uses the soft accent palette" <|
            \_ ->
                page
                    |> finish
                        (\( model, _ ) ->
                            FoodSearch.contentView env model
                                |> Element.layout []
                                |> Query.fromHtml
                                |> Query.find
                                    [ Selector.class (Color.class "bg" Theme.light.accentSoft)
                                    , Selector.containing [ Selector.text "History" ]
                                    ]
                                |> Query.has
                                    [ Selector.class (Color.class "fc" Theme.light.accentInk)
                                    , Selector.attribute
                                        (Html.Attributes.attribute "aria-pressed" "true")
                                    ]
                        )
        ]


values : (a -> b) -> Loadable error (List a) -> List b
values transform loadable =
    case loadable of
        Success items ->
            List.map transform items

        _ ->
            []


barcodeNotFoundShown : Loadable Client.ApiError Foods.ProductDetail -> Bool
barcodeNotFoundShown lookup =
    case lookup of
        Failure (Client.BadStatus 404 _ _) ->
            True

        _ ->
            False



-- STORY PIPELINE


type alias Journey =
    Story.Journey FoodSearch.Model FoodSearch.OutMsg


step : FoodSearch.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd FoodSearch.update)


bind :
    (FoodSearch.OutMsg -> Result String FoodSearch.Msg)
    -> Journey
    -> Journey
bind =
    Story.bind (Story.ignoreCmd FoodSearch.update)


finish :
    (( FoodSearch.Model, FoodSearch.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


page : Journey
page =
    Story.start ( FoodSearch.init (Just day) (Just Lunch), FoodSearch.NoOp )


recentsPage : Journey
recentsPage =
    page
        |> step
            (FoodSearch.RecentItemsLoaded (Just day)
                (Just Lunch)
                (Ok { items = [ recentProduct, recentMeal ] })
            )


recentsPrecisePage : Journey
recentsPrecisePage =
    page
        |> step
            (FoodSearch.RecentItemsLoaded (Just day)
                (Just Lunch)
                (Ok { items = [ recentPreciseProduct ] })
            )


recentPreciseProduct : Logs.RecentItem
recentPreciseProduct =
    { recentProduct
        | quantity = { amount = "33.333333", unit = "serving" }
        , topQuantities =
            [ { quantity = { amount = "33.333333", unit = "serving" }, logCount = 3 }
            , { quantity = { amount = "2.567", unit = "serving" }, logCount = 1 }
            ]
    }


preciseProductLog : FoodLog
preciseProductLog =
    { productLog | quantity = { amount = "33.333333", unit = "serving" } }


searchQuery : FoodSearch.OutMsg -> Maybe String
searchQuery outMsg =
    case outMsg of
        FoodSearch.RequestSearch _ request ->
            Just request.query

        _ ->
            Nothing


{-| A literal for the same reason as `Fixtures.networkErrorMessage`.
-}
hindiNetworkError : String
hindiNetworkError =
    "सर्वर तक पहुँच नहीं सका। अपना कनेक्शन जाँचें और दोबारा प्रयास करें।"


env : Env
env =
    { theme = Theme.light
    , device = { class = Element.Desktop, orientation = Element.Landscape }
    , viewport = RegularViewport
    , language = EN_US
    }


day : LocalDate
day =
    Fixtures.date "2026-05-29"


context : LocalCtx
context =
    { date = Fixtures.date "2026-06-01", timezone = "Asia/Kolkata" }


scannerEvent : String -> Maybe String -> FoodSearch.Msg
scannerEvent event barcode =
    FoodSearch.BarcodeScannerEventReceived { event = event, barcode = barcode, message = Nothing }


barcodeNotFound : Client.ApiError
barcodeNotFound =
    Client.BadStatus 404 "not_found" "No food matched that barcode."


apple : Foods.SearchResult
apple =
    { id = "food-1"
    , source = "USER"
    , sourceId = Nothing
    , barcode = Just "12345"
    , name = "Apple"
    , brand = Just "Local"
    , categories = [ "fruit" ]
    , nutritionSummary = { per100g = Fixtures.emptySummary }
    }


recentProduct : Logs.RecentItem
recentProduct =
    { item =
        FoodLog.ProductLogItem { id = "food-1", name = "Apple", brand = Just "Local" }
    , lastUsedDate = Fixtures.date "2026-05-28"
    , mealSlot = Just Lunch
    , quantity = { amount = "2", unit = "serving" }
    , nutritionSummary = Fixtures.emptySummary
    , topQuantities =
        [ { quantity = { amount = "2", unit = "serving" }, logCount = 3 }
        , { quantity = { amount = "1", unit = "serving" }, logCount = 1 }
        ]
    }


recentMeal : Logs.RecentItem
recentMeal =
    { recentProduct
        | item = FoodLog.MealLogItem { id = "meal-1", name = "Lunch meal" }
        , quantity = { amount = "1", unit = "bowl" }
        , topQuantities =
            [ { quantity = { amount = "1", unit = "bowl" }, logCount = 1 } ]
    }


productLog : FoodLog
productLog =
    { id = "log-1"
    , logDate = day
    , deviceTimezone = Just "Asia/Kolkata"
    , mealSlot = Just Lunch
    , item = recentProduct.item
    , quantity = recentProduct.quantity
    , nutrients = []
    , notes = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


recentProductKey : String
recentProductKey =
    "product:food-1:2 serving"


recentMealKey : String
recentMealKey =
    "meal:meal-1:1 bowl"


localBarcodeLookup : Foods.BarcodeLookupResponse
localBarcodeLookup =
    { product = barcodeFood
    , lookup = { origin = Foods.Local, note = Nothing }
    }


offBarcodeLookup : Foods.BarcodeLookupResponse
offBarcodeLookup =
    { product = barcodeFood
    , lookup = { origin = Foods.OpenFoodFacts, note = Just "Imported from Open Food Facts" }
    }


barcodeFood : Foods.ProductDetail
barcodeFood =
    { id = "food-barcode"
    , source = "OFF"
    , sourceId = Nothing
    , visibility = "global"
    , barcode = Just "12345"
    , name = "Barcode Food"
    , brand = Just "Brand"
    , categories = [ "snack" ]
    , defaultQuantity = Nothing
    , defaultUnit = Nothing
    , nutritionSummary = { per100g = Fixtures.emptySummary }
    , nutrients = []
    , servings = []
    , allowedUnits = []
    , sourceUrl = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


mealLog : FoodLog
mealLog =
    { id = "log-meal-1"
    , logDate = day
    , deviceTimezone = Just "Asia/Kolkata"
    , mealSlot = Just Lunch
    , item = FoodLog.MealLogItem { id = "meal-1", name = "Lunch meal" }
    , quantity = recentMeal.quantity
    , nutrients = []
    , notes = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


ticket : Int -> Ticket
ticket count =
    List.foldl (\_ value -> Ticket.next value) Ticket.initial (List.range 1 count)

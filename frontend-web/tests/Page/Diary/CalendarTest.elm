module Page.Diary.CalendarTest exposing (tests)

import Api.Client as Client
import Data.LogSummary exposing (DaySummary)
import Data.Route exposing (Route(..))
import Element
import Expect
import Html.Attributes as Attr
import I18n
import Lib.Date as LocalDate exposing (LocalDate)
import Page.Diary.Calendar as Calendar
import Support.ErrorState as ErrorState
import Support.Fixtures as Fixtures
import Support.Story as Story
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language(..))
import Ui.Common as UiCommon
import Ui.Env exposing (Env, Viewport(..))
import Ui.RingChart as Ring
import Ui.Theme as Theme


tests : Test
tests =
    describe "Page.Diary.Calendar"
        [ test "compactCalories displays at most 2dp in k form" <|
            \_ ->
                Expect.all
                    [ \_ -> Calendar.compactCalories 999 |> Expect.equal "999"
                    , \_ -> Calendar.compactCalories 1000 |> Expect.equal "1k"
                    , \_ -> Calendar.compactCalories 1234 |> Expect.equal "1.23k"
                    , \_ -> Calendar.compactCalories 1250 |> Expect.equal "1.25k"
                    ]
                    ()
        , test "rendered calendar shows compact calories at 2dp" <|
            \_ ->
                loadedCalendar
                    |> finish
                        (\( model, _ ) ->
                            let
                                html : Query.Single Calendar.Msg
                                html =
                                    Calendar.contentViewWithSelection env Nothing model
                                        |> Element.layout []
                                        |> Query.fromHtml
                            in
                            Expect.all
                                [ \_ -> html |> Query.has [ Selector.exactText "1.31k" ]
                                , \_ -> html |> Query.has [ Selector.exactText "500" ]
                                , \_ -> html |> Query.hasNot [ Selector.exactText "1.3k" ]
                                ]
                                ()
                        )
        , test "a user loads the calendar and opens a day" <|
            \_ ->
                loadedCalendar
                    |> step (Calendar.DayClicked "2026-07" (Fixtures.date "2026-07-20"))
                    |> finish
                        (\( model, outMsg ) ->
                            { screen = toScreen model
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { screen = loadedScreen
                                    , finalOut =
                                        Calendar.Navigate
                                            (DiaryDay
                                                (Just (Fixtures.date "2026-07-20"))
                                                (Just "2026-07")
                                            )
                                    }
                        )
        , test "a user loads an older range" <|
            \_ ->
                loadedCalendar
                    |> step Calendar.LoadEarlierClicked
                    |> step
                        (Calendar.EarlierSummaryLoaded 1 (Ok [ summary "2026-01-15" 300 ]))
                    |> finish
                        (\( model, outMsg ) ->
                            { screen = toScreen model
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { screen =
                                        { labels =
                                            [ ( "2026-01-15", "300" )
                                            , ( "2026-07-20", "500" )
                                            , ( "2026-07-21", "1.31k" )
                                            ]
                                        , range = ( "2025-08", "2026-07" )
                                        , earlier = Just loadEarlierLabel
                                        , error = Nothing
                                        }
                                    , finalOut = Calendar.NoOp
                                    }
                        )
        , test "a failed load can be retried" <|
            \_ ->
                Calendar.init { monthParam = Nothing, today = today }
                    |> Story.start
                    |> step (Calendar.SummaryLoaded 0 (Err Client.NetworkError))
                    |> step Calendar.RetryClicked
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg
                                |> Expect.equal
                                    (Calendar.RequestSummary 1
                                        (Fixtures.date "2026-02-01")
                                        (Fixtures.date "2026-07-29")
                                    )
                        )
        , test "a failed load shows the unreachable Ringo" <|
            \_ ->
                failedModel Client.NetworkError
                    |> Calendar.contentViewWithSelection env Nothing
                    |> ErrorState.expectErrorRing
                        { pose = "unreachable"
                        , title = "Can't reach your server"
                        , retry = Calendar.RetryClicked
                        }
        , test "a missing month shows the not-found Ringo" <|
            \_ ->
                failedModel (Client.BadStatus 404 "not_found" "No such month")
                    |> Calendar.contentViewWithSelection env Nothing
                    |> ErrorState.expectErrorRing
                        { pose = "not-found"
                        , title = "Page not found"
                        , retry = Calendar.RetryClicked
                        }
        , test "macro segments use the macro colours and calorie weights" <|
            \_ ->
                Calendar.macroSegments Theme.light
                    { date = Fixtures.date "2026-07-20"
                    , energyKcal = 500
                    , proteinG = 10
                    , carbsG = 20
                    , fatG = 5
                    }
                    |> Expect.equal
                        [ { color = Theme.light.protein, value = 40 }
                        , { color = Theme.light.carbs, value = 80 }
                        , { color = Theme.light.fat, value = 45 }
                        ]
        , test "RingChart gradient falls back to the track when empty" <|
            \_ ->
                Ring.gradient
                    { size = 38
                    , gap = 2
                    , segments = []
                    , emptyColor = Theme.light.track
                    }
                    |> Expect.equal (UiCommon.toCssColor Theme.light.track)
        , test "RingChart gradient renders each segment colour in order" <|
            \_ ->
                let
                    segments : List Ring.Segment
                    segments =
                        [ { color = Theme.light.protein, value = 40 }
                        , { color = Theme.light.carbs, value = 80 }
                        , { color = Theme.light.fat, value = 45 }
                        ]

                    rendered : String
                    rendered =
                        Ring.gradient
                            { size = 38
                            , gap = 2
                            , segments = segments
                            , emptyColor = Theme.light.track
                            }

                    colors : List String
                    colors =
                        List.map (.color >> UiCommon.toCssColor) segments

                    positions : List Int
                    positions =
                        List.map
                            (\color ->
                                rendered
                                    |> String.indexes color
                                    |> List.head
                                    |> Maybe.withDefault -1
                            )
                            colors
                in
                Expect.all
                    [ \_ -> positions |> List.all (\position -> position >= 0) |> Expect.equal True
                    , \_ -> positions |> Expect.equal (List.sort positions)
                    ]
                    ()
        , test "the selected day is pressed and future days are not buttons" <|
            \_ ->
                loadedCalendar
                    |> finish
                        (\( model, _ ) ->
                            let
                                page : Query.Single Calendar.Msg
                                page =
                                    Calendar.contentViewWithSelection
                                        env
                                        (Just (Fixtures.date "2026-07-20"))
                                        model
                                        |> Element.layout []
                                        |> Query.fromHtml
                            in
                            Expect.all
                                [ \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute
                                                (Attr.attribute "aria-pressed" "true")
                                            ]
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute
                                                (Attr.attribute "aria-label"
                                                    (I18n.en
                                                        (TidDiaryCalendarDayAriaLogged
                                                            "2026-07-20"
                                                            "500"
                                                        )
                                                    )
                                                )
                                            ]
                                        |> Query.index 0
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "aria-pressed" "true")
                                            ]
                                , \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute
                                                (Attr.attribute "aria-label"
                                                    (I18n.en
                                                        (TidDiaryCalendarDayAriaLogged
                                                            "2026-07-21"
                                                            "1312"
                                                        )
                                                    )
                                                )
                                            ]
                                        |> Query.index 0
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "aria-pressed" "false")
                                            ]
                                , \_ ->
                                    page
                                        |> Query.hasNot
                                            [ Selector.attribute
                                                (Attr.attribute "aria-label"
                                                    (I18n.en
                                                        (TidDiaryCalendarDayAriaNoFood "2026-07-30")
                                                    )
                                                )
                                            ]
                                ]
                                ()
                        )
        , test "the month header total only includes that month" <|
            \_ ->
                loadedCalendar
                    |> step (Calendar.SummaryLoaded 0 (Ok [ summary "2026-08-15" 999 ]))
                    |> finish
                        (\( model, _ ) ->
                            Calendar.contentViewWithSelection env Nothing model
                                |> Element.layout []
                                |> Query.fromHtml
                                |> Expect.all
                                    [ \page -> page |> Query.has [ Selector.exactText "1.81k" ]
                                    , \page -> page |> Query.hasNot [ Selector.exactText "2.81k" ]
                                    ]
                        )
        ]


type alias Screen =
    { labels : List ( String, String )
    , range : ( String, String )
    , earlier : Maybe String
    , error : Maybe String
    }


toScreen : Calendar.Model -> Screen
toScreen model =
    { labels =
        model.summaries
            |> List.map
                (\day ->
                    ( LocalDate.format day.date
                    , Calendar.compactCalories day.energyKcal
                    )
                )
    , range = ( model.oldestMonth, model.newestMonth )
    , earlier =
        case model.status of
            Calendar.Ready ->
                Just loadEarlierLabel

            Calendar.LoadingEarlier ->
                Just loadingLabel

            _ ->
                Nothing
    , error =
        case model.status of
            Calendar.Failed error ->
                Just (Client.displayError EN_US error)

            _ ->
                Nothing
    }


loadedScreen : Screen
loadedScreen =
    { labels = [ ( "2026-07-20", "500" ), ( "2026-07-21", "1.31k" ) ]
    , range = ( "2026-02", "2026-07" )
    , earlier = Just loadEarlierLabel
    , error = Nothing
    }


summary : String -> Float -> DaySummary
summary raw energyKcal =
    { date = Fixtures.date raw
    , energyKcal = energyKcal
    , proteinG = 0
    , carbsG = 0
    , fatG = 0
    }


env : Env
env =
    { theme = Theme.light
    , device = { class = Element.Desktop, orientation = Element.Landscape }
    , viewport = RegularViewport
    , language = EN_US
    }


today : LocalDate
today =
    Fixtures.date "2026-07-29"


loadEarlierLabel : String
loadEarlierLabel =
    I18n.en TidDiaryCalendarLoadEarlier


loadingLabel : String
loadingLabel =
    I18n.en TidCommonLoading



-- STORY PIPELINE


type alias Journey =
    Story.Journey Calendar.Model Calendar.OutMsg


step : Calendar.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd Calendar.update)


finish :
    (( Calendar.Model, Calendar.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


loadedCalendar : Journey
loadedCalendar =
    Calendar.init { monthParam = Nothing, today = today }
        |> Story.start
        |> step
            (Calendar.SummaryLoaded 0 (Ok [ summary "2026-07-20" 500, summary "2026-07-21" 1312 ]))


failedModel : Client.ApiError -> Calendar.Model
failedModel error =
    Calendar.init { monthParam = Nothing, today = today }
        |> Tuple.first
        |> (\model ->
                Calendar.update (Calendar.SummaryLoaded 0 (Err error)) model
                    |> (\( next, _, _ ) -> next)
           )

module Page.Diary.DaySummaryTest exposing (tests)

{-| W5 diary summary, header, celebration and meal-card behaviour.
-}

import Api.Client as Client
import Data.FoodLog as FoodLog exposing (FoodLog)
import Data.Goals exposing (GoalSnapshot, GoalSource(..), GoalTargets)
import Data.MealSlot as MealSlot exposing (MealSlot(..))
import Data.Nutrition as Nutrition exposing (NutrientAmount)
import Data.Route exposing (Route(..))
import Element
import Expect
import Html.Attributes as Attr
import I18n
import Lib.Date as LocalDate exposing (LocalDate)
import Page
import Page.Diary.Day as Day
import Support.Fixtures as Fixtures
import Test exposing (Test, describe, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector exposing (Selector)
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme


tests : Test
tests =
    describe "Page.Diary.Day summary"
        (summaryTests
            ++ [ describe "header"
                    [ test "today shows the long eyebrow and Today" <|
                        \_ ->
                            html env (loadedModel today today [ log 600 150 230 67 ] targets)
                                |> Expect.all
                                    [ \page -> page |> Query.has [ Selector.exactText "Today" ]
                                    , \page ->
                                        page
                                            |> Query.has
                                                [ Selector.exactText "SUNDAY, AUGUST 30" ]
                                    ]
                    , test "a past day shows the short date as the title" <|
                        \_ ->
                            html env (loadedModel past today [ log 600 150 230 67 ] targets)
                                |> Expect.all
                                    [ \page -> page |> Query.has [ Selector.exactText "Jul 20" ]
                                    , \page ->
                                        page
                                            |> Query.has
                                                [ Selector.exactText "MONDAY, JULY 20" ]
                                    , \page -> page |> Query.hasNot [ Selector.exactText "Today" ]
                                    ]
                    , test "the next control is inert on today" <|
                        \_ ->
                            let
                                model : Day.Model
                                model =
                                    loadedModel today today [] targets

                                page : Query.Single Day.Msg
                                page =
                                    html env model
                            in
                            Expect.all
                                [ \_ ->
                                    page
                                        |> Query.find [ byTestId "diary-next-day" ]
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "aria-disabled" "true")
                                            ]
                                , \_ ->
                                    page
                                        |> Query.find [ byTestId "diary-next-day" ]
                                        |> Query.hasNot
                                            [ Selector.attribute
                                                (Attr.attribute "role" "button")
                                            ]
                                , \_ ->
                                    outOf model Day.NextDayClicked
                                        |> Expect.equal Day.NoOp
                                ]
                                ()
                    , test "the next control navigates from a past day" <|
                        \_ ->
                            let
                                model : Day.Model
                                model =
                                    loadedModel past today [] targets

                                page : Query.Single Day.Msg
                                page =
                                    html env model
                            in
                            Expect.all
                                [ \_ ->
                                    page
                                        |> Query.find [ byTestId "diary-next-day" ]
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "role" "button")
                                            ]
                                , \_ ->
                                    page
                                        |> Query.find [ byTestId "diary-next-day" ]
                                        |> Query.hasNot
                                            [ Selector.attribute
                                                (Attr.attribute "aria-disabled" "true")
                                            ]
                                , \_ ->
                                    outOf model Day.NextDayClicked
                                        |> Expect.equal
                                            (Day.Navigate
                                                (DiaryDay
                                                    (Just (LocalDate.addDays 1 past))
                                                    Nothing
                                                )
                                            )
                                ]
                                ()
                    , test "both viewports keep the title and all three controls" <|
                        \_ ->
                            let
                                model : Day.Model
                                model =
                                    loadedModel today today [] targets
                            in
                            Expect.all
                                [ \_ ->
                                    html env model
                                        |> Query.has [ Selector.exactText "Today" ]
                                , \_ ->
                                    html narrowEnv model
                                        |> Query.has [ Selector.exactText "Today" ]
                                , \_ ->
                                    html narrowEnv model
                                        |> Expect.all
                                            [ \page ->
                                                page |> Query.has [ byTestId "diary-prev-day" ]
                                            , \page ->
                                                page |> Query.has [ byTestId "open-calendar" ]
                                            , \page ->
                                                page |> Query.has [ byTestId "diary-next-day" ]
                                            ]
                                ]
                                ()
                    , test "the previous control navigates one day back" <|
                        \_ ->
                            outOf (loadedModel today today [] targets) Day.PreviousDayClicked
                                |> Expect.equal
                                    (Day.Navigate
                                        (DiaryDay (Just (LocalDate.addDays -1 today)) Nothing)
                                    )
                    , test "the header controls meet the 44px touch target" <|
                        \_ ->
                            let
                                page : Query.Single Day.Msg
                                page =
                                    html env (loadedModel today today [] targets)
                            in
                            Expect.all
                                [ \_ ->
                                    page
                                        |> Query.find [ byTestId "diary-prev-day" ]
                                        |> Query.has [ Selector.class "height-px-44px" ]
                                , \_ ->
                                    page
                                        |> Query.find [ byTestId "open-calendar" ]
                                        |> Query.has [ Selector.class "height-px-44px" ]
                                , \_ ->
                                    page
                                        |> Query.find [ byTestId "diary-next-day" ]
                                        |> Query.has [ Selector.class "height-px-44px" ]
                                ]
                                ()
                    , test "weekday math holds across month, year and leap boundaries" <|
                        \_ ->
                            [ ( "2026-01-01", "THURSDAY, JANUARY 1" )
                            , ( "2026-02-01", "SUNDAY, FEBRUARY 1" )
                            , ( "2024-02-29", "THURSDAY, FEBRUARY 29" )
                            , ( "2028-02-29", "TUESDAY, FEBRUARY 29" )
                            , ( "2026-12-31", "THURSDAY, DECEMBER 31" )
                            ]
                                |> List.map
                                    (\( raw, eyebrow ) _ ->
                                        let
                                            date : LocalDate
                                            date =
                                                Fixtures.date raw
                                        in
                                        html env (loadedModel date today [] targets)
                                            |> Query.has [ Selector.exactText eyebrow ]
                                    )
                                |> (\checks -> Expect.all checks ())
                    ]
               , describe "layout"
                    [ test "the summary is a row only for desktop classes" <|
                        \_ ->
                            Expect.all
                                [ \_ ->
                                    html env (loadedModel today today [] targets)
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "data-summary-layout" "row")
                                            ]
                                , \_ ->
                                    html tabletEnv (loadedModel today today [] targets)
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "data-summary-layout" "stacked")
                                            ]
                                , \_ ->
                                    html phoneEnv (loadedModel today today [] targets)
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "data-summary-layout" "stacked")
                                            ]
                                ]
                                ()
                    , stackedStructureTest "tablet" tabletEnv
                    , stackedStructureTest "phone" phoneEnv
                    , stackedStructureTest "narrow phone" narrowPhoneEnv
                    , summaryStageTest "phone"
                        phoneEnv
                        { ringo = 120, plate = 136, plateClass = "ui-plate-large" }
                    , summaryStageTest "narrow phone"
                        narrowPhoneEnv
                        { ringo = 88, plate = 96, plateClass = "ui-plate-small" }
                    , summaryStageTest "tablet"
                        tabletEnv
                        { ringo = 156, plate = 168, plateClass = "ui-plate-large" }
                    ]
               , describe "states"
                    [ test "a failed diary keeps the header but drops the summary" <|
                        \_ ->
                            let
                                model : Day.Model
                                model =
                                    Day.init
                                        { date = today
                                        , calendarMonth = Nothing
                                        , today = today
                                        }
                                        |> Tuple.first
                                        |> apply (Day.LogsLoaded today (Err Client.NetworkError))

                                page : Query.Single Day.Msg
                                page =
                                    html env model
                            in
                            Expect.all
                                [ \_ -> page |> Query.has [ Selector.exactText "Today" ]
                                , \_ -> page |> Query.hasNot [ byTestId "diary-summary" ]
                                , \_ -> page |> Query.has [ byTestId "ringo" ]
                                , \_ -> page |> Query.has [ byTestId "error-banner" ]
                                , \_ -> page |> Query.has [ byTestId "manage-meal-slots" ]
                                ]
                                ()
                    , test "a failed goal stays on screen when the logs arrive after it" <|
                        \_ ->
                            Day.init
                                { date = today
                                , calendarMonth = Nothing
                                , today = today
                                }
                                |> Tuple.first
                                |> apply (Day.GoalLoaded today (Err Client.NetworkError))
                                |> apply (Day.LogsLoaded today (Ok []))
                                |> html env
                                |> Query.has [ byTestId "error-banner" ]
                    , test "retrying a failed diary loads the day again" <|
                        \_ ->
                            let
                                failed : Day.Model
                                failed =
                                    Day.init
                                        { date = today
                                        , calendarMonth = Nothing
                                        , today = today
                                        }
                                        |> Tuple.first
                                        |> apply (Day.LogsLoaded today (Err Client.NetworkError))

                                retried : Day.Model
                                retried =
                                    apply Day.RetryClicked failed
                            in
                            Expect.all
                                [ \_ ->
                                    outOf failed Day.RetryClicked
                                        |> Expect.equal Day.RequestDiaryData
                                , \_ -> Day.isBusy retried |> Expect.equal True
                                , \_ ->
                                    retried
                                        |> apply (Day.LogsLoaded today (Ok []))
                                        |> apply
                                            (Day.GoalLoaded today
                                                (Ok
                                                    { requestedDate = today
                                                    , effectiveFrom = Nothing
                                                    , source = Default
                                                    , targets = targets
                                                    }
                                                )
                                            )
                                        |> apply
                                            (Day.PrefsReceived (Ok { enabledMealSlots = [] }))
                                        |> html env
                                        |> Query.hasNot [ byTestId "error-banner" ]
                                ]
                                ()
                    , test "a zero calorie target shows no status text" <|
                        \_ ->
                            let
                                page : Query.Single Day.Msg
                                page =
                                    html env
                                        (loadedModel today
                                            today
                                            [ log 500 46 0 0 ]
                                            { calorieTarget = 0
                                            , proteinTargetG = 0
                                            , carbsTargetG = 0
                                            , fatTargetG = 0
                                            }
                                        )
                            in
                            Expect.all
                                [ \_ -> page |> Query.hasNot [ Selector.exactText "0 kcal left" ]
                                , \_ -> page |> Query.hasNot [ Selector.exactText "On target" ]
                                , \_ ->
                                    page
                                        |> Query.find [ byTestId "calorie-bar" ]
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "data-width" "0")
                                            ]
                                , \_ -> page |> Query.hasNot [ byTestId "calorie-bar-fill" ]
                                ]
                                ()
                    ]
               , describe "celebration model"
                    [ describe "reachedProteinGoal"
                        (List.map reachedCase reachedCases)
                    , test "an initial load never celebrates" <|
                        \_ ->
                            Day.init { date = today, calendarMonth = Nothing, today = today }
                                |> Tuple.first
                                |> apply (Day.LogsLoaded today (Ok [ log 2000 170 230 67 ]))
                                |> apply (Day.GoalLoaded today (Ok (goal today targets)))
                                |> Expect.all
                                    [ \model -> model.celebration |> Expect.equal Day.NotCelebrated
                                    , \model ->
                                        html env model
                                            |> Query.hasNot
                                                [ Selector.exactText "Protein goal reached" ]
                                    ]
                    , test "a goal arriving before the initial logs never celebrates" <|
                        \_ ->
                            Day.init { date = today, calendarMonth = Nothing, today = today }
                                |> Tuple.first
                                |> apply (Day.GoalLoaded today (Ok (goal today targets)))
                                |> apply (Day.LogsLoaded today (Ok [ log 2000 170 230 67 ]))
                                |> .celebration
                                |> Expect.equal Day.NotCelebrated
                    , test "a reload of an already-high day does not celebrate" <|
                        \_ ->
                            loadedModel today today [ log 2000 170 230 67 ] targets
                                |> .celebration
                                |> Expect.equal Day.NotCelebrated
                    , test "a refresh after an already-met day does not celebrate" <|
                        \_ ->
                            loadedModel today today [ log 2000 170 230 67 ] targets
                                |> apply (Day.LogsLoaded today (Ok [ log 2000 170 230 67 ]))
                                |> .celebration
                                |> Expect.equal Day.NotCelebrated
                    , test "a past day does not celebrate a crossing" <|
                        \_ ->
                            loadedModel past today [ logOn past 1000 100 230 67 ] targets
                                |> apply (Day.LogsLoaded past (Ok [ logOn past 1200 170 230 67 ]))
                                |> .celebration
                                |> Expect.equal Day.NotCelebrated
                    , test "protein crossing up on today celebrates" <|
                        \_ ->
                            loadedModel today today [ log 1000 100 230 67 ] targets
                                |> apply (Day.LogsLoaded today (Ok [ log 1200 150 230 67 ]))
                                |> .celebration
                                |> Expect.equal Day.Showing
                    , test "calories, carbs or fat crossing alone does not celebrate" <|
                        \_ ->
                            loadedModel today today [ log 1000 100 230 67 ] targets
                                |> apply (Day.LogsLoaded today (Ok [ log 3200 100 500 200 ]))
                                |> .celebration
                                |> Expect.equal Day.NotCelebrated
                    , test "protein falling across the goal does not celebrate" <|
                        \_ ->
                            loadedModel today today [ log 2000 170 230 67 ] targets
                                |> apply (Day.LogsLoaded today (Ok [ log 1000 100 230 67 ]))
                                |> .celebration
                                |> Expect.equal Day.NotCelebrated
                    , test "lowering the goal below the current protein does not celebrate" <|
                        \_ ->
                            loadedModel today today [ log 1000 100 230 67 ] targets
                                |> apply
                                    (Day.GoalLoaded today
                                        (Ok (goal today { targets | proteinTargetG = 50 }))
                                    )
                                |> .celebration
                                |> Expect.equal Day.NotCelebrated
                    , test "a second crossing in the same session stays done" <|
                        \_ ->
                            loadedModel today today [ log 1000 100 230 67 ] targets
                                |> apply (Day.LogsLoaded today (Ok [ log 1200 150 230 67 ]))
                                |> apply Day.CelebrationEnded
                                |> apply (Day.LogsLoaded today (Ok [ log 1000 100 230 67 ]))
                                |> apply (Day.LogsLoaded today (Ok [ log 1200 150 230 67 ]))
                                |> .celebration
                                |> Expect.equal Day.Done
                    , test "a crossing while showing keeps one showing state" <|
                        \_ ->
                            loadedModel today today [ log 1000 100 230 67 ] targets
                                |> apply (Day.LogsLoaded today (Ok [ log 1200 150 230 67 ]))
                                |> apply (Day.LogsLoaded today (Ok [ log 1000 100 230 67 ]))
                                |> apply (Day.LogsLoaded today (Ok [ log 1200 150 230 67 ]))
                                |> .celebration
                                |> Expect.equal Day.Showing
                    ]
               , describe "Ringo's mood" (List.map moodCase moodCases)
               , describe "celebration view"
                    [ test "while showing there is one Ringo in celebrate and one status" <|
                        \_ ->
                            let
                                model : Day.Model
                                model =
                                    showingModel

                                page : Query.Single Day.Msg
                                page =
                                    html env model
                            in
                            Expect.all
                                [ \_ ->
                                    page
                                        |> Query.findAll [ byTestId "ringo" ]
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    page
                                        |> Query.find [ byTestId "ringo" ]
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "data-ringo-pose" "celebrate")
                                            ]
                                , \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute (Attr.attribute "role" "status") ]
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    page
                                        |> Query.find [ byTestId "celebration-status" ]
                                        |> Query.has
                                            [ Selector.exactText "Protein goal reached" ]
                                , \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute
                                                (Attr.attribute "stroke" "#FF6B8E")
                                            ]
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute
                                                (Attr.attribute "stroke" "#8CD867")
                                            ]
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute
                                                (Attr.attribute "stroke" "#FFD447")
                                            ]
                                        |> Query.count (Expect.equal 1)
                                ]
                                ()
                    , test "after the celebration the region is empty and Ringo stays strong" <|
                        \_ ->
                            let
                                model : Day.Model
                                model =
                                    showingModel
                                        |> apply Day.CelebrationEnded

                                page : Query.Single Day.Msg
                                page =
                                    html env model
                            in
                            Expect.all
                                [ \_ -> model.celebration |> Expect.equal Day.Done
                                , \_ ->
                                    page
                                        |> Query.find [ byTestId "ringo" ]
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "data-ringo-pose" "strong")
                                            ]
                                , \_ ->
                                    page
                                        |> Query.find [ byTestId "celebration-status" ]
                                        |> Query.hasNot
                                            [ Selector.exactText "Protein goal reached" ]
                                , \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute (Attr.attribute "role" "status") ]
                                        |> Query.count (Expect.equal 1)
                                ]
                                ()
                    , test "a stuffed day celebrates first and resumes stuffed" <|
                        \_ ->
                            let
                                loaded : Day.Model
                                loaded =
                                    loadedModel today today [ log 3150 100 230 67 ] targets

                                showing : Day.Model
                                showing =
                                    loaded
                                        |> apply (Day.LogsLoaded today (Ok [ log 3150 150 230 67 ]))

                                ended : Day.Model
                                ended =
                                    showing |> apply Day.CelebrationEnded
                            in
                            Expect.all
                                [ \_ -> showing.celebration |> Expect.equal Day.Showing
                                , \_ ->
                                    html env showing
                                        |> Query.find [ byTestId "ringo" ]
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "data-ringo-pose" "celebrate")
                                            , Selector.attribute
                                                (Attr.attribute "data-ringo-body" "fat")
                                            ]
                                , \_ ->
                                    html env ended
                                        |> Query.find [ byTestId "ringo" ]
                                        |> Query.has
                                            [ Selector.attribute
                                                (Attr.attribute "data-ringo-pose" "stuffed")
                                            ]
                                ]
                                ()
                    ]
               , describe "macro legend"
                    [ test "grams are shown by default" <|
                        \_ ->
                            let
                                page : Query.Single Day.Msg
                                page =
                                    html env legendModel
                            in
                            Expect.all
                                [ \_ -> legendHas page "108"
                                , \_ -> legendHas page " / 120 g"
                                , \_ -> legendHas page "142"
                                , \_ -> legendHas page " / 230 g"
                                , \_ -> legendHas page "22"
                                , \_ -> legendHas page " / 67 g"
                                ]
                                ()
                    , test "percent mode rounds each ratio and drops the unit" <|
                        \_ ->
                            let
                                page : Query.Single Day.Msg
                                page =
                                    html env (apply Day.MacroModeToggled legendModel)
                            in
                            Expect.all
                                [ \_ -> legendHas page "90%"
                                , \_ -> legendHas page "62%"
                                , \_ -> legendHas page "33%"
                                , \_ -> legendHasNot page " / 120 g"
                                ]
                                ()
                    , test "a macro with no target shows grams in both modes" <|
                        \_ ->
                            let
                                model : Day.Model
                                model =
                                    loadedModel today
                                        today
                                        [ log 500 46 0 0 ]
                                        { calorieTarget = 0
                                        , proteinTargetG = 0
                                        , carbsTargetG = 0
                                        , fatTargetG = 0
                                        }

                                gramsPage : Query.Single Day.Msg
                                gramsPage =
                                    html env model

                                percentPage : Query.Single Day.Msg
                                percentPage =
                                    html env (apply Day.MacroModeToggled model)
                            in
                            Expect.all
                                [ \_ -> legendHas gramsPage "46"
                                , \_ -> legendHas gramsPage " g"
                                , \_ -> legendHas percentPage "46"
                                , \_ -> legendHasNot percentPage "0%"
                                ]
                                ()
                    , test "summaryMacros clamps fractions and treats no target as zero" <|
                        \_ ->
                            Expect.all
                                [ \_ ->
                                    Day.summaryMacros
                                        { targets | proteinTargetG = 150 }
                                        [ nutrient "PROTEIN_G" "180" "g" ]
                                        |> .protein
                                        |> Expect.within (Expect.Absolute 0.0001) 1
                                , \_ ->
                                    Day.summaryMacros
                                        { targets | carbsTargetG = 120 }
                                        [ nutrient "CARBS_G" "108" "g" ]
                                        |> .carbs
                                        |> Expect.within (Expect.Absolute 0.0001) 0.9
                                , \_ ->
                                    Day.summaryMacros
                                        { targets | fatTargetG = 0 }
                                        [ nutrient "FAT_G" "50" "g" ]
                                        |> .fat
                                        |> Expect.within (Expect.Absolute 0.0001) 0
                                ]
                                ()
                    , test "calorieFraction clamps to 0...1 and a missing target is zero" <|
                        \_ ->
                            Expect.all
                                [ \_ ->
                                    Day.calorieFraction 600 2000
                                        |> Expect.within (Expect.Absolute 0.0001) 0.3
                                , \_ ->
                                    Day.calorieFraction 2400 2000
                                        |> Expect.within (Expect.Absolute 0.0001) 1
                                , \_ ->
                                    Day.calorieFraction 0 0
                                        |> Expect.within (Expect.Absolute 0.0001) 0
                                , \_ ->
                                    Day.calorieFraction 500 0
                                        |> Expect.within (Expect.Absolute 0.0001) 0
                                ]
                                ()
                    , test "macro dots use the macro tokens and a muted fallback" <|
                        \_ ->
                            Expect.all
                                [ \_ ->
                                    Day.macroColor Theme.light Nutrition.Protein
                                        |> Expect.equal Theme.light.protein
                                , \_ ->
                                    Day.macroColor Theme.light Nutrition.Carbs
                                        |> Expect.equal Theme.light.carbs
                                , \_ ->
                                    Day.macroColor Theme.light Nutrition.Fat
                                        |> Expect.equal Theme.light.fat
                                ]
                                ()
                    ]
               , describe "actions and skeleton"
                    [ test "Details and Edit goals render once and emit their messages" <|
                        \_ ->
                            let
                                model : Day.Model
                                model =
                                    loadedModel today today [] targets

                                page : Query.Single Day.Msg
                                page =
                                    html env model

                                buttonContaining : String -> List Selector
                                buttonContaining label =
                                    [ Selector.attribute (Attr.attribute "role" "button")
                                    , Selector.containing [ Selector.text label ]
                                    ]
                            in
                            Expect.all
                                [ \_ ->
                                    page
                                        |> Query.findAll (buttonContaining "Details")
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    page
                                        |> Query.find (buttonContaining "Details")
                                        |> Event.simulate Event.click
                                        |> Event.expect Day.DetailsClicked
                                , \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute
                                                (Attr.attribute "role" "button")
                                            , Selector.attribute
                                                (Attr.attribute "aria-label"
                                                    (I18n.en TidDiaryEditGoals)
                                                )
                                            ]
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    page
                                        |> Query.find
                                            [ Selector.attribute
                                                (Attr.attribute "role" "button")
                                            , Selector.attribute
                                                (Attr.attribute "aria-label"
                                                    (I18n.en TidDiaryEditGoals)
                                                )
                                            ]
                                        |> Event.simulate Event.click
                                        |> Event.expect Day.GoalsClicked
                                , \_ ->
                                    page
                                        |> Query.hasNot
                                            [ Selector.text "Edit today's goals" ]
                                ]
                                ()
                    , test "the skeleton keeps one status region and the new geometry" <|
                        \_ ->
                            let
                                model : Day.Model
                                model =
                                    Day.init
                                        { date = today
                                        , calendarMonth = Nothing
                                        , today = today
                                        }
                                        |> Tuple.first

                                page : Query.Single Day.Msg
                                page =
                                    html env model
                            in
                            Expect.all
                                [ \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute (Attr.attribute "role" "status") ]
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    page
                                        |> Query.findAll [ byTestId "ringo-plate-skeleton" ]
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    page
                                        |> Query.findAll [ byTestId "macro-row-skeleton" ]
                                        |> Query.count (Expect.equal 3)
                                , \_ ->
                                    page
                                        |> Query.findAll [ byTestId "macro-bar" ]
                                        |> Query.count (Expect.equal 0)
                                , \_ ->
                                    page
                                        |> Query.hasNot [ byTestId "summary-skeleton-row" ]
                                ]
                                ()
                    , skeletonStackedTest "tablet" tabletEnv
                    , skeletonStackedTest "phone" phoneEnv
                    , skeletonStackedTest "narrow phone" narrowPhoneEnv
                    , skeletonPlateSizeTest "phone" phoneEnv 136
                    , skeletonPlateSizeTest "narrow phone" narrowPhoneEnv 96
                    ]
               , describe "meal cards"
                    [ test "the slot header rounds the sum while each row keeps its own value" <|
                        \_ ->
                            let
                                page : Query.Single Day.Msg
                                page =
                                    html env
                                        (loadedModel today
                                            today
                                            [ log 300.4 46.5 0 3.5, log 130 0 0 0 ]
                                            targets
                                        )

                                slot : Query.Single Day.Msg
                                slot =
                                    page
                                        |> Query.find
                                            [ byTestId "meal-slot-card"
                                            , Selector.containing [ Selector.text "Lunch" ]
                                            ]
                            in
                            Expect.all
                                [ \_ -> slot |> Query.has [ Selector.exactText "430 kcal" ]
                                , \_ -> slot |> Query.has [ Selector.exactText "300 kcal" ]
                                , \_ -> slot |> Query.has [ Selector.exactText "130 kcal" ]
                                , \_ -> slot |> Query.hasNot [ Selector.exactText "430.4 kcal" ]
                                ]
                                ()
                    , test "a single slot rounds both the header and the row" <|
                        \_ ->
                            let
                                page : Query.Single Day.Msg
                                page =
                                    html env
                                        (loadedModel today
                                            today
                                            [ log 429.6 46.5 0 3.5 ]
                                            targets
                                        )
                            in
                            page
                                |> Query.find
                                    [ byTestId "meal-slot-card"
                                    , Selector.containing [ Selector.text "Lunch" ]
                                    ]
                                |> Query.findAll [ Selector.exactText "430 kcal" ]
                                |> Query.count (Expect.equal 2)
                    , test "a log row has one dominant-macro dot and no macro bar" <|
                        \_ ->
                            let
                                page : Query.Single Day.Msg
                                page =
                                    html env
                                        (loadedModel today
                                            today
                                            [ log 430 46.5 0 3.5 ]
                                            targets
                                        )

                                slot : Query.Single Day.Msg
                                slot =
                                    page
                                        |> Query.find
                                            [ byTestId "meal-slot-card"
                                            , Selector.containing [ Selector.text "Lunch" ]
                                            ]
                            in
                            Expect.all
                                [ \_ ->
                                    slot
                                        |> Query.findAll
                                            [ Selector.attribute
                                                (Attr.attribute "aria-label" "Protein-rich")
                                            ]
                                        |> Query.count (Expect.equal 1)
                                , \_ ->
                                    slot
                                        |> Query.findAll [ byTestId "macro-bar" ]
                                        |> Query.count (Expect.equal 0)
                                ]
                                ()
                    , test "Add food is a sentence-case soft button with a plus icon" <|
                        \_ ->
                            let
                                page : Query.Single Day.Msg
                                page =
                                    html env (loadedModel today today [] targets)
                            in
                            Expect.all
                                [ \_ -> page |> Query.has [ Selector.text "Add food" ]
                                , \_ -> page |> Query.hasNot [ Selector.text "+ Add Food" ]
                                , \_ ->
                                    page
                                        |> Query.findAll
                                            [ Selector.attribute
                                                (Attr.attribute "data-icon" "plus")
                                            ]
                                        |> Query.count (Expect.greaterThan 0)
                                ]
                                ()
                    , test "Add food is localised in Hindi" <|
                        \_ ->
                            html { env | language = HI_IN }
                                (loadedModel today today [] targets)
                                |> Query.has [ Selector.text (I18n.t HI_IN TidDiaryAddFood) ]
                    , test "the macro toggles meet the 44px touch target" <|
                        \_ ->
                            let
                                page : Query.Single Day.Msg
                                page =
                                    html env (loadedModel today today [] targets)
                            in
                            Expect.all
                                [ \_ ->
                                    page
                                        |> Query.find [ byTestId "macro-mode-toggle" ]
                                        |> Query.has [ Selector.class "height-px-44px" ]
                                , \_ ->
                                    page
                                        |> Query.findAll [ byTestId "meal-macro-mode-toggle" ]
                                        |> Query.each
                                            (Query.has [ Selector.class "height-px-44px" ])
                                ]
                                ()
                    ]
               , describe "page command propagation"
                    [ test "the store refresh keeps one timer and a repeat crossing adds none" <|
                        \_ ->
                            let
                                pane : Page.Pane
                                pane =
                                    Page.DiaryPane
                                        { date = today, calendarMonth = Nothing }
                                        (loadedModel today
                                            today
                                            [ log 1000 100 230 67 ]
                                            targets
                                        )

                                ( showingPanes, showingCommands ) =
                                    Page.updateDiaryPanes today
                                        (Day.LogsLoaded today (Ok [ log 1200 150 230 67 ]))
                                        [ pane ]

                                ( lowerPanes, lowerCommands ) =
                                    Page.updateDiaryPanes today
                                        (Day.LogsLoaded today (Ok [ log 1000 100 230 67 ]))
                                        showingPanes

                                ( againPanes, againCommands ) =
                                    Page.updateDiaryPanes today
                                        (Day.LogsLoaded today (Ok [ log 1200 150 230 67 ]))
                                        lowerPanes

                                ( _, normalCommands ) =
                                    Page.updateDiaryPanes today
                                        (Day.LatestSlotsReceived today (Ok { slots = [] }))
                                        againPanes

                                ( endedPanes, _ ) =
                                    Page.updateDiaryPanes today Day.CelebrationEnded againPanes
                            in
                            Expect.all
                                [ \_ -> showingCommands |> List.length |> Expect.equal 1
                                , \_ -> lowerCommands |> List.length |> Expect.equal 0
                                , \_ -> againCommands |> List.length |> Expect.equal 0
                                , \_ -> normalCommands |> List.length |> Expect.equal 0
                                , \_ ->
                                    celebrationOf showingPanes
                                        |> Expect.equal (Just Day.Showing)
                                , \_ ->
                                    celebrationOf endedPanes
                                        |> Expect.equal (Just Day.Done)
                                ]
                                ()
                    ]
               ]
        )


celebrationOf : List Page.Pane -> Maybe Day.CelebrationState
celebrationOf panes =
    panes
        |> List.filterMap
            (\pane ->
                case pane of
                    Page.DiaryPane _ diary ->
                        Just diary.celebration

                    _ ->
                        Nothing
            )
        |> List.head


summaryTests : List Test
summaryTests =
    List.map summaryCaseTest summaryCases


type alias SummaryCase =
    { name : String
    , hero : String
    , eaten : Float
    , status : List String
    , fill : String
    , width : Float
    , pose : String
    , body : String
    }


summaryCases : List SummaryCase
summaryCases =
    [ summaryCase "30 percent" "600" 600 [ "1,400", " kcal left" ] "levelFar" 0.3 "hungry" "normal"
    , summaryCase "67 percent"
        "1,340"
        1340
        [ "660", " kcal left" ]
        "levelMid"
        0.67
        "strong"
        "normal"
    , summaryCase "94 percent"
        "1,880"
        1880
        [ "120", " kcal left" ]
        "levelAlmost"
        0.94
        "strong"
        "normal"
    , summaryCase "on target" "2,010" 2010 [ "On target" ] "levelMet" 1 "strong" "normal"
    , summaryCase "+350" "2,400" 2400 [ "350", " kcal over" ] "over1" 1 "idle" "fat"
    , summaryCase "+700" "2,750" 2750 [ "700", " kcal over" ] "over2" 1 "idle" "fat"
    , summaryCase "+1100" "3,150" 3150 [ "1,100", " kcal over" ] "over3" 1 "stuffed" "fat"
    ]


summaryCase :
    String
    -> String
    -> Float
    -> List String
    -> String
    -> Float
    -> String
    -> String
    -> SummaryCase
summaryCase name hero eaten status fill width pose body =
    { name = name
    , hero = hero
    , eaten = eaten
    , status = status
    , fill = fill
    , width = width
    , pose = pose
    , body = body
    }


summaryCaseTest : SummaryCase -> Test
summaryCaseTest testCase =
    test ("the summary renders " ++ testCase.name) <|
        \_ ->
            let
                model : Day.Model
                model =
                    loadedModel today today [ log testCase.eaten 150 230 67 ] targets

                page : Query.Single Day.Msg
                page =
                    html env model
            in
            Expect.all
                [ \_ ->
                    page
                        |> Query.find [ byTestId "calorie-bar" ]
                        |> Query.has
                            [ Selector.attribute
                                (Attr.attribute "data-fill" testCase.fill)
                            , Selector.attribute
                                (Attr.attribute "data-width"
                                    (String.fromFloat testCase.width)
                                )
                            ]
                , \_ ->
                    page
                        |> Expect.all
                            (List.map
                                (\fragment pageForText ->
                                    pageForText
                                        |> Query.has [ Selector.exactText fragment ]
                                )
                                testCase.status
                            )
                , \_ -> page |> Query.has [ Selector.exactText testCase.hero ]
                , \_ -> page |> Query.has [ Selector.exactText "of 2,000 kcal" ]
                , \_ ->
                    page
                        |> Query.find [ byTestId "ringo" ]
                        |> Query.has
                            [ Selector.attribute
                                (Attr.attribute "data-ringo-pose" testCase.pose)
                            , Selector.attribute
                                (Attr.attribute "data-ringo-body" testCase.body)
                            , Selector.attribute (Attr.attribute "aria-hidden" "true")
                            , Selector.attribute (Attr.attribute "width" "156")
                            , Selector.attribute (Attr.attribute "height" "156")
                            ]
                , \_ ->
                    page
                        |> Query.find [ byTestId "plate" ]
                        |> Query.has
                            [ Selector.class "width-px-168"
                            , Selector.class "height-px-168px"
                            ]
                , \_ ->
                    page
                        |> Query.findAll
                            [ Selector.attribute (Attr.attribute "role" "status") ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    page
                        |> Query.findAll [ byTestId "ringo" ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    page
                        |> Query.findAll [ byTestId "macro-bar" ]
                        |> Query.count (Expect.equal 0)
                , \_ ->
                    page
                        |> Query.findAll [ byTestId "calorie-bar" ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    page
                        |> Query.findAll
                            [ Selector.tag "circle"
                            , Selector.attribute (Attr.attribute "stroke" "#FF6B8E")
                            ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    page
                        |> Query.findAll
                            [ Selector.attribute (Attr.attribute "stroke" "#8CD867") ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    page
                        |> Query.findAll
                            [ Selector.attribute (Attr.attribute "stroke" "#FFD447") ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    page
                        |> Query.find [ byTestId "ringo-plate" ]
                        |> Query.has [ Selector.attribute (Attr.attribute "data-size" "168") ]
                ]
                ()


stackedStructureTest : String -> Env -> Test
stackedStructureTest name viewEnv =
    test ("the stacked summary keeps the plate and macro legend in one row on " ++ name) <|
        \_ ->
            let
                page : Query.Single Day.Msg
                page =
                    html viewEnv (loadedModel today today [] targets)

                stackedRow : Query.Single Day.Msg
                stackedRow =
                    page
                        |> Query.find
                            [ Selector.attribute
                                (Attr.attribute "data-summary-stacked-row" "plate-legend")
                            ]
            in
            Expect.all
                [ \_ ->
                    page
                        |> Query.find
                            [ Selector.attribute
                                (Attr.attribute "data-summary-layout" "stacked")
                            ]
                        |> Query.children []
                        |> Query.count (Expect.equal 2)
                , \_ ->
                    stackedRow
                        |> Query.children []
                        |> Query.count (Expect.equal 2)
                , \_ -> stackedRow |> Query.has [ byTestId "ringo-plate" ]
                , \_ -> stackedRow |> Query.has [ byTestId "macro-legend" ]
                , \_ ->
                    page
                        |> Query.findAll [ byTestId "plate" ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    page
                        |> Query.findAll [ byTestId "macro-legend" ]
                        |> Query.count (Expect.equal 1)
                ]
                ()


summaryStageTest :
    String
    -> Env
    -> { ringo : Int, plate : Int, plateClass : String }
    -> Test
summaryStageTest name viewEnv expected =
    test ("the " ++ name ++ " summary sizes the Ringo stage") <|
        \_ ->
            let
                page : Query.Single Day.Msg
                page =
                    html viewEnv (loadedModel today today [] targets)
            in
            Expect.all
                [ \_ ->
                    page
                        |> Query.find [ byTestId "ringo" ]
                        |> Query.has
                            [ Selector.attribute
                                (Attr.attribute "width" (String.fromInt expected.ringo))
                            , Selector.attribute
                                (Attr.attribute "height" (String.fromInt expected.ringo))
                            ]
                , \_ ->
                    page
                        |> Query.find [ byTestId "plate" ]
                        |> Query.has
                            [ Selector.class ("width-px-" ++ String.fromInt expected.plate)
                            , Selector.class
                                ("height-px-" ++ String.fromInt expected.plate ++ "px")
                            , Selector.class expected.plateClass
                            ]
                , \_ ->
                    page
                        |> Query.find [ byTestId "ringo-plate" ]
                        |> Query.has
                            [ Selector.attribute
                                (Attr.attribute "data-size" (String.fromInt expected.plate))
                            ]
                ]
                ()


skeletonStackedTest : String -> Env -> Test
skeletonStackedTest name viewEnv =
    test ("the stacked skeleton keeps the plate and legend in one row on " ++ name) <|
        \_ ->
            let
                model : Day.Model
                model =
                    Day.init
                        { date = today
                        , calendarMonth = Nothing
                        , today = today
                        }
                        |> Tuple.first

                page : Query.Single Day.Msg
                page =
                    html viewEnv model

                row : Query.Single Day.Msg
                row =
                    page |> Query.find [ byTestId "summary-skeleton-row" ]
            in
            Expect.all
                [ \_ ->
                    page
                        |> Query.find
                            [ Selector.attribute
                                (Attr.attribute "data-summary-layout" "stacked")
                            ]
                        |> Query.children []
                        |> Query.count (Expect.equal 2)
                , \_ ->
                    row
                        |> Query.children []
                        |> Query.count (Expect.equal 2)
                , \_ ->
                    row
                        |> Query.findAll [ byTestId "ringo-plate-skeleton" ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    row
                        |> Query.findAll [ byTestId "macro-row-skeleton" ]
                        |> Query.count (Expect.equal 3)
                ]
                ()


skeletonPlateSizeTest : String -> Env -> Int -> Test
skeletonPlateSizeTest name viewEnv size =
    test ("the " ++ name ++ " skeleton plate uses the " ++ String.fromInt size ++ "px plate") <|
        \_ ->
            let
                model : Day.Model
                model =
                    Day.init
                        { date = today
                        , calendarMonth = Nothing
                        , today = today
                        }
                        |> Tuple.first
            in
            html viewEnv model
                |> Query.find [ byTestId "ringo-plate-skeleton" ]
                |> Query.has
                    [ Selector.class ("width-px-" ++ String.fromInt size)
                    , Selector.class ("height-px-" ++ String.fromInt size ++ "px")
                    ]


type alias ReachedCase =
    { name : String
    , before : Day.ProteinProgress
    , after : Day.ProteinProgress
    , expected : Bool
    }


reachedCases : List ReachedCase
reachedCases =
    [ { name = "before below, after at goal"
      , before = { value = 100, goal = 150 }
      , after = { value = 150, goal = 150 }
      , expected = True
      }
    , { name = "before below, after above goal"
      , before = { value = 100, goal = 150 }
      , after = { value = 170, goal = 150 }
      , expected = True
      }
    , { name = "just below crosses"
      , before = { value = 149.9, goal = 150 }
      , after = { value = 150, goal = 150 }
      , expected = True
      }
    , { name = "already at goal"
      , before = { value = 150, goal = 150 }
      , after = { value = 170, goal = 150 }
      , expected = False
      }
    , { name = "protein falls"
      , before = { value = 170, goal = 150 }
      , after = { value = 100, goal = 150 }
      , expected = False
      }
    , { name = "still below"
      , before = { value = 100, goal = 150 }
      , after = { value = 120, goal = 150 }
      , expected = False
      }
    , { name = "no goal"
      , before = { value = 0, goal = 0 }
      , after = { value = 50, goal = 0 }
      , expected = False
      }
    , { name = "no goal unchanged"
      , before = { value = 46, goal = 0 }
      , after = { value = 46, goal = 0 }
      , expected = False
      }
    , { name = "NaN before value"
      , before = { value = sqrt -1, goal = 150 }
      , after = { value = 170, goal = 150 }
      , expected = False
      }
    , { name = "infinite after value"
      , before = { value = 100, goal = 150 }
      , after = { value = 1.0e308 * 10, goal = 150 }
      , expected = False
      }
    , { name = "NaN goal"
      , before = { value = 100, goal = sqrt -1 }
      , after = { value = 170, goal = sqrt -1 }
      , expected = False
      }
    ]


reachedCase :
    { name : String, before : Day.ProteinProgress, after : Day.ProteinProgress, expected : Bool }
    -> Test
reachedCase reached =
    test reached.name <|
        \_ ->
            Day.reachedProteinGoal reached.before reached.after
                |> Expect.equal reached.expected


legendHas : Query.Single Day.Msg -> String -> Expect.Expectation
legendHas page text =
    page
        |> Query.find [ byTestId "macro-legend" ]
        |> Query.has [ Selector.exactText text ]


legendHasNot : Query.Single Day.Msg -> String -> Expect.Expectation
legendHasNot page text =
    page
        |> Query.find [ byTestId "macro-legend" ]
        |> Query.hasNot [ Selector.exactText text ]


type alias MoodCase =
    { name : String
    , date : LocalDate
    , calories : Float
    , protein : Float
    , targets : GoalTargets
    , pose : String
    }


moodCases : List MoodCase
moodCases =
    let
        on : LocalDate -> String -> Float -> Float -> String -> MoodCase
        on date name calories protein pose =
            { name = name
            , date = date
            , calories = calories
            , protein = protein
            , targets = targets
            , pose = pose
            }

        met : Float
        met =
            targets.proteinTargetG

        short : Float
        short =
            met - 1
    in
    [ on today "nothing eaten yet is hungry" 0 0 "hungry"
    , on today "just under 50% is hungry" 999 short "hungry"
    , on today "under 50% stays hungry with protein met" 999 met "hungry"
    , on today "50% has him mid-meal" 1000 short "eating"
    , on today "50% with protein met is strong" 1000 met "strong"
    , on today "the top of the target band with protein met is strong" 2050 met "strong"
    , on today "on target without protein has him mid-meal" 2000 short "eating"
    , on today "over with protein met is idle" 2051 met "idle"
    , on today "far over with protein met is stuffed" 3050 met "stuffed"
    , on past "a low past day is idle" 600 0 "idle"
    , on past "a past day with protein met is idle" 1500 met "idle"
    , on past "a past day far over is stuffed" 3050 met "stuffed"
    , { name = "no calorie goal is idle"
      , date = today
      , calories = 500
      , protein = met
      , targets = { targets | calorieTarget = 0 }
      , pose = "idle"
      }
    , { name = "no protein goal has him mid-meal"
      , date = today
      , calories = 1500
      , protein = met
      , targets = { targets | proteinTargetG = 0 }
      , pose = "eating"
      }
    ]


moodCase : MoodCase -> Test
moodCase case_ =
    test case_.name <|
        \_ ->
            html env
                (loadedModel case_.date
                    today
                    [ logOn case_.date case_.calories case_.protein 0 0 ]
                    case_.targets
                )
                |> Query.find [ byTestId "ringo" ]
                |> Query.has
                    [ Selector.attribute (Attr.attribute "data-ringo-pose" case_.pose) ]


showingModel : Day.Model
showingModel =
    loadedModel today today [ log 1000 100 230 67 ] targets
        |> apply (Day.LogsLoaded today (Ok [ log 1200 150 230 67 ]))


loadedModel : LocalDate -> LocalDate -> List FoodLog -> GoalTargets -> Day.Model
loadedModel date todayDate logs goalTargets =
    Day.init { date = date, calendarMonth = Nothing, today = todayDate }
        |> Tuple.first
        |> apply (Day.LogsLoaded date (Ok logs))
        |> apply (Day.GoalLoaded date (Ok (goal date goalTargets)))
        |> apply (Day.PrefsReceived (Ok { enabledMealSlots = MealSlot.all }))


apply : Day.Msg -> Day.Model -> Day.Model
apply msg model =
    Day.update msg model |> (\( next, _, _ ) -> next)


outOf : Day.Model -> Day.Msg -> Day.OutMsg
outOf model msg =
    Day.update msg model |> (\( _, _, outMsg ) -> outMsg)


html : Env -> Day.Model -> Query.Single Day.Msg
html viewEnv pageModel =
    Day.contentView viewEnv pageModel |> Element.layout [] |> Query.fromHtml


byTestId : String -> Selector
byTestId value =
    Selector.attribute (Attr.attribute "data-testid" value)


goal : LocalDate -> GoalTargets -> GoalSnapshot
goal date goalTargets =
    { requestedDate = date
    , effectiveFrom = Nothing
    , source = Default
    , targets = goalTargets
    }


log : Float -> Float -> Float -> Float -> FoodLog
log =
    logOn today


logOn : LocalDate -> Float -> Float -> Float -> Float -> FoodLog
logOn date kcal protein carbs fat =
    { id = "log-1"
    , logDate = date
    , deviceTimezone = Nothing
    , mealSlot = Just Lunch
    , item = FoodLog.ProductLogItem { id = "food-1", name = "Chicken", brand = Nothing }
    , quantity = { amount = "150", unit = "g" }
    , nutrients =
        [ nutrient "ENERGY_KCAL" (String.fromFloat kcal) "kcal"
        , nutrient "PROTEIN_G" (String.fromFloat protein) "g"
        , nutrient "CARBS_G" (String.fromFloat carbs) "g"
        , nutrient "FAT_G" (String.fromFloat fat) "g"
        ]
    , notes = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }


nutrient : String -> String -> String -> NutrientAmount
nutrient code amount unit =
    { code = code, amount = amount, unit = unit }


legendModel : Day.Model
legendModel =
    loadedModel today
        today
        [ log 1200 108 142 22 ]
        { targets
            | proteinTargetG = 120
            , carbsTargetG = 230
            , fatTargetG = 67
        }


targets : GoalTargets
targets =
    { calorieTarget = 2000
    , proteinTargetG = 150
    , carbsTargetG = 230
    , fatTargetG = 67
    }


today : LocalDate
today =
    Fixtures.date "2026-08-30"


past : LocalDate
past =
    Fixtures.date "2026-07-20"


env : Env
env =
    { theme = Theme.light
    , device = { class = Element.Desktop, orientation = Element.Landscape }
    , viewport = RegularViewport
    , language = EN_US
    }


narrowEnv : Env
narrowEnv =
    { env | viewport = NarrowViewport }


tabletEnv : Env
tabletEnv =
    { env | device = { class = Element.Tablet, orientation = Element.Landscape } }


phoneEnv : Env
phoneEnv =
    { env | device = { class = Element.Phone, orientation = Element.Portrait } }


narrowPhoneEnv : Env
narrowPhoneEnv =
    { phoneEnv | viewport = NarrowViewport }

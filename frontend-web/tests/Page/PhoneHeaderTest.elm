module Page.PhoneHeaderTest exposing (tests)

{-| Heading ownership across the chrome and the page.

On Phone the top bar carries the page name as the single h1, so a page header
must not repeat it as a second h1 (or a second visible title). Above 600px the
bar carries no title and the page header owns the h1. These tests compose the
real chrome bar with the real page view, which the page-only header tests
cannot catch.

-}

import Data.Auth as Auth exposing (Session(..))
import Data.Goals as Goals
import Data.MealSlot as MealSlot
import Data.Route exposing (Route(..))
import Element exposing (Device, Element)
import Expect
import Html.Attributes
import I18n
import Page
import Page.Diary.Day as Day
import Support.Fixtures as Fixtures
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme
import View.Chrome as Chrome


tests : Test
tests =
    describe "page headings"
        [ describe "Phone"
            [ test "Search has exactly one h1 (the top bar)" <|
                \_ -> expectH1Count phoneEnv (FoodSearch Nothing Nothing) 1
            , test "Library has exactly one h1 (the top bar)" <|
                \_ -> expectH1Count phoneEnv Library 1
            , test "Settings has exactly one h1 (the top bar)" <|
                \_ -> expectH1Count phoneEnv Settings 1
            , test "API keys keeps one h1 and still shows its back control" <|
                \_ ->
                    let
                        html : Query.Single ()
                        html =
                            render phoneEnv SettingsApiKeys
                    in
                    Expect.all
                        [ \_ ->
                            html
                                |> Query.findAll [ Selector.tag "h1" ]
                                |> Query.count (Expect.equal 1)
                        , \_ -> html |> hasBackControl
                        ]
                        ()
            , test "a food detail keeps one h1 and its back link" <|
                \_ ->
                    let
                        html : Query.Single ()
                        html =
                            render phoneEnv (FoodShow "food-1" Nothing Nothing Nothing)
                    in
                    Expect.all
                        [ \_ ->
                            html
                                |> Query.findAll [ Selector.tag "h1" ]
                                |> Query.count (Expect.equal 1)
                        , \_ -> html |> hasBackControl
                        ]
                        ()
            , test "a meal detail demotes its name below the top bar h1" <|
                \_ -> expectH1Count phoneEnv (MealShow "meal-1") 1
            , test "the loaded diary header is one h1 (the top bar)" <|
                \_ ->
                    expectElementH1Count phoneEnv
                        (DiaryDay Nothing Nothing)
                        (diaryPage phoneEnv loadedDiaryModel)
                        1
            , test "the loading diary shell is one h1 (the top bar)" <|
                \_ ->
                    expectElementH1Count phoneEnv
                        (DiaryDay Nothing Nothing)
                        (diaryPage phoneEnv loadingDiaryModel)
                        1
            ]
        , describe "desktop"
            [ test "Library renders its own h1 and the bar renders none" <|
                \_ -> expectH1Count desktopEnv Library 1
            , test "Search renders its own h1" <|
                \_ -> expectH1Count desktopEnv (FoodSearch Nothing Nothing) 1
            , test "Settings renders its own h1" <|
                \_ -> expectH1Count desktopEnv Settings 1
            , test "the diary header keeps its own h1" <|
                \_ ->
                    expectElementH1Count desktopEnv
                        (DiaryDay Nothing Nothing)
                        (diaryPage desktopEnv loadedDiaryModel)
                        1
            ]
        ]


expectH1Count : Env -> Route -> Int -> Expect.Expectation
expectH1Count env route expected =
    render env route
        |> expectRenderedH1Count expected


expectElementH1Count : Env -> Route -> Element () -> Int -> Expect.Expectation
expectElementH1Count env route page expected =
    renderElement env route page
        |> expectRenderedH1Count expected


expectRenderedH1Count : Int -> Query.Single () -> Expect.Expectation
expectRenderedH1Count expected html =
    html
        |> Query.findAll [ Selector.tag "h1" ]
        |> Query.count (Expect.equal expected)


hasBackControl : Query.Single msg -> Expect.Expectation
hasBackControl html =
    html
        |> Query.has
            [ Selector.attribute
                (Html.Attributes.attribute "aria-label" (I18n.en TidNavBack))
            ]


render : Env -> Route -> Query.Single ()
render env route =
    renderElement env
        route
        (Page.view env
            Auth.Loading
            route
            (Page.init
                { route = route
                , today = Just Fixtures.today
                , sessionExpired = False
                }
                |> Fixtures.tupleFirst
            )
            |> Element.map (always ())
        )


renderElement : Env -> Route -> Element () -> Query.Single ()
renderElement env route page =
    Element.column [ Element.width Element.fill ]
        [ Chrome.topBarView env
            user
            route
            False
            { open = False
            , onToggle = ()
            , onSelect = always ()
            , onClose = ()
            }
            ()
            (always ())
            (always ())
            { profileLabel = "User"
            , profileMenu = Nothing
            , onClose = ()
            }
            |> Element.map (always ())
        , page
        ]
        |> Element.layout []
        |> Query.fromHtml


diaryPage : Env -> Day.Model -> Element ()
diaryPage env model =
    Day.contentView env model |> Element.map (always ())


loadingDiaryModel : Day.Model
loadingDiaryModel =
    Day.init { date = Fixtures.today, calendarMonth = Just "2026-08", today = Fixtures.today }
        |> Tuple.first


loadedDiaryModel : Day.Model
loadedDiaryModel =
    loadingDiaryModel
        |> applyDay (Day.LogsLoaded Fixtures.today (Ok []))
        |> applyDay (Day.GoalLoaded Fixtures.today (Ok diaryGoal))
        |> applyDay
            (Day.PrefsReceived (Ok { enabledMealSlots = MealSlot.all }))


applyDay : Day.Msg -> Day.Model -> Day.Model
applyDay msg model =
    Day.update msg model
        |> (\( next, _, _ ) -> next)


diaryGoal : Goals.GoalSnapshot
diaryGoal =
    { requestedDate = Fixtures.today
    , effectiveFrom = Nothing
    , source = Goals.Default
    , targets =
        { calorieTarget = 2000
        , proteinTargetG = 150
        , carbsTargetG = 240
        , fatTargetG = 60
        }
    }


user : Session
user =
    Authenticated { id = "1", username = "user", role = Auth.User }


phoneEnv : Env
phoneEnv =
    envFor { class = Element.Phone, orientation = Element.Portrait }


desktopEnv : Env
desktopEnv =
    envFor { class = Element.Tablet, orientation = Element.Landscape }


envFor : Device -> Env
envFor device =
    { theme = Theme.forMode Theme.Light
    , device = device
    , viewport = RegularViewport
    , language = EN_US
    }

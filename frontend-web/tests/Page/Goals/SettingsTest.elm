module Page.Goals.SettingsTest exposing (tests)

{-| Goal Settings Save reflects the core's `can_save` state: clean, invalid and
overspent goals cannot be saved, while a valid edit can.
-}

import Action exposing (Action)
import Core.GoalsEvent exposing (GoalsEvent)
import Core.GoalsView exposing (GoalsView)
import Core.Status as Status
import Element
import Expect
import Html.Attributes as Attr
import Page.Goals.Settings as Settings
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Translations.Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme


tests : Test
tests =
    describe "Page.Goals.Settings"
        [ test "Save is disabled for clean goals" <|
            \_ ->
                saveButton baseGoals
                    |> expectDisabled
        , test "Save is disabled for invalid or zero input" <|
            \_ ->
                saveButton
                    { baseGoals
                        | calories = "0"
                        , protein = ""
                        , fat = ""
                        , carbs = "0"
                        , macroPercents = { protein = 0, carbs = 0, fat = 0 }
                        , error = Just "Calories must be greater than 0."
                    }
                    |> expectDisabled
        , test "Save is enabled for a valid edited goal" <|
            \_ ->
                saveButton { baseGoals | calories = "2230", canSave = True }
                    |> Query.has [ Selector.attribute (Attr.attribute "role" "button") ]
        , test "Save is disabled for overspent goals" <|
            \_ ->
                saveButton
                    { baseGoals
                        | protein = "400"
                        , carbs = "0"
                        , macroPercents = { protein = 73, carbs = 0, fat = 27 }
                        , canSave = False
                        , overspent = True
                        , error =
                            Just
                                ("Protein and fat already use 2560 kcal. "
                                    ++ "Lower one of them or raise calories."
                                )
                    }
                    |> expectDisabled
        , test "Back returns to the core's diary context" <|
            \_ ->
                let
                    backPath : String
                    backPath =
                        "/home?date=2026-03-09&calendar_month=2026-03"
                in
                Settings.view env { baseGoals | backPath = backPath }
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.find [ Selector.attribute (Attr.attribute "data-testid" "page-back") ]
                    |> Query.has [ Selector.attribute (Attr.attribute "href" backPath) ]
        ]


baseGoals : GoalsView
baseGoals =
    { status = Status.Ready
    , message = "Using backend defaults for this date."
    , calories = "2000"
    , protein = "100"
    , fat = "60"
    , carbs = "265"
    , shares = []
    , macroShares = []
    , macroPercents = { protein = 20, carbs = 53, fat = 27 }
    , canSave = False
    , overspent = False
    , backPath = "/home"
    , error = Nothing
    , busy = False
    }


saveButton : GoalsView -> Query.Single (Action GoalsEvent)
saveButton goals =
    Settings.view env goals
        |> Element.layout []
        |> Query.fromHtml
        |> Query.find [ Selector.attribute (Attr.attribute "data-testid" "action-primary") ]


expectDisabled : Query.Single (Action GoalsEvent) -> Expect.Expectation
expectDisabled =
    Query.hasNot [ Selector.attribute (Attr.attribute "role" "button") ]


env : Env
env =
    { theme = Theme.forMode Theme.Light
    , device = { class = Element.Phone, orientation = Element.Portrait }
    , viewport = RegularViewport
    , language = EN_US
    }

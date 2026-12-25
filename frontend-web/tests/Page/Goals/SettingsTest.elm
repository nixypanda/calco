module Page.Goals.SettingsTest exposing (tests)

import Api.Client as Client
import Data.Goals exposing (GoalSnapshot, GoalSource(..), GoalTargets)
import Data.LocalCtx exposing (LocalCtx)
import Element
import Expect
import I18n
import Lib.Date as LocalDate exposing (LocalDate)
import Page.Goals.Settings as S
import Support.ErrorState as ErrorState
import Support.Fixtures as Fixtures
import Support.Story as Story
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Translations.Ids exposing (TranslationId(..))
import Ui.Stepper as Stepper


tests : Test
tests =
    describe "Page.Goals.Settings"
        [ test "a user edits and saves goal targets" <|
            \_ ->
                loaded
                    |> step (S.FieldChanged S.Calories "2150")
                    |> step (S.FieldChanged S.Protein "170")
                    |> step (S.FieldChanged S.Fat "70")
                    |> step S.SaveClicked
                    |> step (S.LocalCtxReceived context)
                    |> step (S.SaveCompleted (Ok savedSnapshot))
                    |> finish
                        (\( model, outMsg ) ->
                            { fields = fieldsOf model
                            , status = statusOf model
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { fields = [ "2150", "170", "210", "70" ]
                                    , status = Just savedStatus
                                    , finalOut = S.NoOp
                                    }
                        )
        , test "every edit refills carbs so the goal adds up" <|
            \_ ->
                loaded
                    |> step (S.FieldChanged S.Calories "2000")
                    |> step (S.FieldChanged S.Fat "66.66666")
                    |> step (S.FieldStepped S.Protein Stepper.Up)
                    |> step (S.FieldStepped S.Fat Stepper.Down)
                    |> step S.SaveClicked
                    |> step (S.LocalCtxReceived context)
                    |> finish
                        (\( model, outMsg ) ->
                            ( fieldsOf model, savedTargets outMsg )
                                |> Expect.equal
                                    ( [ "2000", "165", "187.25015", "65.6666" ]
                                    , Just
                                        { calorieTarget = 2000
                                        , proteinTargetG = 165
                                        , carbsTargetG = 187.25015
                                        , fatTargetG = 65.6666
                                        }
                                    )
                        )
        , test "protein and fat above the calories explain themselves and block Save" <|
            \_ ->
                loaded
                    |> step (S.FieldChanged S.Calories "1000")
                    |> step S.SaveClicked
                    |> finish
                        (\( model, outMsg ) ->
                            Expect.all
                                [ \_ -> outMsg |> Expect.equal S.NoOp
                                , \_ -> viewShows (overspentMessage "1270") model
                                ]
                                ()
                        )
        , test "a cleared or absurd field blocks Save, and stepping recovers" <|
            \_ ->
                let
                    blocksSave : String -> () -> Expect.Expectation
                    blocksSave value _ =
                        loaded
                            |> step (S.FieldChanged S.Calories value)
                            |> step S.SaveClicked
                            |> finish
                                (\( model, outMsg ) ->
                                    Expect.all
                                        [ \_ -> outMsg |> Expect.equal S.NoOp
                                        , \_ ->
                                            viewShows
                                                (I18n.en TidGoalSettingsErrorInvalidNumbers)
                                                model
                                        ]
                                        ()
                                )
                in
                Expect.all
                    [ blocksSave ""
                    , blocksSave "99999999999"
                    , \_ ->
                        loaded
                            |> step (S.FieldChanged S.Calories "")
                            |> step S.SaveClicked
                            |> step (S.FieldStepped S.Calories Stepper.Down)
                            |> finish
                                (\( model, _ ) ->
                                    fieldsOf model |> List.head |> Expect.equal (Just "50")
                                )
                    ]
                    ()
        , test "6dp targets round-trip through the form on an untouched save" <|
            \_ ->
                preciseLoaded
                    |> step S.SaveClicked
                    |> step (S.LocalCtxReceived context)
                    |> finish
                        (\( model, outMsg ) ->
                            Expect.all
                                [ \_ ->
                                    fieldsOf model
                                        |> Expect.equal
                                            [ "40.493824", "10.123456", "0", "0" ]
                                , \_ ->
                                    case outMsg of
                                        S.RequestSaveGoal request ->
                                            request.targets
                                                |> Expect.equal
                                                    { calorieTarget = 40.493824
                                                    , proteinTargetG = 10.123456
                                                    , carbsTargetG = 0
                                                    , fatTargetG = 0
                                                    }

                                        _ ->
                                            Expect.fail "expected a save request"
                                ]
                                ()
                        )
        , test "6dp targets with all macros nonzero round-trip on an untouched save" <|
            \_ ->
                allMacrosLoaded
                    |> step S.SaveClicked
                    |> step (S.LocalCtxReceived context)
                    |> finish
                        (\( model, outMsg ) ->
                            Expect.all
                                [ \_ ->
                                    fieldsOf model
                                        |> Expect.equal
                                            [ "133.111107"
                                            , "10.123456"
                                            , "20.654321"
                                            , "1.111111"
                                            ]
                                , \_ ->
                                    case outMsg of
                                        S.RequestSaveGoal request ->
                                            request.targets
                                                |> Expect.equal
                                                    { calorieTarget = 133.111107
                                                    , proteinTargetG = 10.123456
                                                    , carbsTargetG = 20.654321
                                                    , fatTargetG = 1.111111
                                                    }

                                        _ ->
                                            Expect.fail "expected a save request"
                                ]
                                ()
                        )
        , test "a failed save keeps edits, retries, and a 401 expires the session" <|
            \_ ->
                loaded
                    |> step (S.FieldChanged S.Calories "2150")
                    |> step (S.FieldChanged S.Protein "170")
                    |> step (S.FieldChanged S.Fat "70")
                    |> step S.SaveClicked
                    |> step (S.LocalCtxReceived context)
                    |> step (S.SaveCompleted (Err Client.NetworkError))
                    |> step S.SaveClicked
                    |> step (S.LocalCtxReceived context)
                    |> step (S.SaveCompleted (Err Fixtures.unauthorized))
                    |> finish
                        (\( model, outMsg ) ->
                            { fields = fieldsOf model
                            , finalOut = outMsg
                            }
                                |> Expect.equal
                                    { fields = [ "2150", "170", "210", "70" ]
                                    , finalOut = S.SessionExpired
                                    }
                        )
        , test "a failed load shows the unreachable Ringo" <|
            \_ ->
                failedModel Client.NetworkError
                    |> S.view ErrorState.viewEnv
                    |> ErrorState.expectErrorRing
                        { pose = "unreachable"
                        , title = "Can't reach your server"
                        , retry = S.RetryClicked
                        }
        , test "a missing goal shows the not-found Ringo" <|
            \_ ->
                failedModel (Client.BadStatus 404 "not_found" "No goal for that day")
                    |> S.view ErrorState.viewEnv
                    |> ErrorState.expectErrorRing
                        { pose = "not-found"
                        , title = "Page not found"
                        , retry = S.RetryClicked
                        }
        , test "Retry after a failed load requests the goal again" <|
            \_ ->
                let
                    ( _, _, outMsg ) =
                        S.update S.RetryClicked (failedModel Client.NetworkError)
                in
                outMsg |> Expect.equal S.RequestGoal
        ]



-- STORY PIPELINE


type alias Journey =
    Story.Journey S.Model S.OutMsg


step : S.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd S.update)


finish :
    (( S.Model, S.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


loaded : Journey
loaded =
    Story.start ( S.init |> Tuple.first, S.NoOp ) |> step (S.GoalLoaded (Ok defaultSnapshot))


failedModel : Client.ApiError -> S.Model
failedModel error =
    S.init
        |> Tuple.first
        |> (\model ->
                S.update (S.GoalLoaded (Err error)) model
                    |> (\( next, _, _ ) -> next)
           )


preciseLoaded : Journey
preciseLoaded =
    Story.start ( S.init |> Tuple.first, S.NoOp )
        |> step (S.GoalLoaded (Ok preciseSnapshot))


preciseSnapshot : GoalSnapshot
preciseSnapshot =
    snapshot Default Nothing 40.493824 10.123456 0 0


allMacrosLoaded : Journey
allMacrosLoaded =
    Story.start ( S.init |> Tuple.first, S.NoOp )
        |> step (S.GoalLoaded (Ok allMacrosSnapshot))


allMacrosSnapshot : GoalSnapshot
allMacrosSnapshot =
    snapshot Saved (Just today) 133.111107 10.123456 20.654321 1.111111


fieldsOf : S.Model -> List String
fieldsOf model =
    case model of
        S.Ready ready ->
            [ ready.form.calorieTarget
            , ready.form.proteinTargetG
            , ready.form.carbsTargetG
            , ready.form.fatTargetG
            ]

        _ ->
            []


overspentMessage : String -> String
overspentMessage used =
    I18n.en (TidGoalSettingsErrorMacrosExceedCalories used)


viewShows : String -> S.Model -> Expect.Expectation
viewShows text model =
    S.view ErrorState.viewEnv model
        |> Element.layout []
        |> Query.fromHtml
        |> Query.has [ Selector.text text ]


savedTargets : S.OutMsg -> Maybe GoalTargets
savedTargets outMsg =
    case outMsg of
        S.RequestSaveGoal request ->
            Just request.targets

        _ ->
            Nothing


statusOf : S.Model -> Maybe String
statusOf model =
    case model of
        S.Ready _ ->
            Just savedStatus

        _ ->
            Nothing


defaultSnapshot : GoalSnapshot
defaultSnapshot =
    snapshot Default Nothing 2290 160 255 70


savedSnapshot : GoalSnapshot
savedSnapshot =
    snapshot Saved (Just today) 2150 170 210 70


today : LocalDate
today =
    Fixtures.date "2026-06-16"


context : LocalCtx
context =
    { date = today, timezone = "Asia/Kolkata" }


snapshot : GoalSource -> Maybe LocalDate -> Float -> Float -> Float -> Float -> GoalSnapshot
snapshot source effective calories protein carbs fat =
    { requestedDate = today
    , effectiveFrom = effective
    , source = source
    , targets =
        { calorieTarget = calories
        , proteinTargetG = protein
        , carbsTargetG = carbs
        , fatTargetG = fat
        }
    }


savedStatus : String
savedStatus =
    I18n.en (TidGoalSettingsStatusSavedFrom (LocalDate.display I18n.defaultLanguage today))

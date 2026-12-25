module Page.Goals.Settings exposing
    ( Field(..)
    , Form
    , FormState(..)
    , Model(..)
    , Msg(..)
    , OutMsg(..)
    , ReadyModel
    , SaveState(..)
    , init
    , isBusy
    , skeletonView
    , update
    , view
    )

import Api.Client as Client
import Api.Goals exposing (SaveGoalRequest)
import Data.Goals as Goals exposing (GoalSnapshot, GoalSource(..), GoalStatus, GoalTargets)
import Data.LocalCtx exposing (LocalCtx)
import Data.Route as Route
import Element exposing (Element)
import Element.Font as Font
import I18n
import Lib.Date as LocalDate
import Lib.Number as Number
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env as Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Stepper as Stepper exposing (Direction)
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.ApiProblem as ApiProblem
import View.Nutrients as Nutrients



-- MODEL


type Model
    = Loading
    | Ready ReadyModel
    | Failed Client.ApiError


type alias ReadyModel =
    { status : GoalStatus, form : Form, formState : FormState, save : SaveState }


type alias Form =
    { calorieTarget : String, proteinTargetG : String, carbsTargetG : String, fatTargetG : String }


type FormState
    = Pristine
    | Edited


type SaveState
    = Idle
    | ValidationFailed String
    | AwaitingLocalCtx GoalTargets
    | Saving
    | SaveFailed Client.ApiError


type OutMsg
    = NoOp
    | RequestGoal
    | RequestLocalCtx
    | RequestSaveGoal SaveGoalRequest
    | SessionExpired


init : ( Model, OutMsg )
init =
    ( Loading, RequestGoal )


{-| Only the initial fetch is busy; `Failed` is a settled error state.
-}
isBusy : Model -> Bool
isBusy model =
    case model of
        Loading ->
            True

        _ ->
            False



-- UPDATE


{-| The targets a user sets. Carbs are not one of them: they take the calories
that protein and fat leave.
-}
type Field
    = Calories
    | Protein
    | Fat


type Msg
    = GoalLoaded (Result Client.ApiError GoalSnapshot)
    | FieldChanged Field String
    | FieldStepped Field Direction
    | SaveClicked
    | LocalCtxReceived LocalCtx
    | SaveCompleted (Result Client.ApiError GoalSnapshot)
    | RetryClicked


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        GoalLoaded (Ok snapshot) ->
            case model of
                Ready ready ->
                    ( Ready (refreshedWith snapshot ready), Cmd.none, NoOp )

                _ ->
                    ( Ready (readyModelFor snapshot), Cmd.none, NoOp )

        GoalLoaded (Err error) ->
            case model of
                Ready _ ->
                    Client.failure
                        { noOp = NoOp
                        , sessionExpired = SessionExpired
                        , applyError = \_ unchanged -> unchanged
                        }
                        error
                        model

                Failed _ ->
                    ( model, Cmd.none, NoOp )

                Loading ->
                    Client.failure
                        { noOp = NoOp
                        , sessionExpired = SessionExpired
                        , applyError = \_ _ -> Failed error
                        }
                        error
                        model

        FieldChanged field value ->
            updateForm (setField field value) model

        FieldStepped field direction ->
            updateForm (stepField field direction) model

        SaveClicked ->
            case model of
                Ready ready ->
                    case validate ready.form of
                        Ok targets ->
                            ( Ready
                                { ready
                                    | save = AwaitingLocalCtx targets
                                    , formState = Pristine
                                }
                            , Cmd.none
                            , RequestLocalCtx
                            )

                        Err message ->
                            ( Ready { ready | save = ValidationFailed message }, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        LocalCtxReceived context ->
            case model of
                Ready ready ->
                    case ready.save of
                        AwaitingLocalCtx targets ->
                            ( Ready { ready | save = Saving }
                            , Cmd.none
                            , RequestSaveGoal
                                { localDate = context.date
                                , deviceTimezone = context.timezone
                                , targets = targets
                                }
                            )

                        _ ->
                            ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        SaveCompleted result ->
            case model of
                Ready ready ->
                    case ( ready.save, result ) of
                        ( Saving, Ok snapshot ) ->
                            ( Ready (refreshedWith snapshot { ready | save = Idle })
                            , Cmd.none
                            , NoOp
                            )

                        ( Saving, Err error ) ->
                            Client.failure
                                { noOp = NoOp
                                , sessionExpired = SessionExpired
                                , applyError =
                                    \_ _ ->
                                        Ready { ready | save = SaveFailed error }
                                }
                                error
                                model

                        _ ->
                            ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        RetryClicked ->
            ( Loading, Cmd.none, RequestGoal )


updateForm : (Form -> Form) -> Model -> ( Model, Cmd Msg, OutMsg )
updateForm transform model =
    case model of
        Ready ready ->
            ( Ready
                { ready
                    | form = fillCarbs (transform ready.form)
                    , formState = Edited
                    , save = editingSave ready.save
                }
            , Cmd.none
            , NoOp
            )

        _ ->
            ( model, Cmd.none, NoOp )


fieldValue : Field -> Form -> String
fieldValue field form =
    case field of
        Calories ->
            form.calorieTarget

        Protein ->
            form.proteinTargetG

        Fat ->
            form.fatTargetG


setField : Field -> String -> Form -> Form
setField field value form =
    case field of
        Calories ->
            { form | calorieTarget = value }

        Protein ->
            { form | proteinTargetG = value }

        Fat ->
            { form | fatTargetG = value }


stepField : Field -> Direction -> Form -> Form
stepField field direction form =
    let
        ( step, minimum ) =
            case field of
                Calories ->
                    ( 50, 50 )

                Protein ->
                    ( 5, 0 )

                Fat ->
                    ( 1, 0 )

        current : Float
        current =
            fieldValue field form |> String.toFloat |> Maybe.withDefault 0

        next : Float
        next =
            case direction of
                Stepper.Up ->
                    current + step

                Stepper.Down ->
                    current - step
    in
    setField field (Number.toFixedTrimmed 4 (clamp minimum maximumTyped next)) form


{-| Carbs are never typed: every edit recomputes them so the goal adds up.
-}
fillCarbs : Form -> Form
fillCarbs form =
    let
        limited : Form
        limited =
            { form
                | calorieTarget = limitFraction form.calorieTarget
                , proteinTargetG = limitFraction form.proteinTargetG
                , fatTargetG = limitFraction form.fatTargetG
            }
    in
    { limited
        | carbsTargetG =
            Maybe.map3 (\calories protein fat -> (calories - protein * 4 - fat * 9) / 4)
                (formattable limited.calorieTarget)
                (formattable limited.proteinTargetG)
                (formattable limited.fatTargetG)
                |> Maybe.map (Number.toFixedTrimmed 6)
                |> Maybe.withDefault ""
    }


maximumTyped : Float
maximumTyped =
    100000000


{-| `Number.toFixed` wraps above 32 bits, which would turn a huge goal into a
wrong one instead of an invalid one.
-}
formattable : String -> Maybe Float
formattable raw =
    case String.toFloat raw of
        Just value ->
            if abs value <= maximumTyped then
                Just value

            else
                Nothing

        Nothing ->
            Nothing


{-| Dividing by 4 adds two decimals, so four typed decimals is the most that
keeps the derived carbs within the server's six.
-}
limitFraction : String -> String
limitFraction raw =
    case String.split "." raw of
        [ whole, fraction ] ->
            whole ++ "." ++ String.left 4 fraction

        _ ->
            raw


{-| The calories protein and fat use when that is already more than the goal.
-}
overspentCalories : Form -> Maybe Float
overspentCalories form =
    case ( String.toFloat form.carbsTargetG, String.toFloat form.calorieTarget ) of
        ( Just carbs, Just calories ) ->
            if carbs < 0 && calories > 0 then
                Just (calories - carbs * 4)

            else
                Nothing

        _ ->
            Nothing


refreshedWith : GoalSnapshot -> ReadyModel -> ReadyModel
refreshedWith snapshot ready =
    case ready.formState of
        Pristine ->
            { ready | status = Goals.statusOf snapshot, form = formFor snapshot.targets }

        Edited ->
            { ready | status = Goals.statusOf snapshot }


editingSave : SaveState -> SaveState
editingSave save =
    case save of
        ValidationFailed _ ->
            Idle

        SaveFailed _ ->
            Idle

        _ ->
            save


validate : Form -> Result String GoalTargets
validate form =
    let
        maybeTargets : Maybe GoalTargets
        maybeTargets =
            Maybe.map4 GoalTargets
                (String.toFloat form.calorieTarget)
                (String.toFloat form.proteinTargetG)
                (String.toFloat form.carbsTargetG)
                (String.toFloat form.fatTargetG)
    in
    case maybeTargets of
        Just targets ->
            if targets.calorieTarget <= 0 then
                Err (I18n.en TidGoalSettingsErrorCaloriesPositive)

            else if
                targets.proteinTargetG
                    < 0
                    || targets.carbsTargetG
                    < 0
                    || targets.fatTargetG
                    < 0
            then
                Err (I18n.en TidGoalSettingsErrorMacrosNonNegative)

            else if
                abs
                    (targets.calorieTarget
                        - ((targets.proteinTargetG * 4)
                            + (targets.carbsTargetG * 4)
                            + (targets.fatTargetG * 9)
                          )
                    )
                    > 0.0001
            then
                Err (I18n.en TidGoalSettingsErrorCaloriesMacros)

            else
                Ok targets

        _ ->
            Err (I18n.en TidGoalSettingsErrorInvalidNumbers)


readyModelFor : GoalSnapshot -> ReadyModel
readyModelFor snapshot =
    { status = Goals.statusOf snapshot
    , form = formFor snapshot.targets
    , formState = Pristine
    , save = Idle
    }


formFor : GoalTargets -> Form
formFor targets =
    { calorieTarget = String.fromFloat targets.calorieTarget
    , proteinTargetG = String.fromFloat targets.proteinTargetG
    , carbsTargetG = String.fromFloat targets.carbsTargetG
    , fatTargetG = String.fromFloat targets.fatTargetG
    }



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    UiPage.pageContainer
        (case model of
            Loading ->
                [ header env
                , Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env ]
                ]

            Failed error ->
                [ header env
                , Feedback.errorRetry env.theme
                    env.language
                    env.device
                    { message = Client.displayError env.language error
                    , pose = ApiProblem.pose error
                    , title = ApiProblem.title env.language error
                    , onRetry = RetryClicked
                    }
                ]

            Ready ready ->
                [ header env
                , case ready.save of
                    SaveFailed error ->
                        Feedback.errorBanner env.theme (Client.displayError env.language error)

                    Idle ->
                        Element.none

                    ValidationFailed _ ->
                        Element.none

                    AwaitingLocalCtx _ ->
                        Element.none

                    Saving ->
                        Element.none
                , caloriesCard env ready.form
                , macrosCard env ready.form
                , case formMessage env.language ready of
                    Just message ->
                        Feedback.errorBanner env.theme message

                    Nothing ->
                        Element.none
                , Button.textButtonWithAttributes env.device
                    env.theme
                    [ UiCommon.testId "action-primary" ]
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidGoalSettingsSave
                    , onPress = SaveClicked
                    , submitState =
                        Just
                            (if overspentCalories ready.form /= Nothing then
                                Button.Disabled

                             else
                                Button.submittingOrIdle (isSaving ready.save)
                            )
                    , submittingLabel = Just (I18n.t env.language TidCommonSaving)
                    , trailing = Nothing
                    }
                , Typography.mutedParagraph env.theme
                    (statusMessage env.language ready.status
                        ++ " "
                        ++ I18n.t env.language TidGoalSettingsChangesFromToday
                    )
                ]
        )


formMessage : Language -> ReadyModel -> Maybe String
formMessage language ready =
    case ( overspentCalories ready.form, ready.save ) of
        ( Just used, _ ) ->
            Just
                (I18n.t language
                    (TidGoalSettingsErrorMacrosExceedCalories (Number.toFixedTrimmed 0 used))
                )

        ( Nothing, ValidationFailed message ) ->
            Just message

        _ ->
            Nothing


caloriesCard : Env -> Form -> Element Msg
caloriesCard env form =
    Surface.section env.theme
        { header = Nothing
        , body =
            [ Element.column
                [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Element.el [ Element.centerX ]
                    (Typography.mutedCaption env.theme
                        (I18n.t env.language TidGoalSettingsCaloriesPerDay)
                    )
                , fieldStepper env Stepper.Hero form Calories
                , Element.el [ Element.centerX ]
                    (Typography.mutedCaption env.theme
                        (I18n.t env.language TidGoalSettingsCaloriesHint)
                    )
                ]
            ]
        , footer = Nothing
        }


macrosCard : Env -> Form -> Element Msg
macrosCard env form =
    let
        grams : String -> Float
        grams =
            String.toFloat >> Maybe.withDefault 0

        percents : { proteinPct : Int, carbsPct : Int, fatPct : Int }
        percents =
            Nutrients.macroPercents
                { protein = grams form.proteinTargetG
                , carbs = grams form.carbsTargetG
                , fat = grams form.fatTargetG
                }

        ofCalories : Int -> String
        ofCalories percent =
            I18n.t env.language (TidGoalSettingsShare (String.fromInt percent))
    in
    Surface.section env.theme
        { header = Nothing
        , body =
            [ Nutrients.macroBar env.theme percents
            , macroRow env
                { color = env.theme.protein
                , name = I18n.t env.language TidNutrientProtein
                , share = ofCalories percents.proteinPct
                , value = fieldStepper env Stepper.Compact form Protein
                }
            , macroRow env
                { color = env.theme.carbs
                , name = I18n.t env.language TidNutrientCarbs
                , share =
                    I18n.t env.language
                        (TidGoalSettingsShareFillsRest (String.fromInt percents.carbsPct))
                , value = carbsValue form
                }
            , macroRow env
                { color = env.theme.fat
                , name = I18n.t env.language TidNutrientFat
                , share = ofCalories percents.fatPct
                , value = fieldStepper env Stepper.Compact form Fat
                }
            ]
        , footer = Nothing
        }


macroRow :
    Env
    -> { color : Element.Color, name : String, share : String, value : Element msg }
    -> Element msg
macroRow env config =
    let
        name : Element msg
        name =
            Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Nutrients.legendDot config.color
                , Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                    [ Element.paragraph [ Typography.body, Font.semiBold ]
                        [ Element.text config.name ]
                    , Typography.mutedCaptionParagraph env.theme config.share
                    ]
                ]
    in
    case env.viewport of
        Env.NarrowViewport ->
            Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ name, Element.el [ Element.alignRight ] config.value ]

        Env.RegularViewport ->
            Element.row
                [ Element.width Element.fill
                , Element.height (Element.fill |> Element.minimum DesignTokens.minimumTargetSize)
                , Element.spacing DesignTokens.space8
                ]
                [ name, config.value ]


{-| Centred under the numbers of the steppers above and below it.
-}
carbsValue : Form -> Element msg
carbsValue form =
    Element.el
        [ Element.width (Element.px Stepper.compactWidth)
        , UiCommon.testId "goal-carbs"
        ]
        (Element.el
            (Element.centerX :: Font.semiBold :: Typography.numeral Typography.sizeCardTitle)
            (Element.text
                (case String.toFloat form.carbsTargetG of
                    Just carbs ->
                        Number.toFixedTrimmed 0 (max 0 carbs) ++ " g"

                    Nothing ->
                        "–"
                )
            )
        )


fieldStepper : Env -> Stepper.Size -> Form -> Field -> Element Msg
fieldStepper env size form field =
    let
        ( label, name ) =
            case field of
                Calories ->
                    ( TidGoalSettingsCalories, TidGoalSettingsCalories )

                Protein ->
                    ( TidGoalSettingsProtein, TidNutrientProtein )

                Fat ->
                    ( TidGoalSettingsFat, TidNutrientFat )
    in
    Stepper.stepper env.device
        env.theme
        { size = size
        , label = I18n.t env.language label
        , decreaseLabel =
            I18n.t env.language (TidGoalSettingsDecrease (I18n.t env.language name))
        , increaseLabel =
            I18n.t env.language (TidGoalSettingsIncrease (I18n.t env.language name))
        , value = fieldValue field form
        , onChange = FieldChanged field
        , onStep = FieldStepped field
        }


header : Env -> Element Msg
header env =
    UiPage.titledHeaderLink env
        { backHref = Route.routeToPath (Route.DiaryDay Nothing Nothing)
        , backTitle = I18n.t env.language TidNavBack
        , title = I18n.t env.language TidTitleGoals
        , actions = []
        }


statusMessage : Language -> GoalStatus -> String
statusMessage language status =
    case ( status.source, status.effectiveFrom ) of
        ( Default, Nothing ) ->
            I18n.t language TidGoalSettingsStatusDefaultForDate

        ( Saved, Just effectiveFrom ) ->
            I18n.t language
                (TidGoalSettingsStatusSavedFrom (LocalDate.display language effectiveFrom))

        ( Saved, Nothing ) ->
            I18n.t language TidGoalSettingsStatusSavedActive

        ( Default, Just effectiveFrom ) ->
            I18n.t language
                (TidGoalSettingsStatusDefaultAfter (LocalDate.display language effectiveFrom))


isSaving : SaveState -> Bool
isSaving save =
    case save of
        AwaitingLocalCtx _ ->
            True

        Saving ->
            True

        _ ->
            False


{-| The page body below `UiPage.pageContainer`. The caller owns the single
`Skeleton.busy` wrapper so the page view and `Page.bootstrapView` cannot nest
status regions.
-}
skeletonView : Env -> Element msg
skeletonView env =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ responsiveHeaderSkeleton env
        , Surface.section env.theme
            { header = Nothing
            , body =
                [ Element.column
                    [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                    [ centredLine env 120
                    , Element.el [ Element.width (Element.px 200), Element.centerX ]
                        (Skeleton.barCustom env.theme
                            { width = Element.fill, height = Stepper.heroHeight }
                        )
                    , centredLine env 180
                    ]
                ]
            , footer = Nothing
            }
        , Surface.section env.theme
            { header = Nothing
            , body =
                Skeleton.barCustom env.theme { width = Element.fill, height = 24 }
                    :: List.repeat 3 (macroRowSkeleton env)
            , footer = Nothing
            }
        , Skeleton.buttonWithAttributes env.theme
            [ UiCommon.testId "action-primary" ]
        ]


centredLine : Env -> Int -> Element msg
centredLine env width =
    Element.el [ Element.centerX ]
        (Skeleton.elLine env.theme
            { size = Typography.sizeCaption, width = Element.px width }
        )


macroRowSkeleton : Env -> Element msg
macroRowSkeleton env =
    Element.row
        [ Element.width Element.fill
        , Element.height (Element.px DesignTokens.minimumTargetSize)
        , Element.spacing DesignTokens.space8
        ]
        [ Skeleton.dot env.theme
        , Skeleton.elLine env.theme
            { size = Typography.sizeBody, width = Element.px 120 }
        ]


responsiveHeaderSkeleton : Env -> Element msg
responsiveHeaderSkeleton env =
    if UiCommon.isSmall env.device then
        Skeleton.icon env.theme

    else
        Skeleton.elLine env.theme { size = Typography.sizePageTitle, width = Element.px 180 }

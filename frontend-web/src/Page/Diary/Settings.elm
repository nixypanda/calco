module Page.Diary.Settings exposing
    ( Model(..)
    , Msg(..)
    , OutMsg(..)
    , SaveState(..)
    , init
    , isBusy
    , skeletonView
    , update
    , view
    )

import Api.Client as Client
import Data.DiaryPrefs exposing (DiaryPrefs)
import Data.MealSlot as MealSlot exposing (MealSlot)
import Data.Route as Route
import Element exposing (Element)
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.ApiProblem as ApiProblem


type Model
    = Loading
    | Ready { selected : List MealSlot, saveState : SaveState }
    | Failed Client.ApiError


type SaveState
    = Editing
    | Saving
    | Saved
    | ValidationFailed String
    | SaveFailed Client.ApiError


type Msg
    = PrefsLoaded (Result Client.ApiError DiaryPrefs)
    | SlotToggled MealSlot Bool
    | SaveClicked
    | SaveCompleted (Result Client.ApiError DiaryPrefs)
    | RetryClicked


type OutMsg
    = NoOp
    | RequestPrefs
    | RequestSave DiaryPrefs
    | SessionExpired


init : ( Model, OutMsg )
init =
    ( Loading, RequestPrefs )


{-| Only the initial fetch is busy; `Failed` is a settled error state.
-}
isBusy : Model -> Bool
isBusy model =
    case model of
        Loading ->
            True

        _ ->
            False


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        PrefsLoaded result ->
            case result of
                Ok prefs ->
                    ( Ready { selected = canonical prefs.enabledMealSlots, saveState = Editing }
                    , Cmd.none
                    , NoOp
                    )

                Err error ->
                    Client.failure
                        { noOp = NoOp
                        , sessionExpired = SessionExpired
                        , applyError = \_ _ -> Failed error
                        }
                        error
                        model

        SlotToggled slot enabled ->
            case model of
                Ready loaded ->
                    ( Ready
                        { loaded
                            | selected =
                                canonical
                                    (if enabled then
                                        slot :: loaded.selected

                                     else
                                        List.filter ((/=) slot) loaded.selected
                                    )
                            , saveState = Editing
                        }
                    , Cmd.none
                    , NoOp
                    )

                _ ->
                    ( model, Cmd.none, NoOp )

        SaveClicked ->
            case model of
                Ready loaded ->
                    if List.isEmpty loaded.selected then
                        ( Ready
                            { loaded
                                | saveState =
                                    ValidationFailed (I18n.en TidDiarySettingsSelectAtLeastOne)
                            }
                        , Cmd.none
                        , NoOp
                        )

                    else
                        ( Ready { loaded | saveState = Saving }
                        , Cmd.none
                        , RequestSave { enabledMealSlots = loaded.selected }
                        )

                _ ->
                    ( model, Cmd.none, NoOp )

        SaveCompleted result ->
            case ( model, result ) of
                ( Ready _, Ok prefs ) ->
                    ( Ready { selected = canonical prefs.enabledMealSlots, saveState = Saved }
                    , Cmd.none
                    , NoOp
                    )

                ( Ready loaded, Err error ) ->
                    Client.failure
                        { noOp = NoOp
                        , sessionExpired = SessionExpired
                        , applyError =
                            \_ _ ->
                                Ready { loaded | saveState = SaveFailed error }
                        }
                        error
                        model

                _ ->
                    ( model, Cmd.none, NoOp )

        RetryClicked ->
            ( Loading, Cmd.none, RequestPrefs )


canonical : List MealSlot -> List MealSlot
canonical selected =
    List.filter (\slot -> List.member slot selected) MealSlot.all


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

            Ready loaded ->
                [ header env
                , Surface.section env.theme
                    { header =
                        Just
                            (Surface.sectionHeader
                                { title =
                                    Typography.sectionTitle env.theme
                                        (I18n.t env.language TidDiarySettingsMealSlotsTitle)
                                , description =
                                    Just
                                        (Typography.mutedParagraph env.theme
                                            (I18n.t env.language
                                                TidDiarySettingsMealSlotsDescription
                                            )
                                        )
                                , trailing = Nothing
                                }
                            )
                    , body = List.map (slotCheckbox env loaded.selected) MealSlot.all
                    , footer = Nothing
                    }
                , case loaded.saveState of
                    ValidationFailed message ->
                        Feedback.errorBanner env.theme message

                    SaveFailed error ->
                        Feedback.errorBanner env.theme (Client.displayError env.language error)

                    Editing ->
                        Element.none

                    Saving ->
                        Element.none

                    Saved ->
                        Element.none
                , Button.textButtonWithAttributes env.device
                    env.theme
                    [ UiCommon.testId "action-primary" ]
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label =
                        if loaded.saveState == Saved then
                            I18n.t env.language TidDiarySettingsSaved

                        else
                            I18n.t env.language TidDiarySettingsSave
                    , onPress = SaveClicked
                    , submitState = Just (Button.submittingOrIdle (loaded.saveState == Saving))
                    , submittingLabel = Just (I18n.t env.language TidCommonSaving)
                    , trailing = Nothing
                    }
                ]
        )


header : Env -> Element Msg
header env =
    UiPage.titledHeaderLink env
        { backHref = Route.routeToPath (Route.DiaryDay Nothing Nothing)
        , backTitle = I18n.t env.language TidNavBack
        , title = I18n.t env.language TidTitleDiarySettings
        , actions = []
        }


slotCheckbox : Env -> List MealSlot -> MealSlot -> Element Msg
slotCheckbox env selected slot =
    UiInput.checkbox env.theme
        { label = MealSlot.label env.language slot
        , checked = List.member slot selected
        , onChange = SlotToggled slot
        }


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
            { header =
                Just
                    (Surface.sectionHeader
                        { title =
                            Skeleton.elLine env.theme
                                { size = Typography.sizeSectionTitle, width = Element.px 140 }
                        , description =
                            Just
                                (Typography.mutedParagraph env.theme
                                    (I18n.t env.language
                                        TidDiarySettingsMealSlotsDescription
                                    )
                                )
                        , trailing = Nothing
                        }
                    )
            , body =
                List.repeat 5 (Skeleton.checkboxRow env.theme)
            , footer = Nothing
            }
        , Skeleton.buttonWithAttributes env.theme
            [ UiCommon.testId "action-primary" ]
        ]


responsiveHeaderSkeleton : Env -> Element msg
responsiveHeaderSkeleton env =
    if UiCommon.isSmall env.device then
        Skeleton.icon env.theme

    else
        Skeleton.elLine env.theme { size = Typography.sizePageTitle, width = Element.px 180 }

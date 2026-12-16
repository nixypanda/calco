module Page.Diary.Day exposing
    ( CopyRefresh(..)
    , CopyState(..)
    , DiaryState(..)
    , LatestSlotSource
    , LatestSlotsState(..)
    , LoadedState
    , LoadingState
    , MacroMode(..)
    , Model
    , Msg(..)
    , OutMsg(..)
    , PrefsState(..)
    , SlotSection
    , asMain
    , contentView
    , currentLogs
    , init
    , isBusy
    , prefsForView
    , skeletonSlots
    , skeletonView
    , update
    , visibleSlotSections
    )

import Api.Client as Client
import Api.Logs exposing (BatchLogResponse, CreateLogRequest, LatestSlotsResponse)
import Data.Calendar as Calendar
import Data.DiaryPrefs as DiaryPrefs exposing (DiaryPrefs)
import Data.FoodLog as FoodLog exposing (FoodLog)
import Data.Goals exposing (GoalSnapshot, GoalTargets)
import Data.MealSlot as MealSlot exposing (MealSlot(..))
import Data.Nutrition as Nutrition exposing (MacroTotals, NutrientAmount)
import Data.Route exposing (Route(..))
import Element exposing (Device, Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import Html.Attributes
import I18n
import Lib.Date as LocalDate exposing (LocalDate)
import Lib.Number as Number
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Button as Button
import Ui.Color as UiColor
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env as Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme exposing (Theme)
import Ui.Typography as Typography
import View.Nutrients



-- MODEL


type MacroMode
    = Grams
    | Percent


type DiaryState
    = Loading LoadingState
    | Loaded LoadedState
    | Failed LocalDate String


type alias LoadingState =
    { date : LocalDate, logs : Maybe (List FoodLog), goal : Maybe GoalSnapshot }


type alias LoadedState =
    { date : LocalDate, logs : List FoodLog, goal : GoalSnapshot }


type alias Model =
    { currentDate : LocalDate
    , today : LocalDate
    , calendarMonth : Maybe String
    , diary : DiaryState
    , latestSlots : LatestSlotsState
    , copyState : CopyState
    , macroMode : MacroMode
    , prefs : PrefsState
    }


{-| Prefs are independent of the diary fetch: a failed preference request must
not turn the page into a diary error or leave the skeleton up forever. Only
`PrefsLoading` is pending; `PrefsLoaded` supplies the enabled slots and
`PrefsFailed` falls back to log-only sections.
-}
type PrefsState
    = PrefsLoading
    | PrefsLoaded DiaryPrefs
    | PrefsFailed String


{-| The view only needs prefs when they resolved successfully.
-}
prefsForView : Model -> Maybe DiaryPrefs
prefsForView model =
    case model.prefs of
        PrefsLoaded prefs ->
            Just prefs

        PrefsLoading ->
            Nothing

        PrefsFailed _ ->
            Nothing


asMain : Model -> Model
asMain model =
    { model | calendarMonth = Nothing }


{-| The page is busy while the diary is pending, or while loaded content is
waiting for its preferences.

A diary failure is settled even when a prefs request is still in flight: the
error card is already visible and `contentView` never hides it behind the
skeleton. A loaded diary is settled once prefs resolve, including
`PrefsFailed`.

-}
isBusy : Model -> Bool
isBusy model =
    case model.diary of
        Loading _ ->
            True

        Failed _ _ ->
            False

        Loaded _ ->
            case model.prefs of
                PrefsLoading ->
                    True

                PrefsLoaded _ ->
                    False

                PrefsFailed _ ->
                    False


{-| Only the loaded state carries a date: suggestions must not be rendered
against a day other than the one they were requested for, and the user can page
between days faster than the request completes.
-}
type LatestSlotsState
    = LatestSlotsLoading
    | LatestSlotsLoaded LocalDate (List LatestSlotSource)
    | LatestSlotsFailed


type CopyState
    = CopyIdle
    | Copying MealSlot
    | CopyFailed String


type alias LatestSlotSource =
    { slot : MealSlot, sourceDate : LocalDate, logs : List FoodLog }


init : { date : LocalDate, calendarMonth : Maybe String, today : LocalDate } -> ( Model, OutMsg )
init args =
    ( { currentDate = args.date
      , today = args.today
      , calendarMonth = args.calendarMonth
      , diary = loadingState args.date
      , latestSlots = LatestSlotsLoading
      , copyState = CopyIdle
      , macroMode = Grams
      , prefs = PrefsLoading
      }
    , RequestDiaryData
    )


{-| A pane part-way through a reload still holds the logs it was showing
before, which is why this is not simply the `Loaded` case.
-}
currentLogs : Model -> Maybe (List FoodLog)
currentLogs model =
    case model.diary of
        Loaded loaded ->
            Just loaded.logs

        Loading loading ->
            loading.logs

        Failed _ _ ->
            Nothing



-- UPDATE


type Msg
    = SlotNoOp
    | LogsLoaded LocalDate (Result Client.ApiError (List FoodLog))
    | GoalLoaded LocalDate (Result Client.ApiError GoalSnapshot)
    | PrefsReceived (Result Client.ApiError DiaryPrefs)
    | LatestSlotsReceived LocalDate (Result Client.ApiError LatestSlotsResponse)
    | CopyLatestClicked LatestSlotSource
    | CopyLatestCompleted LocalDate (Result Client.ApiError BatchLogResponse)
    | PreviousDayClicked
    | NextDayClicked
    | CalendarClicked
    | GoalsClicked
    | DetailsClicked
    | MacroModeToggled
    | AddFoodClicked MealSlot
    | LogClicked String
    | MealsClicked
    | MealSlotsClicked
    | TodayChanged LocalDate


type OutMsg
    = NoOp
    | RequestDiaryData
    | RequestCopyLatestSlot LocalDate (List CreateLogRequest)
    | LogsCopied LocalDate CopyRefresh
    | Navigate Route
    | SessionExpired


type CopyRefresh
    = DiaryUpdated
    | DiaryNeedsReload


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        SlotNoOp ->
            ( model, Cmd.none, NoOp )

        LogsLoaded requestDate result ->
            if not (LocalDate.equals requestDate model.currentDate) then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok logs ->
                        ( { model | diary = applyLogsLoaded requestDate logs model.diary }
                        , Cmd.none
                        , NoOp
                        )

                    Err error ->
                        failure requestDate error model

        GoalLoaded requestDate result ->
            if not (LocalDate.equals requestDate model.currentDate) then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok snapshot ->
                        ( { model | diary = applyGoalLoaded requestDate snapshot model.diary }
                        , Cmd.none
                        , NoOp
                        )

                    Err error ->
                        failure requestDate error model

        PrefsReceived result ->
            case result of
                Ok prefs ->
                    ( { model | prefs = PrefsLoaded prefs }, Cmd.none, NoOp )

                Err error ->
                    Client.failure
                        { noOp = NoOp
                        , sessionExpired = SessionExpired
                        , applyError =
                            \message current ->
                                { current | prefs = PrefsFailed message }
                        }
                        error
                        model

        LatestSlotsReceived requestDate result ->
            if not (LocalDate.equals requestDate model.currentDate) then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok response ->
                        ( { model
                            | latestSlots =
                                LatestSlotsLoaded requestDate (latestSlotSources response)
                          }
                        , Cmd.none
                        , NoOp
                        )

                    Err error ->
                        if Client.isUnauthorized error then
                            ( model, Cmd.none, SessionExpired )

                        else
                            ( { model | latestSlots = LatestSlotsFailed }, Cmd.none, NoOp )

        CopyLatestClicked source ->
            ( { model | copyState = Copying source.slot }
            , Cmd.none
            , source.logs
                |> List.filterMap (copyRequestFromLog model.currentDate source.slot)
                |> RequestCopyLatestSlot model.currentDate
            )

        CopyLatestCompleted requestDate result ->
            if not (LocalDate.equals requestDate model.currentDate) then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok response ->
                        case applyCopiedLogs requestDate response.items model.diary of
                            Just diary ->
                                ( { model
                                    | copyState = CopyIdle
                                    , diary = diary
                                    , latestSlots =
                                        removeLatestSlotSource requestDate
                                            (copiedSlotFromState model.copyState)
                                            model.latestSlots
                                  }
                                , Cmd.none
                                , LogsCopied requestDate DiaryUpdated
                                )

                            Nothing ->
                                ( { model
                                    | copyState = CopyIdle
                                    , diary = loadingState requestDate
                                    , latestSlots = LatestSlotsLoading
                                  }
                                , Cmd.none
                                , LogsCopied requestDate DiaryNeedsReload
                                )

                    Err error ->
                        if Client.isUnauthorized error then
                            ( { model | copyState = CopyIdle }, Cmd.none, SessionExpired )

                        else
                            ( { model | copyState = CopyFailed (Client.displayError error) }
                            , Cmd.none
                            , NoOp
                            )

        PreviousDayClicked ->
            let
                previous : LocalDate
                previous =
                    LocalDate.addDays -1 model.currentDate
            in
            ( model
            , Cmd.none
            , Navigate (DiaryDay (Just previous) model.calendarMonth)
            )

        NextDayClicked ->
            case LocalDate.nextOnOrBefore model.today model.currentDate of
                Just next ->
                    ( model
                    , Cmd.none
                    , Navigate (DiaryDay (Just next) model.calendarMonth)
                    )

                Nothing ->
                    ( model, Cmd.none, NoOp )

        DetailsClicked ->
            ( model
            , Cmd.none
            , Navigate (NutritionDetails (Just model.currentDate))
            )

        CalendarClicked ->
            ( model
            , Cmd.none
            , Navigate (DiaryCalendar (Just (Calendar.monthKey model.currentDate)))
            )

        GoalsClicked ->
            ( model
            , Cmd.none
            , Navigate (GoalSettings (Just model.currentDate) model.calendarMonth)
            )

        MacroModeToggled ->
            ( { model | macroMode = toggleMacroMode model.macroMode }, Cmd.none, NoOp )

        AddFoodClicked slot ->
            ( model
            , Cmd.none
            , Navigate (FoodSearch (Just model.currentDate) (Just slot))
            )

        LogClicked id ->
            ( model
            , Cmd.none
            , Navigate (FoodLogEntry id (Just model.currentDate) model.calendarMonth)
            )

        MealsClicked ->
            ( model, Cmd.none, Navigate MealList )

        MealSlotsClicked ->
            ( model, Cmd.none, Navigate DiarySettings )

        TodayChanged today ->
            ( { model | today = today }, Cmd.none, NoOp )


failure : LocalDate -> Client.ApiError -> Model -> ( Model, Cmd Msg, OutMsg )
failure requestDate =
    Client.failure
        { noOp = NoOp
        , sessionExpired = SessionExpired
        , applyError = \message model -> { model | diary = Failed requestDate message }
        }


loadingState : LocalDate -> DiaryState
loadingState date =
    Loading { date = date, logs = Nothing, goal = Nothing }


latestSlotSources : LatestSlotsResponse -> List LatestSlotSource
latestSlotSources response =
    response.slots
        |> List.filterMap
            (\slot ->
                Maybe.map
                    (\parsed ->
                        { slot = parsed, sourceDate = slot.sourceDate, logs = slot.items }
                    )
                    slot.mealSlot
            )


removeLatestSlotSource : LocalDate -> Maybe MealSlot -> LatestSlotsState -> LatestSlotsState
removeLatestSlotSource requestDate maybeSlot state =
    case ( maybeSlot, state ) of
        ( Just slot, LatestSlotsLoaded date sources ) ->
            if LocalDate.equals date requestDate then
                LatestSlotsLoaded date (removeSource slot sources)

            else
                state

        _ ->
            state


removeSource : MealSlot -> List LatestSlotSource -> List LatestSlotSource
removeSource slot sources =
    List.filter (\source -> source.slot /= slot) sources


latestSlotSourceFor : LocalDate -> MealSlot -> LatestSlotsState -> Maybe LatestSlotSource
latestSlotSourceFor currentDate slot state =
    case state of
        LatestSlotsLoaded date sources ->
            if LocalDate.equals date currentDate then
                sources |> List.filter (\source -> source.slot == slot) |> List.head

            else
                Nothing

        _ ->
            Nothing


copyRequestFromLog : LocalDate -> MealSlot -> FoodLog -> Maybe CreateLogRequest
copyRequestFromLog targetDate slot log =
    FoodLog.itemRef log.item
        |> Maybe.map
            (\item ->
                { logDate = targetDate
                , deviceTimezone = log.deviceTimezone
                , mealSlot = Just slot
                , item = item
                , quantity = log.quantity
                , notes = log.notes
                }
            )


copiedSlotFromState : CopyState -> Maybe MealSlot
copiedSlotFromState copyState =
    case copyState of
        Copying slot ->
            Just slot

        _ ->
            Nothing


applyCopiedLogs : LocalDate -> List FoodLog -> DiaryState -> Maybe DiaryState
applyCopiedLogs requestDate copiedLogs diary =
    let
        matchingLogs : List FoodLog
        matchingLogs =
            FoodLog.logsForDate requestDate copiedLogs
    in
    case diary of
        Loaded loaded ->
            if LocalDate.equals loaded.date requestDate then
                Just (Loaded { loaded | logs = loaded.logs ++ matchingLogs })

            else
                Nothing

        Loading loading ->
            if LocalDate.equals loading.date requestDate then
                loading.logs
                    |> Maybe.map
                        (\logs ->
                            toLoadedOrLoading { loading | logs = Just (logs ++ matchingLogs) }
                        )

            else
                Nothing

        Failed _ _ ->
            Nothing


applyLogsLoaded : LocalDate -> List FoodLog -> DiaryState -> DiaryState
applyLogsLoaded requestDate logs diary =
    let
        filteredLogs : List FoodLog
        filteredLogs =
            FoodLog.logsForDate requestDate logs
    in
    case diary of
        Loading loading ->
            toLoadedOrLoading { loading | date = requestDate, logs = Just filteredLogs }

        Loaded loaded ->
            toLoadedOrLoading
                { date = requestDate, logs = Just filteredLogs, goal = Just loaded.goal }

        Failed _ _ ->
            toLoadedOrLoading { date = requestDate, logs = Just filteredLogs, goal = Nothing }


applyGoalLoaded : LocalDate -> GoalSnapshot -> DiaryState -> DiaryState
applyGoalLoaded requestDate snapshot diary =
    case diary of
        Loading loading ->
            toLoadedOrLoading { loading | date = requestDate, goal = Just snapshot }

        Loaded loaded ->
            toLoadedOrLoading { date = requestDate, logs = Just loaded.logs, goal = Just snapshot }

        Failed _ _ ->
            toLoadedOrLoading { date = requestDate, logs = Nothing, goal = Just snapshot }


toLoadedOrLoading : LoadingState -> DiaryState
toLoadedOrLoading loading =
    case ( loading.logs, loading.goal ) of
        ( Just logs, Just goal ) ->
            Loaded { date = loading.date, logs = logs, goal = goal }

        _ ->
            Loading loading


toggleMacroMode : MacroMode -> MacroMode
toggleMacroMode mode =
    case mode of
        Grams ->
            Percent

        Percent ->
            Grams



-- VIEW


contentView : Env -> Model -> Element Msg
contentView env model =
    let
        logs : List FoodLog
        logs =
            diaryLogs model.currentDate model.diary

        fallbackViews : List (Element Msg)
        fallbackViews =
            copyErrorView env.theme model.copyState ++ [ logGroupsView env model logs ]

        prefsWarning : List (Element Msg)
        prefsWarning =
            case model.prefs of
                PrefsFailed message ->
                    [ Feedback.warningBanner env.theme message ]

                PrefsLoading ->
                    []

                PrefsLoaded _ ->
                    []
    in
    case model.diary of
        Failed date message ->
            if LocalDate.equals date model.currentDate then
                Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                    [ dateCard env model
                    , Feedback.errorBanner env.theme message
                    , manageMealSlotsButton env
                    ]

            else
                Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                    (dateCard env model :: fallbackViews)

        _ ->
            if isBusy model then
                Skeleton.busy
                    { label = I18n.t env.language TidCommonLoading }
                    [ skeletonView env (prefsForView model) ]

            else
                Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                    (dateCard env model :: (prefsWarning ++ fallbackViews))


dateCard : Env -> Model -> Element Msg
dateCard env model =
    let
        canGoNext : Bool
        canGoNext =
            LocalDate.compare model.currentDate model.today == LT

        logs : List FoodLog
        logs =
            diaryLogs model.currentDate model.diary

        previousButton : Element Msg
        previousButton =
            Button.iconButton env.device
                env.theme
                { icon = Icon.ChevronLeft
                , title = I18n.t env.language TidDiaryPreviousDay
                , onPress = Just PreviousDayClicked
                , tone = Button.Primary
                }

        nextButton : Element Msg
        nextButton =
            if canGoNext then
                Button.iconButton env.device
                    env.theme
                    { icon = Icon.ChevronRight
                    , title = I18n.t env.language TidDiaryNextDay
                    , onPress = Just NextDayClicked
                    , tone = Button.Primary
                    }

            else
                Button.iconButton env.device
                    env.theme
                    { icon = Icon.ChevronRight
                    , title = ""
                    , onPress = Nothing
                    , tone = Button.Primary
                    }

        centeredDate : Element Msg
        centeredDate =
            Element.el [ Element.width Element.fill ]
                (Element.el [ Element.centerX ] (dateButton env model))

        header : Element Msg
        header =
            if dateNavigationInline env then
                Element.row
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space12
                    , Element.centerY
                    ]
                    [ previousButton
                    , centeredDate
                    , nextButton
                    ]

            else
                Element.column
                    [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                    [ centeredDate
                    , Element.row
                        [ Element.centerX, Element.spacing DesignTokens.space12 ]
                        [ previousButton, nextButton ]
                    ]
    in
    Element.el [ Element.width Element.fill, UiCommon.testId "diary-date-card" ]
        (Surface.section env.theme
            { header = Just header
            , body =
                [ case loadedGoalTargets model.currentDate model.diary of
                    Just targets ->
                        totalsView env targets (Nutrition.totalsFromLogs logs)

                    Nothing ->
                        totalsView env loadingGoalTargets (Nutrition.totalsFromLogs logs)
                ]
            , footer = Nothing
            }
        )


{-| The date is a ghost trigger, not a second navigation bar: it keeps the
heading typography and gains the calendar affordance and hover/focus target.
The two 44px day-navigation targets share the date's row whenever the card has
room. Truly narrow phones use a compact two-line header with the date centered
above a centered arrow pair; see `dateNavigationInline`.
-}
dateButton : Env -> Model -> Element Msg
dateButton env model =
    let
        displayedDate : String
        displayedDate =
            LocalDate.display env.language model.currentDate

        compact : Bool
        compact =
            UiCommon.isSmall env.device

        horizontalPadding : Int
        horizontalPadding =
            if compact then
                DesignTokens.space8

            else
                DesignTokens.space12

        title : Element Msg
        title =
            if compact then
                Typography.sectionTitleCompact env.theme displayedDate

            else
                Typography.sectionTitle env.theme displayedDate
    in
    Input.button
        [ Element.width Element.shrink
        , Element.paddingEach
            { top = 10
            , right = horizontalPadding
            , bottom = 10
            , left = horizontalPadding
            }
        , Element.htmlAttribute
            (Html.Attributes.style
                "min-height"
                (String.fromInt DesignTokens.minimumTargetSize ++ "px")
            )
        , Border.rounded DesignTokens.radiusPill
        , Background.color (Element.rgba 0 0 0 0)
        , UiCommon.uiClass "ui-motion ui-pressable"
        , UiCommon.hoverEffect env.device
            [ Background.color env.theme.brandBlueSoft ]
        , UiCommon.testId "open-calendar"
        , Element.htmlAttribute
            (Html.Attributes.title (I18n.t env.language TidDiaryOpenCalendar))
        , Element.htmlAttribute
            (Html.Attributes.attribute "aria-label"
                (I18n.t env.language (TidDiaryOpenCalendarFor displayedDate))
            )
        ]
        { onPress = Just CalendarClicked
        , label =
            Element.row [ Element.spacing DesignTokens.space8, Element.centerY ]
                [ title
                , Icon.view
                    { icon = Icon.Calendar
                    , size = 18
                    , color = env.theme.brandBlue
                    }
                ]
        }


{-| A phone-width card has `windowWidth - 32px` of page gutter and `- 40px`
of card padding. The date button plus the two 44px arrows and 12px gaps need
roughly 280px, so the regular viewport category (360px and wider) is the first
comfortable inline row. `Ui.Env.viewportForWidth` makes that decision once at
the resize boundary instead of re-rendering for every pixel inside a category.
This is deliberately narrower than `Element.Phone`'s 600px boundary: a 485px
phone has plenty of room, while a 320px phone does not.
-}
dateNavigationInline : Env -> Bool
dateNavigationInline env =
    case env.viewport of
        Env.NarrowViewport ->
            False

        Env.RegularViewport ->
            True


{-| Shared by the loaded balance row and its skeleton so the two recipes keep
the same compact width and right-edge alignment.
-}
phoneBalanceMaxWidth : Int
phoneBalanceMaxWidth =
    260


phoneBalanceRowMaxWidth : Int
phoneBalanceRowMaxWidth =
    phoneBalanceMaxWidth + DesignTokens.space8 + DesignTokens.minimumTargetSize


{-| The page-shaped loading body. The caller owns the single `Skeleton.busy`
wrapper so `Page.bootstrapView` and the page's own loading branch cannot nest
status regions.
-}
skeletonView : Env -> Maybe DiaryPrefs -> Element msg
skeletonView env maybePrefs =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ skeletonDateCard env
        , Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            (Skeleton.button env.theme
                :: List.map (\_ -> skeletonMealSlot env) (skeletonSlots maybePrefs)
            )
        ]


{-| Prefs decide which empty slots exist. Before prefs resolve the slot count is
unknown, so the skeleton falls back to one neutral card rather than guessing
five. The order always follows `MealSlot.all`.
-}
skeletonSlots : Maybe DiaryPrefs -> List MealSlot
skeletonSlots maybePrefs =
    case maybePrefs of
        Just prefs ->
            MealSlot.all |> List.filter (\slot -> DiaryPrefs.isEnabled slot prefs)

        Nothing ->
            [ Breakfast ]


skeletonDateCard : Env -> Element msg
skeletonDateCard env =
    Element.el [ Element.width Element.fill, UiCommon.testId "diary-date-card" ]
        (Surface.section env.theme
            { header = Just (skeletonDateHeader env)
            , body = [ skeletonTotals env ]
            , footer = Nothing
            }
        )


skeletonDateHeader : Env -> Element msg
skeletonDateHeader env =
    let
        theme : Theme
        theme =
            env.theme

        previousIcon : Element msg
        previousIcon =
            Skeleton.icon theme

        nextIcon : Element msg
        nextIcon =
            Skeleton.icon theme
    in
    if dateNavigationInline env then
        Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ previousIcon
            , Element.el [ Element.width Element.fill ]
                (Element.el [ Element.centerX ]
                    (Skeleton.elLine theme { size = 24, width = Element.px 160 })
                )
            , nextIcon
            ]

    else
        Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ Element.el
                [ Element.width Element.fill
                , Element.height (Element.px DesignTokens.minimumTargetSize)
                ]
                (Element.el [ Element.centerX, Element.centerY ]
                    (Skeleton.elLine theme { size = 20, width = Element.px 160 })
                )
            , Element.row
                [ Element.centerX, Element.spacing DesignTokens.space12 ]
                [ previousIcon
                , nextIcon
                ]
            ]


skeletonTotals : Env -> Element msg
skeletonTotals env =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ skeletonCalorieHero env
            , skeletonProgressBar env.theme 12
            , Element.el [ Element.width Element.fill ]
                (Element.el [ Element.alignRight ]
                    (Skeleton.elLine env.theme { size = 16, width = Element.px 120 })
                )
            ]
        , Surface.hairline env.theme
        , skeletonMacroRow env.theme
        , skeletonDetailsAction env.theme
        ]


{-| The loaded details action measures 52px because its trailing chevron row
overflows the shared 48px button height. Keep the date-card body height stable
with a local 52px placeholder rather than changing every `Skeleton.button`.
-}
skeletonDetailsAction : Theme -> Element msg
skeletonDetailsAction theme =
    Element.el
        [ Element.width Element.fill
        , Element.height (Element.px 52)
        , Background.color theme.inputFill
        , Border.rounded DesignTokens.radiusPill
        , UiCommon.uiClass "ui-skeleton"
        , UiCommon.skeletonRegion
        ]
        Element.none


{-| Pill-shaped skeleton bar, matching the loaded calorie and macro progress
bars rather than the generic `barCustom` radius.
-}
skeletonProgressBar : Theme -> Int -> Element msg
skeletonProgressBar theme height =
    Element.el
        [ Element.width Element.fill
        , Element.height (Element.px height)
        , Background.color theme.inputFill
        , Border.rounded DesignTokens.radiusPill
        , UiCommon.uiClass "ui-skeleton"
        , UiCommon.skeletonRegion
        ]
        Element.none


skeletonCalorieHero : Env -> Element msg
skeletonCalorieHero env =
    let
        theme : Theme
        theme =
            env.theme

        summary : Element msg
        summary =
            Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space2 ]
                [ Skeleton.elLine theme { size = 13, width = Element.px 80 }
                , Skeleton.elLine theme { size = 44, width = Element.px 160 }
                , Skeleton.elLine theme { size = 16, width = Element.px 110 }
                ]

        pill : Element.Length -> Element msg
        pill width =
            Element.el
                [ Element.width width
                , Element.height (Element.px 40)
                , Background.color theme.inputFill
                , Border.rounded DesignTokens.radiusPill
                , UiCommon.uiClass "ui-skeleton"
                , UiCommon.skeletonRegion
                ]
                Element.none
    in
    if UiCommon.isSmall env.device then
        Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            [ summary
            , Element.row
                [ Element.width (Element.fill |> Element.maximum phoneBalanceRowMaxWidth)
                , Element.alignRight
                , Element.spacing DesignTokens.space8
                , Element.centerY
                ]
                [ pill Element.fill
                , Skeleton.icon theme
                ]
            ]

    else
        Element.row
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space12
            , Element.centerY
            ]
            [ summary
            , Element.row [ Element.spacing DesignTokens.space8, Element.centerY ]
                [ pill (Element.px 96)
                , Skeleton.icon theme
                ]
            ]


skeletonMacroRow : Theme -> Element msg
skeletonMacroRow theme =
    let
        divider : Element msg
        divider =
            Element.el
                [ Element.width (Element.px 1)
                , Element.height Element.fill
                , Background.color theme.divider
                ]
                Element.none

        item : Element msg
        item =
            Element.column
                [ Element.width (Element.fillPortion 1)
                , Element.spacing DesignTokens.space8
                ]
                [ Skeleton.elLine theme { size = 16, width = Element.fill }
                , Skeleton.elLine theme { size = 16, width = Element.fill }
                , skeletonProgressBar theme 8
                ]
    in
    List.repeat 3 item
        |> List.intersperse divider
        |> Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]


skeletonMealSlot : Env -> Element msg
skeletonMealSlot env =
    Element.el [ Element.width Element.fill, UiCommon.testId "meal-slot-card" ]
        (Surface.heroCard env.theme
            { header = skeletonSlotHeader env.theme
            , body =
                [ Surface.hairline env.theme
                , Element.el
                    [ Element.width Element.fill, Element.padding DesignTokens.space12 ]
                    (Skeleton.button env.theme)
                , Surface.hairline env.theme
                , Skeleton.button env.theme
                ]
            , mediaHeader =
                Just
                    { height = DesignTokens.heroHeaderHeight
                    , backgroundAttrs = [ Background.color env.theme.inputFill ]
                    , fade = False
                    , contentPadding =
                        { top = DesignTokens.heroHeaderPaddingTop
                        , right = mealSlotHorizontalPadding env.device
                        , bottom = DesignTokens.heroHeaderPaddingBottom
                        , left = mealSlotHorizontalPadding env.device
                        }
                    }
            }
        )


skeletonSlotHeader : Theme -> Element msg
skeletonSlotHeader theme =
    Element.row
        [ Element.width Element.fill
        , Element.padding DesignTokens.space12
        , Element.spacing DesignTokens.space12
        ]
        [ Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
            [ Skeleton.elLine theme { size = 24, width = Element.px 100 }
            , Skeleton.elLine theme { size = 13, width = Element.px 120 }
            ]
        , Skeleton.elLine theme { size = 13, width = Element.px 40 }
        ]


totalsView : Env -> GoalTargets -> List NutrientAmount -> Element Msg
totalsView env targets summary =
    let
        calories : Float
        calories =
            Nutrition.caloriesFrom summary
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ calorieHero env calories targets.calorieTarget
        , Surface.hairline env.theme
        , macroSummaryRow env
            [ { label = I18n.t env.language TidNutrientProtein
              , value = summaryAmount "PROTEIN_G" summary
              , color = env.theme.proteinAccent
              , target = targets.proteinTargetG
              , tolerance = macroTolerance targets.proteinTargetG
              }
            , { label = I18n.t env.language TidDiaryCarbs
              , value = summaryAmount "CARBS_G" summary
              , color = env.theme.carbsAccent
              , target = targets.carbsTargetG
              , tolerance = macroTolerance targets.carbsTargetG
              }
            , { label = I18n.t env.language TidNutrientFat
              , value = summaryAmount "FAT_G" summary
              , color = env.theme.fatAccent
              , target = targets.fatTargetG
              , tolerance = macroTolerance targets.fatTargetG
              }
            ]
        , detailsAction env
        ]


detailsAction : Env -> Element Msg
detailsAction env =
    Button.textButton env.device
        env.theme
        { tone = Button.GhostFilled
        , width = Button.FullWidth
        , label = I18n.t env.language TidDiaryDetails
        , onPress = DetailsClicked
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing =
            Just (Icon.view { icon = Icon.ChevronRight, size = 18, color = env.theme.brandBlue })
        }


calorieHero : Env -> Float -> Float -> Element Msg
calorieHero env calories target =
    let
        summary : Element Msg
        summary =
            Element.column
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space2
                , UiCommon.minWidthZero
                ]
                [ Element.el [ Font.bold, Font.color env.theme.textMedium, Typography.caption ]
                    (Element.text (I18n.t env.language TidDiaryCalories))
                , Typography.heroStat env.theme (formatWhole calories)
                , Element.el [ Typography.body, Font.color env.theme.textMuted ]
                    (Element.text (I18n.t env.language TidDiaryKcalEaten))
                ]

        desktopBalance : Element Msg
        desktopBalance =
            Element.row
                [ Element.spacing DesignTokens.space8, Element.centerY ]
                [ calorieBalancePill env False target calories
                , editGoalsButton env
                ]

        phoneBalance : Element Msg
        phoneBalance =
            Element.row
                [ Element.width (Element.fill |> Element.maximum phoneBalanceRowMaxWidth)
                , Element.alignRight
                , Element.spacing DesignTokens.space8
                , Element.centerY
                ]
                [ calorieBalancePill env True target calories
                , editGoalsButton env
                ]
    in
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        [ if UiCommon.isSmall env.device then
            Element.column
                [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ summary, phoneBalance ]

          else
            Element.row
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space12
                , Element.centerY
                ]
                [ summary, desktopBalance ]
        , progressBar env.theme
            (if target > 0 && calories > target then
                env.theme.dangerSolid

             else
                env.theme.brandBlue
            )
            DesignTokens.space12
            calories
            target
        , if target > 0 then
            Element.el [ Typography.body, Font.color env.theme.textMuted, Element.alignRight ]
                (Element.text (I18n.t env.language (TidDiaryOfKcal (formatWhole target))))

          else
            Element.none
        ]


{-| The balance pill stays read-only. On Phone its row is capped at
`phoneBalanceRowMaxWidth` and aligned to the right edge of the calorie card;
the pill fills the room left by the 44px edit action, so a long localized
“kcal left/over” label wraps instead of pushing the action off the card.
-}
calorieBalancePill : Env -> Bool -> Float -> Float -> Element msg
calorieBalancePill env fullWidth target calories =
    if target <= 0 then
        Element.none

    else
        let
            difference : Int
            difference =
                round (target - calories)

            statusColor : Element.Color
            statusColor =
                goalScaleColor env.theme (calorieTolerance target) calories target

            label : String
            label =
                if difference > 0 then
                    I18n.t env.language (TidDiaryKcalLeft (formatWhole (toFloat difference)))

                else if difference < 0 then
                    I18n.t env.language (TidDiaryKcalOver (formatWhole (toFloat (abs difference))))

                else
                    I18n.t env.language TidDiaryGoalMet

            widthAttrs : List (Element.Attribute msg)
            widthAttrs =
                if fullWidth then
                    [ Element.width Element.fill, UiCommon.minWidthZero ]

                else
                    [ Element.alignRight ]

            labelView : Element msg
            labelView =
                if fullWidth then
                    Element.paragraph
                        [ Element.width Element.fill, UiCommon.minWidthZero ]
                        [ Element.text label ]

                else
                    Element.text label
        in
        Element.el
            ([ Background.color (UiColor.withAlpha 0.2 statusColor)
             , Font.color statusColor
             , Border.rounded DesignTokens.radiusPill
             , Element.paddingXY DesignTokens.space16 DesignTokens.space12
             , Typography.body
             , Font.bold
             ]
                ++ widthAttrs
            )
            labelView


{-| The balance pill stays read-only. This separate icon button is the edit
affordance, with a tooltip and an explicit accessible name.
-}
editGoalsButton : Env -> Element Msg
editGoalsButton env =
    Button.iconButton env.device
        env.theme
        { icon = Icon.Pencil
        , title = I18n.t env.language TidDiaryEditGoals
        , onPress = Just GoalsClicked
        , tone = Button.Primary
        }


type alias MacroSummary =
    { label : String, value : Float, color : Element.Color, target : Float, tolerance : Float }


macroSummaryRow : Env -> List MacroSummary -> Element msg
macroSummaryRow env macros =
    let
        divider : Element msg
        divider =
            Element.el
                [ Element.width (Element.px 1)
                , Element.height Element.fill
                , Background.color env.theme.divider
                ]
                Element.none
    in
    macros
        |> List.map (macroSummaryItem env)
        |> List.intersperse divider
        |> Element.row
            [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]


macroSummaryItem : Env -> MacroSummary -> Element msg
macroSummaryItem env macro =
    Element.column [ Element.width (Element.fillPortion 1), Element.spacing DesignTokens.space8 ]
        [ Element.el [ Font.bold, Font.color env.theme.textPrimary, Typography.body ]
            (Element.text macro.label)
        , Element.el
            ([ Font.bold, Typography.body ]
                ++ (if macro.target > 0 then
                        [ Font.color
                            (goalScaleColor env.theme macro.tolerance macro.value macro.target)
                        ]

                    else
                        [ Font.color env.theme.textMuted ]
                   )
            )
            (Element.text (macroAmountLabel env.language macro))
        , progressBar env.theme macro.color DesignTokens.space8 macro.value macro.target
        ]


macroAmountLabel : Language -> MacroSummary -> String
macroAmountLabel language macro =
    if macro.target > 0 then
        I18n.t language
            (TidDiaryMacroGramsWithTarget (formatWhole macro.value) (formatWhole macro.target))

    else
        I18n.t language (TidDiaryMacroGrams (formatWhole macro.value))


progressBar : Theme -> Element.Color -> Int -> Float -> Float -> Element msg
progressBar theme color height value target =
    let
        filled : Int
        filled =
            if target > 0 then
                value / target |> clamp 0 1 |> (*) 100 |> round

            else
                0

        remaining : Int
        remaining =
            100 - filled
    in
    Element.row
        [ Element.width Element.fill
        , Element.height (Element.px height)
        , Background.color theme.inputFill
        , Border.rounded DesignTokens.radiusPill
        , Element.clip
        ]
        [ Element.el
            [ Element.width (Element.fillPortion filled)
            , Element.height Element.fill
            , Background.color color
            , Border.rounded DesignTokens.radiusPill
            ]
            Element.none
        , Element.el [ Element.width (Element.fillPortion remaining) ] Element.none
        ]


goalScaleColor : Theme -> Float -> Float -> Float -> Element.Color
goalScaleColor theme tolerance value target =
    let
        lowerBound : Float
        lowerBound =
            max 0 (target - tolerance)

        upperBound : Float
        upperBound =
            target + tolerance

        underProgress : Float
        underProgress =
            if lowerBound > 0 then
                clamp 0 1 (value / lowerBound)

            else
                1

        overProgress : Float
        overProgress =
            clamp 0 1 ((value - upperBound) / tolerance)
    in
    if value < lowerBound then
        UiColor.mix theme.goalUnder theme.statusGreen underProgress

    else if value <= upperBound then
        theme.statusGreen

    else
        UiColor.mix theme.statusGreen theme.dangerFg overProgress


calorieTolerance : Float -> Float
calorieTolerance target =
    clamp 30 75 (target * 0.025)


macroTolerance : Float -> Float
macroTolerance target =
    max 2 (target * 0.05)


formatWhole : Float -> String
formatWhole value =
    let
        number : Int
        number =
            round value

        digits : String
        digits =
            String.fromInt (abs number)

        sign : String
        sign =
            if number < 0 then
                "-"

            else
                ""
    in
    sign ++ groupThousands digits


groupThousands : String -> String
groupThousands digits =
    if String.length digits <= 3 then
        digits

    else
        let
            splitAt : Int
            splitAt =
                String.length digits - 3
        in
        groupThousands (String.left splitAt digits) ++ "," ++ String.dropLeft splitAt digits


summaryAmount : String -> List NutrientAmount -> Float
summaryAmount code summary =
    Nutrition.summaryValue code summary
        |> Maybe.map (.amount >> Nutrition.safeAmount)
        |> Maybe.withDefault 0


diaryLogs : LocalDate -> DiaryState -> List FoodLog
diaryLogs currentDate diary =
    case diary of
        Loaded loaded ->
            if LocalDate.equals loaded.date currentDate then
                loaded.logs

            else
                []

        Loading loading ->
            if LocalDate.equals loading.date currentDate then
                Maybe.withDefault [] loading.logs

            else
                []

        _ ->
            []


loadedGoalTargets : LocalDate -> DiaryState -> Maybe GoalTargets
loadedGoalTargets currentDate diary =
    case diary of
        Loaded loaded ->
            if LocalDate.equals loaded.date currentDate then
                Just loaded.goal.targets

            else
                Nothing

        Loading loading ->
            if LocalDate.equals loading.date currentDate then
                Maybe.map .targets loading.goal

            else
                Nothing

        _ ->
            Nothing


loadingGoalTargets : GoalTargets
loadingGoalTargets =
    { calorieTarget = 0, proteinTargetG = 0, carbsTargetG = 0, fatTargetG = 0 }


copyErrorView : Theme -> CopyState -> List (Element Msg)
copyErrorView theme copyState =
    case copyState of
        CopyFailed message ->
            [ Feedback.errorBanner theme message ]

        _ ->
            []


type alias SlotSection =
    { slot : Maybe MealSlot, logs : List FoodLog }


logGroupsView : Env -> Model -> List FoodLog -> Element Msg
logGroupsView env model logs =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        (manageMealSlotsButton env
            :: List.map (slotView env model) (visibleSlotSections model.prefs logs)
        )


manageMealSlotsButton : Env -> Element Msg
manageMealSlotsButton env =
    Button.textButtonWithAttributes env.device
        env.theme
        [ UiCommon.testId "manage-meal-slots" ]
        { tone = Button.Ghost
        , width = Button.FullWidth
        , label = I18n.t env.language TidDiaryManageMealSlots
        , onPress = MealSlotsClicked
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing = Nothing
        }


{-| The loaded page's section rules, shared by the view and its property test:

  - `PrefsLoaded`: every enabled slot, plus any disabled slot with logs, in
    `MealSlot.all` order.
  - `PrefsLoading`/`PrefsFailed`: only slots with logs.
  - The unslotted `Nothing` section comes last when it has logs.

Each `MealSlot` appears at most once.

-}
visibleSlotSections : PrefsState -> List FoodLog -> List SlotSection
visibleSlotSections prefsState logs =
    let
        section : Maybe MealSlot -> SlotSection
        section slot =
            { slot = slot, logs = FoodLog.logsForSlot slot logs }

        unslotted : SlotSection
        unslotted =
            section Nothing
    in
    (MealSlot.all |> List.map (Just >> section) |> List.filter (shouldShowSection prefsState))
        ++ (if List.isEmpty unslotted.logs then
                []

            else
                [ unslotted ]
           )


shouldShowSection : PrefsState -> SlotSection -> Bool
shouldShowSection prefsState section =
    not (List.isEmpty section.logs)
        || (case ( section.slot, prefsState ) of
                ( Just slot, PrefsLoaded prefs ) ->
                    DiaryPrefs.isEnabled slot prefs

                _ ->
                    False
           )


slotView : Env -> Model -> SlotSection -> Element Msg
slotView env model section =
    let
        totals : MacroTotals
        totals =
            Nutrition.macroTotals section.logs

        body : List (Element Msg)
        body =
            case section.slot of
                Just slot ->
                    (if List.isEmpty section.logs then
                        [ emptySlotView env model slot ]

                     else
                        List.map (logRow env) section.logs
                    )
                        ++ [ Surface.hairline env.theme
                           , Button.textButton env.device
                                env.theme
                                { tone = Button.Ghost
                                , width = Button.FullWidth
                                , label = I18n.t env.language TidDiaryAddFood
                                , onPress = AddFoodClicked slot
                                , submitState = Nothing
                                , submittingLabel = Nothing
                                , trailing = Nothing
                                }
                           ]

                Nothing ->
                    List.map (logRow env) section.logs
    in
    mealSlotCard env
        section.slot
        (mealSlotHeader env model.macroMode section totals)
        (Surface.hairline env.theme :: body)


emptySlotView : Env -> Model -> MealSlot -> Element Msg
emptySlotView env model slot =
    case latestSlotSourceFor model.currentDate slot model.latestSlots of
        Just source ->
            let
                isLogging : Bool
                isLogging =
                    case model.copyState of
                        Copying copyingSlot ->
                            copyingSlot == source.slot

                        _ ->
                            False
            in
            emptySlotBody
                (Button.textButton env.device
                    env.theme
                    { tone = Button.Ghost
                    , width = Button.FullWidth
                    , label = logLatestLabel env.language source
                    , onPress = CopyLatestClicked source
                    , submitState = Just (Button.submittingOrIdle isLogging)
                    , submittingLabel = Just (I18n.t env.language TidDiaryLogging)
                    , trailing = Nothing
                    }
                )

        Nothing ->
            emptySlotBody
                (Button.textButton env.device
                    env.theme
                    { tone = Button.Ghost
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidDiaryNoItems
                    , onPress = SlotNoOp
                    , submitState = Just Button.Disabled
                    , submittingLabel = Nothing
                    , trailing = Nothing
                    }
                )


emptySlotBody : Element Msg -> Element Msg
emptySlotBody content =
    Element.el [ Element.width Element.fill, Element.padding DesignTokens.space12 ] content


logLatestLabel : Language -> LatestSlotSource -> String
logLatestLabel language source =
    I18n.t language (TidDiaryLogLatestFrom (LocalDate.display language source.sourceDate))


mealSlotHeader : Env -> MacroMode -> SlotSection -> MacroTotals -> Element Msg
mealSlotHeader env macroMode section totals =
    let
        sectionKcal : Float
        sectionKcal =
            section.logs |> List.map (.nutrients >> Nutrition.caloriesFrom) |> List.sum
    in
    Element.row
        [ Element.width Element.fill
        , Element.padding DesignTokens.space12
        , Element.spacing DesignTokens.space12
        ]
        [ Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
            [ Typography.sectionTitle env.theme (sectionTitle env.language section.slot)
            , Input.button []
                { onPress = Just MacroModeToggled
                , label =
                    Typography.mutedCaption env.theme (macroSummary env.language macroMode totals)
                }
            ]
        , Typography.mutedCaption env.theme
            (I18n.t env.language (TidDiaryKcal (String.fromInt (round sectionKcal))))
        ]


sectionTitle : Language -> Maybe MealSlot -> String
sectionTitle language maybeSlot =
    case maybeSlot of
        Just slot ->
            MealSlot.label language slot

        Nothing ->
            I18n.t language TidDiaryOther


mealSlotCard : Env -> Maybe MealSlot -> Element Msg -> List (Element Msg) -> Element Msg
mealSlotCard env maybeSlot header bodyChildren =
    case maybeSlot of
        Nothing ->
            Surface.section env.theme
                { header = Just header, body = bodyChildren, footer = Nothing }

        Just slot ->
            Element.el [ Element.width Element.fill, UiCommon.testId "meal-slot-card" ]
                (Surface.heroCard env.theme
                    { header = header
                    , body = bodyChildren
                    , mediaHeader =
                        Just
                            { height = DesignTokens.heroHeaderHeight
                            , backgroundAttrs = mealSlotBackground slot
                            , fade = True
                            , contentPadding =
                                { top = DesignTokens.heroHeaderPaddingTop
                                , right = mealSlotHorizontalPadding env.device
                                , bottom = DesignTokens.heroHeaderPaddingBottom
                                , left = mealSlotHorizontalPadding env.device
                                }
                            }
                    }
                )


mealSlotHorizontalPadding : Device -> Int
mealSlotHorizontalPadding device =
    if UiCommon.isSmall device then
        DesignTokens.heroHeaderPaddingXSmall

    else
        DesignTokens.heroHeaderPaddingXWide


mealSlotBackground : MealSlot -> List (Element.Attribute msg)
mealSlotBackground slot =
    let
        image : { url : String, focusX : String }
        image =
            mealSlotImage slot
    in
    [ Element.htmlAttribute
        (Html.Attributes.style "background-image" ("url(\"" ++ image.url ++ "\")"))
    , Element.htmlAttribute (Html.Attributes.style "background-size" "max(100%, 1120px) auto")
    , Element.htmlAttribute (Html.Attributes.style "background-position" (image.focusX ++ " top"))
    , Element.htmlAttribute (Html.Attributes.style "background-repeat" "no-repeat")
    ]


mealSlotImage : MealSlot -> { url : String, focusX : String }
mealSlotImage slot =
    case slot of
        Breakfast ->
            { url = "/assets/breakfast.png", focusX = "13%" }

        Lunch ->
            { url = "/assets/lunch.png", focusX = "50%" }

        Dinner ->
            { url = "/assets/dinner.png", focusX = "47%" }

        Snack ->
            { url = "/assets/snacks.png", focusX = "82%" }

        LateNightSnack ->
            { url = "/assets/late-night-snack.png", focusX = "73%" }


macroSummary : Language -> MacroMode -> MacroTotals -> String
macroSummary language mode totals =
    case mode of
        Grams ->
            I18n.t language
                (TidDiaryMacroSummaryGrams (Number.toFixedTrimmed 2 totals.carbs)
                    (Number.toFixedTrimmed 2 totals.protein)
                    (Number.toFixedTrimmed 2 totals.fat)
                )

        Percent ->
            I18n.t language
                (TidDiaryMacroSummaryPercent (String.fromInt (round totals.carbsPct))
                    (String.fromInt (round totals.proteinPct))
                    (String.fromInt (round totals.fatPct))
                )


logRow : Env -> FoodLog -> Element Msg
logRow env log =
    Input.button [ Element.width Element.fill, Element.padding DesignTokens.space12 ]
        { onPress = Just (LogClicked log.id)
        , label =
            Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                [ View.Nutrients.macroDot env log.nutrients
                , Element.el [ Element.width Element.fill, UiCommon.minWidthZero ]
                    (Typography.wrappedListItemTitle env.theme (FoodLog.itemName log.item))
                , Element.row [ Element.alignRight, Element.spacing DesignTokens.space12 ]
                    [ Typography.mutedCaption env.theme
                        (Nutrition.displayQuantityText log.quantity)
                    , Typography.mutedCaption env.theme
                        (I18n.t env.language
                            (TidDiaryKcal
                                (String.fromInt (round (Nutrition.caloriesFrom log.nutrients)))
                            )
                        )
                    ]
                ]
        }

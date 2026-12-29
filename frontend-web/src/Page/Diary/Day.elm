module Page.Diary.Day exposing
    ( CelebrationState(..)
    , CopyRefresh(..)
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
    , ProteinProgress
    , SlotSection
    , asMain
    , calorieFraction
    , contentView
    , currentLogs
    , init
    , isBusy
    , macroColor
    , prefsForView
    , reachedProteinGoal
    , skeletonSlots
    , skeletonView
    , summaryMacros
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
import Process
import Task
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env as Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Level as Level exposing (Level)
import Ui.Ringo as Ringo
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme as Theme exposing (Theme)
import Ui.Typography as Typography
import View.ApiProblem as ApiProblem
import View.Nutrients



-- MODEL


type MacroMode
    = Grams
    | Percent


{-| The one-shot protein celebration is session-local: it starts uncelebrated,
shows once, then stays done for the life of this diary model.
-}
type CelebrationState
    = NotCelebrated
    | Showing
    | Done


{-| The protein value and its goal at one point in time. Compared before and
after a completed user action to detect a goal crossing.
-}
type alias ProteinProgress =
    { value : Float, goal : Float }


type DiaryState
    = Loading LoadingState
    | Loaded LoadedState
      -- Keeps the half that did load: logs and goal answer in either order, and a
      -- success must not put the day back to loading when the other has failed.
    | Failed LoadingState Client.ApiError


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
    , celebration : CelebrationState
    }


{-| Prefs are independent of the diary fetch: a failed preference request must
not turn the page into a diary error or leave the skeleton up forever. Only
`PrefsLoading` is pending; `PrefsLoaded` supplies the enabled slots and
`PrefsFailed` falls back to log-only sections.
-}
type PrefsState
    = PrefsLoading
    | PrefsLoaded DiaryPrefs
    | PrefsFailed Client.ApiError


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
    | CopyFailed Client.ApiError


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
      , celebration = NotCelebrated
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
    | SearchClicked
    | LogClicked String
    | MealSlotsClicked
    | TodayChanged LocalDate
    | CelebrationEnded
    | RetryClicked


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
                        let
                            ( nextModel, cmd ) =
                                applyCompletedLogs requestDate
                                    model
                                    (applyLogsLoaded requestDate logs model.diary)
                        in
                        ( nextModel, cmd, NoOp )

                    Err error ->
                        failure (\load -> { load | logs = Nothing }) requestDate error model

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
                        failure (\load -> { load | goal = Nothing }) requestDate error model

        PrefsReceived result ->
            case result of
                Ok prefs ->
                    ( { model | prefs = PrefsLoaded prefs }, Cmd.none, NoOp )

                Err error ->
                    Client.failure
                        { noOp = NoOp
                        , sessionExpired = SessionExpired
                        , applyError =
                            \_ current ->
                                { current | prefs = PrefsFailed error }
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
                                let
                                    settled : Model
                                    settled =
                                        { model
                                            | copyState = CopyIdle
                                            , latestSlots =
                                                removeLatestSlotSource requestDate
                                                    (copiedSlotFromState model.copyState)
                                                    model.latestSlots
                                        }

                                    ( nextModel, cmd ) =
                                        applyCompletedLogs requestDate settled diary
                                in
                                ( nextModel, cmd, LogsCopied requestDate DiaryUpdated )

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
                            ( { model | copyState = CopyFailed error }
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

        SearchClicked ->
            ( model, Cmd.none, Navigate (FoodSearch (Just model.currentDate) Nothing) )

        LogClicked id ->
            ( model
            , Cmd.none
            , Navigate (FoodLogEntry id (Just model.currentDate) model.calendarMonth)
            )

        MealSlotsClicked ->
            ( model, Cmd.none, Navigate DiarySettings )

        TodayChanged today ->
            ( { model | today = today }, Cmd.none, NoOp )

        CelebrationEnded ->
            if model.celebration == Showing then
                ( { model | celebration = Done }, Cmd.none, NoOp )

            else
                ( model, Cmd.none, NoOp )

        RetryClicked ->
            ( { model
                | diary = loadingState model.currentDate
                , latestSlots = LatestSlotsLoading
                , copyState = CopyIdle
                , prefs = prefsForRetry model.prefs
              }
            , Cmd.none
            , RequestDiaryData
            )


prefsForRetry : PrefsState -> PrefsState
prefsForRetry prefs =
    case prefs of
        PrefsFailed _ ->
            PrefsLoading

        PrefsLoading ->
            prefs

        PrefsLoaded _ ->
            prefs


{-| After a user action updates a day that was already loaded, celebrate the
first protein goal crossing of the session. Initial loads, reloads, past days,
goal changes and repeat crossings never reach this branch.
-}
applyCompletedLogs : LocalDate -> Model -> DiaryState -> ( Model, Cmd Msg )
applyCompletedLogs requestDate model nextDiary =
    let
        crossed : Bool
        crossed =
            case ( proteinProgress model.diary, proteinProgress nextDiary ) of
                ( Just before, Just after ) ->
                    reachedProteinGoal before after

                _ ->
                    False

        celebrate : Bool
        celebrate =
            LocalDate.equals requestDate model.today
                && model.celebration
                == NotCelebrated
                && crossed
    in
    if celebrate then
        ( { model | diary = nextDiary, celebration = Showing }
        , Process.sleep 2000 |> Task.perform (\_ -> CelebrationEnded)
        )

    else
        ( { model | diary = nextDiary }, Cmd.none )


proteinProgress : DiaryState -> Maybe ProteinProgress
proteinProgress diary =
    case diary of
        Loaded loaded ->
            Just
                { value = Nutrition.macroTotals loaded.logs |> .protein
                , goal = loaded.goal.targets.proteinTargetG
                }

        Loading _ ->
            Nothing

        Failed _ _ ->
            Nothing


{-| A protein goal is reached when the value moves from below the goal to at
or above it. A missing goal (zero) is never reached, and a value that was
already at the goal is not a new crossing.
-}
reachedProteinGoal : ProteinProgress -> ProteinProgress -> Bool
reachedProteinGoal before after =
    isFiniteProgress before
        && isFiniteProgress after
        && after.goal
        > 0
        && Level.level { value = before.value, target = before.goal }
        /= Level.Met
        && Level.level { value = after.value, target = after.goal }
        == Level.Met


isFiniteProgress : ProteinProgress -> Bool
isFiniteProgress progress =
    not (isNaN progress.value)
        && not (isInfinite progress.value)
        && not (isNaN progress.goal)
        && not (isInfinite progress.goal)


failure :
    (LoadingState -> LoadingState)
    -> LocalDate
    -> Client.ApiError
    -> Model
    -> ( Model, Cmd Msg, OutMsg )
failure withoutFailedHalf requestDate error =
    Client.failure
        { noOp = NoOp
        , sessionExpired = SessionExpired
        , applyError =
            \_ model ->
                { model
                    | diary =
                        Failed (withoutFailedHalf (partialLoad requestDate model.diary)) error
                }
        }
        error


partialLoad : LocalDate -> DiaryState -> LoadingState
partialLoad date diary =
    case diary of
        Loading load ->
            { load | date = date }

        Loaded loaded ->
            { date = date, logs = Just loaded.logs, goal = Just loaded.goal }

        Failed load _ ->
            { load | date = date }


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

        Failed load error ->
            recoverOrStayFailed error { load | date = requestDate, logs = Just filteredLogs }


applyGoalLoaded : LocalDate -> GoalSnapshot -> DiaryState -> DiaryState
applyGoalLoaded requestDate snapshot diary =
    case diary of
        Loading loading ->
            toLoadedOrLoading { loading | date = requestDate, goal = Just snapshot }

        Loaded loaded ->
            toLoadedOrLoading { date = requestDate, logs = Just loaded.logs, goal = Just snapshot }

        Failed load error ->
            recoverOrStayFailed error { load | date = requestDate, goal = Just snapshot }


recoverOrStayFailed : Client.ApiError -> LoadingState -> DiaryState
recoverOrStayFailed error load =
    case toLoadedOrLoading load of
        Loading _ ->
            Failed load error

        recovered ->
            recovered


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
    Element.column
        [ Element.width Element.fill
        , Element.height Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ dayView env model
        , Button.floatingButton env.device
            env.theme
            { icon = Icon.Search
            , title = I18n.t env.language TidNavSearchFoods
            , onPress = SearchClicked
            , testId = "diary-search"
            }
        ]


dayView : Env -> Model -> Element Msg
dayView env model =
    let
        logs : List FoodLog
        logs =
            diaryLogs model.currentDate model.diary

        fallbackViews : List (Element Msg)
        fallbackViews =
            copyErrorView env model.copyState ++ [ logGroupsView env model logs ]

        prefsWarning : List (Element Msg)
        prefsWarning =
            case model.prefs of
                PrefsFailed error ->
                    [ Feedback.warningBanner env.theme (Client.displayError env.language error) ]

                PrefsLoading ->
                    []

                PrefsLoaded _ ->
                    []
    in
    case model.diary of
        Failed { date } error ->
            if LocalDate.equals date model.currentDate then
                Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                    [ failedDateHeader env model
                    , Feedback.errorRetry env.theme
                        env.language
                        env.device
                        { message = Client.displayError env.language error
                        , pose = ApiProblem.pose error
                        , title = ApiProblem.title env.language error
                        , onRetry = RetryClicked
                        }
                    , manageMealSlotsButton env
                    ]

            else
                Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                    (failedDateHeader env model :: fallbackViews)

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
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.testId "diary-date-card"
        ]
        [ headerView env model
        , summaryCard env model
        , summaryActions env
        ]


{-| A failed diary has no trustworthy totals, so it keeps the date header and
drops the summary card rather than showing a made-up zero day.
-}
failedDateHeader : Env -> Model -> Element Msg
failedDateHeader env model =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.testId "diary-date-card"
        ]
        [ headerView env model ]


headerView : Env -> Model -> Element Msg
headerView env model =
    let
        displayedDate : String
        displayedDate =
            LocalDate.display env.language model.currentDate

        canGoNext : Bool
        canGoNext =
            LocalDate.compare model.currentDate model.today == LT

        previousButton : Element Msg
        previousButton =
            Button.iconButtonWithAttributes env.device
                env.theme
                [ UiCommon.testId "diary-prev-day" ]
                { icon = Icon.ChevronLeft
                , title = I18n.t env.language TidDiaryPreviousDay
                , onPress = Just PreviousDayClicked
                , tone = Button.Primary
                }

        calendarButton : Element Msg
        calendarButton =
            Button.iconButtonWithAttributes env.device
                env.theme
                [ UiCommon.testId "open-calendar"
                , Element.htmlAttribute
                    (Html.Attributes.title (I18n.t env.language TidDiaryOpenCalendar))
                , Element.htmlAttribute
                    (Html.Attributes.attribute "aria-label"
                        (I18n.t env.language (TidDiaryOpenCalendarFor displayedDate))
                    )
                ]
                { icon = Icon.Calendar
                , title = ""
                , onPress = Just CalendarClicked
                , tone = Button.Primary
                }

        nextButton : Element Msg
        nextButton =
            if canGoNext then
                Button.iconButtonWithAttributes env.device
                    env.theme
                    [ UiCommon.testId "diary-next-day" ]
                    { icon = Icon.ChevronRight
                    , title = I18n.t env.language TidDiaryNextDay
                    , onPress = Just NextDayClicked
                    , tone = Button.Primary
                    }

            else
                Button.iconButtonWithAttributes env.device
                    env.theme
                    [ UiCommon.testId "diary-next-day"
                    , Element.htmlAttribute
                        (Html.Attributes.title (I18n.t env.language TidDiaryNextDay))
                    , Element.htmlAttribute
                        (Html.Attributes.attribute "aria-label"
                            (I18n.t env.language TidDiaryNextDay)
                        )
                    , Element.htmlAttribute (Html.Attributes.attribute "aria-disabled" "true")
                    ]
                    { icon = Icon.ChevronRight
                    , title = ""
                    , onPress = Nothing
                    , tone = Button.Primary
                    }

        titleBlock : Element Msg
        titleBlock =
            Element.column
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space4
                , UiCommon.minWidthZero
                ]
                [ Typography.eyebrow env.theme
                    (String.toUpper (longDate env.language model.currentDate))
                , responsivePageTitle env
                    (if LocalDate.equals model.currentDate model.today then
                        I18n.t env.language TidDiaryToday

                     else
                        shortDate env.language model.currentDate
                    )
                ]
    in
    if dateNavigationInline env then
        Element.row
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space12
            , Element.centerY
            , UiCommon.minWidthZero
            ]
            [ titleBlock
            , Element.row [ Element.spacing DesignTokens.space8 ]
                [ previousButton, calendarButton, nextButton ]
            ]

    else
        Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ titleBlock
            , Element.row [ Element.spacing DesignTokens.space8 ]
                [ previousButton, calendarButton, nextButton ]
            ]


{-| The chrome bar owns the Phone h1, so the diary header drops to h2 there
while keeping the 34px page-title look. Desktop has no bar title and keeps h1.
-}
responsivePageTitle : Env -> String -> Element Msg
responsivePageTitle env title =
    if UiCommon.isSmall env.device then
        Typography.secondaryPageTitle env.theme title

    else
        Typography.pageTitle env.theme title


{-| "MONDAY, DECEMBER 21": the localised weekday, then the long month and day.
The year is dropped because the page title already says which day this is.
-}
longDate : Language -> LocalDate -> String
longDate language date =
    let
        parts : { year : Int, month : Int, day : Int }
        parts =
            dateParts date

        monthName : String
        monthName =
            Calendar.monthLabel language (Calendar.monthKey date)
                |> String.replace (" " ++ String.fromInt parts.year) ""
    in
    weekdayName language (weekdayIndex parts.year parts.month parts.day)
        ++ ", "
        ++ monthName
        ++ " "
        ++ String.fromInt parts.day


{-| "Jul 20": the short month and day, used as the page title away from today.
-}
shortDate : Language -> LocalDate -> String
shortDate language date =
    LocalDate.display language date
        |> String.replace (", " ++ String.fromInt (dateParts date).year) ""


dateParts : LocalDate -> { year : Int, month : Int, day : Int }
dateParts date =
    case String.split "-" (LocalDate.format date) of
        [ year, month, day ] ->
            { year = Maybe.withDefault 0 (String.toInt year)
            , month = Maybe.withDefault 0 (String.toInt month)
            , day = Maybe.withDefault 0 (String.toInt day)
            }

        _ ->
            { year = 0, month = 0, day = 0 }


{-| Sakamoto's day-of-week: 0 is Sunday, matching the calendar grid.
-}
weekdayIndex : Int -> Int -> Int -> Int
weekdayIndex year month day =
    let
        offsets : List Int
        offsets =
            [ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 ]

        offset : Int
        offset =
            offsets |> List.drop (month - 1) |> List.head |> Maybe.withDefault 0

        adjustedYear : Int
        adjustedYear =
            if month < 3 then
                year - 1

            else
                year
    in
    modBy 7
        (adjustedYear
            + adjustedYear
            // 4
            - adjustedYear
            // 100
            + adjustedYear
            // 400
            + offset
            + day
        )


weekdayName : Language -> Int -> String
weekdayName language index =
    case modBy 7 index of
        0 ->
            I18n.t language TidDateWeekdaySunday

        1 ->
            I18n.t language TidDateWeekdayMonday

        2 ->
            I18n.t language TidDateWeekdayTuesday

        3 ->
            I18n.t language TidDateWeekdayWednesday

        4 ->
            I18n.t language TidDateWeekdayThursday

        5 ->
            I18n.t language TidDateWeekdayFriday

        _ ->
            I18n.t language TidDateWeekdaySaturday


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


{-| The spec's 900 px summary breakpoint is not in `Env`, so the row is kept
for the desktop classes only and tablets stack with phones.
-}
summaryWide : Env -> Bool
summaryWide env =
    case env.device.class of
        Element.Desktop ->
            True

        Element.BigDesktop ->
            True

        Element.Tablet ->
            False

        Element.Phone ->
            False


{-| The mascot stage shrinks on phones, where the summary card only has the
page gutter and its own padding to work with. Narrow phones (under 360px) get
the compact stage so the plate and the macro legend still fit side by side.
-}
summaryPlateSize : Env -> Int
summaryPlateSize env =
    if env.viewport == Env.NarrowViewport then
        96

    else if UiCommon.isSmall env.device then
        136

    else
        168


summaryRingoSize : Env -> Int
summaryRingoSize env =
    if env.viewport == Env.NarrowViewport then
        88

    else if UiCommon.isSmall env.device then
        120

    else
        156


{-| The phone row tightens its gap too, since every pixel left over belongs to
the macro legend.
-}
summaryStackedSpacing : Env -> Int
summaryStackedSpacing env =
    if UiCommon.isSmall env.device then
        DesignTokens.space12

    else
        DesignTokens.space16


{-| Ringo shows one mood at a time: calories decide, and protein only counts
from 50% of the calorie target up to the over band, where he is otherwise
mid-meal. The moods are for today, because an older low day may just be one
that was never fully logged.
-}
restingPose :
    { isToday : Bool, targets : GoalTargets, protein : Float }
    -> Level.CalorieStatus
    -> Ringo.Pose
restingPose { isToday, targets, protein } status =
    let
        calmPose : Ringo.Pose
        calmPose =
            if
                Level.level { value = protein, target = targets.proteinTargetG }
                    == Level.Met
            then
                Ringo.Strong

            else
                Ringo.Eating
    in
    case status of
        Level.Over _ overKcal ->
            if Level.isStuffed overKcal then
                Ringo.Stuffed

            else
                Ringo.Idle

        Level.OnTarget ->
            if isToday then
                calmPose

            else
                Ringo.Idle

        Level.Under calorieLevel remaining ->
            -- A missing target also classifies as `Under Far 0`; it is not hunger.
            if not isToday || remaining <= 0 then
                Ringo.Idle

            else if calorieLevel == Level.Far then
                Ringo.Hungry

            else
                calmPose


{-| One summary card: the calories block, Ringo on his plate and the macro
legend. The card's own text states every number; Ringo is decorative.
-}
summaryCard : Env -> Model -> Element Msg
summaryCard env model =
    let
        theme : Theme
        theme =
            env.theme

        logs : List FoodLog
        logs =
            diaryLogs model.currentDate model.diary

        summary : List NutrientAmount
        summary =
            Nutrition.totalsFromLogs logs

        targets : GoalTargets
        targets =
            Maybe.withDefault loadingGoalTargets
                (loadedGoalTargets model.currentDate model.diary)

        calories : Float
        calories =
            Nutrition.caloriesFrom summary

        target : Float
        target =
            targets.calorieTarget

        status : Level.CalorieStatus
        status =
            Level.calorieStatus calories target

        overKcal : Float
        overKcal =
            overKcalFrom status

        macros : { fat : Float, protein : Float, carbs : Float }
        macros =
            summaryMacros targets summary

        pose : Ringo.Pose
        pose =
            if model.celebration == Showing then
                Ringo.Celebrate

            else
                restingPose
                    { isToday = LocalDate.equals model.currentDate model.today
                    , targets = targets
                    , protein = Nutrition.macroTotals logs |> .protein
                    }
                    status

        ringo : Element Msg
        ringo =
            Ringo.view theme
                (Ringo.config pose (summaryRingoSize env)
                    |> Ringo.withRing (Ringo.Macros macros)
                    |> Ringo.withBody (Ringo.Fat (Level.ringoFat overKcal))
                )

        plate : Element Msg
        plate =
            Element.el
                [ UiCommon.testId "ringo-plate"
                , UiCommon.dataAttribute "data-size"
                    (String.fromInt (summaryPlateSize env))
                ]
                (Surface.plate (summaryPlateSize env) ringo)

        body : Element Msg
        body =
            if summaryWide env then
                Element.row
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space16
                    , Element.centerY
                    , UiCommon.dataAttribute "data-summary-layout" "row"
                    ]
                    [ caloriesBlock env calories target status
                    , plate
                    , macroLegend env model.macroMode targets summary
                    ]

            else
                Element.column
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space16
                    , UiCommon.dataAttribute "data-summary-layout" "stacked"
                    ]
                    [ caloriesBlock env calories target status
                    , Element.row
                        [ Element.width Element.fill
                        , Element.spacing (summaryStackedSpacing env)
                        , Element.centerY
                        , UiCommon.dataAttribute "data-summary-stacked-row" "plate-legend"
                        ]
                        [ plate, macroLegend env model.macroMode targets summary ]
                    ]
    in
    Element.el [ Element.width Element.fill, UiCommon.testId "diary-summary" ]
        (Surface.card theme
            [ body
            , celebrationStatus env model.celebration
            ]
        )


overKcalFrom : Level.CalorieStatus -> Float
overKcalFrom status =
    case status of
        Level.Over _ over ->
            over

        _ ->
            0


caloriesBlock : Env -> Float -> Float -> Level.CalorieStatus -> Element Msg
caloriesBlock env calories target status =
    let
        theme : Theme
        theme =
            env.theme

        targetLine : List (Element Msg)
        targetLine =
            if target > 0 then
                [ Element.el [ Typography.body, Font.color theme.muted ]
                    (Element.text
                        (I18n.t env.language (TidDiaryOfKcal (formatWhole target)))
                    )
                ]

            else
                []

        numeral : Element Msg
        numeral =
            Typography.heroNumeral theme (formatWhole calories)

        statusLine : Element Msg
        statusLine =
            if target > 0 then
                calorieStatusLine env status

            else
                Element.none

        summaryRow : Element Msg
        summaryRow =
            if summaryWide env then
                Element.column
                    [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                    [ numeral
                    , Element.wrappedRow
                        [ Element.width Element.fill
                        , Element.spacingXY DesignTokens.space12 DesignTokens.space4
                        , UiCommon.testId "calorie-target-status"
                        ]
                        (targetLine ++ [ statusLine ])
                    ]

            else
                Element.column
                    [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                    [ Element.row
                        [ Element.spacing DesignTokens.space8
                        , Element.centerY
                        , UiCommon.minWidthZero
                        ]
                        (numeral :: targetLine)
                    , Element.el [ Element.alignRight ] statusLine
                    ]
    in
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , UiCommon.minWidthZero
        ]
        [ Typography.eyebrow theme (I18n.t env.language TidDiaryCalories)
        , summaryRow
        , calorieBar env status calories target
        ]


onTargetSize : Int
onTargetSize =
    18


calorieStatusLine : Env -> Level.CalorieStatus -> Element Msg
calorieStatusLine env status =
    let
        theme : Theme
        theme =
            env.theme

        withUnit : Element.Color -> String -> String -> Element Msg
        withUnit color value unit =
            Element.row [ Element.spacing DesignTokens.space4, Element.centerY ]
                [ Element.el
                    (Typography.numeral Typography.sizeSecondaryNumeral
                        ++ [ Font.bold
                           , Font.color color
                           ]
                    )
                    (Element.text value)
                , Element.el [ Typography.body, Font.color color ]
                    (Element.text (" " ++ unit))
                ]
    in
    case status of
        Level.Under _ remaining ->
            withUnit theme.accentInk
                (formatWhole remaining)
                (I18n.t env.language TidDiaryKcalLeftUnit)

        Level.OnTarget ->
            Element.el
                [ Font.size onTargetSize, Font.semiBold, Font.color theme.accentInk ]
                (Element.text (I18n.t env.language TidDiaryOnTarget))

        Level.Over _ over ->
            withUnit theme.overText
                (formatWhole over)
                (I18n.t env.language TidDiaryKcalOverUnit)


{-| The eaten-over-target fraction, clamped to 0...1. A missing target has no
width.
-}
calorieFraction : Float -> Float -> Float
calorieFraction calories target =
    if target > 0 && not (isNaN calories) && not (isInfinite calories) then
        clamp 0 1 (calories / target)

    else
        0


type alias CalorieBarStyle =
    { color : Element.Color, name : String }


calorieBar : Env -> Level.CalorieStatus -> Float -> Float -> Element Msg
calorieBar env status calories target =
    let
        theme : Theme
        theme =
            env.theme

        fraction : Float
        fraction =
            calorieFraction calories target

        style : CalorieBarStyle
        style =
            calorieBarStyle theme status

        filled : Int
        filled =
            round (fraction * 1000)

        fill : Element Msg
        fill =
            if filled <= 0 then
                Element.none

            else
                Element.el
                    [ Element.height Element.fill
                    , Element.width (Element.fillPortion filled)
                    , Background.color style.color
                    , Border.rounded DesignTokens.radiusPill
                    , UiCommon.testId "calorie-bar-fill"
                    ]
                    Element.none

        rest : List (Element Msg)
        rest =
            if filled >= 1000 then
                []

            else
                [ Element.el
                    [ Element.width (Element.fillPortion (1000 - filled)) ]
                    Element.none
                ]
    in
    Element.row
        [ Element.width Element.fill
        , Element.height (Element.px 12)
        , Background.color theme.track
        , Border.rounded DesignTokens.radiusPill
        , Element.clip
        , UiCommon.testId "calorie-bar"
        , UiCommon.dataAttribute "data-fill" style.name
        , UiCommon.dataAttribute "data-width" (String.fromFloat fraction)
        ]
        (fill :: rest)


calorieBarStyle : Theme -> Level.CalorieStatus -> CalorieBarStyle
calorieBarStyle theme status =
    case status of
        Level.Under levelValue _ ->
            { color = Level.fill theme levelValue, name = levelName levelValue }

        Level.OnTarget ->
            { color = theme.levelMet, name = "levelMet" }

        Level.Over band _ ->
            case band of
                1 ->
                    { color = theme.over1, name = "over1" }

                2 ->
                    { color = theme.over2, name = "over2" }

                _ ->
                    { color = theme.over3, name = "over3" }


levelName : Level -> String
levelName levelValue =
    case levelValue of
        Level.Far ->
            "levelFar"

        Level.Mid ->
            "levelMid"

        Level.Almost ->
            "levelAlmost"

        Level.Met ->
            "levelMet"


{-| Ringo's three macro fractions: each value over its target, clamped to
0...1. A macro with no target is 0.
-}
summaryMacros :
    GoalTargets
    -> List NutrientAmount
    -> { fat : Float, protein : Float, carbs : Float }
summaryMacros targets summary =
    { fat = macroFraction (summaryAmount "FAT_G" summary) targets.fatTargetG
    , protein = macroFraction (summaryAmount "PROTEIN_G" summary) targets.proteinTargetG
    , carbs = macroFraction (summaryAmount "CARBS_G" summary) targets.carbsTargetG
    }


macroFraction : Float -> Float -> Float
macroFraction value target =
    if target > 0 then
        clamp 0 1 (value / target)

    else
        0


macroColor : Theme -> Nutrition.Macro -> Element.Color
macroColor theme macro =
    case macro of
        Nutrition.Protein ->
            theme.protein

        Nutrition.Carbs ->
            theme.carbs

        Nutrition.Fat ->
            theme.fat


macroLegend :
    Env
    -> MacroMode
    -> GoalTargets
    -> List NutrientAmount
    -> Element Msg
macroLegend env mode targets summary =
    let
        theme : Theme
        theme =
            env.theme

        width : Element.Length
        width =
            if summaryWide env then
                Element.px 190

            else
                Element.fill
    in
    Element.column
        [ Element.width width
        , Element.spacing DesignTokens.space8
        , UiCommon.testId "macro-legend"
        ]
        [ Element.row [ Element.width Element.fill, Element.centerY ]
            [ Typography.eyebrow theme (I18n.t env.language TidDiaryMacros)
            , Element.el [ Element.alignRight ] (macroModeToggle env mode)
            ]
        , macroLegendRow env
            mode
            Nutrition.Protein
            (I18n.t env.language TidNutrientProtein)
            (summaryAmount "PROTEIN_G" summary)
            targets.proteinTargetG
        , macroLegendRow env
            mode
            Nutrition.Carbs
            (I18n.t env.language TidDiaryCarbs)
            (summaryAmount "CARBS_G" summary)
            targets.carbsTargetG
        , macroLegendRow env
            mode
            Nutrition.Fat
            (I18n.t env.language TidNutrientFat)
            (summaryAmount "FAT_G" summary)
            targets.fatTargetG
        ]


macroModeToggle : Env -> MacroMode -> Element Msg
macroModeToggle env mode =
    Input.button
        [ Element.height (Element.px DesignTokens.minimumTargetSize)
        , Element.paddingEach
            { top = 0
            , right = DesignTokens.space8
            , bottom = 0
            , left = DesignTokens.space8
            }
        , Border.width 1
        , Border.color env.theme.divider
        , Border.rounded DesignTokens.radiusPill
        , UiCommon.hoverEffect env.device
            [ Background.color env.theme.accentSoft ]
        , UiCommon.testId "macro-mode-toggle"
        ]
        { onPress = Just MacroModeToggled
        , label =
            Element.el
                [ Font.size Typography.sizeEyebrow
                , Font.semiBold
                , Font.color env.theme.accentInk
                , Element.centerX
                , Element.centerY
                ]
                (Element.text
                    (case mode of
                        Grams ->
                            I18n.t env.language TidDiaryMacroModeGrams

                        Percent ->
                            I18n.t env.language TidDiaryMacroModePercent
                    )
                )
        }


macroLegendRow :
    Env
    -> MacroMode
    -> Nutrition.Macro
    -> String
    -> Float
    -> Float
    -> Element Msg
macroLegendRow env mode macro label value target =
    let
        theme : Theme
        theme =
            env.theme

        valueNodes : List (Element Msg)
        valueNodes =
            if mode == Percent && target > 0 then
                [ macroValue theme
                    (String.fromInt (round (value / target * 100)) ++ "%")
                ]

            else
                macroValue theme (formatWhole value)
                    :: (if target > 0 then
                            [ Element.el
                                [ Font.size Typography.sizeSecondary
                                , Font.color theme.muted
                                ]
                                (Element.text (" / " ++ formatWhole target ++ " g"))
                            ]

                        else
                            [ Element.el
                                [ Font.size Typography.sizeSecondary
                                , Font.color theme.muted
                                ]
                                (Element.text " g")
                            ]
                       )
    in
    Element.row
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , Element.centerY
        , UiCommon.testId "macro-row"
        ]
        [ Element.el
            [ Element.width (Element.px 10)
            , Element.height (Element.px 10)
            , Background.color (macroColor theme macro)
            , Border.rounded DesignTokens.radiusPill
            ]
            Element.none
        , Element.el
            [ Element.width Element.fill
            , Font.size Typography.sizeSecondary
            , Font.color theme.muted
            ]
            (Element.text label)
        , Element.row [ Element.spacing 0, Element.centerY ] valueNodes
        ]


macroValue : Theme -> String -> Element msg
macroValue theme value =
    Element.el
        (Typography.numeral Typography.sizeSecondary ++ [ Font.semiBold, Font.color theme.text ])
        (Element.text value)


{-| A persistent live region: empty until the one-shot celebration starts, so
the announcement happens once and never by re-creating the region.
-}
celebrationStatus : Env -> CelebrationState -> Element Msg
celebrationStatus env celebration =
    Element.el
        [ UiCommon.dataAttribute "role" "status"
        , UiCommon.testId "celebration-status"
        , UiCommon.uiClass "ui-visually-hidden"
        ]
        (Element.text
            (if celebration == Showing then
                I18n.t env.language TidDiaryProteinGoalReached

             else
                ""
            )
        )


summaryActions : Env -> Element Msg
summaryActions env =
    Element.wrappedRow
        [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ Button.textButton env.device
            env.theme
            { tone = Button.Soft
            , width = Button.ContentWidth
            , label = I18n.t env.language TidDiaryDetails
            , onPress = DetailsClicked
            , submitState = Nothing
            , submittingLabel = Nothing
            , trailing = Nothing
            }
        , Button.textButtonWithAttributes env.device
            env.theme
            [ Element.htmlAttribute
                (Html.Attributes.title (I18n.t env.language TidDiaryEditGoals))
            , Element.htmlAttribute
                (Html.Attributes.attribute "aria-label"
                    (I18n.t env.language TidDiaryEditGoals)
                )
            ]
            { tone = Button.Soft
            , width = Button.ContentWidth
            , label = I18n.t env.language TidDiaryEditGoals
            , onPress = GoalsClicked
            , submitState = Nothing
            , submittingLabel = Nothing
            , trailing =
                Just
                    (Icon.view
                        { icon = Icon.Pencil
                        , size = 16
                        , color = env.theme.accentInk
                        }
                    )
            }
        ]


{-| The page-shaped loading body. The caller owns the single `Skeleton.busy`
wrapper so `Page.bootstrapView` and the page's own loading branch cannot nest
status regions.
-}
skeletonView : Env -> Maybe DiaryPrefs -> Element msg
skeletonView env maybePrefs =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
        [ skeletonDateCard env
        , Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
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
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.testId "diary-date-card"
        ]
        [ skeletonDateHeader env
        , skeletonSummary env
        ]


skeletonDateHeader : Env -> Element msg
skeletonDateHeader env =
    let
        theme : Theme
        theme =
            env.theme

        titleBlock : Element msg
        titleBlock =
            Element.column
                [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
                [ Skeleton.elLine theme { size = Typography.sizeEyebrow, width = Element.px 140 }
                , Skeleton.elLine theme { size = Typography.sizePageTitle, width = Element.px 180 }
                ]

        controls : Element msg
        controls =
            Element.row [ Element.spacing DesignTokens.space8 ]
                [ Skeleton.icon theme, Skeleton.icon theme, Skeleton.icon theme ]
    in
    if dateNavigationInline env then
        Element.row
            [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ titleBlock, controls ]

    else
        Element.column
            [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
            [ titleBlock, controls ]


skeletonSummary : Env -> Element msg
skeletonSummary env =
    let
        theme : Theme
        theme =
            env.theme

        calories : Element msg
        calories =
            Element.column
                [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Skeleton.elLine theme { size = Typography.sizeEyebrow, width = Element.px 80 }
                , Skeleton.elLine theme
                    { size = Typography.sizeHeroNumeral
                    , width = Element.px 160
                    }
                , Skeleton.elLine theme { size = Typography.sizeBody, width = Element.px 120 }
                , skeletonProgressBar theme 12
                ]

        plate : Element msg
        plate =
            let
                size : Int
                size =
                    summaryPlateSize env
            in
            Element.el
                [ Element.width (Element.px size)
                , Element.height (Element.px size)
                , Background.color theme.inset
                , Border.rounded
                    (if size >= 120 then
                        DesignTokens.plateRadiusLarge

                     else
                        DesignTokens.plateRadiusSmall
                    )
                , UiCommon.uiClass "ui-skeleton"
                , UiCommon.skeletonRegion
                , UiCommon.testId "ringo-plate-skeleton"
                ]
                Element.none

        legendDot : Element msg
        legendDot =
            Element.el
                [ Element.width (Element.px 10)
                , Element.height (Element.px 10)
                , Background.color theme.inset
                , Border.rounded DesignTokens.radiusPill
                , UiCommon.uiClass "ui-skeleton"
                , UiCommon.skeletonRegion
                ]
                Element.none

        legendRow : Element msg
        legendRow =
            Element.row
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space8
                , Element.centerY
                , UiCommon.testId "macro-row-skeleton"
                ]
                [ legendDot
                , Skeleton.elLine theme { size = Typography.sizeSecondary, width = Element.fill }
                , Skeleton.elLine theme { size = Typography.sizeSecondary, width = Element.px 64 }
                ]

        legend : Element msg
        legend =
            Element.column
                [ Element.width
                    (if summaryWide env then
                        Element.px 190

                     else
                        Element.fill
                    )
                , Element.spacing DesignTokens.space8
                ]
                (Skeleton.elLine theme { size = Typography.sizeEyebrow, width = Element.px 70 }
                    :: List.repeat 3 legendRow
                )

        body : Element msg
        body =
            if summaryWide env then
                Element.row
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space16
                    , Element.centerY
                    ]
                    [ calories, plate, legend ]

            else
                Element.column
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space16
                    , UiCommon.dataAttribute "data-summary-layout" "stacked"
                    ]
                    [ calories
                    , Element.row
                        [ Element.width Element.fill
                        , Element.spacing (summaryStackedSpacing env)
                        , Element.centerY
                        , UiCommon.testId "summary-skeleton-row"
                        ]
                        [ plate, legend ]
                    ]

        actions : Element msg
        actions =
            Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Skeleton.button theme, Skeleton.button theme ]
    in
    Element.el [ Element.width Element.fill ]
        (Surface.card theme
            [ body, actions ]
        )


{-| Pill-shaped skeleton bar, matching the loaded calorie progress bar rather
than the generic `barCustom` radius.
-}
skeletonProgressBar : Theme -> Int -> Element msg
skeletonProgressBar theme height =
    Element.el
        [ Element.width Element.fill
        , Element.height (Element.px height)
        , Background.color theme.inset
        , Border.rounded DesignTokens.radiusPill
        , UiCommon.uiClass "ui-skeleton"
        , UiCommon.skeletonRegion
        ]
        Element.none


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
                    , backgroundAttrs = [ Background.color env.theme.inset ]
                    , fade = Nothing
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
        [ Element.column [ Element.width Element.fill, Element.spacing 0 ]
            [ Skeleton.elLine theme { size = Typography.sizeSectionTitle, width = Element.px 100 }
            , Element.el [ Element.height (Element.px DesignTokens.minimumTargetSize) ]
                (Element.el [ Element.centerY ]
                    (Skeleton.elLine theme
                        { size = Typography.sizeCaption
                        , width = Element.px 120
                        }
                    )
                )
            ]
        , Skeleton.elLine theme { size = Typography.sizeSecondary, width = Element.px 40 }
        ]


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


copyErrorView : Env -> CopyState -> List (Element Msg)
copyErrorView env copyState =
    case copyState of
        CopyFailed error ->
            [ Feedback.errorBanner env.theme (Client.displayError env.language error) ]

        _ ->
            []


type alias SlotSection =
    { slot : Maybe MealSlot, logs : List FoodLog }


logGroupsView : Env -> Model -> List FoodLog -> Element Msg
logGroupsView env model logs =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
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
                                { tone = Button.Soft
                                , width = Button.FullWidth
                                , label = I18n.t env.language TidDiaryAddFood
                                , onPress = AddFoodClicked slot
                                , submitState = Nothing
                                , submittingLabel = Nothing
                                , trailing =
                                    Just
                                        (Icon.view
                                            { icon = Icon.Plus
                                            , size = 18
                                            , color = env.theme.accent
                                            }
                                        )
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
        theme : Theme
        theme =
            Maybe.map (mealSlotHeaderTheme env) section.slot
                |> Maybe.withDefault env.theme

        sectionKcal : Float
        sectionKcal =
            section.logs |> List.map (.nutrients >> Nutrition.caloriesFrom) |> List.sum
    in
    Element.row
        [ Element.width Element.fill
        , Element.padding DesignTokens.space12
        , Element.spacing DesignTokens.space12
        ]
        [ Element.column
            [ Element.width Element.fill, Element.spacing 0, UiCommon.minWidthZero ]
            [ Typography.sectionTitle theme (sectionTitle env.language section.slot)
            , Input.button
                [ Element.width Element.fill
                , Element.height (Element.px DesignTokens.minimumTargetSize)
                , Element.paddingEach { top = 0, right = 0, bottom = 0, left = 0 }
                , UiCommon.testId "meal-macro-mode-toggle"
                ]
                { onPress = Just MacroModeToggled
                , label =
                    Element.el [ Element.width Element.fill, Element.centerY ]
                        (Element.paragraph
                            [ Typography.caption
                            , Font.color theme.text
                            , Element.width Element.fill
                            , UiCommon.minWidthZero
                            ]
                            [ Element.text (macroSummary env.language macroMode totals) ]
                        )
                }
            ]
        , Element.el
            (Typography.numeral Typography.sizeSecondary
                ++ [ Font.semiBold
                   , Font.color theme.text
                   ]
            )
            (Element.text (I18n.t env.language (TidDiaryKcal (String.fromInt (round sectionKcal)))))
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
                            , fade = Just (mealSlotHeaderTheme env slot)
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


{-| The night pictures are dark whatever the app theme, so their header text and
fade always use the dark theme.
-}
mealSlotHeaderTheme : Env -> MealSlot -> Theme
mealSlotHeaderTheme env slot =
    case slot of
        Dinner ->
            Theme.forMode Theme.Dark

        LateNightSnack ->
            Theme.forMode Theme.Dark

        Breakfast ->
            env.theme

        Lunch ->
            env.theme

        Snack ->
            env.theme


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
                (TidDiaryMacroLineGrams (Number.toFixedTrimmed 2 totals.protein)
                    (Number.toFixedTrimmed 2 totals.carbs)
                    (Number.toFixedTrimmed 2 totals.fat)
                )

        Percent ->
            I18n.t language
                (TidDiaryMacroLinePercent (String.fromInt (round totals.proteinPct))
                    (String.fromInt (round totals.carbsPct))
                    (String.fromInt (round totals.fatPct))
                )


logRow : Env -> FoodLog -> Element Msg
logRow env log =
    Input.button [ Element.width Element.fill, Element.padding DesignTokens.space12 ]
        { onPress = Just (LogClicked log.id)
        , label =
            Element.row
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space12
                , Element.centerY
                ]
                [ View.Nutrients.macroDotSmall env log.nutrients
                , Element.el [ Element.width Element.fill, UiCommon.minWidthZero ]
                    (Element.paragraph
                        [ Element.width Element.fill
                        , UiCommon.minWidthZero
                        , Typography.body
                        , Font.semiBold
                        , Font.color env.theme.text
                        ]
                        [ Element.text (FoodLog.itemName log.item) ]
                    )
                , Element.row
                    [ Element.alignRight
                    , Element.spacing DesignTokens.space12
                    , Element.centerY
                    ]
                    [ Element.el
                        (Typography.numeral Typography.sizeCaption
                            ++ [ Font.color env.theme.muted ]
                        )
                        (Element.text (Nutrition.displayQuantityText log.quantity))
                    , Element.el
                        (Typography.numeral Typography.sizeSecondary
                            ++ [ Font.semiBold
                               , Font.color env.theme.text
                               ]
                        )
                        (Element.text
                            (I18n.t env.language
                                (TidDiaryKcal
                                    (String.fromInt (round (Nutrition.caloriesFrom log.nutrients)))
                                )
                            )
                        )
                    ]
                ]
        }

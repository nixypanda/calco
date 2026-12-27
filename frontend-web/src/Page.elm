module Page exposing
    ( DesiredPane
    , DiaryGoalResult
    , DiaryLogsResult
    , DiaryPaneId
    , InitCtx
    , LatestSlotsResult
    , Model
    , Msg(..)
    , NutrientsResult
    , OutMsg(..)
    , Pane(..)
    , PanePlan
    , PrefsResult
    , UnitsResult
    , barcodeScannerEventReceived
    , bootPaneKeys
    , bootShell
    , bootstrapView
    , chatCtxReceived
    , clearStore
    , dismissTransient
    , init
    , initPreserving
    , isBusy
    , isLoading
    , loading
    , localCtxReceived
    , modalView
    , paneKeys
    , panePlanForRoute
    , paneSubscriptions
    , photoPreviewUrls
    , reconcile
    , update
    , updateDiaryPanes
    , view
    )

import Api.Admin
import Api.ApiKeys
import Api.AssistantChat
import Api.Auth
import Api.Client
import Api.DiaryPrefs
import Api.FoodAssistant
import Api.Foods
import Api.Goals
import Api.Logs
import Api.Meals
import Api.NutritionDetails
import Component.FoodAssistant as FoodAssistantUi
import Component.Meal.Form as MealForm
import Data.AssistantChat exposing (ChatCtx)
import Data.Auth as Auth exposing (Session)
import Data.BarcodeScan exposing (ScannerEvent)
import Data.DiaryPrefs
import Data.FoodLog
import Data.Goals
import Data.ItemRef as ItemRef
import Data.LocalCtx exposing (LocalCtx)
import Data.LogSummary as LogSummary
import Data.MealSlot as MealSlot exposing (MealSlot)
import Data.Nutrition exposing (defaultCode)
import Data.Route exposing (Route(..))
import Element exposing (Element)
import I18n
import Lib.Date as LocalDate exposing (LocalDate)
import Page.AssistantChat as AssistantChat
import Page.CustomFood.Create as CustomFoodCreate
import Page.CustomFood.Edit as CustomFoodEdit
import Page.CustomFood.List as CustomFoodList
import Page.CustomFood.Show as CustomFoodShow
import Page.Diary.Calendar as DiaryCalendar
import Page.Diary.Day as DiaryDay
import Page.Diary.Settings as DiarySettings
import Page.Food.Search as FoodSearch
import Page.Food.Show as FoodShow
import Page.FoodLog.CreateAdHoc as CreateAdHocLog
import Page.FoodLog.CreateWithAi as CreateWithAiLog
import Page.FoodLog.Entry as FoodLogEntry
import Page.Goals.Settings as GoalsSettings
import Page.Library as Library
import Page.Meal.Create as MealCreate
import Page.Meal.Edit as MealEdit
import Page.Meal.List as MealList
import Page.Meal.Show as MealShow
import Page.NotFound as NotFound
import Page.NutritionDetails as NutritionDetails
import Page.Settings.ApiKeyCreate as SettingsApiKeyCreate
import Page.Settings.ApiKeys as SettingsApiKeys
import Page.Settings.Landing as SettingsLanding
import Page.Users.BootstrapSetup as BootstrapSetup
import Page.Users.CreateUser as AdminCreateUser
import Page.Users.Dashboard as AdminDashboard
import Page.Users.EditUser as AdminEditUser
import Page.Users.Login as AuthLogin
import Set exposing (Set)
import Store exposing (Store)
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Page as UiPage
import Ui.Ringo as Ringo
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Theme as Theme
import Ui.Typography as Typography
import Ui.Workspace as Workspace



-- MODEL


{-| The chat lives here and not in its pane, because a pane is dropped when the
user goes to another page, and a chat with an unsaved card must still be there on
return. `AssistantChatPane` only marks where it shows.
-}
type alias Model =
    { panes : List Pane
    , chat : AssistantChat.Model
    , waitingForToday : Bool
    , store : Store
    , nextApiKeysGeneration : Int
    }


type Pane
    = LoginPane AuthLogin.Model
    | SetupPane BootstrapSetup.Model
    | AdminPane AdminDashboard.Model
    | AdminCreateUserPane AdminCreateUser.Model
    | AdminEditUserPane String AdminEditUser.Model
    | DiaryPane DiaryPaneId DiaryDay.Model
    | DiaryCalendarPane String DiaryCalendar.Model
    | NutritionDetailsPane LocalDate NutritionDetails.Model
    | GoalsSettingsPane LocalDate GoalsSettings.Model
    | DiarySettingsPane DiarySettings.Model
    | LibraryPane Library.Model
    | SettingsLandingPane SettingsLanding.Model
    | ApiKeysPane Int SettingsApiKeys.Model
    | ApiKeyCreatePane Int SettingsApiKeyCreate.Model
    | FoodSearchPane FoodSearch.Model
    | FoodDetailPane String FoodShow.Model
    | FoodLogDetailPane String FoodLogEntry.Model
    | CreateAdHocLogPane CreateAdHocLog.Model
    | CreateWithAiLogPane CreateWithAiLog.Model
    | AssistantChatPane
    | CustomFoodListPane CustomFoodList.Model
    | CustomFoodCreatePane CustomFoodCreate.Model
    | CustomFoodEditPane String CustomFoodEdit.Model
    | CustomFoodShowPane String CustomFoodShow.Model
    | MealListPane MealList.Model
    | MealCreatePane MealCreate.Model
    | MealEditPane String MealEdit.Model
    | MealDetailPane String MealShow.Model
    | NotFoundPane NotFound.Model
    | PlaceholderPane String


type alias DiaryPaneId =
    { date : LocalDate, calendarMonth : Maybe String }


type DesiredPane
    = DesiredPane String (Int -> ( Pane, Cmd Msg, OutMsg ))


{-| The route's pane shape: the eventual key, whether the pane needs the local
date before it can be built, the pane itself when it can be built, its workspace
role, and the body rendered while it is loading. Both `panesForRoute` and
`bootstrapView` consume this one plan.
-}
type alias PanePlan msg =
    { key : String
    , requiresToday : Bool
    , desired : Maybe DesiredPane
    , role : Workspace.PaneRole
    , skeleton : Env -> Element msg
    }


type alias ReconcileResult pane effect =
    { panes : List pane, effects : List effect, initializedKeys : List String }


type alias InitCtx =
    { route : Route, today : Maybe LocalDate, sessionExpired : Bool }


type OutMsg
    = NoOutMsg
    | Navigate Route
    | SessionExpired
    | RequestLocalCtx
    | RequestChatCtx
    | RequestBarcodeScanStart
    | RequestBarcodeScanStop
    | RevokePhotoPreviewUrls (List String)
    | CopyText Int Int String
    | SetThemePreference Theme.Preference
    | SetLanguage Language
    | Logout
    | LoginSucceeded Auth.LoginSession
    | SetupSucceeded Auth.LoginSession


{-| "Waiting for today's date" only; the shell no longer uses this to decide
whether to show app chrome.
-}
isLoading : Model -> Bool
isLoading model =
    model.waitingForToday


{-| Pane-aware page load state for the DOM marker the layout harness reads.
`waitingForToday` and panes that are still fetching their initial data are
busy; settled `Failed` states are not. Create forms and in-place refreshes have
no page-level pending state, so they report `False`.
-}
isBusy : Model -> Bool
isBusy model =
    model.waitingForToday
        || List.any paneIsBusy model.panes
        || (List.member assistantChatKey (paneKeys model) && AssistantChat.isBusy model.chat)


paneIsBusy : Pane -> Bool
paneIsBusy pane =
    case pane of
        AdminPane dashboard ->
            AdminDashboard.isBusy dashboard

        AdminEditUserPane _ edit ->
            AdminEditUser.isBusy edit

        DiaryPane _ diary ->
            DiaryDay.isBusy diary

        DiaryCalendarPane _ calendar ->
            DiaryCalendar.isBusy calendar

        NutritionDetailsPane _ details ->
            NutritionDetails.isBusy details

        GoalsSettingsPane _ goals ->
            GoalsSettings.isBusy goals

        DiarySettingsPane settings ->
            DiarySettings.isBusy settings

        ApiKeysPane _ keys ->
            SettingsApiKeys.isBusy keys

        FoodSearchPane search ->
            FoodSearch.isBusy search

        FoodDetailPane _ food ->
            FoodShow.isBusy food

        FoodLogDetailPane _ entry ->
            FoodLogEntry.isBusy entry

        CustomFoodListPane foods ->
            CustomFoodList.isBusy foods

        CustomFoodEditPane _ edit ->
            CustomFoodEdit.isBusy edit

        CustomFoodShowPane _ food ->
            CustomFoodShow.isBusy food

        MealListPane meals ->
            MealList.isBusy meals

        MealEditPane _ edit ->
            MealEdit.isBusy edit

        MealDetailPane _ meal ->
            MealShow.isBusy meal

        _ ->
            False


loading : Model
loading =
    { panes = []
    , chat = AssistantChat.init
    , waitingForToday = True
    , store = Store.empty
    , nextApiKeysGeneration = 0
    }


clearStore : Model -> Model
clearStore model =
    { model
        | panes = []
        , chat = AssistantChat.reset model.chat
        , waitingForToday = True
        , store = Store.reset model.store
    }


{-| Close page-owned transient UI before a navigation command, including a
bottom-nav tap that targets the current route. The pane keeps its loaded data.
-}
dismissTransient : Model -> Model
dismissTransient model =
    { model | panes = List.map dismissPaneTransient model.panes }


dismissPaneTransient : Pane -> Pane
dismissPaneTransient pane =
    case pane of
        SettingsLandingPane settings ->
            SettingsLandingPane (SettingsLanding.dismissTransient settings)

        _ ->
            pane


{-| Subscriptions owned by the mounted panes: an open settings language menu
follows scroll and resize so it can be re-measured, and the credential forms
listen for Enter.
-}
paneSubscriptions : Model -> Sub Msg
paneSubscriptions model =
    model.panes
        |> List.filterMap paneSubscriptionsFor
        |> Sub.batch


paneSubscriptionsFor : Pane -> Maybe (Sub Msg)
paneSubscriptionsFor pane =
    case pane of
        SettingsLandingPane settings ->
            Just
                (Sub.map GotSettingsLandingMsg
                    (SettingsLanding.subscriptions settings)
                )

        LoginPane login ->
            Just (Sub.map GotLoginMsg (AuthLogin.subscriptions login))

        SetupPane setup ->
            Just (Sub.map GotSetupMsg (BootstrapSetup.subscriptions setup))

        AdminCreateUserPane createUser ->
            Just (Sub.map GotAdminCreateUserMsg (AdminCreateUser.subscriptions createUser))

        _ ->
            Nothing


paneKeys : Model -> List String
paneKeys model =
    List.map paneKey model.panes


{-| Keys of the panes the boot body renders while the local date is still
missing. `Page.Model.panes` is empty then, so consumers that need the rendered
layout must read the route plan instead.
-}
bootPaneKeys : Route -> List String
bootPaneKeys route =
    panePlanForRoute { route = route, today = Nothing, sessionExpired = False } []
        |> List.map .key


photoPreviewUrls : Model -> List String
photoPreviewUrls model =
    model.panes
        |> List.concatMap
            (\pane ->
                case pane of
                    CustomFoodCreatePane createModel ->
                        CustomFoodCreate.photoPreviewUrls createModel

                    CreateWithAiLogPane createModel ->
                        CreateWithAiLog.photoPreviewUrls createModel

                    _ ->
                        []
            )


paneKey : Pane -> String
paneKey pane =
    case pane of
        LoginPane _ ->
            "login"

        SetupPane _ ->
            "setup"

        AdminPane _ ->
            "admin-users"

        AdminCreateUserPane _ ->
            "admin-create-user"

        AdminEditUserPane userId _ ->
            "admin-edit-user:" ++ userId

        DiaryPane paneId _ ->
            diaryPaneKey paneId

        DiaryCalendarPane month _ ->
            "calendar:" ++ month

        NutritionDetailsPane date _ ->
            nutritionDetailsPaneKey date

        GoalsSettingsPane date _ ->
            goalsSettingsPaneKey date

        DiarySettingsPane _ ->
            "diary-settings"

        LibraryPane _ ->
            "library"

        SettingsLandingPane _ ->
            "settings"

        ApiKeysPane _ _ ->
            "api-keys"

        ApiKeyCreatePane _ _ ->
            "api-key-create"

        FoodSearchPane _ ->
            "food-search"

        FoodDetailPane key _ ->
            key

        FoodLogDetailPane logId _ ->
            "log-detail:" ++ logId

        CreateAdHocLogPane _ ->
            "create-ad-hoc-log"

        CreateWithAiLogPane _ ->
            "create-ai-log"

        AssistantChatPane ->
            assistantChatKey

        CustomFoodListPane _ ->
            "custom-food-list"

        CustomFoodCreatePane _ ->
            "custom-food-create"

        CustomFoodEditPane productId _ ->
            "custom-food-edit:" ++ productId

        CustomFoodShowPane productId _ ->
            "custom-food-detail:" ++ productId

        MealListPane _ ->
            "meal-list"

        MealCreatePane _ ->
            "meal-create"

        MealEditPane mealId _ ->
            "meal-edit:" ++ mealId

        MealDetailPane mealId _ ->
            "meal-detail:" ++ mealId

        NotFoundPane _ ->
            "not-found"

        PlaceholderPane _ ->
            "placeholder:unmigrated"


assistantChatKey : String
assistantChatKey =
    "assistant-chat"


diaryPaneKey : DiaryPaneId -> String
diaryPaneKey paneId =
    "diary:" ++ LocalDate.format paneId.date ++ ":" ++ Maybe.withDefault "none" paneId.calendarMonth


nutritionDetailsPaneKey : LocalDate -> String
nutritionDetailsPaneKey date =
    "nutrition-details:" ++ LocalDate.format date


goalsSettingsPaneKey : LocalDate -> String
goalsSettingsPaneKey date =
    "goals-settings:" ++ LocalDate.format date


init : InitCtx -> ( Model, Cmd Msg, OutMsg )
init context =
    initPreserving context
        { panes = []
        , chat = AssistantChat.init
        , waitingForToday = False
        , store = Store.empty
        , nextApiKeysGeneration = 0
        }


initPreserving : InitCtx -> Model -> ( Model, Cmd Msg, OutMsg )
initPreserving context current =
    let
        generation : Int
        generation =
            current.nextApiKeysGeneration + 1
    in
    case panesForRoute context current.panes of
        Nothing ->
            ( { current | panes = [], waitingForToday = True, nextApiKeysGeneration = generation }
            , Cmd.none
            , NoOutMsg
            )

        Just desiredPanes ->
            finishReconcile context
                current
                generation
                (reconcile
                    paneKey
                    desiredPaneKey
                    (initDesiredPane generation)
                    current.panes
                    desiredPanes
                )


reconcile :
    (pane -> String)
    -> (desired -> String)
    -> (desired -> ( pane, effect ))
    -> List pane
    -> List desired
    -> ReconcileResult pane effect
reconcile existingKey desiredKey initialize existing desired =
    let
        step : desired -> ReconcileResult pane effect -> ReconcileResult pane effect
        step desiredPane result =
            case List.filter (\pane -> existingKey pane == desiredKey desiredPane) existing of
                pane :: _ ->
                    { result | panes = pane :: result.panes }

                [] ->
                    let
                        ( pane, effect ) =
                            initialize desiredPane
                    in
                    { panes = pane :: result.panes
                    , effects = effect :: result.effects
                    , initializedKeys = desiredKey desiredPane :: result.initializedKeys
                    }

        reversed : ReconcileResult pane effect
        reversed =
            List.foldl step { panes = [], effects = [], initializedKeys = [] } desired
    in
    { panes = List.reverse reversed.panes
    , effects = List.reverse reversed.effects
    , initializedKeys = List.reverse reversed.initializedKeys
    }


desiredPaneKey : DesiredPane -> String
desiredPaneKey (DesiredPane key _) =
    key


initDesiredPane : Int -> DesiredPane -> ( Pane, ( Cmd Msg, OutMsg ) )
initDesiredPane generation (DesiredPane _ initialize) =
    let
        ( pane, cmd, outMsg ) =
            initialize generation
    in
    ( pane, ( cmd, outMsg ) )


finishReconcile :
    InitCtx
    -> Model
    -> Int
    -> ReconcileResult Pane ( Cmd Msg, OutMsg )
    -> ( Model, Cmd Msg, OutMsg )
finishReconcile context current generation result =
    let
        store : Store
        store =
            current.store

        ( chat, chatCmd ) =
            if List.member assistantChatKey result.initializedKeys then
                enterChat current.chat

            else
                ( current.chat, Cmd.none )

        ( retargetedPanes, retargetCmd ) =
            retargetSearchForRoute context.route result.panes

        hydratedPanes : List Pane
        hydratedPanes =
            List.map (hydrateInitialized (Set.fromList result.initializedKeys) store)
                retargetedPanes

        ( nextStore, sharedCmd ) =
            ensureSharedData hydratedPanes store

        ( finalStore, dateCmd ) =
            ensureDateData hydratedPanes nextStore
    in
    ( { panes = hydratedPanes
      , chat = chat
      , waitingForToday = False
      , store = finalStore
      , nextApiKeysGeneration = generation
      }
    , Cmd.batch
        [ result.effects |> List.map Tuple.first |> Cmd.batch
        , retargetCmd
        , sharedCmd
        , dateCmd
        , chatCmd
        ]
    , result.effects |> List.map Tuple.second |> List.foldl preferOutMsg NoOutMsg
    )



-- HYDRATION


{-| A pane the reconcile reused is already showing its data; only one it just
created needs the cache poured in.
-}
hydrateInitialized : Set String -> Store -> Pane -> Pane
hydrateInitialized initializedKeys store pane =
    if Set.member (paneKey pane) initializedKeys then
        pane |> hydrateShared store |> hydrateDated store

    else
        pane


hydrateShared : Store -> Pane -> Pane
hydrateShared store pane =
    pane
        |> hydrateWith hydrateUnits (Store.cached Store.units store)
        |> hydrateWith hydrateNutrients (Store.cached Store.nutrients store)
        |> hydrateWith hydratePrefs (Store.cached Store.prefs store)


hydrateWith :
    (Result Api.Client.ApiError a -> Pane -> Pane)
    -> Maybe (Result Api.Client.ApiError a)
    -> Pane
    -> Pane
hydrateWith hydrate cached pane =
    case cached of
        Just result ->
            hydrate result pane

        Nothing ->
            pane


hydrateDated : Store -> Pane -> Pane
hydrateDated store pane =
    case pane of
        DiaryPane paneId diary ->
            DiaryPane paneId
                (diary
                    |> applyCached DiaryDay.update
                        (DiaryDay.LogsLoaded paneId.date)
                        (Store.cached (Store.diaryLogsAt paneId.date) store)
                    |> applyCached DiaryDay.update
                        (DiaryDay.GoalLoaded paneId.date)
                        (Store.cached (Store.diaryGoalAt paneId.date) store)
                    |> applyCached DiaryDay.update
                        (DiaryDay.LatestSlotsReceived paneId.date)
                        (Store.cached (Store.latestSlotsAt paneId.date) store)
                )

        GoalsSettingsPane date goals ->
            GoalsSettingsPane date
                (applyCached GoalsSettings.update
                    GoalsSettings.GoalLoaded
                    (Store.cached (Store.diaryGoalAt date) store)
                    goals
                )

        _ ->
            pane


applyCached :
    (msg -> model -> ( model, cmd, outMsg ))
    -> (Result error value -> msg)
    -> Maybe (Result error value)
    -> model
    -> model
applyCached paneUpdate toMsg cached model =
    case cached of
        Just result ->
            modelOnly (paneUpdate (toMsg result) model)

        Nothing ->
            model


{-| Hydrating replays the very message the network path would have delivered, so
that every state transition still happens inside the pane's own `update`. There
is nowhere to send a `Cmd` or an `OutMsg` from inside a `List.map` over panes,
and dropping them is only safe for these loaded/failed messages: the one
`OutMsg` they can produce is `SessionExpired` on a 401, which the request that
cached the failure has already emitted. Do not reuse this to replay a message
that acts on the world.
-}
modelOnly : ( model, cmd, outMsg ) -> model
modelOnly ( model, _, _ ) =
    model


hydrateUnits : UnitsResult -> Pane -> Pane
hydrateUnits result pane =
    case pane of
        FoodDetailPane key model ->
            FoodDetailPane key (modelOnly (FoodShow.update (FoodShow.UnitsLoaded result) model))

        FoodLogDetailPane key model ->
            FoodLogDetailPane key
                (modelOnly (FoodLogEntry.update (FoodLogEntry.UnitsLoaded result) model))

        CreateAdHocLogPane model ->
            CreateAdHocLogPane
                (modelOnly (CreateAdHocLog.update (CreateAdHocLog.UnitsLoaded result) model))

        CreateWithAiLogPane model ->
            CreateWithAiLogPane
                (modelOnly (CreateWithAiLog.update (CreateWithAiLog.UnitsLoaded result) model))

        CustomFoodCreatePane model ->
            CustomFoodCreatePane
                (modelOnly (CustomFoodCreate.update (CustomFoodCreate.UnitsLoaded result) model))

        CustomFoodEditPane key model ->
            CustomFoodEditPane key
                (modelOnly (CustomFoodEdit.update (CustomFoodEdit.UnitsLoaded result) model))

        CustomFoodShowPane key model ->
            CustomFoodShowPane key
                (modelOnly (CustomFoodShow.update (CustomFoodShow.UnitsLoaded result) model))

        MealDetailPane key model ->
            MealDetailPane key (modelOnly (MealShow.update (MealShow.UnitsLoaded result) model))

        MealCreatePane model ->
            MealCreatePane (modelOnly (MealCreate.update (MealCreate.UnitsLoaded result) model))

        MealEditPane key model ->
            MealEditPane key (modelOnly (MealEdit.update (MealEdit.UnitsLoaded result) model))

        _ ->
            pane


hydrateNutrients : NutrientsResult -> Pane -> Pane
hydrateNutrients result pane =
    case pane of
        CreateAdHocLogPane model ->
            CreateAdHocLogPane
                (modelOnly (CreateAdHocLog.update (CreateAdHocLog.NutrientsLoaded result) model))

        CreateWithAiLogPane model ->
            CreateWithAiLogPane
                (modelOnly (CreateWithAiLog.update (CreateWithAiLog.NutrientsLoaded result) model))

        CustomFoodCreatePane model ->
            CustomFoodCreatePane
                (modelOnly
                    (CustomFoodCreate.update (CustomFoodCreate.NutrientsLoaded result) model)
                )

        CustomFoodEditPane key model ->
            CustomFoodEditPane key
                (modelOnly (CustomFoodEdit.update (CustomFoodEdit.NutrientsLoaded result) model))

        _ ->
            pane


hydratePrefs : PrefsResult -> Pane -> Pane
hydratePrefs result pane =
    case pane of
        DiaryPane paneId model ->
            DiaryPane paneId (modelOnly (DiaryDay.update (DiaryDay.PrefsReceived result) model))

        DiarySettingsPane model ->
            DiarySettingsPane
                (modelOnly (DiarySettings.update (DiarySettings.PrefsLoaded result) model))

        _ ->
            pane



-- CACHED RESOURCES


type alias SharedResource a =
    { access : Store.Access a
    , fetch : Store.RequestToken -> Cmd Msg
    , hydrate : Result Api.Client.ApiError a -> Pane -> Pane
    }


{-| `apply` reaches every pane showing the date, since a diary and a goals page
can be open on the same date at once.
-}
type alias DateResource a =
    { access : LocalDate -> Store.Access a
    , fetch : LocalDate -> Store.RequestToken -> Cmd Msg
    , apply : LocalDate -> Result Api.Client.ApiError a -> List Pane -> ( List Pane, Cmd Msg )
    }


unitsResource : SharedResource Api.Foods.UnitListResponse
unitsResource =
    { access = Store.units
    , fetch = \token -> Api.Foods.listUnits (SharedUnitsLoaded token)
    , hydrate = hydrateUnits
    }


nutrientsResource : SharedResource Api.Foods.NutrientListResponse
nutrientsResource =
    { access = Store.nutrients
    , fetch = \token -> Api.Foods.listNutrients (SharedNutrientsLoaded token)
    , hydrate = hydrateNutrients
    }


prefsResource : SharedResource Data.DiaryPrefs.DiaryPrefs
prefsResource =
    { access = Store.prefs
    , fetch = \token -> Api.DiaryPrefs.get (SharedPrefsLoaded token)
    , hydrate = hydratePrefs
    }


diaryLogsResource : DateResource (List Data.FoodLog.FoodLog)
diaryLogsResource =
    { access = Store.diaryLogsAt
    , fetch = \date token -> Api.Logs.listLogs date (DiaryLogsStoreLoaded token date)
    , apply =
        \date result panes ->
            let
                ( updated, cmds ) =
                    updateDiaryPanes date (DiaryDay.LogsLoaded date result) panes

                withTotals : List Pane
                withTotals =
                    case result of
                        Ok logs ->
                            applyDayTotals date logs updated

                        Err _ ->
                            updated
            in
            ( withTotals, Cmd.batch cmds )
    }


diaryGoalResource : DateResource Data.Goals.GoalSnapshot
diaryGoalResource =
    { access = Store.diaryGoalAt
    , fetch = \date token -> Api.Goals.getGoal date (DiaryGoalStoreLoaded token date)
    , apply =
        \date result panes ->
            let
                ( updated, cmds ) =
                    updateDiaryPanes date (DiaryDay.GoalLoaded date result) panes
            in
            ( updateGoalSettingsPanes date result updated, Cmd.batch cmds )
    }


latestSlotsResource : DateResource Api.Logs.LatestSlotsResponse
latestSlotsResource =
    { access = Store.latestSlotsAt
    , fetch =
        \date token ->
            Api.Logs.latestSlots { before = date, lookbackDays = latestSlotsLookbackDays }
                (LatestSlotsStoreLoaded token date)
    , apply =
        \date result panes ->
            let
                ( updated, cmds ) =
                    updateDiaryPanes date (DiaryDay.LatestSlotsReceived date result) panes
            in
            ( updated, Cmd.batch cmds )
    }


latestSlotsLookbackDays : Int
latestSlotsLookbackDays =
    30


ensureSharedData : List Pane -> Store -> ( Store, Cmd Msg )
ensureSharedData panes store =
    if List.any needsSessionData panes then
        let
            ( withUnits, unitsCmd ) =
                ensureShared unitsResource store

            ( withNutrients, nutrientsCmd ) =
                ensureShared nutrientsResource withUnits

            ( withPrefs, prefsCmd ) =
                ensureShared prefsResource withNutrients
        in
        ( withPrefs, Cmd.batch [ unitsCmd, nutrientsCmd, prefsCmd ] )

    else
        ( store, Cmd.none )


ensureShared : SharedResource a -> Store -> ( Store, Cmd Msg )
ensureShared resource store =
    case Store.request resource.access store of
        Just ( nextStore, token ) ->
            ( nextStore, resource.fetch token )

        Nothing ->
            ( store, Cmd.none )


ensureDateData : List Pane -> Store -> ( Store, Cmd Msg )
ensureDateData panes store =
    let
        ensurePane : Pane -> ( Store, List (Cmd Msg) ) -> ( Store, List (Cmd Msg) )
        ensurePane pane ( currentStore, cmds ) =
            case pane of
                DiaryPane paneId _ ->
                    let
                        ( logsStore, logsCmd ) =
                            ensureDate diaryLogsResource paneId.date currentStore

                        ( goalStore, goalCmd ) =
                            ensureDate diaryGoalResource paneId.date logsStore

                        ( slotsStore, slotsCmd ) =
                            ensureDate latestSlotsResource paneId.date goalStore
                    in
                    ( slotsStore, slotsCmd :: goalCmd :: logsCmd :: cmds )

                GoalsSettingsPane date _ ->
                    let
                        ( nextStore, cmd ) =
                            ensureDate diaryGoalResource date currentStore
                    in
                    ( nextStore, cmd :: cmds )

                _ ->
                    ( currentStore, cmds )

        ( finalStore, reversedCmds ) =
            List.foldl ensurePane ( store, [] ) panes
    in
    ( finalStore, Cmd.batch (List.reverse reversedCmds) )


ensureDate : DateResource a -> LocalDate -> Store -> ( Store, Cmd Msg )
ensureDate resource date store =
    case Store.request (resource.access date) store of
        Just ( nextStore, token ) ->
            ( nextStore, resource.fetch date token )

        Nothing ->
            ( store, Cmd.none )


{-| Enumerated rather than defaulted, so that a pane added later has to be
classified instead of silently issuing authenticated requests from an
unauthenticated screen.
-}
needsSessionData : Pane -> Bool
needsSessionData pane =
    case pane of
        LoginPane _ ->
            False

        SetupPane _ ->
            False

        AdminPane _ ->
            False

        AdminCreateUserPane _ ->
            False

        AdminEditUserPane _ _ ->
            False

        PlaceholderPane _ ->
            False

        NotFoundPane _ ->
            False

        DiaryPane _ _ ->
            True

        DiaryCalendarPane _ _ ->
            True

        NutritionDetailsPane _ _ ->
            True

        GoalsSettingsPane _ _ ->
            True

        DiarySettingsPane _ ->
            True

        LibraryPane _ ->
            False

        SettingsLandingPane _ ->
            False

        ApiKeysPane _ _ ->
            False

        ApiKeyCreatePane _ _ ->
            False

        FoodSearchPane _ ->
            True

        FoodDetailPane _ _ ->
            True

        FoodLogDetailPane _ _ ->
            True

        CreateAdHocLogPane _ ->
            True

        CreateWithAiLogPane _ ->
            True

        AssistantChatPane ->
            False

        CustomFoodListPane _ ->
            True

        CustomFoodCreatePane _ ->
            True

        CustomFoodEditPane _ _ ->
            True

        CustomFoodShowPane _ _ ->
            True

        MealListPane _ ->
            True

        MealCreatePane _ ->
            True

        MealEditPane _ _ ->
            True

        MealDetailPane _ _ ->
            True


retargetSearchForRoute : Route -> List Pane -> ( List Pane, Cmd Msg )
retargetSearchForRoute route panes =
    case route of
        FoodSearch dateParam mealSlot ->
            retargetSearch dateParam mealSlot panes

        FoodShow _ dateParam mealSlot _ ->
            retargetSearch dateParam mealSlot panes

        _ ->
            ( panes, Cmd.none )


retargetSearch : Maybe LocalDate -> Maybe MealSlot -> List Pane -> ( List Pane, Cmd Msg )
retargetSearch dateParam mealSlot panes =
    let
        retarget : Pane -> ( Pane, Cmd Msg )
        retarget pane =
            case pane of
                FoodSearchPane search ->
                    let
                        ( next, changed ) =
                            FoodSearch.retarget dateParam mealSlot search
                    in
                    ( FoodSearchPane next
                    , if changed then
                        initialFoodSearchCmd dateParam mealSlot

                      else
                        Cmd.none
                    )

                _ ->
                    ( pane, Cmd.none )

        results : List ( Pane, Cmd Msg )
        results =
            List.map retarget panes
    in
    ( List.map Tuple.first results, results |> List.map Tuple.second |> Cmd.batch )


{-| The single route table for pane count, order and keys. Every `Route`
constructor is listed explicitly; there is no catch-all.

Date-gated routes (`DiaryDay`, `DiaryCalendar`, `NutritionDetails`,
`GoalSettings`) set `requiresToday` and carry `desired = Nothing` until the
local date arrives. `FoodSearch`/`FoodShow` with an explicit `date` are
deliberately **not** gated: they render their own usable pane while `today` is
missing and gain the diary main pane once it arrives. That documented 1→2 pane
policy lives here so the loaded panes and the boot shell cannot drift.

-}
panePlanForRoute : InitCtx -> List Pane -> List (PanePlan msg)
panePlanForRoute context existing =
    case context.route of
        Root ->
            placeholderPlans

        NotFound ->
            [ readyPlan
                (simpleDesired "not-found"
                    (NotFoundPane (NotFound.init context.today))
                )
            ]

        AuthLogin ->
            [ readyPlan
                (simpleDesired "login"
                    (LoginPane (AuthLogin.init context.sessionExpired))
                )
            ]

        BootstrapSetup ->
            [ readyPlan (simpleDesired "setup" (SetupPane BootstrapSetup.init)) ]

        AdminDashboard ->
            [ readyPlan (adminDesired context)
                |> withSkeleton AdminDashboard.skeletonView
            ]

        AdminCreateUser ->
            [ readyPlan
                (simpleDesired "admin-create-user"
                    (AdminCreateUserPane AdminCreateUser.init)
                )
            ]

        AdminEditUser userId ->
            [ readyPlan (adminEditDesired context userId)
                |> withSkeleton
                    (\env -> UiPage.pageContainer [ AdminEditUser.skeletonView env ])
            ]

        DiaryDay dateParam calendarMonth ->
            diaryDayPlans context existing dateParam calendarMonth

        DiaryCalendar monthParam ->
            [ calendarPlan context monthParam ]

        NutritionDetails dateParam ->
            contextualPlans existing
                [ diaryPlan context dateParam Nothing ]
                (nutritionPlan context dateParam)

        GoalSettings _ _ ->
            [ goalsPlan context
                |> withSkeleton
                    (\env -> UiPage.pageContainer [ GoalsSettings.skeletonView env ])
            ]

        DiarySettings ->
            [ readyPlan (diarySettingsDesired context)
                |> withSkeleton
                    (\env -> UiPage.pageContainer [ DiarySettings.skeletonView env ])
            ]

        Library ->
            [ readyPlan (simpleDesired "library" (LibraryPane Library.init)) ]

        Settings ->
            [ readyPlan
                (simpleDesired "settings"
                    (SettingsLandingPane SettingsLanding.init)
                )
            ]

        SettingsApiKeys ->
            [ readyPlan (apiKeysDesired context)
                |> withSkeleton
                    (\env -> UiPage.pageContainer [ SettingsApiKeys.skeletonView env ])
            ]

        SettingsApiKeyCreate ->
            [ readyPlan (apiKeyCreateDesired context) ]

        FoodSearch dateParam mealSlot ->
            foodSearchPlans context existing dateParam mealSlot

        FoodShow productId dateParam mealSlot lookupNote ->
            foodShowPlans context existing productId dateParam mealSlot lookupNote

        FoodLogEntry logId _ _ ->
            [ detailReadyPlan (foodLogDetailDesired context logId)
                |> withSkeleton (\env -> FoodLogEntry.skeletonView env Nothing)
            ]

        AdHocLogCreate dateParam mealSlot ->
            [ readyPlan (createAdHocLogDesired context dateParam mealSlot) ]

        AiLogCreate dateParam mealSlot ->
            [ readyPlan (createWithAiLogDesired context dateParam mealSlot) ]

        AiChat ->
            [ readyPlan (simpleDesired assistantChatKey AssistantChatPane) ]

        CustomFoodCreate ->
            [ readyPlan (customFoodCreatePaneDesired context CustomFoodCreate.init) ]

        CustomFoodCreateWithAi ->
            [ readyPlan
                (customFoodCreatePaneDesired context CustomFoodCreate.initWithAssistant)
            ]

        CustomFoodEdit productId ->
            [ readyPlan (customFoodEditDesired context productId)
                |> withSkeleton
                    (\env -> UiPage.pageContainer [ CustomFoodEdit.skeletonView env ])
            ]

        CustomFoodShow productId ->
            customFoodShowPlans context existing productId

        CustomFoodList ->
            [ readyPlan (customFoodListDesired context)
                |> withSkeleton CustomFoodList.skeletonView
            ]

        MealList ->
            [ readyPlan (mealListDesired context)
                |> withSkeleton MealList.skeletonView
            ]

        MealCreate ->
            [ readyPlan (mealCreateDesired context) ]

        MealEdit mealId ->
            [ readyPlan (mealEditDesired context mealId)
                |> withSkeleton
                    (\env -> UiPage.pageContainer [ MealEdit.skeletonView env ])
            ]

        MealShow mealId ->
            mealShowPlans context existing mealId


{-| Thin projection from the shared plan. A missing local date only clears the
workspace when a pane truly cannot be constructed without it.
-}
panesForRoute : InitCtx -> List Pane -> Maybe (List DesiredPane)
panesForRoute context existing =
    let
        plans : List (PanePlan msg)
        plans =
            panePlanForRoute context existing
    in
    case ( List.any .requiresToday plans, context.today ) of
        ( True, Nothing ) ->
            Nothing

        _ ->
            Just (List.filterMap .desired plans)


{-| The neutral shell used while the route is unknown or a route has no
page-specific loading body. It is a section surface with a section-title line
and three body lines inside the normal workspace, so booting and the date gate
do not paint a bare bar stack. Routes with a real page skeleton override this
through `withSkeleton`.
-}
genericPaneSkeleton : Env -> Element msg
genericPaneSkeleton env =
    Surface.section env.theme
        { header =
            Just
                (Skeleton.elLine env.theme
                    { size = Typography.sizeSectionTitle, width = Element.fill }
                )
        , body =
            [ Skeleton.paragraphLine env.theme
                { size = Typography.sizeBody, width = Element.fill }
            , Skeleton.paragraphLine env.theme
                { size = Typography.sizeBody, width = Element.fill }
            , Skeleton.paragraphLine env.theme
                { size = Typography.sizeBody, width = Element.fill }
            ]
        , footer = Nothing
        }


placeholderPlans : List (PanePlan msg)
placeholderPlans =
    [ readyPlan
        (simpleDesired "placeholder:unmigrated"
            (PlaceholderPane (I18n.en TidCommonRouteNotMigrated))
        )
    ]


readyPlan : DesiredPane -> PanePlan msg
readyPlan desired =
    { key = desiredPaneKey desired
    , requiresToday = False
    , desired = Just desired
    , role = Workspace.MainPane
    , skeleton = genericPaneSkeleton
    }


detailReadyPlan : DesiredPane -> PanePlan msg
detailReadyPlan desired =
    withRole Workspace.DetailPane (readyPlan desired)


withRole : Workspace.PaneRole -> PanePlan msg -> PanePlan msg
withRole role plan =
    { plan | role = role }


withSkeleton : (Env -> Element msg) -> PanePlan msg -> PanePlan msg
withSkeleton skeleton plan =
    { plan | skeleton = skeleton }


{-| A date-gated plan. When `today` is missing the pane cannot be built:
`desired` is `Nothing` and `key` is a stable pending placeholder because the
eventual key depends on the resolved local date.
-}
todayPlan :
    Workspace.PaneRole
    -> Maybe LocalDate
    -> String
    -> (LocalDate -> DesiredPane)
    -> PanePlan msg
todayPlan role today pendingKey build =
    case today of
        Just date ->
            let
                desired : DesiredPane
                desired =
                    build date
            in
            { key = desiredPaneKey desired
            , requiresToday = True
            , desired = Just desired
            , role = role
            , skeleton = genericPaneSkeleton
            }

        Nothing ->
            { key = pendingKey
            , requiresToday = True
            , desired = Nothing
            , role = role
            , skeleton = genericPaneSkeleton
            }


preservedPlan : Pane -> PanePlan msg
preservedPlan pane =
    { key = paneKey pane
    , requiresToday = False
    , desired = Just (preservePane pane)
    , role = Workspace.MainPane
    , skeleton = genericPaneSkeleton
    }


{-| Shared contextual shape: a visible main pane stays in the first slot and
the detail is appended; otherwise use the route's fallback main plus detail.
The plan-level form keeps the same count, order and keys as the loaded pane
list.

A main pane whose key is already the detail key is the route's own pane, not a
contextual main. Preserving it would append a second copy of itself, so that
case falls back to the route's main instead.

-}
contextualPlans : List Pane -> List (PanePlan msg) -> PanePlan msg -> List (PanePlan msg)
contextualPlans existing fallbackMain detail =
    case List.head existing of
        Just pane ->
            if isMainPane pane && paneKey pane /= detail.key then
                [ preservedPlan pane, detail ]

            else
                fallbackMain ++ [ detail ]

        Nothing ->
            fallbackMain ++ [ detail ]


diaryPlan : InitCtx -> Maybe LocalDate -> Maybe String -> PanePlan msg
diaryPlan context dateParam calendarMonth =
    todayPlan Workspace.MainPane
        context.today
        "diary:pending"
        (\today -> diaryDesired context today dateParam calendarMonth)
        |> withSkeleton (\env -> DiaryDay.skeletonView env Nothing)


calendarPlan : InitCtx -> Maybe String -> PanePlan msg
calendarPlan context monthParam =
    todayPlan Workspace.MainPane
        context.today
        ("calendar:" ++ Maybe.withDefault "pending" monthParam)
        (\today -> calendarDesired context today monthParam)
        |> withSkeleton
            (\env ->
                DiaryCalendar.skeletonView env
                    (monthParam
                        |> Maybe.andThen DiaryCalendar.validMonth
                        |> Maybe.map List.singleton
                        |> Maybe.withDefault []
                    )
            )


nutritionPlan : InitCtx -> Maybe LocalDate -> PanePlan msg
nutritionPlan context dateParam =
    todayPlan Workspace.DetailPane
        context.today
        "nutrition-details:pending"
        (\today -> nutritionDesired context today dateParam)
        |> withSkeleton NutritionDetails.bootSkeleton


goalsPlan : InitCtx -> PanePlan msg
goalsPlan context =
    todayPlan Workspace.MainPane
        context.today
        "goals-settings:pending"
        (\today -> goalsDesired context today)


diaryDayPlans : InitCtx -> List Pane -> Maybe LocalDate -> Maybe String -> List (PanePlan msg)
diaryDayPlans context existing dateParam calendarMonth =
    let
        diary : PanePlan msg
        diary =
            diaryPlan context dateParam calendarMonth
    in
    case calendarMonth of
        Just _ ->
            contextualPlans existing
                [ calendarPlan context calendarMonth ]
                (withRole Workspace.DetailPane diary)

        Nothing ->
            [ diary ]


foodSearchPlans : InitCtx -> List Pane -> Maybe LocalDate -> Maybe MealSlot -> List (PanePlan msg)
foodSearchPlans context existing dateParam mealSlot =
    let
        detail : PanePlan msg
        detail =
            readyPlan (searchDesired context dateParam mealSlot)
                |> withSkeleton FoodSearch.skeletonView
    in
    case ( context.today, dateParam ) of
        ( Just _, Just _ ) ->
            contextualPlans existing
                [ diaryPlan context dateParam Nothing ]
                (withRole Workspace.DetailPane detail)

        _ ->
            [ detail ]


foodShowPlans :
    InitCtx
    -> List Pane
    -> String
    -> Maybe LocalDate
    -> Maybe MealSlot
    -> Maybe String
    -> List (PanePlan msg)
foodShowPlans context existing productId dateParam mealSlot lookupNote =
    let
        detail : PanePlan msg
        detail =
            detailReadyPlan
                (foodDetailDesired context productId dateParam mealSlot lookupNote)
                |> withSkeleton (\env -> FoodShow.skeletonView env lookupNote)
    in
    case ( context.today, dateParam ) of
        ( Just _, Just _ ) ->
            contextualPlans existing [ diaryPlan context dateParam Nothing ] detail

        _ ->
            contextualPlans existing [] detail


customFoodShowPlans : InitCtx -> List Pane -> String -> List (PanePlan msg)
customFoodShowPlans context existing productId =
    contextualPlans existing
        [ readyPlan (customFoodListDesired context) ]
        (detailReadyPlan (customFoodShowDesired context productId)
            |> withSkeleton
                (\env -> UiPage.pageContainer [ CustomFoodShow.skeletonView env ])
        )


mealShowPlans : InitCtx -> List Pane -> String -> List (PanePlan msg)
mealShowPlans context existing mealId =
    contextualPlans existing
        [ readyPlan (mealListDesired context) ]
        (detailReadyPlan (mealDetailDesired context mealId)
            |> withSkeleton (\env -> UiPage.pageContainer [ MealShow.skeletonView env ])
        )


simpleDesired : String -> Pane -> DesiredPane
simpleDesired key pane =
    DesiredPane key (\_ -> ( pane, Cmd.none, NoOutMsg ))


fromInit :
    InitCtx
    -> String
    -> (subModel -> Pane)
    -> (InitCtx -> outMsg -> ( Cmd Msg, OutMsg ))
    -> (() -> ( subModel, outMsg ))
    -> DesiredPane
fromInit context key toPane applyOut initialize =
    DesiredPane key
        (\_ ->
            let
                ( subModel, subOut ) =
                    initialize ()

                ( cmd, outMsg ) =
                    applyOut context subOut
            in
            ( toPane subModel, cmd, outMsg )
        )


adminDesired : InitCtx -> DesiredPane
adminDesired context =
    fromInit context "admin-users" AdminPane applyAdminOutMsg (\_ -> AdminDashboard.init)


adminEditDesired : InitCtx -> String -> DesiredPane
adminEditDesired context userId =
    fromInit context
        ("admin-edit-user:" ++ userId)
        (AdminEditUserPane userId)
        applyAdminEditUserOutMsg
        (\_ -> AdminEditUser.init userId)


diaryDesired : InitCtx -> LocalDate -> Maybe LocalDate -> Maybe String -> DesiredPane
diaryDesired context today dateParam calendarMonth =
    let
        paneId : DiaryPaneId
        paneId =
            { date = dateFromParam today dateParam, calendarMonth = calendarMonth }
    in
    fromInit context
        (diaryPaneKey paneId)
        (DiaryPane paneId)
        applyDiaryOutMsg
        (\_ ->
            DiaryDay.init { date = paneId.date, calendarMonth = calendarMonth, today = today }
        )


dateFromParam : LocalDate -> Maybe LocalDate -> LocalDate
dateFromParam today dateParam =
    Maybe.withDefault today dateParam |> LocalDate.clampTo today


calendarDesired : InitCtx -> LocalDate -> Maybe String -> DesiredPane
calendarDesired context today monthParam =
    let
        key : String
        key =
            Maybe.withDefault (String.left 7 (LocalDate.format today)) monthParam
    in
    fromInit context
        ("calendar:" ++ key)
        (DiaryCalendarPane key)
        applyDiaryCalendarOutMsg
        (\_ -> DiaryCalendar.init { monthParam = monthParam, today = today })


nutritionDesired : InitCtx -> LocalDate -> Maybe LocalDate -> DesiredPane
nutritionDesired context today dateParam =
    let
        date : LocalDate
        date =
            dateFromParam today dateParam
    in
    fromInit context
        (nutritionDetailsPaneKey date)
        (NutritionDetailsPane date)
        applyNutritionDetailsOutMsg
        (\_ -> NutritionDetails.init { date = date, today = today })


goalsDesired : InitCtx -> LocalDate -> DesiredPane
goalsDesired context today =
    fromInit context
        (goalsSettingsPaneKey today)
        (GoalsSettingsPane today)
        applyGoalsSettingsOutMsg
        (\_ -> GoalsSettings.init)


diarySettingsDesired : InitCtx -> DesiredPane
diarySettingsDesired context =
    fromInit context
        "diary-settings"
        DiarySettingsPane
        applyDiarySettingsOutMsg
        (\_ -> DiarySettings.init)


apiKeysDesired : InitCtx -> DesiredPane
apiKeysDesired context =
    DesiredPane "api-keys"
        (\generation ->
            let
                ( subModel, subOut ) =
                    SettingsApiKeys.init

                ( cmd, outMsg ) =
                    applyApiKeysOutMsg context generation subOut
            in
            ( ApiKeysPane generation subModel, cmd, outMsg )
        )


apiKeyCreateDesired : InitCtx -> DesiredPane
apiKeyCreateDesired context =
    DesiredPane "api-key-create"
        (\generation ->
            let
                ( subModel, subOut ) =
                    SettingsApiKeyCreate.init

                ( cmd, outMsg ) =
                    applyApiKeyCreateOutMsg context generation subOut
            in
            ( ApiKeyCreatePane generation subModel, cmd, outMsg )
        )


searchDesired : InitCtx -> Maybe LocalDate -> Maybe MealSlot -> DesiredPane
searchDesired _ dateParam mealSlot =
    DesiredPane "food-search"
        (\_ ->
            ( FoodSearchPane (FoodSearch.init dateParam mealSlot)
            , initialFoodSearchCmd dateParam mealSlot
            , NoOutMsg
            )
        )


foodDetailDesired :
    InitCtx
    -> String
    -> Maybe LocalDate
    -> Maybe MealSlot
    -> Maybe String
    -> DesiredPane
foodDetailDesired context productId dateParam mealSlot lookupNote =
    let
        contextKey : String
        contextKey =
            (Maybe.map LocalDate.format dateParam |> Maybe.withDefault "none")
                ++ ":"
                ++ Maybe.withDefault "none" (Maybe.map MealSlot.toString mealSlot)

        key : String
        key =
            "food-detail:"
                ++ productId
                ++ ":"
                ++ contextKey
                ++ Maybe.withDefault ""
                    (Maybe.map (\_ -> ":lookup") lookupNote)
    in
    fromInit context
        key
        (FoodDetailPane key)
        applyFoodDetailOutMsg
        (\_ -> FoodShow.init context.today productId dateParam mealSlot lookupNote)


foodLogDetailDesired : InitCtx -> String -> DesiredPane
foodLogDetailDesired context logId =
    fromInit context
        ("log-detail:" ++ logId)
        (FoodLogDetailPane logId)
        applyFoodLogDetailOutMsg
        (\_ -> FoodLogEntry.init logId)


createAdHocLogDesired : InitCtx -> Maybe LocalDate -> Maybe MealSlot -> DesiredPane
createAdHocLogDesired _ dateParam mealSlot =
    simpleDesired "create-ad-hoc-log" (CreateAdHocLogPane (CreateAdHocLog.init dateParam mealSlot))


createWithAiLogDesired : InitCtx -> Maybe LocalDate -> Maybe MealSlot -> DesiredPane
createWithAiLogDesired context dateParam mealSlot =
    fromInit context
        "create-ai-log"
        CreateWithAiLogPane
        applyCreateWithAiLogOutMsg
        (\_ -> CreateWithAiLog.init dateParam mealSlot)


preservePane : Pane -> DesiredPane
preservePane pane =
    simpleDesired (paneKey pane) pane


customFoodListDesired : InitCtx -> DesiredPane
customFoodListDesired context =
    fromInit context
        "custom-food-list"
        CustomFoodListPane
        applyCustomFoodsOutMsg
        (\_ -> CustomFoodList.init)


customFoodCreatePaneDesired :
    InitCtx
    -> ( CustomFoodCreate.Model, CustomFoodCreate.OutMsg )
    -> DesiredPane
customFoodCreatePaneDesired context createInit =
    fromInit context
        "custom-food-create"
        CustomFoodCreatePane
        applyCustomFoodCreateOutMsg
        (\_ -> createInit)


customFoodEditDesired : InitCtx -> String -> DesiredPane
customFoodEditDesired context productId =
    fromInit context
        ("custom-food-edit:" ++ productId)
        (CustomFoodEditPane productId)
        applyCustomFoodEditOutMsg
        (\_ -> CustomFoodEdit.init productId)


customFoodShowDesired : InitCtx -> String -> DesiredPane
customFoodShowDesired context productId =
    fromInit context
        ("custom-food-detail:" ++ productId)
        (CustomFoodShowPane productId)
        applyCustomFoodShowOutMsg
        (\_ -> CustomFoodShow.init productId)


mealListDesired : InitCtx -> DesiredPane
mealListDesired context =
    fromInit context "meal-list" MealListPane applyMealsOutMsg (\_ -> MealList.init)


mealCreateDesired : InitCtx -> DesiredPane
mealCreateDesired context =
    fromInit context "meal-create" MealCreatePane applyMealCreateOutMsg (\_ -> MealCreate.init)


mealEditDesired : InitCtx -> String -> DesiredPane
mealEditDesired context mealId =
    fromInit context
        ("meal-edit:" ++ mealId)
        (MealEditPane mealId)
        applyMealEditOutMsg
        (\_ -> MealEdit.init mealId)


mealDetailDesired : InitCtx -> String -> DesiredPane
mealDetailDesired context mealId =
    fromInit context
        ("meal-detail:" ++ mealId)
        (MealDetailPane mealId)
        applyMealDetailOutMsg
        (\_ -> MealShow.init mealId)


isMainPane : Pane -> Bool
isMainPane pane =
    case pane of
        DiaryPane _ _ ->
            True

        DiaryCalendarPane _ _ ->
            True

        FoodSearchPane _ ->
            True

        CustomFoodListPane _ ->
            True

        MealListPane _ ->
            True

        _ ->
            False


initialFoodSearchCmd : Maybe LocalDate -> Maybe MealSlot -> Cmd Msg
initialFoodSearchCmd dateParam mealSlot =
    case recentItemsRequest dateParam mealSlot of
        Just request ->
            Api.Logs.recentItems request
                (GotFoodSearchMsg << FoodSearch.RecentItemsLoaded dateParam mealSlot)

        Nothing ->
            Cmd.none


preferOutMsg : OutMsg -> OutMsg -> OutMsg
preferOutMsg candidate current =
    case candidate of
        NoOutMsg ->
            current

        _ ->
            candidate



-- UPDATE


type alias UnitsResult =
    Result Api.Client.ApiError Api.Foods.UnitListResponse


type alias NutrientsResult =
    Result Api.Client.ApiError Api.Foods.NutrientListResponse


type alias PrefsResult =
    Result Api.Client.ApiError Data.DiaryPrefs.DiaryPrefs


type alias DiaryLogsResult =
    Result Api.Client.ApiError (List Data.FoodLog.FoodLog)


type alias DiaryGoalResult =
    Result Api.Client.ApiError Data.Goals.GoalSnapshot


type alias LatestSlotsResult =
    Result Api.Client.ApiError Api.Logs.LatestSlotsResponse


type Msg
    = SharedUnitsLoaded Store.RequestToken UnitsResult
    | SharedNutrientsLoaded Store.RequestToken NutrientsResult
    | SharedPrefsLoaded Store.RequestToken PrefsResult
    | DiaryLogsStoreLoaded Store.RequestToken LocalDate DiaryLogsResult
    | DiaryGoalStoreLoaded Store.RequestToken LocalDate DiaryGoalResult
    | LatestSlotsStoreLoaded Store.RequestToken LocalDate LatestSlotsResult
    | GotLoginMsg AuthLogin.Msg
    | GotSetupMsg BootstrapSetup.Msg
    | GotAdminMsg AdminDashboard.Msg
    | GotAdminCreateUserMsg AdminCreateUser.Msg
    | GotAdminEditUserMsg AdminEditUser.Msg
    | GotDiaryMsg DiaryDay.Msg
    | GotDiaryCalendarMsg DiaryCalendar.Msg
    | GotNutritionDetailsMsg NutritionDetails.Msg
    | GotGoalsSettingsMsg GoalsSettings.Msg
    | GotDiarySettingsMsg DiarySettings.Msg
    | GotLibraryMsg Library.Msg
    | GotSettingsLandingMsg SettingsLanding.Msg
    | GotApiKeysMsg Int SettingsApiKeys.Msg
    | GotApiKeyCreateMsg Int SettingsApiKeyCreate.Msg
    | CopyTextResult Int Int Bool
    | GotFoodSearchMsg FoodSearch.Msg
    | GotFoodDetailMsg FoodShow.Msg
    | GotFoodLogDetailMsg FoodLogEntry.Msg
    | GotCreateAdHocLogMsg CreateAdHocLog.Msg
    | GotCreateWithAiLogMsg CreateWithAiLog.Msg
    | GotAssistantChatMsg AssistantChat.Msg
    | GotCustomFoodCreateMsg CustomFoodCreate.Msg
    | GotCustomFoodEditMsg CustomFoodEdit.Msg
    | GotCustomFoodShowMsg CustomFoodShow.Msg
    | GotCustomFoodsMsg CustomFoodList.Msg
    | GotMealsMsg MealList.Msg
    | GotMealCreateMsg MealCreate.Msg
    | GotMealEditMsg MealEdit.Msg
    | GotMealDetailMsg MealShow.Msg
    | GotNotFoundMsg NotFound.Msg


update : InitCtx -> Msg -> Model -> Maybe ( Model, Cmd Msg, OutMsg )
update context msg model =
    let
        activeModel : Model
        activeModel =
            promoteContextualDiary msg model
    in
    case updateSharedMessage msg activeModel of
        Just result ->
            Just result

        Nothing ->
            updateFirst (updatePane activeModel.panes context msg) activeModel.panes
                |> Maybe.map
                    (\result ->
                        let
                            mutation : Mutation
                            mutation =
                                if isRetry msg then
                                    RetryLoad

                                else
                                    result.mutation

                            ( refreshedPanes, nextStore, refreshCmd ) =
                                applyMutation mutation result.pane activeModel.store
                        in
                        ( { activeModel | panes = refreshedPanes, store = nextStore }
                        , Cmd.batch [ result.cmd, refreshCmd ]
                        , result.outMsg
                        )
                    )


promoteContextualDiary : Msg -> Model -> Model
promoteContextualDiary msg model =
    case ( isDiaryOperation msg, model.panes ) of
        ( True, (DiaryCalendarPane _ _) :: (DiaryPane paneId diary) :: _ ) ->
            { model
                | panes =
                    [ DiaryPane { paneId | calendarMonth = Nothing } (DiaryDay.asMain diary) ]
            }

        _ ->
            model


isDiaryOperation : Msg -> Bool
isDiaryOperation msg =
    case msg of
        GotDiaryMsg subMsg ->
            case subMsg of
                DiaryDay.LogsLoaded _ _ ->
                    False

                DiaryDay.GoalLoaded _ _ ->
                    False

                DiaryDay.PrefsReceived _ ->
                    False

                DiaryDay.LatestSlotsReceived _ _ ->
                    False

                DiaryDay.CopyLatestCompleted _ _ ->
                    False

                DiaryDay.GoalsClicked ->
                    False

                DiaryDay.CalendarClicked ->
                    False

                DiaryDay.MealSlotsClicked ->
                    False

                DiaryDay.TodayChanged _ ->
                    False

                DiaryDay.RetryClicked ->
                    False

                _ ->
                    True

        _ ->
            False


updateSharedMessage : Msg -> Model -> Maybe ( Model, Cmd Msg, OutMsg )
updateSharedMessage msg model =
    case msg of
        SharedUnitsLoaded token result ->
            Just (settleShared unitsResource token result model)

        SharedNutrientsLoaded token result ->
            Just (settleShared nutrientsResource token result model)

        SharedPrefsLoaded token result ->
            Just (settleShared prefsResource token result model)

        DiaryLogsStoreLoaded token date result ->
            Just (settleDate diaryLogsResource token date result model)

        DiaryGoalStoreLoaded token date result ->
            Just (settleDate diaryGoalResource token date result model)

        LatestSlotsStoreLoaded token date result ->
            Just (settleDate latestSlotsResource token date result model)

        GotAssistantChatMsg chatMsg ->
            Just (updateChat chatMsg model)

        _ ->
            Nothing


{-| Replies and saves land here even while another page is open.
-}
updateChat : AssistantChat.Msg -> Model -> ( Model, Cmd Msg, OutMsg )
updateChat msg model =
    let
        ( chat, chatCmd, chatOutMsg ) =
            AssistantChat.update msg model.chat

        ( outCmd, outMsg ) =
            applyAssistantChatOutMsg chatOutMsg

        mutation : Mutation
        mutation =
            case msg of
                AssistantChat.LogSaved _ (Ok log) ->
                    RefreshDiaryAndCalendar log.logDate

                _ ->
                    NoMutation

        ( panes, store, refreshCmd ) =
            applyMutation mutation model.panes model.store
    in
    ( { model | chat = chat, panes = panes, store = store }
    , Cmd.batch [ Cmd.map GotAssistantChatMsg chatCmd, outCmd, refreshCmd ]
    , outMsg
    )


enterChat : AssistantChat.Model -> ( AssistantChat.Model, Cmd Msg )
enterChat model =
    let
        ( chat, chatCmd, chatOutMsg ) =
            AssistantChat.update AssistantChat.Entered model
    in
    ( chat
    , Cmd.batch
        [ Cmd.map GotAssistantChatMsg chatCmd
        , Tuple.first (applyAssistantChatOutMsg chatOutMsg)
        ]
    )


chatCtxReceived : ChatCtx -> Model -> ( Model, Cmd Msg, OutMsg )
chatCtxReceived ctx model =
    updateChat (AssistantChat.CtxReceived ctx) model


settleShared :
    SharedResource a
    -> Store.RequestToken
    -> Result Api.Client.ApiError a
    -> Model
    -> ( Model, Cmd Msg, OutMsg )
settleShared resource token result model =
    case Store.settle resource.access token result model.store of
        Nothing ->
            ( model, Cmd.none, NoOutMsg )

        Just store ->
            ( { model | store = store, panes = List.map (resource.hydrate result) model.panes }
            , Cmd.none
            , outMsgForResult result
            )


settleDate :
    DateResource a
    -> Store.RequestToken
    -> LocalDate
    -> Result Api.Client.ApiError a
    -> Model
    -> ( Model, Cmd Msg, OutMsg )
settleDate resource token date result model =
    case Store.settle (resource.access date) token result model.store of
        Nothing ->
            ( model, Cmd.none, NoOutMsg )

        Just store ->
            let
                ( panes, cmd ) =
                    resource.apply date result model.panes
            in
            ( { model | store = store, panes = panes }
            , cmd
            , outMsgForResult result
            )


outMsgForResult : Result Api.Client.ApiError value -> OutMsg
outMsgForResult result =
    case result of
        Err error ->
            if Api.Client.isUnauthorized error then
                SessionExpired

            else
                NoOutMsg

        Ok _ ->
            NoOutMsg


{-| Update every diary pane on the date and keep the sub-commands they return.
The celebration's 2 s timer is one of these commands, so dropping them here
would leave Ringo celebrating forever after a store refresh.
-}
updateDiaryPanes :
    LocalDate
    -> DiaryDay.Msg
    -> List Pane
    -> ( List Pane, List (Cmd Msg) )
updateDiaryPanes date msg panes =
    let
        step : Pane -> ( List Pane, List (Cmd Msg) ) -> ( List Pane, List (Cmd Msg) )
        step pane ( updated, cmds ) =
            case pane of
                DiaryPane paneId diary ->
                    if LocalDate.equals paneId.date date then
                        let
                            ( next, cmd, _ ) =
                                DiaryDay.update msg diary

                            commands : List (Cmd Msg)
                            commands =
                                if
                                    next.celebration
                                        == DiaryDay.Showing
                                        && diary.celebration
                                        == DiaryDay.NotCelebrated
                                then
                                    [ Cmd.map GotDiaryMsg cmd ]

                                else
                                    []
                        in
                        ( DiaryPane paneId next :: updated, commands ++ cmds )

                    else
                        ( pane :: updated, cmds )

                _ ->
                    ( pane :: updated, cmds )

        ( reversed, reversedCmds ) =
            List.foldl step ( [], [] ) panes
    in
    ( List.reverse reversed, List.reverse reversedCmds )


updateGoalSettingsPanes : LocalDate -> DiaryGoalResult -> List Pane -> List Pane
updateGoalSettingsPanes date result panes =
    List.map
        (\pane ->
            case pane of
                GoalsSettingsPane paneDate goals ->
                    if LocalDate.equals paneDate date then
                        GoalsSettingsPane paneDate
                            (modelOnly
                                (GoalsSettings.update (GoalsSettings.GoalLoaded result) goals)
                            )

                    else
                        pane

                _ ->
                    pane
        )
        panes


type Mutation
    = NoMutation
    | RefreshDiaryAndCalendar LocalDate
    | RefreshCalendar LocalDate
    | RefreshGoals
    | RetryLoad
    | PrefsSaved Data.DiaryPrefs.DiaryPrefs


type alias PaneUpdate pane =
    { pane : pane, cmd : Cmd Msg, outMsg : OutMsg, mutation : Mutation }


messageMatchesPane : Maybe String -> String -> Bool
messageMatchesPane incoming current =
    case incoming of
        Nothing ->
            True

        Just incomingId ->
            current == incomingId


updateFirst : (pane -> Maybe (PaneUpdate pane)) -> List pane -> Maybe (PaneUpdate (List pane))
updateFirst updateOne panes =
    case panes of
        [] ->
            Nothing

        pane :: rest ->
            case updateOne pane of
                Just result ->
                    Just
                        { pane = result.pane :: rest
                        , cmd = result.cmd
                        , outMsg = result.outMsg
                        , mutation = result.mutation
                        }

                Nothing ->
                    updateFirst updateOne rest
                        |> Maybe.map
                            (\result ->
                                { pane = pane :: result.pane
                                , cmd = result.cmd
                                , outMsg = result.outMsg
                                , mutation = result.mutation
                                }
                            )


updatePane : List Pane -> InitCtx -> Msg -> Pane -> Maybe (PaneUpdate Pane)
updatePane allPanes context msg pane =
    case ( msg, pane ) of
        ( GotLoginMsg subMsg, LoginPane sub ) ->
            stepPane context
                LoginPane
                GotLoginMsg
                applyLoginOutMsg
                NoMutation
                (AuthLogin.update subMsg sub)

        ( GotSetupMsg subMsg, SetupPane sub ) ->
            stepPane context
                SetupPane
                GotSetupMsg
                applySetupOutMsg
                NoMutation
                (BootstrapSetup.update subMsg sub)

        ( GotAdminMsg subMsg, AdminPane sub ) ->
            stepPane context
                AdminPane
                GotAdminMsg
                applyAdminOutMsg
                NoMutation
                (AdminDashboard.update subMsg sub)

        ( GotAdminCreateUserMsg subMsg, AdminCreateUserPane sub ) ->
            stepPane context
                AdminCreateUserPane
                GotAdminCreateUserMsg
                applyAdminCreateUserOutMsg
                NoMutation
                (AdminCreateUser.update subMsg sub)

        ( GotAdminEditUserMsg subMsg, AdminEditUserPane userId sub ) ->
            stepPane context
                (AdminEditUserPane userId)
                GotAdminEditUserMsg
                applyAdminEditUserOutMsg
                NoMutation
                (AdminEditUser.update subMsg sub)

        ( GotDiaryMsg subMsg, DiaryPane paneId sub ) ->
            let
                result : ( DiaryDay.Model, Cmd DiaryDay.Msg, DiaryDay.OutMsg )
                result =
                    DiaryDay.update subMsg sub

                mutation : Mutation
                mutation =
                    case third result of
                        DiaryDay.LogsCopied date DiaryDay.DiaryUpdated ->
                            RefreshCalendar date

                        DiaryDay.LogsCopied date DiaryDay.DiaryNeedsReload ->
                            RefreshDiaryAndCalendar date

                        _ ->
                            NoMutation
            in
            stepPane context (DiaryPane paneId) GotDiaryMsg applyDiaryOutMsg mutation result

        ( GotDiaryCalendarMsg subMsg, DiaryCalendarPane month sub ) ->
            stepPane context
                (DiaryCalendarPane month)
                GotDiaryCalendarMsg
                applyDiaryCalendarOutMsg
                NoMutation
                (DiaryCalendar.update subMsg sub)

        ( GotNutritionDetailsMsg subMsg, NutritionDetailsPane date sub ) ->
            stepPane context
                (NutritionDetailsPane date)
                GotNutritionDetailsMsg
                applyNutritionDetailsOutMsg
                NoMutation
                (NutritionDetails.update subMsg sub)

        ( GotGoalsSettingsMsg subMsg, GoalsSettingsPane date sub ) ->
            let
                mutation : Mutation
                mutation =
                    case subMsg of
                        GoalsSettings.SaveCompleted (Ok _) ->
                            RefreshGoals

                        _ ->
                            NoMutation
            in
            stepPane context
                (GoalsSettingsPane date)
                GotGoalsSettingsMsg
                applyGoalsSettingsOutMsg
                mutation
                (GoalsSettings.update subMsg sub)

        ( GotDiarySettingsMsg subMsg, DiarySettingsPane sub ) ->
            let
                mutation : Mutation
                mutation =
                    case subMsg of
                        DiarySettings.SaveCompleted (Ok prefs) ->
                            PrefsSaved prefs

                        _ ->
                            NoMutation
            in
            stepPane context
                DiarySettingsPane
                GotDiarySettingsMsg
                applyDiarySettingsOutMsg
                mutation
                (DiarySettings.update subMsg sub)

        ( GotLibraryMsg subMsg, LibraryPane sub ) ->
            stepPane context
                LibraryPane
                GotLibraryMsg
                applyLibraryOutMsg
                NoMutation
                (Library.update subMsg sub)

        ( GotSettingsLandingMsg subMsg, SettingsLandingPane sub ) ->
            stepPane context
                SettingsLandingPane
                GotSettingsLandingMsg
                applySettingsLandingOutMsg
                NoMutation
                (SettingsLanding.update subMsg sub)

        ( GotApiKeysMsg generation subMsg, ApiKeysPane currentGeneration sub ) ->
            if generation /= currentGeneration then
                Nothing

            else
                stepPane context
                    (ApiKeysPane generation)
                    (GotApiKeysMsg generation)
                    (\_ -> applyApiKeysOutMsg context generation)
                    NoMutation
                    (SettingsApiKeys.update subMsg sub)

        ( GotApiKeyCreateMsg generation subMsg, ApiKeyCreatePane currentGeneration sub ) ->
            if generation /= currentGeneration then
                Nothing

            else
                stepPane context
                    (ApiKeyCreatePane generation)
                    (GotApiKeyCreateMsg generation)
                    (\_ -> applyApiKeyCreateOutMsg context generation)
                    NoMutation
                    (SettingsApiKeyCreate.update subMsg sub)

        ( CopyTextResult generation copyId succeeded, ApiKeyCreatePane currentGeneration sub ) ->
            if generation /= currentGeneration then
                Nothing

            else
                stepPane context
                    (ApiKeyCreatePane generation)
                    (GotApiKeyCreateMsg generation)
                    (\_ -> applyApiKeyCreateOutMsg context generation)
                    NoMutation
                    (SettingsApiKeyCreate.update
                        (SettingsApiKeyCreate.CopyCompleted copyId succeeded)
                        sub
                    )

        ( GotFoodSearchMsg subMsg, FoodSearchPane sub ) ->
            let
                result : ( FoodSearch.Model, Cmd FoodSearch.Msg, FoodSearch.OutMsg )
                result =
                    FoodSearch.update subMsg sub

                mutation : Mutation
                mutation =
                    case third result of
                        FoodSearch.LogCreated log ->
                            RefreshDiaryAndCalendar log.logDate

                        _ ->
                            NoMutation
            in
            stepPane context FoodSearchPane GotFoodSearchMsg applyFoodSearchOutMsg mutation result

        ( GotFoodDetailMsg subMsg, FoodDetailPane key sub ) ->
            if not (messageMatchesPane (FoodShow.loadId subMsg) (FoodShow.modelId sub)) then
                Nothing

            else
                let
                    result : ( FoodShow.Model, Cmd FoodShow.Msg, FoodShow.OutMsg )
                    result =
                        FoodShow.update subMsg sub

                    mutation : Mutation
                    mutation =
                        case third result of
                            FoodShow.LogCreated log _ ->
                                RefreshDiaryAndCalendar log.logDate

                            _ ->
                                NoMutation
                in
                stepPane context
                    (FoodDetailPane key)
                    GotFoodDetailMsg
                    applyFoodDetailOutMsg
                    mutation
                    result

        ( GotFoodLogDetailMsg subMsg, FoodLogDetailPane logId sub ) ->
            if not (messageMatchesPane (FoodLogEntry.loadId subMsg) (FoodLogEntry.modelId sub)) then
                Nothing

            else
                let
                    result : ( FoodLogEntry.Model, Cmd FoodLogEntry.Msg, FoodLogEntry.OutMsg )
                    result =
                        FoodLogEntry.update subMsg sub

                    mutation : Mutation
                    mutation =
                        case third result of
                            FoodLogEntry.LogUpdated date ->
                                RefreshDiaryAndCalendar date

                            FoodLogEntry.LogDeleted date _ ->
                                RefreshDiaryAndCalendar date

                            _ ->
                                NoMutation
                in
                stepPane context
                    (FoodLogDetailPane logId)
                    GotFoodLogDetailMsg
                    applyFoodLogDetailOutMsg
                    mutation
                    result

        ( GotCreateAdHocLogMsg subMsg, CreateAdHocLogPane sub ) ->
            let
                result : ( CreateAdHocLog.Model, Cmd CreateAdHocLog.Msg, CreateAdHocLog.OutMsg )
                result =
                    CreateAdHocLog.update subMsg sub

                mutation : Mutation
                mutation =
                    case third result of
                        CreateAdHocLog.LogCreated log ->
                            RefreshDiaryAndCalendar log.logDate

                        _ ->
                            NoMutation
            in
            stepPane context
                CreateAdHocLogPane
                GotCreateAdHocLogMsg
                applyCreateAdHocLogOutMsg
                mutation
                result

        ( GotCreateWithAiLogMsg subMsg, CreateWithAiLogPane sub ) ->
            let
                result : ( CreateWithAiLog.Model, Cmd CreateWithAiLog.Msg, CreateWithAiLog.OutMsg )
                result =
                    CreateWithAiLog.update subMsg sub

                mutation : Mutation
                mutation =
                    case third result of
                        CreateWithAiLog.LogCreated log ->
                            RefreshDiaryAndCalendar log.logDate

                        _ ->
                            NoMutation
            in
            stepPane context
                CreateWithAiLogPane
                GotCreateWithAiLogMsg
                applyCreateWithAiLogOutMsg
                mutation
                result

        ( GotCustomFoodCreateMsg subMsg, CustomFoodCreatePane sub ) ->
            stepPane context
                CustomFoodCreatePane
                GotCustomFoodCreateMsg
                (applyCustomFoodCreateOutMsgForPanes allPanes)
                NoMutation
                (CustomFoodCreate.update subMsg sub)

        ( GotCustomFoodEditMsg subMsg, CustomFoodEditPane productId sub ) ->
            let
                matches : Bool
                matches =
                    messageMatchesPane (CustomFoodEdit.loadId subMsg) (CustomFoodEdit.modelId sub)
            in
            if not matches then
                Nothing

            else
                stepPane context
                    (CustomFoodEditPane productId)
                    GotCustomFoodEditMsg
                    applyCustomFoodEditOutMsg
                    NoMutation
                    (CustomFoodEdit.update subMsg sub)

        ( GotCustomFoodShowMsg subMsg, CustomFoodShowPane productId sub ) ->
            let
                matches : Bool
                matches =
                    messageMatchesPane (CustomFoodShow.loadId subMsg) (CustomFoodShow.modelId sub)
            in
            if not matches then
                Nothing

            else
                stepPane context
                    (CustomFoodShowPane productId)
                    GotCustomFoodShowMsg
                    applyCustomFoodShowOutMsg
                    NoMutation
                    (CustomFoodShow.update subMsg sub)

        ( GotCustomFoodsMsg subMsg, CustomFoodListPane sub ) ->
            stepPane context
                CustomFoodListPane
                GotCustomFoodsMsg
                applyCustomFoodsOutMsg
                NoMutation
                (CustomFoodList.update subMsg sub)

        ( GotMealsMsg subMsg, MealListPane sub ) ->
            stepPane context
                MealListPane
                GotMealsMsg
                applyMealsOutMsg
                NoMutation
                (MealList.update subMsg sub)

        ( GotMealCreateMsg subMsg, MealCreatePane sub ) ->
            stepPane context
                MealCreatePane
                GotMealCreateMsg
                applyMealCreateOutMsg
                NoMutation
                (MealCreate.update subMsg sub)

        ( GotMealEditMsg subMsg, MealEditPane mealId sub ) ->
            if not (messageMatchesPane (MealEdit.loadId subMsg) (MealEdit.modelId sub)) then
                Nothing

            else
                stepPane context
                    (MealEditPane mealId)
                    GotMealEditMsg
                    applyMealEditOutMsg
                    NoMutation
                    (MealEdit.update subMsg sub)

        ( GotMealDetailMsg subMsg, MealDetailPane mealId sub ) ->
            if not (messageMatchesPane (MealShow.loadId subMsg) (MealShow.modelId sub)) then
                Nothing

            else
                stepPane context
                    (MealDetailPane mealId)
                    GotMealDetailMsg
                    applyMealDetailOutMsg
                    NoMutation
                    (MealShow.update subMsg sub)

        ( GotNotFoundMsg subMsg, NotFoundPane sub ) ->
            stepPane context
                NotFoundPane
                GotNotFoundMsg
                applyNotFoundOutMsg
                NoMutation
                (NotFound.update subMsg sub)

        _ ->
            Nothing


stepPane :
    InitCtx
    -> (subModel -> Pane)
    -> (subMsg -> Msg)
    -> (InitCtx -> outMsg -> ( Cmd Msg, OutMsg ))
    -> Mutation
    -> ( subModel, Cmd subMsg, outMsg )
    -> Maybe (PaneUpdate Pane)
stepPane context toPane toMsg applyOut mutation ( subModel, subCmd, subOut ) =
    let
        ( outCmd, outMsg ) =
            applyOut context subOut
    in
    Just
        { pane = toPane subModel
        , cmd = Cmd.batch [ Cmd.map toMsg subCmd, outCmd ]
        , outMsg = outMsg
        , mutation = mutation
        }


applyMutation : Mutation -> List Pane -> Store -> ( List Pane, Store, Cmd Msg )
applyMutation mutation panes store =
    case mutation of
        NoMutation ->
            ( panes, store, Cmd.none )

        RefreshDiaryAndCalendar date ->
            refreshAfterLogMutation True date panes store

        RefreshCalendar date ->
            refreshAfterLogMutation False date panes store

        PrefsSaved prefs ->
            ( panes, Store.seed Store.prefs prefs store, Cmd.none )

        RetryLoad ->
            retryLoads panes store

        RefreshGoals ->
            let
                ( nextStore, cmd ) =
                    ensureDateData panes (Store.clearGoals store)
            in
            ( panes, nextStore, cmd )


isRetry : Msg -> Bool
isRetry msg =
    case msg of
        GotDiaryMsg DiaryDay.RetryClicked ->
            True

        GotGoalsSettingsMsg GoalsSettings.RetryClicked ->
            True

        GotDiarySettingsMsg DiarySettings.RetryClicked ->
            True

        GotFoodDetailMsg FoodShow.RetryClicked ->
            True

        GotFoodLogDetailMsg FoodLogEntry.RetryClicked ->
            True

        GotCustomFoodShowMsg CustomFoodShow.RetryClicked ->
            True

        GotCustomFoodEditMsg CustomFoodEdit.RetryClicked ->
            True

        GotCustomFoodCreateMsg CustomFoodCreate.RetryCatalogClicked ->
            True

        GotCustomFoodCreateMsg (CustomFoodCreate.AssistantMsg FoodAssistantUi.RetryStatusClicked) ->
            True

        GotCreateAdHocLogMsg CreateAdHocLog.RetryCatalogClicked ->
            True

        GotCreateWithAiLogMsg CreateWithAiLog.RetryCatalogClicked ->
            True

        GotCreateWithAiLogMsg (CreateWithAiLog.AssistantMsg FoodAssistantUi.RetryStatusClicked) ->
            True

        GotMealDetailMsg MealShow.RetryClicked ->
            True

        GotMealEditMsg MealEdit.RetryClicked ->
            True

        _ ->
            False


{-| A retried pane restarts its own request, but the data it shares through the
`Store` is only fetched again once the cached failure is gone, and a pane that
went back to loading needs the successful entries poured in again.
-}
retryLoads : List Pane -> Store -> ( List Pane, Store, Cmd Msg )
retryLoads panes store =
    let
        cleared : Store
        cleared =
            Store.clearFailed store

        hydrated : List Pane
        hydrated =
            List.map
                (\pane ->
                    if paneIsBusy pane then
                        pane |> hydrateShared cleared |> hydrateDated cleared

                    else
                        pane
                )
                panes

        ( sharedStore, sharedCmd ) =
            ensureSharedData hydrated cleared

        ( datedStore, dateCmd ) =
            ensureDateData hydrated sharedStore
    in
    ( hydrated, datedStore, Cmd.batch [ sharedCmd, dateCmd ] )


{-| Suggestions for every date are dropped, not just this one: the lookback
window reaches back `latestSlotsLookbackDays`, so the changed date may be the
source of any date's suggestions.
-}
refreshAfterLogMutation : Bool -> LocalDate -> List Pane -> Store -> ( List Pane, Store, Cmd Msg )
refreshAfterLogMutation reloadDiary date panes store =
    let
        access : Store.Access (List Data.FoodLog.FoodLog)
        access =
            Store.diaryLogsAt date

        appliedLogs : Maybe (List Data.FoodLog.FoodLog)
        appliedLogs =
            if reloadDiary then
                Nothing

            else
                diaryPaneLogs date panes

        invalidated : Store
        invalidated =
            Store.clearLatestSlots
                (case appliedLogs of
                    Just logs ->
                        Store.seed access logs store

                    Nothing ->
                        Store.invalidate access store
                )

        refreshedPanes : List Pane
        refreshedPanes =
            case appliedLogs of
                Just logs ->
                    applyDayTotals date logs panes

                Nothing ->
                    panes

        ( nextStore, dateCmd ) =
            ensureDateData refreshedPanes invalidated
    in
    ( refreshedPanes, nextStore, dateCmd )


diaryPaneLogs : LocalDate -> List Pane -> Maybe (List Data.FoodLog.FoodLog)
diaryPaneLogs date panes =
    panes
        |> List.filterMap
            (\pane ->
                case pane of
                    DiaryPane paneId diary ->
                        if LocalDate.equals paneId.date date then
                            DiaryDay.currentLogs diary

                        else
                            Nothing

                    _ ->
                        Nothing
            )
        |> List.head


applyDayTotals : LocalDate -> List Data.FoodLog.FoodLog -> List Pane -> List Pane
applyDayTotals date logs panes =
    let
        msg : DiaryCalendar.Msg
        msg =
            DiaryCalendar.DayTotalsKnown date (LogSummary.fromLogs date logs)
    in
    List.map
        (\pane ->
            case pane of
                DiaryCalendarPane month calendar ->
                    DiaryCalendarPane month (modelOnly (DiaryCalendar.update msg calendar))

                _ ->
                    pane
        )
        panes


third : ( a, b, c ) -> c
third ( _, _, value ) =
    value


localCtxReceived : InitCtx -> LocalCtx -> Model -> Maybe ( Model, Cmd Msg, OutMsg )
localCtxReceived pageCtx context model =
    updateAll
        (\pane ->
            case pane of
                FoodDetailPane _ _ ->
                    updatePane model.panes
                        pageCtx
                        (GotFoodDetailMsg (FoodShow.LocalCtxReceived context))
                        pane

                FoodSearchPane _ ->
                    updatePane model.panes
                        pageCtx
                        (GotFoodSearchMsg (FoodSearch.LocalCtxReceived context))
                        pane

                CreateAdHocLogPane _ ->
                    updatePane model.panes
                        pageCtx
                        (GotCreateAdHocLogMsg (CreateAdHocLog.LocalCtxReceived context))
                        pane

                CreateWithAiLogPane _ ->
                    updatePane model.panes
                        pageCtx
                        (GotCreateWithAiLogMsg
                            (CreateWithAiLog.ReviewMsg
                                (CreateAdHocLog.LocalCtxReceived context)
                            )
                        )
                        pane

                GoalsSettingsPane _ _ ->
                    updatePane model.panes
                        pageCtx
                        (GotGoalsSettingsMsg (GoalsSettings.LocalCtxReceived context))
                        pane

                DiaryPane _ _ ->
                    todayChangedIn pageCtx model context pane (GotDiaryMsg << DiaryDay.TodayChanged)

                DiaryCalendarPane _ _ ->
                    todayChangedIn pageCtx
                        model
                        context
                        pane
                        (GotDiaryCalendarMsg << DiaryCalendar.TodayChanged)

                NutritionDetailsPane _ _ ->
                    todayChangedIn pageCtx
                        model
                        context
                        pane
                        (GotNutritionDetailsMsg << NutritionDetails.TodayChanged)

                _ ->
                    Nothing
        )
        model


{-| The browser is the only thing that knows the day has rolled over under a tab
left open overnight, so the panes that clamp navigation against "today" take it
from the same context the save paths already ask for.
-}
todayChangedIn :
    InitCtx
    -> Model
    -> LocalCtx
    -> Pane
    -> (LocalDate -> Msg)
    -> Maybe (PaneUpdate Pane)
todayChangedIn pageCtx model context pane toMsg =
    updatePane model.panes pageCtx (toMsg context.date) pane


barcodeScannerEventReceived :
    InitCtx
    -> ScannerEvent
    -> Model
    -> Maybe ( Model, Cmd Msg, OutMsg )
barcodeScannerEventReceived pageCtx event model =
    updateAll
        (\pane ->
            case pane of
                FoodSearchPane _ ->
                    updatePane model.panes
                        pageCtx
                        (GotFoodSearchMsg (FoodSearch.BarcodeScannerEventReceived event))
                        pane

                _ ->
                    Nothing
        )
        model


type alias UpdateAllResult =
    { panes : List Pane, cmds : List (Cmd Msg), outMsg : OutMsg, didUpdate : Bool, store : Store }


updateAll : (Pane -> Maybe (PaneUpdate Pane)) -> Model -> Maybe ( Model, Cmd Msg, OutMsg )
updateAll updateOne model =
    let
        step : Pane -> UpdateAllResult -> UpdateAllResult
        step pane result =
            case updateOne pane of
                Just paneResult ->
                    let
                        ( refreshed, nextStore, refreshCmd ) =
                            applyMutation paneResult.mutation [ paneResult.pane ] result.store
                    in
                    { panes = refreshed ++ result.panes
                    , cmds = Cmd.batch [ paneResult.cmd, refreshCmd ] :: result.cmds
                    , outMsg = preferOutMsg paneResult.outMsg result.outMsg
                    , didUpdate = True
                    , store = nextStore
                    }

                Nothing ->
                    { result | panes = pane :: result.panes }

        final : UpdateAllResult
        final =
            List.foldl step
                { panes = [], cmds = [], outMsg = NoOutMsg, didUpdate = False, store = model.store }
                model.panes
    in
    if final.didUpdate then
        Just
            ( { model | panes = List.reverse final.panes, store = final.store }
            , Cmd.batch (List.reverse final.cmds)
            , final.outMsg
            )

    else
        Nothing


applyLoginOutMsg : InitCtx -> AuthLogin.OutMsg -> ( Cmd Msg, OutMsg )
applyLoginOutMsg _ outMsg =
    case outMsg of
        AuthLogin.NoOp ->
            ( Cmd.none, NoOutMsg )

        AuthLogin.RequestLogin request ->
            ( Api.Auth.login request (GotLoginMsg << AuthLogin.LoginCompleted), NoOutMsg )

        AuthLogin.LoginSucceeded loginSession ->
            ( Cmd.none, LoginSucceeded loginSession )


applySetupOutMsg : InitCtx -> BootstrapSetup.OutMsg -> ( Cmd Msg, OutMsg )
applySetupOutMsg _ outMsg =
    case outMsg of
        BootstrapSetup.NoOp ->
            ( Cmd.none, NoOutMsg )

        BootstrapSetup.RequestCreateAdmin request ->
            ( Api.Auth.createAdmin request (GotSetupMsg << BootstrapSetup.CreateAdminCompleted)
            , NoOutMsg
            )

        BootstrapSetup.CreateAdminSucceeded loginSession ->
            ( Cmd.none, SetupSucceeded loginSession )


applyAdminOutMsg : InitCtx -> AdminDashboard.OutMsg -> ( Cmd Msg, OutMsg )
applyAdminOutMsg _ outMsg =
    case outMsg of
        AdminDashboard.NoOp ->
            ( Cmd.none, NoOutMsg )

        AdminDashboard.RequestUsers ->
            ( Api.Admin.listUsers (GotAdminMsg << AdminDashboard.UsersLoaded), NoOutMsg )

        AdminDashboard.Navigate route ->
            ( Cmd.none, Navigate route )

        AdminDashboard.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyAdminCreateUserOutMsg : InitCtx -> AdminCreateUser.OutMsg -> ( Cmd Msg, OutMsg )
applyAdminCreateUserOutMsg _ outMsg =
    case outMsg of
        AdminCreateUser.NoOp ->
            ( Cmd.none, NoOutMsg )

        AdminCreateUser.RequestCreateUser request ->
            ( Api.Admin.createUser request (GotAdminCreateUserMsg << AdminCreateUser.Completed)
            , NoOutMsg
            )

        AdminCreateUser.CreateSucceeded ->
            ( Cmd.none, Navigate AdminDashboard )

        AdminCreateUser.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyAdminEditUserOutMsg : InitCtx -> AdminEditUser.OutMsg -> ( Cmd Msg, OutMsg )
applyAdminEditUserOutMsg _ outMsg =
    case outMsg of
        AdminEditUser.NoOp ->
            ( Cmd.none, NoOutMsg )

        AdminEditUser.RequestUser userId ->
            ( Api.Admin.getUser userId (GotAdminEditUserMsg << AdminEditUser.UserLoaded), NoOutMsg )

        AdminEditUser.RequestResetPassword userId request ->
            ( Api.Admin.resetPassword userId
                request
                (GotAdminEditUserMsg << AdminEditUser.ResetCompleted)
            , NoOutMsg
            )

        AdminEditUser.RequestDisableUser userId ->
            ( Api.Admin.disableUser userId (GotAdminEditUserMsg << AdminEditUser.DisableCompleted)
            , NoOutMsg
            )

        AdminEditUser.RequestEnableUser userId ->
            ( Api.Admin.enableUser userId (GotAdminEditUserMsg << AdminEditUser.EnableCompleted)
            , NoOutMsg
            )

        AdminEditUser.UpdateSucceeded ->
            ( Cmd.none, Navigate AdminDashboard )

        AdminEditUser.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyDiaryOutMsg : InitCtx -> DiaryDay.OutMsg -> ( Cmd Msg, OutMsg )
applyDiaryOutMsg _ outMsg =
    case outMsg of
        DiaryDay.NoOp ->
            ( Cmd.none, NoOutMsg )

        DiaryDay.RequestDiaryData ->
            ( Cmd.none, NoOutMsg )

        DiaryDay.RequestCopyLatestSlot date requests ->
            ( Api.Logs.createLogsBatch requests (GotDiaryMsg << DiaryDay.CopyLatestCompleted date)
            , NoOutMsg
            )

        DiaryDay.LogsCopied _ refresh ->
            case refresh of
                DiaryDay.DiaryUpdated ->
                    ( Cmd.none, NoOutMsg )

                DiaryDay.DiaryNeedsReload ->
                    ( Cmd.none, NoOutMsg )

        DiaryDay.Navigate route ->
            ( Cmd.none, Navigate route )

        DiaryDay.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyDiaryCalendarOutMsg : InitCtx -> DiaryCalendar.OutMsg -> ( Cmd Msg, OutMsg )
applyDiaryCalendarOutMsg _ outMsg =
    case outMsg of
        DiaryCalendar.NoOp ->
            ( Cmd.none, NoOutMsg )

        DiaryCalendar.RequestSummary token fromDate toDate ->
            ( Api.Logs.summary { fromDate = fromDate, toDate = toDate }
                (GotDiaryCalendarMsg << DiaryCalendar.SummaryLoaded token)
            , NoOutMsg
            )

        DiaryCalendar.RequestEarlierSummary token fromDate toDate ->
            ( Api.Logs.summary { fromDate = fromDate, toDate = toDate }
                (GotDiaryCalendarMsg << DiaryCalendar.EarlierSummaryLoaded token)
            , NoOutMsg
            )

        DiaryCalendar.Navigate route ->
            ( Cmd.none, Navigate route )

        DiaryCalendar.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyNutritionDetailsOutMsg : InitCtx -> NutritionDetails.OutMsg -> ( Cmd Msg, OutMsg )
applyNutritionDetailsOutMsg _ outMsg =
    case outMsg of
        NutritionDetails.NoOp ->
            ( Cmd.none, NoOutMsg )

        NutritionDetails.RequestNutritionDetails date ->
            ( Api.NutritionDetails.get date
                (GotNutritionDetailsMsg << NutritionDetails.NutritionDetailsLoaded date)
            , NoOutMsg
            )

        NutritionDetails.Navigate route ->
            ( Cmd.none, Navigate route )

        NutritionDetails.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyDiarySettingsOutMsg : InitCtx -> DiarySettings.OutMsg -> ( Cmd Msg, OutMsg )
applyDiarySettingsOutMsg _ outMsg =
    case outMsg of
        DiarySettings.NoOp ->
            ( Cmd.none, NoOutMsg )

        DiarySettings.RequestPrefs ->
            ( Cmd.none, NoOutMsg )

        DiarySettings.RequestSave prefs ->
            ( Api.DiaryPrefs.put prefs (GotDiarySettingsMsg << DiarySettings.SaveCompleted)
            , NoOutMsg
            )

        DiarySettings.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyLibraryOutMsg : InitCtx -> Library.OutMsg -> ( Cmd Msg, OutMsg )
applyLibraryOutMsg _ outMsg =
    case outMsg of
        Library.Navigate route ->
            ( Cmd.none, Navigate route )


applyNotFoundOutMsg : InitCtx -> NotFound.OutMsg -> ( Cmd Msg, OutMsg )
applyNotFoundOutMsg _ outMsg =
    case outMsg of
        NotFound.Navigate route ->
            ( Cmd.none, Navigate route )


applySettingsLandingOutMsg : InitCtx -> SettingsLanding.OutMsg -> ( Cmd Msg, OutMsg )
applySettingsLandingOutMsg _ outMsg =
    case outMsg of
        SettingsLanding.NoOp ->
            ( Cmd.none, NoOutMsg )

        SettingsLanding.Navigate route ->
            ( Cmd.none, Navigate route )

        SettingsLanding.SetThemePreference preference ->
            ( Cmd.none, SetThemePreference preference )

        SettingsLanding.SetLanguage language ->
            ( Cmd.none, SetLanguage language )

        SettingsLanding.Logout ->
            ( Cmd.none, Logout )


applyApiKeysOutMsg : InitCtx -> Int -> SettingsApiKeys.OutMsg -> ( Cmd Msg, OutMsg )
applyApiKeysOutMsg _ generation outMsg =
    case outMsg of
        SettingsApiKeys.NoOp ->
            ( Cmd.none, NoOutMsg )

        SettingsApiKeys.RequestList ->
            ( Api.ApiKeys.list (GotApiKeysMsg generation << SettingsApiKeys.ApiKeysLoaded)
            , NoOutMsg
            )

        SettingsApiKeys.RequestRevoke requestId key ->
            ( Api.ApiKeys.revoke key.id
                (GotApiKeysMsg generation
                    << SettingsApiKeys.RevokeCompleted requestId key
                )
            , NoOutMsg
            )

        SettingsApiKeys.Navigate route ->
            ( Cmd.none, Navigate route )

        SettingsApiKeys.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyApiKeyCreateOutMsg :
    InitCtx
    -> Int
    -> SettingsApiKeyCreate.OutMsg
    -> ( Cmd Msg, OutMsg )
applyApiKeyCreateOutMsg _ generation outMsg =
    case outMsg of
        SettingsApiKeyCreate.NoOp ->
            ( Cmd.none, NoOutMsg )

        SettingsApiKeyCreate.RequestCreate requestId request ->
            ( Api.ApiKeys.create request
                (GotApiKeyCreateMsg generation
                    << SettingsApiKeyCreate.CreateCompleted requestId
                )
            , NoOutMsg
            )

        SettingsApiKeyCreate.CopyText copyId text ->
            ( Cmd.none, CopyText generation copyId text )

        SettingsApiKeyCreate.Navigate route ->
            ( Cmd.none, Navigate route )

        SettingsApiKeyCreate.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyGoalsSettingsOutMsg : InitCtx -> GoalsSettings.OutMsg -> ( Cmd Msg, OutMsg )
applyGoalsSettingsOutMsg _ outMsg =
    case outMsg of
        GoalsSettings.NoOp ->
            ( Cmd.none, NoOutMsg )

        GoalsSettings.RequestGoal ->
            ( Cmd.none, NoOutMsg )

        GoalsSettings.RequestLocalCtx ->
            ( Cmd.none, RequestLocalCtx )

        GoalsSettings.RequestSaveGoal request ->
            ( Api.Goals.saveGoal request (GotGoalsSettingsMsg << GoalsSettings.SaveCompleted)
            , NoOutMsg
            )

        GoalsSettings.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyFoodSearchOutMsg : InitCtx -> FoodSearch.OutMsg -> ( Cmd Msg, OutMsg )
applyFoodSearchOutMsg _ outMsg =
    case outMsg of
        FoodSearch.NoOp ->
            ( Cmd.none, NoOutMsg )

        FoodSearch.RequestSearch token request ->
            ( Api.Foods.searchFoods request (GotFoodSearchMsg << FoodSearch.SearchCompleted token)
            , NoOutMsg
            )

        FoodSearch.RequestBarcodeScanStopAndSearch token request ->
            ( Api.Foods.searchFoods request (GotFoodSearchMsg << FoodSearch.SearchCompleted token)
            , RequestBarcodeScanStop
            )

        FoodSearch.RequestBarcodeLookup token barcode ->
            ( Api.Foods.lookupBarcode barcode
                (GotFoodSearchMsg << FoodSearch.BarcodeLookupCompleted token)
            , NoOutMsg
            )

        FoodSearch.RequestCategorySuggestions token request ->
            ( Api.Foods.listCategorySuggestions request
                (GotFoodSearchMsg << FoodSearch.CategorySuggestionsCompleted token)
            , NoOutMsg
            )

        FoodSearch.RequestLocalCtx ->
            ( Cmd.none, RequestLocalCtx )

        FoodSearch.RequestRecentItems date mealSlot ->
            ( initialFoodSearchCmd date mealSlot, NoOutMsg )

        FoodSearch.RequestBarcodeScanStart ->
            ( Cmd.none, RequestBarcodeScanStart )

        FoodSearch.RequestBarcodeScanStop ->
            ( Cmd.none, RequestBarcodeScanStop )

        FoodSearch.RequestCreateLog request ->
            ( Api.Logs.createLog request (GotFoodSearchMsg << FoodSearch.QuickAddCompleted)
            , NoOutMsg
            )

        FoodSearch.LogCreated _ ->
            ( Cmd.none, NoOutMsg )

        FoodSearch.Navigate route ->
            ( Cmd.none, Navigate route )

        FoodSearch.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyFoodDetailOutMsg : InitCtx -> FoodShow.OutMsg -> ( Cmd Msg, OutMsg )
applyFoodDetailOutMsg context outMsg =
    case outMsg of
        FoodShow.NoOp ->
            ( Cmd.none, NoOutMsg )

        FoodShow.RequestInitialData productId ->
            ( Cmd.batch
                (Api.Foods.getFoodDetail productId
                    (GotFoodDetailMsg << FoodShow.FoodLoaded productId)
                    :: lastUsedFoodCmd context productId
                )
            , NoOutMsg
            )

        FoodShow.RequestLocalCtx ->
            ( Cmd.none, RequestLocalCtx )

        FoodShow.RequestCreateLog request ->
            ( Api.Logs.createLog request (GotFoodDetailMsg << FoodShow.LogCompleted), NoOutMsg )

        FoodShow.LogCreated _ route ->
            ( Cmd.none, Navigate route )

        FoodShow.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyCreateAdHocLogOutMsg : InitCtx -> CreateAdHocLog.OutMsg -> ( Cmd Msg, OutMsg )
applyCreateAdHocLogOutMsg _ outMsg =
    case outMsg of
        CreateAdHocLog.NoOp ->
            ( Cmd.none, NoOutMsg )

        CreateAdHocLog.RequestLocalCtx ->
            ( Cmd.none, RequestLocalCtx )

        CreateAdHocLog.RequestAdHocLog request ->
            ( Api.Logs.createAdHocLog request
                (GotCreateAdHocLogMsg << CreateAdHocLog.AdHocLogCompleted)
            , NoOutMsg
            )

        CreateAdHocLog.RequestCreateFood request ->
            ( Api.Foods.createCustomFood request
                (GotCreateAdHocLogMsg << CreateAdHocLog.CustomFoodCompleted)
            , NoOutMsg
            )

        CreateAdHocLog.RequestCategorySuggestions token request ->
            ( Api.Foods.listCategorySuggestions request
                (GotCreateAdHocLogMsg << CreateAdHocLog.CategorySuggestionsLoaded token)
            , NoOutMsg
            )

        CreateAdHocLog.RequestProductLog request ->
            ( Api.Logs.createLog request
                (GotCreateAdHocLogMsg << CreateAdHocLog.ProductLogCompleted)
            , NoOutMsg
            )

        CreateAdHocLog.LogCreated log ->
            ( Cmd.none, Navigate (DiaryDay (Just log.logDate) Nothing) )

        CreateAdHocLog.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyCreateWithAiLogOutMsg : InitCtx -> CreateWithAiLog.OutMsg -> ( Cmd Msg, OutMsg )
applyCreateWithAiLogOutMsg _ outMsg =
    case outMsg of
        CreateWithAiLog.NoOp ->
            ( Cmd.none, NoOutMsg )

        CreateWithAiLog.RequestAssistantStatus ->
            ( Api.FoodAssistant.getStatus
                (GotCreateWithAiLogMsg
                    << CreateWithAiLog.AssistantMsg
                    << FoodAssistantUi.StatusLoaded
                )
            , NoOutMsg
            )

        CreateWithAiLog.RequestFoodDraft purpose conversation photos ->
            ( Api.FoodAssistant.requestDraft purpose
                conversation
                photos
                (GotCreateWithAiLogMsg
                    << CreateWithAiLog.AssistantMsg
                    << FoodAssistantUi.DraftCompleted
                )
            , NoOutMsg
            )

        CreateWithAiLog.RevokePhotoPreviewUrls urls ->
            ( Cmd.none, RevokePhotoPreviewUrls urls )

        CreateWithAiLog.RequestLocalCtx ->
            ( Cmd.none, RequestLocalCtx )

        CreateWithAiLog.RequestAdHocLog request ->
            ( Api.Logs.createAdHocLog request
                (GotCreateWithAiLogMsg
                    << CreateWithAiLog.ReviewMsg
                    << CreateAdHocLog.AdHocLogCompleted
                )
            , NoOutMsg
            )

        CreateWithAiLog.RequestCreateFood request ->
            ( Api.Foods.createCustomFood request
                (GotCreateWithAiLogMsg
                    << CreateWithAiLog.ReviewMsg
                    << CreateAdHocLog.CustomFoodCompleted
                )
            , NoOutMsg
            )

        CreateWithAiLog.RequestCategorySuggestions token request ->
            ( Api.Foods.listCategorySuggestions request
                (GotCreateWithAiLogMsg
                    << CreateWithAiLog.ReviewMsg
                    << CreateAdHocLog.CategorySuggestionsLoaded token
                )
            , NoOutMsg
            )

        CreateWithAiLog.RequestProductLog request ->
            ( Api.Logs.createLog request
                (GotCreateWithAiLogMsg
                    << CreateWithAiLog.ReviewMsg
                    << CreateAdHocLog.ProductLogCompleted
                )
            , NoOutMsg
            )

        CreateWithAiLog.LogCreated log ->
            ( Cmd.none, Navigate (DiaryDay (Just log.logDate) Nothing) )

        CreateWithAiLog.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyAssistantChatOutMsg : AssistantChat.OutMsg -> ( Cmd Msg, OutMsg )
applyAssistantChatOutMsg outMsg =
    case outMsg of
        AssistantChat.NoOp ->
            ( Cmd.none, NoOutMsg )

        AssistantChat.RequestStatus ->
            ( Api.FoodAssistant.getStatus (GotAssistantChatMsg << AssistantChat.StatusLoaded)
            , NoOutMsg
            )

        AssistantChat.RequestChatCtx ->
            ( Cmd.none, RequestChatCtx )

        AssistantChat.RequestReply ticket request ->
            ( Api.AssistantChat.requestReply request
                (GotAssistantChatMsg << AssistantChat.ReplyReceived ticket)
            , NoOutMsg
            )

        AssistantChat.CancelReply ->
            ( Api.AssistantChat.cancelReply, NoOutMsg )

        AssistantChat.RequestCreateFood ticket request ->
            ( Api.Foods.createCustomFood request
                (GotAssistantChatMsg << AssistantChat.FoodSaved ticket)
            , NoOutMsg
            )

        AssistantChat.RequestProductLog ticket request ->
            ( Api.Logs.createLog request (GotAssistantChatMsg << AssistantChat.LogSaved ticket)
            , NoOutMsg
            )

        AssistantChat.RequestAdHocLog ticket request ->
            ( Api.Logs.createAdHocLog request
                (GotAssistantChatMsg << AssistantChat.LogSaved ticket)
            , NoOutMsg
            )

        AssistantChat.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyFoodLogDetailOutMsg : InitCtx -> FoodLogEntry.OutMsg -> ( Cmd Msg, OutMsg )
applyFoodLogDetailOutMsg context outMsg =
    case outMsg of
        FoodLogEntry.NoOp ->
            ( Cmd.none, NoOutMsg )

        FoodLogEntry.RequestInitialData logId ->
            ( Api.Logs.getLog logId (GotFoodLogDetailMsg << FoodLogEntry.LogLoaded logId)
            , NoOutMsg
            )

        FoodLogEntry.RequestProductDetail log productId ->
            ( Cmd.batch
                [ Api.Foods.getFoodDetail productId
                    (GotFoodLogDetailMsg << FoodLogEntry.ProductDetailLoaded)
                , lastUsedProduct log.logDate
                    log.mealSlot
                    productId
                    (GotFoodLogDetailMsg << FoodLogEntry.LastUsedLoaded log.id)
                ]
            , NoOutMsg
            )

        FoodLogEntry.RequestUpdateLog logId request ->
            ( Api.Logs.updateLog logId request (GotFoodLogDetailMsg << FoodLogEntry.UpdateCompleted)
            , NoOutMsg
            )

        FoodLogEntry.RequestDeleteLog logId ->
            ( Api.Logs.deleteLog logId (GotFoodLogDetailMsg << FoodLogEntry.DeleteCompleted)
            , NoOutMsg
            )

        FoodLogEntry.LogUpdated _ ->
            ( Cmd.none, NoOutMsg )

        FoodLogEntry.LogDeleted date route ->
            ( Cmd.none
            , Navigate
                (case context.route of
                    FoodLogEntry _ _ calendarMonth ->
                        DiaryDay (Just date) calendarMonth

                    _ ->
                        route
                )
            )

        FoodLogEntry.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyCustomFoodCreateOutMsg : InitCtx -> CustomFoodCreate.OutMsg -> ( Cmd Msg, OutMsg )
applyCustomFoodCreateOutMsg _ outMsg =
    case outMsg of
        CustomFoodCreate.NoOp ->
            ( Cmd.none, NoOutMsg )

        CustomFoodCreate.RequestInitialData ->
            ( Api.FoodAssistant.getStatus
                (GotCustomFoodCreateMsg
                    << CustomFoodCreate.AssistantMsg
                    << FoodAssistantUi.StatusLoaded
                )
            , NoOutMsg
            )

        CustomFoodCreate.RequestCreateFood request ->
            ( Api.Foods.createCustomFood request
                (GotCustomFoodCreateMsg << CustomFoodCreate.SaveCompleted)
            , NoOutMsg
            )

        CustomFoodCreate.RequestCategorySuggestions token request ->
            ( Api.Foods.listCategorySuggestions request
                (GotCustomFoodCreateMsg << CustomFoodCreate.CategorySuggestionsLoaded token)
            , NoOutMsg
            )

        CustomFoodCreate.RequestAssistantStatus ->
            ( Api.FoodAssistant.getStatus
                (GotCustomFoodCreateMsg
                    << CustomFoodCreate.AssistantMsg
                    << FoodAssistantUi.StatusLoaded
                )
            , NoOutMsg
            )

        CustomFoodCreate.RequestFoodDraft purpose conversation photos ->
            ( Api.FoodAssistant.requestDraft purpose
                conversation
                photos
                (GotCustomFoodCreateMsg
                    << CustomFoodCreate.AssistantMsg
                    << FoodAssistantUi.DraftCompleted
                )
            , NoOutMsg
            )

        CustomFoodCreate.RevokePhotoPreviewUrls urls ->
            ( Cmd.none, RevokePhotoPreviewUrls urls )

        CustomFoodCreate.Navigate route ->
            ( Cmd.none, Navigate route )

        CustomFoodCreate.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyCustomFoodCreateOutMsgForPanes :
    List Pane
    -> InitCtx
    -> CustomFoodCreate.OutMsg
    -> ( Cmd Msg, OutMsg )
applyCustomFoodCreateOutMsgForPanes panes context outMsg =
    case ( outMsg, foodSearchModel panes ) of
        ( CustomFoodCreate.Navigate (CustomFoodShow productId), Just search ) ->
            ( Cmd.none, Navigate (FoodShow productId search.date search.mealSlot Nothing) )

        _ ->
            applyCustomFoodCreateOutMsg context outMsg


foodSearchModel : List Pane -> Maybe FoodSearch.Model
foodSearchModel panes =
    panes
        |> List.filterMap
            (\pane ->
                case pane of
                    FoodSearchPane search ->
                        Just search

                    _ ->
                        Nothing
            )
        |> List.head


applyCustomFoodEditOutMsg : InitCtx -> CustomFoodEdit.OutMsg -> ( Cmd Msg, OutMsg )
applyCustomFoodEditOutMsg _ outMsg =
    case outMsg of
        CustomFoodEdit.NoOp ->
            ( Cmd.none, NoOutMsg )

        CustomFoodEdit.RequestInitialData productId ->
            ( Api.Foods.getFoodDetail productId
                (GotCustomFoodEditMsg << CustomFoodEdit.FoodLoaded productId)
            , NoOutMsg
            )

        CustomFoodEdit.RequestUpdateFood productId request ->
            ( Api.Foods.updateCustomFood productId
                request
                (GotCustomFoodEditMsg << CustomFoodEdit.SaveCompleted)
            , NoOutMsg
            )

        CustomFoodEdit.RequestCategorySuggestions token request ->
            ( Api.Foods.listCategorySuggestions request
                (GotCustomFoodEditMsg << CustomFoodEdit.CategorySuggestionsLoaded token)
            , NoOutMsg
            )

        CustomFoodEdit.Navigate route ->
            ( Cmd.none, Navigate route )

        CustomFoodEdit.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyCustomFoodsOutMsg : InitCtx -> CustomFoodList.OutMsg -> ( Cmd Msg, OutMsg )
applyCustomFoodsOutMsg _ outMsg =
    case outMsg of
        CustomFoodList.NoOp ->
            ( Cmd.none, NoOutMsg )

        CustomFoodList.RequestFoods ->
            ( Api.Foods.listCustomFoods (GotCustomFoodsMsg << CustomFoodList.FoodsLoaded)
            , NoOutMsg
            )

        CustomFoodList.Navigate route ->
            ( Cmd.none, Navigate route )

        CustomFoodList.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyCustomFoodShowOutMsg : InitCtx -> CustomFoodShow.OutMsg -> ( Cmd Msg, OutMsg )
applyCustomFoodShowOutMsg _ outMsg =
    case outMsg of
        CustomFoodShow.NoOp ->
            ( Cmd.none, NoOutMsg )

        CustomFoodShow.RequestInitialData productId ->
            ( Api.Foods.getFoodDetail productId
                (GotCustomFoodShowMsg << CustomFoodShow.FoodLoaded productId)
            , NoOutMsg
            )

        CustomFoodShow.RequestDeleteCustomFood productId ->
            ( Api.Foods.deleteCustomFood productId
                (GotCustomFoodShowMsg << CustomFoodShow.DeleteCompleted)
            , NoOutMsg
            )

        CustomFoodShow.Navigate route ->
            ( Cmd.none, Navigate route )

        CustomFoodShow.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyMealsOutMsg : InitCtx -> MealList.OutMsg -> ( Cmd Msg, OutMsg )
applyMealsOutMsg _ outMsg =
    case outMsg of
        MealList.NoOp ->
            ( Cmd.none, NoOutMsg )

        MealList.RequestMeals ->
            ( Api.Meals.listMeals (GotMealsMsg << MealList.MealsLoaded), NoOutMsg )

        MealList.Navigate route ->
            ( Cmd.none, Navigate route )

        MealList.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyMealCreateOutMsg : InitCtx -> MealCreate.OutMsg -> ( Cmd Msg, OutMsg )
applyMealCreateOutMsg _ outMsg =
    case outMsg of
        MealCreate.NoOp ->
            ( Cmd.none, NoOutMsg )

        MealCreate.FormOutMsg formOutMsg ->
            applyMealFormOutMsg { toPageMsg = GotMealCreateMsg << MealCreate.FormMsg } formOutMsg

        MealCreate.RequestCreateMeal request ->
            ( Api.Meals.createMeal request (GotMealCreateMsg << MealCreate.SaveCompleted)
            , NoOutMsg
            )

        MealCreate.Navigate route ->
            ( Cmd.none, Navigate route )

        MealCreate.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyMealEditOutMsg : InitCtx -> MealEdit.OutMsg -> ( Cmd Msg, OutMsg )
applyMealEditOutMsg _ outMsg =
    case outMsg of
        MealEdit.NoOp ->
            ( Cmd.none, NoOutMsg )

        MealEdit.FormOutMsg formOutMsg ->
            applyMealFormOutMsg { toPageMsg = GotMealEditMsg << MealEdit.FormMsg } formOutMsg

        MealEdit.RequestMeal mealId ->
            ( Cmd.batch
                [ Api.Meals.getMeal mealId (GotMealEditMsg << MealEdit.MealLoaded mealId)
                , Api.Meals.getMealNutrients { mealId = mealId, amount = "100", unit = defaultCode }
                    (GotMealEditMsg << MealEdit.NutrientPreviewLoaded mealId)
                ]
            , NoOutMsg
            )

        MealEdit.RequestUpdateMeal mealId request ->
            ( Api.Meals.updateMeal mealId request (GotMealEditMsg << MealEdit.SaveCompleted)
            , NoOutMsg
            )

        MealEdit.Navigate route ->
            ( Cmd.none, Navigate route )

        MealEdit.SessionExpired ->
            ( Cmd.none, SessionExpired )


applyMealFormOutMsg :
    { toPageMsg : MealForm.FormFieldMsg -> Msg }
    -> MealForm.FormFieldOutMsg
    -> ( Cmd Msg, OutMsg )
applyMealFormOutMsg { toPageMsg } outMsg =
    case outMsg of
        MealForm.RequestProductName productId ->
            ( Api.Foods.getFoodDetail productId (toPageMsg << MealForm.ProductNameLoaded productId)
            , NoOutMsg
            )

        MealForm.RequestProductSearch rowId token request ->
            ( Api.Foods.searchFoods request
                (toPageMsg << MealForm.ComponentSearchCompleted rowId token)
            , NoOutMsg
            )

        MealForm.RequestCategorySuggestions rowId token request ->
            ( Api.Foods.listCategorySuggestions request
                (toPageMsg << MealForm.ComponentCategoriesCompleted rowId token)
            , NoOutMsg
            )

        MealForm.RequestProductAndCats requests ->
            ( Cmd.batch
                [ Api.Foods.searchFoods requests.searchRequest
                    (toPageMsg
                        << MealForm.ComponentSearchCompleted requests.rowId requests.searchToken
                    )
                , Api.Foods.listCategorySuggestions requests.categoryRequest
                    (toPageMsg
                        << MealForm.ComponentCategoriesCompleted requests.rowId
                            requests.categoryToken
                    )
                ]
            , NoOutMsg
            )

        MealForm.FormSessionExpired ->
            ( Cmd.none, SessionExpired )


applyMealDetailOutMsg : InitCtx -> MealShow.OutMsg -> ( Cmd Msg, OutMsg )
applyMealDetailOutMsg _ outMsg =
    case outMsg of
        MealShow.NoOp ->
            ( Cmd.none, NoOutMsg )

        MealShow.RequestInitialData mealId ->
            ( Cmd.batch
                [ Api.Meals.getMeal mealId (GotMealDetailMsg << MealShow.MealLoaded mealId)
                , Api.Meals.getMealNutrients { mealId = mealId, amount = "100", unit = defaultCode }
                    (GotMealDetailMsg << MealShow.NutrientPreviewLoaded mealId)
                ]
            , NoOutMsg
            )

        MealShow.RequestNutrientPreview mealId amount unit ->
            ( Api.Meals.getMealNutrients { mealId = mealId, amount = amount, unit = unit }
                (GotMealDetailMsg << MealShow.NutrientPreviewLoaded mealId)
            , NoOutMsg
            )

        MealShow.RequestProductDetail productId ->
            ( Api.Foods.getFoodDetail productId
                (GotMealDetailMsg << MealShow.ProductDetailLoaded productId)
            , NoOutMsg
            )

        MealShow.RequestDeleteMeal mealId ->
            ( Api.Meals.deleteMeal mealId (GotMealDetailMsg << MealShow.DeleteCompleted), NoOutMsg )

        MealShow.Navigate route ->
            ( Cmd.none, Navigate route )

        MealShow.SessionExpired ->
            ( Cmd.none, SessionExpired )



-- VIEW


view : Env -> Session -> Route -> Model -> Element Msg
view env session route model =
    if model.waitingForToday then
        bootstrapView env route

    else
        Workspace.view env.device (paneViews env session model)


{-| The route-known loading body: the same plan that builds the loaded panes,
rendered as one `Skeleton.busy` status region per pane inside the normal
workspace. The plan carries each pane's role so a Phone's single contextual
detail pane is still marked `detail`.
-}
bootstrapView : Env -> Route -> Element msg
bootstrapView env route =
    let
        panes : List ( String, Workspace.PaneRole, Element msg )
        panes =
            panePlanForRoute { route = route, today = Nothing, sessionExpired = False } []
                |> List.map
                    (\plan ->
                        ( plan.key
                        , plan.role
                        , Skeleton.busy
                            { label = I18n.t env.language TidCommonLoading }
                            [ plan.skeleton env ]
                        )
                    )
    in
    Workspace.view env.device
        (if List.isEmpty panes then
            [ neutralPane env ]

         else
            panes
        )


{-| The pre-session shell. The route and session are still unknown, so it does
not promise a Diary, Admin or Login body; it only keeps the normal workspace and
gutter while the neutral skeleton loads. The persistent page root's `aria-busy`
is the primary loading signal; the `Skeleton.busy` label is the secondary
announcement.
-}
bootShell : Env -> Element msg
bootShell env =
    Workspace.view env.device [ neutralPane env ]


neutralPane : Env -> ( String, Workspace.PaneRole, Element msg )
neutralPane env =
    ( "boot"
    , Workspace.MainPane
    , Skeleton.busy
        { label = I18n.t env.language TidCommonLoading }
        [ Element.el
            [ Element.width Element.fill
            , Element.height Element.fill
            , Element.padding DesignTokens.space24
            ]
            (Element.el
                [ Element.centerX
                , Element.centerY
                , UiCommon.testId "boot-ringo-center"
                ]
                (Ringo.view env.theme (Ringo.config Ringo.Loading 120))
            )
        ]
    )


selectedDiaryDate : List Pane -> Maybe LocalDate
selectedDiaryDate panes =
    panes
        |> List.filterMap
            (\pane ->
                case pane of
                    DiaryPane paneId _ ->
                        Just paneId.date

                    _ ->
                        Nothing
            )
        |> List.head


paneViews : Env -> Session -> Model -> List ( String, Workspace.PaneRole, Element Msg )
paneViews env session model =
    let
        paneCount : Int
        paneCount =
            List.length model.panes
    in
    List.indexedMap
        (paneView env session model.chat (selectedDiaryDate model.panes) paneCount)
        model.panes


paneView :
    Env
    -> Session
    -> AssistantChat.Model
    -> Maybe LocalDate
    -> Int
    -> Int
    -> Pane
    -> ( String, Workspace.PaneRole, Element Msg )
paneView env session chat selectedDate paneCount index pane =
    ( paneKey pane
    , paneRole paneCount index pane
    , case pane of
        LoginPane sub ->
            Element.map GotLoginMsg (AuthLogin.view env sub)

        SetupPane sub ->
            Element.map GotSetupMsg (BootstrapSetup.view env sub)

        AdminPane sub ->
            Element.map GotAdminMsg (AdminDashboard.contentView env sub)

        AdminCreateUserPane sub ->
            Element.map GotAdminCreateUserMsg (AdminCreateUser.view env sub)

        AdminEditUserPane _ sub ->
            Element.map GotAdminEditUserMsg (AdminEditUser.view env sub)

        DiaryPane _ sub ->
            Element.map GotDiaryMsg (DiaryDay.contentView env sub)

        DiaryCalendarPane _ sub ->
            Element.map GotDiaryCalendarMsg
                (DiaryCalendar.contentViewWithSelection env selectedDate sub)

        NutritionDetailsPane _ sub ->
            Element.map GotNutritionDetailsMsg (NutritionDetails.view env sub)

        GoalsSettingsPane _ sub ->
            Element.map GotGoalsSettingsMsg (GoalsSettings.view env sub)

        DiarySettingsPane sub ->
            Element.map GotDiarySettingsMsg (DiarySettings.view env sub)

        LibraryPane sub ->
            Element.map GotLibraryMsg (Library.view env sub)

        SettingsLandingPane sub ->
            Element.map GotSettingsLandingMsg
                (SettingsLanding.view env { isAdmin = Auth.isAdmin session } sub)

        ApiKeysPane generation sub ->
            Element.map (GotApiKeysMsg generation) (SettingsApiKeys.view env sub)

        ApiKeyCreatePane generation sub ->
            Element.map (GotApiKeyCreateMsg generation) (SettingsApiKeyCreate.view env sub)

        FoodSearchPane sub ->
            Element.map GotFoodSearchMsg (FoodSearch.contentView env sub)

        FoodDetailPane _ sub ->
            Element.map GotFoodDetailMsg (FoodShow.contentView env sub)

        FoodLogDetailPane _ sub ->
            Element.map GotFoodLogDetailMsg (FoodLogEntry.contentView env sub)

        CreateAdHocLogPane sub ->
            Element.map GotCreateAdHocLogMsg (CreateAdHocLog.view env sub)

        CreateWithAiLogPane sub ->
            Element.map GotCreateWithAiLogMsg (CreateWithAiLog.view env sub)

        AssistantChatPane ->
            Element.map GotAssistantChatMsg (AssistantChat.view env chat)

        CustomFoodListPane sub ->
            Element.map GotCustomFoodsMsg (CustomFoodList.contentView env sub)

        CustomFoodCreatePane sub ->
            Element.map GotCustomFoodCreateMsg (CustomFoodCreate.view env sub)

        CustomFoodEditPane _ sub ->
            Element.map GotCustomFoodEditMsg (CustomFoodEdit.view env sub)

        CustomFoodShowPane _ sub ->
            Element.map GotCustomFoodShowMsg (CustomFoodShow.view env sub)

        MealListPane sub ->
            Element.map GotMealsMsg (MealList.contentView env sub)

        MealCreatePane sub ->
            Element.map GotMealCreateMsg (MealCreate.view env sub)

        MealEditPane _ sub ->
            Element.map GotMealEditMsg (MealEdit.view env sub)

        MealDetailPane _ sub ->
            Element.map GotMealDetailMsg (MealShow.view env sub)

        NotFoundPane sub ->
            Element.map GotNotFoundMsg (NotFound.view env sub)

        PlaceholderPane message ->
            Element.el [ Element.padding DesignTokens.space24 ] (Element.text message)
    )


{-| Loaded-pane role map. A two-pane contextual layout always ends in the
detail pane; a standalone contextual detail route is a single pane, so its
constructor supplies the role. The boot path uses the explicit role carried by
`panePlanForRoute`; this mapping stays until the loaded path can consume the
plan too.
-}
paneRole : Int -> Int -> Pane -> Workspace.PaneRole
paneRole paneCount index pane =
    if paneCount > 1 then
        if index == paneCount - 1 then
            Workspace.DetailPane

        else
            Workspace.MainPane

    else
        singlePaneRole pane


singlePaneRole : Pane -> Workspace.PaneRole
singlePaneRole pane =
    case pane of
        FoodDetailPane _ _ ->
            Workspace.DetailPane

        FoodLogDetailPane _ _ ->
            Workspace.DetailPane

        MealDetailPane _ _ ->
            Workspace.DetailPane

        CustomFoodShowPane _ _ ->
            Workspace.DetailPane

        NutritionDetailsPane _ _ ->
            Workspace.DetailPane

        _ ->
            Workspace.MainPane


modalView : Env -> Model -> Maybe (Element Msg)
modalView env model =
    model.panes |> List.filterMap (paneModalView env model.chat) |> List.head


paneModalView : Env -> AssistantChat.Model -> Pane -> Maybe (Element Msg)
paneModalView env chat pane =
    case pane of
        FoodLogDetailPane _ sub ->
            FoodLogEntry.modalView env sub |> Maybe.map (Element.map GotFoodLogDetailMsg)

        CustomFoodShowPane _ sub ->
            CustomFoodShow.modalView env sub |> Maybe.map (Element.map GotCustomFoodShowMsg)

        CustomFoodCreatePane sub ->
            CustomFoodCreate.modalView env sub |> Maybe.map (Element.map GotCustomFoodCreateMsg)

        CreateWithAiLogPane sub ->
            CreateWithAiLog.modalView env sub |> Maybe.map (Element.map GotCreateWithAiLogMsg)

        AssistantChatPane ->
            AssistantChat.modalView env chat |> Maybe.map (Element.map GotAssistantChatMsg)

        MealDetailPane _ sub ->
            MealShow.modalView env sub |> Maybe.map (Element.map GotMealDetailMsg)

        AdminEditUserPane _ sub ->
            AdminEditUser.modalView env sub |> Maybe.map (Element.map GotAdminEditUserMsg)

        ApiKeysPane generation sub ->
            SettingsApiKeys.modalView env sub |> Maybe.map (Element.map (GotApiKeysMsg generation))

        ApiKeyCreatePane generation sub ->
            SettingsApiKeyCreate.modalView env sub
                |> Maybe.map (Element.map (GotApiKeyCreateMsg generation))

        _ ->
            Nothing



-- HELPERS


lastUsedFoodCmd : InitCtx -> String -> List (Cmd Msg)
lastUsedFoodCmd context productId =
    case context.route of
        FoodShow _ maybeDate maybeSlot _ ->
            case firstJust maybeDate context.today of
                Just date ->
                    [ lastUsedProduct date
                        maybeSlot
                        productId
                        (GotFoodDetailMsg << FoodShow.LastUsedLoaded productId)
                    ]

                Nothing ->
                    []

        _ ->
            []


firstJust : Maybe a -> Maybe a -> Maybe a
firstJust first second =
    case first of
        Just _ ->
            first

        Nothing ->
            second


lastUsedProduct :
    LocalDate
    -> Maybe MealSlot
    -> String
    -> (Result Api.Client.ApiError Api.Logs.RecentItemsResponse -> Msg)
    -> Cmd Msg
lastUsedProduct date maybeSlot productId toMsg =
    Api.Logs.lastUsedItems
        { fromDate = LocalDate.addDays -30 date
        , toDate = date
        , mealSlot = maybeSlot
        , items = [ { itemType = ItemRef.Product, id = productId } ]
        }
        toMsg


recentItemsRequest : Maybe LocalDate -> Maybe MealSlot -> Maybe Api.Logs.RecentItemsRequest
recentItemsRequest maybeDate maybeSlot =
    maybeDate
        |> Maybe.map
            (\toDate ->
                { fromDate = LocalDate.addDays -30 toDate
                , toDate = toDate
                , mealSlot = maybeSlot
                }
            )

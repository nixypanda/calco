module Page exposing
    ( Model
    , Msg
    , OutMsg(..)
    , bootShell
    , init
    , isBusy
    , modalView
    , subscriptions
    , update
    , view
    , visiblePanes
    )

{-| The pages the core shows, and the little each keeps for itself: which menu
is open.
-}

import Action exposing (Action(..))
import Core.Event as Event exposing (Event)
import Core.LibraryKind as LibraryKind
import Core.PageEvent as PageEvent exposing (PageEvent)
import Core.PageView as PageView
import Core.PaneView exposing (PaneView)
import Core.Status as Status exposing (Status)
import Core.ViewModel exposing (ViewModel)
import Data.Route as Route exposing (Route(..))
import Element exposing (Element)
import I18n
import Json.Decode as Decode
import Page.AssistantChat
import Page.CustomFood.List
import Page.CustomFood.Show
import Page.Diary.Calendar
import Page.Diary.Day
import Page.Diary.Settings
import Page.Food.Search
import Page.Food.Show
import Page.FoodEditor
import Page.FoodLog.Entry
import Page.Goals.Settings
import Page.Library
import Page.Meal.Editor
import Page.Meal.List
import Page.Meal.Show
import Page.NotFound
import Page.NutritionDetails
import Page.Settings.ApiKeyCreate
import Page.Settings.ApiKeys
import Page.Settings.Landing as Landing
import Page.Users.CreateUser
import Page.Users.Dashboard
import Page.Users.EditUser
import Page.Users.SignIn
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Ringo as Ringo
import Ui.Skeleton as Skeleton
import Ui.Theme as Theme
import Ui.Workspace as Workspace



-- MODEL


type alias Model =
    { menu : Maybe ( Int, String )
    , settings : Landing.Model
    }


init : Model
init =
    { menu = Nothing, settings = Landing.init }


{-| Oldest first, so the last one is the page the address names.
-}
visiblePanes : Element.Device -> ViewModel -> List PaneView
visiblePanes device view_ =
    let
        current : List PaneView
        current =
            List.drop (List.length view_.panes - 1) view_.panes
    in
    if device.class == Element.Desktop || device.class == Element.BigDesktop then
        List.filter (\pane -> Just pane.id == view_.side) view_.panes ++ current

    else
        current



-- UPDATE


type Msg
    = GotAction Int (Action PageEvent)
    | GotSettingsMsg Landing.Msg


type OutMsg
    = NoOutMsg
    | Tell Event
    | OpenPath String
    | KeepPhotos { files : Decode.Value, event : Event }
    | SetThemePreference Theme.Preference
    | SetLanguage Language
    | Logout


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        GotAction pane action ->
            case action of
                Send event ->
                    send pane event model

                ToggleMenu id ->
                    ( { model
                        | menu =
                            if model.menu == Just ( pane, id ) then
                                Nothing

                            else
                                Just ( pane, id )
                      }
                    , Cmd.none
                    , NoOutMsg
                    )

                Choose event ->
                    send pane event model

                KeepFiles files event ->
                    ( { model | menu = Nothing }
                    , Cmd.none
                    , KeepPhotos
                        { files = files, event = Event.Page { pane = pane, event = event } }
                    )

                Highlight suggestion ->
                    ( { model | menu = Maybe.map (Tuple.pair pane) suggestion }
                    , Cmd.none
                    , NoOutMsg
                    )

                Open route ->
                    ( init, Cmd.none, OpenPath (Route.routeToPath route) )

                Retry ->
                    ( model, Cmd.none, Tell Event.Retry )

        GotSettingsMsg settingsMsg ->
            let
                ( settings, cmd, outMsg ) =
                    Landing.update settingsMsg model.settings
            in
            ( { model | settings = settings }
            , Cmd.map GotSettingsMsg cmd
            , case outMsg of
                Landing.NoOp ->
                    NoOutMsg

                Landing.Navigate route ->
                    OpenPath (Route.routeToPath route)

                Landing.SetThemePreference preference ->
                    SetThemePreference preference

                Landing.SetLanguage language ->
                    SetLanguage language

                Landing.Logout ->
                    Logout
            )


send : Int -> PageEvent -> Model -> ( Model, Cmd Msg, OutMsg )
send pane event model =
    ( { model | menu = Nothing }, Cmd.none, Tell (Event.Page { pane = pane, event = event }) )



-- SUBSCRIPTIONS


subscriptions : List PaneView -> Model -> Sub Msg
subscriptions panes model =
    Sub.batch
        (Sub.map GotSettingsMsg (Landing.subscriptions model.settings)
            :: List.map paneSubscriptions panes
        )


paneSubscriptions : PaneView -> Sub Msg
paneSubscriptions pane =
    let
        on : (event -> PageEvent) -> Sub (Action event) -> Sub Msg
        on toEvent =
            Sub.map (GotAction pane.id << Action.map toEvent)
    in
    case pane.page of
        PageView.SignIn page ->
            on PageEvent.SignIn (Page.Users.SignIn.subscriptions page)

        PageView.CreateUser page ->
            on PageEvent.CreateUser (Page.Users.CreateUser.subscriptions page)

        _ ->
            Sub.none



-- VIEW


view : Env -> { isAdmin : Bool } -> List PaneView -> Model -> Element Msg
view env viewer panes model =
    Workspace.view env.device
        (List.map
            (\pane ->
                ( String.fromInt pane.id
                , paneRole panes pane
                , paneView env viewer model panes pane
                )
            )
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
    Workspace.view env.device
        [ ( "boot"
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
        ]


paneRole : List PaneView -> PaneView -> Workspace.PaneRole
paneRole panes pane =
    let
        isDetail : Bool
        isDetail =
            if List.length panes > 1 then
                List.head panes /= Just pane

            else
                case pane.page of
                    PageView.Food _ ->
                        True

                    PageView.LogEntry _ ->
                        True

                    PageView.Meal _ ->
                        True

                    PageView.CustomFood _ ->
                        True

                    PageView.Details _ ->
                        True

                    PageView.Search _ ->
                        case Route.fromPath pane.path of
                            FoodSearch (Just _) _ ->
                                True

                            _ ->
                                False

                    _ ->
                        False
    in
    if isDetail then
        Workspace.DetailPane

    else
        Workspace.MainPane


paneView : Env -> { isAdmin : Bool } -> Model -> List PaneView -> PaneView -> Element Msg
paneView env viewer model panes pane =
    let
        on : (event -> PageEvent) -> Element (Action event) -> Element Msg
        on toEvent =
            Element.map (GotAction pane.id << Action.map toEvent)

        menu : Maybe String
        menu =
            model.menu
                |> Maybe.andThen
                    (\( owner, id ) ->
                        if owner == pane.id then
                            Just id

                        else
                            Nothing
                    )
    in
    case pane.page of
        PageView.Blank ->
            blankView env viewer model pane

        PageView.Search page ->
            on PageEvent.Search (Page.Food.Search.view env menu page)

        PageView.Food page ->
            on PageEvent.Food (Page.Food.Show.view env menu page)

        PageView.LogEntry page ->
            on PageEvent.LogEntry (Page.FoodLog.Entry.view env menu page)

        PageView.Library page ->
            on PageEvent.Library
                (case page.kind of
                    LibraryKind.Foods ->
                        Page.CustomFood.List.view env page

                    LibraryKind.Meals ->
                        Page.Meal.List.view env page
                )

        PageView.CustomFood page ->
            on PageEvent.CustomFood (Page.CustomFood.Show.view env page)

        PageView.FoodEditor page ->
            on PageEvent.FoodEditor
                (Page.FoodEditor.view env menu (Route.fromPath pane.path) page)

        PageView.Meal page ->
            on PageEvent.Meal (Page.Meal.Show.view env menu page)

        PageView.MealEditor page ->
            on PageEvent.MealEditor (Page.Meal.Editor.view env menu (Route.fromPath pane.path) page)

        PageView.Diary page ->
            on PageEvent.Diary (Page.Diary.Day.contentView env page)

        PageView.Calendar page ->
            on PageEvent.Calendar (Page.Diary.Calendar.contentView env (diaryDate panes) page)

        PageView.Details page ->
            on PageEvent.Details (Page.NutritionDetails.view env page)

        PageView.SignIn page ->
            on PageEvent.SignIn (Page.Users.SignIn.view env page)

        PageView.Users page ->
            on PageEvent.Users (Page.Users.Dashboard.contentView env page)

        PageView.CreateUser page ->
            on PageEvent.CreateUser (Page.Users.CreateUser.view env page)

        PageView.EditUser page ->
            on PageEvent.EditUser (Page.Users.EditUser.view env page)

        PageView.Goals page ->
            on PageEvent.Goals (Page.Goals.Settings.view env page)

        PageView.MealSlots page ->
            on PageEvent.MealSlots (Page.Diary.Settings.view env page)

        PageView.ApiKeys page ->
            on PageEvent.ApiKeys (Page.Settings.ApiKeys.view env page)

        PageView.NewApiKey page ->
            on PageEvent.NewApiKey (Page.Settings.ApiKeyCreate.view env menu page)

        PageView.Chat page ->
            on PageEvent.Chat (Page.AssistantChat.view env menu page)


{-| The day open beside the calendar.
-}
diaryDate : List PaneView -> Maybe String
diaryDate =
    List.filterMap
        (\pane ->
            case pane.page of
                PageView.Diary page ->
                    Just page.date

                _ ->
                    Nothing
        )
        >> List.head


{-| Pages with nothing for the core to decide.
-}
blankView : Env -> { isAdmin : Bool } -> Model -> PaneView -> Element Msg
blankView env viewer model pane =
    case Route.fromPath pane.path of
        Library ->
            Element.map (GotAction pane.id) (Page.Library.view env)

        Settings ->
            Element.map GotSettingsMsg (Landing.view env viewer model.settings)

        _ ->
            Element.map (GotAction pane.id) (Page.NotFound.view env)


modalView : Env -> List PaneView -> Maybe (Element Msg)
modalView env panes =
    panes |> List.filterMap (paneModalView env) |> List.head


paneModalView : Env -> PaneView -> Maybe (Element Msg)
paneModalView env pane =
    let
        on : (event -> PageEvent) -> Maybe (Element (Action event)) -> Maybe (Element Msg)
        on toEvent =
            Maybe.map (Element.map (GotAction pane.id << Action.map toEvent))
    in
    case pane.page of
        PageView.LogEntry page ->
            on PageEvent.LogEntry (Page.FoodLog.Entry.modalView env page)

        PageView.CustomFood page ->
            on PageEvent.CustomFood (Page.CustomFood.Show.modalView env page)

        PageView.Meal page ->
            on PageEvent.Meal (Page.Meal.Show.modalView env page)

        PageView.Chat page ->
            on PageEvent.Chat (Page.AssistantChat.modalView env page)

        PageView.EditUser page ->
            on PageEvent.EditUser (Page.Users.EditUser.modalView env page)

        PageView.ApiKeys page ->
            on PageEvent.ApiKeys (Page.Settings.ApiKeys.modalView env page)

        PageView.NewApiKey page ->
            on PageEvent.NewApiKey (Page.Settings.ApiKeyCreate.modalView env page)

        _ ->
            Nothing


{-| Whether the page is still waiting for what it shows first. A failed load is
settled.
-}
isBusy : PaneView -> Bool
isBusy pane =
    let
        loading : { page | status : Status } -> Bool
        loading page =
            page.status == Status.Loading
    in
    case pane.page of
        PageView.Diary page ->
            page.days
                |> List.any (\day -> day.date == page.date && day.status == Status.Loading)

        PageView.Food page ->
            loading page

        PageView.LogEntry page ->
            loading page

        PageView.Library page ->
            loading page

        PageView.CustomFood page ->
            loading page

        PageView.FoodEditor page ->
            loading page

        PageView.Meal page ->
            loading page

        PageView.MealEditor page ->
            loading page

        PageView.Chat page ->
            loading page

        PageView.Calendar page ->
            loading page

        PageView.Details page ->
            loading page

        PageView.Users page ->
            loading page

        PageView.EditUser page ->
            loading page

        PageView.Goals page ->
            loading page

        PageView.MealSlots page ->
            loading page

        PageView.ApiKeys page ->
            loading page

        _ ->
            False

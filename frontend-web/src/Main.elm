port module Main exposing
    ( Flags
    , Model
    , Msg
    , ViewConfig
    , classifyDevice
    , envForModel
    , main
    , reclassifyDevice
    , reclassifyViewport
    , themeMenuImplicitFocusTarget
    )

{-| Draws what the Rust core decides, and tells it what the user did. What is
only about drawing stays here: the theme, the window size and open menus.
-}

import Browser
import Browser.Dom
import Browser.Events
import Browser.Navigation as Nav
import Chrome
import Core.AppTab as AppTab
import Core.ErrorPose as ErrorPose
import Core.Event as Event exposing (Event)
import Core.Language
import Core.PaneView exposing (PaneView)
import Core.Problem exposing (Problem)
import Core.ViewModel as ViewModel exposing (ViewModel)
import Data.Account exposing (Account)
import Data.Route as Route exposing (Route)
import Element exposing (Element)
import Element.Background as Background
import Element.Font as Font
import Html
import Html.Attributes
import I18n
import Json.Decode as Decode
import Json.Encode as Encode
import Page
import Task
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language(..), parseLanguage)
import Ui.Button as Button
import Ui.Common as UiCommon exposing (uiClass)
import Ui.Css as Css
import Ui.Env as Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Theme as Theme exposing (Theme)
import Ui.ThemeChoice as ThemeChoice
import Ui.Typography as Typography
import Url exposing (Url)
import Version
import View.Chrome
import View.Problem as Problem



-- MODEL


type alias Flags =
    { windowWidth : Int
    , windowHeight : Int
    , themeMode : String
    , systemPrefersDark : Bool
    , language : String
    }


type alias Model =
    { core : Maybe ViewModel
    , page : Page.Model
    , chrome : Chrome.Model
    , themeState : Theme.State
    , viewConfig : ViewConfig
    , version : Version.Model
    }


{-| The independent, non-theme inputs to `Ui.Env`. They are stored directly
instead of inside a resolved env so the effective palette exists only as a
derived value.
-}
type alias ViewConfig =
    { device : Element.Device
    , viewport : Env.Viewport
    , language : Language
    }


init : Flags -> Url -> Nav.Key -> ( Model, Cmd Msg )
init flags _ _ =
    let
        ( versionModel, versionCmd ) =
            Version.init
    in
    ( { core = Nothing
      , page = Page.init
      , chrome = Chrome.init
      , themeState = Theme.fromFlags flags.themeMode flags.systemPrefersDark
      , viewConfig =
            { device = classifyDevice flags.windowWidth flags.windowHeight
            , viewport = Env.viewportForWidth flags.windowWidth
            , language =
                parseLanguage flags.language
                    |> Result.withDefault I18n.defaultLanguage
            }
      , version = versionModel
      }
    , Cmd.map GotVersionMsg versionCmd
    )


{-| The single projection from canonical model state to the ambient view
context. `Theme.State` stays authoritative and the effective palette is
resolved here, so a stored env cannot drift from the saved preference or the
latest system scheme.
-}
envForModel : { model | themeState : Theme.State, viewConfig : ViewConfig } -> Env
envForModel model =
    { theme = Theme.forState model.themeState
    , device = model.viewConfig.device
    , viewport = model.viewConfig.viewport
    , language = model.viewConfig.language
    }



-- UPDATE


type Msg
    = LinkClicked Browser.UrlRequest
    | WentBack Url
    | GotCoreView Decode.Value
    | ScrollToTopCompleted
    | FocusCompleted
    | EscapePressed
    | WindowResized Int Int
    | BootRetryClicked
    | ErrorDismissed
    | GotPageMsg Page.Msg
    | GotSystemTheme Bool
    | GotChromeMsg Chrome.Msg
    | GotVersionMsg Version.Msg


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        LinkClicked (Browser.Internal url) ->
            ( { model | chrome = Chrome.close model.chrome }, openPath (pathOf url) )

        LinkClicked (Browser.External href) ->
            ( model, Nav.load href )

        WentBack url ->
            ( model, tell (Event.Navigated (pathOf url)) )

        GotCoreView value ->
            case Decode.decodeValue ViewModel.decoder value of
                Ok view_ ->
                    showView view_ model

                Err error ->
                    ( model, reportError (Decode.errorToString error) )

        ScrollToTopCompleted ->
            ( model, Cmd.none )

        FocusCompleted ->
            ( model, Cmd.none )

        EscapePressed ->
            stepChromeUpdate Chrome.EscapePressed model

        WindowResized width height ->
            let
                viewConfig : ViewConfig
                viewConfig =
                    reclassifyViewConfig width height model.viewConfig

                chrome : Chrome.Model
                chrome =
                    Chrome.closeOnLayoutChange
                        model.viewConfig.device
                        viewConfig.device
                        model.chrome
            in
            if viewConfig == model.viewConfig && chrome == model.chrome then
                ( model, Cmd.none )

            else
                ( { model | viewConfig = viewConfig, chrome = chrome }
                , themeMenuImplicitFocusCmd model.chrome chrome
                )

        BootRetryClicked ->
            ( model, tell Event.Retry )

        ErrorDismissed ->
            ( model, tell Event.DismissError )

        GotPageMsg pageMsg ->
            let
                ( page, cmd, outMsg ) =
                    Page.update pageMsg model.page

                ( nextModel, outCmd ) =
                    applyPageOutMsg outMsg { model | page = page }
            in
            ( nextModel, Cmd.batch [ Cmd.map GotPageMsg cmd, outCmd ] )

        GotSystemTheme systemPrefersDark ->
            let
                themeState : Theme.State
                themeState =
                    Theme.setSystemPrefersDark systemPrefersDark model.themeState
            in
            if themeState == model.themeState then
                ( model, Cmd.none )

            else
                ( { model | themeState = themeState }, Cmd.none )

        GotChromeMsg chromeMsg ->
            stepChromeUpdate chromeMsg model

        GotVersionMsg versionMsg ->
            let
                ( version, cmd, outMsg ) =
                    Version.update versionMsg model.version
            in
            case outMsg of
                Version.NoOutMsg ->
                    ( { model | version = version }, Cmd.map GotVersionMsg cmd )

                Version.ReloadPage ->
                    ( { model | version = version }, reloadPage () )


{-| A new page closes the menus of the old one. With one pane on screen the
document scrolls, so the page starts at its top; two panes each keep their own
scroll. Back and forward follow the same rule, because `index.js` turns the
browser's own restoration off.
-}
showView : ViewModel -> Model -> ( Model, Cmd Msg )
showView view_ model =
    if Maybe.andThen currentPath model.core == currentPath view_ then
        ( { model | core = Just view_ }, Cmd.none )

    else
        let
            chrome : Chrome.Model
            chrome =
                Chrome.close model.chrome

            scroll : Cmd Msg
            scroll =
                if List.length (Page.visiblePanes model.viewConfig.device view_) == 1 then
                    Task.attempt (\_ -> ScrollToTopCompleted) (Browser.Dom.setViewport 0 0)

                else
                    Cmd.none
        in
        ( { model | core = Just view_, page = Page.init, chrome = chrome }
        , Cmd.batch [ scroll, themeMenuImplicitFocusCmd model.chrome chrome ]
        )


currentPath : ViewModel -> Maybe String
currentPath view_ =
    view_.panes |> List.reverse |> List.head |> Maybe.map .path


pathOf : Url -> String
pathOf url =
    url.path
        ++ (url.query |> Maybe.map ((++) "?") |> Maybe.withDefault "")


tell : Event -> Cmd msg
tell =
    coreEvent << Event.encode


applyPageOutMsg : Page.OutMsg -> Model -> ( Model, Cmd Msg )
applyPageOutMsg outMsg model =
    case outMsg of
        Page.NoOutMsg ->
            ( model, Cmd.none )

        Page.Tell event ->
            ( model, tell event )

        Page.OpenPath path ->
            ( model, openPath path )

        Page.KeepPhotos { files, event } ->
            ( model
            , photosChosen
                (Encode.object [ ( "files", files ), ( "event", Event.encode event ) ])
            )

        Page.SetThemePreference preference ->
            setThemePreference preference model

        Page.SetLanguage language ->
            setLanguage language model

        Page.Logout ->
            ( model, tell Event.Logout )


{-| A drag emits resize events continuously, but the app only renders from the
classified device and viewport category. Returning `Nothing` when the
classification is unchanged leaves the model untouched so Elm can skip the
re-render.
-}
reclassifyDevice : Int -> Int -> Element.Device -> Maybe Element.Device
reclassifyDevice width height current =
    let
        next : Element.Device
        next =
            classifyDevice width height
    in
    if next == current then
        Nothing

    else
        Just next


{-| Same comparison for the coarse viewport category, so moving from 375px to
485px does not churn the model while crossing 359/360px still does.
-}
reclassifyViewport : Int -> Env.Viewport -> Maybe Env.Viewport
reclassifyViewport width current =
    let
        next : Env.Viewport
        next =
            Env.viewportForWidth width
    in
    if next == current then
        Nothing

    else
        Just next


reclassifyViewConfig : Int -> Int -> ViewConfig -> ViewConfig
reclassifyViewConfig width height viewConfig =
    { viewConfig
        | device =
            reclassifyDevice width height viewConfig.device
                |> Maybe.withDefault viewConfig.device
        , viewport =
            reclassifyViewport width viewConfig.viewport
                |> Maybe.withDefault viewConfig.viewport
    }


{-| Classify from width so changing viewport height cannot unexpectedly enable
the two-pane workspace. The desktop threshold leaves enough horizontal room
for two useful panes after workspace padding and spacing are applied.
-}
classifyDevice : Int -> Int -> Element.Device
classifyDevice width height =
    { class =
        if width < 600 then
            Element.Phone

        else if width < 1440 then
            Element.Tablet

        else if width <= 1920 then
            Element.Desktop

        else
            Element.BigDesktop
    , orientation =
        if width < height then
            Element.Portrait

        else
            Element.Landscape
    }


stepChromeUpdate : Chrome.Msg -> Model -> ( Model, Cmd Msg )
stepChromeUpdate chromeMsg model =
    let
        ( chrome, outMsg ) =
            Chrome.update chromeMsg model.chrome

        ( nextModel, outCmd ) =
            applyChromeOutMsg outMsg { model | chrome = chrome }
    in
    ( nextModel, Cmd.batch [ outCmd, chromeFocusCmd chromeMsg model.chrome chrome ] )


chromeFocusCmd : Chrome.Msg -> Chrome.Model -> Chrome.Model -> Cmd Msg
chromeFocusCmd chromeMsg previous next =
    case Chrome.focusTargetAfter chromeMsg previous next of
        Just id ->
            focusElement id

        Nothing ->
            Cmd.none


{-| Browser history and a Phone/large-layout switch close chrome without a
Chrome message. If either removes the open theme menu while it still owns
focus, put focus back on the compact trigger instead of dropping it on the
document body. Focus leaving the chooser closes it first, and outside clicks
arrive as `ThemeMenuClosed` after focus has moved, so neither uses this
recovery.
-}
themeMenuImplicitFocusTarget : Chrome.Model -> Chrome.Model -> Maybe String
themeMenuImplicitFocusTarget previous next =
    if Chrome.isThemeMenuOpen previous && not (Chrome.isThemeMenuOpen next) then
        Just ThemeChoice.compactTriggerId

    else
        Nothing


themeMenuImplicitFocusCmd : Chrome.Model -> Chrome.Model -> Cmd Msg
themeMenuImplicitFocusCmd previous next =
    case themeMenuImplicitFocusTarget previous next of
        Just id ->
            focusElement id

        Nothing ->
            Cmd.none


focusElement : String -> Cmd Msg
focusElement id =
    Browser.Dom.focus id |> Task.attempt (\_ -> FocusCompleted)


applyChromeOutMsg : Chrome.OutMsg -> Model -> ( Model, Cmd Msg )
applyChromeOutMsg outMsg model =
    case outMsg of
        Chrome.NoOutMsg ->
            ( model, Cmd.none )

        Chrome.Navigate route ->
            ( { model | page = Page.init }, openPath (Route.routeToPath route) )

        Chrome.Logout ->
            ( model, tell Event.Logout )

        Chrome.SetThemePreference preference ->
            setThemePreference preference model

        Chrome.SetLanguage language ->
            setLanguage language model


setThemePreference : Theme.Preference -> Model -> ( Model, Cmd Msg )
setThemePreference preference model =
    if preference == Theme.savedPreference model.themeState then
        ( model, Cmd.none )

    else
        let
            nextThemeState : Theme.State
            nextThemeState =
                Theme.selectPreference preference model.themeState
        in
        ( { model | themeState = nextThemeState }
        , persistThemeMode (Theme.preferenceToString preference)
        )


setLanguage : Language -> Model -> ( Model, Cmd Msg )
setLanguage language model =
    let
        viewConfig : ViewConfig
        viewConfig =
            model.viewConfig
    in
    ( { model | viewConfig = { viewConfig | language = language } }
    , Cmd.batch
        [ persistLanguage (I18n.languageCode language)
        , tell
            (Event.SetLanguage
                (case language of
                    EN_US ->
                        Core.Language.English

                    HI_IN ->
                        Core.Language.Hindi
                )
            )
        ]
    )



-- VIEW


view : Model -> Browser.Document Msg
view model =
    let
        env : Env
        env =
            envForModel model

        panes : List PaneView
        panes =
            visiblePanes model

        account : Maybe Account
        account =
            model.core |> Maybe.andThen accountOf

        route : Route
        route =
            model.core
                |> Maybe.andThen currentPath
                |> Maybe.map Route.fromPath
                |> Maybe.withDefault Route.Root

        chromeSuppressed : Bool
        chromeSuppressed =
            List.isEmpty panes

        modal : Maybe (Element Msg)
        modal =
            case ( panes, model.core |> Maybe.andThen .startError ) of
                ( _ :: _, Just problem ) ->
                    Just (signOutFailed env problem)

                _ ->
                    Page.modalView env panes |> Maybe.map (Element.map GotPageMsg)

        updateBanner : Maybe (Element Msg)
        updateBanner =
            if model.version.updateAvailable then
                Just
                    (View.Chrome.updateBanner env (GotVersionMsg Version.ReloadPageRequested))

            else
                Nothing
    in
    { title = "CalCo"
    , body =
        [ Html.node "style"
            []
            [ Html.text
                ("html, body { background: "
                    ++ UiCommon.toCssColor env.theme.paper
                    ++ "; } :root { background: "
                    ++ UiCommon.toCssColor env.theme.paper
                    ++ "; "
                    ++ Css.themeCssVariables env.theme
                    ++ "; }"
                )
            ]
        , Element.layoutWith
            { options =
                [ Element.focusStyle
                    { borderColor = Nothing, backgroundColor = Nothing, shadow = Nothing }
                ]
            }
            (modalLayoutAttrs modal
                ++ bottomNavAttrs modal env route account chromeSuppressed
            )
          <|
            uiLayout env.theme
                (modalContentAttrs modal)
                (Chrome.viewFrame env
                    model.chrome
                    account
                    route
                    chromeSuppressed
                    (List.isEmpty panes || List.any Page.isBusy panes)
                    updateBanner
                    (pageView env account panes model)
                    GotChromeMsg
                )
        ]
    }


visiblePanes : Model -> List PaneView
visiblePanes model =
    model.core
        |> Maybe.map (Page.visiblePanes model.viewConfig.device)
        |> Maybe.withDefault []


accountOf : ViewModel -> Maybe Account
accountOf view_ =
    view_.username
        |> Maybe.map
            (\username ->
                { username = username
                , isAdmin = List.any (.tab >> (==) AppTab.Admin) view_.tabs
                }
            )


pageView : Env -> Maybe Account -> List PaneView -> Model -> Element Msg
pageView env account panes model =
    case ( panes, model.core |> Maybe.andThen .startError ) of
        ( [], Just problem ) ->
            bootPanel env problem

        ( [], Nothing ) ->
            Page.bootShell env

        _ ->
            Page.view env
                { isAdmin = account |> Maybe.map .isAdmin |> Maybe.withDefault False }
                panes
                model.page
                |> Element.map GotPageMsg


{-| Starting failed, so there is no page yet and no chrome around this.
-}
bootPanel : Env -> Problem -> Element Msg
bootPanel env problem =
    Feedback.statePanel env.theme
        env.language
        { pose = Problem.pose problem.pose
        , title = problem.title
        , body =
            if problem.pose == ErrorPose.Unreachable then
                I18n.t env.language TidRingoBodyUnreachable

            else
                problem.message
        , action = Just { label = TidUiRetry, onPress = BootRetryClicked }
        }


{-| The server still holds the session, so the page stays as it was.
-}
signOutFailed : Env -> Problem -> Element Msg
signOutFailed env problem =
    Feedback.modalOverlay env.theme
        { title = problem.title
        , body = [ Feedback.errorBanner env.theme problem.message ]
        , actions =
            Button.textButton env.device
                env.theme
                { tone = Button.Primary
                , width = Button.FullWidth
                , label = I18n.t env.language TidCommonCancel
                , onPress = ErrorDismissed
                , submitState = Nothing
                , submittingLabel = Nothing
                , trailing = Nothing
                }
        , onBackgroundPress = Just ErrorDismissed
        }


{-| A page dialog is rendered as a root-level `inFront` sibling of the shell
content, so the shell content can be marked inert: keyboard focus and pointer
input cannot reach the chrome or page behind the dialog while it stays
interactive.
-}
modalContentAttrs : Maybe (Element Msg) -> List (Element.Attribute Msg)
modalContentAttrs modal =
    case modal of
        Just _ ->
            [ Element.htmlAttribute (Html.Attributes.attribute "inert" "") ]

        Nothing ->
            []


{-| The bottom nav is part of the shell, so it is omitted while a dialog is
open. The page's 56px reservation comes from the separate "where the nav can
appear" predicate in `Chrome.viewFrame`, so hiding the nav for a dialog does
not shift the page.
-}
bottomNavAttrs :
    Maybe (Element Msg)
    -> Env
    -> Route
    -> Maybe Account
    -> Bool
    -> List (Element.Attribute Msg)
bottomNavAttrs modal env route account chromeSuppressed =
    case modal of
        Just _ ->
            []

        Nothing ->
            Chrome.bottomNavLayoutAttrs env account route chromeSuppressed GotChromeMsg


uiLayout : Theme -> List (Element.Attribute msg) -> Element msg -> Element msg
uiLayout theme extraAttrs content =
    Element.column
        [ Element.width Element.fill
        , Element.height Element.fill
        , Background.color theme.paper
        , Typography.fontFamily
        , Font.color theme.text
        , Font.size Typography.sizeBody
        , uiClass "ui-theme-root"
        ]
        [ Element.el ([ Element.width Element.fill, Element.height Element.fill ] ++ extraAttrs)
            content
        ]


modalLayoutAttrs : Maybe (Element Msg) -> List (Element.Attribute Msg)
modalLayoutAttrs modal =
    case modal of
        Just modalCard ->
            [ Element.inFront modalCard ]

        Nothing ->
            []



-- SUBSCRIPTIONS


subscriptions : Model -> Sub Msg
subscriptions model =
    Sub.batch
        [ coreView GotCoreView
        , systemThemeChanged GotSystemTheme
        , Browser.Events.onResize WindowResized
        , Browser.Events.onKeyDown (Decode.field "key" Decode.string |> Decode.andThen escape)
        , themeMenuClickAway model.chrome
        , profileMenuClickAway model.chrome
        , Sub.map GotVersionMsg Version.subscriptions
        , Sub.map GotPageMsg (Page.subscriptions (visiblePanes model) model.page)
        ]


escape : String -> Decode.Decoder Msg
escape key =
    if key == "Escape" then
        Decode.succeed EscapePressed

    else
        Decode.fail "another key"


{-| The compact theme menu is a non-modal popover, so a full-screen scrim
would make the first outside click only dismiss the menu. Listen on the
document instead: the click still reaches the page action under the pointer,
then closes the menu without moving focus. The decoder rejects clicks inside
the trigger or menu, including the opening click that is still bubbling when
this conditional subscription is installed.
-}
themeMenuClickAway : Chrome.Model -> Sub Msg
themeMenuClickAway chrome =
    if Chrome.isThemeMenuOpen chrome then
        Browser.Events.onClick
            (ThemeChoice.clickAwayDecoder (GotChromeMsg Chrome.ThemeMenuClosed))

    else
        Sub.none


{-| The profile menu follows the same non-modal click-away contract as the
theme menu, with its own inside-the-popover decoder.
-}
profileMenuClickAway : Chrome.Model -> Sub Msg
profileMenuClickAway chrome =
    if Chrome.isProfileMenuOpen chrome then
        Browser.Events.onClick
            (View.Chrome.profileClickAwayDecoder (GotChromeMsg Chrome.ProfileMenuClosed))

    else
        Sub.none



-- PORTS


port coreEvent : Encode.Value -> Cmd msg


port coreView : (Decode.Value -> msg) -> Sub msg


{-| Adds the page to the browser's history, then tells the core. Elm's own
`pushUrl` would report the core's moves back to it as new ones.
-}
port openPath : String -> Cmd msg


{-| The photos picked in the chat, kept in JavaScript because Elm can't shrink
them, and the event the core gets once they are there.
-}
port photosChosen : Encode.Value -> Cmd msg


port systemThemeChanged : (Bool -> msg) -> Sub msg


port persistThemeMode : String -> Cmd msg


port persistLanguage : String -> Cmd msg


port reloadPage : () -> Cmd msg


port reportError : String -> Cmd msg



-- MAIN


main : Program Flags Model Msg
main =
    Browser.application
        { init = init
        , view = view
        , update = update
        , subscriptions = subscriptions
        , onUrlRequest = LinkClicked
        , onUrlChange = WentBack
        }

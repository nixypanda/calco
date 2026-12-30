module Chrome exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , bottomNavLayoutAttrs
    , close
    , closeOnLayoutChange
    , focusTargetAfter
    , init
    , isProfileMenuOpen
    , isThemeMenuOpen
    , update
    , viewFrame
    )

import Data.Account exposing (Account)
import Data.Route exposing (Route)
import Element exposing (Device, Element)
import Element.Region as Region
import Lib.Text as Text
import Translations.Util exposing (Language)
import Ui.Common as UiCommon
import Ui.Env exposing (Env)
import Ui.Theme as Theme
import Ui.ThemeChoice
import View.Chrome



-- MODEL


type Model
    = NoMenu
    | ProfileMenu
    | ThemeMenu


init : Model
init =
    NoMenu


close : Model -> Model
close _ =
    NoMenu



-- UPDATE


type Msg
    = EscapePressed
    | ProfileClicked
    | ProfileMenuClosed
    | NavigateClicked Route
    | LogoutClicked
    | ThemeMenuClicked
    | ThemeMenuClosed
    | ThemePreferenceClicked Theme.Preference
    | LanguageClicked Language


type OutMsg
    = NoOutMsg
    | Navigate Route
    | Logout
    | SetThemePreference Theme.Preference
    | SetLanguage Language


update : Msg -> Model -> ( Model, OutMsg )
update msg model =
    case msg of
        EscapePressed ->
            ( NoMenu, NoOutMsg )

        ProfileClicked ->
            ( toggleMenu ProfileMenu model, NoOutMsg )

        ProfileMenuClosed ->
            -- A late click-away must not close a menu opened afterwards.
            if isProfileMenuOpen model then
                ( NoMenu, NoOutMsg )

            else
                ( model, NoOutMsg )

        NavigateClicked route ->
            ( NoMenu, Navigate route )

        LogoutClicked ->
            ( NoMenu, Logout )

        ThemeMenuClicked ->
            ( toggleMenu ThemeMenu model, NoOutMsg )

        ThemeMenuClosed ->
            -- A click-away queued for the old theme menu can arrive after
            -- another click opened the profile menu.
            if isThemeMenuOpen model then
                ( NoMenu, NoOutMsg )

            else
                ( model, NoOutMsg )

        ThemePreferenceClicked preference ->
            ( NoMenu, SetThemePreference preference )

        LanguageClicked language ->
            ( NoMenu, SetLanguage language )


toggleMenu : Model -> Model -> Model
toggleMenu target current =
    if current == target then
        NoMenu

    else
        target


isMenuOpen : Model -> Model -> Bool
isMenuOpen target current =
    current == target


isThemeMenuOpen : Model -> Bool
isThemeMenuOpen model =
    isMenuOpen ThemeMenu model


isProfileMenuOpen : Model -> Bool
isProfileMenuOpen model =
    isMenuOpen ProfileMenu model


{-| Where focus returns after a chrome message closes a popover. Escape goes
back to the trigger that opened the menu; choosing a theme option also returns
to the theme trigger because the focused row disappears. A click-away
dismissal or navigation leaves focus where the user put it.
-}
focusTargetAfter : Msg -> Model -> Model -> Maybe String
focusTargetAfter msg previous next =
    case ( msg, previous ) of
        ( EscapePressed, ThemeMenu ) ->
            if isThemeMenuOpen next then
                Nothing

            else
                Just Ui.ThemeChoice.compactTriggerId

        ( EscapePressed, ProfileMenu ) ->
            if isProfileMenuOpen next then
                Nothing

            else
                Just View.Chrome.profileTriggerId

        ( ThemePreferenceClicked _, ThemeMenu ) ->
            Just Ui.ThemeChoice.compactTriggerId

        ( NavigateClicked _, ProfileMenu ) ->
            Just View.Chrome.profileTriggerId

        _ ->
            Nothing


{-| Phone and non-phone layouts use different navigation, so a menu opened in
one must not remain latent in the other and reappear when the layout returns.
-}
closeOnLayoutChange : Device -> Device -> Model -> Model
closeOnLayoutChange previous next model =
    if UiCommon.isSmall previous /= UiCommon.isSmall next then
        NoMenu

    else
        model



-- VIEW


bottomNavLayoutAttrs :
    Env
    -> Maybe Account
    -> Route
    -> Bool
    -> (Msg -> msg)
    -> List (Element.Attribute msg)
bottomNavLayoutAttrs env account route chromeSuppressed toMsg =
    if showBottomNav env account chromeSuppressed route then
        [ Element.inFront
            (Element.el [ Element.width Element.fill, Element.alignBottom ]
                (View.Chrome.bottomNavBar env route (toMsg << NavigateClicked))
            )
        ]

    else
        []


viewFrame :
    Env
    -> Model
    -> Maybe Account
    -> Route
    -> Bool
    -> Bool
    -> Maybe (Element msg)
    -> Element msg
    -> (Msg -> msg)
    -> Element msg
viewFrame env model account route chromeSuppressed pageBusy updateBanner page toMsg =
    let
        reserveBottomNav : Bool
        reserveBottomNav =
            View.Chrome.shouldReserveBottomNav env account route

        profileMenuEl : Maybe (Element msg)
        profileMenuEl =
            if
                isMenuOpen ProfileMenu model
                    && View.Chrome.showsAppChrome account chromeSuppressed route
            then
                Just
                    (View.Chrome.profileMenu env
                        account
                        { onSettings = toMsg (NavigateClicked Data.Route.Settings)
                        , onLogout = toMsg LogoutClicked
                        , onClose = toMsg ProfileMenuClosed
                        }
                    )

            else
                Nothing

        updateBannerItems : List (Element msg)
        updateBannerItems =
            case updateBanner of
                Just banner ->
                    [ banner ]

                Nothing ->
                    []
    in
    Element.column [ Element.width Element.fill, Element.height Element.fill ]
        [ Element.column
            [ Element.width Element.fill
            , Element.height Element.fill
            , UiCommon.testId "app-shell-content"
            ]
            (View.Chrome.topBarView env
                account
                route
                chromeSuppressed
                { open = isMenuOpen ThemeMenu model
                , onToggle = toMsg ThemeMenuClicked
                , onSelect = toMsg << ThemePreferenceClicked
                , onClose = toMsg ThemeMenuClosed
                }
                (toMsg ProfileClicked)
                (toMsg << LanguageClicked)
                (toMsg << NavigateClicked)
                { profileLabel = profileLetter account
                , profileMenu = profileMenuEl
                , onClose = toMsg ProfileMenuClosed
                }
                :: updateBannerItems
                ++ [ Element.el (pageAttrs reserveBottomNav pageBusy) page ]
            )
        ]


showBottomNav : Env -> Maybe Account -> Bool -> Route -> Bool
showBottomNav env account chromeSuppressed route =
    View.Chrome.showBottomNav env account chromeSuppressed route


pageAttrs : Bool -> Bool -> List (Element.Attribute msg)
pageAttrs reserveBottomNav pageBusy =
    [ Element.width Element.fill
    , Element.height Element.fill
    , Region.mainContent
    , UiCommon.testId "page-root"
    ]
        ++ (if reserveBottomNav then
                [ Element.paddingEach
                    { bottom = bottomNavClearance, top = 0, left = 0, right = 0 }
                ]

            else
                []
           )
        ++ [ if pageBusy then
                UiCommon.dataAttribute "data-page-state" "loading"

             else
                UiCommon.dataAttribute "data-page-loaded" "true"
           , UiCommon.dataAttribute "aria-busy"
                (if pageBusy then
                    "true"

                 else
                    "false"
                )
           ]


bottomNavClearance : Int
bottomNavClearance =
    56


profileLetter : Maybe Account -> String
profileLetter account =
    account |> Maybe.map (Text.initial << .username) |> Maybe.withDefault "?"

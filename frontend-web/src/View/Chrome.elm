module View.Chrome exposing
    ( bottomNavBar
    , profileClickAwayDecoder
    , profileMenu
    , profileTriggerId
    , shouldReserveBottomNav
    , showBottomNav
    , showsAppChrome
    , topBarView
    , updateBanner
    )

import Data.Auth as Auth exposing (Session)
import Data.MealSlot as MealSlot
import Data.Route exposing (Route(..), primaryRoute)
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import Element.Region as Region
import Html.Attributes
import Html.Events
import I18n
import Json.Decode as Decode exposing (Decoder)
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Icon as Icon exposing (Icon)
import Ui.Theme as Theme exposing (Theme)
import Ui.ThemeChoice
import Ui.Typography as Typography



-- TYPES


type alias Destination =
    { route : Route
    , label : TranslationId
    , navTarget : String
    }



-- CHROME VISIBILITY


{-| The app chrome is hidden only during an auth transition (boot or logout),
not while a page is fetching data.
-}
showsAppChrome : Session -> Bool -> Route -> Bool
showsAppChrome session chromeSuppressed route =
    Auth.isAuthenticated session
        && not chromeSuppressed
        && (case route of
                AuthLogin ->
                    False

                BootstrapSetup ->
                    False

                _ ->
                    True
           )


{-| Where the 56px bottom nav can appear at all: authenticated Phone
routes outside login and setup. This is the shared placement predicate; the
page padding is retained while the nav is temporarily hidden by chrome
suppression or a modal.
-}
shouldReserveBottomNav : Env -> Session -> Route -> Bool
shouldReserveBottomNav env session route =
    UiCommon.isSmall env.device
        && Auth.isAuthenticated session
        && route
        /= AuthLogin
        && route
        /= BootstrapSetup


showBottomNav : Env -> Session -> Bool -> Route -> Bool
showBottomNav env session chromeSuppressed route =
    shouldReserveBottomNav env session route && not chromeSuppressed



-- TOP BAR


{-| The web chrome has three shapes: the signed-out/auth bar, the Phone bar
(brand and page name only), and the >= 600px bar with the family navigation.
The page title lives in each page's own header from W5/W6 on, so the desktop
bar carries no title.
-}
topBarView :
    Env
    -> Session
    -> Route
    -> Bool
    ->
        { open : Bool
        , onToggle : msg
        , onSelect : Theme.Preference -> msg
        , onClose : msg
        }
    -> msg
    -> (Language -> msg)
    -> (Route -> msg)
    -> { profileLabel : String, profileMenu : Maybe (Element msg), onClose : msg }
    -> Element msg
topBarView env session route hidden themeMenu onProfile onLang onNavigate profile =
    if not (showsAppChrome session hidden route) then
        authBar env session themeMenu onLang

    else if UiCommon.isSmall env.device then
        phoneBar env route

    else
        desktopBar env session route themeMenu onProfile onNavigate profile


barAttrs : Env -> List (Element.Attribute msg)
barAttrs env =
    [ Element.width Element.fill
    , Element.height (Element.px 58)
    , Element.paddingXY DesignTokens.space20 0
    , Element.spacing DesignTokens.space12
    , Background.color env.theme.card
    , Border.widthEach { top = 0, right = 0, bottom = 1, left = 0 }
    , Border.color env.theme.divider
    , Font.color env.theme.text
    , UiCommon.testId "app-topbar"
    ]


brandImage : Element msg
brandImage =
    Element.image
        [ Element.width (Element.px 28), Element.height (Element.px 28) ]
        { src = "/favicon.svg", description = "CalCo" }


brandLink : Env -> (Route -> msg) -> Element msg
brandLink env onNavigate =
    Input.button
        [ Element.padding 0
        , Element.htmlAttribute (Html.Attributes.id "app-brand-link")
        , UiCommon.uiClass "ui-motion ui-pressable"
        ]
        { onPress = Just (onNavigate (DiaryDay Nothing Nothing))
        , label =
            Element.row [ Element.spacing DesignTokens.space8, Element.centerY ]
                [ brandImage
                , Element.el
                    [ Font.size Typography.sizeCardTitle, Font.bold, Font.color env.theme.text ]
                    (Element.text "CalCo")
                ]
        }


authBar :
    Env
    -> Session
    -> { open : Bool, onToggle : msg, onSelect : Theme.Preference -> msg, onClose : msg }
    -> (Language -> msg)
    -> Element msg
authBar env session themeMenu onLang =
    Element.row (barAttrs env)
        ([ brandImage
         , Element.el [ Element.width Element.fill, Element.clip ]
            (Typography.pageTitle env.theme "CalCo")
         ]
            ++ (if offersLanguageSwitch session then
                    [ languageToggle env onLang ]

                else
                    []
               )
            ++ [ themeMenuCluster env themeMenu ]
        )


desktopBar :
    Env
    -> Session
    -> Route
    -> { open : Bool, onToggle : msg, onSelect : Theme.Preference -> msg, onClose : msg }
    -> msg
    -> (Route -> msg)
    -> { profileLabel : String, profileMenu : Maybe (Element msg), onClose : msg }
    -> Element msg
desktopBar env session route themeMenu onProfile onNavigate profile =
    -- No stacking context on the bar itself: page dialogs render at the
    -- layout root above it, and the popover anchors carry their own z-index.
    Element.row (barAttrs env)
        [ brandLink env onNavigate
        , navLinks env session route onNavigate
        , appThemeMenuCluster env themeMenu
        , profileCluster env onProfile profile
        ]


phoneBar : Env -> Route -> Element msg
phoneBar env route =
    -- Same layering rule as the desktop bar: no z-index of its own.
    Element.row (barAttrs env)
        [ brandImage
        , Element.el [ Element.width Element.fill, Element.clip ]
            (Typography.screenTitle env.theme (pageName env route))
        ]


navLinks : Env -> Session -> Route -> (Route -> msg) -> Element msg
navLinks env session route onNavigate =
    Element.row
        [ Element.width Element.fill
        , Region.navigation
        , UiCommon.testId "app-nav"
        ]
        (List.map (navLink env route onNavigate) (navDestinations session)
            ++ [ Element.el [ Element.alignRight ] (aiNavLink env route onNavigate) ]
        )


navDestinations : Session -> List Destination
navDestinations session =
    [ { route = DiaryDay Nothing Nothing, label = TidNavDiary, navTarget = "diary" }
    , { route = Library, label = TidNavLibrary, navTarget = "library" }
    ]
        ++ (if Auth.isAdmin session then
                [ { route = AdminDashboard, label = TidNavAdmin, navTarget = "admin" } ]

            else
                []
           )


{-| The AI can do what the other pages do, so it stands apart from them and
wears Ringo's face.
-}
aiNavLink : Env -> Route -> (Route -> msg) -> Element msg
aiNavLink env route onNavigate =
    navButton env
        route
        onNavigate
        { route = AiChat, label = TidNavAi, navTarget = "ai" }
        (Element.row [ Element.spacing DesignTokens.space8 ]
            [ ringoFace 26, Element.text (I18n.t env.language TidNavAi) ]
        )


{-| The face is the static brand image, not `Ui.Ringo`, whose drawing may appear
only once on a screen.
-}
ringoFace : Int -> Element msg
ringoFace size =
    Element.image
        [ Element.width (Element.px size)
        , Element.height (Element.px size)
        , Element.centerX
        , Element.centerY
        ]
        { src = "/favicon.svg", description = "" }


navLink : Env -> Route -> (Route -> msg) -> Destination -> Element msg
navLink env route onNavigate destination =
    navButton env
        route
        onNavigate
        destination
        (Element.text (I18n.t env.language destination.label))


navButton : Env -> Route -> (Route -> msg) -> Destination -> Element msg -> Element msg
navButton env route onNavigate destination label =
    let
        selected : Bool
        selected =
            primaryRoute route == primaryRoute destination.route
    in
    Input.button
        ([ Element.height (Element.px 40)
         , Element.paddingXY DesignTokens.space12 0
         , Border.rounded DesignTokens.radiusPill
         , Font.size Typography.sizeButton
         , Font.color
            (if selected then
                env.theme.accentInk

             else
                env.theme.text2
            )
         , if selected then
            Font.semiBold

           else
            Font.regular
         , UiCommon.uiClass "ui-motion ui-pressable"
         , Element.htmlAttribute
            (Html.Attributes.id ("app-nav-" ++ destination.navTarget))
         , UiCommon.dataAttribute "data-nav-target" destination.navTarget
         ]
            ++ (if selected then
                    [ Background.color env.theme.accentSoft
                    , Element.htmlAttribute
                        (Html.Attributes.attribute "aria-current" "page")
                    ]

                else
                    []
               )
        )
        { onPress = Just (onNavigate destination.route), label = label }


{-| Signed-out screens keep the compact trigger; the app bars use the 44px
circular icon button from the design system.
-}
themeMenuCluster :
    Env
    -> { open : Bool, onToggle : msg, onSelect : Theme.Preference -> msg, onClose : msg }
    -> Element msg
themeMenuCluster env config =
    themeMenuAnchor env
        config
        (Ui.ThemeChoice.compactTrigger env.theme
            env.language
            { expanded = config.open
            , onToggle = config.onToggle
            , onClose = config.onClose
            }
        )


appThemeMenuCluster :
    Env
    -> { open : Bool, onToggle : msg, onSelect : Theme.Preference -> msg, onClose : msg }
    -> Element msg
appThemeMenuCluster env config =
    themeMenuAnchor env config (appThemeTrigger env config)


themeMenuAnchor :
    Env
    -> { open : Bool, onToggle : msg, onSelect : Theme.Preference -> msg, onClose : msg }
    -> Element msg
    -> Element msg
themeMenuAnchor env config trigger =
    Element.el
        (if config.open then
            [ Element.below
                (Ui.ThemeChoice.menu env.theme
                    env.language
                    { onSelect = config.onSelect, onClose = config.onClose }
                )
            , UiCommon.uiClass "ui-select-anchor ui-select-anchor--open"
            ]

         else
            [ UiCommon.uiClass "ui-select-anchor" ]
        )
        trigger


appThemeTrigger :
    Env
    -> { open : Bool, onToggle : msg, onSelect : Theme.Preference -> msg, onClose : msg }
    -> Element msg
appThemeTrigger env config =
    let
        label : String
        label =
            I18n.t env.language TidSettingsThemeTitle
                ++ ": "
                ++ preferenceLabel env.language env.theme.preference

        closeOnFocusOut : List (Element.Attribute msg)
        closeOnFocusOut =
            if config.open then
                [ Element.htmlAttribute
                    (Html.Events.on "focusout"
                        (Ui.ThemeChoice.focusOutDecoder config.onClose)
                    )
                ]

            else
                []
    in
    Button.iconButtonWithAttributes env.device
        env.theme
        ([ Element.htmlAttribute (Html.Attributes.id Ui.ThemeChoice.compactTriggerId)
         , UiCommon.testId "theme-menu-trigger"
         , Element.htmlAttribute
            (Html.Attributes.attribute "aria-expanded" (boolString config.open))
         ]
            ++ (if config.open then
                    [ Element.htmlAttribute
                        (Html.Attributes.attribute "aria-controls" Ui.ThemeChoice.menuId)
                    ]

                else
                    []
               )
            ++ closeOnFocusOut
        )
        { icon = preferenceIcon env.theme.preference
        , title = label
        , onPress = Just config.onToggle
        , tone = Button.Primary
        }


preferenceIcon : Theme.Preference -> Icon
preferenceIcon preference =
    case preference of
        Theme.System ->
            Icon.System

        Theme.LightMode ->
            Icon.Sun

        Theme.DarkMode ->
            Icon.Moon


preferenceLabel : Language -> Theme.Preference -> String
preferenceLabel language preference =
    I18n.t language
        (case preference of
            Theme.System ->
                TidCommonThemeSystem

            Theme.LightMode ->
                TidCommonThemeLight

            Theme.DarkMode ->
                TidCommonThemeDark
        )


profileTriggerId : String
profileTriggerId =
    "app-profile-menu-trigger"


profileMenuId : String
profileMenuId =
    "profile-menu"


{-| Same click-away contract as the theme menu: a click inside the trigger or
the menu is ignored, anything else dismisses it.
-}
profileClickAwayDecoder : msg -> Decoder msg
profileClickAwayDecoder msg =
    Decode.oneOf
        [ Decode.field "target" (insideIds [ profileTriggerId, profileMenuId ])
        , Decode.succeed False
        ]
        |> Decode.andThen
            (\inside ->
                if inside then
                    Decode.fail "click inside the profile menu"

                else
                    Decode.succeed msg
            )


{-| Tab and other focus moves take focus to the next control before `focusout`
fires. Keep the menu open while focus moves between its trigger and rows, and
close it once focus lands anywhere else.
-}
profileFocusOutDecoder : msg -> Decoder msg
profileFocusOutDecoder msg =
    Decode.oneOf
        [ Decode.field "relatedTarget"
            (Decode.nullable
                (Decode.lazy (\_ -> insideIds [ profileTriggerId, profileMenuId ]))
            )
        , Decode.succeed Nothing
        ]
        |> Decode.map (Maybe.withDefault False)
        |> Decode.andThen
            (\inside ->
                if inside then
                    Decode.fail "focus stayed inside the profile menu"

                else
                    Decode.succeed msg
            )


insideIds : List String -> Decoder Bool
insideIds ids =
    Decode.oneOf
        [ Decode.field "id" Decode.string
            |> Decode.andThen
                (\id ->
                    if List.member id ids then
                        Decode.succeed True

                    else
                        Decode.fail "not a menu id"
                )
        , Decode.field "parentElement"
            (Decode.nullable (Decode.lazy (\_ -> insideIds ids)))
            |> Decode.map (Maybe.withDefault False)
        ]


profileCluster :
    Env
    -> msg
    -> { profileLabel : String, profileMenu : Maybe (Element msg), onClose : msg }
    -> Element msg
profileCluster env onPress profile =
    let
        expanded : Bool
        expanded =
            case profile.profileMenu of
                Just _ ->
                    True

                Nothing ->
                    False
    in
    Element.el
        (case profile.profileMenu of
            Just menu ->
                [ Element.below menu ]

            Nothing ->
                []
        )
        (profileTrigger env expanded onPress profile.onClose profile.profileLabel)


profileTrigger : Env -> Bool -> msg -> msg -> String -> Element msg
profileTrigger env expanded onPress onClose label =
    Input.button
        ([ Element.width (Element.px 40)
         , Element.height (Element.px 40)
         , Background.color env.theme.accentSoft
         , Font.color env.theme.accentInk
         , Font.size Typography.sizeBody
         , Font.semiBold
         , Font.center
         , Border.rounded DesignTokens.radiusPill
         , UiCommon.uiClass "ui-motion ui-pressable"
         , Element.htmlAttribute (Html.Attributes.id profileTriggerId)
         , Element.htmlAttribute
            (Html.Attributes.attribute "aria-label" (I18n.t env.language TidCommonProfile))
         , Element.htmlAttribute
            (Html.Attributes.attribute "aria-expanded" (boolString expanded))
         ]
            ++ (if expanded then
                    [ Element.htmlAttribute
                        (Html.Attributes.attribute "aria-controls" profileMenuId)
                    , Element.htmlAttribute
                        (Html.Events.on "focusout" (profileFocusOutDecoder onClose))
                    ]

                else
                    []
               )
        )
        { onPress = Just onPress
        , label = Element.el [ Element.centerX, Element.centerY ] (Element.text label)
        }


{-| The top bar's theme menu is the only theme control on signed-out screens
and a shortcut everywhere else; Phone users reach it through Settings.
-}
offersLanguageSwitch : Session -> Bool
offersLanguageSwitch session =
    not (Auth.isAuthenticated session)


boolString : Bool -> String
boolString value =
    if value then
        "true"

    else
        "false"


{-| A compact auth-screen control that names the language it switches to. The
neutral fill and primary text keep the control legible in both themes without
reintroducing the profile menu.
-}
languageToggle : Env -> (Language -> msg) -> Element msg
languageToggle env onSetLanguage =
    let
        target : Language
        target =
            case env.language of
                EN_US ->
                    HI_IN

                HI_IN ->
                    EN_US

        targetName : String
        targetName =
            I18n.languageName target

        description : String
        description =
            I18n.t env.language TidSettingsLanguageTitle ++ ": " ++ targetName
    in
    Input.button
        [ Element.height (Element.px 44)
        , Element.paddingXY DesignTokens.space12 0
        , Border.rounded DesignTokens.radiusPill
        , Border.width 1
        , Border.color env.theme.divider
        , Background.color env.theme.card
        , Font.color env.theme.text
        , Font.medium
        , Font.size Typography.sizeSecondary
        , Region.description description
        , Element.htmlAttribute (Html.Attributes.title description)
        , UiCommon.testId "language-toggle"
        ]
        { onPress = Just (onSetLanguage target)
        , label = Element.text targetName
        }



-- BOTTOM NAV


bottomNavBar : Env -> Route -> (Route -> msg) -> Element msg
bottomNavBar env route onNavigate =
    bottomNavContainer env.theme
        [ tabButton env
            route
            onNavigate
            { label = I18n.t env.language TidNavDiary
            , target = DiaryDay Nothing Nothing
            , navTarget = "diary"
            , icon = Icon.Book
            }
        , tabButton env
            route
            onNavigate
            { label = I18n.t env.language TidNavLibrary
            , target = Library
            , navTarget = "library"
            , icon = Icon.Library
            }
        , tabButton env
            route
            onNavigate
            { label = I18n.t env.language TidNavSettings
            , target = Settings
            , navTarget = "settings"
            , icon = Icon.Gear
            }
        , aiTab env route onNavigate
        ]


{-| Set apart from the page tabs by a hairline, and drawn as a round face.
-}
aiTab : Env -> Route -> (Route -> msg) -> Element msg
aiTab env route onNavigate =
    let
        active : Bool
        active =
            bottomNavRoute route == AiChat
    in
    Element.el
        [ Element.height Element.fill
        , Element.paddingXY DesignTokens.space16 0
        , Border.widthEach { top = 0, right = 0, bottom = 0, left = 1 }
        , Border.color env.theme.divider
        ]
        (Input.button
            ([ Element.centerY
             , Element.width (Element.px DesignTokens.minimumTargetSize)
             , Element.height (Element.px DesignTokens.minimumTargetSize)
             , Border.rounded DesignTokens.radiusPill
             , Region.description (I18n.t env.language TidNavAi)
             , UiCommon.dataAttribute "data-nav-target" "ai"
             ]
                ++ (if active then
                        Background.color env.theme.accentSoft
                            :: UiCommon.testId "bottom-nav-pill"
                            :: currentTabAttrs

                    else
                        []
                   )
            )
            { onPress = Just (onNavigate AiChat), label = ringoFace 36 }
        )


currentTabAttrs : List (Element.Attribute msg)
currentTabAttrs =
    [ Element.htmlAttribute (Html.Attributes.id "app-bottom-nav-current")
    , Element.htmlAttribute (Html.Attributes.attribute "aria-current" "page")
    ]


tabButton :
    Env
    -> Route
    -> (Route -> msg)
    -> { label : String, target : Route, navTarget : String, icon : Icon }
    -> Element msg
tabButton env route onNavigate config =
    let
        active : Bool
        active =
            bottomNavRoute route == config.target
    in
    bottomNavTab env.theme
        { icon = config.icon
        , label = config.label
        , active = active
        , navTarget = config.navTarget
        , onPress = onNavigate config.target
        }


{-| The bottom nav has no Admin tab: Phone admins reach user management from
Settings, so that tab stays current there.
-}
bottomNavRoute : Route -> Route
bottomNavRoute route =
    case primaryRoute route of
        AdminDashboard ->
            Settings

        destination ->
            destination


bottomNavContainer : Theme -> List (Element msg) -> Element msg
bottomNavContainer theme items =
    Element.row
        [ Element.width Element.fill
        , Element.height (Element.px 56)
        , Background.color theme.card
        , Border.widthEach { top = 1, bottom = 0, left = 0, right = 0 }
        , Border.color theme.divider
        , Region.navigation

        -- Keep viewport positioning inline.
        -- elm-ui's generated position rules can override class-based CSS here.
        , Element.htmlAttribute (Html.Attributes.style "position" "fixed")
        , Element.htmlAttribute (Html.Attributes.style "right" "0")
        , Element.htmlAttribute (Html.Attributes.style "bottom" "0")
        , Element.htmlAttribute (Html.Attributes.style "left" "0")
        , Element.htmlAttribute (Html.Attributes.style "z-index" "10")
        , UiCommon.testId "app-bottom-nav"
        ]
        items


bottomNavTab :
    Theme
    -> { icon : Icon, label : String, active : Bool, navTarget : String, onPress : msg }
    -> Element msg
bottomNavTab theme config =
    let
        foreground : Element.Color
        foreground =
            if config.active then
                theme.accentInk

            else
                theme.muted

        pillAttrs : List (Element.Attribute msg)
        pillAttrs =
            [ Element.width (Element.px 32)
            , Element.height (Element.px 22)
            , Border.rounded DesignTokens.radiusPill
            , Element.centerX
            ]
                ++ (if config.active then
                        [ Background.color theme.accentSoft
                        , UiCommon.testId "bottom-nav-pill"
                        ]

                    else
                        []
                   )
    in
    Input.button
        ([ Element.width (Element.fillPortion 1)
         , Element.height Element.fill
         , Element.paddingEach
            { top = DesignTokens.space8
            , right = 0
            , bottom = DesignTokens.space4
            , left = 0
            }
         , Font.color foreground
         , UiCommon.dataAttribute "data-nav-target" config.navTarget
         ]
            ++ (if config.active then
                    currentTabAttrs

                else
                    []
               )
        )
        { onPress = Just config.onPress
        , label =
            Element.column
                [ Element.centerX, Element.centerY, Element.spacing DesignTokens.space2 ]
                [ Element.el pillAttrs
                    (Icon.view { icon = config.icon, size = 22, color = foreground })
                , Element.el
                    [ Element.centerX
                    , Font.size Typography.sizeEyebrow
                    , if config.active then
                        Font.semiBold

                      else
                        Font.regular
                    ]
                    (Element.text config.label)
                ]
        }



-- PROFILE MENU


profileMenu :
    Env
    -> Session
    -> { onSettings : msg, onLogout : msg, onClose : msg }
    -> Element msg
profileMenu env session actions =
    menuCard env.theme
        { width = 240
        , onClose = actions.onClose
        , children =
            [ Typography.mutedCaption env.theme
                (case session of
                    Auth.Authenticated identity ->
                        I18n.t env.language (TidCommonSignedInAs identity.username)

                    _ ->
                        I18n.t env.language TidCommonSignedIn
                )
            , profileMenuRow env
                { icon = Icon.Gear
                , label = I18n.t env.language TidNavSettings
                , onPress = actions.onSettings
                }
            , signOutRow env actions.onLogout
            ]
        }


profileMenuRow : Env -> { icon : Icon, label : String, onPress : msg } -> Element msg
profileMenuRow env config =
    Input.button
        [ Element.width Element.fill
        , Element.height (Element.px DesignTokens.minimumTargetSize)
        , Element.paddingXY DesignTokens.space8 0
        , Border.rounded DesignTokens.radiusPill
        , Font.color env.theme.text
        , Font.size Typography.sizeSecondary
        , Font.medium
        , UiCommon.uiClass "ui-motion ui-pressable"
        ]
        { onPress = Just config.onPress
        , label =
            Element.row
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space8
                , Element.alignLeft
                ]
                [ Icon.view { icon = config.icon, size = 20, color = env.theme.text }
                , Element.el [ Element.width Element.fill, Element.alignLeft ]
                    (Element.text config.label)
                ]
        }


menuCard : Theme -> { width : Int, onClose : msg, children : List (Element msg) } -> Element msg
menuCard theme config =
    Element.column
        [ Element.alignRight
        , Element.moveDown (toFloat DesignTokens.space4)
        , Element.width (Element.px config.width)
        , Element.padding DesignTokens.space12
        , Element.spacing DesignTokens.space12
        , Background.color theme.card
        , Border.rounded DesignTokens.radiusControl
        , Border.width 1
        , Border.color theme.divider
        , Element.htmlAttribute (Html.Attributes.id profileMenuId)
        , Element.htmlAttribute
            (Html.Events.on "focusout" (profileFocusOutDecoder config.onClose))
        , UiCommon.testId "profile-menu"
        ]
        config.children


{-| The destructive ghost from design-spec §6.3: danger text, no fill and no
border, on the same 44px row as the other menu actions.
-}
signOutRow : Env -> msg -> Element msg
signOutRow env onLogout =
    Input.button
        [ Element.width Element.fill
        , Element.height (Element.px DesignTokens.minimumTargetSize)
        , Element.paddingXY DesignTokens.space8 0
        , Border.rounded DesignTokens.radiusPill
        , Font.color env.theme.dangerFg
        , Font.size Typography.sizeSecondary
        , Font.medium
        , UiCommon.uiClass "ui-motion ui-pressable"
        , UiCommon.testId "profile-menu-logout"
        ]
        { onPress = Just onLogout
        , label =
            Element.el [ Element.width Element.fill, Element.alignLeft ]
                (Element.text (I18n.t env.language TidNavLogout))
        }



-- UPDATE BANNER


updateBanner : Env -> msg -> Element msg
updateBanner env onPress =
    Input.button
        [ Element.width Element.fill
        , Element.paddingXY DesignTokens.space16 DesignTokens.space12
        , Background.color env.theme.accentSoft
        , Font.color env.theme.accent
        , Typography.body
        , UiCommon.testId "update-banner"
        ]
        { onPress = Just onPress
        , label =
            Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Element.el [ Element.centerY ]
                    (Element.text (I18n.t env.language TidCommonNewVersionAvailable))
                , Element.el [ Element.alignRight, Element.centerY, Font.bold ]
                    (Element.text (I18n.t env.language TidCommonTapToRefresh))
                ]
        }



-- HELPERS


{-| The page name shown in the Phone top bar. Pages render their own full
header; this is the compact bar label only.
-}
pageName : Env -> Route -> String
pageName env route =
    case route of
        Root ->
            I18n.t env.language TidTitleDiary

        DiaryDay _ _ ->
            I18n.t env.language TidTitleDiary

        DiaryCalendar _ ->
            I18n.t env.language TidTitleCalendar

        NutritionDetails _ ->
            I18n.t env.language TidTitleNutritionDetails

        AdminDashboard ->
            I18n.t env.language TidTitleAdmin

        AdminCreateUser ->
            I18n.t env.language TidTitleCreateUser

        AdminEditUser _ ->
            I18n.t env.language TidTitleEditUser

        GoalSettings _ _ ->
            I18n.t env.language TidTitleGoals

        DiarySettings ->
            I18n.t env.language TidTitleDiarySettings

        Library ->
            I18n.t env.language TidTitleLibrary

        Settings ->
            I18n.t env.language TidTitleSettings

        SettingsApiKeys ->
            I18n.t env.language TidTitleApiKeys

        SettingsApiKeyCreate ->
            I18n.t env.language TidApiKeysCreateTitle

        FoodSearch _ maybeSlot ->
            case maybeSlot of
                Just slot ->
                    I18n.t env.language
                        (TidTitleAddToMealSlot (MealSlot.label env.language slot))

                Nothing ->
                    I18n.t env.language TidTitleSearchFoods

        FoodShow _ _ _ _ ->
            I18n.t env.language TidTitleLogFood

        FoodLogEntry _ _ _ ->
            I18n.t env.language TidTitleEditLog

        AdHocLogCreate _ _ ->
            I18n.t env.language TidTitleManualFoodLog

        AiLogCreate _ _ ->
            I18n.t env.language TidTitleLogWithAi

        AiChat ->
            I18n.t env.language TidTitleAi

        CustomFoodCreate ->
            I18n.t env.language TidTitleCreateFood

        CustomFoodCreateWithAi ->
            I18n.t env.language TidTitleCreateWithAi

        CustomFoodEdit _ ->
            I18n.t env.language TidTitleEditFood

        CustomFoodShow _ ->
            I18n.t env.language TidTitleFood

        CustomFoodList ->
            I18n.t env.language TidTitleMyFoods

        MealList ->
            I18n.t env.language TidTitleMyMeals

        MealCreate ->
            I18n.t env.language TidTitleCreateMeal

        MealShow _ ->
            I18n.t env.language TidTitleMeal

        MealEdit _ ->
            I18n.t env.language TidTitleEditMeal

        AuthLogin ->
            I18n.t env.language TidTitleLogin

        BootstrapSetup ->
            I18n.t env.language TidTitleSetup

        NotFound ->
            I18n.t env.language TidRingoTitleNotFound

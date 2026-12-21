module View.ChromeTest exposing (tests)

{-| Shell chrome laws: bottom-nav visibility, chrome suppression, the top bar's
navigation landmark, the profile menu, and the Escape/focus contract. Browser
layout, real Tab traversal and focus rings stay in the manual checklist.
-}

import Chrome as ChromeState
import Data.Auth as Auth exposing (Session(..))
import Data.MealSlot as MealSlot
import Data.Route exposing (Route(..))
import Element exposing (Device)
import Expect
import Fuzz
import Html.Attributes as Attr
import I18n
import Json.Decode as Decode
import Json.Encode as Encode
import Lib.Date exposing (LocalDate)
import Support.Fixtures as Fixtures
import Support.Fuzz as SupportFuzz
import Test exposing (Test, describe, fuzz2, fuzz3, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector exposing (Selector)
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme
import Ui.ThemeChoice as ThemeChoice
import View.Chrome as Chrome


tests : Test
tests =
    describe "View.Chrome"
        [ describe "shouldReserveBottomNav"
            [ fuzz2 SupportFuzz.device
                SupportFuzz.route
                "authenticated non-admins reserve only on Phone app routes"
                (\device route ->
                    Chrome.shouldReserveBottomNav (envFor device) user route
                        |> Expect.equal (reservesOnPhone device route)
                )
            , fuzz2 SupportFuzz.device
                SupportFuzz.route
                "admins never reserve"
                (\device route ->
                    Chrome.shouldReserveBottomNav (envFor device) admin route
                        |> Expect.equal False
                )
            , fuzz2 SupportFuzz.device
                SupportFuzz.route
                "anonymous users never reserve"
                (\device route ->
                    Chrome.shouldReserveBottomNav (envFor device) anonymous route
                        |> Expect.equal False
                )
            ]
        , describe "showBottomNav"
            [ fuzz3 SupportFuzz.device
                SupportFuzz.route
                Fuzz.bool
                "renders exactly when reserved and chrome is not suppressed"
                (\device route suppressed ->
                    Chrome.showBottomNav (envFor device) user suppressed route
                        |> Expect.equal (reservesOnPhone device route && not suppressed)
                )
            ]
        , describe "showsAppChrome"
            [ fuzz2 SupportFuzz.route
                Fuzz.bool
                "authenticated app routes show chrome unless suppressed"
                (\route suppressed ->
                    Chrome.showsAppChrome user suppressed route
                        |> Expect.equal (isAppRoute route && not suppressed)
                )
            , fuzz2 SupportFuzz.route
                Fuzz.bool
                "anonymous sessions never show app chrome"
                (\route suppressed ->
                    Chrome.showsAppChrome anonymous suppressed route
                        |> Expect.equal False
                )
            ]
        , describe "desktop top bar"
            [ test "has the brand, one nav landmark, and no drawer trigger" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt tabletDevice user (DiaryDay Nothing Nothing)
                    in
                    Expect.all
                        [ \_ -> topbar |> Query.has [ Selector.text "CalCo" ]
                        , \_ ->
                            topbar
                                |> Query.has
                                    [ Selector.tag "img"
                                    , Selector.attribute (Attr.attribute "alt" "CalCo")
                                    ]
                        , \_ -> topbar |> expectCount 1 navLandmark
                        , \_ -> topbar |> Query.hasNot [ Selector.id "app-menu-trigger" ]
                        ]
                        ()
            , test "offers the three family destinations" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt tabletDevice user Library
                    in
                    Expect.all
                        [ \_ -> topbar |> expectCount 1 (navTarget "diary")
                        , \_ -> topbar |> expectCount 1 (navTarget "search")
                        , \_ -> topbar |> expectCount 1 (navTarget "library")
                        , \_ -> topbar |> Query.hasNot [ Selector.text (I18n.en TidNavSettings) ]
                        ]
                        ()
            , test "an admin nav offers only the admin destination" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt tabletDevice admin AdminDashboard
                    in
                    Expect.all
                        [ \_ -> topbar |> expectCount 1 (navTarget "admin")
                        , \_ -> topbar |> Query.hasNot [ Selector.text (I18n.en TidNavDiary) ]
                        , \_ -> topbar |> Query.hasNot [ Selector.text (I18n.en TidNavSearch) ]
                        , \_ -> topbar |> Query.hasNot [ Selector.text (I18n.en TidNavLibrary) ]
                        ]
                        ()
            , test "the page title has left the bar" <|
                \_ ->
                    topbarAt tabletDevice user Settings
                        |> Query.hasNot [ Selector.text (I18n.en TidTitleSettings) ]
            , test "a normal user gets the theme and profile triggers" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt tabletDevice user (DiaryDay Nothing Nothing)
                    in
                    Expect.all
                        [ \_ -> topbar |> Query.has [ themeTrigger ]
                        , \_ -> topbar |> Query.has [ profileTrigger ]
                        ]
                        ()
            , test "nav clicks emit their destinations" <|
                \_ ->
                    let
                        topbar : Query.Single Route
                        topbar =
                            topbarRoutes tabletDevice user (DiaryDay Nothing Nothing)
                    in
                    Expect.all
                        [ \_ ->
                            topbar
                                |> Query.find [ navTarget "diary" ]
                                |> Event.simulate Event.click
                                |> Event.expect (DiaryDay Nothing Nothing)
                        , \_ ->
                            topbar
                                |> Query.find [ navTarget "search" ]
                                |> Event.simulate Event.click
                                |> Event.expect (FoodSearch Nothing Nothing)
                        , \_ ->
                            topbar
                                |> Query.find [ navTarget "library" ]
                                |> Event.simulate Event.click
                                |> Event.expect Library
                        ]
                        ()
            , test "the brand links to the diary" <|
                \_ ->
                    topbarRoutes tabletDevice user Library
                        |> Query.find [ Selector.id "app-brand-link" ]
                        |> Event.simulate Event.click
                        |> Event.expect (DiaryDay Nothing Nothing)
            , test "the bar creates no stacking context above page dialogs" <|
                \_ ->
                    let
                        noStacking : Query.Single ChromeState.Msg -> Expect.Expectation
                        noStacking topbar =
                            Expect.all
                                [ \_ ->
                                    topbar
                                        |> Query.find [ topBarSelector ]
                                        |> Query.hasNot [ Selector.style "z-index" "30" ]
                                , \_ ->
                                    topbar
                                        |> Query.find [ topBarSelector ]
                                        |> Query.hasNot [ Selector.style "position" "relative" ]
                                ]
                                ()
                    in
                    Expect.all
                        [ \_ -> noStacking (topbarAt tabletDevice user Library)
                        , \_ -> noStacking (topbarAt phoneDevice user Library)
                        ]
                        ()
            ]
        , describe "phone chrome"
            [ test "the top bar shows only the brand and page name" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt phoneDevice user (DiaryDay Nothing Nothing)
                    in
                    Expect.all
                        [ \_ ->
                            topbar
                                |> Query.has
                                    [ Selector.tag "img"
                                    , Selector.attribute (Attr.attribute "alt" "CalCo")
                                    ]
                        , \_ -> topbar |> Query.has [ Selector.text (I18n.en TidTitleDiary) ]
                        , \_ -> topbar |> expectCount 0 navLandmark
                        , \_ -> topbar |> Query.hasNot [ themeTrigger ]
                        , \_ -> topbar |> Query.hasNot [ profileTrigger ]
                        , \_ -> topbar |> Query.hasNot [ Selector.id "app-menu-trigger" ]
                        ]
                        ()
            , test "the NotFound header shows the not-found title, not Diary" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt phoneDevice user NotFound
                    in
                    Expect.all
                        [ \_ ->
                            topbar
                                |> Query.has
                                    [ Selector.text (I18n.en TidRingoTitleNotFound) ]
                        , \_ ->
                            topbar
                                |> Query.hasNot
                                    [ Selector.text (I18n.en TidTitleDiary) ]
                        , \_ ->
                            topbar
                                |> Query.has
                                    [ Selector.tag "img"
                                    , Selector.attribute (Attr.attribute "alt" "CalCo")
                                    ]
                        ]
                        ()
            , test "an admin phone keeps the admin destination and account controls" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt phoneDevice admin AdminDashboard
                    in
                    Expect.all
                        [ \_ -> topbar |> expectCount 1 (navTarget "admin")
                        , \_ -> topbar |> Query.has [ themeTrigger ]
                        , \_ -> topbar |> Query.has [ profileTrigger ]
                        ]
                        ()
            , test "the frame keeps exactly one nav landmark, in the bottom nav" <|
                \_ ->
                    let
                        frame : Query.Single ChromeState.Msg
                        frame =
                            frameAt phoneDevice user (DiaryDay Nothing Nothing) ChromeState.init
                    in
                    Expect.all
                        [ \_ -> frame |> Query.has [ bottomNavSelector ]
                        , \_ -> frame |> expectCount 1 navLandmark
                        , \_ ->
                            frame
                                |> Query.find [ topBarSelector ]
                                |> expectCount 0 navLandmark
                        ]
                        ()
            , test "the bottom nav has four tabs and one active pill" <|
                \_ ->
                    let
                        nav : Query.Single Route
                        nav =
                            bottomNavFor SettingsApiKeys
                    in
                    Expect.all
                        [ \_ -> nav |> expectCount 4 tabStop
                        , \_ -> nav |> Query.hasNot [ Selector.text (I18n.en TidNavFoods) ]
                        , \_ -> nav |> Query.hasNot [ Selector.text (I18n.en TidNavMeals) ]
                        , \_ -> nav |> expectCount 1 ariaCurrentPage
                        , \_ -> nav |> expectCount 1 activePill
                        , \_ -> nav |> expectCount 1 (Selector.id "app-bottom-nav-current")
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "settings" ]
                                |> Query.has [ ariaCurrentPage ]
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "settings" ]
                                |> Query.has [ Selector.id "app-bottom-nav-current" ]
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "settings" ]
                                |> expectCount 1 activePill
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "diary" ]
                                |> Query.hasNot [ Selector.id "app-bottom-nav-current" ]
                        ]
                        ()
            , test "bottom nav tabs emit their destinations" <|
                \_ ->
                    let
                        nav : Query.Single Route
                        nav =
                            bottomNavFor (DiaryDay Nothing Nothing)
                    in
                    Expect.all
                        [ \_ ->
                            nav
                                |> Query.find [ navTarget "settings" ]
                                |> Event.simulate Event.click
                                |> Event.expect Settings
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "diary" ]
                                |> Event.simulate Event.click
                                |> Event.expect (DiaryDay Nothing Nothing)
                        ]
                        ()
            , test "the bottom nav keeps the family order" <|
                \_ ->
                    let
                        nav : Query.Single Route
                        nav =
                            bottomNavFor (DiaryDay Nothing Nothing)
                    in
                    Expect.all
                        [ \_ -> expectTabStop 0 (navTarget "diary") nav
                        , \_ -> expectTabStop 1 (navTarget "search") nav
                        , \_ -> expectTabStop 2 (navTarget "library") nav
                        , \_ -> expectTabStop 3 (navTarget "settings") nav
                        ]
                        ()
            ]
        , describe "aria-current"
            [ test "the desktop nav marks exactly one semantic destination" <|
                \_ ->
                    Expect.all
                        (List.map
                            (\( route, target ) _ ->
                                let
                                    topbar : Query.Single ChromeState.Msg
                                    topbar =
                                        topbarAt tabletDevice user route
                                in
                                Expect.all
                                    [ \_ -> topbar |> expectCount 1 ariaCurrentPage
                                    , \_ ->
                                        topbar
                                            |> Query.find [ navTarget target ]
                                            |> Query.has [ ariaCurrentPage ]
                                    ]
                                    ()
                            )
                            desktopCurrentCases
                        )
                        ()
            , test "the admin nav marks the admin destination" <|
                \_ ->
                    topbarAt tabletDevice admin AdminDashboard
                        |> Query.find [ navTarget "admin" ]
                        |> Query.has [ ariaCurrentPage ]
            ]
        , describe "profile menu"
            [ test "the trigger exposes its state and initial" <|
                \_ ->
                    let
                        closed : Query.Single ChromeState.Msg
                        closed =
                            frameFor ChromeState.init

                        opened : Query.Single ChromeState.Msg
                        opened =
                            frameFor profileMenuOpenModel

                        adminClosed : Query.Single ChromeState.Msg
                        adminClosed =
                            frameForSession admin AdminDashboard ChromeState.init
                    in
                    Expect.all
                        [ \_ ->
                            closed
                                |> Query.find [ profileTrigger ]
                                |> Query.has [ Selector.text "U" ]
                        , \_ ->
                            adminClosed
                                |> Query.find [ profileTrigger ]
                                |> Query.has [ Selector.text "A" ]
                        , \_ ->
                            closed
                                |> Query.find [ profileTrigger ]
                                |> Query.has [ ariaExpanded False ]
                        , \_ ->
                            opened
                                |> Query.find [ profileTrigger ]
                                |> Query.has [ ariaExpanded True ]
                        , \_ ->
                            closed
                                |> Query.find [ profileTrigger ]
                                |> Query.hasNot
                                    [ Selector.attribute
                                        (Attr.attribute "aria-controls" "profile-menu")
                                    ]
                        , \_ ->
                            opened
                                |> Query.find [ profileTrigger ]
                                |> Query.has
                                    [ Selector.attribute
                                        (Attr.attribute "aria-controls" "profile-menu")
                                    ]
                        , \_ -> opened |> expectCount 1 (Selector.id "profile-menu")
                        , \_ ->
                            closed
                                |> Query.find [ profileTrigger ]
                                |> Query.has
                                    [ Selector.attribute
                                        (Attr.attribute "aria-label"
                                            (I18n.en TidCommonProfile)
                                        )
                                    ]
                        ]
                        ()
            , test "the open menu lists the account actions, not the nav" <|
                \_ ->
                    let
                        menu : Query.Single ChromeState.Msg
                        menu =
                            frameFor profileMenuOpenModel
                                |> Query.find [ profileMenuSelector ]
                    in
                    Expect.all
                        [ \_ ->
                            menu
                                |> Query.has
                                    [ Selector.text (I18n.en (TidCommonSignedInAs "user")) ]
                        , \_ -> menu |> Query.has [ Selector.text (I18n.en TidNavSettings) ]
                        , \_ -> menu |> Query.has [ Selector.text (I18n.en TidNavLogout) ]
                        , \_ -> menu |> Query.hasNot [ Selector.text (I18n.en TidNavDiary) ]
                        , \_ -> menu |> Query.hasNot [ Selector.text (I18n.en TidNavSearch) ]
                        , \_ -> menu |> Query.hasNot [ Selector.text (I18n.en TidNavLibrary) ]
                        ]
                        ()
            , test "the closed frame hides the menu" <|
                \_ ->
                    frameFor ChromeState.init
                        |> Query.hasNot
                            [ Selector.text (I18n.en (TidCommonSignedInAs "user")) ]
            , test "the menu rows navigate and log out" <|
                \_ ->
                    let
                        menu : Query.Single ChromeState.Msg
                        menu =
                            frameFor profileMenuOpenModel
                                |> Query.find [ profileMenuSelector ]
                    in
                    Expect.all
                        [ \_ ->
                            menu
                                |> Query.find [ buttonContaining (I18n.en TidNavSettings) ]
                                |> Event.simulate Event.click
                                |> Event.expect (ChromeState.NavigateClicked Settings)
                        , \_ ->
                            menu
                                |> Query.find [ buttonContaining (I18n.en TidNavLogout) ]
                                |> Event.simulate Event.click
                                |> Event.expect ChromeState.LogoutClicked
                        ]
                        ()
            , test "the admin menu keeps language choices and distinct actions" <|
                \_ ->
                    let
                        english : Query.Single ChromeState.Msg
                        english =
                            profileMenuFor EN_US admin

                        hindi : Query.Single ChromeState.Msg
                        hindi =
                            profileMenuFor HI_IN admin
                    in
                    Expect.all
                        [ \_ ->
                            english
                                |> Query.has
                                    [ Selector.text (I18n.en (TidCommonSignedInAs "admin")) ]
                        , \_ ->
                            english
                                |> Query.find [ buttonContaining "English" ]
                                |> Query.has [ ariaPressed True ]
                        , \_ ->
                            english
                                |> Query.find [ buttonContaining "हिन्दी" ]
                                |> Query.has [ ariaPressed False ]
                        , \_ ->
                            english
                                |> Query.find [ buttonContaining "हिन्दी" ]
                                |> Event.simulate Event.click
                                |> Event.expect (ChromeState.LanguageClicked HI_IN)
                        , \_ ->
                            hindi
                                |> Query.find [ buttonContaining "English" ]
                                |> Query.has [ ariaPressed False ]
                        , \_ ->
                            hindi
                                |> Query.find [ buttonContaining "English" ]
                                |> Event.simulate Event.click
                                |> Event.expect (ChromeState.LanguageClicked EN_US)
                        , \_ ->
                            english
                                |> Query.find [ buttonContaining (I18n.en TidNavLogout) ]
                                |> Event.simulate Event.click
                                |> Event.expect ChromeState.LogoutClicked
                        ]
                        ()
            ]
        , describe "no drawer"
            [ test "the shell renders no drawer, scrim, or inert content" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            frameAt tabletDevice user (DiaryDay Nothing Nothing) ChromeState.init
                                |> Query.hasNot [ drawerSelector ]
                        , \_ ->
                            frameAt phoneDevice user (DiaryDay Nothing Nothing) ChromeState.init
                                |> Query.hasNot [ drawerSelector ]
                        , \_ ->
                            frameAt tabletDevice user (DiaryDay Nothing Nothing) ChromeState.init
                                |> Query.hasNot [ drawerScrimSelector ]
                        , \_ ->
                            frameAt phoneDevice user (DiaryDay Nothing Nothing) ChromeState.init
                                |> Query.hasNot [ drawerScrimSelector ]
                        , \_ ->
                            frameAt tabletDevice user (DiaryDay Nothing Nothing) ChromeState.init
                                |> Query.find [ shellContentSelector ]
                                |> Query.hasNot [ inertSelector ]
                        , \_ ->
                            frameAt phoneDevice user (DiaryDay Nothing Nothing) ChromeState.init
                                |> Query.find [ shellContentSelector ]
                                |> Query.hasNot [ inertSelector ]
                        ]
                        ()
            ]
        , describe "keyboard and Escape"
            [ test "Escape closes an open menu and is inert otherwise" <|
                \_ ->
                    let
                        themeOpen : ChromeState.Model
                        themeOpen =
                            openMenu ChromeState.ThemeMenuClicked

                        profileOpen : ChromeState.Model
                        profileOpen =
                            openMenu ChromeState.ProfileClicked

                        escaped : ChromeState.Msg -> ChromeState.Model -> ChromeState.Model
                        escaped msg model =
                            ChromeState.update msg model |> Tuple.first
                    in
                    Expect.all
                        [ \_ ->
                            escaped ChromeState.EscapePressed themeOpen
                                |> ChromeState.isThemeMenuOpen
                                |> Expect.equal False
                        , \_ ->
                            escaped ChromeState.EscapePressed profileOpen
                                |> ChromeState.isProfileMenuOpen
                                |> Expect.equal False
                        , \_ ->
                            escaped ChromeState.EscapePressed ChromeState.init
                                |> Expect.equal ChromeState.init
                        ]
                        ()
            , test "focus returns to the trigger after an explicit close" <|
                \_ ->
                    let
                        themeOpen : ChromeState.Model
                        themeOpen =
                            openMenu ChromeState.ThemeMenuClicked

                        profileOpen : ChromeState.Model
                        profileOpen =
                            openMenu ChromeState.ProfileClicked

                        escaped : ChromeState.Msg -> ChromeState.Model -> ChromeState.Model
                        escaped msg model =
                            ChromeState.update msg model |> Tuple.first
                    in
                    Expect.all
                        [ \_ ->
                            ChromeState.focusTargetAfter
                                ChromeState.EscapePressed
                                themeOpen
                                (escaped ChromeState.EscapePressed themeOpen)
                                |> Expect.equal (Just ThemeChoice.compactTriggerId)
                        , \_ ->
                            ChromeState.focusTargetAfter
                                ChromeState.EscapePressed
                                profileOpen
                                (escaped ChromeState.EscapePressed profileOpen)
                                |> Expect.equal (Just "app-profile-menu-trigger")
                        , \_ ->
                            ChromeState.focusTargetAfter
                                (ChromeState.ThemePreferenceClicked Theme.DarkMode)
                                themeOpen
                                (ChromeState.close themeOpen)
                                |> Expect.equal (Just ThemeChoice.compactTriggerId)
                        , \_ ->
                            ChromeState.focusTargetAfter
                                ChromeState.ThemeMenuClosed
                                themeOpen
                                (ChromeState.close themeOpen)
                                |> Expect.equal Nothing
                        , \_ ->
                            ChromeState.focusTargetAfter
                                (ChromeState.NavigateClicked Settings)
                                themeOpen
                                (ChromeState.close themeOpen)
                                |> Expect.equal Nothing
                        , \_ ->
                            ChromeState.focusTargetAfter
                                (ChromeState.LanguageClicked HI_IN)
                                profileOpen
                                (ChromeState.close profileOpen)
                                |> Expect.equal (Just "app-profile-menu-trigger")
                        , \_ ->
                            ChromeState.focusTargetAfter
                                (ChromeState.NavigateClicked Settings)
                                profileOpen
                                (ChromeState.close profileOpen)
                                |> Expect.equal (Just "app-profile-menu-trigger")
                        , \_ ->
                            ChromeState.focusTargetAfter
                                ChromeState.EscapePressed
                                ChromeState.init
                                ChromeState.init
                                |> Expect.equal Nothing
                        ]
                        ()
            , test "a late dismissal cannot close the newer menu" <|
                \_ ->
                    let
                        themeOpen : ChromeState.Model
                        themeOpen =
                            openMenu ChromeState.ThemeMenuClicked

                        profileOpen : ChromeState.Model
                        profileOpen =
                            openMenu ChromeState.ProfileClicked

                        dismiss : ChromeState.Msg -> ChromeState.Model -> ChromeState.Model
                        dismiss msg model =
                            ChromeState.update msg model |> Tuple.first
                    in
                    Expect.all
                        [ \_ ->
                            dismiss ChromeState.ThemeMenuClosed profileOpen
                                |> ChromeState.isProfileMenuOpen
                                |> Expect.equal True
                        , \_ ->
                            dismiss ChromeState.ProfileMenuClosed themeOpen
                                |> ChromeState.isThemeMenuOpen
                                |> Expect.equal True
                        ]
                        ()
            , test "layout changes close menus only across the phone boundary" <|
                \_ ->
                    let
                        profileOpen : ChromeState.Model
                        profileOpen =
                            openMenu ChromeState.ProfileClicked

                        phone : Device
                        phone =
                            { class = Element.Phone, orientation = Element.Portrait }

                        tablet : Device
                        tablet =
                            { class = Element.Tablet, orientation = Element.Landscape }

                        desktop : Device
                        desktop =
                            { class = Element.Desktop, orientation = Element.Landscape }
                    in
                    Expect.all
                        [ \_ ->
                            ChromeState.closeOnLayoutChange tablet phone profileOpen
                                |> ChromeState.isProfileMenuOpen
                                |> Expect.equal False
                        , \_ ->
                            ChromeState.closeOnLayoutChange phone tablet profileOpen
                                |> ChromeState.isProfileMenuOpen
                                |> Expect.equal False
                        , \_ ->
                            ChromeState.closeOnLayoutChange tablet desktop profileOpen
                                |> ChromeState.isProfileMenuOpen
                                |> Expect.equal True
                        ]
                        ()
            , test "chrome messages yield their outcomes" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            ChromeState.update
                                (ChromeState.NavigateClicked Settings)
                                ChromeState.init
                                |> Tuple.second
                                |> Expect.equal (ChromeState.Navigate Settings)
                        , \_ ->
                            ChromeState.update ChromeState.LogoutClicked ChromeState.init
                                |> Tuple.second
                                |> Expect.equal ChromeState.Logout
                        , \_ ->
                            ChromeState.update
                                (ChromeState.ThemePreferenceClicked Theme.DarkMode)
                                ChromeState.init
                                |> Tuple.second
                                |> Expect.equal (ChromeState.SetThemePreference Theme.DarkMode)
                        , \_ ->
                            ChromeState.update (ChromeState.LanguageClicked HI_IN) ChromeState.init
                                |> Tuple.second
                                |> Expect.equal (ChromeState.SetLanguage HI_IN)
                        ]
                        ()
            , test "the profile menu dismisses on focus-out and outside clicks" <|
                \_ ->
                    let
                        outside : Encode.Value
                        outside =
                            Encode.object
                                [ ( "id", Encode.string "page-control" )
                                , ( "parentElement", Encode.null )
                                ]

                        insideMenu : Encode.Value
                        insideMenu =
                            Encode.object
                                [ ( "id", Encode.string "profile-menu" )
                                , ( "parentElement", Encode.null )
                                ]

                        focusOut : Encode.Value -> ( String, Encode.Value )
                        focusOut target =
                            Event.custom "focusout"
                                (Encode.object [ ( "relatedTarget", target ) ])

                        click : Encode.Value -> Encode.Value
                        click target =
                            Encode.object [ ( "target", target ) ]
                    in
                    Expect.all
                        [ \_ ->
                            frameFor profileMenuOpenModel
                                |> Query.find [ profileMenuSelector ]
                                |> Event.simulate (focusOut outside)
                                |> Event.expect ChromeState.ProfileMenuClosed
                        , \_ ->
                            frameFor profileMenuOpenModel
                                |> Query.find [ profileTrigger ]
                                |> Event.simulate (focusOut outside)
                                |> Event.expect ChromeState.ProfileMenuClosed
                        , \_ ->
                            Decode.decodeValue
                                (Chrome.profileClickAwayDecoder ChromeState.ProfileMenuClosed)
                                (click insideMenu)
                                |> Result.toMaybe
                                |> Expect.equal Nothing
                        , \_ ->
                            Decode.decodeValue
                                (Chrome.profileClickAwayDecoder ChromeState.ProfileMenuClosed)
                                (click outside)
                                |> Result.toMaybe
                                |> Expect.equal (Just ChromeState.ProfileMenuClosed)
                        ]
                        ()
            , test "the theme and profile triggers emit their toggles" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt tabletDevice user Library
                    in
                    Expect.all
                        [ \_ ->
                            topbar
                                |> Query.find [ themeTrigger ]
                                |> Event.simulate Event.click
                                |> Event.expect ChromeState.ThemeMenuClicked
                        , \_ ->
                            topbar
                                |> Query.find [ profileTrigger ]
                                |> Event.simulate Event.click
                                |> Event.expect ChromeState.ProfileClicked
                        ]
                        ()
            , test "open chrome menus render from state" <|
                \_ ->
                    let
                        themeOpen : Query.Single ChromeState.Msg
                        themeOpen =
                            frameFor (openMenu ChromeState.ThemeMenuClicked)

                        profileOpen : Query.Single ChromeState.Msg
                        profileOpen =
                            frameFor profileMenuOpenModel
                    in
                    Expect.all
                        [ \_ -> themeOpen |> expectCount 1 (Selector.id ThemeChoice.menuId)
                        , \_ ->
                            themeOpen
                                |> Query.find [ themeTrigger ]
                                |> Query.has [ ariaExpanded True ]
                        , \_ -> profileOpen |> expectCount 1 (Selector.id "profile-menu")
                        , \_ ->
                            profileOpen
                                |> Query.find [ profileTrigger ]
                                |> Query.has [ ariaExpanded True ]
                        ]
                        ()
            , test "the theme trigger exposes its popover state" <|
                \_ ->
                    let
                        closed : Query.Single ChromeState.Msg
                        closed =
                            topbarAt tabletDevice user Library

                        opened : Query.Single ChromeState.Msg
                        opened =
                            topbarWithThemeMenu True (envFor tabletDevice) user Library
                    in
                    Expect.all
                        [ \_ ->
                            closed
                                |> Query.find [ themeTrigger ]
                                |> Query.has [ ariaExpanded False ]
                        , \_ ->
                            opened
                                |> Query.find [ themeTrigger ]
                                |> Query.has [ ariaExpanded True ]
                        , \_ ->
                            closed
                                |> Query.find [ themeTrigger ]
                                |> Query.hasNot
                                    [ Selector.attribute
                                        (Attr.attribute "aria-controls" ThemeChoice.menuId)
                                    ]
                        , \_ ->
                            opened
                                |> Query.find [ themeTrigger ]
                                |> Query.has
                                    [ Selector.attribute
                                        (Attr.attribute "aria-controls" ThemeChoice.menuId)
                                    ]
                        , \_ -> opened |> expectCount 1 (Selector.id ThemeChoice.menuId)
                        ]
                        ()
            , test "the desktop tab order runs brand, nav, theme, profile" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt tabletDevice user Library
                    in
                    Expect.all
                        [ \_ -> expectTabStop 0 (Selector.id "app-brand-link") topbar
                        , \_ -> expectTabStop 1 (navTarget "diary") topbar
                        , \_ -> expectTabStop 2 (navTarget "search") topbar
                        , \_ -> expectTabStop 3 (navTarget "library") topbar
                        , \_ -> expectTabStop 4 themeTrigger topbar
                        , \_ -> expectTabStop 5 profileTrigger topbar
                        ]
                        ()
            , test "the admin tab order runs brand, admin, theme, profile" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarAt tabletDevice admin AdminDashboard
                    in
                    Expect.all
                        [ \_ -> expectTabStop 0 (Selector.id "app-brand-link") topbar
                        , \_ -> expectTabStop 1 (navTarget "admin") topbar
                        , \_ -> expectTabStop 2 themeTrigger topbar
                        , \_ -> expectTabStop 3 profileTrigger topbar
                        ]
                        ()
            ]
        , describe "icon concepts"
            [ test "the bottom nav uses the family book and gear" <|
                \_ ->
                    let
                        nav : Query.Single Route
                        nav =
                            bottomNavFor (DiaryDay Nothing Nothing)
                    in
                    Expect.all
                        [ \_ ->
                            nav
                                |> Query.find [ navTarget "diary" ]
                                |> expectCount 1 (dataIcon "book")
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "diary" ]
                                |> expectCount 0 (dataIcon "home")
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "settings" ]
                                |> expectCount 1 (dataIcon "gear")
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "settings" ]
                                |> expectCount 0 (dataIcon "sliders")
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "search" ]
                                |> expectCount 1 (dataIcon "search")
                        , \_ ->
                            nav
                                |> Query.find [ navTarget "library" ]
                                |> expectCount 1 (dataIcon "library")
                        ]
                        ()
            , test "the theme trigger shows the saved preference glyph" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            topbarForPreference Theme.LightMode
                                |> Query.find [ themeTrigger ]
                                |> expectCount 1 (dataIcon "sun")
                        , \_ ->
                            topbarForPreference Theme.DarkMode
                                |> Query.find [ themeTrigger ]
                                |> expectCount 1 (dataIcon "moon")
                        , \_ ->
                            topbarForPreference Theme.System
                                |> Query.find [ themeTrigger ]
                                |> expectCount 1 (dataIcon "system")
                        ]
                        ()
            ]
        , describe "auth bar"
            [ test "signed-out login and setup offer theme and language controls" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            topbarAt phoneDevice anonymous AuthLogin
                                |> Query.has [ themeTrigger ]
                        , \_ ->
                            topbarAt phoneDevice anonymous BootstrapSetup
                                |> Query.has [ themeTrigger ]
                        , \_ ->
                            topbarAt phoneDevice anonymous AuthLogin
                                |> Query.has [ languageToggleSelector EN_US HI_IN ]
                        , \_ ->
                            topbarAt phoneDevice anonymous BootstrapSetup
                                |> Query.has [ languageToggleSelector EN_US HI_IN ]
                        , \_ ->
                            topbarAt phoneDevice anonymous AuthLogin
                                |> Query.hasNot [ profileTrigger ]
                        ]
                        ()
            , test "signed-out language control switches to the other language" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            topbarMessages (envForLanguage EN_US) anonymous AuthLogin
                                |> Query.find [ languageToggleSelector EN_US HI_IN ]
                                |> Event.simulate Event.click
                                |> Event.expect (ChromeState.LanguageClicked HI_IN)
                        , \_ ->
                            topbarMessages (envForLanguage HI_IN) anonymous BootstrapSetup
                                |> Query.find [ languageToggleSelector HI_IN EN_US ]
                                |> Event.simulate Event.click
                                |> Event.expect (ChromeState.LanguageClicked EN_US)
                        ]
                        ()
            , test "the compact theme chooser reflects the saved preference and opens" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            topbarMessages (envForThemePreference Theme.System) anonymous AuthLogin
                                |> Query.find [ themeMenuTriggerSelector Theme.System ]
                                |> Query.has [ ariaExpanded False ]
                        , \_ ->
                            topbarMessages (envForThemePreference Theme.System) anonymous AuthLogin
                                |> Query.hasNot [ themeOptionSelector Theme.DarkMode ]
                        , \_ ->
                            topbarMessages (envForThemePreference Theme.System) anonymous AuthLogin
                                |> Query.find [ themeMenuTriggerSelector Theme.System ]
                                |> Query.has
                                    [ Selector.id ThemeChoice.compactTriggerId
                                    , Selector.attribute
                                        (Attr.attribute "aria-controls" ThemeChoice.menuId)
                                    ]
                        , \_ ->
                            topbarMessages (envForThemePreference Theme.System) anonymous AuthLogin
                                |> Query.find [ themeMenuTriggerSelector Theme.System ]
                                |> Event.simulate Event.click
                                |> Event.expect ChromeState.ThemeMenuClicked
                        , \_ ->
                            topbarMenuMessages
                                (envForThemePreference Theme.System)
                                anonymous
                                AuthLogin
                                |> Query.find [ themeMenuTriggerSelector Theme.System ]
                                |> Query.has [ ariaExpanded True ]
                        ]
                        ()
            , test "the compact theme menu shows the saved choice and selects another" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            topbarMenuMessages
                                (envForThemePreference Theme.System)
                                anonymous
                                AuthLogin
                                |> Query.find [ themeOptionSelector Theme.System ]
                                |> Query.has [ ariaPressed True ]
                        , \_ ->
                            topbarMenuMessages
                                (envForThemePreference Theme.System)
                                anonymous
                                AuthLogin
                                |> Query.find [ themeOptionSelector Theme.LightMode ]
                                |> Event.simulate Event.click
                                |> Event.expect
                                    (ChromeState.ThemePreferenceClicked Theme.LightMode)
                        ]
                        ()
            , test "the theme menu dismisses when focus leaves the chooser" <|
                \_ ->
                    let
                        topbar : Query.Single ChromeState.Msg
                        topbar =
                            topbarMenuMessages
                                (envForThemePreference Theme.System)
                                anonymous
                                AuthLogin

                        focusLeft : ( String, Encode.Value )
                        focusLeft =
                            Event.custom "focusout"
                                (Encode.object
                                    [ ( "relatedTarget"
                                      , Encode.object
                                            [ ( "id", Encode.string "page-control" )
                                            , ( "parentElement", Encode.null )
                                            ]
                                      )
                                    ]
                                )
                    in
                    Expect.all
                        [ \_ ->
                            topbar
                                |> Query.find [ Selector.id ThemeChoice.menuId ]
                                |> Event.simulate focusLeft
                                |> Event.expect ChromeState.ThemeMenuClosed
                        , \_ ->
                            topbar
                                |> Query.find [ themeMenuTriggerSelector Theme.System ]
                                |> Event.simulate focusLeft
                                |> Event.expect ChromeState.ThemeMenuClosed
                        ]
                        ()
            ]
        , describe "route and pane preservation"
            [ test "a desktop frame keeps the top bar and page root without phone chrome" <|
                \_ ->
                    let
                        frame : Query.Single ChromeState.Msg
                        frame =
                            frameAt tabletDevice user SettingsApiKeys ChromeState.init
                    in
                    Expect.all
                        [ \_ -> frame |> Query.has [ pageRootSelector ]
                        , \_ -> frame |> Query.has [ topBarSelector ]
                        , \_ -> frame |> Query.hasNot [ bottomNavSelector ]
                        , \_ ->
                            frame
                                |> Query.find [ shellContentSelector ]
                                |> Query.hasNot [ inertSelector ]
                        ]
                        ()
            ]
        ]


desktopCurrentCases : List ( Route, String )
desktopCurrentCases =
    [ ( DiaryDay (Just date) (Just month), "diary" )
    , ( DiaryCalendar (Just month), "diary" )
    , ( NutritionDetails (Just date), "diary" )
    , ( FoodLogEntry "log-1" (Just date) Nothing, "diary" )
    , ( FoodSearch (Just date) (Just MealSlot.Lunch), "search" )
    , ( FoodShow "food-1" (Just date) (Just MealSlot.Lunch) Nothing, "search" )
    , ( AdHocLogCreate (Just date) (Just MealSlot.Lunch), "search" )
    , ( AiLogCreate (Just date) (Just MealSlot.Lunch), "search" )
    , ( Library, "library" )
    , ( CustomFoodShow "food-1", "library" )
    , ( MealList, "library" )
    , ( MealEdit "meal-1", "library" )
    ]


reservesOnPhone : Device -> Route -> Bool
reservesOnPhone device route =
    device.class == Element.Phone && isAppRoute route


openMenu : ChromeState.Msg -> ChromeState.Model
openMenu msg =
    ChromeState.update msg ChromeState.init |> Tuple.first


profileMenuOpenModel : ChromeState.Model
profileMenuOpenModel =
    openMenu ChromeState.ProfileClicked


frameFor : ChromeState.Model -> Query.Single ChromeState.Msg
frameFor model =
    frameForSession user (DiaryDay Nothing Nothing) model


frameForSession :
    Session
    -> Route
    -> ChromeState.Model
    -> Query.Single ChromeState.Msg
frameForSession session route model =
    frameAt tabletDevice session route model


frameAt :
    Device
    -> Session
    -> Route
    -> ChromeState.Model
    -> Query.Single ChromeState.Msg
frameAt device session route model =
    Element.el
        (ChromeState.bottomNavLayoutAttrs (envFor device) session route False identity)
        (ChromeState.viewFrame
            (envFor device)
            model
            session
            route
            False
            False
            Nothing
            Element.none
            identity
        )
        |> Element.layout []
        |> Query.fromHtml


topbarAt : Device -> Session -> Route -> Query.Single ChromeState.Msg
topbarAt device session route =
    topbarMessages (envFor device) session route


topbarForPreference : Theme.Preference -> Query.Single ChromeState.Msg
topbarForPreference preference =
    topbarMessages (envForThemePreferenceOn tabletDevice preference) user Library


topbarMessages : Env -> Session -> Route -> Query.Single ChromeState.Msg
topbarMessages =
    topbarWithThemeMenu False


topbarMenuMessages : Env -> Session -> Route -> Query.Single ChromeState.Msg
topbarMenuMessages =
    topbarWithThemeMenu True


topbarWithThemeMenu : Bool -> Env -> Session -> Route -> Query.Single ChromeState.Msg
topbarWithThemeMenu themeMenuOpen currentEnv session route =
    Chrome.topBarView
        currentEnv
        session
        route
        False
        { open = themeMenuOpen
        , onToggle = ChromeState.ThemeMenuClicked
        , onSelect = ChromeState.ThemePreferenceClicked
        , onClose = ChromeState.ThemeMenuClosed
        }
        ChromeState.ProfileClicked
        ChromeState.LanguageClicked
        ChromeState.NavigateClicked
        { profileLabel = "U", profileMenu = Nothing, onClose = ChromeState.ProfileMenuClosed }
        |> Element.layout []
        |> Query.fromHtml


topbarRoutes : Device -> Session -> Route -> Query.Single Route
topbarRoutes device session route =
    Chrome.topBarView
        (envFor device)
        session
        route
        False
        { open = False
        , onToggle = DiaryDay Nothing Nothing
        , onSelect = always (DiaryDay Nothing Nothing)
        , onClose = DiaryDay Nothing Nothing
        }
        (DiaryDay Nothing Nothing)
        (always (DiaryDay Nothing Nothing))
        identity
        { profileLabel = "U", profileMenu = Nothing, onClose = DiaryDay Nothing Nothing }
        |> Element.layout []
        |> Query.fromHtml


bottomNavFor : Route -> Query.Single Route
bottomNavFor route =
    Chrome.bottomNavBar (envFor phoneDevice) route identity
        |> Element.layout []
        |> Query.fromHtml


profileMenuFor : Language -> Session -> Query.Single ChromeState.Msg
profileMenuFor language session =
    Chrome.profileMenu
        (envForLanguage language)
        session
        { onSettings = ChromeState.NavigateClicked Settings
        , onLogout = ChromeState.LogoutClicked
        , onClose = ChromeState.ProfileMenuClosed
        }
        ChromeState.LanguageClicked
        |> Element.layout []
        |> Query.fromHtml


expectCount : Int -> Selector -> Query.Single msg -> Expect.Expectation
expectCount expected selector root =
    root
        |> Query.findAll [ selector ]
        |> Query.count (Expect.equal expected)


expectTabStop : Int -> Selector -> Query.Single msg -> Expect.Expectation
expectTabStop position selector root =
    root
        |> Query.findAll [ tabStop ]
        |> Query.index position
        |> Query.has [ selector ]


buttonContaining : String -> Selector
buttonContaining label =
    Selector.all
        [ Selector.attribute (Attr.attribute "role" "button")
        , Selector.containing [ Selector.text label ]
        ]


navTarget : String -> Selector
navTarget target =
    Selector.attribute (Attr.attribute "data-nav-target" target)


dataIcon : String -> Selector
dataIcon iconName =
    Selector.attribute (Attr.attribute "data-icon" iconName)


ariaCurrentPage : Selector
ariaCurrentPage =
    Selector.attribute (Attr.attribute "aria-current" "page")


activePill : Selector
activePill =
    Selector.attribute (Attr.attribute "data-testid" "bottom-nav-pill")


{-| elm-ui emits the camel-cased `tabIndex` attribute for its focusable
buttons, so the selector follows the rendered DOM rather than browser
normalisation.
-}
tabStop : Selector
tabStop =
    Selector.attribute (Attr.attribute "tabIndex" "0")


{-| elm-ui's `Region.navigation` renders a real `<nav>` element rather than a
role attribute, so the landmark is matched by tag.
-}
navLandmark : Selector
navLandmark =
    Selector.tag "nav"


themeTrigger : Selector
themeTrigger =
    Selector.id ThemeChoice.compactTriggerId


profileTrigger : Selector
profileTrigger =
    Selector.all
        [ Selector.attribute (Attr.attribute "role" "button")
        , Selector.attribute (Attr.attribute "aria-label" (I18n.en TidCommonProfile))
        ]


profileMenuSelector : Selector
profileMenuSelector =
    Selector.attribute (Attr.attribute "data-testid" "profile-menu")


drawerSelector : Selector
drawerSelector =
    Selector.id "app-drawer"


drawerScrimSelector : Selector
drawerScrimSelector =
    Selector.attribute (Attr.attribute "data-testid" "app-drawer-scrim")


inertSelector : Selector
inertSelector =
    Selector.attribute (Attr.attribute "inert" "")


shellContentSelector : Selector
shellContentSelector =
    Selector.attribute (Attr.attribute "data-testid" "app-shell-content")


topBarSelector : Selector
topBarSelector =
    Selector.attribute (Attr.attribute "data-testid" "app-topbar")


bottomNavSelector : Selector
bottomNavSelector =
    Selector.attribute (Attr.attribute "data-testid" "app-bottom-nav")


pageRootSelector : Selector
pageRootSelector =
    Selector.attribute (Attr.attribute "data-testid" "page-root")


ariaExpanded : Bool -> Selector
ariaExpanded expanded =
    Selector.attribute
        (Attr.attribute "aria-expanded"
            (if expanded then
                "true"

             else
                "false"
            )
        )


ariaPressed : Bool -> Selector
ariaPressed active =
    Selector.attribute
        (Attr.attribute "aria-pressed"
            (if active then
                "true"

             else
                "false"
            )
        )


themeMenuTriggerSelector : Theme.Preference -> Selector
themeMenuTriggerSelector preference =
    Selector.all
        [ Selector.attribute (Attr.attribute "role" "button")
        , Selector.attribute
            (Attr.attribute "aria-label"
                (I18n.en TidSettingsThemeTitle ++ ": " ++ themePreferenceLabel preference)
            )
        ]


themeOptionSelector : Theme.Preference -> Selector
themeOptionSelector preference =
    Selector.all
        [ Selector.attribute (Attr.attribute "role" "button")
        , Selector.containing [ Selector.text (themePreferenceLabel preference) ]
        ]


themePreferenceLabel : Theme.Preference -> String
themePreferenceLabel preference =
    I18n.en
        (case preference of
            Theme.System ->
                TidCommonThemeSystem

            Theme.LightMode ->
                TidCommonThemeLight

            Theme.DarkMode ->
                TidCommonThemeDark
        )


languageToggleSelector : Language -> Language -> Selector
languageToggleSelector currentLanguage targetLanguage =
    Selector.all
        [ Selector.attribute (Attr.attribute "role" "button")
        , Selector.attribute
            (Attr.attribute "aria-label"
                (I18n.t currentLanguage TidSettingsLanguageTitle
                    ++ ": "
                    ++ I18n.languageName targetLanguage
                )
            )
        ]


date : LocalDate
date =
    Fixtures.date "2026-07-20"


month : String
month =
    "2026-07"


isAppRoute : Route -> Bool
isAppRoute route =
    route /= AuthLogin && route /= BootstrapSetup


envFor : Device -> Env
envFor device =
    { theme = Theme.forMode Theme.Light
    , device = device
    , viewport = RegularViewport
    , language = EN_US
    }


envForLanguage : Language -> Env
envForLanguage language =
    { envForPhone | language = language }


envForThemePreference : Theme.Preference -> Env
envForThemePreference =
    envForThemePreferenceOn phoneDevice


envForThemePreferenceOn : Device -> Theme.Preference -> Env
envForThemePreferenceOn device preference =
    let
        base : Env
        base =
            envFor device
    in
    { base
        | theme =
            Theme.forState
                (Theme.fromFlags (Theme.preferenceToString preference) False)
    }


envForPhone : Env
envForPhone =
    envFor phoneDevice


phoneDevice : Device
phoneDevice =
    { class = Element.Phone, orientation = Element.Portrait }


tabletDevice : Device
tabletDevice =
    { class = Element.Tablet, orientation = Element.Portrait }


user : Session
user =
    Authenticated { id = "1", username = "user", role = Auth.User }


admin : Session
admin =
    Authenticated { id = "2", username = "admin", role = Auth.Admin }


anonymous : Session
anonymous =
    Unauthenticated

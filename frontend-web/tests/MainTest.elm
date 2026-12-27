module MainTest exposing (tests)

{-| Laws for the device-class decision and the chrome navigation rewrite.

Width classification is one full-range property: every width has exactly one
class according to the documented breakpoints. The 1439/1440 workspace boundary
is asserted deterministically inside that property, not as a separate example.

-}

import Api.Client as Client
import Chrome
import Data.Auth as Auth exposing (LoginSession, Session(..))
import Data.MealSlot exposing (MealSlot(..))
import Data.Route exposing (Route(..))
import Element exposing (DeviceClass(..), Orientation(..))
import Expect exposing (Expectation)
import Fuzz exposing (Fuzzer)
import Html.Attributes as Attr
import Main
import Page
import Support.ErrorState as ErrorState
import Support.Fixtures as Fixtures
import Support.Fuzz as FuzzSupport
import Test exposing (Test, describe, fuzz, fuzz2, fuzz3, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector exposing (Selector)
import Translations.Util exposing (Language(..))
import Ui.Env as UiEnv exposing (Env, Viewport(..))
import Ui.Theme as Theme exposing (Theme)
import Ui.ThemeChoice as ThemeChoice


tests : Test
tests =
    describe "Main"
        [ describe "classifyDevice"
            [ fullWidthRange
            , classDependsOnlyOnWidth
            , orientationLaw
            ]
        , describe "reclassifyDevice" [ reclassifyLaw ]
        , describe "viewport classification"
            [ viewportBreakpoint
            , viewportResizeIsSemantic
            ]
        , describe "normalizeChromeNavigation"
            [ genericSearchNavigation
            , navigationIsUnchangedOtherwise
            ]
        , describe "theme menu focus" [ themeMenuFocusFollowsExplicitClose ]
        , describe "environment derivation" [ environmentComesFromCanonicalState ]
        , describe "rendersOnePane" [ renderedPaneLayoutDrivesScrollReset ]
        , describe "logoutStillApplies" [ staleLogoutIsIgnored ]
        , describe "boot decision" [ bootDecisionTable, bootPanelShowsUnreachable ]
        , describe "boot requests" [ bootRequestsAreThePair ]
        , describe "expired notice" [ expiredNoticeTransitions ]
        ]


fullWidthRange : Test
fullWidthRange =
    fuzz widthFuzzer "every width maps to exactly one device class" <|
        \widthValue ->
            Expect.all
                [ \_ ->
                    Main.classifyDevice widthValue 900
                        |> .class
                        |> Expect.equal (expectedClass widthValue)
                , \_ -> boundaryCases |> List.map boundaryExpectation |> expectAll
                ]
                ()


boundaryCases : List ( Int, DeviceClass )
boundaryCases =
    [ ( 599, Phone )
    , ( 600, Tablet )
    , ( 1439, Tablet )
    , ( 1440, Desktop )
    , ( 1920, Desktop )
    , ( 1921, BigDesktop )
    ]


boundaryExpectation : ( Int, DeviceClass ) -> Expectation
boundaryExpectation ( widthValue, expected ) =
    Main.classifyDevice widthValue 900
        |> .class
        |> Expect.equal expected
        |> Expect.onFail ("width " ++ String.fromInt widthValue)


expectedClass : Int -> DeviceClass
expectedClass widthValue =
    if widthValue < 600 then
        Phone

    else if widthValue < 1440 then
        Tablet

    else if widthValue <= 1920 then
        Desktop

    else
        BigDesktop


classDependsOnlyOnWidth : Test
classDependsOnlyOnWidth =
    fuzz3 widthFuzzer
        heightFuzzer
        heightFuzzer
        "the device class depends only on width, not height"
        (\widthValue firstHeight secondHeight ->
            (Main.classifyDevice widthValue firstHeight |> .class)
                |> Expect.equal (Main.classifyDevice widthValue secondHeight |> .class)
        )


orientationLaw : Test
orientationLaw =
    fuzz2 widthFuzzer
        heightFuzzer
        "orientation is portrait exactly when width is less than height"
        (\widthValue heightValue ->
            ((Main.classifyDevice widthValue heightValue |> .orientation) == Portrait)
                |> Expect.equal (widthValue < heightValue)
        )


{-| The full two-branch law: a changed classification is returned as `Just` the
new device, and reclassifying the current classification is a no-op.
-}
reclassifyLaw : Test
reclassifyLaw =
    fuzz3 widthFuzzer
        heightFuzzer
        FuzzSupport.device
        "reclassify returns Just the new device exactly when it differs"
        (\widthValue heightValue current ->
            let
                next : Element.Device
                next =
                    Main.classifyDevice widthValue heightValue
            in
            Expect.all
                [ \_ ->
                    Main.reclassifyDevice widthValue heightValue current
                        |> Expect.equal
                            (if next == current then
                                Nothing

                             else
                                Just next
                            )
                , \_ ->
                    Main.reclassifyDevice widthValue heightValue next |> Expect.equal Nothing
                ]
                ()
        )


viewportBreakpoint : Test
viewportBreakpoint =
    test "the viewport category changes between 359 and 360px" <|
        \_ ->
            Expect.all
                [ \_ -> UiEnv.viewportForWidth 320 |> Expect.equal NarrowViewport
                , \_ -> UiEnv.viewportForWidth 359 |> Expect.equal NarrowViewport
                , \_ -> UiEnv.viewportForWidth 360 |> Expect.equal RegularViewport
                , \_ -> UiEnv.viewportForWidth 485 |> Expect.equal RegularViewport
                ]
                ()


{-| The semantic comparison is what keeps a continuous drag from re-rendering
inside one category, while still crossing the breakpoint in either direction.
-}
viewportResizeIsSemantic : Test
viewportResizeIsSemantic =
    test "resize changes the model only across the viewport category" <|
        \_ ->
            Expect.all
                [ \_ -> Main.reclassifyViewport 320 NarrowViewport |> Expect.equal Nothing
                , \_ -> Main.reclassifyViewport 359 NarrowViewport |> Expect.equal Nothing
                , \_ ->
                    Main.reclassifyViewport 360 NarrowViewport
                        |> Expect.equal (Just RegularViewport)
                , \_ -> Main.reclassifyViewport 485 RegularViewport |> Expect.equal Nothing
                , \_ ->
                    Main.reclassifyViewport 359 RegularViewport
                        |> Expect.equal (Just NarrowViewport)
                ]
                ()


genericSearchNavigation : Test
genericSearchNavigation =
    fuzz routeFuzzer
        "a generic food search inherits a date only from a dated diary page"
        (\current ->
            let
                expected : Route
                expected =
                    case current of
                        DiaryDay (Just date) _ ->
                            FoodSearch (Just date) Nothing

                        _ ->
                            FoodSearch Nothing Nothing
            in
            Main.normalizeChromeNavigation current (FoodSearch Nothing Nothing)
                |> Expect.equal expected
        )


{-| The converse half of the rewrite law: every target other than the generic
`FoodSearch Nothing Nothing` is left untouched, whatever the current route.
-}
navigationIsUnchangedOtherwise : Test
navigationIsUnchangedOtherwise =
    fuzz2 routeFuzzer
        navigableTarget
        "navigation is unchanged unless a dated diary page targets a generic search"
        (\current target ->
            Main.normalizeChromeNavigation current target |> Expect.equal target
        )


{-| Escape and a preference choice remove the focused menu row, so focus must
return to the compact trigger. Outside clicks, focus leaving the chooser, and
explicit navigation actions leave focus with whatever the user chose instead.
Browser history and layout changes have no clicked target to move focus to, so
they restore the trigger only while the menu is still open; a focus-out close
happens first and cannot be followed by a later focus pull.
-}
themeMenuFocusFollowsExplicitClose : Test
themeMenuFocusFollowsExplicitClose =
    test "focus returns for explicit and implicit theme-menu closes" <|
        \_ ->
            let
                opened : Chrome.Model
                opened =
                    Chrome.update Chrome.ThemeMenuClicked Chrome.init
                        |> Tuple.first

                escaped : Chrome.Model
                escaped =
                    Chrome.update Chrome.EscapePressed opened
                        |> Tuple.first

                chosen : Chrome.Model
                chosen =
                    Chrome.update
                        (Chrome.ThemePreferenceClicked Theme.DarkMode)
                        opened
                        |> Tuple.first

                dismissed : Chrome.Model
                dismissed =
                    Chrome.update Chrome.ThemeMenuClosed opened
                        |> Tuple.first

                navigated : Chrome.Model
                navigated =
                    Chrome.update (Chrome.NavigateClicked Settings) opened
                        |> Tuple.first

                toggled : Chrome.Model
                toggled =
                    Chrome.update Chrome.ThemeMenuClicked opened
                        |> Tuple.first

                implicitlyClosed : Chrome.Model
                implicitlyClosed =
                    Chrome.close opened
            in
            Expect.all
                [ \_ ->
                    Chrome.focusTargetAfter Chrome.EscapePressed opened escaped
                        |> Expect.equal (Just ThemeChoice.compactTriggerId)
                , \_ ->
                    Chrome.focusTargetAfter
                        (Chrome.ThemePreferenceClicked Theme.DarkMode)
                        opened
                        chosen
                        |> Expect.equal (Just ThemeChoice.compactTriggerId)
                , \_ ->
                    Chrome.focusTargetAfter Chrome.ThemeMenuClosed opened dismissed
                        |> Expect.equal Nothing
                , \_ ->
                    Chrome.focusTargetAfter
                        (Chrome.NavigateClicked Settings)
                        opened
                        navigated
                        |> Expect.equal Nothing
                , \_ ->
                    Chrome.focusTargetAfter Chrome.ThemeMenuClicked opened toggled
                        |> Expect.equal Nothing
                , \_ ->
                    Chrome.focusTargetAfter Chrome.EscapePressed Chrome.init Chrome.init
                        |> Expect.equal Nothing
                , \_ ->
                    Main.themeMenuImplicitFocusTarget opened implicitlyClosed
                        |> Expect.equal (Just ThemeChoice.compactTriggerId)
                , \_ ->
                    Main.themeMenuImplicitFocusTarget Chrome.init opened
                        |> Expect.equal Nothing
                , \_ ->
                    Main.themeMenuImplicitFocusTarget Chrome.init Chrome.init
                        |> Expect.equal Nothing
                , \_ ->
                    -- A focus-out close is already complete, so a later
                    -- implicit close has nothing to restore.
                    Main.themeMenuImplicitFocusTarget
                        dismissed
                        (Chrome.close dismissed)
                        |> Expect.equal Nothing
                ]
                ()


{-| `Ui.Env` is a projection, not stored model state: the palette follows the
canonical preference plus system scheme, while the independent view inputs pass
through unchanged.
-}
environmentComesFromCanonicalState : Test
environmentComesFromCanonicalState =
    test "the env theme and view inputs are derived from canonical state" <|
        \_ ->
            let
                envFor : String -> Bool -> Env
                envFor rawPreference systemPrefersDark =
                    Main.envForModel
                        { themeState =
                            Theme.fromFlags rawPreference systemPrefersDark
                        , viewConfig = testViewConfig
                        }

                systemDark : Theme
                systemDark =
                    envFor "system" True |> .theme

                systemLight : Theme
                systemLight =
                    envFor "system" False |> .theme

                lightOverride : Theme
                lightOverride =
                    envFor "light" True |> .theme

                darkOverride : Theme
                darkOverride =
                    envFor "dark" False |> .theme

                env : Env
                env =
                    envFor "system" False
            in
            Expect.all
                [ \_ -> systemDark.mode |> Expect.equal Theme.Dark
                , \_ -> systemLight.mode |> Expect.equal Theme.Light
                , \_ -> lightOverride.mode |> Expect.equal Theme.Light
                , \_ -> darkOverride.mode |> Expect.equal Theme.Dark
                , \_ -> systemDark.preference |> Expect.equal Theme.System
                , \_ -> lightOverride.preference |> Expect.equal Theme.LightMode
                , \_ -> darkOverride.preference |> Expect.equal Theme.DarkMode
                , \_ -> env.device |> Expect.equal testViewConfig.device
                , \_ -> env.viewport |> Expect.equal testViewConfig.viewport
                , \_ -> env.language |> Expect.equal testViewConfig.language
                ]
                ()


testViewConfig : Main.ViewConfig
testViewConfig =
    { device = { class = Tablet, orientation = Landscape }
    , viewport = NarrowViewport
    , language = HI_IN
    }


{-| The scroll-reset decision follows `Ui.Workspace`'s visibility rule, so the
same two-pane model resets on Phone/Tablet (one rendered pane) but not on a
desktop (two rendered panes).
-}
renderedPaneLayoutDrivesScrollReset : Test
renderedPaneLayoutDrivesScrollReset =
    test "scroll resets from the rendered pane layout, not the model pane count" <|
        \_ ->
            let
                twoPaneRoute : Route
                twoPaneRoute =
                    DiaryDay (Just Fixtures.today) (Just "2026-07")

                twoPanePage : Page.Model
                twoPanePage =
                    pageFor twoPaneRoute

                onePanePage : Page.Model
                onePanePage =
                    pageFor MealList

                bootPage : Page.Model
                bootPage =
                    Page.init { route = twoPaneRoute, today = Nothing, sessionExpired = False }
                        |> Fixtures.tupleFirst
            in
            Expect.all
                [ \_ -> scrollOn Phone twoPaneRoute twoPanePage |> Expect.equal True
                , \_ -> scrollOn Tablet twoPaneRoute twoPanePage |> Expect.equal True
                , \_ -> scrollOn Desktop twoPaneRoute twoPanePage |> Expect.equal False
                , \_ -> scrollOn BigDesktop twoPaneRoute twoPanePage |> Expect.equal False
                , \_ -> scrollOn Desktop MealList onePanePage |> Expect.equal True
                , \_ -> Page.isLoading bootPage |> Expect.equal True
                , \_ -> scrollOn Phone twoPaneRoute bootPage |> Expect.equal True
                , \_ -> scrollOn Desktop twoPaneRoute bootPage |> Expect.equal False
                ]
                ()


{-| A late completion from an earlier logout, or any completion after the flag
was cleared by a new login, must not clear the current session.
-}
staleLogoutIsIgnored : Test
staleLogoutIsIgnored =
    test "only the active logout generation can tear down the session" <|
        \_ ->
            Expect.all
                [ \_ -> Main.logoutStillApplies True 2 2 |> Expect.equal True
                , \_ -> Main.logoutStillApplies True 1 2 |> Expect.equal False
                , \_ -> Main.logoutStillApplies False 2 2 |> Expect.equal False
                ]
                ()


{-| The boot decision table: transport failures on the session request show the
unreachable panel, every other failure keeps the old unauthenticated path, and
either side missing keeps waiting.
-}
bootDecisionTable : Test
bootDecisionTable =
    test "network failures are unreachable, other failures keep the old path" <|
        \_ ->
            let
                identity : Auth.Identity
                identity =
                    { id = "user-1", username = "user", role = Auth.User }

                loginSession : LoginSession
                loginSession =
                    { identity = identity, profile = Nothing }

                adminStatus : Auth.BootstrapStatus
                adminStatus =
                    { adminExists = True }

                noAdminStatus : Auth.BootstrapStatus
                noAdminStatus =
                    { adminExists = False }

                session : Maybe (Result Client.ApiError LoginSession)
                session =
                    Just (Ok loginSession)

                status : Maybe (Result Client.ApiError Auth.BootstrapStatus)
                status =
                    Just (Ok adminStatus)

                table : List BootRow
                table =
                    [ bootRow "session NetworkError"
                        (Just (Err Client.NetworkError))
                        status
                        Main.BootUnreachable
                    , bootRow "session Timeout"
                        (Just (Err Client.Timeout))
                        (Just (Err Client.BadBody))
                        Main.BootUnreachable
                    , bootRow "401"
                        (Just (Err (Client.BadStatus 401 "" "unknown")))
                        status
                        (Main.BootDone Unauthenticated True)
                    , bootRow "403"
                        (Just (Err (Client.BadStatus 403 "forbidden" "no")))
                        (Just (Err Client.BadBody))
                        (Main.BootDone Unauthenticated True)
                    , bootRow "404"
                        (Just (Err (Client.BadStatus 404 "not_found" "gone")))
                        (Just (Err Client.BadBody))
                        (Main.BootDone Unauthenticated True)
                    , bootRow "500"
                        (Just (Err (Client.BadStatus 500 "server_error" "boom")))
                        (Just (Err Client.BadBody))
                        (Main.BootDone Unauthenticated True)
                    , bootRow "503"
                        (Just (Err (Client.BadStatus 503 "unavailable" "")))
                        (Just (Err Client.BadBody))
                        (Main.BootDone Unauthenticated True)
                    , bootRow "RateLimited"
                        (Just (Err (Client.RateLimited (Just 10))))
                        (Just (Err Client.BadBody))
                        (Main.BootDone Unauthenticated True)
                    , bootRow "BadUrl"
                        (Just (Err Client.BadUrl))
                        (Just (Err Client.BadBody))
                        (Main.BootDone Unauthenticated True)
                    , bootRow "BadBody"
                        (Just (Err Client.BadBody))
                        (Just (Err Client.BadBody))
                        (Main.BootDone Unauthenticated True)
                    , bootRow "signed in without an admin"
                        session
                        (Just (Ok noAdminStatus))
                        (Main.BootDone (Authenticated identity) False)
                    , bootRow "signed in with a failed status check"
                        session
                        (Just (Err Client.NetworkError))
                        (Main.BootDone (Authenticated identity) True)
                    , bootRow "waiting for the session"
                        Nothing
                        status
                        Main.BootWaiting
                    , bootRow "waiting for the status"
                        session
                        Nothing
                        Main.BootWaiting
                    ]
            in
            table
                |> List.map
                    (\entry ->
                        Main.bootDecision entry.session entry.status
                            |> Expect.equal entry.expected
                            |> Expect.onFail entry.label
                    )
                |> expectAll


bootPanelShowsUnreachable : Test
bootPanelShowsUnreachable =
    test "the unreachable boot panel is a Ringo state panel with Retry, not the boot skeleton" <|
        \_ ->
            let
                html : Query.Single Main.Msg
                html =
                    Main.bootPanel ErrorState.viewEnv
                        |> Element.layout []
                        |> Query.fromHtml

                ringoSelector : Selector
                ringoSelector =
                    Selector.attribute (Attr.attribute "data-testid" "ringo")
            in
            Expect.all
                [ \_ ->
                    html
                        |> Query.findAll [ ringoSelector ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    html
                        |> Query.find [ ringoSelector ]
                        |> Query.has
                            [ Selector.attribute
                                (Attr.attribute "data-ringo-pose" "unreachable")
                            ]
                , \_ -> html |> Query.has [ Selector.text "Retry" ]
                , \_ ->
                    html
                        |> Query.has
                            [ Selector.attribute
                                (Attr.attribute "data-testid" "state-panel")
                            ]
                , \_ ->
                    html
                        |> Query.findAll
                            [ Selector.attribute (Attr.attribute "role" "status") ]
                        |> Query.count (Expect.equal 0)
                ]
                ()


bootRequestsAreThePair : Test
bootRequestsAreThePair =
    test "cold start and Retry send the session and bootstrap-status requests" <|
        \_ ->
            Main.bootRequests
                |> Expect.equal [ Main.RequestSession, Main.RequestBootstrapStatus ]


type alias BootRow =
    { label : String
    , session : Maybe (Result Client.ApiError LoginSession)
    , status : Maybe (Result Client.ApiError Auth.BootstrapStatus)
    , expected : Main.BootOutcome
    }


bootRow :
    String
    -> Maybe (Result Client.ApiError LoginSession)
    -> Maybe (Result Client.ApiError Auth.BootstrapStatus)
    -> Main.BootOutcome
    -> BootRow
bootRow label session status expected =
    { label = label, session = session, status = status, expected = expected }


expiredNoticeTransitions : Test
expiredNoticeTransitions =
    test "only session expiry raises the notice and sign-out clears it" <|
        \_ ->
            Expect.all
                [ \_ -> Main.expiredNotice Page.SessionExpired False |> Expect.equal True
                , \_ -> Main.expiredNotice Page.SessionExpired True |> Expect.equal True
                , \_ -> Main.expiredNotice Page.Logout True |> Expect.equal False
                , \_ -> Main.expiredNotice Page.Logout False |> Expect.equal False
                , \_ -> Main.expiredNotice Page.NoOutMsg True |> Expect.equal True
                , \_ -> Main.expiredNotice Page.NoOutMsg False |> Expect.equal False
                , \_ ->
                    Main.expiredNotice (Page.Navigate Settings) True
                        |> Expect.equal True
                ]
                ()


pageFor : Route -> Page.Model
pageFor route =
    Page.init { route = route, today = Just Fixtures.today, sessionExpired = False }
        |> Fixtures.tupleFirst


scrollEnv : DeviceClass -> Env
scrollEnv class =
    { theme = Theme.forMode Theme.Light
    , device = { class = class, orientation = Portrait }
    , viewport = RegularViewport
    , language = EN_US
    }


scrollOn : DeviceClass -> Route -> Page.Model -> Bool
scrollOn class route page =
    Main.rendersOnePane (scrollEnv class) route page


{-| Any target except the generic `FoodSearch Nothing Nothing`, which is the one
route a chrome navigation rewrites. Mapping the excluded case avoids
`Fuzz.filter` retries and keeps the law total.
-}
navigableTarget : Fuzzer Route
navigableTarget =
    Fuzz.oneOf
        [ routeFuzzer
            |> Fuzz.map
                (\target ->
                    case target of
                        FoodSearch Nothing Nothing ->
                            FoodSearch Nothing (Just Lunch)

                        _ ->
                            target
                )
        , Fuzz.map (\slot -> FoodSearch Nothing (Just slot)) FuzzSupport.mealSlot
        ]


routeFuzzer : Fuzzer Route
routeFuzzer =
    Fuzz.oneOf [ FuzzSupport.route, Fuzz.constant NotFound ]


widthFuzzer : Fuzzer Int
widthFuzzer =
    Fuzz.frequency
        [ ( 4, Fuzz.intRange 0 100000 )
        , ( 1, Fuzz.oneOfValues [ 0, 599, 600, 1439, 1440, 1920, 1921, 100000 ] )
        ]


heightFuzzer : Fuzzer Int
heightFuzzer =
    Fuzz.frequency
        [ ( 4, Fuzz.intRange 0 100000 )
        , ( 1, Fuzz.oneOfValues [ 0, 1, 599, 600, 1439, 1440, 1920, 1921, 100000 ] )
        ]


expectAll : List Expectation -> Expectation
expectAll expectations =
    Expect.all (List.map (\expectation _ -> expectation) expectations) ()

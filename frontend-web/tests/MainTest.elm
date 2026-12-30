module MainTest exposing (tests)

{-| Laws for the device-class decision, menu focus and the derived environment.

Width classification is one full-range property: every width has exactly one
class according to the documented breakpoints. The 1439/1440 workspace boundary
is asserted deterministically inside that property, not as a separate example.

-}

import Chrome
import Data.Route exposing (Route(..))
import Element exposing (DeviceClass(..), Orientation(..))
import Expect exposing (Expectation)
import Fuzz exposing (Fuzzer)
import Main
import Support.Fuzz as FuzzSupport
import Test exposing (Test, describe, fuzz, fuzz2, fuzz3, test)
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
        , describe "theme menu focus" [ themeMenuFocusFollowsExplicitClose ]
        , describe "environment derivation" [ environmentComesFromCanonicalState ]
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

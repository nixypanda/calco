module Ui.ThemeTest exposing (tests)

{-| Theme state laws: old saved light/dark values stay explicit, missing or
unknown values follow the system, and the effective theme is always derived
from the saved preference plus the latest operating-system scheme.
-}

import Element
import Expect
import Fuzz exposing (Fuzzer)
import Html.Attributes as Attr
import Json.Decode as Decode
import Json.Encode as Encode
import Support.Color as Color
import Test exposing (Test, describe, fuzz, fuzz2, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Translations.Util exposing (Language(..))
import Ui.Theme as Theme exposing (Theme)
import Ui.ThemeChoice as ThemeChoice


tests : Test
tests =
    describe "Ui.Theme"
        [ describe "saved preference"
            [ test "old light and dark values stay explicit" <|
                \_ ->
                    [ Theme.preferenceFromString "light"
                    , Theme.preferenceFromString "dark"
                    ]
                        |> Expect.equal [ Theme.LightMode, Theme.DarkMode ]
            , test "missing and unknown values follow the system" <|
                \_ ->
                    [ Theme.preferenceFromString ""
                    , Theme.preferenceFromString "sepia"
                    ]
                        |> Expect.equal [ Theme.System, Theme.System ]
            , fuzz preferenceFuzzer "a preference roundtrips through storage" <|
                \preference ->
                    Theme.preferenceFromString (Theme.preferenceToString preference)
                        |> Expect.equal preference
            ]
        , describe "compact click-away"
            [ test "the opening click and clicks inside the menu are ignored" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            decodeThemeClick
                                [ "path", "", ThemeChoice.compactTriggerId ]
                                |> Expect.equal Nothing
                        , \_ ->
                            decodeThemeClick
                                [ "span", "", ThemeChoice.menuId ]
                                |> Expect.equal Nothing
                        ]
                        ()
            , test "clicks outside the theme chooser dismiss the menu" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            decodeThemeClick
                                [ "button", "", "body", "" ]
                                |> Expect.equal (Just ())
                        , \_ ->
                            decodeThemeClick [ "" ]
                                |> Expect.equal (Just ())
                        ]
                        ()
            ]
        , describe "compact focus leave"
            [ test "focus moving inside the chooser keeps the menu open" <|
                \_ ->
                    [ decodeThemeFocusOut [ "", ThemeChoice.compactTriggerId ]
                    , decodeThemeFocusOut [ "button", "", ThemeChoice.menuId ]
                    ]
                        |> Expect.equal [ Nothing, Nothing ]
            , test "focus leaving the chooser dismisses the menu" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            decodeThemeFocusOut
                                [ "button", "", "body", "" ]
                                |> Expect.equal (Just ())
                        , \_ ->
                            decodeThemeFocusOut [ "" ]
                                |> Expect.equal (Just ())
                        ]
                        ()
            ]
        , describe "typed state"
            [ test "flags initialize the saved choice and system scheme" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            Theme.fromFlags "system" True
                                |> Theme.forState
                                |> .mode
                                |> Expect.equal Theme.Dark
                        , \_ ->
                            Theme.fromFlags "light" True
                                |> Theme.forState
                                |> .preference
                                |> Expect.equal Theme.LightMode
                        , \_ ->
                            Theme.fromFlags "sepia" False
                                |> Theme.forState
                                |> .preference
                                |> Expect.equal Theme.System
                        ]
                        ()
            , test "manual selections override the current system scheme" <|
                \_ ->
                    let
                        state : Theme.State
                        state =
                            Theme.fromFlags "system" True

                        lightTheme : Theme
                        lightTheme =
                            Theme.selectPreference Theme.LightMode state
                                |> Theme.forState

                        darkPalette : Theme
                        darkPalette =
                            Theme.selectPreference Theme.DarkMode state
                                |> Theme.forState
                    in
                    Expect.all
                        [ \_ -> lightTheme.mode |> Expect.equal Theme.Light
                        , \_ -> lightTheme.preference |> Expect.equal Theme.LightMode
                        , \_ -> darkPalette.mode |> Expect.equal Theme.Dark
                        , \_ -> darkPalette.preference |> Expect.equal Theme.DarkMode
                        ]
                        ()
            , fuzz2 Fuzz.bool
                preferenceFuzzer
                "an OS change follows only the System choice"
                (\systemPrefersDark preference ->
                    let
                        next : Theme.State
                        next =
                            Theme.fromFlags
                                (Theme.preferenceToString preference)
                                (not systemPrefersDark)
                                |> Theme.setSystemPrefersDark systemPrefersDark

                        theme : Theme
                        theme =
                            Theme.forState next
                    in
                    Expect.all
                        [ \_ -> theme.preference |> Expect.equal preference
                        , \_ ->
                            theme.mode
                                |> Expect.equal
                                    (expectedMode systemPrefersDark preference)
                        ]
                        ()
                )
            , fuzz manualPreferenceFuzzer
                "a manual choice ignores OS changes but remembers the latest scheme"
                (\preference ->
                    let
                        overridden : Theme.State
                        overridden =
                            Theme.fromFlags (Theme.preferenceToString preference) False
                                |> Theme.setSystemPrefersDark True

                        backToSystem : Theme.State
                        backToSystem =
                            Theme.selectPreference Theme.System overridden

                        overriddenTheme : Theme
                        overriddenTheme =
                            Theme.forState overridden

                        systemTheme : Theme
                        systemTheme =
                            Theme.forState backToSystem
                    in
                    Expect.all
                        [ \_ ->
                            overriddenTheme.mode
                                |> Expect.equal (expectedMode False preference)
                        , \_ -> overriddenTheme.preference |> Expect.equal preference
                        , \_ -> systemTheme.mode |> Expect.equal Theme.Dark
                        , \_ -> systemTheme.preference |> Expect.equal Theme.System
                        ]
                        ()
                )
            ]
        , describe "colour helpers"
            [ test "transparent has zero alpha" <|
                \_ ->
                    let
                        rgb : { red : Float, green : Float, blue : Float, alpha : Float }
                        rgb =
                            Element.toRgb Theme.transparent
                    in
                    rgb.alpha |> Expect.within (Expect.Absolute 0.001) 0
            , test "withAlpha keeps the channels and replaces the alpha" <|
                \_ ->
                    let
                        rgb : { red : Float, green : Float, blue : Float, alpha : Float }
                        rgb =
                            Element.toRgb (Theme.withAlpha 0.25 Theme.light.card)
                    in
                    Expect.all
                        [ \_ ->
                            rgbTriple (Theme.withAlpha 0.25 Theme.light.card)
                                |> Expect.equal ( 255, 255, 255 )
                        , \_ -> rgb.alpha |> Expect.within (Expect.Absolute 0.001) 0.25
                        ]
                        ()
            ]
        , describe "theme choice"
            [ test "the selected option uses the soft accent palette and aria-pressed" <|
                \_ ->
                    ThemeChoice.view Theme.light EN_US identity
                        |> Element.layout []
                        |> Query.fromHtml
                        |> Query.find
                            [ Selector.class (Color.class "bg" Theme.light.accentSoft) ]
                        |> Query.has
                            [ Selector.class (Color.class "fc" Theme.light.accentInk)
                            , Selector.attribute (Attr.attribute "aria-pressed" "true")
                            ]
            ]
        , describe "palette"
            [ test "light neutrals" <|
                \_ ->
                    expectColors
                        [ ( Theme.light.paper, ( 244, 242, 237 ) )
                        , ( Theme.light.card, ( 255, 255, 255 ) )
                        , ( Theme.light.plate, ( 251, 250, 246 ) )
                        , ( Theme.light.inset, ( 240, 238, 232 ) )
                        , ( Theme.light.divider, ( 227, 224, 216 ) )
                        , ( Theme.light.track, ( 230, 227, 220 ) )
                        , ( Theme.light.text, ( 27, 31, 29 ) )
                        , ( Theme.light.text2, ( 74, 80, 76 ) )
                        , ( Theme.light.muted, ( 98, 104, 98 ) )
                        ]
            , test "dark neutrals" <|
                \_ ->
                    expectColors
                        [ ( darkTheme.paper, ( 18, 22, 20 ) )
                        , ( darkTheme.card, ( 28, 34, 31 ) )
                        , ( darkTheme.plate, ( 248, 246, 241 ) )
                        , ( darkTheme.inset, ( 35, 42, 38 ) )
                        , ( darkTheme.divider, ( 43, 51, 46 ) )
                        , ( darkTheme.track, ( 47, 56, 51 ) )
                        , ( darkTheme.text, ( 240, 238, 232 ) )
                        , ( darkTheme.text2, ( 196, 201, 196 ) )
                        , ( darkTheme.muted, ( 166, 173, 166 ) )
                        ]
            , test "the scrim is a 28% black in both modes" <|
                \_ ->
                    Expect.all
                        [ \_ -> expectScrim Theme.light.scrim
                        , \_ -> expectScrim darkTheme.scrim
                        ]
                        ()
            , test "light identity" <|
                \_ ->
                    expectColors
                        [ ( Theme.light.accent, ( 19, 122, 114 ) )
                        , ( Theme.light.accentInk, ( 16, 106, 99 ) )
                        , ( Theme.light.accentSoft, ( 224, 244, 241 ) )
                        , ( Theme.light.onAccent, ( 255, 255, 255 ) )
                        ]
            , test "dark identity" <|
                \_ ->
                    expectColors
                        [ ( darkTheme.accent, ( 79, 209, 197 ) )
                        , ( darkTheme.accentInk, ( 111, 221, 210 ) )
                        , ( darkTheme.accentSoft, ( 23, 58, 55 ) )
                        , ( darkTheme.onAccent, ( 18, 22, 20 ) )
                        ]
            , test "light levels" <|
                \_ ->
                    expectColors
                        [ ( Theme.light.levelFar, ( 169, 222, 215 ) )
                        , ( Theme.light.levelMid, ( 108, 214, 203 ) )
                        , ( Theme.light.levelAlmost, ( 59, 194, 181 ) )
                        , ( Theme.light.levelMet, ( 30, 159, 149 ) )
                        ]
            , test "dark levels" <|
                \_ ->
                    expectColors
                        [ ( darkTheme.levelFar, ( 44, 87, 83 ) )
                        , ( darkTheme.levelMid, ( 59, 140, 132 ) )
                        , ( darkTheme.levelAlmost, ( 70, 185, 174 ) )
                        , ( darkTheme.levelMet, ( 95, 217, 205 ) )
                        ]
            , test "over fills and text" <|
                \_ ->
                    expectColors
                        [ ( Theme.light.over1, ( 242, 166, 94 ) )
                        , ( Theme.light.over2, ( 234, 142, 78 ) )
                        , ( Theme.light.over3, ( 221, 120, 69 ) )
                        , ( darkTheme.over1, ( 242, 166, 94 ) )
                        , ( darkTheme.over2, ( 234, 142, 78 ) )
                        , ( darkTheme.over3, ( 221, 120, 69 ) )
                        , ( Theme.light.overText, ( 143, 74, 18 ) )
                        , ( darkTheme.overText, ( 245, 178, 122 ) )
                        ]
            , test "macro colours are the same in both modes" <|
                \_ ->
                    expectColors
                        [ ( Theme.light.protein, ( 255, 107, 142 ) )
                        , ( Theme.light.carbs, ( 140, 216, 103 ) )
                        , ( Theme.light.fat, ( 255, 212, 71 ) )
                        , ( darkTheme.protein, ( 255, 107, 142 ) )
                        , ( darkTheme.carbs, ( 140, 216, 103 ) )
                        , ( darkTheme.fat, ( 255, 212, 71 ) )
                        ]
            , test "status colours" <|
                \_ ->
                    expectColors
                        [ ( Theme.light.dangerFg, ( 190, 40, 50 ) )
                        , ( Theme.light.dangerBg, ( 255, 235, 237 ) )
                        , ( Theme.light.dangerSolid, ( 190, 40, 52 ) )
                        , ( Theme.light.warningFg, ( 122, 79, 0 ) )
                        , ( Theme.light.warningBg, ( 255, 246, 224 ) )
                        , ( Theme.light.successFg, ( 50, 110, 60 ) )
                        , ( Theme.light.successBg, ( 227, 242, 229 ) )
                        , ( darkTheme.dangerFg, ( 255, 138, 152 ) )
                        , ( darkTheme.dangerBg, ( 60, 28, 34 ) )
                        , ( darkTheme.dangerSolid, ( 205, 55, 70 ) )
                        , ( darkTheme.warningFg, ( 245, 200, 120 ) )
                        , ( darkTheme.warningBg, ( 60, 48, 22 ) )
                        , ( darkTheme.successFg, ( 175, 245, 195 ) )
                        , ( darkTheme.successBg, ( 30, 58, 38 ) )
                        ]
            , test "the dark plate stays light" <|
                \_ ->
                    let
                        ( red, green, blue ) =
                            rgbTriple darkTheme.plate
                    in
                    Expect.all
                        [ \_ -> red |> Expect.greaterThan 200
                        , \_ -> green |> Expect.greaterThan 200
                        , \_ -> blue |> Expect.greaterThan 200
                        ]
                        ()
            ]
        ]


darkTheme : Theme
darkTheme =
    Theme.forMode Theme.Dark


expectColors : List ( Element.Color, ( Int, Int, Int ) ) -> Expect.Expectation
expectColors expected =
    expected
        |> List.map
            (\( color, channels ) ->
                \_ -> rgbTriple color |> Expect.equal channels
            )
        |> Expect.all
        |> (\check -> check ())


expectScrim : Element.Color -> Expect.Expectation
expectScrim color =
    let
        rgb : { red : Float, green : Float, blue : Float, alpha : Float }
        rgb =
            Element.toRgb color
    in
    Expect.all
        [ \_ -> rgbTriple color |> Expect.equal ( 0, 0, 0 )
        , \_ -> Expect.within (Expect.Absolute 0.001) 0.28 rgb.alpha
        ]
        ()


rgbTriple : Element.Color -> ( Int, Int, Int )
rgbTriple color =
    let
        rgb : { red : Float, green : Float, blue : Float, alpha : Float }
        rgb =
            Element.toRgb color
    in
    ( round (rgb.red * 255), round (rgb.green * 255), round (rgb.blue * 255) )


expectedMode : Bool -> Theme.Preference -> Theme.Mode
expectedMode systemPrefersDark preference =
    case preference of
        Theme.System ->
            if systemPrefersDark then
                Theme.Dark

            else
                Theme.Light

        Theme.LightMode ->
            Theme.Light

        Theme.DarkMode ->
            Theme.Dark


preferenceFuzzer : Fuzzer Theme.Preference
preferenceFuzzer =
    Fuzz.oneOfValues [ Theme.System, Theme.LightMode, Theme.DarkMode ]


manualPreferenceFuzzer : Fuzzer Theme.Preference
manualPreferenceFuzzer =
    Fuzz.oneOfValues [ Theme.LightMode, Theme.DarkMode ]


decodeThemeClick : List String -> Maybe ()
decodeThemeClick ids =
    Decode.decodeValue
        (ThemeChoice.clickAwayDecoder ())
        (Encode.object [ ( "target", targetNode ids ) ])
        |> Result.toMaybe


decodeThemeFocusOut : List String -> Maybe ()
decodeThemeFocusOut ids =
    Decode.decodeValue
        (ThemeChoice.focusOutDecoder ())
        (Encode.object [ ( "relatedTarget", targetNode ids ) ])
        |> Result.toMaybe


targetNode : List String -> Encode.Value
targetNode ids =
    case ids of
        [] ->
            Encode.null

        id :: ancestors ->
            Encode.object
                [ ( "id", Encode.string id )
                , ( "parentElement", targetNode ancestors )
                ]

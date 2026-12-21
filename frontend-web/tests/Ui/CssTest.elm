module Ui.CssTest exposing (tests)

{-| The emitted CSS variable names mirror the `Theme` fields, and retired
variables are gone rather than aliased.
-}

import Expect
import Test exposing (Test, describe, test)
import Ui.Css as Css
import Ui.Theme as Theme exposing (Theme)


tests : Test
tests =
    describe "Ui.Css.themeCssVariables"
        [ test "light emits the renamed tokens" <|
            \_ ->
                let
                    css : String
                    css =
                        Css.themeCssVariables Theme.light
                in
                Expect.all
                    [ \_ -> css |> contains "--ui-paper: rgba(244, 242, 237, 1)"
                    , \_ -> css |> contains "--ui-plate: rgba(251, 250, 246, 1)"
                    , \_ -> css |> contains "--ui-accent: rgba(19, 122, 114, 1)"
                    , \_ -> css |> contains "--ui-macro-carbs: rgba(140, 216, 103, 1)"
                    ]
                    ()
        , test "retired tokens are not emitted" <|
            \_ ->
                let
                    css : String
                    css =
                        Css.themeCssVariables Theme.light
                in
                Expect.all
                    [ \_ -> css |> containsNot "--ui-brand-blue"
                    , \_ -> css |> containsNot "--ui-card-shadow"
                    , \_ -> css |> containsNot "--ui-chip-selected"
                    ]
                    ()
        , test "dark emits its own Paper" <|
            \_ ->
                Css.themeCssVariables darkTheme
                    |> contains "--ui-paper: rgba(18, 22, 20, 1)"
        , test "dark puts the plate on the dark inset stage" <|
            \_ ->
                let
                    css : String
                    css =
                        Css.themeCssVariables darkTheme
                in
                Expect.all
                    [ \_ -> css |> contains "--ui-plate: rgba(35, 42, 38, 1)"
                    , \_ -> css |> contains "--ui-inset: rgba(35, 42, 38, 1)"
                    ]
                    ()
        ]


darkTheme : Theme
darkTheme =
    Theme.forMode Theme.Dark


contains : String -> String -> Expect.Expectation
contains needle haystack =
    String.contains needle haystack |> Expect.equal True


containsNot : String -> String -> Expect.Expectation
containsNot needle haystack =
    String.contains needle haystack |> Expect.equal False

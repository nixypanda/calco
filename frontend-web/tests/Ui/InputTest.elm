module Ui.InputTest exposing (tests)

{-| Selected-state contract for the toggle-like option row: the soft accent
fill with accentInk text, and the pressed state exposed to assistive
technology.
-}

import Element
import Html.Attributes as Attr
import Support.Color as Color
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Ui.Input as Input
import Ui.Theme as Theme


tests : Test
tests =
    describe "Ui.Input.optionRowWithState"
        [ test "the selected row uses the soft accent palette and exposes its state" <|
            \_ ->
                optionRow True
                    |> Query.has
                        [ Selector.class (Color.class "bg" Theme.light.accentSoft)
                        , Selector.class (Color.class "fc" Theme.light.accentInk)
                        , Selector.attribute (Attr.attribute "aria-pressed" "true")
                        ]
        , test "an unselected row stays on the card surface" <|
            \_ ->
                optionRow False
                    |> Query.has
                        [ Selector.class (Color.class "bg" Theme.light.card)
                        , Selector.class (Color.class "fc" Theme.light.text)
                        , Selector.attribute (Attr.attribute "aria-pressed" "false")
                        ]
        ]


optionRow : Bool -> Query.Single ()
optionRow selected =
    Input.optionRowWithState Theme.light
        { label = "Choice"
        , trailing = Nothing
        , selected = selected
        , onPress = ()
        , disabled = False
        }
        |> Element.layout []
        |> Query.fromHtml

module Ui.TypographyTest exposing (tests)

{-| The numeral roles carry the rounded tabular class, and the title roles keep
their heading semantics. Uppercasing the eyebrow is CSS, so the test asserts the
original text plus `ui-eyebrow`.
-}

import Element exposing (Element)
import Expect
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Ui.Theme as Theme
import Ui.Typography as Typography


tests : Test
tests =
    describe "Ui.Typography"
        [ test "numeral applies the rounded tabular class at a size" <|
            \_ ->
                Element.el (Typography.numeral 20) (Element.text "1,234")
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.has [ Selector.text "1,234", Selector.class "ui-numeral" ]
        , test "heroNumeral emits the numeral class and text" <|
            \_ ->
                Typography.heroNumeral Theme.light "1,234"
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.has [ Selector.text "1,234", Selector.class "ui-numeral" ]
        , test "secondaryNumeral emits the numeral class and text" <|
            \_ ->
                Typography.secondaryNumeral Theme.light "108"
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.has [ Selector.text "108", Selector.class "ui-numeral" ]
        , test "eyebrow keeps its text and carries the eyebrow class" <|
            \_ ->
                Typography.eyebrow Theme.light "Monday, December 21"
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.has
                        [ Selector.text "Monday, December 21", Selector.class "ui-eyebrow" ]
        , test "pageTitle renders an h1" <|
            \_ ->
                Typography.pageTitle Theme.light "Today"
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.has [ Selector.tag "h1", Selector.text "Today" ]
        , test "sectionTitle renders an h2" <|
            \_ ->
                Typography.sectionTitle Theme.light "Summary"
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.has [ Selector.tag "h2", Selector.text "Summary" ]
        , test "the ramp uses the design-spec §4 sizes" <|
            \_ ->
                Expect.all
                    [ \_ -> expectFontSize 34 (Typography.pageTitle Theme.light "Title")
                    , \_ -> expectFontSize 22 (Typography.sectionTitle Theme.light "Section")
                    , \_ -> expectFontSize 20 (Typography.subsectionTitle Theme.light "Subsection")
                    , \_ -> expectFontSize 16 (Element.el [ Typography.body ] (Element.text "Body"))
                    , \_ ->
                        expectFontSize 13
                            (Element.el [ Typography.caption ] (Element.text "Caption"))
                    , \_ ->
                        expectFontSize 15
                            (Element.el Typography.buttonLabel (Element.text "Button"))
                    , \_ -> expectFontSize 52 (Typography.heroNumeral Theme.light "1,234")
                    , \_ -> expectFontSize 28 (Typography.secondaryNumeral Theme.light "108")
                    ]
                    ()
        ]


expectFontSize : Int -> Element msg -> Expect.Expectation
expectFontSize size element =
    element
        |> Element.layout []
        |> Query.fromHtml
        |> Query.has [ Selector.class ("font-size-" ++ String.fromInt size) ]

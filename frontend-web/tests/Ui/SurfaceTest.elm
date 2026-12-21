module Ui.SurfaceTest exposing (tests)

{-| DOM seams for the flat card, the plain section header and the Plate. The
desktop hero inset stays a manual screenshot check.
-}

import Element
import Expect
import Html.Attributes as Attr
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Ui.DesignTokens as DesignTokens
import Ui.Surface as Surface
import Ui.Theme as Theme


tests : Test
tests =
    describe "Ui.Surface"
        [ test "a card is a flat surface with content" <|
            \_ ->
                Surface.card Theme.light [ Element.text "x" ]
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.has
                        [ Selector.attribute (Attr.attribute "data-testid" "surface")
                        , Selector.text "x"
                        ]
        , test "a card carries no shadow class" <|
            \_ ->
                Surface.card Theme.light [ Element.text "x" ]
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.hasNot [ Selector.class "ui-card-shadow" ]
        , test "a section header still renders its title" <|
            \_ ->
                Surface.section Theme.light
                    { header = Just (Element.text "Title")
                    , body = [ Element.text "body" ]
                    , footer = Nothing
                    }
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.has
                        [ Selector.text "Title"
                        , Selector.text "body"
                        ]
        , test "a section header is plain, with no tinted band" <|
            \_ ->
                Surface.section Theme.light
                    { header = Just (Element.text "Title")
                    , body = [ Element.text "body" ]
                    , footer = Nothing
                    }
                    |> Element.layout []
                    |> Query.fromHtml
                    |> Query.hasNot
                        [ Selector.attribute (Attr.attribute "data-testid" "surface-header") ]
        , test "a plate shows its content in one centred child" <|
            \_ ->
                let
                    root : Query.Single Never
                    root =
                        Surface.plate 120 (Element.text "x")
                            |> Element.layout []
                            |> Query.fromHtml
                in
                Expect.all
                    [ \_ ->
                        root
                            |> Query.has
                                [ Selector.attribute (Attr.attribute "data-testid" "plate")
                                , Selector.text "x"
                                ]
                    , \_ ->
                        root
                            |> Query.find
                                [ Selector.attribute (Attr.attribute "data-testid" "plate") ]
                            |> Query.has
                                [ Selector.style "background-color" "var(--ui-plate)"
                                , Selector.style "box-shadow"
                                    "inset 0 0 0 0.5px rgba(0, 0, 0, 0.08)"
                                ]
                    , \_ ->
                        root
                            |> Query.find
                                [ Selector.attribute (Attr.attribute "data-testid" "plate") ]
                            |> Query.children []
                            |> Query.count (Expect.equal 1)
                    ]
                    ()
        , test "the radius tokens match the geometry spec" <|
            \_ ->
                Expect.all
                    [ \_ -> DesignTokens.radiusCard |> Expect.equal 16
                    , \_ -> DesignTokens.plateRadiusLarge |> Expect.equal 28
                    , \_ -> DesignTokens.plateRadiusSmall |> Expect.equal 20
                    ]
                    ()
        , test "a plate picks its radius class at the 120px seam" <|
            \_ ->
                Expect.all
                    [ \_ -> plateHas 120 "ui-plate-large"
                    , \_ -> plateHas 136 "ui-plate-large"
                    , \_ -> plateHas 88 "ui-plate-small"
                    , \_ -> plateHas 119 "ui-plate-small"
                    ]
                    ()
        ]


plateHas : Int -> String -> Expect.Expectation
plateHas size className =
    Surface.plate size Element.none
        |> Element.layout []
        |> Query.fromHtml
        |> Query.has [ Selector.class className ]

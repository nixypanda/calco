module Ui.ButtonTest exposing (tests)

import Element
import Expect
import Html.Attributes as Attr
import Support.Color as Color
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Ui.Button as Button
import Ui.Icon as Icon
import Ui.Theme as Theme


tests : Test
tests =
    describe "Ui.Button"
        [ describe "iconButton"
            [ test "a disabled icon button is static, not an unnamed tab target" <|
                \_ ->
                    let
                        html : Query.Single ()
                        html =
                            Button.iconButton
                                desktop
                                Theme.light
                                { icon = Icon.ChevronRight
                                , title = ""
                                , onPress = Nothing
                                , tone = Button.Primary
                                }
                                |> Element.layout []
                                |> Query.fromHtml
                    in
                    Expect.all
                        [ \_ ->
                            html
                                |> Query.hasNot
                                    [ Selector.attribute (Attr.attribute "role" "button") ]
                        , \_ ->
                            html
                                |> Query.hasNot
                                    [ Selector.attribute (Attr.attribute "tabIndex" "0") ]
                        , \_ ->
                            html
                                |> Query.find [ Selector.tag "svg" ]
                                |> Query.has
                                    [ Selector.attribute (Attr.attribute "aria-hidden" "true") ]
                        ]
                        ()
            , test "an active icon button keeps its accessible name and tab stop" <|
                \_ ->
                    Button.iconButton
                        desktop
                        Theme.light
                        { icon = Icon.ChevronRight
                        , title = "Next Day"
                        , onPress = Just ()
                        , tone = Button.Primary
                        }
                        |> Element.layout []
                        |> Query.fromHtml
                        |> Query.find
                            [ Selector.attribute (Attr.attribute "role" "button")
                            , Selector.attribute (Attr.attribute "aria-label" "Next Day")
                            ]
                        |> Query.has
                            [ Selector.attribute (Attr.attribute "title" "Next Day")
                            , Selector.attribute (Attr.attribute "tabIndex" "0")
                            ]
            ]
        , describe "textButton tones"
            [ test "primary is accent fill with onAccent text at 44px and 15/600" <|
                \_ ->
                    textButtonHtml Button.Primary
                        |> Query.has
                            [ Selector.class (Color.class "bg" Theme.light.accent)
                            , Selector.class (Color.class "fc" Theme.light.onAccent)
                            , Selector.class "height-px-44px"
                            , Selector.class "font-size-15"
                            , Selector.class "w6"
                            ]
            , test "soft is the accentSoft fill with accentInk text" <|
                \_ ->
                    textButtonHtml Button.Soft
                        |> Query.has
                            [ Selector.class (Color.class "bg" Theme.light.accentSoft)
                            , Selector.class (Color.class "fc" Theme.light.accentInk)
                            ]
            , test "ghost has no fill, accentInk text, and a divider ring" <|
                \_ ->
                    textButtonHtml Button.Ghost
                        |> Query.has
                            [ Selector.class (Color.class "bg" Theme.transparent)
                            , Selector.class (Color.class "fc" Theme.light.accentInk)
                            , Selector.class "b-1"
                            , Selector.class (Color.class "bc" Theme.light.divider)
                            ]
            , test "destructive is dangerSolid fill with onDanger text" <|
                \_ ->
                    textButtonHtml Button.Destructive
                        |> Query.has
                            [ Selector.class (Color.class "bg" Theme.light.dangerSolid)
                            , Selector.class (Color.class "fc" Theme.light.onDanger)
                            ]
            , test "destructive ghost is card fill with dangerFg text and ring" <|
                \_ ->
                    textButtonHtml Button.DestructiveGhost
                        |> Query.has
                            [ Selector.class (Color.class "bg" Theme.light.card)
                            , Selector.class (Color.class "fc" Theme.light.dangerFg)
                            , Selector.class "b-1"
                            , Selector.class (Color.class "bc" Theme.light.dangerFg)
                            ]
            , test "a full-width ghost centers its label" <|
                \_ ->
                    textButtonHtmlWith Button.Ghost Button.FullWidth Nothing Nothing
                        |> Query.has [ Selector.class "tc" ]
            , test "a content-width ghost keeps its label at the start" <|
                \_ ->
                    textButtonHtmlWith Button.Ghost Button.ContentWidth Nothing Nothing
                        |> Query.hasNot [ Selector.class "tc" ]
            ]
        , describe "textButton states"
            [ test "a disabled button fades to 55% and is not a tab stop" <|
                \_ ->
                    let
                        html : Query.Single ()
                        html =
                            textButtonHtmlWith
                                Button.Primary
                                Button.ContentWidth
                                (Just Button.Disabled)
                                Nothing
                    in
                    Expect.all
                        [ \_ -> html |> Query.has [ Selector.class "transparency-115" ]
                        , \_ ->
                            html
                                |> Query.hasNot
                                    [ Selector.attribute (Attr.attribute "tabIndex" "0") ]
                        ]
                        ()
            , test "a submitting button shows a spinner, its verb, and no press handler" <|
                \_ ->
                    let
                        html : Query.Single ()
                        html =
                            textButtonHtmlWith
                                Button.Primary
                                Button.ContentWidth
                                (Just Button.Submitting)
                                (Just "Saving")
                    in
                    Expect.all
                        [ \_ -> html |> Query.has [ Selector.text "Saving" ]
                        , \_ -> html |> Query.has [ Selector.class "ui-spinner" ]
                        , \_ ->
                            html
                                |> Query.find [ Selector.class "ui-spinner" ]
                                |> Query.has
                                    [ Selector.attribute (Attr.attribute "aria-hidden" "true") ]
                        , \_ ->
                            html
                                |> Query.hasNot
                                    [ Selector.attribute (Attr.attribute "role" "button") ]
                        ]
                        ()
            ]
        ]


desktop : Element.Device
desktop =
    { class = Element.Desktop, orientation = Element.Landscape }


textButtonHtml : Button.ButtonTone -> Query.Single ()
textButtonHtml tone =
    textButtonHtmlWith tone Button.ContentWidth Nothing Nothing


textButtonHtmlWith :
    Button.ButtonTone
    -> Button.ButtonWidth
    -> Maybe Button.SubmitState
    -> Maybe String
    -> Query.Single ()
textButtonHtmlWith tone width submitState submittingLabel =
    Button.textButton
        desktop
        Theme.light
        { tone = tone
        , width = width
        , label = "Action"
        , onPress = ()
        , submitState = submitState
        , submittingLabel = submittingLabel
        , trailing = Nothing
        }
        |> Element.layout []
        |> Query.fromHtml

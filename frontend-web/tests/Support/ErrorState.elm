module Support.ErrorState exposing (expectEmptyRing, expectErrorRing, viewEnv)

{-| Shared assertions for the Ringo-bearing feedback states: one Ringo with the
expected pose, the surrounding copy, and an action that emits the page's
message.
-}

import Element exposing (Element)
import Expect
import Html.Attributes as Attr
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector exposing (Selector)
import Translations.Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme


viewEnv : Env
viewEnv =
    { theme = Theme.light
    , device = { class = Element.Desktop, orientation = Element.Landscape }
    , viewport = RegularViewport
    , language = EN_US
    }


{-| A page error: exactly one Ringo in the expected pose, its title, the Retry
label, and Retry emitting the page's retry message.
-}
expectErrorRing :
    { pose : String, title : String, retry : msg }
    -> Element msg
    -> Expect.Expectation
expectErrorRing expected element =
    let
        html : Query.Single msg
        html =
            Element.layout [] element |> Query.fromHtml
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
                        (Attr.attribute "data-ringo-pose" expected.pose)
                    ]
        , \_ -> html |> Query.has [ Selector.text expected.title ]
        , \_ ->
            html
                |> Query.find
                    [ Selector.attribute (Attr.attribute "role" "button")
                    , Selector.containing [ Selector.text "Retry" ]
                    ]
                |> Event.simulate Event.click
                |> Event.expect expected.retry
        ]
        ()


{-| A page empty state: the preserved `empty-state` testId and exactly one
Ringo `empty` at 80.
-}
expectEmptyRing : Element msg -> Expect.Expectation
expectEmptyRing element =
    let
        html : Query.Single msg
        html =
            Element.layout [] element |> Query.fromHtml
    in
    Expect.all
        [ \_ ->
            html
                |> Query.has
                    [ Selector.attribute (Attr.attribute "data-testid" "empty-state") ]
        , \_ ->
            html
                |> Query.findAll [ ringoSelector ]
                |> Query.count (Expect.equal 1)
        , \_ ->
            html
                |> Query.find [ ringoSelector ]
                |> Query.has
                    [ Selector.attribute (Attr.attribute "data-ringo-pose" "empty")
                    , Selector.attribute (Attr.attribute "width" "80")
                    , Selector.attribute (Attr.attribute "height" "80")
                    ]
        ]
        ()


ringoSelector : Selector
ringoSelector =
    Selector.attribute (Attr.attribute "data-testid" "ringo")

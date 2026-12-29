module Ui.FeedbackTest exposing (tests)

{-| Structural checks for the Ringo-bearing feedback states and for the
feedback surfaces that must stay Ringo-free. elm-test is DOM-less, so sizes and
poses are asserted through the SVG attributes.
-}

import Element
import Expect
import Html.Attributes as Attr
import I18n
import Test exposing (Test, describe, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector exposing (Selector)
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language(..))
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Ringo as Ringo
import Ui.Theme as Theme


type TestMsg
    = RetryClicked
    | ActionClicked


tests : Test
tests =
    describe "Ui.Feedback"
        [ describe "errorRetry"
            [ test "shows one unreachable Ringo, the title, the message and Retry" <|
                \_ ->
                    let
                        html : Query.Single TestMsg
                        html =
                            errorRetryView
                    in
                    Expect.all
                        [ \_ -> ringoCount 1 html
                        , \_ -> ringoHasPose "unreachable" 120 html
                        , \_ -> html |> Query.has [ Selector.text "Can't reach your server" ]
                        , \_ -> html |> Query.has [ Selector.text "Could not reach the server." ]
                        , \_ -> html |> Query.has [ Selector.text "Retry" ]
                        , \_ -> html |> Query.has [ errorBannerId ]
                        ]
                        ()
            , test "Retry emits its message" <|
                \_ ->
                    errorRetryView
                        |> Query.find
                            [ Selector.attribute (Attr.attribute "role" "button")
                            , Selector.containing [ Selector.text "Retry" ]
                            ]
                        |> Event.simulate Event.click
                        |> Event.expect RetryClicked
            , test "the Ringo itself takes no focus and has no role" <|
                \_ ->
                    let
                        ringo : Query.Single TestMsg
                        ringo =
                            errorRetryView |> Query.find [ ringoSelector ]
                    in
                    Expect.all
                        [ \_ ->
                            ringo
                                |> Query.has
                                    [ Selector.attribute (Attr.attribute "aria-hidden" "true") ]
                        , \_ ->
                            ringo
                                |> Query.hasNot
                                    [ Selector.attribute
                                        (Attr.attribute "tabindex" "0")
                                    ]
                        , \_ -> ringo |> Query.hasNot [ Selector.tag "button" ]
                        ]
                        ()
            ]
        , describe "emptyState"
            [ test "shows one empty Ringo above the text" <|
                \_ ->
                    let
                        html : Query.Single Never
                        html =
                            Feedback.emptyState Theme.light "No meals"
                                |> Element.layout []
                                |> Query.fromHtml
                    in
                    Expect.all
                        [ \_ -> html |> Query.has [ emptyStateId ]
                        , \_ -> ringoCount 1 html
                        , \_ -> ringoHasPose "empty" 80 html
                        , \_ -> centeredRingo html
                        , \_ -> html |> Query.has [ Selector.text "No meals" ]
                        ]
                        ()
            ]
        , describe "emptyStateWithIcon"
            [ test "Ringo replaces the icon: one svg, empty pose at 80, same text" <|
                \_ ->
                    let
                        html : Query.Single Never
                        html =
                            Feedback.emptyStateWithIcon Theme.light
                                { icon = Icon.SearchX, message = "No foods found" }
                                |> Element.layout []
                                |> Query.fromHtml
                    in
                    Expect.all
                        [ \_ -> html |> Query.has [ emptyStateId ]
                        , \_ ->
                            html
                                |> Query.findAll [ Selector.tag "svg" ]
                                |> Query.count (Expect.equal 1)
                        , \_ -> ringoHasPose "empty" 80 html
                        , \_ -> centeredRingo html
                        , \_ -> html |> Query.has [ Selector.text "No foods found" ]
                        ]
                        ()
            ]
        , describe "statePanel"
            [ test "shows one not-found Ringo at 120, title, body and action" <|
                \_ ->
                    let
                        html : Query.Single TestMsg
                        html =
                            Feedback.statePanel Theme.light
                                EN_US
                                { pose = Ringo.NotFound
                                , title = I18n.t EN_US TidRingoTitleNotFound
                                , body = I18n.t EN_US TidRingoBodyNotFound
                                , action =
                                    Just
                                        { label = TidNotFoundBackToDiary
                                        , onPress = ActionClicked
                                        }
                                }
                                |> Element.layout []
                                |> Query.fromHtml
                    in
                    Expect.all
                        [ \_ -> html |> Query.has [ statePanelId ]
                        , \_ -> ringoCount 1 html
                        , \_ -> ringoHasPose "not-found" 120 html
                        , \_ -> centeredRingo html
                        , \_ -> centeredAction html
                        , \_ ->
                            html
                                |> Query.find
                                    [ Selector.attribute
                                        (Attr.attribute "role" "button")
                                    ]
                                |> Query.has [ Selector.class "height-px-44px" ]
                        , \_ -> html |> Query.has [ Selector.text "Page not found" ]
                        , \_ -> html |> Query.has [ Selector.text "This page doesn't exist." ]
                        , \_ -> html |> Query.has [ Selector.text "Back to diary" ]
                        , \_ -> html |> noRoleStatus
                        ]
                        ()
            , test "the action emits its message" <|
                \_ ->
                    statePanelView
                        (Just { label = TidNotFoundBackToDiary, onPress = ActionClicked })
                        |> Query.find
                            [ Selector.attribute (Attr.attribute "role" "button") ]
                        |> Event.simulate Event.click
                        |> Event.expect ActionClicked
            , test "no action renders no button" <|
                \_ ->
                    statePanelView Nothing
                        |> Query.findAll [ Selector.attribute (Attr.attribute "role" "button") ]
                        |> Query.count (Expect.equal 0)
            ]
        , describe "Ringo exclusions"
            [ test "banners, inline loading and overlays have no Ringo" <|
                \_ ->
                    [ ( "errorBanner"
                      , Feedback.errorBanner Theme.light "Error"
                      )
                    , ( "infoBanner", Feedback.infoBanner Theme.light "Info" )
                    , ( "warningBanner", Feedback.warningBanner Theme.light "Warning" )
                    , ( "maybeErrorBanner"
                      , Feedback.maybeErrorBanner Theme.light (Just "Error")
                      )
                    , ( "loading", Feedback.loading Theme.light "Loading" )
                    , ( "modalOverlay"
                      , Feedback.modalOverlay Theme.light
                            { title = "Title"
                            , body = [ Element.text "body" ]
                            , actions = Element.none
                            , onBackgroundPress = Nothing
                            }
                      )
                    , ( "blockingOverlay"
                      , Feedback.blockingOverlay Theme.light
                            { title = "Title", body = [ Element.text "body" ] }
                      )
                    ]
                        |> List.map
                            (\( label, element ) ->
                                element
                                    |> Element.layout []
                                    |> Query.fromHtml
                                    |> Query.findAll [ ringoSelector ]
                                    |> Query.count (Expect.equal 0)
                                    |> Expect.onFail label
                            )
                        |> expectAll
            ]
        ]


errorRetryView : Query.Single TestMsg
errorRetryView =
    Feedback.errorRetry Theme.light
        EN_US
        { class = Element.Desktop, orientation = Element.Landscape }
        { message = "Could not reach the server."
        , pose = Ringo.Unreachable
        , title = "Can't reach your server"
        , onRetry = RetryClicked
        }
        |> Element.layout []
        |> Query.fromHtml


statePanelView : Maybe { label : TranslationId, onPress : TestMsg } -> Query.Single TestMsg
statePanelView action =
    Feedback.statePanel Theme.light
        EN_US
        { pose = Ringo.NotFound
        , title = I18n.t EN_US TidRingoTitleNotFound
        , body = I18n.t EN_US TidRingoBodyNotFound
        , action = action
        }
        |> Element.layout []
        |> Query.fromHtml


ringoSelector : Selector
ringoSelector =
    Selector.attribute (Attr.attribute "data-testid" "ringo")


errorBannerId : Selector
errorBannerId =
    Selector.attribute (Attr.attribute "data-testid" "error-banner")


emptyStateId : Selector
emptyStateId =
    Selector.attribute (Attr.attribute "data-testid" "empty-state")


statePanelId : Selector
statePanelId =
    Selector.attribute (Attr.attribute "data-testid" "state-panel")


ringoCount : Int -> Query.Single msg -> Expect.Expectation
ringoCount expected html =
    html
        |> Query.findAll [ ringoSelector ]
        |> Query.count (Expect.equal expected)


ringoHasPose : String -> Int -> Query.Single msg -> Expect.Expectation
ringoHasPose pose size html =
    html
        |> Query.find [ ringoSelector ]
        |> Query.has
            [ Selector.attribute (Attr.attribute "data-ringo-pose" pose)
            , Selector.attribute (Attr.attribute "width" (String.fromInt size))
            , Selector.attribute (Attr.attribute "height" (String.fromInt size))
            ]


{-| elm-ui centres a child with the `cx` alignment class; a raw flex child
would render at the left edge instead.
-}
centeredRingo : Query.Single msg -> Expect.Expectation
centeredRingo html =
    html
        |> Query.find [ Selector.class "ui-state-ringo" ]
        |> Query.has [ Selector.class "cx", ringoSelector ]


centeredAction : Query.Single msg -> Expect.Expectation
centeredAction html =
    html
        |> Query.find [ Selector.class "ui-state-action" ]
        |> Query.has
            [ Selector.class "cx"
            , Selector.attribute (Attr.attribute "role" "button")
            ]


noRoleStatus : Query.Single msg -> Expect.Expectation
noRoleStatus html =
    html
        |> Query.findAll [ Selector.attribute (Attr.attribute "role" "status") ]
        |> Query.count (Expect.equal 0)


expectAll : List Expect.Expectation -> Expect.Expectation
expectAll expectations =
    Expect.all (List.map (\expectation _ -> expectation) expectations) ()

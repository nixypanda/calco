module Page.NotFoundTest exposing (tests)

{-| The signed-in 404 pane: its state panel and the one action it carries.
-}

import Data.Auth as Auth
import Data.Route exposing (Route(..))
import Element
import Expect
import Html.Attributes as Attr
import Lib.Date exposing (LocalDate)
import Page
import Support.Fixtures as Fixtures
import Test exposing (Test, describe, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector exposing (Selector)
import Translations.Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme


tests : Test
tests =
    describe "Page.NotFound"
        [ test "renders the not-found state panel" <|
            \_ ->
                let
                    html : Query.Single Page.Msg
                    html =
                        pageViewFor (Just Fixtures.today)
                in
                Expect.all
                    [ \_ -> html |> Query.has [ attr "data-testid" "state-panel" ]
                    , \_ ->
                        html
                            |> Query.findAll [ attr "data-testid" "ringo" ]
                            |> Query.count (Expect.equal 1)
                    , \_ ->
                        html
                            |> Query.find [ attr "data-testid" "ringo" ]
                            |> Query.has [ attr "data-ringo-pose" "not-found" ]
                    , \_ -> html |> Query.has [ Selector.text "Page not found" ]
                    , \_ -> html |> Query.has [ Selector.text "This page doesn't exist." ]
                    , \_ -> html |> Query.has [ Selector.text "Back to diary" ]
                    ]
                    ()
        , test "Back to Diary navigates to today's diary" <|
            \_ ->
                expectBackAction (Just Fixtures.today)
                    (DiaryDay (Just Fixtures.today) Nothing)
        , test "Back to Diary without a local date navigates to the generic diary" <|
            \_ ->
                expectBackAction Nothing (DiaryDay Nothing Nothing)
        ]


{-| Click the rendered action and run its message through the page.
-}
expectBackAction : Maybe LocalDate -> Route -> Expect.Expectation
expectBackAction today expectedRoute =
    case
        pageViewFor today
            |> Query.find [ Selector.attribute (Attr.attribute "role" "button") ]
            |> Event.simulate Event.click
            |> Event.toResult
    of
        Err reason ->
            Expect.fail reason

        Ok msg ->
            Page.update (contextFor today) msg (modelFor today)
                |> Maybe.map (\( _, _, outMsg ) -> outMsg)
                |> Expect.equal (Just (Page.Navigate expectedRoute))


contextFor : Maybe LocalDate -> Page.InitCtx
contextFor today =
    { route = NotFound, today = today, sessionExpired = False }


modelFor : Maybe LocalDate -> Page.Model
modelFor today =
    Page.init (contextFor today) |> Fixtures.tupleFirst


pageViewFor : Maybe LocalDate -> Query.Single Page.Msg
pageViewFor today =
    Page.view env Auth.Loading NotFound (modelFor today)
        |> Element.layout []
        |> Query.fromHtml


attr : String -> String -> Selector
attr name value =
    Selector.attribute (Attr.attribute name value)


env : Env
env =
    { theme = Theme.light
    , device = { class = Element.Desktop, orientation = Element.Landscape }
    , viewport = RegularViewport
    , language = EN_US
    }

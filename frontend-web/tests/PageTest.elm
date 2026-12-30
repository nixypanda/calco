module PageTest exposing (tests)

{-| Every page has exactly one h1: on a phone the top bar names the page, on a
wider screen the page does.
-}

import Chrome
import Core.BlankPage as BlankPage
import Core.PageView as PageView exposing (PageView)
import Core.PaneRole as PaneRole
import Data.Account exposing (Account)
import Data.Route as Route exposing (Route(..))
import Element exposing (DeviceClass(..))
import Expect
import Page
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Translations.Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme


tests : Test
tests =
    describe "page headings"
        ([ ( "phone", Phone ), ( "tablet", Tablet ), ( "desktop", Desktop ) ]
            |> List.concatMap
                (\( name, class ) ->
                    List.map (hasOneHeading name class) [ Library, Settings ]
                )
        )


hasOneHeading : String -> DeviceClass -> Route -> Test
hasOneHeading device class route =
    test (device ++ " " ++ Route.routeToPath route) <|
        \_ ->
            Chrome.viewFrame (envFor class)
                Chrome.init
                (Just user)
                route
                False
                False
                Nothing
                (Page.view (envFor class)
                    { isAdmin = False }
                    [ { id = 1
                      , path = Route.routeToPath route
                      , title = ""
                      , dirty = False
                      , role = PaneRole.Main
                      , page = blankPage route
                      }
                    ]
                    Page.init
                    |> Element.map (always ())
                )
                (always ())
                |> Element.layout []
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "h1" ]
                |> Query.count (Expect.equal 1)


blankPage : Route -> PageView
blankPage route =
    case route of
        Library ->
            PageView.Blank BlankPage.Library

        Settings ->
            PageView.Blank BlankPage.Settings

        _ ->
            PageView.Blank BlankPage.NotFound


user : Account
user =
    { username = "user", isAdmin = False }


envFor : DeviceClass -> Env
envFor class =
    { theme = Theme.light
    , device = { class = class, orientation = Element.Portrait }
    , viewport = RegularViewport
    , language = EN_US
    }

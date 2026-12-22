module Page.Users.EditUserTest exposing (tests)

import Api.Client as Client
import Data.Auth as Auth
import Data.User exposing (User)
import Element
import Expect
import I18n
import Page.Users.EditUser as EditUser
import Support.Story as Story
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector exposing (Selector)
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language(..))
import Ui.Env exposing (Env, Viewport(..))
import Ui.Theme as Theme


tests : Test
tests =
    describe "Page.Users.EditUser"
        [ test "a user resets a password" <|
            \_ ->
                loaded
                    |> step (EditUser.PasswordChanged "new-password")
                    |> step EditUser.ResetSubmitted
                    |> step (EditUser.ResetCompleted (Err Client.NetworkError))
                    |> step EditUser.ResetSubmitted
                    |> step (EditUser.ResetCompleted (Ok ()))
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal EditUser.UpdateSucceeded
                        )
        , test "a user disables an account" <|
            \_ ->
                loaded
                    |> step EditUser.DisableClicked
                    |> step EditUser.DisableConfirmClicked
                    |> step (EditUser.DisableCompleted (Err Client.NetworkError))
                    |> step EditUser.DisableClicked
                    |> step EditUser.DisableConfirmClicked
                    |> step (EditUser.DisableCompleted (Ok ()))
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal EditUser.UpdateSucceeded
                        )
        , test "only normal users can be disabled" <|
            \_ ->
                Expect.all
                    [ \_ -> viewOf alice |> Query.has [ disableLabel ]
                    , \_ -> viewOf { alice | role = Auth.Admin } |> Query.hasNot [ disableLabel ]
                    ]
                    ()
        ]


env : Env
env =
    { theme = Theme.forMode Theme.Light
    , device = { class = Element.Phone, orientation = Element.Portrait }
    , viewport = RegularViewport
    , language = EN_US
    }


viewOf : User -> Query.Single EditUser.Msg
viewOf user =
    EditUser.init "u1"
        |> Tuple.first
        |> EditUser.update (EditUser.UserLoaded (Ok user))
        |> (\( model, _, _ ) -> EditUser.view env model)
        |> Element.layout []
        |> Query.fromHtml


disableLabel : Selector
disableLabel =
    Selector.text (I18n.t EN_US TidUsersDisableUser)



-- STORY PIPELINE


type alias Journey =
    Story.Journey EditUser.Model EditUser.OutMsg


step : EditUser.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd EditUser.update)


finish :
    (( EditUser.Model, EditUser.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


loaded : Journey
loaded =
    Story.start ( EditUser.init "u1" |> Tuple.first, EditUser.init "u1" |> Tuple.second )
        |> step (EditUser.UserLoaded (Ok alice))


alice : User
alice =
    { id = "u1"
    , username = "alice"
    , displayName = "Alice"
    , role = Auth.User
    , status = "active"
    , createdAt = "2026-01-01T00:00:00Z"
    }

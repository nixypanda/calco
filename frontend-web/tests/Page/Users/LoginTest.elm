module Page.Users.LoginTest exposing (tests)

import Component.Users.CredentialForm as CredentialForm
import Data.Auth as Auth
import Element
import Expect
import Html.Attributes as Attr
import Page.Users.Login as AuthLogin
import Support.ErrorState as ErrorState
import Support.Fixtures as Fixtures
import Support.Story as Story
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector exposing (Selector)


tests : Test
tests =
    describe "Page.Users.Login"
        [ test "a user logs in" <|
            \_ ->
                Story.start ( AuthLogin.init False, AuthLogin.NoOp )
                    |> step (formMsg (CredentialForm.UsernameChanged "alice"))
                    |> step (formMsg (CredentialForm.PasswordChanged "secret"))
                    |> step (formMsg CredentialForm.Submitted)
                    |> step (AuthLogin.LoginCompleted (Ok loginSession))
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal (AuthLogin.LoginSucceeded loginSession)
                        )
        , test "a failed login can be retried" <|
            \_ ->
                Story.start ( AuthLogin.init False, AuthLogin.NoOp )
                    |> step (formMsg (CredentialForm.UsernameChanged "alice"))
                    |> step (formMsg (CredentialForm.PasswordChanged "wrong"))
                    |> step (formMsg CredentialForm.Submitted)
                    |> step (AuthLogin.LoginCompleted (Err Fixtures.unauthorized))
                    |> step (formMsg (CredentialForm.PasswordChanged "secret"))
                    |> step (formMsg CredentialForm.Submitted)
                    |> step (AuthLogin.LoginCompleted (Ok loginSession))
                    |> finish
                        (\( _, outMsg ) ->
                            outMsg |> Expect.equal (AuthLogin.LoginSucceeded loginSession)
                        )
        , test "the idle login shows one idle Ringo above the form and no notice" <|
            \_ ->
                let
                    html : Query.Single AuthLogin.Msg
                    html =
                        loginView (AuthLogin.init False)
                in
                Expect.all
                    [ \_ ->
                        html
                            |> Query.findAll [ ringoSelector ]
                            |> Query.count (Expect.equal 1)
                    , \_ ->
                        html
                            |> Query.find [ ringoSelector ]
                            |> Query.has (ringo "idle" 96)
                    , \_ ->
                        html
                            |> Query.hasNot
                                [ Selector.text
                                    "Your session expired. Sign in to continue."
                                ]
                    , \_ -> html |> Query.has [ Selector.text "Username" ]
                    , \_ -> html |> Query.has [ Selector.text "Password" ]
                    , \_ -> html |> Query.has [ Selector.text "Log in" ]
                    ]
                    ()
        , test "an expired session shows the signed-out pose and the notice" <|
            \_ ->
                let
                    html : Query.Single AuthLogin.Msg
                    html =
                        loginView (AuthLogin.init True)
                in
                Expect.all
                    [ \_ ->
                        html
                            |> Query.find [ ringoSelector ]
                            |> Query.has (ringo "signed-out" 96)
                    , \_ ->
                        html
                            |> Query.findAll [ ringoSelector ]
                            |> Query.count (Expect.equal 1)
                    , \_ ->
                        html
                            |> Query.has
                                [ Selector.text
                                    "Your session expired. Sign in to continue."
                                ]
                    ]
                    ()
        , test "a normal login has no expired notice and no signed-out pose" <|
            \_ ->
                let
                    html : Query.Single AuthLogin.Msg
                    html =
                        loginView (AuthLogin.init False)
                in
                Expect.all
                    [ \_ ->
                        html
                            |> Query.hasNot
                                [ Selector.text
                                    "Your session expired. Sign in to continue."
                                ]
                    , \_ ->
                        html
                            |> Query.findAll
                                [ Selector.attribute
                                    (Attr.attribute "data-ringo-pose" "signed-out")
                                ]
                            |> Query.count (Expect.equal 0)
                    ]
                    ()
        , test "Enter stops being listened for once a request is running" <|
            \_ ->
                Story.start ( AuthLogin.init False, AuthLogin.NoOp )
                    |> step (formMsg (CredentialForm.UsernameChanged "alice"))
                    |> step (formMsg (CredentialForm.PasswordChanged "secret"))
                    |> finish
                        (\( filled, _ ) ->
                            let
                                ( submitting, _, _ ) =
                                    AuthLogin.update (formMsg CredentialForm.Submitted) filled
                            in
                            AuthLogin.subscriptions submitting
                                |> Expect.notEqual (AuthLogin.subscriptions filled)
                        )
        ]



-- STORY PIPELINE


type alias Journey =
    Story.Journey AuthLogin.Model AuthLogin.OutMsg


step : AuthLogin.Msg -> Journey -> Journey
step =
    Story.step (Story.ignoreCmd AuthLogin.update)


finish :
    (( AuthLogin.Model, AuthLogin.OutMsg ) -> Expect.Expectation)
    -> Journey
    -> Expect.Expectation
finish =
    Story.finish


formMsg : CredentialForm.Msg -> AuthLogin.Msg
formMsg =
    AuthLogin.FormMsg


loginSession : Auth.LoginSession
loginSession =
    { identity = { id = "alice", username = "alice", role = Auth.User }
    , profile = Nothing
    }


loginView : AuthLogin.Model -> Query.Single AuthLogin.Msg
loginView model =
    AuthLogin.view ErrorState.viewEnv model
        |> Element.layout []
        |> Query.fromHtml


ringoSelector : Selector
ringoSelector =
    Selector.attribute (Attr.attribute "data-testid" "ringo")


ringo : String -> Int -> List Selector
ringo pose size =
    [ Selector.attribute (Attr.attribute "data-testid" "ringo")
    , Selector.attribute (Attr.attribute "data-ringo-pose" pose)
    , Selector.attribute (Attr.attribute "width" (String.fromInt size))
    , Selector.attribute (Attr.attribute "height" (String.fromInt size))
    ]

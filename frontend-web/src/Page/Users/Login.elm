module Page.Users.Login exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , init
    , subscriptions
    , update
    , view
    )

import Api.Client as Client
import Component.Users.CredentialForm as CredentialForm
import Data.Auth as Auth
import Element exposing (Element)
import I18n
import Lib.Text as Text
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Ringo as Ringo



-- MODEL


type alias Model =
    { form : CredentialForm.Model
    , sessionExpired : Bool
    }


type OutMsg
    = NoOp
    | RequestLogin Auth.LoginRequest
    | LoginSucceeded Auth.LoginSession


{-| `sessionExpired` is carried from the app so an expired session lands on
the signed-out pose with a notice instead of the plain sign-in screen.
-}
init : Bool -> Model
init sessionExpired =
    { form = CredentialForm.init
    , sessionExpired = sessionExpired
    }



-- UPDATE


type Msg
    = FormMsg CredentialForm.Msg
    | LoginCompleted (Result Client.ApiError Auth.LoginSession)


loginPayload : CredentialForm.Form -> Result String Auth.LoginRequest
loginPayload form =
    Text.requireTrimmed (I18n.en TidCommonUsernameRequired) form.username
        |> Result.andThen
            (\username ->
                if String.isEmpty form.password then
                    Err (I18n.en TidLoginPasswordRequired)

                else
                    Ok { username = username, password = form.password }
            )


config : Language -> CredentialForm.Config Auth.LoginRequest
config language =
    { validate = loginPayload
    , title = I18n.t language TidLoginTitle
    , description = Nothing
    , submitLabel = I18n.t language TidLoginSubmit
    , submittingLabel = I18n.t language TidLoginSubmitting
    }


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        FormMsg formMsg ->
            let
                ( newForm, formOut ) =
                    CredentialForm.update
                        (config I18n.defaultLanguage)
                        formMsg
                        model.form
            in
            case formOut of
                CredentialForm.NoOp ->
                    ( { model | form = newForm }, Cmd.none, NoOp )

                CredentialForm.RequestSubmit request ->
                    ( { model | form = newForm }, Cmd.none, RequestLogin request )

        LoginCompleted (Ok loginSession) ->
            ( model, Cmd.none, LoginSucceeded loginSession )

        LoginCompleted (Err error) ->
            ( { model | form = CredentialForm.markFailed error model.form }
            , Cmd.none
            , NoOp
            )



-- SUBSCRIPTIONS


subscriptions : Model -> Sub Msg
subscriptions model =
    Sub.map FormMsg (CredentialForm.subscriptions model.form)



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    Element.column
        [ Element.width Element.fill
        , Element.height Element.fill
        , Element.spacing DesignTokens.space16
        ]
        [ Element.el [ Element.centerX ]
            (Ringo.view env.theme
                (Ringo.config
                    (if model.sessionExpired then
                        Ringo.SignedOut

                     else
                        Ringo.Idle
                    )
                    96
                )
            )
        , if model.sessionExpired then
            Feedback.infoBanner env.theme (I18n.t env.language TidLoginSessionExpired)

          else
            Element.none
        , Element.map FormMsg (CredentialForm.view env (config env.language) model.form)
        ]

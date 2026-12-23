module Page.Users.BootstrapSetup exposing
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
import Ui.Env exposing (Env)



-- MODEL


type alias Model =
    CredentialForm.Model


type OutMsg
    = NoOp
    | RequestCreateAdmin Auth.LoginRequest
    | CreateAdminSucceeded Auth.LoginSession


init : Model
init =
    CredentialForm.init



-- UPDATE


type Msg
    = FormMsg CredentialForm.Msg
    | CreateAdminCompleted (Result Client.ApiError Auth.LoginSession)


validateBootstrapAdmin : CredentialForm.Form -> Result String Auth.LoginRequest
validateBootstrapAdmin form =
    Text.requireTrimmed (I18n.en TidCommonUsernameRequired) form.username
        |> Result.andThen
            (\username ->
                if String.length form.password < 8 then
                    Err (I18n.en TidSetupPasswordMinLength)

                else
                    Ok { username = username, password = form.password }
            )


config : Language -> CredentialForm.Config Auth.LoginRequest
config language =
    { validate = validateBootstrapAdmin
    , title = I18n.t language TidSetupTitle
    , description = Just (I18n.t language TidSetupDescription)
    , submitLabel = I18n.t language TidSetupSubmit
    , submittingLabel = I18n.t language TidSetupSubmitting
    }


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        FormMsg formMsg ->
            let
                ( newModel, formOut ) =
                    CredentialForm.update (config I18n.defaultLanguage) formMsg model
            in
            case formOut of
                CredentialForm.NoOp ->
                    ( newModel, Cmd.none, NoOp )

                CredentialForm.RequestSubmit request ->
                    ( newModel, Cmd.none, RequestCreateAdmin request )

        CreateAdminCompleted (Ok loginSession) ->
            ( model, Cmd.none, CreateAdminSucceeded loginSession )

        CreateAdminCompleted (Err error) ->
            ( CredentialForm.markFailed error model, Cmd.none, NoOp )



-- SUBSCRIPTIONS


subscriptions : Model -> Sub Msg
subscriptions model =
    Sub.map FormMsg (CredentialForm.subscriptions model)



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    Element.map FormMsg (CredentialForm.view env (config env.language) model)

module Component.Users.CredentialForm exposing
    ( Config
    , Form
    , Model(..)
    , Msg(..)
    , OutMsg(..)
    , init
    , markFailed
    , subscriptions
    , update
    , view
    )

import Api.Client as Client
import Element exposing (Element)
import I18n
import Lib.EnterKey as EnterKey
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Surface as Surface
import Ui.Typography as Typography



-- MODEL


type alias Form =
    { username : String, password : String }


type Model
    = Editing Form
    | Invalid Form String
    | Submitting Form
    | Failed Form Client.ApiError


type OutMsg request
    = NoOp
    | RequestSubmit request


type alias Config request =
    { validate : Form -> Result String request
    , title : String
    , description : Maybe String
    , submitLabel : String
    , submittingLabel : String
    }


init : Model
init =
    Editing { username = "", password = "" }



-- UPDATE


type Msg
    = UsernameChanged String
    | PasswordChanged String
    | Submitted


currentForm : Model -> Form
currentForm model =
    case model of
        Editing form ->
            form

        Invalid form _ ->
            form

        Submitting form ->
            form

        Failed form _ ->
            form


update : Config request -> Msg -> Model -> ( Model, OutMsg request )
update config msg model =
    let
        form : Form
        form =
            currentForm model
    in
    case msg of
        UsernameChanged username ->
            ( Editing { form | username = username }, NoOp )

        PasswordChanged password ->
            ( Editing { form | password = password }, NoOp )

        Submitted ->
            case config.validate form of
                Ok request ->
                    ( Submitting form, RequestSubmit request )

                Err message ->
                    ( Invalid form message, NoOp )


markFailed : Client.ApiError -> Model -> Model
markFailed error model =
    case model of
        Submitting form ->
            Failed form error

        _ ->
            model



-- SUBSCRIPTIONS


subscriptions : Model -> Sub Msg
subscriptions model =
    if isSubmitting model then
        Sub.none

    else
        EnterKey.onEnterInField Submitted



-- VIEW


view : Env -> Config request -> Model -> Element Msg
view env config model =
    let
        form : Form
        form =
            currentForm model
    in
    Element.el
        [ Element.centerX
        , Element.centerY
        , Element.width (Element.fill |> Element.maximum 420)
        , Element.padding DesignTokens.space16
        ]
        (Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
            [ Surface.section env.theme
                { header = Just (Typography.subsectionTitle env.theme config.title)
                , body =
                    [ Typography.maybeMutedParagraph env.theme config.description
                    , UiInput.input env.theme
                        { label = I18n.t env.language TidCommonUsername
                        , value = form.username
                        , onChange = UsernameChanged
                        }
                    , UiInput.passwordInput env.theme
                        { label = I18n.t env.language TidCommonPassword
                        , value = form.password
                        , onChange = PasswordChanged
                        }
                    , case model of
                        Invalid _ message ->
                            Feedback.errorBanner env.theme message

                        Failed _ error ->
                            Feedback.errorBanner env.theme (Client.displayError env.language error)

                        Editing _ ->
                            Element.none

                        Submitting _ ->
                            Element.none
                    ]
                , footer = Nothing
                }
            , Button.textButton env.device
                env.theme
                { tone = Button.Primary
                , width = Button.FullWidth
                , label = config.submitLabel
                , onPress = Submitted
                , submitState = Just (Button.submittingOrIdle (isSubmitting model))
                , submittingLabel = Just config.submittingLabel
                , trailing = Nothing
                }
            ]
        )


isSubmitting : Model -> Bool
isSubmitting model =
    case model of
        Submitting _ ->
            True

        _ ->
            False

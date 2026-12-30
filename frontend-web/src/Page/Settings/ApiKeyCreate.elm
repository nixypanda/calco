module Page.Settings.ApiKeyCreate exposing (modalView, view)

import Action exposing (Action(..))
import Core.CopyState as CopyState exposing (CopyState)
import Core.KeyScope as KeyScope exposing (KeyScope)
import Core.NewKeyEvent as NewKeyEvent exposing (NewKeyEvent)
import Core.NewKeyView exposing (NewKeyView)
import Data.Route exposing (Route(..))
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Region as Region
import Html
import Html.Attributes
import I18n
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common exposing (uiClass)
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Surface as Surface
import Ui.Typography as Typography


view : Env -> Maybe String -> NewKeyView -> Element (Action NewKeyEvent)
view env menu page =
    case page.token of
        Nothing ->
            formView env menu page

        Just _ ->
            Element.none


modalView : Env -> NewKeyView -> Maybe (Element (Action NewKeyEvent))
modalView env page =
    case page.token of
        Just token ->
            Just (createdModal env page.copy token)

        Nothing ->
            if page.busy then
                Just (submittingModal env)

            else
                Nothing


submittingModal : Env -> Element msg
submittingModal env =
    Feedback.blockingOverlay env.theme
        { title = I18n.t env.language TidApiKeysCreateTitle
        , body =
            [ Typography.mutedBodyParagraph env.theme (I18n.t env.language TidCommonCreating)
            ]
        }


formView : Env -> Maybe String -> NewKeyView -> Element (Action NewKeyEvent)
formView env menu page =
    UiPage.pageContainer
        (UiPage.titledHeader env
            { back =
                Just
                    { title = I18n.t env.language TidNavBack
                    , onPress = Open SettingsApiKeys
                    }
            , title = I18n.t env.language TidApiKeysCreateTitle
            , actions = []
            }
            :: (case page.error of
                    Just message ->
                        [ errorAlert env message ]

                    Nothing ->
                        []
               )
            ++ [ Typography.mutedBodyParagraph env.theme
                    (I18n.t env.language TidApiKeysCreateDescription)
               , Surface.formSection env.theme
                    (I18n.t env.language TidApiKeysDetails)
                    [ nameField env page.busy page.name
                    , scopeField env page.busy page.scope
                    , UiInput.selectDropdownWithState env.device
                        env.theme
                        env.language
                        { label = I18n.t env.language TidApiKeysExpiry
                        , selected = page.expiresInDays
                        , options =
                            List.map (\expiry -> ( expiry.days, expiry.label )) page.expiries
                        , onChange = Choose << NewKeyEvent.ExpiresInDays
                        , isOpen = Action.isOpen expiryMenu menu
                        , onToggle = ToggleMenu expiryMenu
                        , disabled = page.busy
                        }
                    ]
               , Button.textButton env.device
                    env.theme
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidApiKeysCreate
                    , onPress = Send NewKeyEvent.Submit
                    , submitState = Just (Button.submittingOrIdle page.busy)
                    , submittingLabel = Just (I18n.t env.language TidCommonCreating)
                    , trailing = Nothing
                    }
               ]
        )


expiryMenu : String
expiryMenu =
    "api-key-expiry"


nameField : Env -> Bool -> String -> Element (Action NewKeyEvent)
nameField env disabled value =
    let
        config : UiInput.InputConfig (Action NewKeyEvent)
        config =
            { label = I18n.t env.language TidApiKeysName
            , value = value
            , onChange = Send << NewKeyEvent.Name
            }
    in
    if disabled then
        UiInput.disabledInput env.theme config

    else
        UiInput.input env.theme config


scopeField : Env -> Bool -> KeyScope -> Element (Action NewKeyEvent)
scopeField env disabled selected =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ UiInput.fieldLabel env.theme (I18n.t env.language TidApiKeysScope)
        , scopeOption env
            disabled
            selected
            KeyScope.Read
            ( TidApiKeysScopeRead, TidApiKeysScopeReadDescription )
        , scopeOption env
            disabled
            selected
            KeyScope.ReadWrite
            ( TidApiKeysScopeReadWrite, TidApiKeysScopeReadWriteDescription )
        ]


scopeOption :
    Env
    -> Bool
    -> KeyScope
    -> KeyScope
    -> ( TranslationId, TranslationId )
    -> Element (Action NewKeyEvent)
scopeOption env disabled selected scope ( label, description ) =
    Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
        [ UiInput.optionRowWithState env.theme
            { label = I18n.t env.language label
            , trailing = Nothing
            , selected = selected == scope
            , onPress = Send (NewKeyEvent.Scope scope)
            , disabled = disabled
            }
        , Typography.mutedCaptionParagraph env.theme (I18n.t env.language description)
        ]


errorAlert : Env -> String -> Element msg
errorAlert env message =
    Element.el
        [ Element.width Element.fill
        , Element.htmlAttribute (Html.Attributes.attribute "role" "alert")
        ]
        (Feedback.errorBanner env.theme message)


createdModal : Env -> CopyState -> String -> Element (Action NewKeyEvent)
createdModal env copy token =
    let
        copyInFlight : Bool
        copyInFlight =
            copy == CopyState.Copying
    in
    Feedback.modalOverlay env.theme
        { title = I18n.t env.language TidApiKeysCreatedTitle
        , body =
            [ Feedback.warningBanner env.theme (I18n.t env.language TidApiKeysCreatedWarning)
            , secretBox env token
            , copyFeedback env copy
            , Typography.mutedBodyParagraph env.theme (I18n.t env.language TidApiKeysUsage)
            , codeBox env (I18n.t env.language TidApiKeysUsageExample)
            ]
        , actions =
            Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                [ actionButton env
                    [ Region.description (I18n.t env.language TidApiKeysCopyAria)
                    , Element.htmlAttribute
                        (Html.Attributes.title
                            (I18n.t env.language TidApiKeysCopyAria)
                        )
                    ]
                    { tone = Button.Primary
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidApiKeysCopy
                    , onPress = Send NewKeyEvent.Copy
                    , submitState =
                        Just
                            (if copyInFlight then
                                Button.Disabled

                             else
                                Button.Idle
                            )
                    , submittingLabel = Nothing
                    , trailing = Nothing
                    }
                , actionButton env
                    []
                    { tone = Button.Ghost
                    , width = Button.FullWidth
                    , label = I18n.t env.language TidApiKeysDone
                    , onPress = Send NewKeyEvent.Done
                    , submitState =
                        Just
                            (if copyInFlight then
                                Button.Disabled

                             else
                                Button.Idle
                            )
                    , submittingLabel = Nothing
                    , trailing = Nothing
                    }
                ]
        , onBackgroundPress = Nothing
        }


copyFeedback : Env -> CopyState -> Element msg
copyFeedback env state =
    case state of
        CopyState.Copied ->
            Element.el
                [ Font.color env.theme.successFg
                , Element.htmlAttribute (Html.Attributes.attribute "role" "status")
                ]
                (Element.text (I18n.t env.language TidApiKeysCopied))

        CopyState.Failed ->
            Element.el
                [ Element.width Element.fill
                , Element.htmlAttribute (Html.Attributes.attribute "role" "alert")
                ]
                (Feedback.errorBanner env.theme (I18n.t env.language TidApiKeysCopyFailed))

        CopyState.Idle ->
            Element.none

        CopyState.Copying ->
            Element.el [ Element.htmlAttribute (Html.Attributes.attribute "role" "status") ]
                (Typography.mutedCaption env.theme (I18n.t env.language TidApiKeysCopying))


secretBox : Env -> String -> Element msg
secretBox env token =
    Element.el
        [ Element.width Element.fill
        , Element.padding DesignTokens.space12
        , Background.color env.theme.inset
        , Border.rounded DesignTokens.radiusControl
        ]
        (Element.html
            (Html.textarea
                [ Html.Attributes.readonly True
                , Html.Attributes.rows 2
                , Html.Attributes.autofocus True
                , Html.Attributes.class "ui-secret-token"
                , Html.Attributes.attribute "spellcheck" "false"
                , Html.Attributes.attribute "aria-label" (I18n.t env.language TidApiKeysSecretLabel)
                ]
                [ Html.text token ]
            )
        )


codeBox : Env -> String -> Element msg
codeBox env code =
    Element.el
        [ Element.width Element.fill
        , Element.padding DesignTokens.space12
        , Background.color env.theme.inset
        , Border.rounded DesignTokens.radiusControl
        ]
        (Element.paragraph
            [ Element.width Element.fill
            , Font.family [ Font.monospace ]
            , Typography.caption
            , Font.color env.theme.text
            , uiClass "ui-text-wrap"
            ]
            [ Element.text code ]
        )


actionButton :
    Env
    -> List (Element.Attribute msg)
    -> Button.ButtonConfig msg
    -> Element msg
actionButton env attributes config =
    Element.el [ Element.width Element.fill ]
        (Button.textButtonWithAttributes env.device env.theme attributes config)

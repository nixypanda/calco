module Component.ChatAttachments exposing
    ( Limits
    , addMenu
    , entryView
    , photoButton
    , thumbnail
    , trayView
    )

{-| The photos and barcode waiting to go with the next chat message.
-}

import Action exposing (Action(..))
import Core.Barcode exposing (Barcode)
import Core.BarcodeScanner as BarcodeScanner
import Core.ChatAttachmentsEvent as ChatAttachmentsEvent exposing (ChatAttachmentsEvent)
import Core.ChatAttachmentsView exposing (ChatAttachmentsView)
import Core.EntryView exposing (EntryView)
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Region as Region
import Html
import Html.Attributes
import Html.Events
import I18n
import Json.Decode as Decode
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Input as UiInput
import Ui.Typography as Typography
import View.BarcodeScanner as Camera


{-| What `addMenu` and `photoButton` need to know about the chat around them.
-}
type alias Limits =
    { supportsImages : Bool, canAddPhotos : Bool, enabled : Bool }


{-| The plus button and, once open, its choices above the message field.
-}
addMenu :
    Env
    -> Limits
    -> Maybe String
    ->
        { button : Element (Action ChatAttachmentsEvent)
        , choices : Element (Action ChatAttachmentsEvent)
        }
addMenu env limits menu =
    let
        isOpen : Bool
        isOpen =
            Action.isOpen "add" menu
    in
    { button =
        Button.iconButtonWithAttributes env.device
            env.theme
            [ UiCommon.testId "chat-add"
            , Element.htmlAttribute
                (Html.Attributes.attribute "aria-expanded"
                    (if isOpen then
                        "true"

                     else
                        "false"
                    )
                )
            ]
            { icon =
                if isOpen then
                    Icon.Close

                else
                    Icon.Plus
            , title = I18n.t env.language TidChatAdd
            , onPress =
                if limits.enabled then
                    Just (ToggleMenu "add")

                else
                    Nothing
            , tone = Button.Ghost
            }
    , choices =
        if isOpen && limits.enabled then
            Element.wrappedRow
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space8
                , UiCommon.testId "chat-add-menu"
                ]
                [ photoButton env limits
                , choice env TidChatScanBarcode ChatAttachmentsEvent.ScanBarcode
                , choice env TidChatTypeBarcode ChatAttachmentsEvent.TypeBarcode
                ]

        else
            Element.none
    }


choice : Env -> TranslationId -> ChatAttachmentsEvent -> Element (Action ChatAttachmentsEvent)
choice env label onPress =
    Button.textButton env.device
        env.theme
        { tone = Button.Ghost
        , width = Button.ContentWidth
        , label = I18n.t env.language label
        , onPress = Choose onPress
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing = Nothing
        }


{-| A file input drawn as a button. Phones offer the camera from it too.
-}
photoButton : Env -> Limits -> Element (Action ChatAttachmentsEvent)
photoButton env limits =
    if limits.supportsImages then
        Element.html <|
            Html.label
                [ Html.Attributes.classList
                    [ ( "photo-capture-label", True )
                    , ( "photo-capture-label--disabled", not limits.canAddPhotos )
                    ]
                ]
                [ Html.span [] [ Html.text (I18n.t env.language TidAssistantChoosePhotos) ]
                , Html.input
                    [ Html.Attributes.type_ "file"
                    , Html.Attributes.accept "image/*"
                    , Html.Attributes.multiple True
                    , Html.Attributes.disabled (not limits.canAddPhotos)
                    , Html.Attributes.attribute "aria-label"
                        (I18n.t env.language TidAssistantChoosePhotos)
                    , Html.Attributes.attribute "data-testid" "chat-photo-input"
                    , Html.Attributes.value ""
                    , Html.Events.on "change" chosenDecoder
                    ]
                    []
                ]

    else
        Element.none


chosenDecoder : Decode.Decoder (Action ChatAttachmentsEvent)
chosenDecoder =
    Decode.map2
        (\count files ->
            KeepFiles files (ChatAttachmentsEvent.PhotosChosen { count = count })
        )
        (Decode.at [ "target", "files", "length" ] Decode.int)
        (Decode.at [ "target", "files" ] Decode.value)


{-| What is attached, above the message field.
-}
trayView :
    Env
    -> { enabled : Bool }
    -> ChatAttachmentsView
    -> List (Element (Action ChatAttachmentsEvent))
trayView env { enabled } page =
    [ Feedback.maybeErrorBanner env.theme page.problem
    , if page.preparing then
        Element.el [ Region.announce ]
            (Typography.mutedCaption env.theme (I18n.t env.language TidChatPreparingPhotos))

      else
        Element.none
    , if List.isEmpty page.photos then
        Element.none

      else
        Element.wrappedRow
            [ Element.spacing DesignTokens.space12, UiCommon.testId "chat-photos" ]
            (List.map (attachedPhoto env enabled) page.photos)
    , page.barcode
        |> Maybe.map (attachedBarcode env enabled)
        |> Maybe.withDefault Element.none
    ]


attachedPhoto : Env -> Bool -> String -> Element (Action ChatAttachmentsEvent)
attachedPhoto env enabled photo =
    Element.row [ Element.spacing DesignTokens.space4 ]
        [ thumbnail (I18n.t env.language TidChatPhoto) photo
        , removeButton env enabled TidAssistantRemovePhoto (ChatAttachmentsEvent.RemovePhoto photo)
        ]


thumbnail : String -> String -> Element msg
thumbnail description photo =
    Element.image
        [ Element.width (Element.px 64)
        , Element.height (Element.px 64)
        , Border.rounded DesignTokens.radiusControl
        , Element.clip
        , UiCommon.uiClass "ui-chat-photo"
        ]
        { src = photo, description = description }


attachedBarcode : Env -> Bool -> Barcode -> Element (Action ChatAttachmentsEvent)
attachedBarcode env enabled barcode =
    Element.row
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , Element.paddingXY DesignTokens.space12 DesignTokens.space4
        , Background.color env.theme.card
        , Border.width 1
        , Border.color env.theme.divider
        , Border.rounded DesignTokens.radiusControl
        , UiCommon.testId "chat-barcode"
        ]
        [ Element.column
            [ Element.width Element.fill
            , UiCommon.minWidthZero
            , Element.spacing DesignTokens.space4
            ]
            (case barcode.name of
                Just name ->
                    [ Element.paragraph [ Font.semiBold ] [ Element.text name ]
                    , Typography.mutedCaption env.theme barcode.code
                    ]

                Nothing ->
                    [ Element.text (I18n.t env.language TidChatBarcode ++ " " ++ barcode.code) ]
            )
        , removeButton env enabled TidChatRemoveBarcode ChatAttachmentsEvent.RemoveBarcode
        ]


removeButton :
    Env
    -> Bool
    -> TranslationId
    -> ChatAttachmentsEvent
    -> Element (Action ChatAttachmentsEvent)
removeButton env enabled title onPress =
    Button.iconButton env.device
        env.theme
        { icon = Icon.Close
        , title = I18n.t env.language title
        , onPress =
            if enabled then
                Just (Send onPress)

            else
                Nothing
        , tone = Button.Ghost
        }


{-| The barcode being scanned or typed.
-}
entryView : Env -> EntryView -> Element (Action ChatAttachmentsEvent)
entryView env entry =
    let
        camera : List (Element (Action ChatAttachmentsEvent))
        camera =
            case entry.scanner of
                BarcodeScanner.Idle ->
                    []

                BarcodeScanner.Starting ->
                    [ Camera.preview env.theme
                        (I18n.t env.language TidFoodSearchStartingCamera)
                    ]

                BarcodeScanner.Scanning ->
                    [ Camera.preview env.theme
                        (I18n.t env.language TidFoodSearchCenterBarcode)
                    ]

                BarcodeScanner.Failed message ->
                    [ Feedback.errorBanner env.theme message ]
    in
    Feedback.modalOverlay env.theme
        { title = I18n.t env.language TidChatBarcode
        , body =
            camera
                ++ [ UiInput.searchInput env.theme
                        { onChange = Send << ChatAttachmentsEvent.Entry
                        , text = entry.text
                        , label =
                            UiInput.LabelInside
                                (I18n.t env.language TidFoodSearchEnterBarcode)
                        , extraAttrs = [ submitOnEnter, UiInput.numericInputMode ]
                        }
                   , Feedback.maybeErrorBanner env.theme entry.error
                   ]
        , actions =
            Button.bottomActionButtons env.device
                env.theme
                [ { label = I18n.t env.language TidCommonCancel
                  , onPress = Send ChatAttachmentsEvent.CancelEntry
                  , tone = Button.Ghost
                  }
                , { label = I18n.t env.language TidChatUseBarcode
                  , onPress = Send ChatAttachmentsEvent.SubmitEntry
                  , tone = Button.Primary
                  }
                ]
        , onBackgroundPress = Just (Send ChatAttachmentsEvent.CancelEntry)
        }


submitOnEnter : Element.Attribute (Action ChatAttachmentsEvent)
submitOnEnter =
    Decode.field "key" Decode.string
        |> Decode.andThen
            (\key ->
                if key == "Enter" then
                    Decode.succeed ( Send ChatAttachmentsEvent.SubmitEntry, True )

                else
                    Decode.fail "not handled"
            )
        |> Html.Events.preventDefaultOn "keydown"
        |> Element.htmlAttribute

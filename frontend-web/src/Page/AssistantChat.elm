module Page.AssistantChat exposing (modalView, view)

{-| The AI page: a chat whose replies propose foods and logs on a card. Nothing
is written until the user saves the card.
-}

import Action exposing (Action(..))
import Component.ChatAttachments as Attachments
import Component.ChatRowEditor as Editor
import Core.CardView exposing (CardView)
import Core.ChangeView exposing (ChangeView)
import Core.ChatAttachmentsEvent exposing (ChatAttachmentsEvent)
import Core.ChatEvent as ChatEvent exposing (ChatEvent)
import Core.ChatRowView exposing (ChatRowView)
import Core.ChatView exposing (ChatView)
import Core.MessageKind as MessageKind
import Core.MessageView exposing (MessageView)
import Core.RowId as RowId exposing (RowId)
import Core.SaveState as SaveState
import Core.Status as Status
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Input as Input
import Element.Region as Region
import Html.Attributes
import Html.Events
import I18n
import Json.Decode as Decode
import Lib.Text as Text
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Input as UiInput
import Ui.Page as UiPage
import Ui.Ringo as Ringo
import Ui.Skeleton as Skeleton
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.Problem as Problem


view : Env -> Maybe String -> ChatView -> Element (Action ChatEvent)
view env menu page =
    UiCommon.stableColumn
        [ Element.centerX
        , Element.width (Element.fill |> Element.maximum chatWidth)
        , Element.height Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.testId "assistant-chat"
        ]
        (headerView env page
            :: (case page.status of
                    Status.Loading ->
                        [ loadingView env ]

                    Status.Failed problem ->
                        [ Problem.retry env problem ]

                    Status.Ready ->
                        if page.available then
                            conversationView env menu page

                        else
                            [ Feedback.statePanel env.theme
                                env.language
                                { pose = Ringo.Empty
                                , title = I18n.t env.language TidChatUnavailableTitle
                                , body = I18n.t env.language TidChatUnavailableBody
                                , action = Nothing
                                }
                            ]
               )
        )


{-| A comfortable line length for reading a chat.
-}
chatWidth : Int
chatWidth =
    720


isSaving : ChatView -> Bool
isSaving page =
    cardRows page |> List.any (\row -> row.state == SaveState.Saving)


cardRows : ChatView -> List ChatRowView
cardRows page =
    page.card |> Maybe.map (.groups >> List.concatMap .rows) |> Maybe.withDefault []


canChangeCard : ChatView -> Bool
canChangeCard page =
    not page.sending && not (isSaving page)


headerView : Env -> ChatView -> Element (Action ChatEvent)
headerView env page =
    let
        newChat : List (Element (Action ChatEvent))
        newChat =
            if List.isEmpty page.messages then
                []

            else
                [ button env
                    Button.Ghost
                    { label = I18n.t env.language TidChatNew, onPress = ChatEvent.NewChat }
                    (not (isSaving page))
                ]
    in
    if UiCommon.isSmall env.device then
        case newChat of
            [ control ] ->
                Element.el [ Element.alignRight ] control

            _ ->
                Element.none

    else
        UiPage.titledHeader env
            { back = Nothing, title = I18n.t env.language TidTitleAi, actions = newChat }


loadingView : Env -> Element msg
loadingView env =
    Skeleton.busy { label = I18n.t env.language TidCommonLoading }
        [ Surface.card env.theme
            (List.repeat 3
                (Skeleton.paragraphLine env.theme
                    { size = Typography.sizeBody, width = Element.fill }
                )
            )
        ]


conversationView : Env -> Maybe String -> ChatView -> List (Element (Action ChatEvent))
conversationView env menu page =
    [ if List.isEmpty page.messages then
        Feedback.statePanel env.theme
            env.language
            { pose = Ringo.Idle
            , title = I18n.t env.language TidChatIntroTitle
            , body = I18n.t env.language TidChatIntroBody
            , action = Nothing
            }

      else
        Element.column
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space16
            , Element.htmlAttribute (Html.Attributes.attribute "aria-live" "polite")
            ]
            (List.map (messageView env) page.messages)
    , Element.el [ Element.width Element.fill, elementId "chat-card" ]
        (case ( page.editor, page.card ) of
            ( Just editor, _ ) ->
                Element.map (Action.map ChatEvent.Editor) (Editor.view env menu editor)

            ( Nothing, Just card ) ->
                cardView env page card

            ( Nothing, Nothing ) ->
                Element.none
        )
    , if page.offersPhoto then
        Element.el [ UiCommon.testId "chat-photo-prompt" ]
            (Element.map (Action.map ChatEvent.Attachments)
                (Attachments.photoButton env (attachmentLimits page))
            )

      else
        Element.none
    , requestView env page
    , Element.el [ elementId "chat-end" ] Element.none
    , if page.editor == Nothing then
        composerView env menu page

      else
        Element.none
    ]


elementId : String -> Element.Attribute msg
elementId id =
    Element.htmlAttribute (Html.Attributes.id id)


modalView : Env -> ChatView -> Maybe (Element (Action ChatEvent))
modalView env page =
    if page.confirmingNewChat then
        Just
            (Feedback.modalOverlay env.theme
                { title = I18n.t env.language TidChatNewConfirmTitle
                , body =
                    [ Typography.mutedParagraph env.theme
                        (I18n.t env.language TidChatNewConfirmBody)
                    ]
                , actions =
                    Button.bottomActionButtons env.device
                        env.theme
                        [ { label = I18n.t env.language TidCommonCancel
                          , onPress = Send ChatEvent.CancelNewChat
                          , tone = Button.Ghost
                          }
                        , { label = I18n.t env.language TidChatNew
                          , onPress = Send ChatEvent.ConfirmNewChat
                          , tone = Button.Destructive
                          }
                        ]
                , onBackgroundPress = Just (Send ChatEvent.CancelNewChat)
                }
            )

    else
        page.attachments.entry
            |> Maybe.map
                (Attachments.entryView env >> Element.map (Action.map ChatEvent.Attachments))


messageView : Env -> MessageView -> Element msg
messageView env message =
    case message.kind of
        MessageKind.User ->
            Element.column
                [ Element.alignRight
                , Element.width (Element.shrink |> Element.maximum bubbleWidth)
                , Element.spacing DesignTokens.space8
                , elementId message.id
                , UiCommon.testId "chat-user-message"
                ]
                (sentPhotosView env message.photos ++ sentTextView env message)

        MessageKind.Assistant { searches } ->
            Element.column
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space8
                , elementId message.id
                , UiCommon.testId "chat-reply"
                ]
                (List.map
                    (\search ->
                        Typography.mutedCaptionParagraph env.theme
                            (I18n.t env.language (TidChatSearchedWeb search))
                    )
                    searches
                    ++ [ plainText message.text ]
                )

        MessageKind.SavedNote ->
            Element.paragraph
                [ Element.width Element.fill
                , Element.padding DesignTokens.space12
                , Background.color env.theme.successBg
                , Font.color env.theme.successFg
                , Border.rounded DesignTokens.radiusControl
                , UiCommon.testId "chat-saved-note"
                ]
                [ Element.text message.text ]


sentPhotosView : Env -> List String -> List (Element msg)
sentPhotosView env photos =
    if List.isEmpty photos then
        []

    else
        [ Element.wrappedRow [ Element.alignRight, Element.spacing DesignTokens.space8 ]
            (List.map (Attachments.thumbnail (I18n.t env.language TidChatPhoto)) photos)
        ]


sentTextView : Env -> MessageView -> List (Element msg)
sentTextView env message =
    let
        barcode : List (Element msg)
        barcode =
            case message.barcode of
                Just sent ->
                    [ Typography.mutedCaptionParagraph env.theme
                        (I18n.t env.language TidChatBarcode
                            ++ " "
                            ++ Maybe.withDefault sent.code sent.name
                        )
                    ]

                Nothing ->
                    []

        text : List (Element msg)
        text =
            if String.isEmpty message.text then
                []

            else
                [ plainText message.text ]
    in
    if List.isEmpty (barcode ++ text) then
        []

    else
        [ Element.column
            [ Element.alignRight
            , Element.spacing DesignTokens.space4
            , Element.padding DesignTokens.space12
            , Background.color env.theme.accentSoft
            , Border.rounded DesignTokens.radiusCard
            ]
            (barcode ++ text)
        ]


{-| Leaves room on the left, so the user's words read as theirs.
-}
bubbleWidth : Int
bubbleWidth =
    520


plainText : String -> Element msg
plainText text =
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , UiCommon.uiClass "ui-chat-text"
        ]
        (text
            |> String.lines
            |> List.filter (not << Text.isBlank)
            |> List.map
                (\line -> Element.paragraph [ Element.width Element.fill ] [ Element.text line ])
        )


requestView : Env -> ChatView -> Element (Action ChatEvent)
requestView env page =
    case page.error of
        Just error ->
            Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Feedback.errorBanner env.theme error
                , if page.canRetry then
                    button env
                        Button.Ghost
                        { label = I18n.t env.language TidUiRetry, onPress = ChatEvent.Retry }
                        (canChangeCard page)

                  else
                    Element.none
                ]

        Nothing ->
            if page.sending then
                workingView env

            else
                Element.none


workingView : Env -> Element (Action ChatEvent)
workingView env =
    Element.row
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space12
        , UiCommon.testId "chat-working"
        ]
        [ Element.el [ Font.color env.theme.accent ] Button.spinner
        , Element.el
            [ Element.width Element.fill
            , Font.color env.theme.muted
            , Region.announce
            ]
            (Element.text (I18n.t env.language TidChatWorking))
        , button env
            Button.Ghost
            { label = I18n.t env.language TidCommonCancel, onPress = ChatEvent.Cancel }
            True
        ]


button :
    Env
    -> Button.ButtonTone
    -> { label : String, onPress : ChatEvent }
    -> Bool
    -> Element (Action ChatEvent)
button env tone config enabled =
    Button.textButton env.device
        env.theme
        { tone = tone
        , width = Button.ContentWidth
        , label = config.label
        , onPress = Send config.onPress
        , submitState =
            Just
                (if enabled then
                    Button.Idle

                 else
                    Button.Disabled
                )
        , submittingLabel = Nothing
        , trailing = Nothing
        }


cardView : Env -> ChatView -> CardView -> Element (Action ChatEvent)
cardView env page card =
    Element.el [ Element.width Element.fill, UiCommon.testId "chat-card" ]
        (Surface.card env.theme
            (List.concatMap
                (\group -> groupTitle env group.title :: List.map (rowView env page) group.rows)
                card.groups
                ++ [ Surface.hairline env.theme, cardFooter env page card ]
            )
        )


groupTitle : Env -> String -> Element msg
groupTitle env title =
    Element.el [ Region.heading 2 ] (Typography.eyebrow env.theme (String.toUpper title))


rowView : Env -> ChatView -> ChatRowView -> Element (Action ChatEvent)
rowView env page row =
    let
        content : Element (Action ChatEvent)
        content =
            Element.row
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space12
                , Element.paddingXY 0 DesignTokens.space8
                ]
                [ Element.column
                    [ Element.width Element.fill
                    , Element.spacing DesignTokens.space4
                    , Element.alignTop
                    , UiCommon.minWidthZero
                    ]
                    (Typography.wrappedListItemTitle env.theme row.name
                        :: List.map (Typography.mutedCaptionParagraph env.theme)
                            (List.filterMap identity [ row.brand, row.origin ])
                    )
                , Element.column [ Element.alignTop, Element.spacing DesignTokens.space4 ]
                    [ Element.el
                        (Element.alignRight
                            :: Font.semiBold
                            :: Typography.numeral Typography.sizeBody
                        )
                        (Element.text row.kcal)
                    , Element.el [ Element.alignRight ]
                        (Typography.mutedCaption env.theme row.quantity)
                    ]
                ]
    in
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , UiCommon.testId (rowTestId row.id)
        ]
        ((if
            canChangeCard page
                && not (List.member row.state [ SaveState.Saving, SaveState.Saved ])
          then
            Input.button
                [ Element.width Element.fill
                , UiCommon.uiClass "ui-motion ui-pressable"
                , UiCommon.testId "chat-row-button"
                ]
                { onPress = Just (Send (ChatEvent.EditRow row.id)), label = content }

          else
            content
         )
            :: (if row.editsSavedFood then
                    changesView env row.changes

                else
                    []
               )
            ++ nutritionView env row
            ++ (if List.isEmpty row.assumptions then
                    []

                else
                    [ Feedback.warningBanner env.theme (String.join " " row.assumptions) ]
               )
            ++ extrasView env row
            ++ rowSaveView env page row
        )


extrasView : Env -> ChatRowView -> List (Element (Action ChatEvent))
extrasView env row =
    List.filterMap identity
        [ row.changedSinceFound |> Maybe.map (Typography.mutedCaptionParagraph env.theme) ]
        ++ List.map (Feedback.warningBanner env.theme) row.warnings
        ++ (case row.originUrl of
                Just url ->
                    [ UiPage.externalLink env.theme
                        { url = url, label = I18n.t env.language TidChatOpenPage }
                    ]

                Nothing ->
                    []
           )


{-| Old and new values of a saved food the card would change.
-}
changesView : Env -> List ChangeView -> List (Element msg)
changesView env changes =
    [ Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space4
        , UiCommon.testId "chat-food-changes"
        ]
        (List.map (changeView env) changes)
    , Typography.mutedCaptionParagraph env.theme
        (I18n.t env.language
            (if List.isEmpty changes then
                TidChatNoChanges

             else
                TidChatPastEntriesKept
            )
        )
    ]


changeView : Env -> ChangeView -> Element msg
changeView env change =
    let
        before : String
        before =
            Maybe.withDefault "—" change.before

        after : String
        after =
            Maybe.withDefault "—" change.after
    in
    Element.wrappedRow
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , Typography.caption
        ]
        [ Element.paragraph [ Element.width Element.fill, Font.color env.theme.muted ]
            [ Element.text change.label ]
        , Element.el [ Font.strike, Font.color env.theme.muted ] (Element.text before)
        , Element.el [ Font.color env.theme.muted ] (Element.text "→")
        , Element.el [ Font.semiBold ] (Element.text after)
        ]


{-| Protein, carbs and fat in one line, and every nutrient once opened.
-}
nutritionView : Env -> ChatRowView -> List (Element (Action ChatEvent))
nutritionView env row =
    let
        amountOf : String -> String
        amountOf code =
            row.nutrients
                |> List.filter (\nutrient -> nutrient.code == code)
                |> List.head
                |> Maybe.map .amount
                |> Maybe.withDefault "— g"

        macro : TranslationId -> String -> Element (Action ChatEvent)
        macro letter code =
            Element.el (Typography.numeral Typography.sizeCaption)
                (Element.text
                    (I18n.t env.language letter
                        ++ " "
                        ++ amountOf code
                    )
                )

        toggle : Element (Action ChatEvent)
        toggle =
            Input.button
                [ Element.width Element.fill
                , Element.height (Element.minimum DesignTokens.minimumTargetSize Element.shrink)
                , Font.color env.theme.muted
                , Typography.caption
                , UiCommon.uiClass "ui-motion ui-pressable"
                , UiCommon.testId (rowTestId row.id ++ "-nutrients")
                , Element.htmlAttribute
                    (Html.Attributes.attribute "aria-expanded"
                        (if row.expanded then
                            "true"

                         else
                            "false"
                        )
                    )
                ]
                { onPress = Just (Send (ChatEvent.ToggleRow row.id))
                , label =
                    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                        [ macro TidChatMacroProtein "PROTEIN_G"
                        , macro TidChatMacroCarbs "CARBS_G"
                        , macro TidChatMacroFat "FAT_G"
                        , Element.row
                            [ Element.alignRight, Element.spacing DesignTokens.space4 ]
                            [ Element.text
                                (I18n.t env.language
                                    (if row.expanded then
                                        TidChatHideNutrients

                                     else
                                        TidChatAllNutrients
                                    )
                                )
                            , Icon.view
                                { icon =
                                    if row.expanded then
                                        Icon.ChevronUp

                                    else
                                        Icon.ChevronDown
                                , size = 16
                                , color = env.theme.muted
                                }
                            ]
                        ]
                }
    in
    if row.expanded then
        [ toggle
        , valueGrid env
            (List.map (\nutrient -> ( nutrient.label, nutrient.amount )) row.nutrients)
        , detailLines env row.details
        ]

    else
        [ toggle ]


{-| One line each, because a food's categories can be long.
-}
detailLines : Env -> List ChangeView -> Element msg
detailLines env details =
    if List.isEmpty details then
        Element.none

    else
        Element.column
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space8
            , Typography.caption
            ]
            (List.map
                (\detail ->
                    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                        [ Element.el [ Element.alignTop, Font.color env.theme.muted ]
                            (Element.text detail.label)
                        , Element.paragraph [ Element.width Element.fill, Font.alignRight ]
                            [ Element.text (Maybe.withDefault "" detail.after) ]
                        ]
                )
                details
            )


valueGrid : Env -> List ( String, String ) -> Element msg
valueGrid env values =
    if List.isEmpty values then
        Element.none

    else
        Element.wrappedRow
            [ Element.width Element.fill
            , Element.spacingXY DesignTokens.space16 DesignTokens.space8
            , Typography.caption
            ]
            (List.map
                (\( label, value ) ->
                    Element.row
                        [ Element.width (Element.fill |> Element.minimum valueMinimumWidth)
                        , Element.spacing DesignTokens.space8
                        ]
                        [ Element.paragraph
                            [ Element.width Element.fill, Font.color env.theme.muted ]
                            [ Element.text label ]
                        , Element.el [ Element.alignRight ] (Element.text value)
                        ]
                )
                values
            )


{-| Two columns on a phone and three on a wide screen.
-}
valueMinimumWidth : Int
valueMinimumWidth =
    140


rowTestId : RowId -> String
rowTestId row =
    case row of
        RowId.Food id ->
            "chat-food-" ++ id

        RowId.Log id ->
            "chat-log-" ++ id


rowSaveView : Env -> ChatView -> ChatRowView -> List (Element (Action ChatEvent))
rowSaveView env page row =
    case row.state of
        SaveState.Unsaved ->
            []

        SaveState.Saving ->
            [ Typography.mutedCaption env.theme (I18n.t env.language TidCommonSaving) ]

        SaveState.Saved ->
            [ Element.row [ Element.spacing DesignTokens.space4 ]
                [ Icon.view { icon = Icon.Check, size = 16, color = env.theme.successFg }
                , Element.el [ Typography.caption, Font.color env.theme.successFg ]
                    (Element.text (I18n.t env.language TidChatSaved))
                ]
            ]

        SaveState.Failed ->
            [ (if row.uncertain then
                Feedback.warningBanner

               else
                Feedback.errorBanner
              )
                env.theme
                (Maybe.withDefault "" row.message)
            , button env
                Button.Ghost
                { label = I18n.t env.language TidUiRetry, onPress = ChatEvent.SaveRow row.id }
                (canChangeCard page)
            ]


cardFooter : Env -> ChatView -> CardView -> Element (Action ChatEvent)
cardFooter env page card =
    let
        rows : List ChatRowView
        rows =
            cardRows page

        savedAny : Bool
        savedAny =
            List.any (\row -> row.state == SaveState.Saved) rows

        isSavable : ChatRowView -> Bool
        isSavable row =
            row.state == SaveState.Unsaved || (row.state == SaveState.Failed && not row.uncertain)
    in
    Element.wrappedRow [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        [ Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
            [ case card.totalKcal of
                Just total ->
                    Element.el
                        ([ Font.semiBold, UiCommon.testId "chat-card-total" ]
                            ++ Typography.numeral Typography.sizeBody
                        )
                        (Element.text total)

                Nothing ->
                    Element.none
            , Typography.mutedCaptionParagraph env.theme
                (if savedAny then
                    card.savedCount

                 else
                    I18n.t env.language TidChatEditHint
                )
            ]
        , if not (List.any isSavable rows || isSaving page) then
            Element.none

          else
            Button.textButtonWithAttributes env.device
                env.theme
                [ UiCommon.testId "chat-save-all" ]
                { tone = Button.Primary
                , width = Button.ContentWidth
                , label =
                    if List.length rows == 1 then
                        I18n.t env.language TidCommonSave

                    else
                        card.saveLabel
                , onPress = Send ChatEvent.SaveAll
                , submitState =
                    Just
                        (if isSaving page then
                            Button.Submitting

                         else if canChangeCard page then
                            Button.Idle

                         else
                            Button.Disabled
                        )
                , submittingLabel = Just (I18n.t env.language TidCommonSaving)
                , trailing = Nothing
                }
        ]


attachmentLimits : ChatView -> Attachments.Limits
attachmentLimits page =
    { supportsImages = page.supportsImages
    , canAddPhotos = page.attachments.canAddPhotos
    , enabled = canChangeCard page
    }


composerView : Env -> Maybe String -> ChatView -> Element (Action ChatEvent)
composerView env menu page =
    let
        prompt : String
        prompt =
            I18n.t env.language
                (if List.isEmpty page.messages then
                    TidChatPromptFirst

                 else
                    TidChatPromptNext
                )

        add :
            { button : Element (Action ChatAttachmentsEvent)
            , choices : Element (Action ChatAttachmentsEvent)
            }
        add =
            Attachments.addMenu env (attachmentLimits page) menu
    in
    UiCommon.stableColumn
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , Element.paddingXY 0 DesignTokens.space12
        , Background.color env.theme.paper
        , UiCommon.uiClass
            (if UiCommon.isSmall env.device then
                "ui-chat-composer ui-chat-composer--above-nav"

             else
                "ui-chat-composer"
            )
        , UiCommon.testId "chat-composer"
        ]
        (Feedback.maybeErrorBanner env.theme page.composerError
            :: List.map (Element.map (Action.map ChatEvent.Attachments))
                (Attachments.trayView env { enabled = canChangeCard page } page.attachments
                    ++ [ add.choices ]
                )
            ++ [ Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                    [ Element.map (Action.map ChatEvent.Attachments) add.button
                        |> Element.el [ Element.alignBottom ]
                    , UiInput.composer env.theme
                        { label = prompt
                        , value = page.composer
                        , onChange = Send << ChatEvent.Composer
                        }
                        (if UiCommon.isSmall env.device then
                            []

                         else
                            [ sendOnEnter ]
                        )
                    , Element.el [ Element.alignBottom ]
                        (Button.iconButtonWithAttributes env.device
                            env.theme
                            [ UiCommon.testId "chat-send" ]
                            { icon = Icon.ChevronUp
                            , title = I18n.t env.language TidAssistantSend
                            , onPress =
                                if page.canSend then
                                    Just (Send ChatEvent.Send)

                                else
                                    Nothing
                            , tone = Button.Primary
                            }
                        )
                    ]
               ]
        )


{-| Shift+Enter starts a new line, and Enter that ends a composed word (Hindi
input, for one) belongs to the keyboard. Phones keep Enter for new lines.
-}
sendOnEnter : Element.Attribute (Action ChatEvent)
sendOnEnter =
    Decode.map3 (\key shift composing -> key == "Enter" && not shift && not composing)
        (Decode.field "key" Decode.string)
        (Decode.field "shiftKey" Decode.bool)
        (Decode.field "isComposing" Decode.bool)
        |> Decode.andThen
            (\sends ->
                if sends then
                    Decode.succeed ( Send ChatEvent.Send, True )

                else
                    Decode.fail "not handled"
            )
        |> Html.Events.preventDefaultOn "keydown"
        |> Element.htmlAttribute

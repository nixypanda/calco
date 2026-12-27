module Page.AssistantChat exposing
    ( Card
    , FoodRowModel
    , LogRowModel
    , Message
    , MessageKind
    , Model
    , Msg(..)
    , OutMsg(..)
    , Request
    , RowId(..)
    , RowSave
    , SaveProblem
    , Status
    , init
    , isBusy
    , isReadingBarcode
    , leave
    , modalView
    , photoPreviewUrls
    , reset
    , scannerEventReceived
    , update
    , view
    )

{-| The AI page: a chat whose replies propose foods and logs on a card. Nothing
is written until the user saves the card.
-}

import Api.Client as Client exposing (ApiError)
import Api.Foods
    exposing
        ( CreateFoodRequest
        , CreateFoodResponse
        , NutrientItem
        , NutrientListResponse
        )
import Api.Logs exposing (CreateAdHocLogRequest, CreateLogRequest)
import Browser.Dom
import Component.ChatAttachments as Attachments
import Component.ChatRowEditor as Editor
import Data.AssistantChat as AssistantChat
    exposing
        ( AssistantStatus
        , CardFood
        , CardItem(..)
        , CardLog
        , ChatCtx
        , ChatReply
        , ChatRequest
        , ChatTurn
        , FoodChange
        , FoodChangeLabel(..)
        , FoodDraft
        , FoodOrigin(..)
        , Photo
        , SourceWarning(..)
        , Speaker(..)
        )
import Data.BarcodeScan exposing (ScannerEvent)
import Data.FoodLog exposing (FoodLog)
import Data.ItemRef exposing (ItemType(..))
import Data.MealSlot as MealSlot exposing (MealSlot)
import Data.Nutrition as Nutrition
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
import Lib.Date as LocalDate exposing (LocalDate)
import Lib.ListExtra as ListExtra
import Lib.Number as Number
import Lib.Text as Text
import Task
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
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
import View.ApiProblem as ApiProblem
import View.Nutrients



-- MODEL


type alias Model =
    { status : Status
    , messages : List Message
    , composer : String
    , composerTooLong : Bool
    , request : Request
    , card : Maybe Card
    , editor : Maybe ( RowId, Editor.Model )
    , attachments : Attachments.Model
    , expanded : List RowId
    , nutrientCatalog : List NutrientItem
    , saving : Maybe { ticket : Int, row : RowId }
    , saveQueue : List RowId
    , savedNames : List String
    , confirmingNewChat : Bool
    , ctx : Maybe ChatCtx
    , conversationId : Maybe String
    , nextId : Int
    }


type Status
    = StatusUnknown
    | StatusLoading
    | StatusFailed ApiError
    | Unavailable
    | Available { supportsImages : Bool }


type alias Message =
    { id : Int
    , kind : MessageKind
    , text : String
    , photos : List Photo
    , barcode : Maybe Attachments.Barcode
    }


{-| `SavedNote` is what the user saved from a card. It is sent as the user's own
words, so the model knows and never learns to claim a save itself.
-}
type MessageKind
    = FromUserMessage
    | FromAssistant (List String)
    | SavedNote


{-| A send first asks the browser for the date, time and time zone. `messageId`
is the message a cancel takes back; a retry has none.
-}
type Request
    = Idle
    | Preparing (Maybe Int)
    | Sending { ticket : Int, messageId : Maybe Int }
    | RequestFailed ApiError


type RowId
    = FoodRow String
    | LogRow String


type alias Card =
    { foods : List FoodRowModel, logs : List LogRowModel }


type alias FoodRowModel =
    { food : CardFood, save : RowSave }


type alias LogRowModel =
    { log : CardLog, save : RowSave }


{-| `Uncertain` means the server may have saved the row, so saving everything
skips it and only the user can retry it.
-}
type RowSave
    = Unsaved
    | Saving
    | Saved
    | SaveFailed SaveProblem
    | Uncertain ApiError


type SaveProblem
    = FoodNotSavedYet
    | InvalidFood
    | FoodChangedElsewhere
    | SaveRejected ApiError


init : Model
init =
    { status = StatusUnknown
    , messages = []
    , composer = ""
    , composerTooLong = False
    , request = Idle
    , card = Nothing
    , editor = Nothing
    , attachments = Attachments.init
    , expanded = []
    , nutrientCatalog = []
    , saving = Nothing
    , saveQueue = []
    , savedNames = []
    , confirmingNewChat = False
    , ctx = Nothing
    , conversationId = Nothing
    , nextId = 0
    }


{-| Ids keep counting, so a reply or save started before the reset can't be taken
for a new one.
-}
reset : Model -> Model
reset model =
    { init | nextId = model.nextId, attachments = Attachments.reset model.attachments }


{-| Closes what must not outlive the page: the camera, above all. True when the
camera may have been running.
-}
leave : Model -> Model
leave model =
    { model | attachments = Attachments.closeEntry model.attachments }


isReadingBarcode : Model -> Bool
isReadingBarcode model =
    Attachments.isReading model.attachments


{-| Every preview still on screen or waiting to be sent.
-}
photoPreviewUrls : Model -> List String
photoPreviewUrls model =
    List.map .url (sentPhotos model ++ model.attachments.photos)


sentPhotos : Model -> List Photo
sentPhotos model =
    List.concatMap .photos model.messages


sentPhotoCount : Model -> Int
sentPhotoCount model =
    List.length (sentPhotos model)


supportsImages : Model -> Bool
supportsImages model =
    case model.status of
        Available status ->
            status.supportsImages

        _ ->
            False


{-| Nothing was found for a barcode sent on its own, so photos of the label are
the likely next step.
-}
isWaitingForPhotos : Model -> Bool
isWaitingForPhotos model =
    supportsImages model
        && (model.card == Nothing)
        && (model.request == Idle)
        && Attachments.canAddPhotos (sentPhotoCount model) model.attachments
        && List.isEmpty model.attachments.photos
        && (case List.reverse model.messages of
                reply :: question :: _ ->
                    isReply reply && question.barcode /= Nothing && List.isEmpty question.photos

                _ ->
                    False
           )


isReply : Message -> Bool
isReply message =
    case message.kind of
        FromAssistant _ ->
            True

        _ ->
            False


isBusy : Model -> Bool
isBusy model =
    model.status == StatusUnknown || model.status == StatusLoading


cardFrom : AssistantChat.Card -> Maybe Card
cardFrom card =
    if List.isEmpty card.foods && List.isEmpty card.logs then
        Nothing

    else
        Just
            { foods = List.map (\food -> { food = food, save = Unsaved }) card.foods
            , logs = List.map (\log -> { log = log, save = Unsaved }) card.logs
            }


{-| A reply says nothing about a save that may have gone through. Without this,
saving everything after the next message could log the same food twice. The name
is compared because the server can reuse the id of a removed row.
-}
keepUncertain : Maybe Card -> Card -> Card
keepUncertain previous card =
    let
        uncertain : List ( RowId, String, RowSave )
        uncertain =
            case previous of
                Just old ->
                    List.map (\row -> ( FoodRow row.food.id, row.food.draft.name, row.save ))
                        old.foods
                        ++ List.map (\row -> ( LogRow row.log.id, row.log.name, row.save )) old.logs
                        |> List.filter (\( _, _, save ) -> not (isCertain save))

                Nothing ->
                    []

        saveOf : RowId -> String -> RowSave
        saveOf id name =
            uncertain
                |> List.filter (\( oldId, oldName, _ ) -> oldId == id && oldName == name)
                |> List.head
                |> Maybe.map (\( _, _, save ) -> save)
                |> Maybe.withDefault Unsaved
    in
    { foods =
        List.map (\row -> { row | save = saveOf (FoodRow row.food.id) row.food.draft.name })
            card.foods
    , logs =
        List.map (\row -> { row | save = saveOf (LogRow row.log.id) row.log.name }) card.logs
    }


isCertain : RowSave -> Bool
isCertain save =
    case save of
        Uncertain _ ->
            False

        _ ->
            True


rowSaves : Card -> List ( RowId, RowSave )
rowSaves card =
    List.map (\row -> ( FoodRow row.food.id, row.save )) card.foods
        ++ List.map (\row -> ( LogRow row.log.id, row.save )) card.logs


savedCount : Card -> Int
savedCount card =
    rowSaves card |> List.filter (\( _, save ) -> save == Saved) |> List.length


rowCount : Card -> Int
rowCount card =
    List.length (rowSaves card)


hasUnsavedRows : Model -> Bool
hasUnsavedRows model =
    case model.card of
        Just card ->
            savedCount card < rowCount card

        Nothing ->
            False


{-| Rows that "Save all" writes: foods first, because logs can use them.
-}
savableRows : Card -> List RowId
savableRows card =
    rowSaves card
        |> List.filterMap
            (\( row, save ) ->
                case save of
                    Unsaved ->
                        Just row

                    SaveFailed _ ->
                        Just row

                    _ ->
                        Nothing
            )


isEditable : RowSave -> Bool
isEditable save =
    save /= Saving && save /= Saved


unsavedCard : Card -> Maybe AssistantChat.Card
unsavedCard card =
    let
        foods : List CardFood
        foods =
            card.foods |> List.filter (\row -> row.save /= Saved) |> List.map .food

        logs : List CardLog
        logs =
            card.logs |> List.filter (\row -> row.save /= Saved) |> List.map .log
    in
    if List.isEmpty foods && List.isEmpty logs then
        Nothing

    else
        Just { foods = foods, logs = logs }


isSending : Model -> Bool
isSending model =
    case model.request of
        Preparing _ ->
            True

        Sending _ ->
            True

        _ ->
            False


{-| The card must stay as it was sent or as it is being saved.
-}
canChangeCard : Model -> Bool
canChangeCard model =
    not (isSending model) && model.saving == Nothing


canSend : Model -> Bool
canSend model =
    canChangeCard model
        && (model.editor == Nothing)
        && not (Attachments.isBusy model.attachments)
        && not (Text.isBlank model.composer && Attachments.isEmpty model.attachments)


canRetry : ApiError -> Bool
canRetry error =
    case error of
        Client.BadStatus 401 _ _ ->
            False

        Client.BadStatus _ code _ ->
            code /= "chat_incomplete" && code /= "assistant_disabled" && not (refusesMessage error)

        _ ->
            True


{-| Errors about the message itself. Left in the chat, it would make every later
request fail too.
-}
refusesMessage : ApiError -> Bool
refusesMessage error =
    case error of
        Client.BadStatus status code _ ->
            (status == 413)
                || String.startsWith "photo" code
                || List.member code [ "too_many_photos", "invalid_chat", "unexpected_field" ]

        _ ->
            False


addMessage : MessageKind -> String -> Model -> Model
addMessage kind text model =
    { model
        | messages =
            model.messages
                ++ [ { id = model.nextId
                     , kind = kind
                     , text = text
                     , photos = []
                     , barcode = Nothing
                     }
                   ]
        , nextId = model.nextId + 1
    }



-- UPDATE


type Msg
    = Entered
    | StatusLoaded (Result ApiError AssistantStatus)
    | RetryStatusClicked
    | ComposerChanged String
    | SendClicked
    | RetryClicked
    | CancelClicked
    | CtxReceived ChatCtx
    | ReplyReceived Int (Result ApiError ChatReply)
    | NewChatClicked
    | NewChatConfirmed
    | NewChatCancelled
    | AttachmentsMsg Attachments.Msg
    | RowExpansionToggled RowId
    | NutrientsLoaded (Result ApiError NutrientListResponse)
    | RowClicked RowId
    | RowRetryClicked RowId
    | SaveAllClicked
    | FoodSaved Int (Result ApiError CreateFoodResponse)
    | LogSaved Int (Result ApiError FoodLog)
    | EditorMsg Editor.Msg
    | ScrollCompleted


type OutMsg
    = NoOp
    | RequestStatus
    | RequestChatCtx
    | RequestReply Int ChatRequest
    | CancelReply
    | RequestCreateFood Int CreateFoodRequest
    | RequestUpdateFood Int String CreateFoodRequest
    | RequestNutrients
    | AttachmentsRequest Attachments.OutMsg
    | RequestProductLog Int CreateLogRequest
    | RequestAdHocLog Int CreateAdHocLogRequest
    | SessionExpired


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    case msg of
        Entered ->
            case model.status of
                StatusUnknown ->
                    ( { model | status = StatusLoading }, Cmd.none, RequestStatus )

                StatusFailed _ ->
                    ( { model | status = StatusLoading }, Cmd.none, RequestStatus )

                _ ->
                    ( model, Cmd.none, NoOp )

        RetryStatusClicked ->
            ( { model | status = StatusLoading }, Cmd.none, RequestStatus )

        StatusLoaded (Ok status) ->
            ( { model
                | status =
                    if status.enabled then
                        Available { supportsImages = status.supportsImages }

                    else
                        Unavailable
              }
            , Cmd.none
            , NoOp
            )

        StatusLoaded (Err error) ->
            Client.failure
                { noOp = NoOp
                , sessionExpired = SessionExpired
                , applyError = \failure current -> { current | status = StatusFailed failure }
                }
                error
                model

        ComposerChanged text ->
            ( { model | composer = text, composerTooLong = False }, Cmd.none, NoOp )

        SendClicked ->
            sendComposer model

        RetryClicked ->
            case model.request of
                RequestFailed error ->
                    if canRetry error && canChangeCard model then
                        ( { model
                            | request = Preparing (lastUserMessage model)
                            , messages = askLast model
                          }
                        , Cmd.none
                        , RequestChatCtx
                        )

                    else
                        ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        CancelClicked ->
            case model.request of
                Preparing messageId ->
                    ( takeBack messageId model, Cmd.none, NoOp )

                Sending { messageId } ->
                    ( takeBack messageId model, Cmd.none, CancelReply )

                _ ->
                    ( model, Cmd.none, NoOp )

        CtxReceived ctx ->
            case model.request of
                Preparing messageId ->
                    sendTurns ctx messageId model

                _ ->
                    ( model, Cmd.none, NoOp )

        ReplyReceived ticket result ->
            case model.request of
                Sending current ->
                    if current.ticket == ticket then
                        applyReply result model

                    else
                        ( model, Cmd.none, NoOp )

                _ ->
                    ( model, Cmd.none, NoOp )

        NewChatClicked ->
            if model.saving /= Nothing then
                ( model, Cmd.none, NoOp )

            else if hasUnsavedRows model then
                ( { model | confirmingNewChat = True }, Cmd.none, NoOp )

            else
                startNewChat model

        NewChatConfirmed ->
            startNewChat model

        NewChatCancelled ->
            ( { model | confirmingNewChat = False }, Cmd.none, NoOp )

        AttachmentsMsg attachmentsMsg ->
            let
                ( attachments, outMsg ) =
                    Attachments.update { sentPhotoCount = sentPhotoCount model }
                        attachmentsMsg
                        model.attachments
            in
            ( { model | attachments = attachments }, Cmd.none, AttachmentsRequest outMsg )

        RowExpansionToggled row ->
            ( { model
                | expanded =
                    if List.member row model.expanded then
                        List.filter ((/=) row) model.expanded

                    else
                        row :: model.expanded
              }
            , Cmd.none
            , NoOp
            )

        NutrientsLoaded result ->
            -- Without the list only adding a nutrient is unavailable.
            ( { model
                | nutrientCatalog =
                    Result.map .items result |> Result.withDefault model.nutrientCatalog
              }
            , Cmd.none
            , NoOp
            )

        RowClicked row ->
            if canChangeCard model then
                openEditor row model

            else
                ( model, Cmd.none, NoOp )

        RowRetryClicked row ->
            startSaving (foodFor row model ++ [ row ]) model

        SaveAllClicked ->
            startSaving
                (Maybe.map savableRows model.card |> Maybe.withDefault [])
                model

        FoodSaved ticket result ->
            rowSaved ticket
                (Result.map (\response -> productSaved response.id) result)
                model

        LogSaved ticket result ->
            rowSaved ticket (Result.map (\_ -> always identity) result) model

        EditorMsg editorMsg ->
            case model.editor of
                Just ( row, editor ) ->
                    let
                        ( nextEditor, outMsg ) =
                            Editor.update editorMsg editor
                    in
                    applyEditorOutMsg outMsg
                        row
                        { model | editor = Just ( row, nextEditor ) }

                Nothing ->
                    ( model, Cmd.none, NoOp )

        ScrollCompleted ->
            ( model, Cmd.none, NoOp )


scannerEventReceived : ScannerEvent -> Msg
scannerEventReceived =
    AttachmentsMsg << Attachments.ScannerEventReceived


{-| Something saved since the failed message left a note after it, and the server
answers the last turn.
-}
askLast : Model -> List Message
askLast model =
    let
        ( asked, others ) =
            List.partition (\message -> Just message.id == lastUserMessage model) model.messages
    in
    others ++ asked


lastUserMessage : Model -> Maybe Int
lastUserMessage model =
    model.messages
        |> List.filter (\message -> message.kind == FromUserMessage)
        |> List.reverse
        |> List.head
        |> Maybe.map .id



-- SENDING


sendComposer : Model -> ( Model, Cmd Msg, OutMsg )
sendComposer model =
    let
        text : String
        text =
            String.trim model.composer
    in
    if not (canSend model) then
        ( model, Cmd.none, NoOp )

    else if String.length text > AssistantChat.maximumMessageLength then
        ( { model | composerTooLong = True }, Cmd.none, NoOp )

    else
        ( { model
            | composer = ""
            , request = Preparing (Just model.nextId)
            , nextId = model.nextId + 1
            , attachments = Attachments.cleared model.attachments
            , messages =
                model.messages
                    ++ [ { id = model.nextId
                         , kind = FromUserMessage
                         , text = text
                         , photos = model.attachments.photos
                         , barcode = model.attachments.barcode
                         }
                       ]
          }
        , scrollToEnd
        , RequestChatCtx
        )


sendTurns : ChatCtx -> Maybe Int -> Model -> ( Model, Cmd Msg, OutMsg )
sendTurns ctx messageId model =
    let
        conversationId : String
        conversationId =
            Maybe.withDefault ctx.freshId model.conversationId

        ticket : Int
        ticket =
            model.nextId
    in
    ( { model
        | ctx = Just ctx
        , conversationId = Just conversationId
        , request = Sending { ticket = ticket, messageId = messageId }
        , nextId = ticket + 1
      }
    , Cmd.none
    , RequestReply ticket
        { conversationId = conversationId
        , turns = newestTurns model.messages
        , photos = sentPhotos model
        , today = ctx.today
        , localTime = ctx.localTime
        , country = ctx.country
        , card = Maybe.andThen unsavedCard model.card
        }
    )


{-| The newest turns the server accepts, starting with something the user said.
-}
newestTurns : List Message -> List ChatTurn
newestTurns messages =
    messages
        |> List.drop (List.length messages - AssistantChat.maximumTurns)
        |> dropLeadingReplies
        |> List.map
            (\message ->
                { speaker =
                    if isReply message then
                        Assistant

                    else
                        User
                , text =
                    String.left AssistantChat.maximumMessageLength
                        (if message.kind == SavedNote then
                            "Saved: " ++ message.text

                         else
                            message.text
                        )
                , photoCount = List.length message.photos
                , barcode = Maybe.map .code message.barcode
                }
            )


dropLeadingReplies : List Message -> List Message
dropLeadingReplies messages =
    case messages of
        first :: rest ->
            if isReply first then
                dropLeadingReplies rest

            else
                messages

        [] ->
            []


{-| Takes a message out of the chat so the user can change it and send it again.
-}
takeBack : Maybe Int -> Model -> Model
takeBack messageId model =
    let
        ( cancelled, kept ) =
            List.partition (\message -> Just message.id == messageId) model.messages
    in
    { model
        | request = Idle
        , messages = kept
        , composer =
            List.map .text cancelled
                ++ [ model.composer ]
                |> List.filter (not << Text.isBlank)
                |> String.join "\n"
        , attachments = List.foldl Attachments.restore model.attachments cancelled
    }


applyReply : Result ApiError ChatReply -> Model -> ( Model, Cmd Msg, OutMsg )
applyReply result model =
    case result of
        Ok reply ->
            ( addMessage (FromAssistant reply.webSearches)
                reply.message
                { model
                    | request = Idle
                    , card =
                        case reply.card of
                            Just card ->
                                cardFrom card |> Maybe.map (keepUncertain model.card)

                            Nothing ->
                                model.card
                    , expanded =
                        case reply.card of
                            Just card ->
                                List.filter (\row -> List.member row (cardRows card))
                                    model.expanded

                            Nothing ->
                                model.expanded
                }
            , -- A long card must not push the reply above it out of view.
              scrollTo (messageElementId model.nextId)
            , NoOp
            )

        Err error ->
            Client.failure
                { noOp = NoOp
                , sessionExpired = SessionExpired
                , applyError =
                    \failure sent ->
                        let
                            current : Model
                            current =
                                if refusesMessage failure then
                                    takeBack (sendingMessage sent) sent

                                else
                                    sent
                        in
                        { current
                            | request = RequestFailed failure
                            , status =
                                case failure of
                                    Client.BadStatus _ "assistant_disabled" _ ->
                                        Unavailable

                                    _ ->
                                        current.status
                        }
                }
                error
                model


cardRows : AssistantChat.Card -> List RowId
cardRows card =
    List.map (FoodRow << .id) card.foods ++ List.map (LogRow << .id) card.logs


sendingMessage : Model -> Maybe Int
sendingMessage model =
    case model.request of
        Sending { messageId } ->
            messageId

        _ ->
            Nothing


startNewChat : Model -> ( Model, Cmd Msg, OutMsg )
startNewChat model =
    let
        fresh : Model
        fresh =
            reset model
    in
    if model.saving /= Nothing then
        ( { model | confirmingNewChat = False }, Cmd.none, NoOp )

    else
        ( { fresh | status = model.status, nutrientCatalog = model.nutrientCatalog }
        , Cmd.none
        , if isSending model then
            CancelReply

          else
            NoOp
        )



-- EDITING


openEditor : RowId -> Model -> ( Model, Cmd Msg, OutMsg )
openEditor row model =
    let
        editor : Maybe Editor.Model
        editor =
            case row of
                FoodRow id ->
                    findFood id model
                        |> Maybe.andThen
                            (\found ->
                                if isEditable found.save then
                                    Just (Editor.initFood found.food)

                                else
                                    Nothing
                            )

                LogRow id ->
                    findLog id model
                        |> Maybe.andThen
                            (\found ->
                                if isEditable found.save then
                                    Just (Editor.initLog found.log)

                                else
                                    Nothing
                            )
    in
    case editor of
        Just opened ->
            ( { model | editor = Just ( row, opened ) }
            , scrollTo cardElementId
            , if List.isEmpty model.nutrientCatalog then
                RequestNutrients

              else
                NoOp
            )

        Nothing ->
            ( model, Cmd.none, NoOp )


applyEditorOutMsg : Editor.OutMsg -> RowId -> Model -> ( Model, Cmd Msg, OutMsg )
applyEditorOutMsg outMsg row model =
    let
        close : Model -> ( Model, Cmd Msg, OutMsg )
        close next =
            ( { next | editor = Nothing }, scrollTo cardElementId, NoOp )
    in
    case outMsg of
        Editor.NoOutMsg ->
            ( model, Cmd.none, NoOp )

        Editor.Cancelled ->
            close model

        Editor.RemoveRequested ->
            close { model | card = Maybe.andThen (removeRow row) model.card }

        Editor.FoodEdited food ->
            close
                (mapCard
                    (\card ->
                        { foods =
                            List.map
                                (\current ->
                                    if current.food.id == food.id then
                                        { food = food, save = Unsaved }

                                    else
                                        current
                                )
                                card.foods
                        , logs = mapLogs (AssistantChat.followFood food) card.logs
                        }
                    )
                    model
                )

        Editor.LogEdited log ->
            close
                (mapCard
                    (\card ->
                        { card
                            | logs =
                                List.map
                                    (\current ->
                                        if LogRow current.log.id == row then
                                            { current | log = log, save = Unsaved }

                                        else
                                            current
                                    )
                                    card.logs
                        }
                    )
                    model
                )


removeRow : RowId -> Card -> Maybe Card
removeRow row card =
    let
        kept : Card
        kept =
            case row of
                FoodRow id ->
                    let
                        ( removed, others ) =
                            List.partition (\current -> current.food.id == id) card.foods
                    in
                    { foods = others
                    , logs =
                        List.foldl (\gone -> mapLogs (AssistantChat.revertLog gone.food))
                            card.logs
                            removed
                    }

                LogRow id ->
                    { card | logs = List.filter (\current -> current.log.id /= id) card.logs }
    in
    if rowCount kept == 0 then
        Nothing

    else
        Just kept


replaceNewFood : String -> CardItem -> CardLog -> CardLog
replaceNewFood foodId item log =
    if log.item == NewFoodItem foodId then
        { log | item = item }

    else
        log


mapLogs : (CardLog -> CardLog) -> List LogRowModel -> List LogRowModel
mapLogs change =
    List.map (\row -> { row | log = change row.log })


mapCard : (Card -> Card) -> Model -> Model
mapCard change model =
    { model | card = Maybe.map change model.card }


findFood : String -> Model -> Maybe FoodRowModel
findFood id model =
    model.card
        |> Maybe.andThen
            (\card -> card.foods |> List.filter (\row -> row.food.id == id) |> List.head)


findLog : String -> Model -> Maybe LogRowModel
findLog id model =
    model.card
        |> Maybe.andThen (\card -> card.logs |> List.filter (\row -> row.log.id == id) |> List.head)



-- SAVING


{-| The unsaved new food a log needs before it can be saved.
-}
foodFor : RowId -> Model -> List RowId
foodFor row model =
    case row of
        LogRow id ->
            case findLog id model |> Maybe.map (.log >> .item) of
                Just (NewFoodItem foodId) ->
                    [ FoodRow foodId ]

                _ ->
                    []

        FoodRow _ ->
            []


startSaving : List RowId -> Model -> ( Model, Cmd Msg, OutMsg )
startSaving rows model =
    if canChangeCard model && model.editor == Nothing then
        saveNext { model | saveQueue = rows }

    else
        ( model, Cmd.none, NoOp )


{-| Saves one row at a time, so a failure leaves the rows around it alone.
-}
saveNext : Model -> ( Model, Cmd Msg, OutMsg )
saveNext model =
    case model.saveQueue of
        [] ->
            ( finishSaving model, Cmd.none, NoOp )

        row :: rest ->
            let
                next : Model
                next =
                    { model | saveQueue = rest }
            in
            case saveRequest row model of
                Nothing ->
                    saveNext next

                Just (Err problem) ->
                    saveNext (setSave row (SaveFailed problem) next)

                Just (Ok toOutMsg) ->
                    ( setSave row
                        Saving
                        { next
                            | saving = Just { ticket = model.nextId, row = row }
                            , nextId = model.nextId + 1
                        }
                    , Cmd.none
                    , toOutMsg model.nextId
                    )


{-| Nothing when the row is gone or already saved.
-}
saveRequest : RowId -> Model -> Maybe (Result SaveProblem (Int -> OutMsg))
saveRequest row model =
    case row of
        FoodRow id ->
            findFood id model
                |> onlyEditable
                |> Maybe.map
                    (\found ->
                        createFoodRequest found.food
                            |> Result.fromMaybe InvalidFood
                            |> Result.map
                                (\request ticket ->
                                    case found.food.edits of
                                        Just edit ->
                                            RequestUpdateFood ticket edit.foodId request

                                        Nothing ->
                                            RequestCreateFood ticket request
                                )
                    )

        LogRow id ->
            findLog id model
                |> onlyEditable
                |> Maybe.map
                    (\found -> logRequest (Maybe.map .timezone model.ctx) found.log)


onlyEditable : Maybe { row | save : RowSave } -> Maybe { row | save : RowSave }
onlyEditable =
    Maybe.andThen
        (\row ->
            if isEditable row.save then
                Just row

            else
                Nothing
        )


createFoodRequest : CardFood -> Maybe CreateFoodRequest
createFoodRequest food =
    let
        parsed : (Float -> a) -> String -> Result () a
        parsed toValue raw =
            AssistantChat.parseAmount raw |> Maybe.map toValue |> Result.fromMaybe ()
    in
    Result.map2
        (\nutrients servings ->
            { name = food.draft.name
            , brand = food.draft.brand
            , categories = food.draft.categories
            , defaultQuantity = food.draft.defaultQuantity
            , defaultUnit = food.draft.defaultUnit
            , nutrients = nutrients
            , servings = servings
            , sourceUrl = food.source.sourceUrl
            , barcode = food.draft.barcode
            , expectedUpdatedAt = Maybe.map .updatedAt food.edits
            }
        )
        (food.draft.nutrients
            |> List.map
                (\nutrient ->
                    parsed (\amount -> { code = nutrient.code, amountPer100g = amount })
                        nutrient.amountPer100g
                )
            |> ListExtra.combineErrors
        )
        (food.draft.servings
            |> List.map
                (\serving ->
                    parsed (\grams -> { unit = serving.unit, gramsPerUnit = grams })
                        serving.gramsPerUnit
                )
            |> ListExtra.combineErrors
        )
        |> Result.toMaybe


logRequest : Maybe String -> CardLog -> Result SaveProblem (Int -> OutMsg)
logRequest timezone log =
    let
        saved : ItemType -> String -> Int -> OutMsg
        saved itemType id ticket =
            RequestProductLog ticket
                { logDate = log.logDate
                , deviceTimezone = timezone
                , mealSlot = log.mealSlot
                , item = { itemType = itemType, id = id }
                , quantity = log.quantity
                , notes = Nothing
                }
    in
    case log.item of
        ProductItem id ->
            Ok (saved Product id)

        MealItem id ->
            Ok (saved Meal id)

        NewFoodItem _ ->
            Err FoodNotSavedYet

        OneOffItem ->
            Ok
                (\ticket ->
                    RequestAdHocLog ticket
                        { logDate = log.logDate
                        , deviceTimezone = timezone
                        , mealSlot = log.mealSlot
                        , name = log.name
                        , brand = log.brand
                        , quantity = log.quantity
                        , nutrients = log.nutrients
                        , notes = Nothing
                        }
                )


rowSaved : Int -> Result ApiError (RowId -> Card -> Card) -> Model -> ( Model, Cmd Msg, OutMsg )
rowSaved ticket result model =
    case model.saving of
        Just saving ->
            if saving.ticket /= ticket then
                ( model, Cmd.none, NoOp )

            else
                case result of
                    Ok applySaved ->
                        { model | savedNames = rowName saving.row model :: model.savedNames }
                            |> setSave saving.row Saved
                            |> mapCard (applySaved saving.row)
                            |> saveNext

                    Err error ->
                        if Client.isUnauthorized error then
                            ( model
                                |> setSave saving.row (SaveFailed (SaveRejected error))
                                |> finishSaving
                            , Cmd.none
                            , SessionExpired
                            )

                        else
                            model
                                |> setSave saving.row
                                    (if mayHaveSaved error then
                                        Uncertain error

                                     else
                                        SaveFailed (saveProblem error)
                                    )
                                |> saveNext

        Nothing ->
            ( model, Cmd.none, NoOp )


{-| Logs of a new food point at the saved product from here on.
-}
productSaved : String -> RowId -> Card -> Card
productSaved productId row card =
    case row of
        FoodRow foodId ->
            { card | logs = mapLogs (replaceNewFood foodId (ProductItem productId)) card.logs }

        LogRow _ ->
            card


saveProblem : ApiError -> SaveProblem
saveProblem error =
    case error of
        Client.BadStatus 409 _ _ ->
            FoodChangedElsewhere

        _ ->
            SaveRejected error


mayHaveSaved : ApiError -> Bool
mayHaveSaved error =
    case error of
        Client.BadUrl ->
            False

        Client.Timeout ->
            True

        Client.NetworkError ->
            True

        Client.BadBody ->
            True

        Client.BadStatus status _ _ ->
            status == 408 || status >= 500

        Client.RateLimited _ ->
            False


rowName : RowId -> Model -> String
rowName row model =
    (case row of
        FoodRow id ->
            findFood id model |> Maybe.map (.food >> .draft >> .name)

        LogRow id ->
            findLog id model |> Maybe.map (.log >> .name)
    )
        |> Maybe.withDefault ""


finishSaving : Model -> Model
finishSaving model =
    let
        finished : Model
        finished =
            { model | saving = Nothing, saveQueue = [], savedNames = [] }
    in
    if List.isEmpty model.savedNames then
        finished

    else
        addMessage SavedNote
            (model.savedNames |> List.reverse |> ListExtra.uniqueBy identity |> String.join ", ")
            finished


setSave : RowId -> RowSave -> Model -> Model
setSave row save =
    mapCard
        (\card ->
            case row of
                FoodRow id ->
                    { card
                        | foods =
                            List.map
                                (\current ->
                                    if current.food.id == id then
                                        { current | save = save }

                                    else
                                        current
                                )
                                card.foods
                    }

                LogRow id ->
                    { card
                        | logs =
                            List.map
                                (\current ->
                                    if current.log.id == id then
                                        { current | save = save }

                                    else
                                        current
                                )
                                card.logs
                    }
        )



-- SCROLLING


cardElementId : String
cardElementId =
    "assistant-chat-card"


messageElementId : Int -> String
messageElementId id =
    "assistant-chat-message-" ++ String.fromInt id


endElementId : String
endElementId =
    "assistant-chat-end"


{-| The page is one pane, so the document scrolls. The element is missing when
the user has gone to another page, and then nothing moves.
-}
scrollTo : String -> Cmd Msg
scrollTo id =
    Browser.Dom.getElement id
        |> Task.andThen
            (\found ->
                Browser.Dom.setViewport 0 (found.element.y - toFloat DesignTokens.space16)
            )
        |> Task.attempt (\_ -> ScrollCompleted)


scrollToEnd : Cmd Msg
scrollToEnd =
    Browser.Dom.getElement endElementId
        |> Task.andThen (\found -> Browser.Dom.setViewport 0 found.scene.height)
        |> Task.attempt (\_ -> ScrollCompleted)



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    Element.column
        [ Element.centerX
        , Element.width (Element.fill |> Element.maximum chatWidth)
        , Element.height Element.fill
        , Element.spacing DesignTokens.space16
        , UiCommon.testId "assistant-chat"
        ]
        (headerView env model
            :: (case model.status of
                    StatusUnknown ->
                        [ loadingView env ]

                    StatusLoading ->
                        [ loadingView env ]

                    StatusFailed error ->
                        [ Feedback.errorRetry env.theme
                            env.language
                            env.device
                            { message = Client.displayError env.language error
                            , pose = ApiProblem.pose error
                            , title = ApiProblem.title env.language error
                            , onRetry = RetryStatusClicked
                            }
                        ]

                    Unavailable ->
                        [ Feedback.statePanel env.theme
                            env.language
                            { pose = Ringo.Empty
                            , title = TidChatUnavailableTitle
                            , body = TidChatUnavailableBody
                            , action = Nothing
                            }
                        ]

                    Available _ ->
                        conversationView env model
               )
        )


{-| A comfortable line length for reading a chat.
-}
chatWidth : Int
chatWidth =
    720


headerView : Env -> Model -> Element Msg
headerView env model =
    let
        newChat : List (Element Msg)
        newChat =
            if List.isEmpty model.messages then
                []

            else
                [ button env
                    Button.Ghost
                    { label = I18n.t env.language TidChatNew, onPress = NewChatClicked }
                    (model.saving == Nothing)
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


loadingView : Env -> Element Msg
loadingView env =
    Skeleton.busy { label = I18n.t env.language TidCommonLoading }
        [ Surface.card env.theme
            (List.repeat 3
                (Skeleton.paragraphLine env.theme
                    { size = Typography.sizeBody, width = Element.fill }
                )
            )
        ]


conversationView : Env -> Model -> List (Element Msg)
conversationView env model =
    [ if List.isEmpty model.messages then
        Feedback.statePanel env.theme
            env.language
            { pose = Ringo.Idle
            , title = TidChatIntroTitle
            , body = TidChatIntroBody
            , action = Nothing
            }

      else
        Element.column
            [ Element.width Element.fill
            , Element.spacing DesignTokens.space16
            , Element.htmlAttribute (Html.Attributes.attribute "aria-live" "polite")
            ]
            (List.map (messageView env) model.messages)
    , Element.el [ Element.width Element.fill, elementId cardElementId ]
        (case ( model.editor, model.card ) of
            ( Just ( _, editor ), _ ) ->
                Element.map EditorMsg (Editor.view env model.nutrientCatalog editor)

            ( Nothing, Just card ) ->
                cardView env model card

            ( Nothing, Nothing ) ->
                Element.none
        )
    , if isWaitingForPhotos model then
        Element.el [ UiCommon.testId "chat-photo-prompt" ]
            (Element.map AttachmentsMsg
                (Attachments.photoButton env (attachmentLimits model) model.attachments)
            )

      else
        Element.none
    , requestView env model
    , Element.el [ elementId endElementId ] Element.none
    , if model.editor == Nothing then
        composerView env model

      else
        Element.none
    ]


elementId : String -> Element.Attribute msg
elementId id =
    Element.htmlAttribute (Html.Attributes.id id)


modalView : Env -> Model -> Maybe (Element Msg)
modalView env model =
    if model.confirmingNewChat then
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
                          , onPress = NewChatCancelled
                          , tone = Button.Ghost
                          }
                        , { label = I18n.t env.language TidChatNew
                          , onPress = NewChatConfirmed
                          , tone = Button.Destructive
                          }
                        ]
                , onBackgroundPress = Just NewChatCancelled
                }
            )

    else
        Attachments.modalView env model.attachments |> Maybe.map (Element.map AttachmentsMsg)



-- MESSAGES


messageView : Env -> Message -> Element Msg
messageView env message =
    case message.kind of
        FromUserMessage ->
            Element.column
                [ Element.alignRight
                , Element.width (Element.shrink |> Element.maximum bubbleWidth)
                , Element.spacing DesignTokens.space8
                , elementId (messageElementId message.id)
                , UiCommon.testId "chat-user-message"
                ]
                (sentPhotosView env message.photos ++ sentTextView env message)

        FromAssistant searches ->
            Element.column
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space8
                , elementId (messageElementId message.id)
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

        SavedNote ->
            Element.paragraph
                [ Element.width Element.fill
                , Element.padding DesignTokens.space12
                , Background.color env.theme.successBg
                , Font.color env.theme.successFg
                , Border.rounded DesignTokens.radiusControl
                , UiCommon.testId "chat-saved-note"
                ]
                [ Element.text (I18n.t env.language (TidChatSavedNote message.text)) ]


sentPhotosView : Env -> List Photo -> List (Element Msg)
sentPhotosView env photos =
    if List.isEmpty photos then
        []

    else
        [ Element.wrappedRow [ Element.alignRight, Element.spacing DesignTokens.space8 ]
            (List.map (Attachments.thumbnail (I18n.t env.language TidChatPhoto)) photos)
        ]


sentTextView : Env -> Message -> List (Element Msg)
sentTextView env message =
    let
        barcode : List (Element Msg)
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

        text : List (Element Msg)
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


requestView : Env -> Model -> Element Msg
requestView env model =
    case model.request of
        RequestFailed error ->
            Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                [ Feedback.errorBanner env.theme (requestErrorMessage env.language error)
                , if canRetry error then
                    button env
                        Button.Ghost
                        { label = I18n.t env.language TidUiRetry, onPress = RetryClicked }
                        (canChangeCard model)

                  else
                    Element.none
                ]

        Idle ->
            Element.none

        _ ->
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
                    { label = I18n.t env.language TidCommonCancel, onPress = CancelClicked }
                    True
                ]


requestErrorMessage : Language -> ApiError -> String
requestErrorMessage language error =
    case error of
        Client.BadStatus _ "chat_incomplete" _ ->
            I18n.t language TidChatIncomplete

        Client.BadStatus _ "chat_timed_out" _ ->
            I18n.t language TidAssistantTimeout

        Client.Timeout ->
            I18n.t language TidAssistantTimeout

        Client.NetworkError ->
            I18n.t language TidAssistantNetworkError

        Client.RateLimited maybeSeconds ->
            case maybeSeconds of
                Just seconds ->
                    I18n.t language (TidAssistantRateLimitedRetry (String.fromInt seconds))

                Nothing ->
                    I18n.t language TidAssistantBusy

        _ ->
            Client.displayError language error


button :
    Env
    -> Button.ButtonTone
    -> { label : String, onPress : Msg }
    -> Bool
    -> Element Msg
button env tone config enabled =
    Button.textButton env.device
        env.theme
        { tone = tone
        , width = Button.ContentWidth
        , label = config.label
        , onPress = config.onPress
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



-- CARD


cardView : Env -> Model -> Card -> Element Msg
cardView env model card =
    Element.el [ Element.width Element.fill, UiCommon.testId "chat-card" ]
        (Surface.card env.theme
            (List.concatMap
                (\group ->
                    groupTitle env (I18n.t env.language group.title)
                        :: List.map (foodRowView env model) group.rows
                )
                (foodGroups card.foods)
                ++ List.concatMap
                    (\group ->
                        groupTitle env (logGroupTitle env model group)
                            :: List.map (logRowView env model) group.rows
                    )
                    (logGroups card.logs)
                ++ [ Surface.hairline env.theme, cardFooter env model card ]
            )
        )


foodGroups : List FoodRowModel -> List { title : TranslationId, rows : List FoodRowModel }
foodGroups rows =
    let
        isCopy : FoodRowModel -> Bool
        isCopy row =
            row.food.source.origin == CopiedFood

        ( edited, others ) =
            List.partition (\row -> row.food.edits /= Nothing) rows

        ( copied, new ) =
            List.partition isCopy others
    in
    [ { title = TidChatEditedFood, rows = edited }
    , { title = TidChatCopiedFood, rows = copied }
    , { title = TidChatNewFood, rows = new }
    ]
        |> List.filter (\group -> not (List.isEmpty group.rows))


groupTitle : Env -> String -> Element msg
groupTitle env title =
    Element.el [ Region.heading 2 ] (Typography.eyebrow env.theme (String.toUpper title))


type alias LogGroup =
    { date : LocalDate, slot : Maybe MealSlot, rows : List LogRowModel }


logGroups : List LogRowModel -> List LogGroup
logGroups rows =
    case rows of
        [] ->
            []

        first :: _ ->
            let
                ( same, others ) =
                    List.partition
                        (\row ->
                            LocalDate.equals row.log.logDate first.log.logDate
                                && (row.log.mealSlot == first.log.mealSlot)
                        )
                        rows
            in
            { date = first.log.logDate, slot = first.log.mealSlot, rows = same }
                :: logGroups others


logGroupTitle : Env -> Model -> LogGroup -> String
logGroupTitle env model group =
    let
        day : String
        day =
            if Maybe.map .today model.ctx == Just group.date then
                I18n.t env.language TidDiaryToday

            else
                LocalDate.display env.language group.date
    in
    case group.slot of
        Just slot ->
            MealSlot.label env.language slot ++ " · " ++ day

        Nothing ->
            day


foodRowView : Env -> Model -> FoodRowModel -> Element Msg
foodRowView env model row =
    let
        kcal : String
        kcal =
            row.food.draft.nutrients
                |> List.filter (\nutrient -> nutrient.code == "ENERGY_KCAL")
                |> List.head
                |> Maybe.andThen (.amountPer100g >> AssistantChat.parseAmount)
                |> Maybe.map (kcalText env.language)
                |> Maybe.withDefault "—"
    in
    rowView env
        model
        { id = FoodRow row.food.id
        , save = row.save
        , name = row.food.draft.name
        , brand = row.food.draft.brand
        , note = Just (originText env.language row.food.source.origin)
        , kcal = kcal
        , quantity = I18n.t env.language TidChatPer100g
        , changes =
            if row.food.edits == Nothing then
                Nothing

            else
                Just (AssistantChat.changes row.food)
        , nutrients =
            List.map
                (\nutrient ->
                    { code = nutrient.code
                    , amount = nutrient.amountPer100g
                    , unit = AssistantChat.nutrientUnit nutrient.code
                    }
                )
                row.food.draft.nutrients
        , details = foodDetails env.language row.food.draft
        , assumptions = row.food.assumptions
        , extras =
            changedSinceFound env row.food
                ++ List.map
                    (Feedback.warningBanner env.theme << warningText env.language)
                    row.food.source.warnings
                ++ (case row.food.source.origin of
                        FoundOnline page ->
                            [ UiPage.externalLink env.theme
                                { url = page.url
                                , label = I18n.t env.language TidChatOpenPage
                                }
                            ]

                        _ ->
                            []
                   )
        }


{-| Names the numbers that no longer come from the web page the row links to.
-}
changedSinceFound : Env -> CardFood -> List (Element Msg)
changedSinceFound env food =
    case ( food.source.origin, food.changedCodes ) of
        ( FoundOnline _, _ :: _ ) ->
            [ Typography.mutedCaptionParagraph env.theme
                (I18n.t env.language
                    (TidChatChangedSinceFound
                        (food.changedCodes
                            |> List.map (View.Nutrients.nutrientLabel env.language)
                            |> String.join ", "
                        )
                    )
                )
            ]

        _ ->
            []


logRowView : Env -> Model -> LogRowModel -> Element Msg
logRowView env model row =
    rowView env
        model
        { id = LogRow row.log.id
        , save = row.save
        , name = row.log.name
        , brand = row.log.brand
        , note =
            case row.log.item of
                NewFoodItem foodId ->
                    Just
                        (I18n.t env.language
                            (case findFood foodId model |> Maybe.andThen (.food >> .edits) of
                                Just _ ->
                                    TidChatEditedFood

                                Nothing ->
                                    TidChatNewFood
                            )
                        )

                OneOffItem ->
                    Just (I18n.t env.language TidChatEstimate)

                _ ->
                    Nothing
        , kcal = kcalText env.language (AssistantChat.energyKcal row.log.nutrients)
        , quantity = Nutrition.displayQuantityText row.log.quantity
        , changes = Nothing
        , nutrients = row.log.nutrients
        , details = []
        , assumptions = row.log.assumptions
        , extras = []
        }


rowView :
    Env
    -> Model
    ->
        { id : RowId
        , save : RowSave
        , name : String
        , brand : Maybe String
        , note : Maybe String
        , kcal : String
        , quantity : String
        , changes : Maybe (List FoodChange)
        , nutrients : List Nutrition.NutrientAmount
        , details : List ( String, String )
        , assumptions : List String
        , extras : List (Element Msg)
        }
    -> Element Msg
rowView env model config =
    let
        content : Element Msg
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
                    (Typography.wrappedListItemTitle env.theme config.name
                        :: List.map (Typography.mutedCaptionParagraph env.theme)
                            (List.filterMap identity [ config.brand, config.note ])
                    )
                , Element.column [ Element.alignTop, Element.spacing DesignTokens.space4 ]
                    [ Element.el
                        (Element.alignRight
                            :: Font.semiBold
                            :: Typography.numeral Typography.sizeBody
                        )
                        (Element.text config.kcal)
                    , Element.el [ Element.alignRight ]
                        (Typography.mutedCaption env.theme config.quantity)
                    ]
                ]
    in
    Element.column
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , UiCommon.testId (rowTestId config.id)
        ]
        ((if canChangeCard model && isEditable config.save then
            Input.button
                [ Element.width Element.fill
                , UiCommon.uiClass "ui-motion ui-pressable"
                , UiCommon.testId "chat-row-button"
                ]
                { onPress = Just (RowClicked config.id), label = content }

          else
            content
         )
            :: (Maybe.map (changesView env) config.changes |> Maybe.withDefault [])
            ++ nutritionView env (List.member config.id model.expanded) config
            ++ (if List.isEmpty config.assumptions then
                    []

                else
                    [ Feedback.warningBanner env.theme (String.join " " config.assumptions) ]
               )
            ++ config.extras
            ++ rowSaveView env model config.id config.save
        )


foodDetails : Language -> FoodDraft -> List ( String, String )
foodDetails language draft =
    let
        portion : Maybe ( String, String )
        portion =
            Maybe.map2
                (\amount unit ->
                    ( I18n.t language TidFoodEditorDefaultPortion
                    , shownAmount amount ++ " " ++ unit
                    )
                )
                draft.defaultQuantity
                draft.defaultUnit

        categories : Maybe ( String, String )
        categories =
            if List.isEmpty draft.categories then
                Nothing

            else
                Just
                    ( I18n.t language TidFoodEditorCategories
                    , String.join ", " draft.categories
                    )

        servings : List ( String, String )
        servings =
            List.map
                (\serving -> ( "1 " ++ serving.unit, shownAmount serving.gramsPerUnit ++ " g" ))
                draft.servings
    in
    List.filterMap identity [ portion ]
        ++ servings
        ++ List.filterMap identity
            [ categories
            , Maybe.map (Tuple.pair (I18n.t language TidChatBarcode)) draft.barcode
            ]


shownAmount : String -> String
shownAmount raw =
    AssistantChat.parseAmount raw |> Maybe.map (Number.toFixedTrimmed 2) |> Maybe.withDefault raw


{-| Old and new values of a saved food the card would change.
-}
changesView : Env -> List FoodChange -> List (Element Msg)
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


changeView : Env -> FoodChange -> Element Msg
changeView env change =
    let
        label : String
        label =
            changeLabel env.language change.label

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
            [ Element.text label ]
        , Element.el [ Font.strike, Font.color env.theme.muted ] (Element.text before)
        , Element.el [ Font.color env.theme.muted ] (Element.text "→")
        , Element.el [ Font.semiBold ] (Element.text after)
        ]


changeLabel : Language -> FoodChangeLabel -> String
changeLabel language label =
    case label of
        NameChange ->
            I18n.t language TidFoodEditorName

        BrandChange ->
            I18n.t language TidFoodEditorBrand

        CategoriesChange ->
            I18n.t language TidFoodEditorCategories

        BarcodeChange ->
            I18n.t language TidChatBarcode

        PortionChange ->
            I18n.t language TidFoodEditorDefaultPortion

        NutrientChange code ->
            View.Nutrients.nutrientLabel language code

        ServingChange unit ->
            "1 " ++ unit


{-| Protein, carbs and fat in one line, and every nutrient once opened.
-}
nutritionView :
    Env
    -> Bool
    ->
        { row
            | id : RowId
            , nutrients : List Nutrition.NutrientAmount
            , details : List ( String, String )
        }
    -> List (Element Msg)
nutritionView env isExpanded config =
    let
        macro : TranslationId -> String -> Element Msg
        macro letter code =
            Element.el (Typography.numeral Typography.sizeCaption)
                (Element.text
                    (I18n.t env.language letter
                        ++ " "
                        ++ (Nutrition.summaryValue code config.nutrients
                                |> Maybe.map (.amount >> shownAmount)
                                |> Maybe.withDefault "—"
                           )
                        ++ " g"
                    )
                )

        toggle : Element Msg
        toggle =
            Input.button
                [ Element.width Element.fill
                , Element.height (Element.minimum DesignTokens.minimumTargetSize Element.shrink)
                , Font.color env.theme.muted
                , Typography.caption
                , UiCommon.uiClass "ui-motion ui-pressable"
                , UiCommon.testId (rowTestId config.id ++ "-nutrients")
                , Element.htmlAttribute
                    (Html.Attributes.attribute "aria-expanded"
                        (if isExpanded then
                            "true"

                         else
                            "false"
                        )
                    )
                ]
                { onPress = Just (RowExpansionToggled config.id)
                , label =
                    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                        [ macro TidChatMacroProtein "PROTEIN_G"
                        , macro TidChatMacroCarbs "CARBS_G"
                        , macro TidChatMacroFat "FAT_G"
                        , Element.row
                            [ Element.alignRight, Element.spacing DesignTokens.space4 ]
                            [ Element.text
                                (I18n.t env.language
                                    (if isExpanded then
                                        TidChatHideNutrients

                                     else
                                        TidChatAllNutrients
                                    )
                                )
                            , Icon.view
                                { icon =
                                    if isExpanded then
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
    if isExpanded then
        [ toggle
        , valueGrid env
            (List.map
                (\nutrient ->
                    ( View.Nutrients.nutrientLabel env.language nutrient.code
                    , shownAmount nutrient.amount ++ " " ++ nutrient.unit
                    )
                )
                config.nutrients
            )
        , detailLines env config.details
        ]

    else
        [ toggle ]


{-| One line each, because a food's categories can be long.
-}
detailLines : Env -> List ( String, String ) -> Element Msg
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
                (\( label, value ) ->
                    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space16 ]
                        [ Element.el [ Element.alignTop, Font.color env.theme.muted ]
                            (Element.text label)
                        , Element.paragraph [ Element.width Element.fill, Font.alignRight ]
                            [ Element.text value ]
                        ]
                )
                details
            )


valueGrid : Env -> List ( String, String ) -> Element Msg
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
        FoodRow id ->
            "chat-food-" ++ id

        LogRow id ->
            "chat-log-" ++ id


rowSaveView : Env -> Model -> RowId -> RowSave -> List (Element Msg)
rowSaveView env model row save =
    let
        retry : Element Msg
        retry =
            button env
                Button.Ghost
                { label = I18n.t env.language TidUiRetry, onPress = RowRetryClicked row }
                (canChangeCard model)
    in
    case save of
        Unsaved ->
            []

        Saving ->
            [ Typography.mutedCaption env.theme (I18n.t env.language TidCommonSaving) ]

        Saved ->
            [ Element.row [ Element.spacing DesignTokens.space4 ]
                [ Icon.view { icon = Icon.Check, size = 16, color = env.theme.successFg }
                , Element.el [ Typography.caption, Font.color env.theme.successFg ]
                    (Element.text (I18n.t env.language TidChatSaved))
                ]
            ]

        SaveFailed problem ->
            [ Feedback.errorBanner env.theme
                (I18n.t env.language (TidChatNotSaved (saveProblemText env.language problem)))
            , retry
            ]

        Uncertain error ->
            [ Feedback.warningBanner env.theme
                (I18n.t env.language
                    (TidChatMaybeSaved (Client.displayError env.language error))
                )
            , retry
            ]


saveProblemText : Language -> SaveProblem -> String
saveProblemText language problem =
    case problem of
        FoodNotSavedYet ->
            I18n.t language TidChatSaveFoodFirst

        InvalidFood ->
            I18n.t language TidChatErrorInvalidFood

        FoodChangedElsewhere ->
            I18n.t language TidChatFoodChanged

        SaveRejected error ->
            Client.displayError language error


originText : Language -> FoodOrigin -> String
originText language origin =
    case origin of
        FoundOnline page ->
            I18n.t language (TidChatFoundOnline page.host)

        FromUser ->
            I18n.t language TidChatFromYourMessage

        FromPhoto ->
            I18n.t language TidChatFromPhoto

        FromLibrary ->
            I18n.t language TidChatFromLibrary

        CopiedFood ->
            I18n.t language TidChatCopiedIntoLibrary

        Estimated ->
            I18n.t language TidChatEstimate


warningText : Language -> SourceWarning -> String
warningText language warning =
    I18n.t language
        (case warning of
            NameDiffers ->
                TidChatWarningNameDiffers

            AmbiguousColumn ->
                TidChatWarningAmbiguousColumn

            EnergyMismatch ->
                TidChatWarningEnergyMismatch

            ConvertedFromServing ->
                TidChatWarningConvertedFromServing

            BasisAssumed ->
                TidChatWarningBasisAssumed

            SourcesDisagree ->
                TidChatWarningSourcesDisagree

            FoundByBarcode ->
                TidChatWarningFoundByBarcode
        )


kcalText : Language -> Float -> String
kcalText language value =
    I18n.t language (TidDiaryKcal (Number.toFixed 0 value))


cardFooter : Env -> Model -> Card -> Element Msg
cardFooter env model card =
    let
        saved : Int
        saved =
            savedCount card

        total : Float
        total =
            card.logs |> List.map (.log >> .nutrients >> AssistantChat.energyKcal) |> List.sum

        label : TranslationId
        label =
            if rowCount card == 1 then
                TidCommonSave

            else if saved > 0 then
                TidChatSaveRest

            else
                TidChatSaveAll
    in
    Element.wrappedRow [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        [ Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space4 ]
            [ if List.isEmpty card.logs then
                Element.none

              else
                Element.el
                    ([ Font.semiBold, UiCommon.testId "chat-card-total" ]
                        ++ Typography.numeral Typography.sizeBody
                    )
                    (Element.text (kcalText env.language total))
            , Typography.mutedCaptionParagraph env.theme
                (if saved > 0 then
                    I18n.t env.language
                        (TidChatSavedCount (String.fromInt saved)
                            (String.fromInt (rowCount card))
                        )

                 else
                    I18n.t env.language TidChatEditHint
                )
            ]
        , if List.isEmpty (savableRows card) && model.saving == Nothing then
            Element.none

          else
            Button.textButtonWithAttributes env.device
                env.theme
                [ UiCommon.testId "chat-save-all" ]
                { tone = Button.Primary
                , width = Button.ContentWidth
                , label = I18n.t env.language label
                , onPress = SaveAllClicked
                , submitState =
                    Just
                        (if model.saving /= Nothing then
                            Button.Submitting

                         else if canChangeCard model then
                            Button.Idle

                         else
                            Button.Disabled
                        )
                , submittingLabel = Just (I18n.t env.language TidCommonSaving)
                , trailing = Nothing
                }
        ]



-- COMPOSER


attachmentLimits : Model -> Attachments.Limits
attachmentLimits model =
    { supportsImages = supportsImages model
    , sentPhotoCount = sentPhotoCount model
    , enabled = canChangeCard model
    }


composerView : Env -> Model -> Element Msg
composerView env model =
    let
        prompt : String
        prompt =
            I18n.t env.language
                (if List.isEmpty model.messages then
                    TidChatPromptFirst

                 else
                    TidChatPromptNext
                )

        menu : { button : Element Attachments.Msg, choices : Element Attachments.Msg }
        menu =
            Attachments.addMenu env (attachmentLimits model) model.attachments
    in
    Element.column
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
        ((if model.composerTooLong then
            Feedback.errorBanner env.theme
                (I18n.t env.language TidAssistantConversationMessageTooLong)

          else
            Element.none
         )
            :: List.map (Element.map AttachmentsMsg)
                (Attachments.trayView env { enabled = canChangeCard model } model.attachments
                    ++ [ menu.choices ]
                )
            ++ [ Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
                    [ Element.el [ Element.alignBottom ] (Element.map AttachmentsMsg menu.button)
                    , UiInput.composer env.theme
                        { label = prompt
                        , value = model.composer
                        , onChange = ComposerChanged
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
                                if canSend model then
                                    Just SendClicked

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
sendOnEnter : Element.Attribute Msg
sendOnEnter =
    Decode.map3 (\key shift composing -> key == "Enter" && not shift && not composing)
        (Decode.field "key" Decode.string)
        (Decode.field "shiftKey" Decode.bool)
        (Decode.field "isComposing" Decode.bool)
        |> Decode.andThen
            (\sends ->
                if sends then
                    Decode.succeed ( SendClicked, True )

                else
                    Decode.fail "not handled"
            )
        |> Html.Events.preventDefaultOn "keydown"
        |> Element.htmlAttribute

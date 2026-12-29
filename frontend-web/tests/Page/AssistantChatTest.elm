module Page.AssistantChatTest exposing (tests)

import Api.Client as Client
import Component.ChatAttachments as Attachments
import Component.ChatRowEditor as Editor
import Data.AssistantChat exposing (Card, CardItem(..), CardLog, ChatCtx, ChatReply, FoodOrigin(..))
import Data.FoodLog as FoodLog exposing (FoodLog)
import Data.MealSlot exposing (MealSlot(..))
import Expect
import Json.Encode as Encode
import Page.AssistantChat as Chat
import Support.Fixtures as Fixtures
import Support.Story as Story
import Test exposing (Test, describe, test)


tests : Test
tests =
    describe "Page.AssistantChat"
        [ describe "saving"
            [ test "the new food is saved first, and its log then uses the saved food" <|
                \_ ->
                    proposed
                        |> step Chat.SaveAllClicked
                        |> thenSave (Ok ())
                        |> Story.finish
                            (\( _, outMsg ) ->
                                savedItem outMsg |> Expect.equal (Just "saved-food")
                            )
            , test "a finished save is noted once and told to the AI as the user's words" <|
                \_ ->
                    proposed
                        |> step Chat.SaveAllClicked
                        |> thenSave (Ok ())
                        |> thenSave (Ok ())
                        |> thenSave (Ok ())
                        |> say "Add tea"
                        |> Story.finish
                            (\( _, outMsg ) ->
                                sentRequest outMsg
                                    |> Maybe.map
                                        (\request -> ( List.length request.turns, request.card ))
                                    |> Expect.equal (Just ( 4, Nothing ))
                            )
            , test "a log that may have been saved is never sent again by Save all" <|
                \_ ->
                    proposed
                        |> step Chat.SaveAllClicked
                        |> thenSave (Ok ())
                        |> thenSave (Err Client.Timeout)
                        |> thenSave (Err (Client.BadStatus 422 "invalid" "No"))
                        |> step Chat.SaveAllClicked
                        |> Story.finish
                            (\( _, outMsg ) -> outMsg |> isOneOff |> Expect.equal True)
            , test "a reply that repeats the card doesn't make it send that log either" <|
                \_ ->
                    proposed
                        |> step Chat.SaveAllClicked
                        |> thenSave (Ok ())
                        |> thenSave (Err Client.Timeout)
                        |> thenSave (Ok ())
                        |> say "Add tea"
                        |> Story.bind updateChat
                            (\outMsg ->
                                replyTo
                                    { lateReply
                                        | card = sentRequest outMsg |> Maybe.andThen .card
                                    }
                                    outMsg
                                    |> Ok
                            )
                        |> step Chat.SaveAllClicked
                        |> Story.finish (\( _, outMsg ) -> outMsg |> Expect.equal Chat.NoOp)
            , test "a retry after saving still ends with the failed message" <|
                \_ ->
                    proposed
                        |> say "Now add tea"
                        |> Story.bind updateChat (failWith Client.Timeout)
                        |> step Chat.SaveAllClicked
                        |> thenSave (Ok ())
                        |> thenSave (Ok ())
                        |> thenSave (Ok ())
                        |> step Chat.RetryClicked
                        |> step (Chat.CtxReceived ctx)
                        |> Story.finish
                            (\( _, outMsg ) ->
                                sentRequest outMsg
                                    |> Maybe.map (.turns >> List.map .text >> List.drop 2)
                                    |> Expect.equal (Just [ "Saved: Dal, Samosa", "Now add tea" ])
                            )
            , test "only the row's own retry sends an uncertain log again" <|
                \_ ->
                    proposed
                        |> step Chat.SaveAllClicked
                        |> thenSave (Ok ())
                        |> thenSave (Err Client.Timeout)
                        |> thenSave (Ok ())
                        |> step (Chat.RowRetryClicked (Chat.LogRow "Dal"))
                        |> Story.finish
                            (\( _, outMsg ) ->
                                savedItem outMsg |> Expect.equal (Just "saved-food")
                            )
            , test "a log isn't sent while its new food can't be saved" <|
                \_ ->
                    proposed
                        |> step Chat.SaveAllClicked
                        |> thenSave (Err (Client.BadStatus 422 "invalid" "No"))
                        |> Story.finish
                            (\( _, outMsg ) -> outMsg |> isOneOff |> Expect.equal True)
            , test "retrying the log of an unsaved new food saves the food first" <|
                \_ ->
                    proposed
                        |> step Chat.SaveAllClicked
                        |> thenSave (Err (Client.BadStatus 422 "invalid" "No"))
                        |> thenSave (Ok ())
                        |> step (Chat.RowRetryClicked (Chat.LogRow "Dal"))
                        |> Story.finish (\( _, outMsg ) -> isFood outMsg |> Expect.equal True)
            , test "the food keeps the page its values came from" <|
                \_ ->
                    proposed
                        |> step Chat.SaveAllClicked
                        |> Story.finish
                            (\( _, outMsg ) ->
                                (case outMsg of
                                    Chat.RequestCreateFood _ request ->
                                        request.sourceUrl

                                    _ ->
                                        Nothing
                                )
                                    |> Expect.equal (Just "https://example.com/dal")
                            )
            , test "an edit is saved over the version the chat read, then logged" <|
                \_ ->
                    editing
                        |> step Chat.SaveAllClicked
                        |> Story.finish
                            (\( _, outMsg ) ->
                                (case outMsg of
                                    Chat.RequestUpdateFood _ foodId request ->
                                        Just ( foodId, request.expectedUpdatedAt )

                                    _ ->
                                        Nothing
                                )
                                    |> Expect.equal (Just ( "dal-1", Just readAt ))
                            )
            , test "the card can't be saved while a reply is on its way" <|
                \_ ->
                    proposed
                        |> say "Make it two bowls"
                        |> step Chat.SaveAllClicked
                        |> Story.finish (\( _, outMsg ) -> outMsg |> Expect.equal Chat.NoOp)
            ]
        , describe "editing"
            [ test "removing a new food keeps its log as a one-off" <|
                \_ ->
                    proposed
                        |> step (Chat.RowClicked (Chat.FoodRow "f1"))
                        |> step (Chat.EditorMsg Editor.RemoveClicked)
                        |> step Chat.SaveAllClicked
                        |> Story.finish (\( _, outMsg ) -> isOneOff outMsg |> Expect.equal True)
            ]
        , describe "attachments"
            [ test "a refused message goes back in front of what was typed since" <|
                \_ ->
                    ready
                        |> say "Long careful message"
                        |> Story.finish
                            (\( model, outMsg ) ->
                                Story.start ( model, outMsg )
                                    |> step (Chat.ComposerChanged "and")
                                    |> Story.bind updateChat
                                        (\_ ->
                                            failWith (Client.BadStatus 400 "photo_invalid" "No")
                                                outMsg
                                        )
                                    |> Story.finish
                                        (\( refused, _ ) ->
                                            refused.composer
                                                |> Expect.equal "Long careful message\nand"
                                        )
                            )
            , test "a barcode can be sent without words" <|
                \_ ->
                    ready
                        |> typeBarcode "89010 12345 678"
                        |> step Chat.SendClicked
                        |> step (Chat.CtxReceived ctx)
                        |> Story.finish
                            (\( _, outMsg ) ->
                                sentRequest outMsg
                                    |> Maybe.map
                                        (.turns >> List.map (\turn -> ( turn.text, turn.barcode )))
                                    |> Expect.equal (Just [ ( "", Just "8901012345678" ) ])
                            )
            , test "photos go with every later message until a new chat" <|
                \_ ->
                    ready
                        |> choosePhotos 2
                        |> say "This one"
                        |> Story.bind updateChat (Ok << replyTo lateReply)
                        |> say "Less salt"
                        |> Story.finish
                            (\( model, outMsg ) ->
                                ( sentRequest outMsg
                                    |> Maybe.map
                                        (\request ->
                                            ( List.length request.photos
                                            , List.map .photoCount request.turns
                                            )
                                        )
                                , Chat.photoPreviewUrls (Chat.reset model)
                                )
                                    |> Expect.equal ( Just ( 2, [ 2, 0, 0 ] ), [] )
                            )
            , test "a refused message comes back whole, and nothing of it stays in the chat" <|
                \_ ->
                    ready
                        |> choosePhotos 1
                        |> typeBarcode "8901012345678"
                        |> say "This one"
                        |> Story.bind updateChat
                            (\outMsg ->
                                case outMsg of
                                    Chat.RequestReply ticket _ ->
                                        Client.BadStatus 413 "payload_too_large" "Too large"
                                            |> Err
                                            |> Chat.ReplyReceived ticket
                                            |> Ok

                                    _ ->
                                        Err "No request was sent"
                            )
                        |> Story.finish
                            (\( model, _ ) ->
                                { messages = List.length model.messages
                                , text = model.composer
                                , photos = List.length model.attachments.photos
                                , barcode = Maybe.map .code model.attachments.barcode
                                }
                                    |> Expect.equal
                                        { messages = 0
                                        , text = "This one"
                                        , photos = 1
                                        , barcode = Just "8901012345678"
                                        }
                            )
            , test "more photos than a message holds are refused" <|
                \_ ->
                    ready
                        |> choosePhotos 5
                        |> Story.finish
                            (\( model, _ ) ->
                                List.length model.attachments.photos |> Expect.equal 0
                            )
            , test "leaving the page closes the camera" <|
                \_ ->
                    ready
                        |> step (Chat.AttachmentsMsg Attachments.ScanClicked)
                        |> Story.finish
                            (\( model, _ ) ->
                                ( Chat.isReadingBarcode model
                                , Chat.isReadingBarcode (Chat.leave model)
                                )
                                    |> Expect.equal ( True, False )
                            )
            ]
        , describe "sending"
            [ test "a cancelled message returns to the composer and ignores its late reply" <|
                \_ ->
                    let
                        ticket : Chat.OutMsg -> Int
                        ticket outMsg =
                            case outMsg of
                                Chat.RequestReply sent _ ->
                                    sent

                                _ ->
                                    -1
                    in
                    ready
                        |> say "Two rotis"
                        |> Story.finish
                            (\( sending, outMsg ) ->
                                Story.start ( sending, outMsg )
                                    |> step Chat.CancelClicked
                                    |> step (Chat.ReplyReceived (ticket outMsg) (Ok lateReply))
                                    |> Story.finish
                                        (\( model, _ ) ->
                                            ( model.composer, model.messages, model.card )
                                                |> Expect.equal ( "Two rotis", [], Nothing )
                                        )
                            )
            , test "a long chat sends its newest turns, starting with the user's" <|
                \_ ->
                    List.range 1 15
                        |> List.foldl
                            (\index journey ->
                                journey
                                    |> say ("Message " ++ String.fromInt index)
                                    |> Story.bind updateChat (Ok << replyTo lateReply)
                            )
                            ready
                        |> say "Last"
                        |> Story.finish
                            (\( _, outMsg ) ->
                                sentRequest outMsg
                                    |> Maybe.map (.turns >> List.length)
                                    |> Expect.equal (Just 19)
                            )
            , test "a reply without a card leaves the card alone" <|
                \_ ->
                    proposed
                        |> say "Thanks"
                        |> Story.bind updateChat (Ok << replyTo lateReply)
                        |> Story.finish
                            (\( model, _ ) -> model.card |> Expect.notEqual Nothing)
            , test "a reset chat ignores what was on its way before" <|
                \_ ->
                    ready
                        |> say "Two rotis"
                        |> Story.finish
                            (\( model, outMsg ) ->
                                Story.start ( Chat.reset model, outMsg )
                                    |> step (Chat.StatusLoaded status)
                                    |> step (replyTo lateReply outMsg)
                                    |> Story.finish
                                        (\( next, _ ) ->
                                            next.messages |> Expect.equal []
                                        )
                            )
            , test "a new chat over an unsaved card asks first" <|
                \_ ->
                    proposed
                        |> step Chat.NewChatClicked
                        |> Story.finish
                            (\( model, _ ) ->
                                ( model.confirmingNewChat, model.card == Nothing )
                                    |> Expect.equal ( True, False )
                            )
            ]
        ]



-- STORY PIPELINE


type alias Journey =
    Story.Journey Chat.Model Chat.OutMsg


updateChat : Chat.Msg -> Chat.Model -> ( Chat.Model, Chat.OutMsg )
updateChat =
    Story.ignoreCmd Chat.update


step : Chat.Msg -> Journey -> Journey
step =
    Story.step updateChat


say : String -> Journey -> Journey
say text journey =
    journey
        |> step (Chat.ComposerChanged text)
        |> step Chat.SendClicked
        |> step (Chat.CtxReceived ctx)


typeBarcode : String -> Journey -> Journey
typeBarcode code journey =
    journey
        |> step (Chat.AttachmentsMsg Attachments.TypeClicked)
        |> step (Chat.AttachmentsMsg (Attachments.EntryChanged code))
        |> step (Chat.AttachmentsMsg Attachments.EntrySubmitted)
        |> step
            (Chat.AttachmentsMsg
                (Attachments.ProductFound (String.filter Char.isDigit code)
                    (Err Client.NetworkError)
                )
            )


{-| Chooses photos, and answers as the browser does once they are small enough.
-}
choosePhotos : Int -> Journey -> Journey
choosePhotos count journey =
    journey
        |> step
            (Chat.AttachmentsMsg
                (Attachments.PhotosChosen { count = count, files = Encode.null })
            )
        |> Story.bind updateChat
            (\outMsg ->
                case outMsg of
                    Chat.AttachmentsRequest (Attachments.ShrinkPhotos { ticket }) ->
                        { ticket = ticket
                        , photos =
                            List.range 1 count
                                |> List.map
                                    (\index ->
                                        { file = Encode.null
                                        , url = "blob:" ++ String.fromInt index
                                        }
                                    )
                        , unreadable = 0
                        }
                            |> Attachments.PhotosShrunk
                            |> Chat.AttachmentsMsg
                            |> Ok

                    _ ->
                        Ok Chat.ScrollCompleted
            )


{-| Answers the save the page has just asked for.
-}
thenSave : Result Client.ApiError () -> Journey -> Journey
thenSave result =
    Story.bind updateChat
        (\outMsg ->
            case outMsg of
                Chat.RequestCreateFood ticket _ ->
                    Ok (Chat.FoodSaved ticket (Result.map (\_ -> { id = "saved-food" }) result))

                Chat.RequestUpdateFood ticket _ _ ->
                    Ok (Chat.FoodSaved ticket (Result.map (\_ -> { id = "dal-1" }) result))

                Chat.RequestProductLog ticket _ ->
                    Ok (Chat.LogSaved ticket (Result.map (\_ -> savedLog) result))

                Chat.RequestAdHocLog ticket _ ->
                    Ok (Chat.LogSaved ticket (Result.map (\_ -> savedLog) result))

                _ ->
                    Err "The page asked for no save"
        )


replyTo : ChatReply -> Chat.OutMsg -> Chat.Msg
replyTo reply outMsg =
    case outMsg of
        Chat.RequestReply ticket _ ->
            Chat.ReplyReceived ticket (Ok reply)

        _ ->
            Chat.ScrollCompleted


failWith : Client.ApiError -> Chat.OutMsg -> Result String Chat.Msg
failWith error outMsg =
    case outMsg of
        Chat.RequestReply ticket _ ->
            Ok (Chat.ReplyReceived ticket (Err error))

        _ ->
            Err "The page asked for no reply"


ready : Journey
ready =
    Story.start ( Chat.init, Chat.NoOp ) |> step (Chat.StatusLoaded status)


proposed : Journey
proposed =
    ready
        |> say "Dal and a samosa for lunch"
        |> Story.bind updateChat (Ok << replyTo { lateReply | card = Just card })


{-| The card's food changes a saved one.
-}
editing : Journey
editing =
    let
        edited : Data.AssistantChat.CardFood -> Data.AssistantChat.CardFood
        edited food =
            { food
                | edits =
                    Just { foodId = "dal-1", updatedAt = readAt, before = food.draft }
            }
    in
    ready
        |> say "Dal has 90 kcal"
        |> Story.bind updateChat
            (replyTo
                { lateReply | card = Just { card | foods = List.map edited card.foods } }
                >> Ok
            )


readAt : String
readAt =
    "2026-08-18T10:00:00.123456Z"



-- PROJECTIONS


savedItem : Chat.OutMsg -> Maybe String
savedItem outMsg =
    case outMsg of
        Chat.RequestProductLog _ request ->
            Just request.item.id

        _ ->
            Nothing


isOneOff : Chat.OutMsg -> Bool
isOneOff outMsg =
    case outMsg of
        Chat.RequestAdHocLog _ _ ->
            True

        _ ->
            False


isFood : Chat.OutMsg -> Bool
isFood outMsg =
    case outMsg of
        Chat.RequestCreateFood _ _ ->
            True

        _ ->
            False


sentRequest : Chat.OutMsg -> Maybe Data.AssistantChat.ChatRequest
sentRequest outMsg =
    case outMsg of
        Chat.RequestReply _ request ->
            Just request

        _ ->
            Nothing



-- FIXTURES


status : Result Client.ApiError { enabled : Bool, supportsImages : Bool }
status =
    Ok { enabled = True, supportsImages = True }


ctx : ChatCtx
ctx =
    { today = Fixtures.today
    , timezone = "Asia/Kolkata"
    , localTime = "13:05"
    , country = Just "IN"
    , freshId = "8a9d3a42-7a0f-4b3b-9a1e-0d2f5a7c1b11"
    }


lateReply : ChatReply
lateReply =
    { message = "Done.", card = Nothing, webSearches = [] }


card : Card
card =
    { foods =
        [ { id = "f1"
          , draft =
                { name = "Dal"
                , brand = Nothing
                , categories = []
                , defaultQuantity = Nothing
                , defaultUnit = Nothing
                , barcode = Nothing
                , nutrients = [ { code = "ENERGY_KCAL", amountPer100g = "90" } ]
                , servings = [ { unit = "bowl", gramsPerUnit = "200" } ]
                }
          , source =
                { raw = Encode.null
                , origin = FoundOnline { url = "https://example.com/dal", host = "example.com" }
                , sourceUrl = Just "https://example.com/dal"
                , warnings = []
                }
          , changedCodes = []
          , assumptions = []
          , edits = Nothing
          }
        ]
    , logs = [ cardLog "Dal" (NewFoodItem "f1") "bowl", cardLog "Samosa" OneOffItem "piece" ]
    }


cardLog : String -> CardItem -> String -> CardLog
cardLog name item unit =
    { id = name
    , logDate = Fixtures.today
    , mealSlot = Just Lunch
    , item = item
    , name = name
    , brand = Nothing
    , quantity = { amount = "1", unit = unit }
    , nutrients = [ { code = "ENERGY_KCAL", amount = "180", unit = "kcal" } ]
    , assumptions = []
    }


savedLog : FoodLog
savedLog =
    { id = "log-1"
    , logDate = Fixtures.today
    , deviceTimezone = Nothing
    , mealSlot = Just Lunch
    , item = FoodLog.ProductLogItem { id = "saved-food", name = "Dal", brand = Nothing }
    , quantity = { amount = "1", unit = "bowl" }
    , nutrients = []
    , notes = Nothing
    , updatedAt = "2026-08-18T10:00:00.123456Z"
    }

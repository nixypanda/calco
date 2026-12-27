module Page.AssistantChatTest exposing (tests)

import Api.Client as Client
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
            , test "only the row's own retry sends an uncertain log again" <|
                \_ ->
                    proposed
                        |> step Chat.SaveAllClicked
                        |> thenSave (Ok ())
                        |> thenSave (Err Client.Timeout)
                        |> thenSave (Ok ())
                        |> step (Chat.RowRetryClicked (Chat.LogRow 0))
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
                        |> step (Chat.RowRetryClicked (Chat.LogRow 0))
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


{-| Answers the save the page has just asked for.
-}
thenSave : Result Client.ApiError () -> Journey -> Journey
thenSave result =
    Story.bind updateChat
        (\outMsg ->
            case outMsg of
                Chat.RequestCreateFood ticket _ ->
                    Ok (Chat.FoodSaved ticket (Result.map (\_ -> { id = "saved-food" }) result))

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


ready : Journey
ready =
    Story.start ( Chat.init, Chat.NoOp ) |> step (Chat.StatusLoaded status)


proposed : Journey
proposed =
    ready
        |> say "Dal and a samosa for lunch"
        |> Story.bind updateChat (Ok << replyTo { lateReply | card = Just card })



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


status : Result Client.ApiError { enabled : Bool, supportsImages : Bool, supportsChat : Bool }
status =
    Ok { enabled = True, supportsImages = False, supportsChat = True }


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
                , nutrients = [ { code = "ENERGY_KCAL", amountPer100g = "90" } ]
                , servings = [ { unit = "bowl", gramsPerUnit = "200" } ]
                }
          , source =
                { raw = Encode.null
                , origin = FoundOnline { url = "https://example.com/dal", host = "example.com" }
                , sourceUrl = Just "https://example.com/dal"
                , warnings = []
                }
          }
        ]
    , logs = [ cardLog "Dal" (NewFoodItem "f1") "bowl", cardLog "Samosa" OneOffItem "piece" ]
    }


cardLog : String -> CardItem -> String -> CardLog
cardLog name item unit =
    { logDate = Fixtures.today
    , mealSlot = Just Lunch
    , item = item
    , name = name
    , brand = Nothing
    , quantity = { amount = "1", unit = unit }
    , nutrients = [ { code = "ENERGY_KCAL", amount = "180", unit = "kcal" } ]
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
    }

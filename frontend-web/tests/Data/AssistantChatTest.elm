module Data.AssistantChatTest exposing (tests)

import Data.AssistantChat as AssistantChat
    exposing
        ( CardFood
        , CardItem(..)
        , CardLog
        , ChatReply
        , ChatRequest
        , FoodOrigin(..)
        , SourceWarning(..)
        )
import Expect
import Json.Decode as Decode
import Json.Encode as Encode
import Support.Fixtures as Fixtures
import Test exposing (Test, describe, test)


tests : Test
tests =
    describe "Data.AssistantChat"
        [ test "a card goes back to the server as it came" <|
            \_ ->
                Result.map2 Tuple.pair
                    (Decode.decodeString AssistantChat.replyDecoder replyJson
                        |> Result.map
                            (\reply ->
                                AssistantChat.requestEncoder { request | card = reply.card }
                                    |> Encode.encode 0
                            )
                        |> Result.andThen
                            (Decode.decodeString (Decode.field "card" Decode.value))
                    )
                    (Decode.decodeString (Decode.field "card" Decode.value) replyJson)
                    |> Result.map (\( sent, received ) -> encoded sent == encoded received)
                    |> Expect.equal (Ok True)
        , test "a country the server doesn't know is left out" <|
            \_ ->
                List.map
                    (\country ->
                        AssistantChat.requestEncoder { request | country = Just country }
                            |> Decode.decodeValue
                                (Decode.field "country" (Decode.nullable Decode.string))
                    )
                    [ "IN", "BR" ]
                    |> Expect.equal [ Ok (Just "IN"), Ok Nothing ]
        , test "only an https page counts as found online" <|
            \_ ->
                List.map (originOf << sourceJson)
                    [ "https://www.example.com/dal"
                    , "http://example.com/dal"
                    , "javascript:alert(1)"
                    ]
                    |> Expect.equal
                        [ Just
                            (FoundOnline
                                { url = "https://www.example.com/dal", host = "example.com" }
                            )
                        , Just Estimated
                        , Just Estimated
                        ]
        , test "warnings this version doesn't know are skipped" <|
            \_ ->
                decodedFood replyJson
                    |> Maybe.map (.source >> .warnings)
                    |> Expect.equal (Just [ BasisAssumed ])
        , test "editing a food updates the portions that use it, and no others" <|
            \_ ->
                case decodedFood replyJson of
                    Just food ->
                        [ log (NewFoodItem food.id) "bowl"
                        , log (NewFoodItem "another") "bowl"
                        ]
                            |> List.map
                                (AssistantChat.followFood food
                                    >> (\followed -> ( followed.name, followed.nutrients ))
                                )
                            |> Expect.equal
                                [ ( "Dal"
                                  , [ { code = "ENERGY_KCAL", amount = "360", unit = "kcal" } ]
                                  )
                                , ( "Old name", [] )
                                ]

                    Nothing ->
                        Expect.fail "The reply has no food"
        ]


encoded : Encode.Value -> String
encoded =
    Encode.encode 0


originOf : String -> Maybe FoodOrigin
originOf =
    decodedFood >> Maybe.map (.source >> .origin)


decodedFood : String -> Maybe CardFood
decodedFood json =
    Decode.decodeString AssistantChat.replyDecoder json
        |> Result.toMaybe
        |> Maybe.andThen (\reply -> foods reply |> List.head)


foods : ChatReply -> List CardFood
foods reply =
    reply.card |> Maybe.map .foods |> Maybe.withDefault []


log : CardItem -> String -> CardLog
log item unit =
    { logDate = Fixtures.today
    , mealSlot = Nothing
    , item = item
    , name = "Old name"
    , brand = Nothing
    , quantity = { amount = "2", unit = unit }
    , nutrients = []
    }


request : ChatRequest
request =
    { conversationId = "8a9d3a42-7a0f-4b3b-9a1e-0d2f5a7c1b11"
    , turns = []
    , today = Fixtures.today
    , localTime = "13:05"
    , country = Nothing
    , card = Nothing
    }


replyJson : String
replyJson =
    sourceJson "https://www.example.com/dal"


sourceJson : String -> String
sourceJson url =
    """{"message":"Here is your lunch.","web_searches":["dal"],"card":{"foods":[{"id":"f1",
    "draft":{"name":"Dal","brand":null,"categories":[],"default_quantity":null,
    "default_unit":null,"nutrients":[{"code":"ENERGY_KCAL","amount_per_100g":"90"}],
    "servings":[{"unit":"bowl","grams_per_unit":"200"}]},
    "source":{"kind":"web","source_url":\""""
        ++ url
        ++ """","warnings":["basis_assumed","something_new"]}}],
    "logs":[{"log_date":"2026-08-18","meal_slot":"lunch",
    "item":{"type":"new_food","food_id":"f1"},"name":"Dal","brand":null,
    "quantity":{"amount":"1","unit":"bowl"},
    "nutrients":[{"code":"ENERGY_KCAL","amount":"180","unit":"kcal"}]}]}}"""

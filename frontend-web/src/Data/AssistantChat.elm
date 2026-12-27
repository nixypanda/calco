module Data.AssistantChat exposing
    ( Card
    , CardFood
    , CardItem(..)
    , CardLog
    , ChatCtx
    , ChatReply
    , ChatRequest
    , FoodOrigin(..)
    , FoodSource
    , RawChatCtx
    , SourceWarning(..)
    , amountText
    , ctxFromRaw
    , energyKcal
    , followFood
    , nutrientUnit
    , parseAmount
    , replyDecoder
    , requestEncoder
    )

{-| The chat turn CalCo's AI answers, and the card of foods and logs it proposes.
Amounts travel as decimal text.
-}

import Data.Food as Food
import Data.FoodAssistant as FoodAssistant exposing (ConversationTurn, FoodDraft)
import Data.MealSlot as MealSlot exposing (MealSlot)
import Data.Nutrition as Nutrition
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode
import Lib.Date as LocalDate exposing (LocalDate)
import Lib.Json as Json
import Lib.Number as Number


type alias Card =
    { foods : List CardFood, logs : List CardLog }


type alias CardFood =
    { id : String, draft : FoodDraft, source : FoodSource }


{-| Where a proposed food's values came from. `raw` goes back to the server as it
came.
-}
type alias FoodSource =
    { raw : Decode.Value
    , origin : FoodOrigin
    , sourceUrl : Maybe String
    , warnings : List SourceWarning
    }


type FoodOrigin
    = FoundOnline { url : String, host : String }
    | FromUser
    | Estimated


type SourceWarning
    = NameDiffers
    | AmbiguousColumn
    | EnergyMismatch
    | ConvertedFromServing
    | BasisAssumed
    | SourcesDisagree


{-| `nutrients` are totals for the portion.
-}
type alias CardLog =
    { logDate : LocalDate
    , mealSlot : Maybe MealSlot
    , item : CardItem
    , name : String
    , brand : Maybe String
    , quantity : Nutrition.Quantity
    , nutrients : List Nutrition.NutrientAmount
    }


type CardItem
    = ProductItem String
    | MealItem String
    | NewFoodItem String
    | OneOffItem


{-| A null `card` leaves the one on screen alone.
-}
type alias ChatReply =
    { message : String, card : Maybe Card, webSearches : List String }


type alias ChatRequest =
    { conversationId : String
    , turns : List ConversationTurn
    , today : LocalDate
    , localTime : String
    , country : Maybe String
    , card : Maybe Card
    }


{-| What only the browser knows when a message is sent. `freshId` is a new random
UUID each time; a conversation keeps the first one it gets.
-}
type alias ChatCtx =
    { today : LocalDate
    , timezone : String
    , localTime : String
    , country : Maybe String
    , freshId : String
    }


type alias RawChatCtx =
    { today : String
    , timezone : String
    , localTime : String
    , country : Maybe String
    , freshId : String
    }


ctxFromRaw : RawChatCtx -> Maybe ChatCtx
ctxFromRaw raw =
    LocalDate.fromString raw.today
        |> Maybe.map
            (\today ->
                { today = today
                , timezone = raw.timezone
                , localTime = raw.localTime
                , country = raw.country
                , freshId = raw.freshId
                }
            )


{-| The countries `POST /api/ai/chat` accepts; it rejects a request with any other.
-}
supportedCountries : List String
supportedCountries =
    [ "AE", "AU", "CA", "DE", "FR", "GB", "IE", "IN", "JP", "LK", "NP", "NZ", "PK", "SG", "US" ]



-- AMOUNTS


parseAmount : String -> Maybe Float
parseAmount raw =
    raw
        |> String.trim
        |> Number.normalizeDecimalSeparator
        |> String.toFloat
        |> Maybe.andThen
            (\value ->
                if value >= 0 && not (isInfinite value) then
                    Just value

                else
                    Nothing
            )


{-| Six decimals, the catalog's nutrient resolution. It never uses an exponent,
which the server's decimal parser would reject.
-}
amountText : Float -> String
amountText =
    Number.toFixedTrimmed 6


energyKcal : List Nutrition.NutrientAmount -> Float
energyKcal nutrients =
    Nutrition.summaryValue "ENERGY_KCAL" nutrients
        |> Maybe.andThen (.amount >> parseAmount)
        |> Maybe.withDefault 0


{-| Drafts carry codes only, and every code ends in its unit: `SODIUM_MG`.
-}
nutrientUnit : String -> String
nutrientUnit code =
    code
        |> String.split "_"
        |> List.reverse
        |> List.head
        |> Maybe.withDefault ""
        |> String.toLower


{-| Gives a log the name and portion totals of the new food it uses, after that
food was edited.
-}
followFood : CardFood -> CardLog -> CardLog
followFood food log =
    if log.item /= NewFoodItem food.id then
        log

    else
        let
            named : CardLog
            named =
                { log | name = food.draft.name, brand = food.draft.brand }

            gramsPerUnit : Maybe Float
            gramsPerUnit =
                if log.quantity.unit == Nutrition.defaultCode then
                    Just 1

                else
                    food.draft.servings
                        |> List.filter (\serving -> serving.unit == log.quantity.unit)
                        |> List.head
                        |> Maybe.andThen (.gramsPerUnit >> parseAmount)
        in
        case Maybe.map2 (*) gramsPerUnit (parseAmount log.quantity.amount) of
            Just grams ->
                { named
                    | nutrients =
                        List.filterMap
                            (\nutrient ->
                                parseAmount nutrient.amountPer100g
                                    |> Maybe.map
                                        (\per100g ->
                                            { code = nutrient.code
                                            , amount = amountText (per100g * grams / 100)
                                            , unit = nutrientUnit nutrient.code
                                            }
                                        )
                            )
                            food.draft.nutrients
                }

            Nothing ->
                named



-- DECODERS


replyDecoder : Decoder ChatReply
replyDecoder =
    Decode.map3 ChatReply
        (Decode.field "message" Decode.string)
        (Decode.field "card" (Decode.nullable cardDecoder))
        (Decode.field "web_searches" (Decode.list Decode.string))


cardDecoder : Decoder Card
cardDecoder =
    Decode.map2 Card
        (Decode.field "foods" (Decode.list cardFoodDecoder))
        (Decode.field "logs" (Decode.list cardLogDecoder))


cardFoodDecoder : Decoder CardFood
cardFoodDecoder =
    Decode.map3 CardFood
        (Decode.field "id" Decode.string)
        (Decode.field "draft" FoodAssistant.foodDraftDecoder)
        (Decode.field "source" sourceDecoder)


sourceDecoder : Decoder FoodSource
sourceDecoder =
    Decode.map4
        (\raw kind sourceUrl warnings ->
            { raw = raw
            , origin = originFor kind sourceUrl
            , sourceUrl = sourceUrl
            , warnings = List.filterMap warningFromString warnings
            }
        )
        Decode.value
        (Decode.field "kind" Decode.string)
        (Decode.maybe (Decode.field "source_url" Decode.string))
        (Decode.oneOf
            [ Decode.field "warnings" (Decode.list Decode.string), Decode.succeed [] ]
        )


{-| A web source without a page to check is no better than an estimate.
-}
originFor : String -> Maybe String -> FoodOrigin
originFor kind sourceUrl =
    case kind of
        "web" ->
            sourceUrl
                |> Maybe.andThen Food.sourcePage
                |> Maybe.map FoundOnline
                |> Maybe.withDefault Estimated

        "user" ->
            FromUser

        _ ->
            Estimated


warningFromString : String -> Maybe SourceWarning
warningFromString raw =
    case raw of
        "name_differs" ->
            Just NameDiffers

        "ambiguous_column" ->
            Just AmbiguousColumn

        "energy_mismatch" ->
            Just EnergyMismatch

        "converted_from_serving" ->
            Just ConvertedFromServing

        "basis_assumed" ->
            Just BasisAssumed

        "sources_disagree" ->
            Just SourcesDisagree

        _ ->
            Nothing


cardLogDecoder : Decoder CardLog
cardLogDecoder =
    Decode.map7 CardLog
        (Decode.field "log_date" LocalDate.decoder)
        (Decode.field "meal_slot" (Decode.nullable Decode.string)
            |> Decode.map (Maybe.andThen MealSlot.fromString)
        )
        (Decode.field "item" cardItemDecoder)
        (Decode.field "name" Decode.string)
        (Decode.field "brand" (Decode.nullable Decode.string))
        (Decode.field "quantity" Nutrition.quantityDecoder)
        (Decode.field "nutrients" (Decode.list Nutrition.decoder))


cardItemDecoder : Decoder CardItem
cardItemDecoder =
    Decode.field "type" Decode.string
        |> Decode.andThen
            (\itemType ->
                case itemType of
                    "product" ->
                        Decode.map ProductItem (Decode.field "id" Decode.string)

                    "meal" ->
                        Decode.map MealItem (Decode.field "id" Decode.string)

                    "new_food" ->
                        Decode.map NewFoodItem (Decode.field "food_id" Decode.string)

                    "one_off" ->
                        Decode.succeed OneOffItem

                    _ ->
                        Decode.fail ("Unknown card item type: " ++ itemType)
            )



-- ENCODERS


requestEncoder : ChatRequest -> Encode.Value
requestEncoder request =
    Encode.object
        [ ( "conversation_id", Encode.string request.conversationId )
        , ( "turns", Encode.list FoodAssistant.conversationTurnEncoder request.turns )
        , ( "today", Encode.string (LocalDate.format request.today) )
        , ( "local_time", Encode.string request.localTime )
        , ( "country"
          , Json.maybe Encode.string
                (request.country
                    |> Maybe.andThen
                        (\country ->
                            if List.member country supportedCountries then
                                Just country

                            else
                                Nothing
                        )
                )
          )
        , ( "card", Json.maybe cardEncoder request.card )
        ]


cardEncoder : Card -> Encode.Value
cardEncoder card =
    Encode.object
        [ ( "foods", Encode.list cardFoodEncoder card.foods )
        , ( "logs", Encode.list cardLogEncoder card.logs )
        ]


cardFoodEncoder : CardFood -> Encode.Value
cardFoodEncoder food =
    Encode.object
        [ ( "id", Encode.string food.id )
        , ( "draft", FoodAssistant.foodDraftEncoder food.draft )
        , ( "source", food.source.raw )
        ]


cardLogEncoder : CardLog -> Encode.Value
cardLogEncoder log =
    Encode.object
        [ ( "log_date", Encode.string (LocalDate.format log.logDate) )
        , ( "meal_slot", Json.maybe (Encode.string << MealSlot.toString) log.mealSlot )
        , ( "item", cardItemEncoder log.item )
        , ( "name", Encode.string log.name )
        , ( "brand", Json.maybe Encode.string log.brand )
        , ( "quantity", Nutrition.quantityEncoder log.quantity )
        , ( "nutrients"
          , Encode.list
                (\nutrient ->
                    Encode.object
                        [ ( "code", Encode.string nutrient.code )
                        , ( "amount", Encode.string nutrient.amount )
                        , ( "unit", Encode.string nutrient.unit )
                        ]
                )
                log.nutrients
          )
        ]


cardItemEncoder : CardItem -> Encode.Value
cardItemEncoder item =
    Encode.object
        (case item of
            ProductItem id ->
                [ ( "type", Encode.string "product" ), ( "id", Encode.string id ) ]

            MealItem id ->
                [ ( "type", Encode.string "meal" ), ( "id", Encode.string id ) ]

            NewFoodItem foodId ->
                [ ( "type", Encode.string "new_food" ), ( "food_id", Encode.string foodId ) ]

            OneOffItem ->
                [ ( "type", Encode.string "one_off" ) ]
        )

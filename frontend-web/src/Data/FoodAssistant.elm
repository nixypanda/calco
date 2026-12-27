module Data.FoodAssistant exposing
    ( AssistantStatus
    , Conversation
    , ConversationRole(..)
    , ConversationTurn
    , DraftNutrient
    , DraftServing
    , FoodDraft
    , FoodDraftPurpose(..)
    , FoodDraftTurn(..)
    , SuggestedLog
    , assistantMessage
    , assistantStatusDecoder
    , assistantTurn
    , conversation
    , conversationEncoderFor
    , conversationTurnEncoder
    , foodDraftDecoder
    , foodDraftEncoder
    , foodDraftTurnDecoder
    , maximumMessageLength
    , maximumTurns
    , turnRole
    , turnText
    , userTurn
    )

import I18n
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode
import Lib.Json as Json
import Translations.Ids exposing (TranslationId(..))


type alias AssistantStatus =
    { enabled : Bool, supportsImages : Bool, supportsChat : Bool }


type ConversationRole
    = User
    | Assistant


type ConversationTurn
    = ConversationTurn ConversationRole String


type Conversation
    = Conversation (List ConversationTurn)


type FoodDraftPurpose
    = CustomFood
    | AdHocLog


type FoodDraftTurn
    = NeedsClarification { assistantMessage : String }
    | DraftReady
        { assistantMessage : String
        , draft : FoodDraft
        , suggestedLog : Maybe SuggestedLog
        , warnings : List String
        }


type alias FoodDraft =
    { name : String
    , brand : Maybe String
    , categories : List String
    , defaultQuantity : Maybe String
    , defaultUnit : Maybe String
    , nutrients : List DraftNutrient
    , servings : List DraftServing
    }


type alias DraftNutrient =
    { code : String, amountPer100g : String }


type alias DraftServing =
    { unit : String, gramsPerUnit : String }


type alias SuggestedLog =
    { amount : String, unit : String, totalWeightGrams : String }


assistantStatusDecoder : Decoder AssistantStatus
assistantStatusDecoder =
    Decode.map3 AssistantStatus
        (Decode.field "enabled" Decode.bool)
        (Decode.field "supports_images" Decode.bool)
        (Decode.field "supports_chat" Decode.bool)


foodDraftTurnDecoder : FoodDraftPurpose -> Decoder FoodDraftTurn
foodDraftTurnDecoder purpose =
    Decode.keyValuePairs Decode.value
        |> Decode.andThen
            (\entries ->
                let
                    keys : List String
                    keys =
                        List.map Tuple.first entries

                    allowed : List String
                    allowed =
                        [ "assistant_message", "status", "draft", "warnings" ]
                            ++ (case purpose of
                                    CustomFood ->
                                        []

                                    AdHocLog ->
                                        [ "suggested_log" ]
                               )
                in
                if
                    List.length keys
                        >= 4
                        && List.length keys
                        <= List.length allowed
                        && List.all (\key -> List.member key allowed) keys
                then
                    Decode.field "status" Decode.string
                        |> Decode.andThen (draftTurnForStatus purpose)

                else
                    Decode.fail "Unexpected or missing food-assistant response fields"
            )


draftTurnForStatus : FoodDraftPurpose -> String -> Decoder FoodDraftTurn
draftTurnForStatus purpose status =
    case status of
        "needs_clarification" ->
            Decode.map2 Tuple.pair
                (Decode.map3 (\message draft warnings -> ( message, draft, warnings ))
                    (Decode.field "assistant_message" Decode.string)
                    (Decode.field "draft" (Decode.nullable foodDraftDecoder))
                    (Decode.field "warnings" (Decode.list Decode.string))
                )
                (optionalSuggestedLogDecoder purpose)
                |> Decode.andThen
                    (\( ( message, draft, warnings ), suggested ) ->
                        if draft == Nothing && suggested == Nothing && List.isEmpty warnings then
                            Decode.succeed (NeedsClarification { assistantMessage = message })

                        else
                            Decode.fail "A clarification cannot contain a draft or warnings"
                    )

        "draft_ready" ->
            Decode.map2 Tuple.pair
                (Decode.map3 (\message draft warnings -> ( message, draft, warnings ))
                    (Decode.field "assistant_message" Decode.string)
                    (Decode.field "draft" foodDraftDecoder)
                    (Decode.field "warnings" (Decode.list Decode.string))
                )
                (optionalSuggestedLogDecoder purpose)
                |> Decode.andThen
                    (\( ( message, draft, warnings ), suggested ) ->
                        if purpose == AdHocLog && suggested == Nothing then
                            Decode.fail "An ad-hoc draft requires a suggested log"

                        else
                            Decode.succeed
                                (DraftReady
                                    { assistantMessage = message
                                    , draft = draft
                                    , suggestedLog = suggested
                                    , warnings = warnings
                                    }
                                )
                    )

        _ ->
            Decode.fail "Unsupported food-assistant draft status"


foodDraftDecoder : Decoder FoodDraft
foodDraftDecoder =
    strictObject
        [ "name"
        , "brand"
        , "categories"
        , "default_quantity"
        , "default_unit"
        , "nutrients"
        , "servings"
        ]
    <|
        Decode.map7 FoodDraft
            (Decode.field "name" Decode.string)
            (Decode.field "brand" (Decode.nullable Decode.string))
            (Decode.field "categories" (Decode.list Decode.string))
            (Decode.field "default_quantity" (Decode.nullable Decode.string))
            (Decode.field "default_unit" (Decode.nullable Decode.string))
            (Decode.field "nutrients" (Decode.list draftNutrientDecoder))
            (Decode.field "servings" (Decode.list draftServingDecoder))


draftNutrientDecoder : Decoder DraftNutrient
draftNutrientDecoder =
    strictObject [ "code", "amount_per_100g" ] <|
        Decode.map2 DraftNutrient
            (Decode.field "code" Decode.string)
            (Decode.field "amount_per_100g" Decode.string)


draftServingDecoder : Decoder DraftServing
draftServingDecoder =
    strictObject [ "unit", "grams_per_unit" ] <|
        Decode.map2 DraftServing
            (Decode.field "unit" Decode.string)
            (Decode.field "grams_per_unit" Decode.string)


optionalSuggestedLogDecoder : FoodDraftPurpose -> Decoder (Maybe SuggestedLog)
optionalSuggestedLogDecoder purpose =
    case purpose of
        CustomFood ->
            Decode.succeed Nothing

        AdHocLog ->
            Decode.oneOf
                [ Decode.field "suggested_log" (Decode.nullable suggestedLogDecoder)
                , Decode.succeed Nothing
                ]


suggestedLogDecoder : Decoder SuggestedLog
suggestedLogDecoder =
    strictObject [ "amount", "unit", "total_weight_grams" ] <|
        Decode.map3 SuggestedLog
            (Decode.field "amount" Decode.string)
            (Decode.field "unit" Decode.string)
            (Decode.field "total_weight_grams" Decode.string)


strictObject : List String -> Decoder a -> Decoder a
strictObject expected decoder =
    Decode.keyValuePairs Decode.value
        |> Decode.andThen
            (\entries ->
                let
                    keys : List String
                    keys =
                        List.map Tuple.first entries
                in
                if
                    List.length keys
                        == List.length expected
                        && List.all (\key -> List.member key expected) keys
                then
                    decoder

                else
                    Decode.fail "Unexpected or missing food-assistant response fields"
            )


foodDraftEncoder : FoodDraft -> Encode.Value
foodDraftEncoder draft =
    Encode.object
        [ ( "name", Encode.string draft.name )
        , ( "brand", Json.maybe Encode.string draft.brand )
        , ( "categories", Encode.list Encode.string draft.categories )
        , ( "default_quantity", Json.maybe Encode.string draft.defaultQuantity )
        , ( "default_unit", Json.maybe Encode.string draft.defaultUnit )
        , ( "nutrients"
          , Encode.list
                (\nutrient ->
                    Encode.object
                        [ ( "code", Encode.string nutrient.code )
                        , ( "amount_per_100g", Encode.string nutrient.amountPer100g )
                        ]
                )
                draft.nutrients
          )
        , ( "servings"
          , Encode.list
                (\serving ->
                    Encode.object
                        [ ( "unit", Encode.string serving.unit )
                        , ( "grams_per_unit", Encode.string serving.gramsPerUnit )
                        ]
                )
                draft.servings
          )
        ]


maximumMessageLength : Int
maximumMessageLength =
    4000


maximumTurns : Int
maximumTurns =
    20


userTurn : String -> Result String ConversationTurn
userTurn =
    boundedTurn User


assistantTurn : String -> Result String ConversationTurn
assistantTurn =
    boundedTurn Assistant


boundedTurn : ConversationRole -> String -> Result String ConversationTurn
boundedTurn role raw =
    let
        value : String
        value =
            String.trim raw
    in
    if String.isEmpty value then
        Err (I18n.en TidAssistantConversationMessageRequired)

    else if String.length value > maximumMessageLength then
        Err (I18n.en TidAssistantConversationMessageTooLong)

    else
        Ok (ConversationTurn role value)


conversation : List ConversationTurn -> Result String Conversation
conversation turns =
    if List.isEmpty turns then
        Err (I18n.en TidAssistantConversationEmpty)

    else if List.length turns > maximumTurns then
        Err (I18n.en TidAssistantConversationFull)

    else
        Ok (Conversation turns)


turnRole : ConversationTurn -> ConversationRole
turnRole (ConversationTurn role _) =
    role


turnText : ConversationTurn -> String
turnText (ConversationTurn _ value) =
    value


assistantMessage : FoodDraftTurn -> String
assistantMessage turn =
    case turn of
        NeedsClarification details ->
            details.assistantMessage

        DraftReady details ->
            details.assistantMessage


conversationEncoderFor : FoodDraftPurpose -> Conversation -> Encode.Value
conversationEncoderFor purpose (Conversation turns) =
    Encode.object
        [ ( "purpose"
          , Encode.string
                (case purpose of
                    CustomFood ->
                        "custom_food"

                    AdHocLog ->
                        "ad_hoc_log"
                )
          )
        , ( "turns", Encode.list conversationTurnEncoder turns )
        ]


conversationTurnEncoder : ConversationTurn -> Encode.Value
conversationTurnEncoder (ConversationTurn role value) =
    Encode.object
        [ ( "role"
          , Encode.string
                (case role of
                    User ->
                        "user"

                    Assistant ->
                        "assistant"
                )
          )
        , ( "text", Encode.string value )
        ]

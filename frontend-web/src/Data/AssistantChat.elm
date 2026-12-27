module Data.AssistantChat exposing
    ( AssistantStatus
    , Card
    , CardFood
    , CardItem(..)
    , CardLog
    , ChatCtx
    , ChatReply
    , ChatRequest
    , ChatTurn
    , DraftNutrient
    , DraftServing
    , FoodChange
    , FoodChangeLabel(..)
    , FoodDraft
    , FoodEdit
    , FoodOrigin(..)
    , FoodSource
    , Photo
    , RawChatCtx
    , ShrunkPhotos
    , SourceWarning(..)
    , Speaker(..)
    , amountText
    , changes
    , ctxFromRaw
    , energyKcal
    , followFood
    , maximumMessageLength
    , maximumTurns
    , nutrientUnit
    , parseAmount
    , replyDecoder
    , requestEncoder
    , revertLog
    , statusDecoder
    )

{-| The chat turn CalCo's AI answers, and the card of foods and logs it proposes.
Amounts travel as decimal text.
-}

import Data.Food as Food
import Data.MealSlot as MealSlot exposing (MealSlot)
import Data.Nutrition as Nutrition
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode
import Lib.Date as LocalDate exposing (LocalDate)
import Lib.Json as Json
import Lib.Number as Number


type alias Card =
    { foods : List CardFood, logs : List CardLog }


{-| `changedCodes` are nutrients that no longer come from `source`. `edits` is
set when saving changes a food the user already has.
-}
type alias CardFood =
    { id : String
    , draft : FoodDraft
    , source : FoodSource
    , changedCodes : List String
    , assumptions : List String
    , edits : Maybe FoodEdit
    }


{-| `updatedAt` stays the server's exact text, because it is compared to the
microsecond when the edit is saved.
-}
type alias FoodEdit =
    { foodId : String, updatedAt : String, before : FoodDraft }


type alias FoodDraft =
    { name : String
    , brand : Maybe String
    , categories : List String
    , defaultQuantity : Maybe String
    , defaultUnit : Maybe String
    , barcode : Maybe String
    , nutrients : List DraftNutrient
    , servings : List DraftServing
    }


type alias DraftNutrient =
    { code : String, amountPer100g : String }


type alias DraftServing =
    { unit : String, gramsPerUnit : String }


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
    | FromPhoto
    | FromLibrary
    | CopiedFood
    | Estimated


type SourceWarning
    = NameDiffers
    | AmbiguousColumn
    | EnergyMismatch
    | ConvertedFromServing
    | BasisAssumed
    | SourcesDisagree
    | FoundByBarcode


{-| `nutrients` are totals for the portion.
-}
type alias CardLog =
    { id : String
    , logDate : LocalDate
    , mealSlot : Maybe MealSlot
    , item : CardItem
    , name : String
    , brand : Maybe String
    , quantity : Nutrition.Quantity
    , nutrients : List Nutrition.NutrientAmount
    , assumptions : List String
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


type alias AssistantStatus =
    { enabled : Bool, supportsImages : Bool }


type Speaker
    = User
    | Assistant


{-| `photoCount` says how many of the request's photos belong to this turn.
-}
type alias ChatTurn =
    { speaker : Speaker, text : String, photoCount : Int, barcode : Maybe String }


{-| `file` is the browser's own `File`, kept raw because Elm can't make one in a
test. `url` is a preview that must be revoked when the photo goes.
-}
type alias Photo =
    { id : Int, file : Decode.Value, url : String }


{-| Photos the browser has made small enough to send. `ticket` names the request
they answer.
-}
type alias ShrunkPhotos =
    { ticket : Int, photos : List { file : Decode.Value, url : String }, unreadable : Int }


{-| `photos` is every photo in the chat, oldest first.
-}
type alias ChatRequest =
    { conversationId : String
    , turns : List ChatTurn
    , photos : List Photo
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


maximumMessageLength : Int
maximumMessageLength =
    4000


maximumTurns : Int
maximumTurns =
    20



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
                case log.quantity.unit of
                    "g" ->
                        Just 1

                    "kg" ->
                        Just 1000

                    "mg" ->
                        Just 0.001

                    "ug" ->
                        Just 0.000001

                    unit ->
                        food.draft.servings
                            |> List.filter (\serving -> serving.unit == unit)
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


{-| Points a log back at the saved food after an edit of that food is dropped.
-}
revertLog : CardFood -> CardLog -> CardLog
revertLog food log =
    if log.item /= NewFoodItem food.id then
        log

    else
        case food.edits of
            Just edit ->
                let
                    reverted : CardLog
                    reverted =
                        followFood { food | draft = edit.before } log
                in
                { reverted | item = ProductItem edit.foodId }

            Nothing ->
                -- The portion totals are on the log, so it can do without the food.
                { log | item = OneOffItem }



-- CHANGES


type alias FoodChange =
    { label : FoodChangeLabel, before : Maybe String, after : Maybe String }


type FoodChangeLabel
    = NameChange
    | BrandChange
    | CategoriesChange
    | BarcodeChange
    | PortionChange
    | NutrientChange String
    | ServingChange String


{-| What saving would change about the saved food. Empty for a new food.
-}
changes : CardFood -> List FoodChange
changes food =
    case food.edits of
        Just { before } ->
            changesBetween before food.draft

        Nothing ->
            []


changesBetween : FoodDraft -> FoodDraft -> List FoodChange
changesBetween before after =
    let
        field : FoodChangeLabel -> (FoodDraft -> Maybe String) -> FoodChange
        field label value =
            { label = label, before = value before, after = value after }

        rows :
            (String -> FoodChangeLabel)
            -> (String -> String)
            -> (FoodDraft -> List ( String, String ))
            -> List FoodChange
        rows label withUnit values =
            pairedKeys (values before) (values after)
                |> List.map
                    (\key ->
                        changeOf (label key)
                            (withUnit key)
                            (valueFor key (values before))
                            (valueFor key (values after))
                    )
    in
    [ field NameChange (.name >> Just)
    , field BrandChange .brand
    , field CategoriesChange (.categories >> joined)
    , field BarcodeChange .barcode
    , field PortionChange portionText
    ]
        ++ rows NutrientChange
            nutrientUnit
            (.nutrients >> List.map (\row -> ( row.code, row.amountPer100g )))
        ++ rows ServingChange
            (always "g")
            (.servings >> List.map (\row -> ( row.unit, row.gramsPerUnit )))
        |> List.filter (\change -> change.before /= change.after)


joined : List String -> Maybe String
joined values =
    if List.isEmpty values then
        Nothing

    else
        Just (String.join ", " values)


portionText : FoodDraft -> Maybe String
portionText draft =
    Maybe.map2 (\amount unit -> shownAmount amount ++ " " ++ unit)
        draft.defaultQuantity
        draft.defaultUnit


pairedKeys : List ( String, a ) -> List ( String, a ) -> List String
pairedKeys before after =
    let
        known : List String
        known =
            List.map Tuple.first before
    in
    known
        ++ (after
                |> List.map Tuple.first
                |> List.filter (\key -> not (List.member key known))
           )


valueFor : String -> List ( String, String ) -> Maybe String
valueFor key values =
    values
        |> List.filter (\( current, _ ) -> current == key)
        |> List.head
        |> Maybe.map Tuple.second


{-| A change too small for rounded text still has to show, so it falls back to
the exact amounts.
-}
changeOf : FoodChangeLabel -> String -> Maybe String -> Maybe String -> FoodChange
changeOf label unit before after =
    let
        text : (String -> String) -> Maybe String -> Maybe String
        text format =
            Maybe.map (\amount -> format amount ++ " " ++ unit)

        sameAmount : Bool
        sameAmount =
            Maybe.andThen parseAmount before == Maybe.andThen parseAmount after
    in
    if not sameAmount && text shownAmount before == text shownAmount after then
        { label = label, before = text identity before, after = text identity after }

    else
        { label = label, before = text shownAmount before, after = text shownAmount after }


shownAmount : String -> String
shownAmount raw =
    parseAmount raw |> Maybe.map (Number.toFixedTrimmed 2) |> Maybe.withDefault raw



-- DECODERS


statusDecoder : Decoder AssistantStatus
statusDecoder =
    Decode.map2 AssistantStatus
        (Decode.field "enabled" Decode.bool)
        (Decode.field "supports_images" Decode.bool)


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
    Decode.map6 CardFood
        (Decode.field "id" Decode.string)
        (Decode.field "draft" foodDraftDecoder)
        (Decode.field "source" sourceDecoder)
        (Decode.field "changed_codes" (Decode.list Decode.string))
        (Decode.field "assumptions" (Decode.list Decode.string))
        (Decode.field "edits" (Decode.nullable foodEditDecoder))


foodEditDecoder : Decoder FoodEdit
foodEditDecoder =
    Decode.map3 FoodEdit
        (Decode.field "food_id" Decode.string)
        (Decode.field "updated_at" Decode.string)
        (Decode.field "before" foodDraftDecoder)


foodDraftDecoder : Decoder FoodDraft
foodDraftDecoder =
    Decode.map8 FoodDraft
        (Decode.field "name" Decode.string)
        (Decode.field "brand" (Decode.nullable Decode.string))
        (Decode.field "categories" (Decode.list Decode.string))
        (Decode.field "default_quantity" (Decode.nullable Decode.string))
        (Decode.field "default_unit" (Decode.nullable Decode.string))
        (Decode.field "barcode" (Decode.nullable Decode.string))
        (Decode.field "nutrients"
            (Decode.list
                (Decode.map2 DraftNutrient
                    (Decode.field "code" Decode.string)
                    (Decode.field "amount_per_100g" Decode.string)
                )
            )
        )
        (Decode.field "servings"
            (Decode.list
                (Decode.map2 DraftServing
                    (Decode.field "unit" Decode.string)
                    (Decode.field "grams_per_unit" Decode.string)
                )
            )
        )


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

        "photo" ->
            FromPhoto

        "saved" ->
            FromLibrary

        "copy" ->
            CopiedFood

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

        "found_by_barcode" ->
            Just FoundByBarcode

        _ ->
            Nothing


cardLogDecoder : Decoder CardLog
cardLogDecoder =
    Decode.map8 CardLog
        (Decode.field "id" Decode.string)
        (Decode.field "log_date" LocalDate.decoder)
        (Decode.field "meal_slot" (Decode.nullable Decode.string)
            |> Decode.map (Maybe.andThen MealSlot.fromString)
        )
        (Decode.field "item" cardItemDecoder)
        (Decode.field "name" Decode.string)
        (Decode.field "brand" (Decode.nullable Decode.string))
        (Decode.field "quantity" Nutrition.quantityDecoder)
        (Decode.field "nutrients" (Decode.list Nutrition.decoder))
        |> Json.andMap (Decode.field "assumptions" (Decode.list Decode.string))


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
        , ( "turns", Encode.list turnEncoder request.turns )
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


turnEncoder : ChatTurn -> Encode.Value
turnEncoder turn =
    Encode.object
        [ ( "role"
          , Encode.string
                (case turn.speaker of
                    User ->
                        "user"

                    Assistant ->
                        "assistant"
                )
          )
        , ( "text", Encode.string turn.text )
        , ( "photos", Encode.int turn.photoCount )
        , ( "barcode", Json.maybe Encode.string turn.barcode )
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
        , ( "draft", foodDraftEncoder food.draft )
        , ( "source", food.source.raw )
        , ( "changed_codes", Encode.list Encode.string food.changedCodes )
        , ( "assumptions", Encode.list Encode.string food.assumptions )
        , ( "edits", Json.maybe foodEditEncoder food.edits )
        ]


foodEditEncoder : FoodEdit -> Encode.Value
foodEditEncoder edit =
    Encode.object
        [ ( "food_id", Encode.string edit.foodId )
        , ( "updated_at", Encode.string edit.updatedAt )
        , ( "before", foodDraftEncoder edit.before )
        ]


foodDraftEncoder : FoodDraft -> Encode.Value
foodDraftEncoder draft =
    Encode.object
        [ ( "name", Encode.string draft.name )
        , ( "brand", Json.maybe Encode.string draft.brand )
        , ( "categories", Encode.list Encode.string draft.categories )
        , ( "default_quantity", Json.maybe Encode.string draft.defaultQuantity )
        , ( "default_unit", Json.maybe Encode.string draft.defaultUnit )
        , ( "barcode", Json.maybe Encode.string draft.barcode )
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


cardLogEncoder : CardLog -> Encode.Value
cardLogEncoder log =
    Encode.object
        [ ( "id", Encode.string log.id )
        , ( "log_date", Encode.string (LocalDate.format log.logDate) )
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
        , ( "assumptions", Encode.list Encode.string log.assumptions )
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

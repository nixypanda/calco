module Data.Food exposing
    ( NutrientEntry
    , ProductDetail
    , ProductNutritionSummary
    , SearchResult
    , ServingEntry
    , UnitItem
    , sourcePage
    )

import Data.Nutrition exposing (NutritionSummary)
import Url


type alias ProductDetail =
    { id : String
    , source : String
    , sourceId : Maybe String
    , visibility : String
    , barcode : Maybe String
    , name : String
    , brand : Maybe String
    , categories : List String
    , defaultQuantity : Maybe String
    , defaultUnit : Maybe String
    , nutritionSummary : ProductNutritionSummary
    , nutrients : List NutrientEntry
    , servings : List ServingEntry
    , allowedUnits : List UnitItem
    , sourceUrl : Maybe String
    , updatedAt : String
    }


type alias ProductNutritionSummary =
    { per100g : NutritionSummary }


type alias NutrientEntry =
    { code : String
    , amountPer100g : String
    , unit : String
    , source : Maybe String
    , confidence : Maybe String
    }


type alias ServingEntry =
    { unit : String, gramsPerUnit : String }


type alias UnitItem =
    { code : String, name : String, kind : String }


type alias SearchResult =
    { id : String
    , source : String
    , sourceId : Maybe String
    , barcode : Maybe String
    , name : String
    , brand : Maybe String
    , categories : List String
    , nutritionSummary : ProductNutritionSummary
    }


{-| The web page a food's values came from. Only https pages are linked, since
the address may have come from a search result or another client.
-}
sourcePage : String -> Maybe { url : String, host : String }
sourcePage raw =
    Url.fromString raw
        |> Maybe.andThen
            (\url ->
                if url.protocol == Url.Https && not (String.isEmpty url.host) then
                    Just
                        { url = Url.toString url
                        , host =
                            if String.startsWith "www." url.host then
                                String.dropLeft 4 url.host

                            else
                                url.host
                        }

                else
                    Nothing
            )

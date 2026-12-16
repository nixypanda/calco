module Lib.Number exposing
    ( normalizeDecimalSeparator
    , toFixed
    , toFixedTrimmed
    , toFixedTrimmedFromString
    )


toFixed : Int -> Float -> String
toFixed precision value =
    let
        factor : Int
        factor =
            powerOfTen precision

        scaled : Int
        scaled =
            round (value * toFloat factor)

        magnitude : Int
        magnitude =
            abs scaled

        whole : Int
        whole =
            magnitude // factor

        fractional : Int
        fractional =
            modBy factor magnitude

        sign : String
        sign =
            if scaled < 0 then
                "-"

            else
                ""
    in
    if precision <= 0 then
        sign ++ String.fromInt whole

    else
        sign
            ++ String.fromInt whole
            ++ "."
            ++ String.padLeft precision '0' (String.fromInt fractional)


toFixedTrimmedFromString : Int -> String -> String
toFixedTrimmedFromString precision raw =
    case String.toFloat raw of
        Just value ->
            if isNaN value || isInfinite value then
                raw

            else
                toFixedTrimmed precision value

        Nothing ->
            raw


toFixedTrimmed : Int -> Float -> String
toFixedTrimmed precision value =
    if precision <= 0 then
        toFixed precision value

    else
        let
            formatted : String
            formatted =
                toFixed precision value

            trimmed : String
            trimmed =
                stripTrailing '0' formatted
        in
        stripTrailing '.' trimmed


{-| Mobile keypads shown for `inputmode="decimal"` emit the locale's decimal
separator, so comma locales produce amounts the backend's decimal parser would
reject. A lone comma is unambiguously that separator; anything else is left
untouched for submit-time validation to reject as typed.
-}
normalizeDecimalSeparator : String -> String
normalizeDecimalSeparator raw =
    if String.contains "." raw then
        raw

    else
        case String.indexes "," raw of
            [ _ ] ->
                String.replace "," "." raw

            _ ->
                raw


powerOfTen : Int -> Int
powerOfTen precision =
    if precision <= 0 then
        1

    else
        10 * powerOfTen (precision - 1)


stripTrailing : Char -> String -> String
stripTrailing c s =
    if String.endsWith (String.fromChar c) s then
        stripTrailing c (String.dropRight 1 s)

    else
        s

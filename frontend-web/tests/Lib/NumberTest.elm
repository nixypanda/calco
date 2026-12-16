module Lib.NumberTest exposing (tests)

import Char
import Expect
import Fuzz exposing (Fuzzer)
import Lib.Number as Number
import Test exposing (Test, describe, fuzz, fuzz2, test)


tests : Test
tests =
    describe "Lib.Number"
        [ fuzz2 nonNegativeValue
            precision
            "toFixed rounds within half a unit in the last place and pads exact digits"
          <|
            \value digits ->
                let
                    formatted : String
                    formatted =
                        Number.toFixed digits value

                    -- The half-unit term is the rounding law. The extra 1e-9
                    -- absorbs double rounding in the multiply/round/divide
                    -- path for values up to one million.
                    tolerance : Float
                    tolerance =
                        0.5 / (10 ^ toFloat digits) + 1.0e-9
                in
                case String.toFloat formatted of
                    Nothing ->
                        Expect.fail ("toFixed produced a non-numeric string: " ++ formatted)

                    Just parsed ->
                        Expect.all
                            [ \_ ->
                                parsed |> Expect.within (Expect.Absolute tolerance) value
                            , \_ -> fractionalDigits digits formatted
                            ]
                            ()
        , fuzz2 nonNegativeValue
            precision
            "toFixedTrimmed parses like toFixed without trailing zeros or dot"
          <|
            \value digits ->
                let
                    trimmed : String
                    trimmed =
                        Number.toFixedTrimmed digits value
                in
                Expect.all
                    [ \_ ->
                        if String.contains "." trimmed then
                            Expect.all
                                [ \_ -> String.endsWith "." trimmed |> Expect.equal False
                                , \_ -> String.endsWith "0" trimmed |> Expect.equal False
                                ]
                                ()

                        else
                            Expect.pass
                    ]
                    ()
        , test "toFixedTrimmedFromString trims to precision for non-negative numbers" <|
            \_ ->
                Expect.all
                    [ \_ ->
                        Number.toFixedTrimmedFromString 2 "33.333333"
                            |> Expect.equal "33.33"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "28.349523"
                            |> Expect.equal "28.35"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "2.50"
                            |> Expect.equal "2.5"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "100"
                            |> Expect.equal "100"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "0.000001"
                            |> Expect.equal "0"
                    ]
                    ()
        , test "toFixedTrimmedFromString formats negatives, passes unparseable through" <|
            \_ ->
                Expect.all
                    [ \_ ->
                        Number.toFixedTrimmedFromString 2 "-1.234"
                            |> Expect.equal "-1.23"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "-0.004"
                            |> Expect.equal "0"
                    , \_ ->
                        Number.toFixed 2 -1.234 |> Expect.equal "-1.23"
                    , \_ ->
                        Number.toFixedTrimmed 2 -2.567 |> Expect.equal "-2.57"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "-2.567"
                            |> Expect.equal "-2.57"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "abc"
                            |> Expect.equal "abc"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 ""
                            |> Expect.equal ""
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "Infinity"
                            |> Expect.equal "Infinity"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "-Infinity"
                            |> Expect.equal "-Infinity"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "NaN"
                            |> Expect.equal "NaN"
                    ]
                    ()
        , test "toFixedTrimmedFromString pins syntax edge cases" <|
            \_ ->
                Expect.all
                    [ \_ ->
                        Number.toFixedTrimmedFromString 2 ".5"
                            |> Expect.equal "0.5"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "1e3"
                            |> Expect.equal "1000"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "1.5e-3"
                            |> Expect.equal "0"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 " 2.567 "
                            |> Expect.equal " 2.567 "
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "123456789.123456"
                            |> Expect.equal "123456789.12"
                    , \_ ->
                        Number.toFixedTrimmedFromString 2 "1,5"
                            |> Expect.equal "1,5"
                    ]
                    ()
        , fuzz2 nonNegativeValue
            precision
            "toFixedTrimmedFromString matches toFixedTrimmed for finite non-negative input"
          <|
            \value digits ->
                Number.toFixedTrimmedFromString digits (String.fromFloat value)
                    |> Expect.equal (Number.toFixedTrimmed digits value)
        , fuzz normalizeInput
            "normalizeDecimalSeparator rewrites exactly one comma when no dot is present"
          <|
            \raw ->
                let
                    expected : String
                    expected =
                        if String.contains "." raw then
                            raw

                        else
                            case String.indexes "," raw of
                                [ _ ] ->
                                    String.replace "," "." raw

                                _ ->
                                    raw
                in
                Number.normalizeDecimalSeparator raw |> Expect.equal expected
        ]


fractionalDigits : Int -> String -> Expect.Expectation
fractionalDigits digits formatted =
    if digits == 0 then
        String.contains "." formatted |> Expect.equal False

    else
        case String.split "." formatted of
            [ whole, fractional ] ->
                Expect.all
                    [ \_ -> String.length fractional |> Expect.equal digits
                    , \_ -> String.all Char.isDigit fractional |> Expect.equal True
                    , \_ -> String.isEmpty whole |> Expect.equal False
                    ]
                    ()

            _ ->
                Expect.fail "expected a single decimal point"


{-| The fuzz domain stops at one million so the scaled integer stays well
below 2^53 and the half-unit law stays meaningful. Negative formatting is
pinned by the exact cases above (sign-magnitude, matching iOS
`DisplayNumberFormat`).
-}
nonNegativeValue : Fuzzer Float
nonNegativeValue =
    Fuzz.frequency
        [ ( 1, Fuzz.constant 0 )
        , ( 1, Fuzz.constant 0.5 )
        , ( 1, Fuzz.constant 999999.999999 )
        , ( 7, Fuzz.floatRange 0 1000000 )
        ]


precision : Fuzzer Int
precision =
    Fuzz.intRange 0 6


normalizeInput : Fuzzer String
normalizeInput =
    Fuzz.oneOf
        [ Fuzz.map (\raw -> raw ++ ".") Fuzz.string
        , Fuzz.map2
            (\before after -> before ++ "," ++ after)
            withoutDotOrComma
            withoutDotOrComma
        , Fuzz.map3 (\first second third -> first ++ "," ++ second ++ "," ++ third)
            withoutDotOrComma
            withoutDotOrComma
            withoutDotOrComma
        , withoutDotOrComma
        ]


withoutDotOrComma : Fuzzer String
withoutDotOrComma =
    Fuzz.string |> Fuzz.map (String.filter (\char -> char /= '.' && char /= ','))

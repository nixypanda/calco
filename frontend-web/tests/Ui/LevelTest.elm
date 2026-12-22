module Ui.LevelTest exposing (tests)

{-| Boundaries for the shared level ramp and the calorie tolerance band.
`calorieStatus` takes calories first, then target. A zero or negative target is
`Under Far 0`; `Under`'s float is the remaining kcal, clamped at 0.
-}

import Element
import Expect
import Set
import Test exposing (Test, describe, test)
import Ui.Level as Level exposing (CalorieStatus(..), Level(..))
import Ui.Theme as Theme exposing (Theme)


tests : Test
tests =
    describe "Ui.Level"
        [ describe "level"
            [ test "steps at the shared thresholds" <|
                \_ ->
                    Expect.all
                        [ \_ -> levelOf 49.99 100 |> Expect.equal Far
                        , \_ -> levelOf 50 100 |> Expect.equal Mid
                        , \_ -> levelOf 89.99 100 |> Expect.equal Mid
                        , \_ -> levelOf 90 100 |> Expect.equal Almost
                        , \_ -> levelOf 99.99 100 |> Expect.equal Almost
                        , \_ -> levelOf (1.1 + 72.6 + 46.3) 120 |> Expect.equal Met
                        , \_ -> levelOf (1.1 + 72.6 + 46.3) 240 |> Expect.equal Mid
                        , \_ -> levelOf 100 100 |> Expect.equal Met
                        , \_ -> levelOf 150 100 |> Expect.equal Met
                        , \_ -> levelOf 0 100 |> Expect.equal Far
                        ]
                        ()
            , test "a missing target is always Far" <|
                \_ ->
                    Expect.all
                        [ \_ -> levelOf 0 0 |> Expect.equal Far
                        , \_ -> levelOf 500 0 |> Expect.equal Far
                        , \_ -> levelOf 500 -5 |> Expect.equal Far
                        ]
                        ()
            , test "a real target keeps the threshold ratio" <|
                \_ ->
                    levelOf 1999 2000 |> Expect.equal Almost
            , test "non-finite inputs have a defined level" <|
                \_ ->
                    Expect.all
                        [ \_ -> levelOf nanValue 100 |> Expect.equal Far
                        , \_ -> levelOf (1 / 0) 100 |> Expect.equal Met
                        , \_ -> levelOf (-1 / 0) 100 |> Expect.equal Far
                        , \_ -> levelOf 50 nanValue |> Expect.equal Far
                        , \_ -> levelOf 50 (1 / 0) |> Expect.equal Far
                        ]
                        ()
            ]
        , describe "calorieTolerance"
            [ test "clamps to 30-75 kcal" <|
                \_ ->
                    Expect.all
                        [ \_ -> Level.calorieTolerance 1000 |> Expect.equal 30
                        , \_ -> Level.calorieTolerance 1199 |> Expect.equal 30
                        , \_ -> Level.calorieTolerance 1200 |> Expect.equal 30
                        , \_ -> Level.calorieTolerance 2000 |> Expect.equal 50
                        , \_ -> Level.calorieTolerance 3000 |> Expect.equal 75
                        , \_ -> Level.calorieTolerance 4000 |> Expect.equal 75
                        ]
                        ()
            ]
        , describe "calorieStatus"
            [ test "the tolerance band is inclusive" <|
                \_ ->
                    Expect.all
                        [ \_ -> statusOf 1949 2000 |> Expect.equal (Under Almost 51)
                        , \_ -> statusOf 1950 2000 |> Expect.equal OnTarget
                        , \_ -> statusOf 2000 2000 |> Expect.equal OnTarget
                        , \_ -> statusOf 2050 2000 |> Expect.equal OnTarget
                        , \_ -> statusOf 2051 2000 |> Expect.equal (Over 1 1)
                        ]
                        ()
            , test "over kcal counts from target plus tolerance" <|
                \_ ->
                    Expect.all
                        [ \_ -> statusOf 2400 2000 |> Expect.equal (Over 1 350)
                        , \_ -> statusOf 2400 2000 |> describeStatus |> Expect.equal "over 1 350"
                        , \_ -> statusOf 2449 2000 |> Expect.equal (Over 1 399)
                        , \_ -> statusOf 2450 2000 |> Expect.equal (Over 2 400)
                        , \_ -> statusOf 2849 2000 |> Expect.equal (Over 2 799)
                        , \_ -> statusOf 2850 2000 |> Expect.equal (Over 3 800)
                        , \_ -> statusOf 3049 2000 |> Expect.equal (Over 3 999)
                        , \_ -> statusOf 3050 2000 |> Expect.equal (Over 3 1000)
                        ]
                        ()
            , test "the clamp edges carry into the band" <|
                \_ ->
                    Expect.all
                        [ \_ -> statusOf 1029 1000 |> Expect.equal OnTarget
                        , \_ -> statusOf 1031 1000 |> Expect.equal (Over 1 1)
                        , \_ -> statusOf 3075 3000 |> Expect.equal OnTarget
                        , \_ -> statusOf 3076 3000 |> Expect.equal (Over 1 1)
                        , \_ -> statusOf 4075 4000 |> Expect.equal OnTarget
                        , \_ -> statusOf 4076 4000 |> Expect.equal (Over 1 1)
                        ]
                        ()
            , test "under levels keep the remaining kcal" <|
                \_ ->
                    Expect.all
                        [ \_ -> statusOf 1900 2000 |> Expect.equal (Under Almost 100)
                        , \_ -> statusOf 1500 2000 |> Expect.equal (Under Mid 500)
                        , \_ -> statusOf 900 2000 |> Expect.equal (Under Far 1100)
                        ]
                        ()
            , test "a missing target is Under Far 0" <|
                \_ ->
                    Expect.all
                        [ \_ -> statusOf 500 0 |> Expect.equal (Under Far 0)
                        , \_ -> statusOf 500 -5 |> Expect.equal (Under Far 0)
                        ]
                        ()
            , test "non-finite calories or target are Under Far 0, never over" <|
                \_ ->
                    Expect.all
                        [ \_ -> statusOf nanValue 2000 |> Expect.equal (Under Far 0)
                        , \_ -> statusOf 2000 nanValue |> Expect.equal (Under Far 0)
                        , \_ -> statusOf (1 / 0) 2000 |> Expect.equal (Under Far 0)
                        , \_ -> statusOf (-1 / 0) 2000 |> Expect.equal (Under Far 0)
                        , \_ -> statusOf 2000 (1 / 0) |> Expect.equal (Under Far 0)
                        ]
                        ()
            ]
        , describe "ringoFat"
            [ test "clamps to the body range" <|
                \_ ->
                    Expect.all
                        [ \_ -> Level.ringoFat 0 |> expectFloat 0
                        , \_ -> Level.ringoFat 250 |> expectFloat 0.25
                        , \_ -> Level.ringoFat 999 |> expectFloat 0.999
                        , \_ -> Level.ringoFat 1000 |> expectFloat 1
                        , \_ -> Level.ringoFat 1100 |> expectFloat 1
                        , \_ -> Level.ringoFat -50 |> expectFloat 0
                        , \_ -> Level.ringoFat nanValue |> expectFloat 0
                        , \_ -> Level.ringoFat (1 / 0) |> expectFloat 1
                        , \_ -> Level.ringoFat (-1 / 0) |> expectFloat 0
                        ]
                        ()
            ]
        , describe "isStuffed"
            [ test "flips at 1,000 over" <|
                \_ ->
                    Expect.all
                        [ \_ -> Level.isStuffed 999.99 |> Expect.equal False
                        , \_ -> Level.isStuffed 1000 |> Expect.equal True
                        , \_ -> Level.isStuffed 1001 |> Expect.equal True
                        , \_ -> Level.isStuffed nanValue |> Expect.equal False
                        , \_ -> Level.isStuffed (1 / 0) |> Expect.equal True
                        , \_ -> Level.isStuffed (-1 / 0) |> Expect.equal False
                        ]
                        ()
            ]
        , describe "fill"
            [ test "light ramp matches the CalCo level colours" <|
                \_ ->
                    expectFills Theme.light
                        [ ( Far, ( 169, 222, 215 ) )
                        , ( Mid, ( 108, 214, 203 ) )
                        , ( Almost, ( 59, 194, 181 ) )
                        , ( Met, ( 30, 159, 149 ) )
                        ]
            , test "dark ramp matches the CalCo level colours" <|
                \_ ->
                    expectFills darkTheme
                        [ ( Far, ( 57, 115, 109 ) )
                        , ( Mid, ( 59, 140, 132 ) )
                        , ( Almost, ( 70, 185, 174 ) )
                        , ( Met, ( 95, 217, 205 ) )
                        ]
            ]
        ]


darkTheme : Theme
darkTheme =
    Theme.forMode Theme.Dark


{-| A real NaN at runtime without writing the `0 / 0` literal the Simplify rule
rejects.
-}
nanValue : Float
nanValue =
    sqrt (negate 1)


expectFloat : Float -> Float -> Expect.Expectation
expectFloat expected actual =
    Expect.within (Expect.Absolute 0.000001) expected actual


levelOf : Float -> Float -> Level
levelOf value target =
    Level.level { value = value, target = target }


statusOf : Float -> Float -> CalorieStatus
statusOf calories target =
    Level.calorieStatus calories target


describeStatus : CalorieStatus -> String
describeStatus status =
    case status of
        Under levelValue remaining ->
            "under " ++ levelName levelValue ++ " " ++ String.fromFloat remaining

        OnTarget ->
            "on-target"

        Over band overKcal ->
            "over " ++ String.fromInt band ++ " " ++ String.fromFloat overKcal


levelName : Level -> String
levelName levelValue =
    case levelValue of
        Far ->
            "far"

        Mid ->
            "mid"

        Almost ->
            "almost"

        Met ->
            "met"


expectFills : Theme -> List ( Level, ( Int, Int, Int ) ) -> Expect.Expectation
expectFills theme expected =
    let
        actual : List ( ( Int, Int, Int ), ( Int, Int, Int ) )
        actual =
            List.map
                (\( levelValue, channels ) ->
                    ( rgbTriple (Level.fill theme levelValue), channels )
                )
                expected
    in
    Expect.all
        [ \_ -> actual |> List.all (\( got, want ) -> got == want) |> Expect.equal True
        , \_ ->
            actual
                |> List.map Tuple.first
                |> Set.fromList
                |> Set.size
                |> Expect.equal 4
        ]
        ()


rgbTriple : Element.Color -> ( Int, Int, Int )
rgbTriple color =
    let
        rgb : { red : Float, green : Float, blue : Float, alpha : Float }
        rgb =
            Element.toRgb color
    in
    ( round (rgb.red * 255), round (rgb.green * 255), round (rgb.blue * 255) )

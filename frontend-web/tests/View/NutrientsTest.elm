module View.NutrientsTest exposing (tests)

import Expect
import Fuzz exposing (Fuzzer)
import Test exposing (Test, describe, fuzz3, test)
import View.Nutrients as Nutrients


tests : Test
tests =
    describe "View.Nutrients"
        [ fuzz3 grams
            grams
            grams
            "macro percents add up to 100 unless there are no macros"
          <|
            \protein carbs fat ->
                let
                    percents : Nutrients.MacroPercents
                    percents =
                        Nutrients.macroPercents { protein = protein, carbs = carbs, fat = fat }
                in
                ( percents.proteinPct + percents.carbsPct + percents.fatPct
                , List.all (\share -> share >= 0)
                    [ percents.proteinPct, percents.carbsPct, percents.fatPct ]
                )
                    |> Expect.equal
                        ( if protein + carbs + fat > 0 then
                            100

                          else
                            0
                        , True
                        )
        , test "a gram of fat counts for more calories than a gram of protein" <|
            \_ ->
                Nutrients.macroPercents { protein = 10, carbs = 10, fat = 10 }
                    |> Expect.equal { proteinPct = 24, carbsPct = 24, fatPct = 52 }
        ]


grams : Fuzzer Float
grams =
    Fuzz.oneOf [ Fuzz.constant 0, Fuzz.floatRange 0.01 500 ]

module Data.SearchTest exposing (tests)

import Data.Search as Search
import Expect
import Fuzz exposing (Fuzzer)
import Test exposing (Test, describe, fuzz2, test)


tests : Test
tests =
    describe "Data.Search"
        [ fuzz2 options
            (Fuzz.intRange 0 9)
            "the arrow keys move one suggestion and stop at both ends"
          <|
            \list position ->
                let
                    last : Int
                    last =
                        List.length list - 1

                    at : Int -> Maybe String
                    at index =
                        List.drop (clamp 0 last index) list |> List.head

                    start : Int
                    start =
                        min position last
                in
                ( Search.nextCompletion (at start) list
                , Search.previousCompletion (at start) list
                )
                    |> Expect.equal ( at (start + 1), at (start - 1) )
        , test "nothing chosen, or a choice that is gone, starts at the first suggestion" <|
            \_ ->
                [ Nothing, Just "gone" ]
                    |> List.concatMap
                        (\current ->
                            [ Search.nextCompletion current [ "a", "b" ]
                            , Search.previousCompletion current [ "a", "b" ]
                            ]
                        )
                    |> Expect.equal (List.repeat 4 (Just "a"))
        ]


options : Fuzzer (List String)
options =
    Fuzz.intRange 1 8 |> Fuzz.map (\count -> List.range 1 count |> List.map String.fromInt)

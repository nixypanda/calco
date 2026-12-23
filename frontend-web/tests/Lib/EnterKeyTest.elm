module Lib.EnterKeyTest exposing (tests)

import Expect
import Json.Decode as Decode
import Json.Encode as Encode
import Lib.EnterKey as EnterKey
import Test exposing (Test, describe, test)


tests : Test
tests =
    describe "Lib.EnterKey"
        [ test "Enter in a text field submits" <|
            \_ -> submits "Enter" "INPUT" False 13 |> Expect.equal True
        , test "another key does not submit" <|
            \_ -> submits "a" "INPUT" False 65 |> Expect.equal False
        , test "Enter on a focused button is left to the button" <|
            \_ -> submits "Enter" "BUTTON" False 13 |> Expect.equal False
        , test "Enter that confirms a composed word does not submit" <|
            \_ -> submits "Enter" "INPUT" True 229 |> Expect.equal False
        , test "Safari's Enter that confirms a composed word does not submit" <|
            \_ -> submits "Enter" "INPUT" False 229 |> Expect.equal False
        ]


submits : String -> String -> Bool -> Int -> Bool
submits key tagName isComposing keyCode =
    Encode.object
        [ ( "key", Encode.string key )
        , ( "target", Encode.object [ ( "tagName", Encode.string tagName ) ] )
        , ( "isComposing", Encode.bool isComposing )
        , ( "keyCode", Encode.int keyCode )
        ]
        |> Decode.decodeValue (EnterKey.enterInField ())
        |> (==) (Ok ())

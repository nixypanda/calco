module View.ApiProblemTest exposing (tests)

{-| The full error → pose → title table. Every `ApiError` constructor is listed
here; `View.ApiProblem.pose` has no catch-all, so a new constructor fails to
compile until it is mapped.
-}

import Api.Client as Client exposing (ApiError)
import Expect
import Test exposing (Test, describe, test)
import Translations.Util exposing (Language(..))
import Ui.Ringo exposing (Pose(..))
import View.ApiProblem as ApiProblem


type alias Row =
    { label : String
    , error : ApiError
    , pose : Pose
    , title : String
    }


tests : Test
tests =
    describe "View.ApiProblem"
        [ test "every api error maps to its pose and English title" <|
            \_ ->
                mappingTable
                    |> List.map
                        (\entry ->
                            Expect.all
                                [ \_ -> ApiProblem.pose entry.error |> Expect.equal entry.pose
                                , \_ ->
                                    ApiProblem.title EN_US entry.error
                                        |> Expect.equal entry.title
                                ]
                                ()
                                |> Expect.onFail entry.label
                        )
                    |> expectAll
        , test "the title is non-empty in Hindi for every error" <|
            \_ ->
                mappingTable
                    |> List.map
                        (\entry ->
                            ApiProblem.title HI_IN entry.error
                                |> String.isEmpty
                                |> Expect.equal False
                                |> Expect.onFail entry.label
                        )
                    |> expectAll
        , test "the status decides, not the message or code" <|
            \_ ->
                Expect.all
                    [ \_ ->
                        ApiProblem.pose (Client.BadStatus 401 "" "unknown")
                            |> Expect.equal SignedOut
                    , \_ ->
                        ApiProblem.pose (Client.BadStatus 401 "weird" "")
                            |> Expect.equal SignedOut
                    , \_ ->
                        ApiProblem.pose (Client.BadStatus 404 "gone" "no such page")
                            |> Expect.equal NotFound
                    , \_ ->
                        ApiProblem.pose (Client.BadStatus 503 "unavailable" "")
                            |> Expect.equal Maintenance
                    , \_ ->
                        ApiProblem.pose (Client.BadStatus 429 "too_many_requests" "")
                            |> Expect.equal RateLimited
                    ]
                    ()
        ]


{-| The title column is the ringo-spec §7 copy, so it also proves that errors
sharing a pose share their title.
-}
mappingTable : List Row
mappingTable =
    [ row "NetworkError" Client.NetworkError Unreachable "Can't reach your server"
    , row "Timeout" Client.Timeout Unreachable "Can't reach your server"
    , row "401" (Client.BadStatus 401 "" "unknown") SignedOut "Signed out"
    , row "403" (Client.BadStatus 403 "forbidden" "no") Forbidden "Admins only"
    , row "404" (Client.BadStatus 404 "not_found" "gone") NotFound "Page not found"
    , row "503" (Client.BadStatus 503 "unavailable" "") Maintenance "Upgrading"
    , row "BadStatus 429"
        (Client.BadStatus 429 "too_many_requests" "")
        RateLimited
        "Too many requests"
    , row "RateLimited Nothing" (Client.RateLimited Nothing) RateLimited "Too many requests"
    , row "RateLimited Just" (Client.RateLimited (Just 30)) RateLimited "Too many requests"
    , row "400" (Client.BadStatus 400 "bad_request" "bad") ServerError "Something went wrong"
    , row "409" (Client.BadStatus 409 "conflict" "clash") ServerError "Something went wrong"
    , row "422" (Client.BadStatus 422 "invalid" "invalid") ServerError "Something went wrong"
    , row "500" (Client.BadStatus 500 "server_error" "boom") ServerError "Something went wrong"
    , row "502" (Client.BadStatus 502 "bad_gateway" "") ServerError "Something went wrong"
    , row "504" (Client.BadStatus 504 "timeout" "") ServerError "Something went wrong"
    , row "BadUrl" Client.BadUrl ServerError "Something went wrong"
    , row "BadBody" Client.BadBody ServerError "Something went wrong"
    ]


row : String -> ApiError -> Pose -> String -> Row
row label error pose title =
    { label = label, error = error, pose = pose, title = title }


expectAll : List Expect.Expectation -> Expect.Expectation
expectAll expectations =
    Expect.all (List.map (\expectation _ -> expectation) expectations) ()

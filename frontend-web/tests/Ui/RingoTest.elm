module Ui.RingoTest exposing (tests)

{-| Contract tests for the Ringo SVG. elm-test is DOM-less, so this file
checks structure and attributes; layout, CSS animation and media queries are
reviewed in `src/main.css`.
-}

import Element
import Expect
import Html.Attributes as Attr
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector exposing (Selector)
import Ui.Ringo as Ringo
import Ui.Theme as Theme exposing (Theme)


tests : Test
tests =
    describe "Ui.Ringo"
        [ describe "every pose" (List.map poseContract allPoses)
        , describe "pose matrix" (List.map handContract handMatrix)
        , describe "face matrix" (List.map faceContract faceMatrix)
        , describe "distinctive poses" distinctivePoseTests
        , describe "sizes" sizeTests
        , describe "ring" ringTests
        , describe "body" bodyTests
        ]


allPoses : List ( Ringo.Pose, String )
allPoses =
    [ ( Ringo.Idle, "idle" )
    , ( Ringo.Loading, "loading" )
    , ( Ringo.NotFound, "not-found" )
    , ( Ringo.Unreachable, "unreachable" )
    , ( Ringo.Offline, "offline" )
    , ( Ringo.ServerError, "server-error" )
    , ( Ringo.SignedOut, "signed-out" )
    , ( Ringo.Forbidden, "forbidden" )
    , ( Ringo.RateLimited, "rate-limited" )
    , ( Ringo.Maintenance, "maintenance" )
    , ( Ringo.Empty, "empty" )
    , ( Ringo.Celebrate, "celebrate" )
    , ( Ringo.Stuffed, "stuffed" )
    , ( Ringo.Hungry, "hungry" )
    , ( Ringo.Eating, "eating" )
    , ( Ringo.Strong, "strong" )
    ]


r : Theme -> Ringo.Config -> Query.Single Never
r theme cfg =
    Ringo.view theme cfg
        |> Element.layout []
        |> Query.fromHtml


root : Theme -> Ringo.Config -> Query.Single Never
root theme cfg =
    r theme cfg
        |> Query.find [ Selector.attribute (Attr.attribute "data-testid" "ringo") ]


attribute : String -> String -> Selector
attribute name value =
    Selector.attribute (Attr.attribute name value)


noFocusable : Query.Single msg -> Expect.Expectation
noFocusable node =
    Expect.all
        (List.map
            (\tag ->
                \_ ->
                    Query.findAll [ Selector.tag tag ] node
                        |> Query.count (Expect.equal 0)
            )
            [ "button", "a", "input", "select", "textarea" ]
        )
        ()


{-| elm-test cannot enumerate a node's attributes, so absence is proven
against every concrete ARIA role plus the labels the reference would use. An
arbitrary aria-label string cannot be ruled out from the DOM; the source-level
guarantee is that `view` never emits one.
-}
noRoleOrLabel : Query.Single Never -> Expect.Expectation
noRoleOrLabel node =
    Expect.all
        (List.map (\role -> \_ -> zeroMatches (attribute "role" role) node) ariaRoles
            ++ List.map (\label -> \_ -> zeroMatches (attribute "aria-label" label) node) ariaLabels
        )
        ()


zeroMatches : Selector -> Query.Single Never -> Expect.Expectation
zeroMatches selector node =
    Query.findAll [ selector ] node
        |> Query.count (Expect.equal 0)


ariaRoles : List String
ariaRoles =
    String.words
        ("alert alertdialog application article banner blockquote button caption cell "
            ++ "checkbox code columnheader combobox complementary contentinfo definition "
            ++ "deletion dialog directory document emphasis feed figure form generic grid "
            ++ "gridcell group heading img insertion link list listbox listitem log main "
            ++ "marquee math menu menubar menuitem menuitemcheckbox menuitemradio meter "
            ++ "navigation none note option paragraph presentation progressbar radio "
            ++ "radiogroup region row rowgroup rowheader scrollbar search searchbox "
            ++ "separator slider spinbutton status strong subscript superscript switch "
            ++ "tab table tablist tabpanel term textbox time timer toolbar tooltip tree "
            ++ "treegrid treeitem"
        )


ariaLabels : List String
ariaLabels =
    [ ""
    , "Ringo"
    , "Ringo, Idle"
    , "Ringo, Loading"
    , "Ringo, Not found"
    , "Ringo, Signed out"
    , "Ringo, Celebrate"
    , "Ringo, Stuffed"
    ]


poseContract : ( Ringo.Pose, String ) -> Test
poseContract ( pose, key ) =
    test (key ++ " renders the root contract") <|
        \_ ->
            let
                cfg : Ringo.Config
                cfg =
                    Ringo.config pose 150

                node : Query.Single Never
                node =
                    root Theme.light cfg

                expectedBody : String
                expectedBody =
                    if pose == Ringo.Stuffed then
                        "fat"

                    else
                        "normal"
            in
            Expect.all
                [ \_ -> node |> Query.has [ Selector.tag "svg" ]
                , \_ -> node |> Query.has [ attribute "viewBox" "0 0 200 200" ]
                , \_ -> node |> Query.has [ attribute "width" "150" ]
                , \_ -> node |> Query.has [ attribute "height" "150" ]
                , \_ -> node |> Query.has [ attribute "overflow" "visible" ]
                , \_ -> node |> Query.has [ attribute "aria-hidden" "true" ]
                , \_ -> node |> Query.has [ attribute "focusable" "false" ]
                , \_ -> node |> Query.has [ attribute "data-testid" "ringo" ]
                , \_ -> node |> Query.has [ attribute "data-ringo-pose" key ]
                , \_ -> node |> Query.has [ attribute "data-ringo-body" expectedBody ]
                , \_ -> node |> Query.has [ Selector.class "ui-ringo" ]
                , \_ -> node |> Query.has [ Selector.class ("ui-ringo--" ++ key) ]
                , \_ ->
                    Query.findAll [ attribute "data-testid" "ringo" ] (r Theme.light cfg)
                        |> Query.count (Expect.equal 1)
                , \_ -> noFocusable node
                , \_ -> noRoleOrLabel node
                ]
                ()


handMatrix : List ( Ringo.Pose, String, String )
handMatrix =
    [ ( Ringo.Idle, "translate(24 132)", "translate(176 132) scale(-1 1)" )
    , ( Ringo.Loading, "translate(24 132)", "translate(176 132) scale(-1 1)" )
    , ( Ringo.NotFound, "translate(24 132)", "translate(150 74) scale(-1 1)" )
    , ( Ringo.Unreachable, "translate(24 132)", "translate(174 128) scale(-1 1)" )
    , ( Ringo.Offline, "translate(26 140)", "translate(174 140) scale(-1 1)" )
    , ( Ringo.ServerError, "translate(58 122)", "translate(142 122) scale(-1 1)" )
    , ( Ringo.SignedOut, "translate(30 146)", "translate(170 146) scale(-1 1)" )
    , ( Ringo.Forbidden, "translate(24 132)", "translate(164 60) scale(-1 1)" )
    , ( Ringo.RateLimited, "translate(74 160)", "translate(126 160) scale(-1 1)" )
    , ( Ringo.Maintenance, "translate(24 132)", "translate(176 126) scale(-1 1)" )
    , ( Ringo.Empty, "translate(24 132)", "translate(176 118) scale(-1 1)" )
    , ( Ringo.Celebrate, "translate(34 50)", "translate(166 50) scale(-1 1)" )
    , ( Ringo.Stuffed, "translate(124 141)", "translate(76 141) scale(-1 1)" )
    , ( Ringo.Hungry, "translate(22 126)", "translate(178 126) scale(-1 1)" )
    , ( Ringo.Eating, "translate(24 132)", "translate(176 132) scale(-1 1)" )
    , ( Ringo.Strong, "translate(24 132)", "translate(180 84) scale(-1 1)" )
    ]


handContract : ( Ringo.Pose, String, String ) -> Test
handContract ( pose, left, right ) =
    test ("hands for " ++ poseName pose) <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config pose 150)
            in
            Expect.all
                [ \_ ->
                    node
                        |> Query.find [ Selector.class "ui-ringo-hand-l" ]
                        |> Query.has [ attribute "transform" left ]
                , \_ ->
                    node
                        |> Query.find [ Selector.class "ui-ringo-hand-l" ]
                        |> Query.findAll [ Selector.tag "circle" ]
                        |> Query.count (Expect.equal 3)
                , \_ ->
                    node
                        |> Query.find [ Selector.class "ui-ringo-hand-r" ]
                        |> Query.has [ attribute "transform" right ]
                , \_ ->
                    node
                        |> Query.find [ Selector.class "ui-ringo-hand-r" ]
                        |> Query.findAll
                            [ Selector.tag "circle"
                            , attribute "r" "9.5"
                            , attribute "fill" "#1E9F95"
                            ]
                        |> Query.count
                            (Expect.equal
                                (if pose == Ringo.Forbidden then
                                    0

                                 else
                                    1
                                )
                            )
                ]
                ()


poseName : Ringo.Pose -> String
poseName pose =
    List.filter (\( candidate, _ ) -> candidate == pose) allPoses
        |> List.head
        |> Maybe.map Tuple.second
        |> Maybe.withDefault "pose"


type FaceExpectation
    = FilledEyes String
    | PathEyes String


type MouthExpectation
    = PathMouth String
    | EllipseMouth String


faceMatrix : List ( Ringo.Pose, FaceExpectation, MouthExpectation )
faceMatrix =
    [ ( Ringo.Idle, FilledEyes "95.9", PathMouth smileMouth )
    , ( Ringo.Loading, FilledEyes "95.9", PathMouth chewMouth )
    , ( Ringo.NotFound, FilledEyes "95.9", PathMouth wobblyMouth )
    , ( Ringo.Unreachable, FilledEyes "95.9", PathMouth wobblyMouth )
    , ( Ringo.Offline, FilledEyes "93", PathMouth wobblyMouth )
    , ( Ringo.ServerError, PathEyes xEye, EllipseMouth "117" )
    , ( Ringo.SignedOut, PathEyes closedEye, EllipseMouth "117" )
    , ( Ringo.Forbidden, FilledEyes "95.9", PathMouth flatMouth )
    , ( Ringo.RateLimited, PathEyes squeezeEye, EllipseMouth "117" )
    , ( Ringo.Maintenance, FilledEyes "95.9", PathMouth smileMouth )
    , ( Ringo.Empty, FilledEyes "93", PathMouth smileMouth )
    , ( Ringo.Celebrate, PathEyes happyEye, EllipseMouth "121" )
    , ( Ringo.Stuffed, PathEyes closedEye, PathMouth smileMouth )
    , ( Ringo.Eating, FilledEyes "95.9", PathMouth smileMouth )
    , ( Ringo.Strong, PathEyes happyEye, EllipseMouth "121" )
    ]


smileMouth : String
smileMouth =
    "M93.7 115.1 Q100.0 121.4 106.3 115.1"


chewMouth : String
chewMouth =
    "M92.8 114.2 Q100.0 123.2 107.2 114.2 Z"


wobblyMouth : String
wobblyMouth =
    "M91.9 116.9 Q96.0 112.4 100.0 116.9 Q104.0 121.4 108.1 116.9"


flatMouth : String
flatMouth =
    "M94.6 116.0 L105.4 116.0"


closedEye : String
closedEye =
    "M78.8 97 Q85 103.3 91.2 97"


xEye : String
xEye =
    "M80.5 93.5 L89.5 102.5 M89.5 93.5 L80.5 102.5"


happyEye : String
happyEye =
    "M78.8 100.6 Q85 92.7 91.2 100.6"


squeezeEye : String
squeezeEye =
    "M80 93.5 L89.5 98 L80 102.5"


faceContract : ( Ringo.Pose, FaceExpectation, MouthExpectation ) -> Test
faceContract ( pose, eyeExpectation, mouthExpectation ) =
    test ("face for " ++ poseName pose) <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config pose 150)
            in
            Expect.all
                [ \_ ->
                    eyeCheck
                        (node |> Query.find [ Selector.class "ui-ringo-eyes" ])
                        eyeExpectation
                , \_ ->
                    mouthCheck
                        (node |> Query.find [ Selector.class "ui-ringo-mouth" ])
                        mouthExpectation
                ]
                ()


eyeCheck : Query.Single Never -> FaceExpectation -> Expect.Expectation
eyeCheck eyes expectation =
    case expectation of
        FilledEyes glintY ->
            Expect.all
                [ \_ ->
                    eyes
                        |> Query.findAll [ Selector.tag "circle" ]
                        |> Query.count (Expect.equal 4)
                , \_ ->
                    eyes
                        |> Query.findAll [ Selector.tag "circle" ]
                        |> Query.index 1
                        |> Query.has [ attribute "cy" glintY, attribute "fill" "#fff" ]
                ]
                ()

        PathEyes d ->
            Expect.all
                [ \_ ->
                    eyes
                        |> Query.findAll [ Selector.tag "path" ]
                        |> Query.count (Expect.equal 2)
                , \_ ->
                    eyes
                        |> Query.findAll [ Selector.tag "path" ]
                        |> Query.index 0
                        |> Query.has [ attribute "d" d ]
                ]
                ()


mouthCheck : Query.Single Never -> MouthExpectation -> Expect.Expectation
mouthCheck mouth expectation =
    case expectation of
        PathMouth d ->
            Expect.all
                [ \_ ->
                    mouth
                        |> Query.findAll [ Selector.tag "path" ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    mouth
                        |> Query.find [ Selector.tag "path" ]
                        |> Query.has [ attribute "d" d ]
                ]
                ()

        EllipseMouth cy ->
            mouth
                |> Query.find [ Selector.tag "ellipse" ]
                |> Query.has [ attribute "cy" cy ]


distinctivePoseTests : List Test
distinctivePoseTests =
    [ test "loading holds a fork in the right hand" <|
        \_ ->
            Expect.all
                [ \_ ->
                    root Theme.light (Ringo.config Ringo.Loading 150)
                        |> Query.find [ attribute "data-ringo-prop" "fork" ]
                        |> Query.has [ attribute "transform" "scale(-1 1)" ]
                , \_ ->
                    root Theme.light (Ringo.config Ringo.Idle 150)
                        |> Query.findAll [ attribute "data-ringo-prop" "fork" ]
                        |> Query.count (Expect.equal 0)
                ]
                ()
    , test "hungry wears a bib and holds a fork and a spoon" <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config Ringo.Hungry 150)
            in
            Expect.all
                [ \_ -> node |> Query.has [ Selector.class "ui-ringo-bib" ]
                , \_ -> node |> Query.hasNot [ Selector.class "ui-ringo-headband" ]
                , \_ ->
                    node
                        |> Query.find [ Selector.class "ui-ringo-hand-l" ]
                        |> Query.has [ attribute "data-ringo-prop" "table-fork" ]
                , \_ ->
                    node
                        |> Query.find [ Selector.class "ui-ringo-hand-r" ]
                        |> Query.has [ attribute "data-ringo-prop" "spoon" ]
                , \_ ->
                    node
                        |> Query.find [ Selector.class "ui-ringo-features" ]
                        |> Query.has
                            [ attribute "transform" "translate(0 -5)"
                            , Selector.class "ui-ringo-tongue"
                            ]
                ]
                ()
    , test "eating holds one fork, ready for the next bite" <|
        \_ ->
            root Theme.light (Ringo.config Ringo.Eating 150)
                |> Query.find [ Selector.class "ui-ringo-hand-r" ]
                |> Query.has [ attribute "data-ringo-prop" "table-fork" ]
    , test "strong wears a headband and lifts a dumbbell" <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config Ringo.Strong 150)
            in
            Expect.all
                [ \_ -> node |> Query.has [ Selector.class "ui-ringo-headband" ]
                , \_ -> node |> Query.hasNot [ Selector.class "ui-ringo-bib" ]
                , \_ ->
                    node
                        |> Query.find [ Selector.class "ui-ringo-hand-r" ]
                        |> Query.has [ attribute "data-ringo-prop" "dumbbell" ]
                ]
                ()
    , test "empty offers the plate" <|
        \_ ->
            root Theme.light (Ringo.config Ringo.Empty 150)
                |> Query.find [ attribute "data-ringo-prop" "plate" ]
                |> Query.has [ attribute "transform" "translate(-18 -14)" ]
    , test "notFound shows a bobbing question in Lagoon" <|
        \_ ->
            root Theme.light (Ringo.config Ringo.NotFound 150)
                |> Query.find [ Selector.class "ui-ringo-q" ]
                |> Query.has
                    [ attribute "x" "158"
                    , attribute "y" "50"
                    , attribute "fill" "#137A72"
                    , Selector.text "?"
                    ]
    , test "dark mode lightens the props that sit on the dark plate" <|
        \_ ->
            let
                has : Ringo.Pose -> String -> String -> Expect.Expectation
                has pose name colour =
                    root (Theme.forMode Theme.Dark) (Ringo.config pose 150)
                        |> Query.has [ attribute name colour ]
            in
            Expect.all
                [ \_ -> has Ringo.NotFound "fill" "#4FD1C5"
                , \_ -> has Ringo.SignedOut "fill" "#9DACDB"
                , \_ -> has Ringo.Strong "stroke" "#A9B3C0"
                , \_ -> has Ringo.Strong "fill" "#8A94A6"
                , \_ -> has Ringo.Unreachable "fill" "#8E98AD"
                , \_ -> has Ringo.Unreachable "stroke" "#7C879B"
                ]
                ()
    , test "unreachable holds a sparking plug over a track-only ring" <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config Ringo.Unreachable 150)
            in
            Expect.all
                [ \_ ->
                    node
                        |> Query.find [ attribute "data-ringo-prop" "plug" ]
                        |> Query.findAll [ Selector.class "ui-ringo-spark" ]
                        |> Query.count (Expect.equal 3)
                , \_ ->
                    node
                        |> Query.findAll [ Selector.class "ui-ringo-arcs" ]
                        |> Query.count (Expect.equal 0)
                ]
                ()
    , test "offline shows a rain cloud over a track-only ring" <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config Ringo.Offline 150)
            in
            Expect.all
                [ \_ -> node |> Query.has [ Selector.class "ui-ringo-cloud" ]
                , \_ ->
                    node
                        |> Query.findAll [ Selector.class "ui-ringo-drop" ]
                        |> Query.count (Expect.equal 3)
                , \_ ->
                    node
                        |> Query.findAll [ Selector.class "ui-ringo-arcs" ]
                        |> Query.count (Expect.equal 0)
                ]
                ()
    , test "serverError breaks the ring and sweats" <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config Ringo.ServerError 150)
            in
            Expect.all
                [ \_ ->
                    node
                        |> Query.find [ attribute "stroke-dasharray" "40 26" ]
                        |> Query.has
                            [ attribute "stroke" "#4FD1C5"
                            , attribute "opacity" ".7"
                            , attribute "stroke-width" "12"
                            , attribute "transform" "rotate(-90 100 104)"
                            ]
                , \_ -> node |> Query.has [ Selector.class "ui-ringo-sweat" ]
                ]
                ()
    , test "signedOut floats three staggered Zs" <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config Ringo.SignedOut 150)

                zs : Query.Multiple Never
                zs =
                    node |> Query.findAll [ Selector.class "ui-ringo-z" ]
            in
            Expect.all
                [ \_ -> zs |> Query.count (Expect.equal 3)
                , \_ ->
                    zs
                        |> Query.index 0
                        |> Query.has
                            [ Selector.text "z"
                            , attribute "font-size" "16"
                            , Selector.class "ui-ringo-z-1"
                            ]
                , \_ ->
                    zs
                        |> Query.index 1
                        |> Query.has
                            [ Selector.text "z"
                            , attribute "font-size" "20"
                            , Selector.class "ui-ringo-z-2"
                            ]
                , \_ ->
                    zs
                        |> Query.index 2
                        |> Query.has
                            [ Selector.text "Z"
                            , attribute "font-size" "25"
                            , Selector.class "ui-ringo-z-3"
                            ]
                , \_ ->
                    node
                        |> Query.findAll [ Selector.class "ui-ringo-arcs" ]
                        |> Query.count (Expect.equal 0)
                ]
                ()
    , test "forbidden raises a palm instead of a mitt" <|
        \_ ->
            let
                hand : Query.Single Never
                hand =
                    root Theme.light (Ringo.config Ringo.Forbidden 150)
                        |> Query.find [ Selector.class "ui-ringo-hand-r" ]
            in
            Expect.all
                [ \_ ->
                    hand
                        |> Query.findAll [ Selector.tag "rect" ]
                        |> Query.count (Expect.equal 4)
                , \_ ->
                    hand
                        |> Query.findAll [ Selector.tag "circle" ]
                        |> Query.count (Expect.equal 2)
                , \_ ->
                    hand
                        |> Query.findAll [ attribute "fill" "#fff" ]
                        |> Query.count (Expect.equal 0)
                , \_ ->
                    hand
                        |> Query.findAll [ Selector.tag "circle", attribute "cx" "-12" ]
                        |> Query.count (Expect.equal 1)
                ]
                ()
    , test "maintenance wears the hard hat and works the wrench" <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config Ringo.Maintenance 150)
            in
            Expect.all
                [ \_ -> node |> Query.has [ attribute "data-ringo-prop" "wrench" ]
                , \_ ->
                    node
                        |> Query.findAll [ attribute "fill" "#FFC531" ]
                        |> Query.count (Expect.equal 1)
                ]
                ()
    , test "celebrate sparkles without confetti" <|
        \_ ->
            let
                node : Query.Single Never
                node =
                    root Theme.light (Ringo.config Ringo.Celebrate 150)
            in
            Expect.all
                [ \_ ->
                    node
                        |> Query.findAll [ Selector.class "ui-ringo-star" ]
                        |> Query.count (Expect.equal 3)
                , \_ ->
                    node
                        |> Query.findAll [ Selector.class "ui-ringo-conf" ]
                        |> Query.count (Expect.equal 0)
                , \_ ->
                    node
                        |> Query.findAll [ Selector.tag "rect" ]
                        |> Query.count (Expect.equal 0)
                ]
                ()
    , test "the right mitt mirrors the left" <|
        \_ ->
            let
                hand : Query.Single Never
                hand =
                    root Theme.light (Ringo.config Ringo.Idle 150)
                        |> Query.find [ Selector.class "ui-ringo-hand-r" ]
            in
            Expect.all
                [ \_ ->
                    hand
                        |> Query.findAll
                            [ Selector.tag "circle"
                            , attribute "r" "9.5"
                            , attribute "fill" "#1E9F95"
                            ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    hand
                        |> Query.findAll
                            [ Selector.tag "circle"
                            , attribute "cx" "-7"
                            , attribute "cy" "-4"
                            , attribute "r" "4.6"
                            ]
                        |> Query.count (Expect.equal 1)
                , \_ ->
                    hand
                        |> Query.findAll
                            [ Selector.tag "circle"
                            , attribute "cx" "-2.5"
                            , attribute "cy" "-3.5"
                            , attribute "r" "2.6"
                            , attribute "fill" "#fff"
                            , attribute "opacity" ".35"
                            ]
                        |> Query.count (Expect.equal 1)
                ]
                ()
    ]


sizeTests : List Test
sizeTests =
    List.map handSizeTest [ 16, 20, 24, 27, 32, 39, 40, 64, 150 ]
        ++ List.map legSizeTest [ 16, 20, 24, 27, 28, 32, 150 ]
        ++ [ test "the ring and face survive the smallest size" <|
                \_ ->
                    Expect.all
                        [ \_ ->
                            root Theme.light (Ringo.config Ringo.Idle 16)
                                |> Query.find [ Selector.class "ui-ringo-track" ]
                                |> Query.has [ attribute "r" "62" ]
                        , \_ ->
                            root Theme.light (Ringo.config Ringo.Idle 16)
                                |> Query.find [ Selector.class "ui-ringo-face" ]
                                |> Query.has [ attribute "r" "46" ]
                        ]
                        ()
           , test "the root scales to the requested size" <|
                \_ ->
                    root Theme.light (Ringo.config Ringo.Idle 32)
                        |> Query.has
                            [ attribute "width" "32"
                            , attribute "height" "32"
                            ]
           ]


handSizeTest : Int -> Test
handSizeTest size =
    test ("size " ++ String.fromInt size ++ " hand count") <|
        \_ ->
            root Theme.light (Ringo.config Ringo.Idle size)
                |> Query.findAll [ Selector.class "ui-ringo-hand" ]
                |> Query.count
                    (Expect.equal
                        (if size < 40 then
                            0

                         else
                            2
                        )
                    )


legSizeTest : Int -> Test
legSizeTest size =
    test ("size " ++ String.fromInt size ++ " leg count") <|
        \_ ->
            let
                expected : Int
                expected =
                    if size < 28 then
                        0

                    else
                        1
            in
            Expect.all
                [ \_ ->
                    root Theme.light (Ringo.config Ringo.Idle size)
                        |> Query.findAll [ Selector.class "ui-ringo-leg-l" ]
                        |> Query.count (Expect.equal expected)
                , \_ ->
                    root Theme.light (Ringo.config Ringo.Idle size)
                        |> Query.findAll [ Selector.class "ui-ringo-leg-r" ]
                        |> Query.count (Expect.equal expected)
                ]
                ()


ringTests : List Test
ringTests =
    [ test "the track follows the theme mode" <|
        \_ ->
            Expect.all
                [ \_ ->
                    root Theme.light (Ringo.config Ringo.Idle 150)
                        |> Query.find [ Selector.class "ui-ringo-track" ]
                        |> Query.has
                            [ attribute "stroke" "#E6E3DC"
                            , attribute "stroke-width" "12"
                            , attribute "fill" "none"
                            , attribute "cx" "100"
                            , attribute "cy" "104"
                            , attribute "r" "62"
                            ]
                , \_ ->
                    root (Theme.forMode Theme.Dark) (Ringo.config Ringo.Idle 150)
                        |> Query.find [ Selector.class "ui-ringo-track" ]
                        |> Query.has [ attribute "stroke" "#2F3833" ]
                ]
                ()
    , test "the ground shadow sits under the figure" <|
        \_ ->
            root Theme.light (Ringo.config Ringo.Idle 150)
                |> Query.find [ Selector.class "ui-ringo-ground" ]
                |> Query.has
                    [ attribute "cx" "100"
                    , attribute "cy" "189"
                    , attribute "rx" "46"
                    , attribute "ry" "6"
                    , attribute "fill" "#000"
                    , attribute "opacity" ".12"
                    ]
    , test "the face gradient is unique per pose and size" <|
        \_ ->
            let
                idle150 : Query.Single Never
                idle150 =
                    root Theme.light (Ringo.config Ringo.Idle 150)

                gradients : Query.Multiple Never
                gradients =
                    Element.column []
                        [ Ringo.view Theme.light (Ringo.config Ringo.Idle 150)
                        , Ringo.view Theme.light (Ringo.config Ringo.Idle 96)
                        ]
                        |> Element.layout []
                        |> Query.fromHtml
                        |> Query.findAll [ Selector.tag "linearGradient" ]

                stops : Query.Multiple Never
                stops =
                    idle150
                        |> Query.find [ Selector.tag "linearGradient" ]
                        |> Query.findAll [ Selector.tag "stop" ]
            in
            Expect.all
                [ \_ ->
                    idle150
                        |> Query.find [ Selector.tag "linearGradient" ]
                        |> Query.has [ attribute "id" "ringo-idle-150" ]
                , \_ -> gradients |> Query.count (Expect.equal 2)
                , \_ -> gradients |> Query.index 0 |> Query.has [ attribute "id" "ringo-idle-150" ]
                , \_ -> gradients |> Query.index 1 |> Query.has [ attribute "id" "ringo-idle-96" ]
                , \_ -> stops |> Query.count (Expect.equal 2)
                , \_ -> stops |> Query.index 0 |> Query.has [ attribute "stop-color" "#FFFFFF" ]
                , \_ -> stops |> Query.index 1 |> Query.has [ attribute "stop-color" "#A6F0E8" ]
                , \_ ->
                    idle150
                        |> Query.find [ Selector.class "ui-ringo-face" ]
                        |> Query.has [ attribute "fill" "url(#ringo-idle-150)" ]
                ]
                ()
    , test "blink timing is deterministic" <|
        \_ ->
            let
                style : String
                style =
                    "--ringo-blink:5.1s;--ringo-bd:-1.2s"
            in
            Expect.all
                [ \_ ->
                    root Theme.light (Ringo.config Ringo.Idle 150)
                        |> Query.has [ attribute "style" style ]
                , \_ ->
                    root Theme.light (Ringo.config Ringo.Idle 150)
                        |> Query.has [ attribute "style" style ]
                ]
                ()
    , test "decorative idle uses the pose default fractions" <|
        \_ ->
            let
                cfg : Ringo.Config
                cfg =
                    Ringo.config Ringo.Idle 150
            in
            Expect.all
                [ \_ -> macroArc Theme.light cfg "#FFD447" |> Query.has [ dash 1 ]
                , \_ -> macroArc Theme.light cfg "#FF6B8E" |> Query.has [ dash 0.6 ]
                , \_ -> macroArc Theme.light cfg "#8CD867" |> Query.has [ dash 0.8 ]
                ]
                ()
    , test "real macro fractions drive three ordered arcs" <|
        \_ ->
            let
                cfg : Ringo.Config
                cfg =
                    Ringo.config Ringo.Idle 150
                        |> Ringo.withRing (Ringo.Macros { fat = 0.33, protein = 0.9, carbs = 0.62 })
            in
            Expect.all
                [ \_ ->
                    macroArc Theme.light cfg "#FFD447"
                        |> Query.has
                            [ dash 0.33
                            , attribute "transform" "rotate(-87 100 104)"
                            , attribute "stroke-linecap" "round"
                            , attribute "stroke-width" "12"
                            ]
                , \_ ->
                    macroArc Theme.light cfg "#FF6B8E"
                        |> Query.has
                            [ dash 0.9
                            , attribute "transform" "rotate(33 100 104)"
                            ]
                , \_ ->
                    macroArc Theme.light cfg "#8CD867"
                        |> Query.has
                            [ dash 0.62
                            , attribute "transform" "rotate(153 100 104)"
                            ]
                , \_ ->
                    root Theme.light cfg
                        |> Query.find [ Selector.class "ui-ringo-arcs" ]
                        |> Query.children []
                        |> Query.count (Expect.equal 3)
                , \_ ->
                    let
                        arcs : Query.Multiple Never
                        arcs =
                            root Theme.light cfg
                                |> Query.find [ Selector.class "ui-ringo-arcs" ]
                                |> Query.children []
                    in
                    Expect.all
                        [ \_ -> arcs |> Query.index 0 |> Query.has [ attribute "stroke" "#FFD447" ]
                        , \_ -> arcs |> Query.index 1 |> Query.has [ attribute "stroke" "#FF6B8E" ]
                        , \_ -> arcs |> Query.index 2 |> Query.has [ attribute "stroke" "#8CD867" ]
                        ]
                        ()
                ]
                ()
    , test "macro fractions clamp to 0..1" <|
        \_ ->
            let
                cfg : Ringo.Config
                cfg =
                    Ringo.config Ringo.Idle 150
                        |> Ringo.withRing (Ringo.Macros { fat = 1.5, protein = -0.2, carbs = 0.62 })
            in
            Expect.all
                [ \_ -> macroArc Theme.light cfg "#FFD447" |> Query.has [ dash 1 ]
                , \_ -> macroArc Theme.light cfg "#FF6B8E" |> Query.has [ dash 0 ]
                , \_ -> macroArc Theme.light cfg "#8CD867" |> Query.has [ dash 0.62 ]
                ]
                ()
    , test "celebrate is always full, even with zero macros" <|
        \_ ->
            let
                cfg : Ringo.Config
                cfg =
                    Ringo.config Ringo.Celebrate 150
                        |> Ringo.withRing (Ringo.Macros { fat = 0, protein = 0, carbs = 0 })
            in
            Expect.all
                [ \_ -> macroArc Theme.light cfg "#FFD447" |> Query.has [ dash 1 ]
                , \_ -> macroArc Theme.light cfg "#FF6B8E" |> Query.has [ dash 1 ]
                , \_ -> macroArc Theme.light cfg "#8CD867" |> Query.has [ dash 1 ]
                ]
                ()
    , test "dark mode keeps the macro strokes" <|
        \_ ->
            let
                cfg : Ringo.Config
                cfg =
                    Ringo.config Ringo.Idle 150
                        |> Ringo.withRing (Ringo.Macros { fat = 0.33, protein = 0.9, carbs = 0.62 })
            in
            Expect.all
                [ \_ -> macroArc (Theme.forMode Theme.Dark) cfg "#FFD447" |> Query.has [ dash 0.33 ]
                , \_ -> macroArc (Theme.forMode Theme.Dark) cfg "#FF6B8E" |> Query.has [ dash 0.9 ]
                , \_ -> macroArc (Theme.forMode Theme.Dark) cfg "#8CD867" |> Query.has [ dash 0.62 ]
                ]
                ()
    ]


macroArc : Theme -> Ringo.Config -> String -> Query.Single Never
macroArc theme cfg colour =
    root theme cfg
        |> Query.find
            [ Selector.tag "circle"
            , attribute "stroke" colour
            ]


dash : Float -> Selector
dash fraction =
    attribute "stroke-dasharray"
        (String.fromFloat ((2 * pi * 62 / 3 - 12) * fraction)
            ++ " "
            ++ String.fromFloat (2 * pi * 62)
        )


bodyTests : List Test
bodyTests =
    [ test "fat scales the body about (100,132)" <|
        \_ ->
            Expect.all
                [ \_ ->
                    root Theme.light (Ringo.config Ringo.Idle 150 |> Ringo.withBody (Ringo.Fat 0.5))
                        |> Query.has [ attribute "data-ringo-body" "fat" ]
                , \_ ->
                    fatGroup (Ringo.config Ringo.Idle 150 |> Ringo.withBody (Ringo.Fat 0.5))
                        |> Query.has
                            [ attribute "transform"
                                "translate(100 132) scale(1.225 0.97) translate(-100 -132)"
                            ]
                , \_ ->
                    fatGroup (Ringo.config Ringo.Idle 150 |> Ringo.withBody (Ringo.Fat 1))
                        |> Query.has
                            [ attribute "transform"
                                "translate(100 132) scale(1.45 0.94) translate(-100 -132)"
                            ]
                , \_ ->
                    fatGroup (Ringo.config Ringo.Idle 150 |> Ringo.withBody (Ringo.Fat 2))
                        |> Query.has
                            [ attribute "transform"
                                "translate(100 132) scale(1.45 0.94) translate(-100 -132)"
                            ]
                , \_ ->
                    let
                        group : Query.Single Never
                        group =
                            fatGroup (Ringo.config Ringo.Idle 150 |> Ringo.withBody (Ringo.Fat 0.5))
                    in
                    Expect.all
                        [ \_ ->
                            group
                                |> Query.findAll [ Selector.class "ui-ringo-body" ]
                                |> Query.count (Expect.equal 1)
                        , \_ ->
                            group
                                |> Query.findAll [ Selector.class "ui-ringo-face" ]
                                |> Query.count (Expect.equal 1)
                        , \_ ->
                            group
                                |> Query.findAll [ Selector.class "ui-ringo-hand" ]
                                |> Query.count (Expect.equal 2)
                        , \_ ->
                            group
                                |> Query.findAll [ Selector.class "ui-ringo-ground" ]
                                |> Query.count (Expect.equal 0)
                        ]
                        ()
                ]
                ()
    , test "fat clamps and the last body wins" <|
        \_ ->
            let
                fatGroups : Ringo.Config -> Query.Multiple Never
                fatGroups cfg =
                    Query.findAll [ Selector.class "ui-ringo-fat" ] (root Theme.light cfg)
            in
            Expect.all
                [ \_ ->
                    root Theme.light (Ringo.config Ringo.Idle 150 |> Ringo.withBody (Ringo.Fat -1))
                        |> Query.has [ attribute "data-ringo-body" "normal" ]
                , \_ ->
                    fatGroups (Ringo.config Ringo.Idle 150 |> Ringo.withBody (Ringo.Fat -1))
                        |> Query.count (Expect.equal 0)
                , \_ ->
                    fatGroups (Ringo.config Ringo.Idle 150 |> Ringo.withBody (Ringo.Fat 0))
                        |> Query.count (Expect.equal 0)
                , \_ ->
                    root Theme.light
                        (Ringo.config Ringo.Idle 150
                            |> Ringo.withBody (Ringo.Fat 0.5)
                            |> Ringo.withBody Ringo.Normal
                        )
                        |> Query.has [ attribute "data-ringo-body" "normal" ]
                ]
                ()
    , test "fat does not scale the legs" <|
        \_ ->
            fatGroup (Ringo.config Ringo.Idle 150 |> Ringo.withBody (Ringo.Fat 0.5))
                |> Query.findAll [ Selector.class "ui-ringo-leg-l" ]
                |> Query.count (Expect.equal 0)
    , test "stuffed naps sitting up, and only the ring and face widen" <|
        \_ ->
            let
                stuffed : Query.Single Never
                stuffed =
                    root Theme.light (Ringo.config Ringo.Stuffed 150)

                wide : Query.Single Never
                wide =
                    stuffed |> Query.find [ Selector.class "ui-ringo-fat" ]
            in
            Expect.all
                [ \_ -> stuffed |> Query.has [ attribute "data-ringo-body" "fat" ]
                , \_ ->
                    wide
                        |> Query.has
                            [ attribute "transform"
                                "translate(100 104) scale(1.3 0.95) translate(-100 -104)"
                            ]
                , \_ -> wide |> Query.has [ Selector.class "ui-ringo-track" ]
                , \_ -> wide |> Query.hasNot [ Selector.class "ui-ringo-eyes" ]
                , \_ ->
                    stuffed
                        |> Query.findAll [ Selector.class "ui-ringo-sole" ]
                        |> Query.count (Expect.equal 2)
                , \_ -> stuffed |> Query.hasNot [ Selector.class "ui-ringo-leg" ]
                , \_ ->
                    stuffed
                        |> Query.findAll [ Selector.class "ui-ringo-z" ]
                        |> Query.count (Expect.equal 3)
                ]
                ()
    , test "ring and body compose" <|
        \_ ->
            let
                cfg : Ringo.Config
                cfg =
                    Ringo.config Ringo.Idle 150
                        |> Ringo.withRing (Ringo.Macros { fat = 0.33, protein = 0.9, carbs = 0.62 })
                        |> Ringo.withBody (Ringo.Fat 0.5)
            in
            Expect.all
                [ \_ -> root Theme.light cfg |> Query.has [ attribute "data-ringo-body" "fat" ]
                , \_ -> macroArc Theme.light cfg "#FFD447" |> Query.has [ dash 0.33 ]
                , \_ ->
                    fatGroup cfg
                        |> Query.has
                            [ attribute "transform"
                                "translate(100 132) scale(1.225 0.97) translate(-100 -132)"
                            ]
                ]
                ()
    ]


fatGroup : Ringo.Config -> Query.Single Never
fatGroup cfg =
    root Theme.light cfg |> Query.find [ Selector.class "ui-ringo-fat" ]
